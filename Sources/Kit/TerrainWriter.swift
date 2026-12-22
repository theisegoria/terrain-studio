import Foundation

public extension Project {
    var samplesPerSide: Int { (1 << Int(self["power"])) + 1 }
}

enum TerrainWriter {
    /// Every path a terrain folder or a traversal folder can contain.
    static func owns(_ path: String) -> Bool {
        files.contains(path) || VolumeBundle.paths.contains(path) || ScatterBundle.owns(path)
    }
    private static let files: Set<String> = [
        "manifest.json","scene.gltf","rivers.json","lakes.json","height.u16","bedrock.u16","soil.u16","sediment.u16",
        "wetness.u8","protected.u8","flow_direction.u8","flow_accumulation.u32","filled.u16","water_depth.u16",
        "passability.u8","fords.u8","chokepoints.u8","height_advantage.i32"
    ]

    static func stage(_ destination: URL, replacing: Bool = false, body: (URL) throws -> Void) throws {
        try OutputSafety.write(to: destination, replacing: replacing, owns: owns, body: body)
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
                      replacing: Bool = false) throws {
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
                "meshStep": (t.n - 1) / 64, "mesh": "scene.gltf"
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
            let hasVolume = volume?.active.isEmpty == false
            if let volume, hasVolume {
                manifest["versionMinor"] = 3
                manifest["meshStep"] = volume.spacing
                manifest["volume"] = try VolumeBundle.write(volume,map:t,into:folder)
            } else {
                try mesh(t, to:file("scene.gltf"))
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
    static func mesh(_ t: Landscape, to url: URL) throws {
        let step = (t.n - 1) / 64
        var positions = [Float](), indices = [UInt16]()
        var low: Float = .greatestFiniteMagnitude, high: Float = 0
        for z in 0...64 {
            for x in 0...64 {
                let y = Float(t.height[(z * t.n + x) * step]) / 100
                low = min(low, y)
                high = max(high, y)
                positions.append(contentsOf: [Float(x * step), y, Float(z * step)])
                if x < 64 && z < 64 {
                    let i = UInt16(z * 65 + x)
                    indices.append(contentsOf: [i, i + 65, i + 1, i + 1, i + 65, i + 66])
                }
            }
        }
        var buffer = binary(positions.map(\.bitPattern))
        let offset = buffer.count
        buffer.append(binary(indices))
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
                ["bufferView": 1, "componentType": 5123, "count": indices.count, "type": "SCALAR"]
            ]
        ]
        try json(object, to: url)
    }
}
