import Foundation

/// How the ground mesh in an export is sampled. The height raster always holds every sample.
public struct TerrainMesh: Equatable, Sendable {
    public static let sides = [65,129,257,513,1025]
    public var side = 65
    /// Also writes the scene as one binary file, `scene.glb`.
    public var binary = false
    public init(side: Int = 65, binary: Bool = false) { self.side = side; self.binary = binary }
}

public extension Project {
    var samplesPerSide: Int { (1 << Int(self["power"])) + 1 }
}

enum TerrainWriter {
    /// Every path a terrain folder or a traversal folder can contain.
    static func owns(_ path: String) -> Bool {
        baseFiles.contains(path) || gameplayFiles.contains(path) || ["scene.glb", "water_depth.u16"].contains(path)
            || VolumeBundle.paths.contains(path) || ScatterBundle.owns(path)
    }
    private static let baseFiles: Set<String> = [
        "manifest.json","scene.gltf","rivers.json","lakes.json","height.u16","bedrock.u16","soil.u16","sediment.u16",
        "wetness.u8","protected.u8","flow_direction.u8","flow_accumulation.u32","filled.u16"
    ]
    private static let gameplayFiles: Set<String> = [
        "manifest.json","passability.u8","fords.u8","chokepoints.u8","height_advantage.i32"
    ]

    private struct ExportHeader: Decodable {
        let format, layout, byteOrder: String
        let version, width, height: Int
        let versionMinor: Int?
        let mesh, meshBinary: String?
        let water_bytes: Int?
        let water_crc32: UInt32?
        let volume: VolumeBundle.Summary?
        let crc32: [String: UInt32]?
    }

    private static func exportedPaths(in data: Data) -> Set<String>? {
        guard let header = try? JSONDecoder().decode(ExportHeader.self, from: data),
              header.version == 1, header.layout == "row-major-zx", header.byteOrder == "little",
              (2...4097).contains(header.width), header.width == header.height else { return nil }
        let minor = header.versionMinor ?? 0
        if header.format == "terrain-gameplay" {
            guard minor == 0, let checksums = header.crc32,
                  Set(checksums.keys) == gameplayFiles.subtracting(["manifest.json"]) else { return nil }
            return gameplayFiles
        }
        guard header.format == "terrain", (0...3).contains(minor), header.mesh == "scene.gltf",
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // Each minor revision is selected by its highest enabled feature.
        guard minor != 1 || header.water_bytes != nil,
              minor != 2 || info["scatter"] != nil,
              minor != 3 || header.volume != nil else { return nil }
        var paths = baseFiles
        if info["meshBinary"] != nil {
            guard header.meshBinary == "scene.glb" else { return nil }
            paths.insert("scene.glb")
        }
        if info["water_bytes"] != nil || info["water_crc32"] != nil {
            guard minor >= 1, header.water_bytes == header.width * header.height * 2,
                  header.water_crc32 != nil else { return nil }
            paths.insert("water_depth.u16")
        }
        if info["volume"] != nil {
            guard minor == 3, let volume = header.volume, volume.schemaVersion == 1,
                  volume.members.map(\.path) == VolumeBundle.paths else { return nil }
            paths.formUnion(VolumeBundle.paths)
        }
        if info["scatter"] != nil {
            guard let files = ScatterBundle.exportedPaths(in: data) else { return nil }
            paths.formUnion(files)
        }
        return paths
    }

    static func stage(_ destination: URL, replacing: Bool = false, body: (URL) throws -> Void) throws {
        try OutputSafety.write(to: destination, replacing: replacing, owns: owns, previousFiles: exportedPaths, body: body)
    }

    static func binary<T: FixedWidthInteger>(_ elements: [T]) -> Data {
        elements.map(\.littleEndian).withUnsafeBytes { Data($0) }
    }

