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

    private static func encoded(_ layer: ScatterResult, encoder: JSONEncoder) throws -> [Data] {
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
        return [try encoder.encode(metadata), TerrainWriter.binary(values),
                     TerrainWriter.binary(layer.points.map { UInt16($0.classIndex) }),
                     TerrainWriter.binary(layer.points.map { UInt32($0.cell) })]
    }

    static func owns(_ path: String) -> Bool {
        path.hasPrefix("scatter/") && suffixes.contains { path.hasSuffix($0) }
    }

    /// Only a previously exported layer can make a file in scatter/ replaceable.
    /// A suffix alone cannot distinguish a user's JSON from layer metadata.
    static func exportedPaths(in data: Data) -> Set<String>? {
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.format == "terrain", manifest.version == 1, (2...3).contains(manifest.versionMinor),
              (1...8).contains(manifest.scatter.count) else { return nil }
        var result = Set<String>(), total = 0
        for layer in manifest.scatter {
            guard (try? validate(layer, total: &total)) != nil else { return nil }
            let paths = layer.members.map(\.path)
            guard result.isDisjoint(with: paths) else { return nil }
            result.formUnion(paths)
        }
        return result
    }

    private static func validate(_ layer: Layer, total: inout Int) throws {
        guard ScatterLayer.validID(layer.id), (0...1_000_000-total).contains(layer.count),
              layer.members.count == suffixes.count else { throw StudioError("Invalid scatter layer or count.") }
        let lengths = [layer.members[0].bytes,layer.count*20,layer.count*2,layer.count*4]
        guard (1...24_000_000).contains(lengths[0]) else { throw StudioError("Invalid scatter metadata length.") }
        for (i, member) in layer.members.enumerated() {
            guard member.path == "scatter/"+layer.id+suffixes[i], member.bytes == lengths[i] else {
                throw StudioError("Invalid scatter member path or stride.")
            }
        }
        total += layer.count
    }

    static func write(_ scatter: [ScatterResult], in folder: URL) throws -> Any {
        let base = folder.appendingPathComponent("scatter",isDirectory:true)
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        var list = [Layer]()
        for layer in scatter {
            try Task.checkCancellation()
            let id = layer.rules.id
            let files = try encoded(layer,encoder:encoder)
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
                throw StudioError("Incorrect member length or type: \(name)")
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
            try validate(layer, total: &total)
            let data = try layer.members.map { member in
                let bytes = try load(member.path,count:member.bytes)
                guard TransientWater.checksum(bytes) == member.crc32 else { throw StudioError("Scatter CRC failed: \(member.path)") }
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

    /// Compare the editor path with an independent full scatter solve. Time only
    /// placement (including physical masks) and compare all four shipping records.
    static func refresh(_ args: [String]) throws -> String {
        guard args.count == 3 || (args.count == 5 && args[3] == "--runs"),
              let runs = Int(args.count == 3 ? "1" : args[4]), (1...21).contains(runs), !runs.isMultiple(of:2) else {
            throw StudioError("Use scatter-refresh before.terrainproject after.terrainproject [--runs odd-count-from-1-to-21].")
        }
        func source(_ path: String) throws -> (Landscape, TransientWater?, [ScatterLayer]) {
            let p = try Project.read(Data(contentsOf:URL(fileURLWithPath:path)))
            guard !p.activeScatter.isEmpty else { throw StudioError("Enable a scatter layer in both projects.") }
            let map = try Landscape(p,size:(1 << Int(p["power"]))+1)
            let water = p["waterEnabled"] == 1 ? try TransientWater(map,project:p) : nil
            return (map,water,p.activeScatter)
        }
        func initial() throws -> ScatterPreviewCache {
            let (map,water,layers) = try source(args[1])
            var cache = ScatterPreviewCache()
            _ = try Scatter.update(map,water:water,layers:layers,cache:&cache)
            return cache
        }
        let before = try initial()
        let (map,water,layers) = try source(args[2])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        var incremental = [Double](), full = [Double]()
        var next = before
        var verifiedBytes = 0, instances = 0
        for trial in 0..<runs {
            try Task.checkCancellation()
            next = before
            func measure(_ body: () throws -> [ScatterResult], _ samples: inout [Double]) throws -> [ScatterResult] {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try body()
                samples.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
                return result
            }
            var fromScratch = [ScatterResult](), refreshed = [ScatterResult]()
            for step in 0..<2 {
                if (trial+step).isMultiple(of:2) {
                    fromScratch = try measure({ try Scatter.generate(map,water:water,layers:layers) },&full)
                } else {
                    refreshed = try measure({ try Scatter.update(map,water:water,layers:layers,cache:&next) },&incremental)
                }
            }
            guard fromScratch.count == layers.count, refreshed.count == layers.count else {
                throw StudioError("Scatter refresh produced a different layer count.")
            }
            verifiedBytes = 0
            for i in layers.indices {
                let expected = try encoded(fromScratch[i],encoder:encoder)
                let actual = try encoded(refreshed[i],encoder:encoder)
                for j in suffixes.indices {
                    guard expected[j] == actual[j] else {
                        throw StudioError("Scatter refresh differs in \(layers[i].id + suffixes[j])")
                    }
                    verifiedBytes += actual[j].count
                }
            }
            instances = refreshed.reduce(0) { $0 + $1.points.count }
        }
        let report: [String:Any] = [
            "width":map.n, "tileMetres":Scatter.tileM, "tiles":next.tileCount,
            "regenerated":next.regenerated.sorted(), "spacingChecked":next.reconciled.sorted(),
            "instances":instances, "equalBytesPerRun":verifiedBytes, "layers":layers.count,
            "fullMS":full, "refreshMS":incremental,
            "fullMedianMS":full.sorted()[runs/2], "refreshMedianMS":incremental.sorted()[runs/2]
        ]
        let data = try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys])
        return String(decoding:data,as:UTF8.self)
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count >= 4, args.count.isMultiple(of:2) else { throw StudioError(verbatim:Engine.help) }
        let source = URL(fileURLWithPath:args[1])
        var history = try HistoryTimeline(data:Data(contentsOf:source),tool:Studio.cli)
        let original = try Project.read(history.current)
        var project = original
        var options = [String:String]()
        for i in stride(from:2,to:args.count,by:2) {
            guard options.updateValue(args[i+1],forKey:args[i]) == nil else { throw StudioError(verbatim:Engine.help) }
        }
        guard let path = options.removeValue(forKey:"--out") else { throw StudioError(verbatim:Engine.help) }
        let destination = URL(fileURLWithPath:path)
        var layers = project.scatterLayers ?? [ScatterLayer()]
        if let path = options.removeValue(forKey:"--rules") {
            layers = try JSONDecoder().decode([ScatterLayer].self,from:Data(contentsOf:URL(fileURLWithPath:path)))
        }
        guard !layers.isEmpty else { throw StudioError("Provide at least one scatter layer.") }
        for (flag,raw) in options {
            switch flag {
            case "--seed":
                guard let seed = UInt32(raw) else { throw StudioError(verbatim:Engine.help) }
                layers[0].seed = seed
            case "--density", "--clustering", "--max-slope", "--setback-m":
                guard let number = Double(raw) else { throw StudioError(verbatim:Engine.help) }
                switch flag {
                case "--density": layers[0].densityPerHectare = number
                case "--clustering": layers[0].clustering = number
                case "--max-slope": layers[0].maxSlopeDegrees = number
                default: layers[0].riverSetbackM = number
                }
            case "--max-water-mm":
                guard let depth = UInt16(raw) else { throw StudioError(verbatim:Engine.help) }
                layers[0].maxDepthMM = depth
            case "--mask", "--density-map":
                let data = try Data(contentsOf:URL(fileURLWithPath:raw))
                if flag == "--mask" { layers[0].userMask = data }
                else { layers[0].densityMap = data }
            default: throw StudioError(verbatim:Engine.help)
            }
        }
        try ScatterLayer.validate(layers)
        guard layers.contains(where:\.enabled) else { throw StudioError("Enable at least one scatter layer.") }
        project.scatterLayers = layers
        if destination.pathExtension == Studio.projectExtension {
            guard !history.enrolled || source.deletingLastPathComponent().resolvingSymlinksInPath() ==
                    destination.deletingLastPathComponent().resolvingSymlinksInPath() else {
                throw StudioError(verbatim:"Save the copy beside the original so history links stay valid.")
            }
            if project != original {
                try history.record(project.encoded(),op:"Edit scatter layers",params:["layers":String(layers.count)])
            }
            try history.encoded().write(to:destination,options:.withoutOverwriting)
            return "Saved \(layers.count) scatter layers in \(destination.lastPathComponent)."
        }
        try Engine.export(project,to:destination)
        return try verify(destination)
    }
}
