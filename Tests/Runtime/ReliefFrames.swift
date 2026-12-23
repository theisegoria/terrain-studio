// Time the shaded view with the app's own upload and encoding functions, at a
// large window size and with its 4x antialiasing. Nothing is presented, so the
// numbers cover drawing only, not display pacing or input.
extension Renderer {
    fileprivate func timeRelief() throws {
        let w = 2560, h = 1440, frames = 120
        let view = MTKView()
        view.isPaused = true
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        try prepare(view)
        guard let gpu = view.device, let queue else { throw StudioError("Missing Metal queue.") }
        let samples = view.sampleCount
        func target(_ format: MTLPixelFormat, _ count: Int) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:w,height:h,mipmapped:false)
            if count > 1 { desc.textureType = .type2DMultisample; desc.sampleCount = count }
            desc.usage = .renderTarget
            desc.storageMode = .private
            guard let texture = gpu.makeTexture(descriptor:desc) else { throw StudioError("Missing render target.") }
            return texture
        }
        let pass = MTLRenderPassDescriptor(), color = pass.colorAttachments[0]!
        color.texture = try target(view.colorPixelFormat,samples)
        color.loadAction = .clear
        color.clearColor = MTLClearColorMake(0.009,0.013,0.022,1)
        color.storeAction = samples > 1 ? .multisampleResolve : .store
        if samples > 1 { color.resolveTexture = try target(view.colorPixelFormat,1) }
        pass.depthAttachment.texture = try target(view.depthStencilPixelFormat,samples)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        func orbit(_ i: Int) throws -> Double {
            try autoreleasepool {
                let turn = 2*Double.pi*Double(i)/Double(frames)
                camera = TerrainCamera(yaw:0.45+turn,pitch:0.6+0.35*sin(2*turn),zoom:1.03)
                guard let command = queue.makeCommandBuffer(),
                      let encoder = command.makeRenderCommandEncoder(descriptor:pass) else { throw StudioError("Missing renderer.") }
                encode(encoder,aspect:Float(w)/Float(h))
                command.commit()
                command.waitUntilCompleted()
                try requireBrush(command.status == .completed && command.gpuStartTime > 0 && command.gpuEndTime > command.gpuStartTime,
                                 "Metal did not complete or report its times.")
                return (command.gpuEndTime-command.gpuStartTime)*1000
            }
        }
        print("Frame times on \(gpu.name), \(w) x \(h), \(samples) samples, \(frames) frames around one full orbit")
        for name in ["Caldera","Canyon","Highlands","Islands"] {
            var p = try Project.read(Data(contentsOf:URL(fileURLWithPath:"Examples/Landforms/"+name+".terrainproject")))
            p["overlay.flow"] = 0
            p["overlay.protection"] = 0
            for shaded in [false,true] {
                p["overlay.relief"] = shaded ? 1 : 0
                upload(try Engine.preview(p,mode:5,time:0).mesh,to:view)
                try requireBrush((relief != nil) == shaded,"Timed the wrong shading.")
                for i in 0..<12 { _ = try orbit(i*10) }
                var times = [Double]()
                for i in 0..<frames { times.append(try orbit(i)) }
                times.sort()
                let p95 = times[Int(ceil(0.95*Double(frames)))-1]
                print("Frame time",name,shaded ? "relief" : "base",String(format:"GPU ms p50 %.2f p95 %.2f max %.2f",
                    times[(frames-1)/2],p95,times[frames-1]),"triangles",count/3)
                try requireBrush(p95 < 1000.0/60,"Too slow for 60 frames a second. Check on an idle machine.")
            }
        }
    }
}
