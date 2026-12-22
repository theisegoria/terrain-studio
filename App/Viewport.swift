import MetalKit
import SwiftUI
import StudioKit

typealias Camera = TerrainCamera

struct BrushFootprint: Equatable {
    let vertexCount: Int
    let center: SIMD2<Double>?
    let radius: Double
    let path: [SIMD2<Double>]
}

/// Append just the new capsules of the in-progress stroke. The small mask is
/// feedback only. Documents and exports use the original, unquantized path.
private struct BrushTrail {
    static let width = 512
    var pixels = [UInt8](repeating:0,count:width*width)
    var path: [SIMD2<Double>] = []
    var radius = 0.0

    mutating func update(_ brush: BrushFootprint, device: MTLDevice) -> MTLTexture? {
        if brush.radius != radius || !brush.path.starts(with:path) {
            self = BrushTrail()
        }
        radius = brush.radius
        let size = Self.width
        let r = radius*Double(size)
        for p in brush.path.dropFirst(path.count) {
            let start = (path.last ?? p)*Double(size)
            let end = p*Double(size), d = end-start
            let norm = max(1e-12,simd_length_squared(d))
            let x0 = max(0,Int(floor(min(start.x,end.x)-r)))
            let x1 = min(size,Int(ceil(max(start.x,end.x)+r)))
            let y0 = max(0,Int(floor(min(start.y,end.y)-r)))
            let y1 = min(size,Int(ceil(max(start.y,end.y)+r)))
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let v = SIMD2(Double(x)+0.5,Double(y)+0.5)-start
                    let nearest = d*min(1,max(0,simd_dot(v,d)/norm))
                    let weight = max(0,1-simd_length(v-nearest)/r)
                    let i = y*size+x
                    pixels[i] = max(pixels[i],UInt8(255*weight*weight*(3-2*weight)))
                }
            }
            path.append(p)
        }
        // An earlier texture can still be in flight on the GPU.
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:size,height:size,mipmapped:false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor:desc) else { return nil }
        pixels.withUnsafeBytes { data in
            texture.replace(region:MTLRegionMake2D(0,0,size,size),mipmapLevel:0,
                            withBytes:data.baseAddress!,bytesPerRow:size)
        }
        return texture
    }
}

struct Viewport: NSViewRepresentable {
    let mesh: Mesh
    let revision: Int
    let camera: Camera
    var footprint: BrushFootprint? = nil
    let onError: @MainActor (String) -> Void

    func makeCoordinator() -> Renderer { Renderer() }
    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColorMake(0.009, 0.013, 0.022, 1)
        do {
            try context.coordinator.prepare(view)
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in onError(message) }
        }
        return view
    }
    func updateNSView(_ view: MTKView, context: Context) {
        let renderer = context.coordinator
        if renderer.revision != revision {
            renderer.upload(mesh, to: view)
            renderer.revision = revision
        }
        renderer.camera = camera
        renderer.updateBrush(footprint)
        view.needsDisplay = true
    }
}

@MainActor final class Renderer: NSObject, MTKViewDelegate {
    var camera = Camera()
    var revision = -1
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var reliefPipeline: MTLRenderPipelineState?
    private struct ReliefTextures {
        let light, material: MTLTexture
        let count: Int
        let groundScale, depthUnit: Float
    }
    private var relief: ReliefTextures?
    private var vertices: MTLBuffer?
    private var depthState: MTLDepthStencilState?
    private var count = 0
    private var footprint: BrushFootprint?
    private var trail: BrushTrail?
    private var trailTexture: MTLTexture?
    private var blank: MTLTexture?

    func updateBrush(_ value: BrushFootprint?) {
        guard value != footprint else { return }
        if let value, !value.path.isEmpty, let device = queue?.device {
            if trail == nil { trail = BrushTrail() }
            if value.path != footprint?.path || value.radius != footprint?.radius {
                trailTexture = trail?.update(value,device:device)
            }
        } else {
            trailTexture = nil
            trail = nil
        }
        footprint = value
    }

