// The script appends this to an unmodified copy of the native renderer.
// Both use its Metal pipeline, vertex format, textures and encode function.
import Foundation
import ImageIO

private func requireBrush(_ ok: Bool, _ message: String) throws {
    if !ok { throw StudioError(verbatim:message) }
}

private let width = 1440, height = 900
private let viewportSize = CGSize(width:width,height:height)
private let aspect = Double(width)/Double(height)

private struct Pixels {
    let bgra: [UInt32]
    let depth: [Float]

    func save(_ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["TERRAIN_BRUSH_RESULTS"] else { return }
        let url = URL(fileURLWithPath:directory,isDirectory:true).appendingPathComponent(name+".png")
        let space = CGColorSpace(name:CGColorSpace.sRGB)!
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedFirst.rawValue))
        let bytes = bgra.withUnsafeBytes { Data($0) }
        guard !FileManager.default.fileExists(atPath:url.path),
              let provider = CGDataProvider(data:bytes as CFData),
              let image = CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,
                                  bytesPerRow:width*4,space:space,bitmapInfo:info,provider:provider,decode:nil,
                                  shouldInterpolate:false,intent:.defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil) else {
            throw StudioError("Choose a fresh results folder for the optional images.")
        }
        CGImageDestinationAddImage(dest,image,nil)
        try requireBrush(CGImageDestinationFinalize(dest),"Could not save brush preview.")
    }

    /// Recover each sample's world position from the actual depth attachment.
    /// The sample fixture has no river markers or scatter geometry.
    func compare(_ grid: TerrainPickingGrid, camera: Camera) throws {
        var hits = 0, sky = 0, disagreement = 0, maximum = 0.0
        let k = min(0.78,0.61*aspect)*camera.zoom
        for y in stride(from:3,to:height,by:9) {
            for x in stride(from:5,to:width,by:11) {
                let point = SIMD2((Double(x)+0.5)/Double(width),(Double(y)+0.5)/Double(height))
                let d = Double(depth[y*width+x])
                let selected = grid.hit(at:point,aspect:aspect,camera:camera)
                if d >= 1 {
                    if selected == nil { sky += 1 } else { disagreement += 1 }
                    continue
                }
                guard let selected else { disagreement += 1; continue }
                let z = (0.5-d)/(0.18-0.105*d)
                let scale = (1-0.105*z)/k
                let u = (2*point.x-1)*scale*aspect
                let v = (1-2*point.y)*scale
                let r = z*cos(camera.pitch)-v*sin(camera.pitch)
                let world = SIMD2(u*cos(camera.yaw)-r*sin(camera.yaw),u*sin(camera.yaw)+r*cos(camera.yaw))
                let recovered = world/Double(TerrainPickingGrid.span)+SIMD2(repeating:0.5)
                maximum = max(maximum,simd_distance(recovered,selected))
                hits += 1
            }
        }
        print("Metal depth",hits,"hits",sky,"misses",disagreement,"coverage disagreements, worst UV",maximum)
        try requireBrush(hits > 700 && sky > 700 && disagreement <= 1 && maximum < 0.0005,"Picking disagrees with the Metal depth attachment.")
    }
}

extension Renderer {
    fileprivate var brushState: BrushFootprint? { footprint }