    static func json(_ object: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url)
    }

    static func hydro(_ flow: Drainage, to folder: URL) throws {
        try Data(flow.direction).write(to: folder.appendingPathComponent("flow_direction.u8"))
        try binary(flow.area).write(to: folder.appendingPathComponent("flow_accumulation.u32"))
        try binary(flow.level).write(to: folder.appendingPathComponent("filled.u16"))
    }

    static func write(_ landscape: Landscape, to url: URL, transient: TransientWater? = nil,
                      scatter: [ScatterResult] = [], volume: VolumeStack? = nil, simulation: WaterLedger? = nil,
                      mesh options: TerrainMesh = TerrainMesh(), replacing: Bool = false) throws {
        let hasVolume = volume?.active.isEmpty == false
        guard TerrainMesh.sides.contains(options.side), options.side <= landscape.n else {
            throw StudioError("The mesh cannot have more samples than the terrain.")
        }
        guard !hasVolume || options.side == 65 else {
            throw StudioError("Caves and overhangs set the density of this mesh through their cell size.")
        }
        try stage(url, replacing: replacing) { folder in
            func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
            let t = landscape
            let bedrock = t.height.indices.map { t.height[$0] - t.soil[$0] - t.sediment[$0] }
            try binary(t.height).write(to: file("height.u16"))
            try binary(bedrock).write(to: file("bedrock.u16"))
            try binary(t.soil).write(to: file("soil.u16"))
            try binary(t.sediment).write(to: file("sediment.u16"))
            try Data(t.wetness).write(to: file("wetness.u8"))
            try Data(t.protected.map { $0 ? 255 : 0 }).write(to: file("protected.u8"))
            try hydro(t.water, to: folder)
            try json(t.water.rivers(threshold: t.threshold), to: file("rivers.json"))
            try json(t.water.lakes(heights: t.height), to: file("lakes.json"))
            var manifest: [String: Any] = [
                "format": "terrain", "version": 1, "width": t.n, "height": t.n,
                "layout": "row-major-zx", "byteOrder": "little", "spacingMeters": 1,
                "verticalMetersPerUnit": 0.01, "riverThresholdCells": Int(t.threshold),
                "flowDirections": ["E","SE","S","SW","W","NW","N","NE"], "outlet": 255,
                "meshStep": (t.n - 1) / (options.side - 1), "mesh": "scene.gltf"
            ]
            if let reference = t.gridReference {
                manifest["gridReference"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(reference))
            }
            if let simulation {
                manifest["simulation"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(simulation))
            }
            if let transient {
                let bytes = binary(transient.depth)
                try bytes.write(to: file("water_depth.u16"))
                manifest["versionMinor"] = 1
                manifest["water_unit_m"] = 0.001
                manifest["water_step_s"] = 0.05
                manifest["water_ticks"] = transient.ticks
                manifest["water_bytes"] = bytes.count
                manifest["water_crc32"] = TransientWater.checksum(bytes)
            }
            if !scatter.isEmpty {
                manifest["versionMinor"] = 2
                manifest["scatter"] = try ScatterBundle.write(scatter, in: folder)
            }
            if let volume, hasVolume {
                manifest["versionMinor"] = 3
                manifest["meshStep"] = volume.spacing
                manifest["volume"] = try VolumeBundle.write(volume,map:t,into:folder)
            } else {
                try mesh(t, side:options.side, to:file("scene.gltf"))
            }
            if options.binary {
                try binaryScene(Data(contentsOf:file("scene.gltf"))).write(to:file("scene.glb"))
                manifest["meshBinary"] = "scene.glb"
            }
            try json(manifest, to: file("manifest.json"))
            if hasVolume { _ = try VolumeBundle.verify(folder,replay:false) }
            if !scatter.isEmpty { _ = try ScatterBundle.verify(folder) }
            if transient != nil { _ = try TransientWater.verify(folder) }
            try validate(folder, width:t.n, drainage:t.water)
        }
    }

    static func validate(_ folder: URL, width: Int, drainage: Drainage) throws {
        for (name, stride) in [("height.u16",2),("soil.u16",2),("sediment.u16",2),("bedrock.u16",2),
                               ("flow_direction.u8",1),("flow_accumulation.u32",4),("filled.u16",2),
                               ("wetness.u8",1),("protected.u8",1)] {
            let attrs = try folder.appendingPathComponent(name).resourceValues(forKeys:[.fileSizeKey])
            guard attrs.fileSize == width * width * stride else {
                throw StudioError("Incorrect raster length for \(name)")
            }
        }
        for name in ["manifest.json","rivers.json","lakes.json","scene.gltf"] {
            _ = try JSONSerialization.jsonObject(with:Data(contentsOf:folder.appendingPathComponent(name)))
        }
        var total: UInt64 = 0
        for i in drainage.area.indices where drainage.direction[i] == 255 { total += UInt64(drainage.area[i]) }
        guard total == UInt64(width * width) else { throw StudioError("Drainage does not reach the perimeter.") }
    }

    /// A single embedded buffer makes the mesh portable through document-based importers.
    static func mesh(_ t: Landscape, side: Int = 65, to url: URL) throws {
        let last = side - 1, step = (t.n - 1) / last
        var positions = [Float](), indices = [UInt32]()
        positions.reserveCapacity(side * side * 3)
        indices.reserveCapacity(last * last * 6)
        var low: Float = .greatestFiniteMagnitude, high: Float = 0
        for z in 0...last {
            for x in 0...last {
                let y = Float(t.height[(z * t.n + x) * step]) / 100
                low = min(low, y)
                high = max(high, y)
                positions.append(contentsOf: [Float(x * step), y, Float(z * step)])
                if x < last && z < last {
                    let i = UInt32(z * side + x), below = i + UInt32(side)
                    indices.append(contentsOf: [i, below, i + 1, i + 1, below, below + 1])
                }
            }
        }
        var buffer = binary(positions.map(\.bitPattern))
        let offset = buffer.count
        // 16-bit indices reach 65,535 vertices. 65,535 itself is reserved.
        let short = side * side <= 65535
        buffer.append(short ? binary(indices.map { UInt16($0) }) : binary(indices))
        let end = Float(t.n - 1)
        let object: [String: Any] = [
            "asset": ["version": "2.0", "generator": "Terrain Studio"],
            "scene": 0, "scenes": [["nodes": [0]]], "nodes": [["mesh": 0]],
            "meshes": [["primitives": [["attributes": ["POSITION": 0], "indices": 1, "mode": 4]]]],
            "buffers": [["byteLength": buffer.count, "uri": "data:application/octet-stream;base64," + buffer.base64EncodedString()]],
            "bufferViews": [
                ["buffer": 0, "byteOffset": 0, "byteLength": offset, "target": 34962],
                ["buffer": 0, "byteOffset": offset, "byteLength": buffer.count - offset, "target": 34963]
            ],
            "accessors": [
                ["bufferView": 0, "componentType": 5126, "count": positions.count / 3, "type": "VEC3",
                 "min": [0, low, 0], "max": [end, high, end]],
                ["bufferView": 1, "componentType": short ? 5123 : 5125, "count": indices.count, "type": "SCALAR"]
            ]
        ]
        try json(object, to: url)
    }

    /// The scene of `scene.gltf` as one binary glTF 2.0 file: a header, the JSON chunk and the buffer.
    static func binaryScene(_ gltf: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with:gltf) as? [String:Any],
              var buffers = object["buffers"] as? [[String:Any]], buffers.count == 1,
              let uri = buffers[0].removeValue(forKey:"uri") as? String, let comma = uri.firstIndex(of:","),
              var bytes = Data(base64Encoded:String(uri[uri.index(after:comma)...])) else {
            throw StudioError("Could not convert the mesh to scene.glb.")
        }
        object["buffers"] = buffers
        var text = try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys,.withoutEscapingSlashes])
        text.append(Data(repeating:0x20,count:(4 - text.count % 4) % 4))
        bytes.append(Data(repeating:0,count:(4 - bytes.count % 4) % 4))
        let header: [UInt32] = [0x46546C67,2,UInt32(28 + text.count + bytes.count),UInt32(text.count),0x4E4F534A]
        return binary(header) + text + binary([UInt32(bytes.count),0x004E4942]) + bytes
    }
}
