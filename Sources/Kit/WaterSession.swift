import CryptoKit
import Foundation
internal import TerrainWater

/// Quantities are cumulative since the tick-zero drainage seed.
public struct WaterLedger: Codable, Sendable, Equatable {
    public let ticks, rainMM: Int
    public let initialWaterL, suppliedWaterL, drainedWaterL, evaporatedWaterL, waterL, excavatedL: UInt64
    public let digs, initialInstances, displacedInstances: Int

    /// Validate untrusted metadata with bounded operands before doing arithmetic.
    func validate(bytes:Data,width:Int,expectedTicks:Int,instanceCount:Int) throws {
        let limit = UInt64(width*width)*65535
        guard ticks == expectedTicks, (0...10).contains(rainMM),
              initialWaterL <= limit, waterL <= limit,
              suppliedWaterL == UInt64(width*width)*UInt64(ticks*rainMM),
              evaporatedWaterL == 0, drainedWaterL <= initialWaterL+suppliedWaterL,
              initialWaterL+suppliedWaterL-drainedWaterL == waterL,
              (0...512).contains(digs), drainedWaterL <= UInt64(digs)*65535,
              excavatedL.isMultiple(of:10), (UInt64(digs)*10...UInt64(digs)*655350).contains(excavatedL),
              (0...1_000_000).contains(initialInstances), (0...initialInstances).contains(displacedInstances),
              initialInstances-displacedInstances == instanceCount else {
            throw StudioError("Snapshot accounting does not match its water, digs or instance counts.")
        }
        let measured = bytes.withUnsafeBytes { raw in
            raw.bindMemory(to:UInt16.self).reduce(UInt64(0)) { $0+UInt64(UInt16(littleEndian:$1)) }
        }
        guard measured == waterL else { throw StudioError("Snapshot water differs from the depth raster.") }
    }
}

public struct WaterFrame: Sendable {
    public let ledger: WaterLedger
    public let width, displayWidth: Int
    public let elevationCM, depthMM: UInt16
    public let blocked: Bool
    public let coordinate: SIMD3<Double>?
    public let place: GridPlace?
    public let colors: [SIMD3<Float>]
}

/// Single-owner, non-Sendable session. Retains pipe remainders and drainage
/// counters through edits. The app confines it to an actor and the CLI to one thread.
public final class WaterSession {
    private let source: Landscape
    private let sourceProject: Project
    private let stack: VolumeStack?
    private let plants: [ScatterResult]
    private let rain: Int
    private let blocked: [Bool]
    private var state = hydro_water_state()
    private(set) var ground, soil, sediment: [UInt16]
    private var excavated: UInt64 = 0
    private var digs = 0
    private var initial: UInt64 = 0
    private var displaced = 0
    private var initialCount = 0
    private var support = [Int:[Double]]()

    public static let sessionExtension = "terrainsession"
    private static let magic = Data("TERRSESS".utf8)
    private static let headerBytes = 80

    /// Start from the tick-zero drainage seed.
    public convenience init(project: Project, rainMM: Int) throws {
        try self.init(project:project,rainMM:rainMM,record:nil)
    }

    /// Continue a session written by `saved()`. The project must be the one it was started from.
    public convenience init(project: Project, resuming data: Data) throws {
        guard data.count > Self.headerBytes+4, data.prefix(8) == Self.magic else {
            throw StudioError("This is not a Terrain Studio water session.")
        }
        let bytes = [UInt8](data)
        func field(_ offset: Int,_ count: Int) -> UInt64 {
            (0..<count).reduce(UInt64(0)) { $0 | UInt64(bytes[offset+$1]) << UInt64(8*$1) }
        }
        guard field(8,4) == 1 else { throw StudioError("This water session needs a newer version of Terrain Studio.") }
        guard field(bytes.count-4,4) == UInt64(TransientWater.checksum(Data(data.dropLast(4)))) else {
            throw StudioError("The water session is damaged.")
        }
        guard try Array(bytes[48..<80]) == Self.fingerprint(project) else {
            throw StudioError("This water session belongs to a different project or an edited copy of it.")
        }
        guard field(16,4) <= 10 else { throw StudioError("The water session is damaged.") }
        try self.init(project:project,rainMM:Int(field(16,4)),record:data.subdata(in:Self.headerBytes..<data.count-4))
        // restore() leaves the number of cut cells in digs. Every dig removed at least one centimetre.
        let count = field(20,4)
        guard field(12,4) == UInt64(source.n), UInt64(digs) <= count, count <= 512, count <= excavated/10,
              field(24,4) == UInt64(initialCount), field(28,4) == UInt64(displaced), field(32,8) == initial,
              field(40,8) == excavated else {
            throw StudioError("The water session does not match its project.")
        }
        digs = Int(count)
    }

