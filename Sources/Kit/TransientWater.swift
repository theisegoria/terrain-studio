import Foundation
internal import TerrainWater

/// Native authoring and hosts share the exact same integer tick implementation.
struct TransientWater {
    let depth: [UInt16]
    let ticks: Int
    let initial, total, added: UInt64

    init(depth: [UInt16], ticks: Int, initial: UInt64, total: UInt64, added: UInt64) {
        self.depth = depth
        self.ticks = ticks
        self.initial = initial
        self.total = total
        self.added = added
    }

    static func seed(ground: [UInt16], drainage: Drainage, threshold: UInt32) throws -> [UInt16] {
        try ground.indices.map { i in
            let lake = 10 * (Int(drainage.level[i]) - Int(ground[i]))
            let river = drainage.area[i] >= threshold ? 10 : 0
            guard let depth = UInt16(exactly: max(lake, river)) else {
                throw StudioError("Initial lake depth exceeds 65.535 m. Reduce the relief or drain the basin.")
            }
            return depth
        }
    }

    init(_ map: Landscape, project: Project) throws {
        guard let count = Int(exactly: project["waterTicks"]), (0...120).contains(count),
              let rain = UInt16(exactly: project["waterRain"]), rain <= 10 else {
            throw StudioError("Use 0–120 whole water ticks and 0–10 mm of rain per tick.")
        }
        ticks = count
        let seed = try Self.seed(ground: map.height, drainage: map.water, threshold: map.threshold)
        var state = hydro_water_state()
        guard hydro_water_init(&state, Int32(map.n), seed) != 0 else {
            throw StudioError("Cannot allocate the transient water grid.")
        }
        defer { hydro_water_destroy(&state) }
        initial = hydro_water_total(&state)
        if rain > 0 {
            let rates = hydro_rates(rain: rain, spring: 0, evaporation: 0, inflow: 0)
            for i in seed.indices { _ = hydro_water_source(&state, Int32(i), rates) }
        }
        for _ in 0..<count {
            try Task.checkCancellation()
            guard hydro_water_step(&state, map.height, hydro_water_auto()) != 0 else {
                throw StudioError("Water exceeds 65.535 m. Reduce the rainfall or number of ticks.")
            }
        }
        total = hydro_water_total(&state)
        added = state.added
        guard total == initial + added else { throw StudioError("Water balance failed.") }
        depth = Array(UnsafeBufferPointer(start: state.depth, count: seed.count))
    }

    static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { hydro_water_crc32($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    static func verify(_ folder: URL) throws -> String {
        let json = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
        guard let m = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              m["format"] as? String == "terrain", m["version"] as? Int == 1,
              let minor = m["versionMinor"] as? Int, (1...3).contains(minor), let n = m["width"] as? Int, (2...4097).contains(n),
              m["height"] as? Int == n, m["byteOrder"] as? String == "little",
              m["layout"] as? String == "row-major-zx", m["water_unit_m"] as? Double == 0.001,
              m["water_step_s"] as? Double == 0.05, m["water_bytes"] as? Int == n*n*2,
              let ticks = m["water_ticks"] as? Int, (0...120).contains(ticks),
              let crc = m["water_crc32"] as? UInt32 else {
            throw StudioError("Expected a terrain 1.1 through 1.3 bundle with millimetre water depths.")
        }
        let file = folder.appendingPathComponent("water_depth.u16")
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == n*n*2 else {
            throw StudioError("Incorrect water raster length.")
        }
        let bytes = try Data(contentsOf: file)
        guard bytes.count == n*n*2, checksum(bytes) == crc else {
            throw StudioError("Water raster checksum failed.")
        }
        if m["gridReference"] != nil || m["simulation"] != nil {
            struct Metadata: Decodable {
                struct Layer: Decodable { let count: Int }
                let simulation: WaterLedger?
                let gridReference: GridReference?
                let scatter: [Layer]?
            }
            let fields = try JSONDecoder().decode(Metadata.self,from:json)
            try fields.gridReference?.validate()
            var total = 0
            for layer in fields.scatter ?? [] {
                guard (0...1_000_000-total).contains(layer.count) else {
                    throw StudioError("Unexpected layer count in water snapshot.")
                }
                total += layer.count
            }
            try fields.simulation?.validate(bytes:bytes,width:n,expectedTicks:ticks,instanceCount:total)
        }
        return "Verified \(n)² water depths after \(ticks) ticks."
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count >= 4, args.count.isMultiple(of: 2) else { throw StudioError(verbatim:Engine.help) }
        var project = try Project.read(Data(contentsOf: URL(fileURLWithPath: args[1])))
        project["waterEnabled"] = 1
        var path: String?
        for index in stride(from: 2, to: args.count, by: 2) {
            let value = args[index+1]
            switch args[index] {
            case "--ticks", "--rain-mm":
                guard let number = Int(value) else { throw StudioError(verbatim:Engine.help) }
                project[args[index] == "--ticks" ? "waterTicks" : "waterRain"] = Double(number)
            case "--out": path = value
            default: throw StudioError(verbatim:Engine.help)
            }
        }
        guard let path else { throw StudioError(verbatim:Engine.help) }
        let url = URL(fileURLWithPath: path)
        let map = try Landscape(project, size: (1 << Int(project["power"])) + 1)
        let water = try Self(map, project: project)
        let scatter = try Scatter.generate(map,water:water,layers:project.activeScatter)
        try TerrainWriter.write(map, to: url, transient: water, scatter: scatter, volume: project.volume)
        return "Water after \(water.ticks) ticks: \(water.initial) L + \(water.added) L rain = \(water.total) L."
    }
}
