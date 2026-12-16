import AppKit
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
