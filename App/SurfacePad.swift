import AppKit
import simd
import StudioKit
import SwiftUI

/// A press keeps its original camera, projected grid and brush settings. A
/// replaced generation cannot accept points that were picked on the old one.
struct SurfaceDrag {
    let revision: Int
    let camera: Camera
    let size: CGSize
    let brush: BrushKind
    let radius: Double
    let strength: Double
    let orbit: Bool
    private(set) var stroke = TerrainStroke()

    mutating func extend(_ p: CGPoint, grid: TerrainPickingGrid, final: Bool = false) {
        guard !orbit, size.width > 0, size.height > 0 else { return }
        stroke.extend(to:SIMD2(p.x/size.width,p.y/size.height),on:grid,aspect:size.width/size.height,
                      camera:camera,final:final)
    }

    func layer(revision current: Int, size viewport: CGSize, camera view: Camera) -> BrushLayer? {
        guard !orbit, current == revision, size == viewport, camera == view, !stroke.path.isEmpty else { return nil }
        return BrushLayer(kind:brush,path:stroke.path,radius:radius,strength:strength)
    }
}

extension StudioDocument {
    @MainActor func addBrush(_ layer: BrushLayer, undo: UndoManager?) {
        var next = project
        var layers = next.brushes ?? []
        guard !layer.path.isEmpty, layers.count < 256 else { return }
        layers.append(layer)
        next.brushes = layers
        change(next,undo:undo,name:NSLocalizedString(layer.kind.rawValue,comment:"Brush undo action"))
    }
}

struct SurfacePad: View {
    let document: StudioDocument
    let preview: StudioKit.Preview
    let grid: TerrainPickingGrid
    let revision: Int
    let ready: Bool
    @Binding var camera: Camera
    let brush: BrushKind
    let radius: Double
    let strength: Double
    let onError: @MainActor (String) -> Void
    @Environment(\.undoManager) private var undo
    @Environment(\.appearsActive) private var active
    @State private var hover: CGPoint?
    @State private var drag: SurfaceDrag?

    var body: some View {
        GeometryReader { reader in
            let size = reader.size
            Viewport(mesh:preview.mesh,revision:revision,camera:camera,footprint:footprint(size),onError:onError)
                .overlay {
                    SurfacePointer { input($0,size:size) }.accessibilityHidden(true)
                }
                .overlay(alignment:.top) {
                    if let drag, drag.stroke.stopped, !drag.stroke.path.isEmpty {
                        Text("Stroke stopped at the edge. Release to apply or press Esc to cancel.")
                            .font(.callout).multilineTextAlignment(.center)
                            .padding(.horizontal,14).padding(.vertical,7)
                            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:12))
                            .padding(.top,50).allowsHitTesting(false)
                    }
                }
                .onChange(of:revision) { cancel() }
                .onChange(of:size) { cancel() }
                .onChange(of:ready) { if !ready { cancel() } }
                .onChange(of:active) { if !active { cancel() } }
                .accessibilityLabel(String(format:NSLocalizedString("Terrain surface, %@ tool",comment:"Active 3D brush"),
                                           NSLocalizedString(brush.rawValue,comment:"Brush")))
                .accessibilityHint("Paint on the visible terrain. Option-drag to orbit, or use Apply at coordinates.")
                .accessibilityAction(named:"Apply brush at centre") {
                    if ready { document.addBrush(BrushLayer(kind:brush,path:[[0.5,0.5]],radius:radius,strength:strength),undo:undo) }
                }
        }
    }

    private func footprint(_ size: CGSize) -> BrushFootprint? {
        guard ready, drag?.orbit != true, size.width > 0, size.height > 0 else { return nil }
        let path = drag?.stroke.path ?? []
        let center = hover.flatMap { point in
            grid.hit(at:SIMD2(point.x/size.width,point.y/size.height),aspect:size.width/size.height,camera:camera)
        }
        guard center != nil || !path.isEmpty else { return nil }
        return BrushFootprint(vertexCount:grid.vertexCount,center:drag?.stroke.stopped == true ? nil : center,
                              radius:drag?.radius ?? radius,path:path)
    }

    private func input(_ event: SurfacePointer.Event, size: CGSize) {
        switch event {
        case .hover(let point): hover = point
        case .cancel: cancel()
        case .press(let point,let orbit):
            guard ready || orbit else { cancel(); return }
            var next = SurfaceDrag(revision:revision,camera:camera,size:size,brush:brush,radius:radius,
                                   strength:strength,orbit:orbit)
            next.extend(point,grid:grid)
            drag = next
            hover = point
        case .move(let point,let translation,let final):
            guard var next = drag else { return }
            hover = point
            if next.orbit {
                camera.yaw = next.camera.yaw + translation.width * 0.008
                camera.pitch = max(-1.55,min(1.55,next.camera.pitch + translation.height * 0.008))
            } else if ready {
                next.extend(point,grid:grid,final:final)
                if final, let layer = next.layer(revision:revision,size:size,camera:camera) {
                    document.addBrush(layer,undo:undo)
                }
            }
            drag = final ? nil : next
        }
    }

    private func cancel() {
        drag = nil
        hover = nil
    }
}