    /// SHA-256 of the settings that shape the ground, exclusions, scatter and export.
    /// The name, display overlays and authoring water controls do not take part.
    private static func fingerprint(_ project: Project) throws -> [UInt8] {
        var p = project
        p.name = ""
        p.values = p.values.filter { !$0.key.hasPrefix("overlay.") && !$0.key.hasPrefix("water") }
        return Array(SHA256.hash(data:try p.encoded()))
    }

    private init(project: Project, rainMM: Int, record: Data?) throws {
        guard (0...10).contains(rainMM), let power = Int(exactly:project["power"]),
              (6...11).contains(power) else { throw StudioError("Check the grid and rain rate.") }
        try project.validateVolume()
        try project.validateHeightInput()
        try ScatterLayer.validate(project.scatterLayers ?? [])
        let n = (1<<power)+1
        let map = try Landscape(project,size:n)
        let seed = try TransientWater.seed(ground:map.height,drainage:map.water,threshold:map.threshold)
        let liters = seed.reduce(UInt64(0)) { $0+UInt64($1) }
        let surface = TransientWater(depth:seed,ticks:0,initial:liters,total:liters,added:0)
        source = map
        sourceProject = project
        rain = rainMM
        stack = project.volume
        ground = map.height
        soil = map.soil
        sediment = map.sediment
        blocked = Self.exclusions(map,stack:project.volume)
        plants = try Scatter.generate(map,water:surface,layers:project.activeScatter)
        initial = liters
        for layer in plants {
            initialCount += layer.points.count
            for point in layer.points {
                support[point.cell,default:[]].append(layer.rules.displacementM)
            }
        }
        if let record {
            try restore(record)
            return
        }
        guard hydro_water_init(&state, Int32(n),seed) != 0 else {
            throw StudioError("Cannot allocate the transient water grid.")
        }
        if rainMM > 0 {
            let rates = hydro_rates(rain:UInt16(rainMM),spring:0,evaporation:0,inflow:0)
            for i in seed.indices {
                if i%16384 == 0 { try Task.checkCancellation() }
                _ = hydro_water_source(&state,Int32(i),rates)
            }
        }
    }

    /// Load the core record, then rebuild and cross-check everything the session derives from it.
    private func restore(_ record: Data) throws {
        let n = source.n
        var heights = [UInt16](repeating:0,count:n*n)
        let loaded = record.withUnsafeBytes { raw in
            hydro_water_load(&state,&heights,raw.bindMemory(to:UInt8.self).baseAddress,raw.count)
        }
        guard loaded != 0, Int(state.side) == n, state.ticks <= 120, state.evaporated == 0,
              state.added == UInt64(n*n)*UInt64(rain)*state.ticks else {
            throw StudioError("The water session does not match its project.")
        }
        var cells = 0, centimetres: UInt64 = 0
        for i in heights.indices {
            if i%16384 == 0 { try Task.checkCancellation() }
            let r = state.rates[i]
            guard heights[i] <= source.height[i], heights[i] == source.height[i] || !blocked[i],
                  Int(r.rain) == rain, r.spring == 0, r.evaporation == 0, r.inflow == 0 else {
                throw StudioError("The water session does not match its project.")
            }
            let cut = source.height[i]-heights[i]
            guard cut > 0 else { continue }
            // Sediment goes first, then soil, then bedrock, exactly as successive digs remove them.
            let loose = min(sediment[i],cut)
            sediment[i] -= loose
            soil[i] -= min(soil[i],cut-loose)
            cells += 1
            centimetres += UInt64(cut)
            let drop = Double(cut)/100
            displaced += (support[i] ?? []).count(where:{ drop > $0 })
        }
        ground = heights
        excavated = centimetres*10
        digs = cells
        _ = try ledger()
    }