    private func renderBrush(_ view: MTKView, _ footprint: BrushFootprint?) throws -> Pixels {
        guard let gpu = view.device, let command = queue?.makeCommandBuffer() else { throw StudioError("Missing Metal queue.") }
        func target(_ format: MTLPixelFormat) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:width,height:height,mipmapped:false)
            desc.usage = .renderTarget
            desc.storageMode = .private
            guard let result = gpu.makeTexture(descriptor:desc) else { throw StudioError("Missing render target.") }
            return result
        }
        let color = try target(view.colorPixelFormat), depth = try target(view.depthStencilPixelFormat)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.009,0.013,0.022,1)
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .store
        updateBrush(footprint)
        guard let encoder = command.makeRenderCommandEncoder(descriptor:pass) else { throw StudioError("Missing renderer.") }
        encode(encoder,aspect:Float(aspect))
        let bytes = width*height*4
        guard let read = gpu.makeBuffer(length:bytes*2,options:.storageModeShared),
              let blit = command.makeBlitCommandEncoder() else { throw StudioError("Missing readback.") }
        for (i,t) in [color,depth].enumerated() {
            blit.copy(from:t,sourceSlice:0,sourceLevel:0,sourceOrigin:MTLOrigin(x:0,y:0,z:0),
                      sourceSize:MTLSize(width:width,height:height,depth:1),to:read,destinationOffset:i*bytes,
                      destinationBytesPerRow:width*4,destinationBytesPerImage:bytes)
        }
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        try requireBrush(command.status == .completed,command.error?.localizedDescription ?? "Metal execution failed.")
        let pixels = read.contents().bindMemory(to:UInt32.self,capacity:width*height)
        let values = read.contents().advanced(by:bytes).bindMemory(to:Float.self,capacity:width*height)
        return Pixels(bgra:Array(UnsafeBufferPointer(start:pixels,count:width*height)),
                      depth:Array(UnsafeBufferPointer(start:values,count:width*height)))
    }

    fileprivate func exerciseBrush() throws {
        let view = MTKView()
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        try prepare(view,multisample:false)
        let document = StudioDocument(), undo = UndoManager(), host = NSDocument()
        undo.groupsByEvent = false
        host.undoManager = undo
        document.attachHistory(undo,document:host)
        var initial = Project()
        initial["power"] = 9
        initial["overlay.flow"] = 0
        initial["plateau"] = 0
        document.change(initial,undo:undo,name:"Fixture")
        document.enableHistory()
        let original = document.project
        var cache = TerrainPreviewCache()
        func draw() throws -> TerrainPickingGrid {
            let preview = try Engine.preview(document.project,mode:5,time:0.25,cache:&cache)
            guard let grid = preview.surface else { throw StudioError("Missing brush grid.") }
            try requireBrush(preview.mesh.vertices.count == grid.vertexCount,"Unexpected decorations.")
            upload(preview.mesh,to:view)
            return grid
        }
        let grid = try draw()
        for c in [Camera(),Camera(yaw:-1.32,pitch:0.25,zoom:1.45),Camera(yaw:2.96,pitch:1.4,zoom:1.12)] {
            camera = c
            try renderBrush(view,nil).compare(grid,camera:c)
        }
        camera = Camera(yaw:0.45,pitch:0.86,zoom:1.18)
        let originalView = try renderBrush(view,nil)
        try originalView.save("Terrain")
        var acrossRidge = TerrainStroke()
        for step in 0...60 {
            let t = Double(step)/60
            let p = SIMD2((560+t*300)/Double(width),(482-95*t+30*sin(t*2*Double.pi))/Double(height))
            acrossRidge.extend(to:p,on:grid,aspect:aspect,camera:camera)
        }
        print("Discontinuity test",acrossRidge.path.count,"points, stopped",acrossRidge.stopped)
        try requireBrush(acrossRidge.stopped && !acrossRidge.path.isEmpty,"A large depth jump must stop a stroke.")
        var drag = SurfaceDrag(revision:7,camera:camera,size:viewportSize,brush:.raise,radius:0.058,strength:0.85,orbit:false)
        func mark(_ stroke: TerrainStroke) -> BrushFootprint {
            BrushFootprint(vertexCount:grid.vertexCount,center:stroke.path.last,radius:drag.radius,path:stroke.path)
        }
        var preparation = [Double]()
        for i in 0...60 {
            let start = DispatchTime.now().uptimeNanoseconds
            let t = Double(i)/60
            let p = CGPoint(x:660+t*280,y:375-100*t+30*sin(t*2*Double.pi))
            drag.extend(p,grid:grid,final:i == 60)
            updateBrush(mark(drag.stroke))
            preparation.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
        }
        print("Path points",drag.stroke.path.count,"stopped",drag.stroke.stopped,"pick + mask ms p50",preparation.sorted()[30],"p95",preparation.sorted()[57])
        try requireBrush(!drag.stroke.stopped && drag.stroke.path.count > 16,"Unexpected break in the test stroke.")
        let pending = try renderBrush(view,mark(drag.stroke))
        try pending.save("Stroke")
        let highlight = zip(originalView.bgra,pending.bgra).filter { $0 != $1 }.count
        try requireBrush(highlight > 800 && originalView.depth == pending.depth && document.project == original,
                         "The overlay must be visible and leave geometry and the document unchanged.")
        let clear = try renderBrush(view,nil)
        try requireBrush(clear.bgra == originalView.bgra,"Clearing a cancelled stroke left a trail.")
        try requireBrush(drag.layer(revision:8,size:viewportSize,camera:camera) == nil &&
                         drag.layer(revision:7,size:.zero,camera:camera) == nil &&
                         drag.layer(revision:7,size:viewportSize,camera:Camera()) == nil,"Stale drag was accepted.")
        guard let layer = drag.layer(revision:7,size:viewportSize,camera:camera) else { throw StudioError("Missing layer.") }
        document.addBrush(layer,undo:undo)
        let changed = document.project
        try requireBrush(changed.brushes == [layer],"Expected one undoable stroke.")
        let restored = try Project.read(changed.encoded())
        try requireBrush(restored.brushes == [layer],"Path changed after encoding.")
        _ = try draw()
        let painted = try renderBrush(view,nil)
        try painted.save("Applied")
        let delta = zip(originalView.depth,painted.depth).filter { $0 != $1 }.count
        try requireBrush(delta > 100,"The stroke did not change the terrain.")
        undo.undo()
        _ = try draw()
        let undone = try renderBrush(view,nil)
        try requireBrush(document.project == original && undone.bgra == originalView.bgra && undone.depth == originalView.depth,
                         "Undo did not restore original terrain.")
        undo.redo()
        _ = try draw()
        let redone = try renderBrush(view,nil)
        try requireBrush(document.project == changed && redone.bgra == painted.bgra && redone.depth == painted.depth &&
                         document.historyIssue == nil,"Redo did not restore edited terrain.")
        print("Overlay changed",highlight,"colour pixels. Commit changed",delta,"depth pixels. Undo and redo matched all colour and depth samples.")
    }
}

