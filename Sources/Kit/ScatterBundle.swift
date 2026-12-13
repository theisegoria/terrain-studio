import Foundation

enum ScatterBundle {
    private struct Member: Codable {
        let path: String
        let bytes: Int
        let crc32: UInt32
    }
    private struct Layer: Codable {
        let id: String
        let count: Int
        let members: [Member]
    }
    private struct Metadata: Codable {
        let schemaVersion: Int
        let tileM: Int
        let rules: ScatterLayer
        let count: Int
        let classCounts: [Int]
        let integratedDensity: Double
    }
    private struct Manifest: Decodable {
        let format, layout, byteOrder: String
        let version, versionMinor, width, height: Int
        let scatter: [Layer]
    }
    private static let suffixes = [".json",".instances.f32",".class.u16",".cell.u32"]

    static func write(_ scatter: [ScatterResult], in folder: URL) throws -> Any {
        let base = folder.appendingPathComponent("scatter",isDirectory:true)
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        var list = [Layer]()
        for layer in scatter {
            try Task.checkCancellation()
            let id = layer.rules.id
            var counts = [Int](repeating:0,count:layer.rules.classes.count)
            var values = [UInt32]()
            values.reserveCapacity(layer.points.count*5)
            for p in layer.points {
                counts[p.classIndex] += 1
                values.append(contentsOf:[Float(p.x).bitPattern,p.y.bitPattern,Float(p.z).bitPattern,
                                          p.yaw.bitPattern,p.scale.bitPattern])
            }
            let metadata = Metadata(schemaVersion:1,tileM:Scatter.tileM,rules:layer.rules,
                                    count:layer.points.count,classCounts:counts,integratedDensity:layer.expected)
            let files = [try encoder.encode(metadata), TerrainWriter.binary(values),
                         TerrainWriter.binary(layer.points.map { UInt16($0.classIndex) }),
                         TerrainWriter.binary(layer.points.map { UInt32($0.cell) })]
            var members = [Member]()
            for (suffix,data) in zip(suffixes,files) {
                let path = "scatter/" + id + suffix
                try data.write(to:folder.appendingPathComponent(path))
                members.append(Member(path:path,bytes:data.count,crc32:TransientWater.checksum(data)))
            }
            list.append(Layer(id:id,count:layer.points.count,members:members))
        }
        return try JSONSerialization.jsonObject(with:encoder.encode(list))
    }