    /// A self-checking record of the whole session. Resuming it continues byte for byte.
    public func saved() throws -> Data {
        _ = try ledger()
        let size = hydro_water_save_size(state.side)
        var record = [UInt8](repeating:0,count:size)
        guard size > 0, hydro_water_save(&state,ground,&record,size) != 0 else {
            throw StudioError("The water session could not be saved.")
        }
        var data = Self.magic
        func put(_ value: UInt64,_ count: Int) { for i in 0..<count { data.append(UInt8(truncatingIfNeeded:value >> UInt64(8*i))) } }
        put(1,4)
        put(UInt64(source.n),4)
        put(UInt64(rain),4)
        put(UInt64(digs),4)
        put(UInt64(initialCount),4)
        put(UInt64(displaced),4)
        put(initial,8)
        put(excavated,8)
        data.append(contentsOf:try Self.fingerprint(sourceProject))
        data.append(contentsOf:record)
        put(UInt64(TransientWater.checksum(data)),4)
        return data
    }

    deinit { hydro_water_destroy(&state) }

    private static func exclusions(_ map: Landscape, stack: VolumeStack?) -> [Bool] {
        var mask = map.protected
        guard let stack else { return mask }
        // Conservative per-segment XZ boxes include displacement, the three-cell
        // field band and a metre of height interpolation support.
        let n = map.n
        for layer in stack.active {
            let pad = (layer.noise?.amplitudeM ?? 0)+3*stack.spacing+1
            let extent = layer.halfExtents ?? SIMD3(repeating:layer.radius!)
            for i in 0..<max(1,layer.points.count-1) {
                let p = layer.points[i], q = layer.points[min(i+1,layer.points.count-1)]
                let x0 = max(0,Int(floor(min(p.x,q.x)-extent.x-pad)))
                let x1 = min(n-1,Int(ceil(max(p.x,q.x)+extent.x+pad)))
                let z0 = max(0,Int(floor(min(p.z,q.z)-extent.z-pad)))
                let z1 = min(n-1,Int(ceil(max(p.z,q.z)+extent.z+pad)))
                for z in z0...z1 { for x in x0...x1 { mask[z*n+x] = true } }
            }
        }
        return mask
    }

    private func index(_ x: Int,_ z: Int) throws -> Int {
        guard (0..<source.n).contains(x), (0..<source.n).contains(z) else {
            throw StudioError("Dig coordinates are outside the ground grid.")
        }
        return z*source.n+x
    }

    /// Nearest sample to a projected position in the project's grid reference.
    public func cell(eastingM: Double, northingM: Double) throws -> (x: Int, z: Int) {
        guard let reference = source.gridReference else {
            throw StudioError("A projected dig needs a grid reference. Import the map with --origin-m.")
        }
        guard let cell = reference.cell(eastingM:eastingM,northingM:northingM,side:source.n) else {
            throw StudioError("Dig coordinates are outside the ground grid.")
        }
        return cell
    }

    @discardableResult
    public func dig(x: Int,z: Int,centimetres cm: Int) throws -> Int {
        let i = try index(x,z)
        guard let amount = UInt16(exactly:cm), amount > 0, digs < 512 else {
            throw StudioError("Use 1–65535 cm per dig and at most 512 digs.")
        }
        guard !blocked[i] else { throw StudioError("This cell is protected or within a volume exclusion zone.") }
        let before = ground[i]
        let cut = hydro_water_dig(&state,&ground,Int32(i),amount)
        guard cut >= 0 else { throw StudioError("The dig could not be applied.") }
        guard cut > 0 else { return 0 }
        let loose = min(sediment[i],UInt16(cut))
        sediment[i] -= loose
        soil[i] -= min(soil[i],UInt16(cut)-loose)
        let old = Double(source.height[i]-before)/100
        let new = Double(source.height[i]-ground[i])/100
        for tolerance in support[i] ?? [] where old <= tolerance && new > tolerance { displaced += 1 }
        excavated += UInt64(cut)*10
        digs += 1
        return Int(cut)
    }