/// Deliver real AppKit events to the view AppKit hit-tests. An unordered
/// window does not route window-server events, so keep the pressed responder
/// through mouse-up and direct Escape to the actual first responder.
@MainActor private final class BrushInputCheck {
    var camera = Camera(yaw:0.45,pitch:0.86,zoom:1.18)
    var error: String?

    func run() throws {
        let document = StudioDocument()
        let rect = CGRect(origin:.zero,size:viewportSize)
        let window = NSWindow(contentRect:rect,styleMask:.titled,backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        guard let undo = window.undoManager else { throw StudioError("Missing window undo manager.") }
        undo.groupsByEvent = false
        let host = NSDocument()
        host.undoManager = undo
        document.attachHistory(undo,document:host)
        var original = Project()
        original["power"] = 9
        original["overlay.flow"] = 0
        original["plateau"] = 0
        document.change(original,undo:undo,name:"Fixture")
        document.enableHistory()
        let preview = try Engine.preview(original,mode:5,time:0.25)
        guard let grid = preview.surface else { throw StudioError("Missing terrain.") }
        func canvas(revision: Int = 1, ready: Bool = true) -> SurfacePad {
            SurfacePad(document:document,preview:preview,grid:grid,revision:revision,ready:ready,
                       camera:Binding(get:{ self.camera },set:{ self.camera = $0 }),brush:.raise,
                       radius:0.058,strength:0.85,onError:{ self.error = $0 })
        }
        let content = NSHostingView(rootView:canvas())
        content.frame = rect
        window.contentView = content
        func pump(_ seconds: Double = 0.012) {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.current.run(until:Date().addingTimeInterval(seconds))
        }
        pump(0.15)
        func renderer(in view: NSView) -> Renderer? {
            if let renderer = (view as? MTKView)?.delegate as? Renderer { return renderer }
            for child in view.subviews { if let renderer = renderer(in:child) { return renderer } }
            return nil
        }
        guard let stage = renderer(in:content) else { throw StudioError(verbatim:error ?? "Missing native terrain view.") }
        var number = 0
        var pressed: NSView?
        func pointer(_ type: NSEvent.EventType,_ x: Double,_ y: Double,_ flags: NSEvent.ModifierFlags = []) throws {
            number += 1
            let point = CGPoint(x:x,y:viewportSize.height-y)
            guard let event = NSEvent.mouseEvent(with:type,location:point,modifierFlags:flags,
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                context:nil,eventNumber:number,clickCount:1,pressure:type == .leftMouseUp ? 0 : 1) else {
                throw StudioError("Could not create a pointer event.")
            }
            switch type {
            case .mouseMoved: window.contentView?.hitTest(point)?.mouseMoved(with:event)
            case .leftMouseDown:
                pressed = window.contentView?.hitTest(point)
                pressed?.mouseDown(with:event)
            case .leftMouseDragged: pressed?.mouseDragged(with:event)
            case .leftMouseUp: pressed?.mouseUp(with:event); pressed = nil
            default: throw StudioError("Unexpected pointer event.")
            }
            pump()
            try requireBrush(!window.isVisible && error == nil,error ?? "A test window became visible.")
        }
        try pointer(.mouseMoved,660,375)
        let start = grid.hit(at:[660.0/1440,375.0/900],aspect:aspect,camera:camera)
        try requireBrush(start != nil && stage.brushState?.center == start && stage.brushState?.path.isEmpty == true,
                         "Hover did not reach the renderer at the expected point.")
        let initialCamera = camera
        try pointer(.leftMouseDown,660,375)
        for i in 1...15 {
            let t = Double(i)/15
            try pointer(.leftMouseDragged,660+280*t,375-100*t+30*sin(2*Double.pi*t),.option)
        }
        let pending = stage.brushState?.path ?? []
        try requireBrush(pending.count > 16 && pending.first == start && document.project == original &&
                         camera == initialCamera,"A drag should only update the projected trail.")
        try pointer(.leftMouseUp,940,275)
        let edited = document.project
        guard let layers = edited.brushes, layers.count == 1, let layer = layers.first else {
            throw StudioError("Releasing the pointer did not add exactly one layer.")
        }
        try requireBrush(layer.kind == .raise && layer.path.starts(with:pending) && stage.brushState?.path.isEmpty == true,
                         "The applied path differs from the trail.")
        try pointer(.leftMouseDown,940,275)
        try pointer(.leftMouseDragged,880,300)
        guard let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
              timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
              characters:"\u{1B}",charactersIgnoringModifiers:"\u{1B}",isARepeat:false,keyCode:53),
              window.firstResponder === pressed else { throw StudioError("The brush did not get keyboard focus.") }
        window.firstResponder?.keyDown(with:key)
        pump()
        try requireBrush(stage.brushState == nil,"Escape left a brush trail.")
        try pointer(.leftMouseDragged,860,306)
        try pointer(.leftMouseUp,850,308)
        try requireBrush(document.project == edited,"An interrupted drag changed the terrain.")
        try pointer(.leftMouseDown,660,375)
        content.rootView = canvas(revision:2)
        pump()
        try pointer(.leftMouseUp,660,375)
        content.rootView = canvas(revision:2,ready:false)
        pump()
        try pointer(.leftMouseDown,660,375)
        try pointer(.leftMouseUp,660,375)
        content.rootView = canvas(revision:2)
        pump()
        try requireBrush(document.project == edited,"A stale or busy brush was applied.")
        try pointer(.leftMouseDown,900,300,.option)
        try pointer(.leftMouseDragged,938,370)
        try pointer(.leftMouseUp,938,370)
        try requireBrush(abs(camera.yaw-initialCamera.yaw-38*0.008) < 1e-8 &&
                         abs(camera.pitch-initialCamera.pitch-70*0.008) < 1e-8 && document.project == edited,
                         "Option-drag should orbit without applying a stroke.")
        try pointer(.leftMouseDown,2,2)
        try pointer(.leftMouseUp,2,2)
        try requireBrush(document.project == edited && undo.canUndo,"A sky click changed the project.")
        undo.undo()
        try requireBrush(document.project == original && undo.canRedo,"Undo did not restore the project.")
        undo.redo()
        try requireBrush(document.project == edited,"Redo did not restore the applied stroke.")
        try pointer(.leftMouseDown,720,450)
        try pointer(.leftMouseUp,720,450)
        try requireBrush(document.project.brushes?.count == 2 && document.project.brushes?.last?.path.count == 1,
                         "A click should apply one dab.")
        print("Hidden AppKit view passed hover,",layer.path.count,"points, release, Escape, revision, busy, Option, sky, undo, redo and dab.")
        let beforeMap = document.project
        func pad(_ revision: Int, ready: Bool = true, tool: BrushKind = .ramp) -> TerrainPad {
            TerrainPad(document:document,colors:preview.mapColors,revision:revision,ready:ready,
                       brush:tool,radius:0.085,strength:0.8)
        }
        let mapHost = NSHostingView(rootView:pad(1))
        mapHost.frame = rect
        window.contentView = mapHost
        pump(0.1)
        try pointer(.leftMouseDown,501,231)
        try pointer(.leftMouseDragged,720,450)
        window.firstResponder?.keyDown(with:key)
        pump()
        try pointer(.leftMouseUp,939,669)
        try requireBrush(document.project == beforeMap,"Escape applied a map stroke.")
        try pointer(.leftMouseDown,501,231)
        mapHost.rootView = pad(2)
        pump()
        try pointer(.leftMouseUp,939,669)
        mapHost.rootView = pad(2,ready:false)
        pump()
        try pointer(.leftMouseDown,501,231)
        try pointer(.leftMouseUp,939,669)
        try requireBrush(document.project == beforeMap,"A stale or busy map stroke was applied.")
        mapHost.rootView = pad(2)
        pump()

        // Height still limits the square. A narrower window only translates
        // its origin, so a stationary pointer must not paint across the map.
        let cursor = document.history?.cursor
        try pointer(.leftMouseDown,720,450)
        guard let padView = pressed else { throw StudioError("Map did not receive the resize test press.") }
        let initialMap = padView.convert(padView.bounds,to:nil)
        window.setContentSize(CGSize(width:viewportSize.width-160,height:viewportSize.height))
        pump(0.1)
        let movedMap = padView.convert(padView.bounds,to:nil)
        try requireBrush(padView.window === window && movedMap.size == initialMap.size &&
                         abs(movedMap.minX - initialMap.minX + 80) < 0.01,
                         "Width-only resize did not translate the same map square.")
        try pointer(.leftMouseUp,720,450)
        try requireBrush(document.project == beforeMap && document.history?.cursor == cursor,
                         "Moving the map under a stationary pointer committed a stroke.")
        window.setContentSize(viewportSize)
        pump(0.1)
        print("Width-only resize moved the map 80 points without changing its size, terrain or undo history.")

        try pointer(.leftMouseDown,501,231)
        try pointer(.leftMouseDragged,720,450)
        mapHost.rootView = pad(2,tool:.lower)
        pump()
        try pointer(.leftMouseUp,939,669)
        let mapped = document.project
        guard let ramp = mapped.brushes?.last else { throw StudioError("Missing map stroke.") }
        try requireBrush(mapped.brushes?.count == 3 && ramp.kind == .ramp &&
                         ramp.path == [[0.25,0.25],[0.5,0.5],[0.75,0.75]],"Map release endpoint or brush changed.")
        undo.undo()
        try requireBrush(document.project == beforeMap,"Map undo changed more than the stroke.")
        undo.redo()
        try requireBrush(document.project == mapped,"Map redo lost the stroke.")

        var long = MapDrag(revision:3,side:1000,brush:.ramp,radius:0.04,strength:1)
        for row in 0..<10 {
            for x in 0...100 {
                long.extend(CGPoint(x:(row.isMultiple(of:2) ? x : 100-x)*10,y:row*100))
            }
        }
        long.extend(CGPoint(x:2,y:901),final:true)
        let path = long.layer.path
        try requireBrush(path.count == 256 && path.first == [0,0] && path.last == [0.002,0.901],
                         "Long map stroke lost an endpoint.")
        for row in 0..<10 {
            for edge in [0.0,1.0] {
                try requireBrush(path.contains([edge,Double(row)/10]),"Map simplification discarded a corner.")
            }
        }
        var saved = mapped
        saved.brushes?.append(long.layer)
        let reopened = try Project.read(saved.encoded())
        try requireBrush(reopened.brushes?.last == long.layer,"Map brush did not round-trip.")
        guard let raster = TerrainMapBackground.raster(preview.mapColors),
              let bytes = raster.dataProvider?.data, let pixels = CFDataGetBytePtr(bytes) else {
            throw StudioError("Missing terrain map image.")
        }
        try requireBrush(raster.width*raster.height == preview.mapColors.count,"Incorrect map dimensions.")
        for (i,rgb) in preview.mapColors.enumerated() {
            for channel in 0...2 {
                let expected = min(1,max(0,rgb[channel]))
                try requireBrush(abs(Float(pixels[4*i+channel])/255 - expected) <= 0.501/255,
                                 "Map color or orientation changed.")
            }
        }
        print("Map passed press settings, release, Escape, revision, busy, undo, redo, 1011 points →",path.count,
              "with all 20 corners, round-trip and",preview.mapColors.count,"color samples.")
        withExtendedLifetime(host) {}
    }
}

@main struct CheckSurfaceBrush {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        let renderer = Renderer()
        do {
            try renderer.exerciseBrush()
            try BrushInputCheck().run()
            try Renderer().exerciseRelief()
            try Renderer().timeRelief()
        }
        catch {
            print("Surface brush check failed.",error.localizedDescription)
            exit(1)
        }
        withExtendedLifetime(renderer) {}
    }
}