/// Freeze the brush on press. When a path fills, remove its least significant
/// interior point, preserving both endpoints and turns, including reversals.
struct MapDrag {
    let revision: Int
    let side: Double
    private(set) var layer: BrushLayer

    init(revision: Int, side: Double, brush: BrushKind, radius: Double, strength: Double) {
        self.revision = revision
        self.side = side
        layer = BrushLayer(kind: brush, path: [], radius: radius, strength: strength)
    }

    mutating func extend(_ point: CGPoint, final: Bool = false) {
        guard side > 0, side.isFinite, point.x.isFinite, point.y.isFinite else { return }
        let next = SIMD2<Double>(min(1,max(0,point.x/side)), min(1,max(0,point.y/side)))
        if let last = layer.path.last {
            guard last != next, final || simd_distance_squared(last,next) >= 0.006 * 0.006 else { return }
        }
        layer.path.append(next)
        if layer.path.count > 256 {
            var remove = 1, minimum = Double.infinity
            for i in 1..<(layer.path.count - 1) {
                let a = layer.path[i-1], ab = layer.path[i+1] - a, ap = layer.path[i] - a
                let t = min(1,max(0,simd_dot(ap,ab)/max(1e-18,simd_length_squared(ab))))
                let error = simd_length_squared(ap - t * ab)
                if error < minimum {
                    remove = i
                    minimum = error
                    if minimum == 0 { break }
                }
            }
            layer.path.remove(at:remove)
        }
    }
}

/// One opaque, nearest-neighbour sample per map cell. SwiftUI can reuse this
/// image while the pointer and trail update independently above it.
struct TerrainMapBackground: View, Equatable {
    let colors: [SIMD3<Float>]
    let revision: Int
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision == rhs.revision }

    static func raster(_ colors: [SIMD3<Float>]) -> CGImage? {
        let n = Int(Double(colors.count).squareRoot())
        guard n > 0, n*n == colors.count, let space = CGColorSpace(name:CGColorSpace.sRGB) else { return nil }
        func byte(_ channel: Float) -> UInt8 { UInt8((min(1,max(0,channel))*255).rounded()) }
        let pixels = colors.map { SIMD4<UInt8>(byte($0.x),byte($0.y),byte($0.z),255) }
        guard let provider = CGDataProvider(data:pixels.withUnsafeBytes { Data($0) } as CFData) else { return nil }
        return CGImage(width:n,height:n,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:n*4,
                       space:space,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
    }

    var body: some View {
        if let image = Self.raster(colors) {
            Image(decorative:image,scale:1).interpolation(.none).resizable()
        }
    }
}