    public func step() throws {
        guard state.ticks < 120 else { throw StudioError("The preview has reached 120 ticks. Reset to start again.") }
        try Task.checkCancellation()
        guard hydro_water_step(&state,ground,hydro_water_auto()) != 0 else {
            throw StudioError("Water exceeds 65.535 m. Reduce rainfall or stop earlier.")
        }
        _ = try ledger()
    }

    public func ledger() throws -> WaterLedger {
        let current = hydro_water_total(&state)
        guard current+state.removed+state.evaporated == initial+state.added else {
            throw StudioError("The water balance failed.")
        }
        return WaterLedger(ticks:Int(state.ticks),rainMM:rain,initialWaterL:initial,suppliedWaterL:state.added,
            drainedWaterL:state.removed,evaporatedWaterL:state.evaporated,waterL:current,excavatedL:excavated,
            digs:digs,initialInstances:initialCount,displacedInstances:displaced)
    }

    public func frame(x: Int,z: Int) throws -> WaterFrame {
        let selected = try index(x,z), n = source.n, step = max(1,(n-1)/128), count = (n-1)/step+1
        let colors: [SIMD3<Float>] = (0..<(count*count)).map { position in
            let i = (position/count)*step*n+(position%count)*step
            if blocked[i] { return SIMD3(0.81,0.52,0.21) }
            if state.depth[i] > 0 {
                let f = min(1,Float(state.depth[i])/200)
                return SIMD3(0.08,0.64-0.32*f,0.89-0.16*f)
            }
            let drop = Double(source.height[i]-ground[i])/100
            if support[i]?.contains(where:{ drop <= $0 }) == true { return SIMD3(0.43,0.79,0.35) }
            if drop > 0 { return SIMD3(0.85,0.44,0.35) }
            let f = Float(ground[i])/(Float(source.relief)*100)
            return SIMD3(0.15,0.19,0.2)+SIMD3(repeating:f*0.32)
        }
        return WaterFrame(ledger:try ledger(),width:n,displayWidth:count,elevationCM:ground[selected],
            depthMM:state.depth[selected],blocked:blocked[selected],
            coordinate:source.gridReference?.coordinate(x:x,z:z,heightCM:ground[selected]),
            place:source.gridReference?.place(x:Double(x),z:Double(z)),colors:colors)
    }