    func prepare(_ view: MTKView, multisample: Bool = true) throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let library = gpu.makeDefaultLibrary() else { throw StudioError("Metal is unavailable on this Mac.") }
        self.queue = queue
        let empty = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.r8Unorm,width:1,height:1,mipmapped:false)
        empty.storageMode = .shared
        empty.usage = .shaderRead
        guard let pixel = gpu.makeTexture(descriptor:empty) else { throw StudioError("Could not create the brush texture.") }
        var zero: UInt8 = 0
        pixel.replace(region:MTLRegionMake2D(0,0,1,1),mipmapLevel:0,withBytes:&zero,bytesPerRow:1)
        blank = pixel
        view.device = gpu
        view.sampleCount = multisample && gpu.supportsTextureSampleCount(4) ? 4 : 1
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "sceneVertex")
        desc.fragmentFunction = library.makeFunction(name: "sceneFragment")
        desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
        desc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
        desc.rasterSampleCount = view.sampleCount
        pipeline = try gpu.makeRenderPipelineState(descriptor: desc)
        if let fragment = library.makeFunction(name:"reliefFragment") {
            desc.fragmentFunction = fragment
            reliefPipeline = try? gpu.makeRenderPipelineState(descriptor:desc)
        }
        let z = MTLDepthStencilDescriptor()
        z.depthCompareFunction = .less
        z.isDepthWriteEnabled = true
        depthState = gpu.makeDepthStencilState(descriptor: z)
        if multisample { view.delegate = self }
    }

    func upload(_ mesh: Mesh, to view: MTKView) {
        count = mesh.vertices.count
        vertices = mesh.vertices.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress, bytes.count > 0 else { return nil }
            return view.device?.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
        }
        uploadRelief(mesh.relief) { view.device?.makeTexture(descriptor:$0) }
    }

    // Failure of either optional allocation must also discard any textures
    // belonging to the last generation. The original mesh remains drawable.
    private func uploadRelief(_ field: TerrainRelief?, allocate: (MTLTextureDescriptor) -> MTLTexture?) {
        relief = nil
        guard reliefPipeline != nil, let field,field.vertexCount <= count else { return }
        let side = field.side
        func make<T>(_ format: MTLPixelFormat, _ values: [SIMD4<T>]) -> MTLTexture? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:side,height:side,mipmapped:false)
            desc.storageMode = .shared
            desc.usage = .shaderRead
            guard let texture = allocate(desc), values.count == side*side else { return nil }
            values.withUnsafeBytes { bytes in
                texture.replace(region:MTLRegionMake2D(0,0,side,side),mipmapLevel:0,
                                withBytes:bytes.baseAddress!,bytesPerRow:side*MemoryLayout<SIMD4<T>>.stride)
            }
            return texture
        }
        guard let light = make(.rgba16Float,field.normalLight),
              let material = make(.rgba16Uint,field.material) else { return }
        relief = ReliefTextures(light:light,material:material,count:field.vertexCount,
                                groundScale:field.groundScale,depthUnit:field.millimetresPerDepthUnit)
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.needsDisplay = true }
    func draw(in view: MTKView) {
        let size = view.drawableSize
        guard size.width > 0, size.height > 0, let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encode(encoder, aspect: Float(size.width / size.height))
        command.present(drawable)
        command.commit()
    }

    private func encode(_ encoder: MTLRenderCommandEncoder, aspect: Float) {
        if let vertices, let pipeline, count > 0 {
            var uniforms = SIMD4<Float>(Float(camera.yaw), Float(camera.pitch), Float(camera.zoom), aspect)
            encoder.setDepthStencilState(depthState)
            encoder.setVertexBuffer(vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            let center = footprint?.center ?? SIMD2(repeating:-10)
            var grid = SIMD2<Float>(Float(footprint?.vertexCount ?? 0), 1/TerrainPickingGrid.span)
            var brush = SIMD4<Float>(Float(center.x),Float(center.y),Float(footprint?.radius ?? 0),
                                     trailTexture == nil ? 0 : 1)
            encoder.setVertexBytes(&grid,length:MemoryLayout<SIMD2<Float>>.stride,index:2)
            encoder.setFragmentBytes(&brush,length:MemoryLayout<SIMD4<Float>>.stride,index:0)
            encoder.setFragmentTexture(trailTexture ?? blank,index:0)
            var start = 0
            if let relief,let reliefPipeline {
                var units = SIMD3<Float>(sin(uniforms.y),relief.groundScale,relief.depthUnit)
                encoder.setRenderPipelineState(reliefPipeline)
                encoder.setFragmentTexture(relief.light,index:1)
                encoder.setFragmentTexture(relief.material,index:2)
                encoder.setFragmentBytes(&units,length:MemoryLayout<SIMD3<Float>>.stride,index:1)
                encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:relief.count)
                start = relief.count
            }
            // River lines, scatter markers and the diagnostic views always
            // use their original colours, normals and draw order.
            if start < count {
                encoder.setRenderPipelineState(pipeline)
                encoder.drawPrimitives(type:.triangle,vertexStart:start,vertexCount:count-start)
            }
        }
        encoder.endEncoding()
    }

    // test.sh checks the Debug app and release.sh the app inside the disk image.
    // A background -g launch may never acquire a drawable. Exercise the same vertex buffer,
    // shaders and encoding path in a texture and inspect its contents after GPU completion.
    static func verifySample(_ snapshot: Project) {
        guard let receipt = ProcessInfo.processInfo.environment["STUDIO_SMOKE_RESULT"] else { return }
        let sample = URL(fileURLWithPath: receipt).deletingLastPathComponent().appendingPathComponent("Sample.terrainproject")
        let result: String
        do {
            let expected = try Project.read(Data(contentsOf: sample))
            guard expected == snapshot else { return }
            let preview = try snapshot.volume?.active.isEmpty == false
                ? Engine.volumePreview(snapshot) : Engine.preview(snapshot,mode:0,time:0.25)
            let renderer = Renderer()
            let triangles = try renderer.verify(preview.mesh)
            result = "Sample: Metal frame completed (\(triangles) triangles, offscreen pixel check)\n"
        } catch {
            result = "Sample failed: \(error.localizedDescription)\n"
        }
        try? String(ProcessInfo.processInfo.processIdentifier).write(toFile: receipt + ".pid", atomically: true, encoding: .utf8)
        try? result.write(toFile: receipt, atomically: true, encoding: .utf8)
        // The script started this process for the copied sample only. AppKit can
        // defer quit requests made during document loading indefinitely.
        exit(result.hasPrefix("Sample: Metal frame completed") ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    private func verify(_ mesh: Mesh) throws -> Int {
        let view = MTKView()
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        try prepare(view, multisample: false)
        upload(mesh, to: view)
        let size = 512
        func target(_ format: MTLPixelFormat, _ storage: MTLStorageMode) throws -> MTLTexture {
            let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
            spec.storageMode = storage
            spec.usage = .renderTarget
            guard let texture = view.device?.makeTexture(descriptor: spec) else {
                throw StudioError("Could not allocate the Metal test target.")
            }
            return texture
        }
        let color = try target(view.colorPixelFormat, .shared)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float, .private)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard count > 0, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw StudioError("Could not encode the Metal test frame.")
        }
        encode(encoder, aspect: 1)
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw StudioError("GPU completion failed.") }
        var pixels = [UInt32](repeating: 0, count: size*size)
        pixels.withUnsafeMutableBytes { dst in
            color.getBytes(dst.baseAddress!, bytesPerRow: 4*size, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        guard pixels.filter({ $0 & 0xffffff != 0 }).count > 1000 else {
            throw StudioError("The scene did not cover enough pixels.")
        }
        return count / 3
    }
}
