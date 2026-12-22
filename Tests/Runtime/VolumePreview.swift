
// Appended in scratch to a byte-for-byte copy of App/Viewport.swift.
// This file has access to the original Renderer private members in that file.
import Foundation

private func requireOK(_ value: Bool, _ message: String) throws {
    guard value else { throw StudioError(verbatim:message) }
}

private func nowNS() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
private func msSince(_ start: UInt64) -> Double { Double(nowNS()-start)/1_000_000 }
private func pretty(_ x: Double) -> String { String(format:"%.3f",x) }

private struct Frame {
    let wall, gpu: Double
    static func report(_ name: String, _ frames: [Frame]) {
        func describe(_ t: [Double]) -> String {
            let values = t.sorted()
            func percentile(_ p: Double) -> Double { values[Int(ceil(p*Double(values.count)))-1] }
            return "p50=\(pretty(percentile(0.50))) p95=\(pretty(percentile(0.95))) p99=\(pretty(percentile(0.99))) max=\(pretty(values.last!)) avg=\(pretty(t.reduce(0,+)/Double(t.count))) misses16.67=\(t.filter{$0 > 1000/60}.count)"
        }
        print("\(name) n=\(frames.count) ms wall \(describe(frames.map(\.wall)))")
        print("\(name) n=\(frames.count) ms gpu  \(describe(frames.map(\.gpu)))")
    }
}