    public func export(to folder: URL) throws {
        let totals = try ledger()
        let map = Landscape(rebuilding:source,heights:ground,soil:soil,sediment:sediment)
        let depth = Array(UnsafeBufferPointer(start:state.depth,count:ground.count))
        let water = TransientWater(depth:depth,ticks:totals.ticks,initial:initial,total:totals.waterL,added:totals.suppliedWaterL)
        var surviving = plants
        for i in plants.indices {
            let layer = plants[i]
            surviving[i].points = layer.points.compactMap { point in
                let cell = point.cell
                guard Double(source.height[cell]-ground[cell])/100 <= layer.rules.displacementM else { return nil }
                return ScatterPoint(cell:cell,classIndex:point.classIndex,x:point.x,z:point.z,y:Float(ground[cell])/100,
                    yaw:point.yaw,scale:point.scale,radius:point.radius,priority:point.priority,layer:point.layer)
            }
        }
        guard surviving.reduce(0,{ $0+$1.points.count }) == initialCount-displaced else {
            throw StudioError("The support count changed during export.")
        }
        try TerrainWriter.write(map,to:folder,transient:water,scatter:surviving,volume:stack,simulation:totals)
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count >= 6, args.count.isMultiple(of:2) else { throw StudioError(Engine.help) }
        let p = try Project.read(Data(contentsOf:URL(fileURLWithPath:args[1])))
        var ticks: Int?, destination: URL?, rain: Int?, resume: URL?, session: URL?
        // Each cut is addressed by sample or by projected metres, in argument order.
        var operations = [(tick:Int,cell:(Int,Int)?,metres:(Double,Double)?,cut:Int)]()
        for i in stride(from:2,to:args.count,by:2) {
            let value = args[i+1]
            switch args[i] {
            case "--ticks" where ticks == nil:
                guard let t = Int(value), (0...120).contains(t) else { throw StudioError(Engine.help) }
                ticks = t
            case "--rain-mm" where rain == nil:
                guard let r = Int(value), (0...10).contains(r) else { throw StudioError(Engine.help) }
                rain = r
            case "--out" where destination == nil:
                guard !value.isEmpty, value.lowercased().hasSuffix(".terrain") else { throw StudioError(Engine.help) }
                destination = URL(fileURLWithPath:value)
            case "--resume" where resume == nil:
                guard value.lowercased().hasSuffix("."+sessionExtension) else { throw StudioError(Engine.help) }
                resume = URL(fileURLWithPath:value)
            case "--save-session" where session == nil:
                guard value.lowercased().hasSuffix("."+sessionExtension) else { throw StudioError(Engine.help) }
                session = URL(fileURLWithPath:value)
            case "--dig":
                let fields = value.split(separator:",",omittingEmptySubsequences:false)
                let v = fields.compactMap { Int($0) }
                guard fields.count == 4, v.count == 4, v[0] >= (operations.last?.tick ?? 0),
                      operations.count < 512 else { throw StudioError(Engine.help) }
                operations.append((v[0],(v[1],v[2]),nil,v[3]))
            case "--dig-at":
                let fields = value.split(separator:",",omittingEmptySubsequences:false)
                guard fields.count == 4, let tick = Int(fields[0]), let e = Double(fields[1]), let n = Double(fields[2]),
                      let cut = Int(fields[3]), e.isFinite, n.isFinite, tick >= (operations.last?.tick ?? 0),
                      operations.count < 512 else { throw StudioError(Engine.help) }
                operations.append((tick,nil,(e,n),cut))
            default: throw StudioError(Engine.help)
            }
        }
        guard let ticks, destination != nil || session != nil, (operations.last?.tick ?? 0) <= ticks else {
            throw StudioError(Engine.help)
        }
        for url in [destination,session] {
            if let url, FileManager.default.fileExists(atPath:url.path) {
                throw StudioError("Choose a new path for \(url.lastPathComponent). The destination already exists.")
            }
        }
        let water: WaterSession
        if let resume {
            water = try Self(project:p,resuming:Data(contentsOf:resume))
            let elapsed = try water.ledger()
            // Saved ticks and cuts are already part of the state. Later cuts keep their absolute ticks.
            guard rain == nil || rain == elapsed.rainMM, elapsed.ticks <= ticks,
                  (operations.first?.tick ?? elapsed.ticks) >= elapsed.ticks else {
                throw StudioError("The session stopped at tick \(elapsed.ticks) with \(elapsed.rainMM) mm of rain. Use that rain rate, a later --ticks and cuts from that tick onwards.")
            }
        } else {
            water = try Self(project:p,rainMM:rain ?? Int(p["waterRain"]))
        }
        let start = try water.ledger().ticks
        var i = 0
        for tick in start...ticks {
            if tick > start { try water.step() }
            while i < operations.count && operations[i].tick == tick {
                let operation = operations[i]
                if let (x,z) = operation.cell {
                    try water.dig(x:x,z:z,centimetres:operation.cut)
                } else if let (e,n) = operation.metres {
                    let cell = try water.cell(eastingM:e,northingM:n)
                    try water.dig(x:cell.x,z:cell.z,centimetres:operation.cut)
                }
                i += 1
            }
        }
        // Build both results before installing either, so a failure leaves no partial pair.
        let record = try session.map { _ in try water.saved() }
        if let destination { try water.export(to:destination) }
        if let session, let record { try record.write(to:session,options:.withoutOverwriting) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        return String(decoding:try encoder.encode(water.ledger()),as:UTF8.self)
    }
}