    static func verify(_ folder: URL) throws -> String {
        let decoder = JSONDecoder()
        let manifest = try decoder.decode(Manifest.self,from:Data(contentsOf:folder.appendingPathComponent("manifest.json")))
        let n = manifest.width
        guard manifest.format == "terrain", manifest.version == 1, (2...3).contains(manifest.versionMinor),
              (2...4097).contains(n), manifest.height == n, manifest.byteOrder == "little",
              manifest.layout == "row-major-zx", (1...8).contains(manifest.scatter.count),
              Set(manifest.scatter.map(\.id)).count == manifest.scatter.count else {
            throw StudioError("Expected a terrain 1.2 or 1.3 scatter manifest.")
        }
        func load(_ name: String, count: Int) throws -> Data {
            let file = folder.appendingPathComponent(name)
            let attrs = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true, attrs.fileSize == count else {
                throw StudioError("Incorrect member length or type: " + name)
            }
            let data = try Data(contentsOf:file)
            guard data.count == count else { throw StudioError("Scatter member changed during validation.") }
            return data
        }
        let attributes = try folder.appendingPathComponent("scatter").resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
            throw StudioError("Expected a regular scatter directory.")
        }
        let ground = try load("height.u16",count:n*n*2)
        func word(_ data: Data, _ i: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian:$0.loadUnaligned(fromByteOffset:i*4,as:UInt32.self)) }
        }
        var total = 0
        for layer in manifest.scatter {
            guard ScatterLayer.validID(layer.id), (0...1_000_000-total).contains(layer.count),
                  layer.members.count == suffixes.count else { throw StudioError("Invalid scatter layer or count.") }
            total += layer.count
            let lengths = [layer.members[0].bytes,layer.count*20,layer.count*2,layer.count*4]
            guard (1...24_000_000).contains(lengths[0]) else { throw StudioError("Invalid scatter metadata length.") }
            let data = try layer.members.enumerated().map { i, member in
                guard member.path == "scatter/"+layer.id+suffixes[i], member.bytes == lengths[i] else {
                    throw StudioError("Invalid scatter member path or stride.")
                }
                let bytes = try load(member.path,count:member.bytes)
                guard TransientWater.checksum(bytes) == member.crc32 else { throw StudioError("Scatter CRC failed: " + member.path) }
                return bytes
            }
            let meta = try decoder.decode(Metadata.self,from:data[0])
            try ScatterLayer.validate([meta.rules])
            guard meta.schemaVersion == 1, meta.tileM == Scatter.tileM, meta.count == layer.count,
                  meta.rules.id == layer.id, meta.rules.enabled else { throw StudioError("Inconsistent scatter metadata.") }
            var counts = [Int](repeating:0,count:meta.rules.classes.count)
            for i in 0..<layer.count {
                let id = Int(data[2][i*2]) | Int(data[2][i*2+1]) << 8
                let cell = Int(word(data[3],i))
                guard counts.indices.contains(id), cell < n*n, cell%n < n-1, cell/n < n-1 else {
                    throw StudioError("Invalid scatter class or support sample.")
                }
                let item = meta.rules.classes[id]
                let y = Int(ground[cell*2]) | Int(ground[cell*2+1]) << 8
                func value(_ offset: Int) -> Float { Float(bitPattern:word(data[1],i*5+offset)) }
                guard value(0) == Float(cell%n), value(2) == Float(cell/n), value(1) == Float(y)/100,
                      value(3) >= Float(item.minYawDegrees * .pi / 180), value(3) <= Float(item.maxYawDegrees * .pi / 180),
                      value(4) >= Float(item.minScale), value(4) <= Float(item.maxScale) else {
                    throw StudioError("Invalid scatter transform or support height.")
                }
                counts[id] += 1
            }
            guard counts == meta.classCounts else { throw StudioError("Scatter class counts disagree.") }
        }
        return "Verified \(total) instances across \(manifest.scatter.count) scatter layers."
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count >= 4, args.count.isMultiple(of:2) else { throw StudioError(Engine.help) }
        var project = try Project.read(Data(contentsOf:URL(fileURLWithPath:args[1])))
        var options = [String:String]()
        for i in stride(from:2,to:args.count,by:2) {
            guard options.updateValue(args[i+1],forKey:args[i]) == nil else { throw StudioError(Engine.help) }
        }
        guard let path = options.removeValue(forKey:"--out") else { throw StudioError(Engine.help) }
        let destination = URL(fileURLWithPath:path)
        var layers = project.scatterLayers ?? [ScatterLayer()]
        if let path = options.removeValue(forKey:"--rules") {
            layers = try JSONDecoder().decode([ScatterLayer].self,from:Data(contentsOf:URL(fileURLWithPath:path)))
        }
        guard !layers.isEmpty else { throw StudioError("Provide at least one scatter layer.") }
        for (flag,raw) in options {
            switch flag {
            case "--seed":
                guard let seed = UInt32(raw) else { throw StudioError(Engine.help) }
                layers[0].seed = seed
            case "--density", "--clustering", "--max-slope", "--setback-m":
                guard let number = Double(raw) else { throw StudioError(Engine.help) }
                switch flag {
                case "--density": layers[0].densityPerHectare = number
                case "--clustering": layers[0].clustering = number
                case "--max-slope": layers[0].maxSlopeDegrees = number
                default: layers[0].riverSetbackM = number
                }
            case "--max-water-mm":
                guard let depth = UInt16(raw) else { throw StudioError(Engine.help) }
                layers[0].maxDepthMM = depth
            case "--mask", "--density-map":
                let data = try Data(contentsOf:URL(fileURLWithPath:raw))
                if flag == "--mask" { layers[0].userMask = data }
                else { layers[0].densityMap = data }
            default: throw StudioError(Engine.help)
            }
        }
        try ScatterLayer.validate(layers)
        guard layers.contains(where:\.enabled) else { throw StudioError("Enable at least one scatter layer.") }
        project.scatterLayers = layers
        if destination.pathExtension == Studio.projectExtension {
            try project.encoded().write(to:destination,options:.withoutOverwriting)
            return "Saved \(layers.count) scatter layers in \(destination.lastPathComponent)."
        }
        try Engine.export(project,to:destination)
        return try verify(destination)
    }
}