struct TerrainPad: View {
    let document: StudioDocument
    let colors: [SIMD3<Float>]
    let revision: Int
    let ready: Bool
    let brush: BrushKind
    let radius: Double
    let strength: Double
    @Environment(\.undoManager) private var undo
    @Environment(\.appearsActive) private var active
    @State private var drag: MapDrag?
    @State private var cursor: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let side = max(1,min(geometry.size.width,geometry.size.height) - 24)
            TerrainMapBackground(colors:colors,revision:revision)
                .equatable()
                .frame(width:side,height:side)
                .overlay { trail.allowsHitTesting(false) }
                .clipped()
                .overlay { SurfacePointer { input($0,side:side) }.accessibilityHidden(true) }
                .onChange(of:revision) { cancel() }
                // A sidebar or width-only resize can move this centred square
                // under a stationary pointer without changing its side length.
                .onGeometryChange(for:CGRect.self) { $0.frame(in:.global) } action: { _,_ in cancel() }
                .onChange(of:ready) { if !ready { cancel() } }
                .onChange(of:active) { if !active { cancel() } }
                .onDisappear { cancel() }
                .accessibilityElement()
                .accessibilityLabel(String(format:NSLocalizedString("Terrain map, %@ tool",comment:"Active brush"),NSLocalizedString(brush.rawValue,comment:"Brush")))
                .accessibilityAction(named:"Apply brush at centre") {
                    if ready { document.addBrush(BrushLayer(kind:brush,path:[[0.5,0.5]],radius:radius,strength:strength),undo:undo) }
                }
                .frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private var trail: some View {
        let path = drag?.layer.path ?? []
        let width = drag?.layer.radius ?? radius
        let pointer = ready ? cursor : nil
        return Canvas { context,size in
            let r = width * size.width
            if let first = path.first {
                var trace = Path()
                trace.move(to:CGPoint(x:first.x*size.width,y:first.y*size.width))
                for v in path { trace.addLine(to:CGPoint(x:v.x*size.width,y:v.y*size.width)) }
                context.stroke(trace,with:.color(.white.opacity(0.3)),
                               style:StrokeStyle(lineWidth:2*r,lineCap:.round,lineJoin:.round))
            }
            if let pointer {
                let rect = CGRect(x:pointer.x-r,y:pointer.y-r,width:r*2,height:r*2)
                context.stroke(Path(ellipseIn:rect),with:.color(.white),lineWidth:1.5)
            }
        }
    }

    private func input(_ event: SurfacePointer.Event, side: Double) {
        guard ready else { cancel(); return }
        switch event {
        case .cancel: cancel()
        case .hover(let point): cursor = point
        case .press(let point,_):
            var next = MapDrag(revision:revision,side:side,brush:brush,radius:radius,strength:strength)
            next.extend(point)
            drag = next
            cursor = point
        case .move(let point,_,let final):
            guard var next = drag, next.revision == revision, next.side == side else { cancel(); return }
            cursor = point
            next.extend(point,final:final)
            drag = final ? nil : next
            if final { document.addBrush(next.layer,undo:undo) }
        }
    }

    private func cancel() {
        drag = nil
        cursor = nil
    }
}

/// The mouse-down event supplies the modifier flags for the whole press.
/// Keep the stroke in SwiftUI and use one native responder for exact
/// down, drag, release and Escape delivery over the Metal view.
private struct SurfacePointer: NSViewRepresentable {
    enum Event {
        case hover(CGPoint?)
        case press(CGPoint,orbit: Bool)
        case move(CGPoint,translation: CGSize,final: Bool)
        case cancel
    }

    let receive: (Event) -> Void

    func makeNSView(context: Context) -> InputView {
        let view = InputView()
        view.addTrackingArea(NSTrackingArea(rect:.zero,options:[.activeInKeyWindow,.inVisibleRect,
            .mouseEnteredAndExited,.mouseMoved],owner:view,userInfo:nil))
        return view
    }

    func updateNSView(_ view: InputView, context: Context) { view.receive = receive }

    final class InputView: NSView {
        var receive: ((Event) -> Void)?
        private var origin: CGPoint?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }

        private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow,from:nil) }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with:event) }
        override func mouseMoved(with event: NSEvent) { receive?(.hover(point(event))) }
        override func mouseExited(with event: NSEvent) { receive?(.hover(nil)) }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let start = point(event)
            origin = start
            receive?(.press(start,orbit:event.modifierFlags.contains(.option)))
        }

        override func mouseDragged(with event: NSEvent) { move(event,final:false) }
        override func mouseUp(with event: NSEvent) { move(event,final:true) }

        private func move(_ event: NSEvent,final: Bool) {
            guard let origin else { return }
            let p = point(event)
            if final { self.origin = nil }
            receive?(.move(p,translation:CGSize(width:p.x-origin.x,height:p.y-origin.y),final:final))
        }

        override func keyDown(with event: NSEvent) {
            if origin != nil, event.charactersIgnoringModifiers == "\u{1B}" { cancelOperation(self) }
            else { super.keyDown(with:event) }
        }

        override func cancelOperation(_ sender: Any?) {
            guard origin != nil else { super.cancelOperation(sender); return }
            origin = nil
            receive?(.cancel)
        }
    }
}