extension Renderer {
    fileprivate func probe(_ preview: StudioKit.Preview) throws {
        let w = 2560, h = 1440
        let view = MTKView()
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColorMake(0.009, 0.013, 0.022, 1)
        let start = nowNS()
        try prepare(view)
        let setup = msSince(start)
        guard let gpu = view.device, let queue, pipeline != nil, depthState != nil else {
            throw StudioError("Missing Metal renderer.")
        }
        let samples = view.sampleCount
        print("device=\(gpu.name) size=\(w)x\(h) samples=\(samples) BGRA8 sRGB depth32Float os=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        let uploadStart = nowNS()
        upload(preview.mesh,to:view)
        let uploadMS = msSince(uploadStart)
        guard count > 0, let buffer = vertices, count == preview.mesh.vertices.count else {
            throw StudioError("Missing vertex upload.")
        }
        print("prepareMS=\(pretty(setup)) uploadOnceMS=\(pretty(uploadMS)) bytes=\(buffer.length) triangles=\(count/3)")
        func make(_ format: MTLPixelFormat, multi: Bool = false) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:format,width:w,height:h,mipmapped:false)
            if multi && samples > 1 {
                d.textureType = .type2DMultisample
                d.sampleCount = samples
            }
            d.storageMode = multi ? .private : .shared
            d.usage = .renderTarget
            guard let target = gpu.makeTexture(descriptor:d) else { throw StudioError("Unable to allocate a render target.") }
            return target
        }
        let target = try make(view.colorPixelFormat)
        let pass = MTLRenderPassDescriptor()
        if samples > 1 {
            pass.colorAttachments[0].texture = try make(view.colorPixelFormat,multi:true)
            pass.colorAttachments[0].resolveTexture = target
            pass.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].storeAction = .store
        }
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = view.clearColor
        pass.depthAttachment.texture = try make(view.depthStencilPixelFormat,multi:true)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        func render(_ position: Camera) throws -> Frame {
            try autoreleasepool {
                let t = nowNS()
                camera = position
                guard let cb = queue.makeCommandBuffer(), let encoder = cb.makeRenderCommandEncoder(descriptor:pass) else {
                    throw StudioError("Failed encoding.")
                }
                encode(encoder,aspect:Float(w)/Float(h))
                cb.commit()
                cb.waitUntilCompleted()
                let wall = msSince(t)
                guard cb.status == .completed, cb.gpuStartTime > 0, cb.gpuEndTime > cb.gpuStartTime else {
                    throw StudioError("Metal did not complete or report GPU timestamps.")
                }
                return Frame(wall:wall,gpu:(cb.gpuEndTime-cb.gpuStartTime)*1000)
            }
        }
        var hashes = Set<UInt64>()
        var bluePeak = 0, warmPeak = 0
        func inspect(_ name: String) throws -> UInt64 {
            var pixels = [UInt32](repeating:0,count:w*h)
            pixels.withUnsafeMutableBytes { out in
                target.getBytes(out.baseAddress!,bytesPerRow:w*4,from:MTLRegionMake2D(0,0,w,h),mipmapLevel:0)
            }
            var hash = UInt64(14695981039346656037)
            var blue = 0, warm = 0, opaque = 0, coverage = 0
            let bg = pixels[0]
            for p in pixels {
                hash = (hash ^ UInt64(p)) &* 1099511628211
                if p>>24 == 255 { opaque += 1 }
                if p == bg { continue }
                coverage += 1
                let b = Int(p&255), g = Int((p>>8)&255), r = Int((p>>16)&255)
                if r > 64 && b > g+2 && g > r+4 && b > r+10 { blue += 1 }
                if b > 42 && r > g+5 && g > b+5 { warm += 1 }
            }
            bluePeak = max(bluePeak,blue)
            warmPeak = max(warmPeak,warm)
            print("\(name) pixels=\(coverage)/\(w*h) blue=\(blue) warm=\(warm) opaque=\(opaque) checksum=\(String(hash,radix:16))")
            try requireOK(coverage > w*h/100 && coverage < w*h && opaque == pixels.count, "Invalid pixel coverage or alpha.")
            return hash
        }
        let first = try render(Camera())
        print("firstFrameMS wall=\(pretty(first.wall)) gpu=\(pretty(first.gpu))")
        for _ in 0..<12 { _ = try render(Camera()) }
        print("12 warmups excluded. One upload. Wall covers camera, command encoding, commit and completion wait. GPU timestamps in command buffer. No drawable, window, readback or presentation in timings.")
        let angles = [Camera(),Camera(yaw:1.88,pitch:0.20,zoom:1.07),Camera(yaw:3.79,pitch:0.78,zoom:1.12),Camera(yaw:5.31,pitch:1.13,zoom:1.04)]
        var fixed = [Frame]()
        for (i,a) in angles.enumerated() {
            let name = "view\(i) yaw=\(pretty(a.yaw)) pitch=\(pretty(a.pitch)) zoom=\(pretty(a.zoom))"
            var f = [Frame]()
            for _ in 0..<60 { f.append(try render(a)) }
            Frame.report(name,f)
            let digest = try inspect("view\(i)")
            hashes.insert(digest)
            if i == 0 {
                _ = try render(a)
                try requireOK(try inspect("repeat0") == digest, "Static frame changed on redraw.")
            }
            fixed += f
        }
        try requireOK(hashes.count == angles.count && bluePeak > 40 && warmPeak > 40, "Camera movement or visible material check failed.")
        var orbit = [Frame]()
        for i in 0..<240 {
            let t = 2*Double.pi*Double(i)/240
            let a = Camera(yaw:Studio.yaw+t,pitch:0.6+0.35*sin(2*t),zoom:1.03)
            orbit.append(try render(a))
        }
        try requireOK(vertices === buffer,"The GPU buffer changed.")
        Frame.report("fixed-combined",fixed)
        Frame.report("orbit",orbit)
        // Separately pace three seconds of camera changes. Count actual command
        // completions against absolute deadlines, including scheduler wake-up lag.
        var paced = [Frame](), late = 0
        let startNS = nowNS()
        for n in 0..<180 {
            let schedule = startNS + UInt64(n)*1_000_000_000/60
            let deadline = startNS + UInt64(n+1)*1_000_000_000/60
            let current = nowNS()
            if current < schedule { Thread.sleep(forTimeInterval:Double(schedule-current)/1e9) }
            let t = 2*Double.pi*Double(n)/180
            paced.append(try render(Camera(yaw:Studio.yaw+t,pitch:0.6+0.35*sin(2*t),zoom:1.03)))
            if nowNS() > deadline { late += 1 }
        }
        let elapsed = msSince(startNS)
        Frame.report("paced-orbit",paced)
        print("60 Hz offscreen schedule: \(180-late)/180 on time. Elapsed at last GPU completion \(pretty(elapsed)) ms.")
        print("PASS. Camera-only offscreen draws. No measurement of input latency, SwiftUI, display pacing or interactive editing.")
    }
}

@main private enum Probe {
    @MainActor static func main() {
        do {
            let base = URL(fileURLWithPath:"Examples",isDirectory:true)
            var p = try Project.read(Data(contentsOf:base.appendingPathComponent("Sample.terrainproject")))
            let name = CommandLine.arguments.dropFirst().first ?? "ThreeCaves"
            guard ["Caves","ThreeCaves"].contains(name) else { throw StudioError("Unknown cave fixture.") }
            print("Fixture \(name).json")
            p.volume = try JSONDecoder().decode(VolumeStack.self,from:Data(contentsOf:base.appendingPathComponent(name+".json")))
            let t = nowNS()
            let preview = try Engine.volumePreview(p)
            let duration = msSince(t)
            print("volumePreviewMS=\(pretty(duration)) complete Export-equivalent solve, sparse field, surface extraction, colours, preview mesh and metrics")
            print(preview.metrics.map { $0.0+"="+$0.1 }.joined(separator:" "))
            let expected = name == "Caves" ? 265876 : 273572
            try requireOK(preview.mesh.vertices.count == expected*3,"Unexpected cave geometry.")
            try Renderer().probe(preview)
        } catch {
            print("FAIL \(error.localizedDescription)")
            exit(1)
        }
    }
}
