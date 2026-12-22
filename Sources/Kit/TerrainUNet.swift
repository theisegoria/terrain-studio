import Foundation

/// Train on local solver results, then reuse the fully convolutional weights on larger tiles.
struct TerrainUNet: Codable, Sendable {
    static let tile = 256
    static let overlap = 32
    static let trainingSeeds = [37,78,119,160,201,242,283,324]
    let version: Int
    let kernels: [Data]
    let losses: [Float]
    var parameters: Int { kernels.reduce(0) { $0 + $1.count / 4 } }
    static let cached: Result<Self,Error> = Result { try train(steps:64) }

    static func features(_ h: [UInt16], mask: [Bool], n: Int, x: Int, z: Int, side: Int, project: Project) -> [Float] {
        var tensor = [Float](repeating:0,count:side * side * 12)
        let rain = Float(project["rain"]) / 2, talus = Float(project["talus"])
        let passes = Float(project["iterations"]) / 10
        for row in 0..<side {
            let yy = min(n-1,z+row)
            for col in 0..<side {
                let xx = min(n-1,x+col), i = yy * n + xx
                var offset = 12 * (row * side + col)
                for dz in -1...1 {
                    for dx in -1...1 where dx != 0 || dz != 0 {
                        let j = max(0,min(n-1,yy+dz)) * n + max(0,min(n-1,xx+dx))
                        tensor[offset] = max(-3,min(3,(Float(h[j]) - Float(h[i])) / 300))
                        offset += 1
                    }
                }
                tensor[offset] = rain
                tensor[offset+1] = talus
                tensor[offset+2] = passes
                tensor[offset+3] = mask[i] ? 1 : 0
            }
        }
        return tensor
    }

    static func train(steps: Int) throws -> Self {
        guard (1...2048).contains(steps) else { throw StudioError("Use 1–2048 U-Net training steps.") }
        var samples = [([Float],[Float])]()
        for (index,seed) in trainingSeeds.enumerated() {
            var project = Project()
            project["seed"] = Double(seed)
            project["iterations"] = [4,8,12,6,8,10,8,8][index]
            project["rain"] = [0.6,1.2,1.8,1.8,1.2,0.6,1.2,1.2][index]
            project["talus"] = [0.3,0.56,0.8,0.56,0.8,0.3,0.56,0.56][index]
            project["plateau"] = index % 3 == 1 ? 0.09 : 0
            let n = index < 4 ? 65 : 129
            let terrain = try Landscape(project,size:n,cancellable:false)
            let x = (n-65) * (index % 3) / 2
            let z = (n-65) * ((index + 1) % 3) / 2
            let tile = features(terrain.original,mask:terrain.protected,n:n,x:x,z:z,side:64,project:project)
            let target = (0..<(64 * 64)).map { i -> Float in
                let j = (z + i / 64) * n + x + i % 64
                return (Float(terrain.height[j]) - Float(terrain.original[j])) / 200
            }
            samples.append((tile,target))
        }
        let (weights,losses) = try UNetGraph(side:64).train(samples,steps:steps)
        return Self(version:1,kernels:weights,losses:losses)
    }

    static func load(_ path: String) throws -> Self {
        let model = try JSONDecoder().decode(Self.self,from:Data(contentsOf:URL(fileURLWithPath:path)))
        guard model.version == 1, model.kernels.count == 15, (1...2048).contains(model.losses.count),
              model.kernels.allSatisfy({ $0.withUnsafeBytes { $0.bindMemory(to:Float.self).allSatisfy { abs($0) < 100 } } }) else {
            throw StudioError("Invalid terrain U-Net model.")
        }
        return model
    }

    static func starts(_ n: Int) -> [Int] {
        var positions = [0]
        while let last = positions.last, last + tile < n { positions.append(last + tile - overlap) }
        return positions
    }

    static func feather(_ i: Int, origin: Int, n: Int) -> Float {
        if origin > 0 && i < overlap { return (Float(i)+0.5) / Float(overlap) }
        if origin + tile < n && i >= tile - overlap { return (Float(tile-i)-0.5) / Float(overlap) }
        return 1
    }

    func predict(_ heights: [UInt16], n: Int, project: Project, mask: [Bool]) throws -> [UInt16] {
        if project["iterations"] < 1 { return heights }
        let side = Self.tile
        let graph = try UNetGraph(side:side,weights:kernels)
        let origins = Self.starts(n)
        var residual = [Float](repeating:0,count:heights.count)
        for z in origins {
            for x in origins {
                try Task.checkCancellation()
                try autoreleasepool {
                    let patch = Self.features(heights,mask:mask,n:n,x:x,z:z,side:side,project:project)
                    let delta = try graph.predict(patch)
                    for row in 0..<min(n-z,side) {
                        let weight = Self.feather(row,origin:z,n:n)
                        for col in 0..<min(n-x,side) {
                            let factor = weight * Self.feather(col,origin:x,n:n)
                            residual[(z + row) * n + x + col] += delta[row * side + col] * factor
                        }
                    }
                }
            }
        }
        var result = heights
        for i in result.indices where !mask[i] {
            let cm = Float(heights[i]) + 200 * residual[i]
            result[i] = UInt16(min(65535,max(0,cm.rounded())))
        }
        return result
    }

    func report(_ project: Project, size n: Int) throws -> String {
        let reference = try Landscape(project,size:n)
        let start = Date()
        let predicted = try predict(reference.original,n:n,project:project,mask:reference.protected)
        let seconds = Date().timeIntervalSince(start)
        func rmse(_ sample: [UInt16]) -> Double {
            var squares = 0.0
            for i in sample.indices {
                let diff = Double(sample[i]) - Double(reference.height[i])
                squares += diff * diff
            }
            return sqrt(squares / Double(sample.count))
        }
        let tiles = Self.starts(n).count
        let metrics: [String:Any] = [
            "model":"Terrain U-Net", "parameters":parameters, "steps":losses.count,
            "firstEpochMSE":losses.prefix(8).reduce(0,+) / Float(min(8,losses.count)),
            "lastEpochMSE":losses.suffix(8).reduce(0,+) / Float(min(8,losses.count)),
            "seed":Int(project["seed"]), "width":n, "tiles":tiles * tiles,
            "tileSize":Self.tile, "overlap":Self.overlap,
            "learnedRMSEcm":rmse(predicted), "unmodifiedRMSEcm":rmse(reference.original),
            "predictionSecondsIncludingGraph":seconds,
            "reference":"conservative solver on the same input and resolution"
        ]
        return String(decoding:try JSONSerialization.data(withJSONObject:metrics,options:[.sortedKeys,.prettyPrinted]),as:UTF8.self)
    }

    static func command(_ arguments: [String]) throws -> String {
        if arguments.first == "train-unet", arguments.count == 3 || arguments.count == 5,
           arguments[1] == "--out" {
            let steps: Int
            if arguments.count == 5 {
                guard arguments[3] == "--steps", let count = Int(arguments[4]) else { throw StudioError(verbatim:Engine.help) }
                steps = count
            } else { steps = 64 }
            let model = try train(steps:steps)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
            try encoder.encode(model).write(to:URL(fileURLWithPath:arguments[2]),options:.atomic)
            return try model.report(Project(),size:257)
        }
        if arguments.first == "compare-unet", (2...3).contains(arguments.count) {
            let model = try load(arguments[1])
            let project = arguments.count == 3 ? try Project.read(Data(contentsOf:URL(fileURLWithPath:arguments[2]))) : Project()
            return try model.report(project,size:(1 << Int(project["power"])) + 1)
        }
        throw StudioError(verbatim:Engine.help)
    }
}
