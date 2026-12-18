// Compare the production Metal calculation to an independent one-dimensional
// intersection along every wet/dry edge of both visible triangles per cell.
@MainActor private struct BankCheck {
    typealias Record = SIMD4<UInt16>
    private struct Sample {
        let a,b,c,d: Record
        let point: SIMD4<Float>
    }
    private let gpu: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState

    init(_ view: MTKView) throws {
        guard let gpu = view.device, let queue = gpu.makeCommandQueue(),
              let kernel = gpu.makeDefaultLibrary()?.makeFunction(name:"checkBankDepth") else {
            throw StudioError("Missing shoreline check.")
        }
        self.gpu = gpu
        self.queue = queue
        pipeline = try gpu.makeComputePipelineState(function:kernel)
    }

    func extremes() throws {
        // Two disconnected wet corners in the same quad. Each shares the
        // two dry vertices but has its own level and shoreline.
        let low = Record(100,0,125,0), high = Record(550,0,371,0)
        let land = Record(600,0,0,0), peak = Record(.max,0,0,0)
        try verify("Unequal pools",[low,land,peak,high],side:2,unit:1)
        try verify("Maximum transient",[Record(.max,0,.max,0),land,peak,Record(65534,0,1,0)],side:2,unit:1)
        try verify("Maximum reservoir",[Record(0,0,.max,0),land,peak,Record(0,0,65534,0)],side:2,unit:10)
    }

    func verify(_ label: String,_ records: [Record],side: Int,unit: Float) throws {
        var samples = [Sample](), expected = [Double](), mixed = 0
        let corners: [SIMD2<Float>] = [[0,0],[1,0],[0,1],[1,1]]
        let edges = [(0,1,false),(0,2,false),(1,2,false),(1,2,true),(1,3,true),(2,3,true)]
        func level(_ index: Int) -> Int {
            Int(records[index].x)*10 + Int(records[index].z)*Int(unit)
        }
        func otherPool(_ dry: Int,_ wet: Int) -> Bool {
            // Only the north-east and south-west diagonals are mesh edges.
            for (dx,dz) in [(-1,0),(1,0),(0,-1),(0,1),(1,-1),(-1,1)] {
                let x = dry%side+dx, z = dry/side+dz
                guard x>=0, z>=0, x<side, z<side else { continue }
                let k = z*side+x
                if records[k].z > 0 && level(k) != level(wet) { return true }
            }
            return false
        }
        for z in 0..<(side-1) {
            for x in 0..<(side-1) {
                let i = z*side+x
                let indices = [i,i+1,i+side,i+side+1]
                for (u,v,second) in edges {
                    let firstWet = records[indices[u]].z != 0
                    guard firstWet != (records[indices[v]].z != 0) else { continue }
                    let (start,end) = firstWet ? (u,v) : (v,u)
                    let wet = indices[start], dry = indices[end]
                    if otherPool(dry,wet) { mixed += 1 }
                    let water = Double(records[wet].z)*Double(unit)
                    let rise = Double(Int(records[dry].x)-Int(records[wet].x))*10
                    // At a downhill spill, the edge ends with zero water.
                    // On a rising bank it meets the level of this pool first.
                    let slope = max(water,rise)
                    for t in [0,0.125,0.5,0.875,water/slope] {
                        let p = corners[start]+Float(t)*(corners[end]-corners[start])
                        samples.append(Sample(a:records[i],b:records[i+1],c:records[i+side],d:records[i+side+1],
                                              point:SIMD4(p.x,p.y,second ? 1 : 0,unit)))
                        expected.append(water-t*slope)
                    }
                }
            }
        }
        guard !samples.isEmpty else { return }
        let values = try evaluate(samples)
        var worst = 0.0, crossing = 0.0
        for i in expected.indices {
            let error = abs(Double(values[i])-expected[i])
            guard error.isFinite else { throw StudioError("Nonfinite terrain water depth.") }
            worst = max(worst,error)
            if i%5 == 4 { crossing = max(crossing,error) }
        }
        print("Bank",label,"edges",samples.count/5,"unequal",mixed,"peak mm",worst,"crossing mm",crossing)
        try requireBrush(worst < 0.13,"Water depth disagrees with solved bank heights.")
    }

    /// Verify the CPU readout at points inside both triangles and on their
    /// shared diagonal. Include dry cells and the outermost grid corner.
    func verifyProbe(_ label: String,_ field: TerrainRelief) throws {
        let points: [SIMD2<Float>] = [[0.125,0.25],[0.25,0.75],[0.75,0.875],[1,1]]
        let cells = field.side-1, records = field.material
        var worst = 0.0, count = 0, wet = 0
        // Bound the working set even for a large landscape.
        for row in stride(from:0,to:cells,by:32) {
            var samples = [Sample](), expected = [Double]()
            for z in row..<min(row+32,cells) {
                for x in 0..<cells {
                    let i = z*field.side+x
                    for p in points {
                        let uv = SIMD2(Double(x)+Double(p.x),Double(z)+Double(p.y))/Double(cells)
                        guard let reading = field.reading(at:uv) else { throw StudioError("Missing water reading.") }
                        samples.append(Sample(a:records[i],b:records[i+1],c:records[i+field.side],
                                              d:records[i+field.side+1],
                                              point:SIMD4(p.x,p.y,p.x+p.y > 1 ? 1 : 0,field.millimetresPerDepthUnit)))
                        expected.append(reading.depthMM)
                    }
                }
            }
            let values = try evaluate(samples)
            for i in expected.indices {
                guard values[i].isFinite, expected[i].isFinite else { throw StudioError("Nonfinite water reading.") }
                worst = max(worst,abs(max(0,Double(values[i]))-expected[i]))
                if expected[i] > 0 { wet += 1 }
            }
            count += values.count
        }
        print("Depth probe",label,"samples",count,"wet",wet,"peak mm",worst)
        try requireBrush(count == cells*cells*points.count && worst < 0.13,"Depth probe disagrees with the Metal shader.")
    }

    private func evaluate(_ samples: [Sample]) throws -> [Float] {
        let input = samples.withUnsafeBytes { bytes in
            gpu.makeBuffer(bytes:bytes.baseAddress!,length:bytes.count,options:.storageModeShared)
        }
        guard let input, let output = gpu.makeBuffer(length:4*samples.count,options:.storageModeShared),
              let cmd = queue.makeCommandBuffer(), let encoder = cmd.makeComputeCommandEncoder() else {
            throw StudioError("Could not encode the shoreline check.")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(input,offset:0,index:0)
        encoder.setBuffer(output,offset:0,index:1)
        encoder.dispatchThreads(MTLSize(width:samples.count,height:1,depth:1),
                                threadsPerThreadgroup:MTLSize(width:pipeline.threadExecutionWidth,height:1,depth:1))
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        try requireBrush(cmd.status == .completed,"Shoreline compute pass failed.")
        let values = output.contents().bindMemory(to:Float.self,capacity:samples.count)
        return Array(UnsafeBufferPointer(start:values,count:samples.count))
    }
}
