import CryptoKit
import Foundation
internal import TerrainWater

/// Fixed millimetres per 50 ms tick at one 1 m² sample. A missing rain
/// override inherits the session's uniform rate. One millimetre is one litre.
public struct WaterCellRates: Codable, Sendable, Equatable, Identifiable {
    public let x, z: Int
    public var springMM: Int = 0
    public var evaporationMM: Int = 0
    public var inflowMM: Int = 0
    public var rainMM: Int?
    public var id: SIMD2<Int> { SIMD2(x,z) }

    public init(x: Int, z: Int) { self.x = x; self.z = z }

    public func isEdge(width: Int) -> Bool {
        x == 0 || z == 0 || x == width-1 || z == width-1
    }

    fileprivate func checked(width: Int, rain: Int) throws -> WaterCellRates? {
        guard (0..<width).contains(x), (0..<width).contains(z),
              (0...10).contains(rainMM ?? rain),
              [springMM, evaporationMM, inflowMM].allSatisfy({ (0...65535).contains($0) }) else {
            throw StudioError("Choose a cell inside the grid. Use 0–10 mm of rain and 0–65535 mm for each local rate.")
        }
        guard inflowMM == 0 || isEdge(width: width) else {
            throw StudioError("River inflow must enter at a map edge.")
        }
        var normalized = self
        if rainMM == rain { normalized.rainMM = nil }
        return normalized.rainMM == nil && springMM == 0 && evaporationMM == 0 && inflowMM == 0 ? nil : normalized
    }

    /// Check the sparse list before multiplying untrusted quantities. Supply
    /// is exact. Evaporation is capped each tick by water at the selected cell.
    fileprivate static func totals(_ list: [WaterCellRates], width: Int, rain: Int, ticks: Int) throws
        -> (supplied: UInt64, lossLimit: UInt64) {
        guard (2...4097).contains(width), (0...10).contains(rain), (0...120).contains(ticks),
              list.count <= width*width else { throw StudioError("Invalid water rates or tick count.") }
        var last = -1, supply = width*width*rain, evaporation = 0
        for site in list {
            guard try site.checked(width: width, rain: rain) == site, site.z*width+site.x > last else {
                throw StudioError("Local water rates must be unique, in row order and different from the default.")
            }
            last = site.z*width+site.x
            supply += (site.rainMM ?? rain) - rain + site.springMM + site.inflowMM
            evaporation += site.evaporationMM
        }
        return (UInt64(supply)*UInt64(ticks), UInt64(evaporation)*UInt64(ticks))
    }
}

/// Quantities are cumulative since the tick-zero drainage seed.
public struct WaterLedger: Codable, Sendable, Equatable {
    public let ticks, rainMM: Int
    public let initialWaterL, suppliedWaterL, drainedWaterL, evaporatedWaterL, waterL, excavatedL: UInt64
    public let digs, initialInstances, displacedInstances: Int
    /// Omitted for uniform rain so earlier snapshots keep their original bytes.
    public let cellRates: [WaterCellRates]?

    /// Validate untrusted metadata with bounded operands before doing arithmetic.
    func validate(bytes:Data,width:Int,expectedTicks:Int,instanceCount:Int) throws {
        let rates = try WaterCellRates.totals(cellRates ?? [], width: width, rain: rainMM, ticks: ticks)
        let limit = UInt64(width*width)*65535
        guard ticks == expectedTicks, (0...10).contains(rainMM),
              initialWaterL <= limit, waterL <= limit,
              suppliedWaterL == rates.supplied, evaporatedWaterL <= rates.lossLimit,
              drainedWaterL <= initialWaterL+suppliedWaterL,
              initialWaterL+suppliedWaterL-drainedWaterL == waterL+evaporatedWaterL,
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

/// A single explicit operation. Counts and peak spreads refer to whole pools.
public struct PoolLevelReport: Codable, Sendable, Equatable {
    public let leveled, alreadyLevel, moving, constrained, changedCells: Int
    public let spreadBeforeMM, spreadAfterMM: Int
    public let movedLitres: UInt64

    fileprivate init(_ value: hydro_level_report) {
        leveled = Int(value.leveled)
        alreadyLevel = Int(value.already_level)
        moving = Int(value.moving)
        constrained = Int(value.constrained)
        changedCells = Int(value.changed_cells)
        spreadBeforeMM = Int(value.spread_before_mm)
        spreadAfterMM = Int(value.spread_after_mm)
        movedLitres = value.moved_litres
    }
}

/// Gross transfer counts for one bounded static operation. A litre may
/// cross several edges. The ledger remains the source for stored volume.
public struct WaterSettlingReport: Codable, Sendable, Equatable {
    public let cycles, cycleLimit, blockedEdges: Int
    public let quiet: Bool
    public let leveledLitres, edgeLitres, relayLitres: UInt64

    fileprivate init(_ value: hydro_settle_report, limit: UInt32) {
        cycles = Int(value.cycles)
        cycleLimit = Int(limit)
        blockedEdges = Int(value.blocked_edges)
        quiet = value.quiet != 0
        leveledLitres = value.leveled_litres
        edgeLitres = value.edge_litres
        relayLitres = value.relay_litres
    }
}

public struct WaterFrame: Sendable {
    public let ledger: WaterLedger
    public let leveling: PoolLevelReport?
    public let settling: WaterSettlingReport?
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
    public private(set) var cellRates = [WaterCellRates]()
    private var leveling: PoolLevelReport?
    private var settling: WaterSettlingReport?
    private let blocked: [Bool]
    private var state = hydro_water_state()
    private(set) var ground, soil, sediment: [UInt16]
    private var excavated: UInt64 = 0
    private var digs = 0
    private var initial: UInt64 = 0
    private var displaced = 0
    private var initialCount = 0
    private var support = [Int:[Double]]()
    // Only the interactive map needs the reduced image. CLI runs and session
    // exports keep using the full-resolution state without allocating a preview.
    private var overview: Overview?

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
        let version = field(8,4)
        guard version == 1 || version == 2 else { throw StudioError("This water session needs a newer version of Terrain Studio.") }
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
        guard version == (cellRates.isEmpty ? 1 : 2),
              field(12,4) == UInt64(source.n), UInt64(digs) <= count, count <= 512, count <= excavated/10,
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
            let input = raw.bindMemory(to:UInt8.self).baseAddress
            guard hydro_water_saved_side(input,raw.count) == Int32(n) else { return Int32(0) }
            return hydro_water_load(&state,&heights,input,raw.count)
        }
        guard loaded != 0, Int(state.side) == n, state.ticks <= 120, state.removed <= 512*65535 else {
            throw StudioError("The water session does not match its project.")
        }
        var cells = 0, centimetres: UInt64 = 0
        for i in heights.indices {
            if i%16384 == 0 { try Task.checkCancellation() }
            let r = state.rates[i]
            guard heights[i] <= source.height[i], heights[i] == source.height[i] || !blocked[i] else {
                throw StudioError("The water session does not match its project.")
            }
            if r.rain != 0 || r.spring != 0 || r.evaporation != 0 || r.inflow != 0 {
                let x = Int32(i%n), z = Int32(i/n), active = state.active
                guard x >= active.x0, x < active.x1, z >= active.z0, z < active.z1 else {
                    throw StudioError("A water source or sink lies outside the saved active region.")
                }
            }
            if Int(r.rain) != rain || r.spring != 0 || r.evaporation != 0 || r.inflow != 0 {
                var site = WaterCellRates(x: i%n, z: i/n)
                site.rainMM = Int(r.rain) == rain ? nil : Int(r.rain)
                site.springMM = Int(r.spring)
                site.evaporationMM = Int(r.evaporation)
                site.inflowMM = Int(r.inflow)
                cellRates.append(site)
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
        put(cellRates.isEmpty ? 1 : 2,4)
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
        leveling = nil
        settling = nil
        let loose = min(sediment[i],UInt16(cut))
        sediment[i] -= loose
        soil[i] -= min(soil[i],UInt16(cut)-loose)
        let old = Double(source.height[i]-before)/100
        let new = Double(source.height[i]-ground[i])/100
        for tolerance in support[i] ?? [] where old <= tolerance && new > tolerance { displaced += 1 }
        excavated += UInt64(cut)*10
        digs += 1
        overview?.cut(self, at: i)
        return Int(cut)
    }

    /// Replace local sources and sinks before the first tick. Keeping rates
    /// fixed for a run makes its water supply independently checkable on load.
    public func setCellRates(_ sites: [WaterCellRates]) throws {
        guard state.ticks == 0 else { throw StudioError("Reset before editing water sources and sinks.") }
        let width = source.n
        var seen = Set<SIMD2<Int>>()
        var next = [WaterCellRates]()
        for site in sites {
            guard seen.insert(site.id).inserted else { throw StudioError("Give one rate set per cell.") }
            if let value = try site.checked(width: width, rain: rain) { next.append(value) }
        }
        next.sort { $0.z == $1.z ? $0.x < $1.x : $0.z < $1.z }
        // All coordinates, widths, edge inflows and integer rates are valid
        // before the first C mutation. Clearing a site restores uniform rain.
        let defaults = hydro_rates(rain: UInt16(rain), spring: 0, evaporation: 0, inflow: 0)
        for old in cellRates {
            _ = hydro_water_source(&state, Int32(old.z*width+old.x), defaults)
        }
        if !cellRates.isEmpty && rain == 0 {
            // Remove stale marks if the user moved or cleared a source.
            state.active = hydro_water_auto()
            for i in ground.indices where state.depth[i] > 0 || ground[i] != source.height[i] {
                hydro_mark(&state.active, Int32(i%width), Int32(i/width))
            }
        }
        for site in next {
            let rates = hydro_rates(rain: UInt16(site.rainMM ?? rain), spring: UInt16(site.springMM),
                                    evaporation: UInt16(site.evaporationMM), inflow: UInt16(site.inflowMM))
            _ = hydro_water_source(&state, Int32(site.z*width+site.x), rates)
        }
        cellRates = next
        leveling = nil
        settling = nil
    }

    /// Correct accumulated 1 mm slopes only where the current shoreline
    /// can stay fixed. No ticks elapse and saved state needs no new fields.
    @discardableResult
    public func levelStillPools() throws -> PoolLevelReport {
        guard rain == 0 && cellRates.isEmpty else {
            throw StudioError("Set rain to zero and clear local rates before leveling pools.")
        }
        try Task.checkCancellation()
        var result = hydro_level_report()
        guard hydro_water_level_pools(&state,ground,&result) == 1 else {
            throw StudioError("The water state cannot be leveled.")
        }
        overview?.refreshAll()
        _ = try ledger()
        let report = PoolLevelReport(result)
        leveling = report
        settling = nil
        return report
    }

    /// Allow dry ground to receive water as the surface relaxes. This is
    /// explicit because it can change the shoreline without advancing time.
    @discardableResult
    public func settleWater() throws -> WaterSettlingReport {
        guard rain == 0 && cellRates.isEmpty else {
            throw StudioError("Set rain to zero and clear local rates before settling water.")
        }
        try Task.checkCancellation()
        let limit = hydro_water_settle_limit(state.side)
        var result = hydro_settle_report()
        guard hydro_water_settle(&state,ground,limit,&result) == 1 else {
            throw StudioError("The water state cannot be settled.")
        }
        overview?.refreshAll()
        _ = try ledger()
        let report = WaterSettlingReport(result,limit:limit)
        leveling = nil
        settling = report
        return report
    }

    public func step() throws {
        guard state.ticks < 120 else { throw StudioError("The preview has reached 120 ticks. Reset to start again.") }
        try Task.checkCancellation()
        guard hydro_water_step(&state,ground,hydro_water_auto()) != 0 else {
            throw StudioError("Water exceeds 65.535 m. Reduce the water supply or stop earlier.")
        }
        // The solver marks every cell whose depth changed, including cells
        // that dried out. Accumulate bounds until the next displayed frame.
        overview?.refresh(state.active)
        leveling = nil
        settling = nil
        _ = try ledger()
    }

    public func ledger() throws -> WaterLedger {
        let current = hydro_water_total(&state)
        let limits = try WaterCellRates.totals(cellRates, width: source.n, rain: rain, ticks: Int(state.ticks))
        guard state.added == limits.supplied, state.evaporated <= limits.lossLimit,
              current+state.removed+state.evaporated == initial+state.added else {
            throw StudioError("The water balance failed.")
        }
        return WaterLedger(ticks:Int(state.ticks),rainMM:rain,initialWaterL:initial,suppliedWaterL:state.added,
            drainedWaterL:state.removed,evaporatedWaterL:state.evaporated,waterL:current,excavatedL:excavated,
            digs:digs,initialInstances:initialCount,displacedInstances:displaced,
            cellRates:cellRates.isEmpty ? nil : cellRates)
    }

    /// The sheet draws an unfiltered image and positions the cursor at x/(n-1).
    /// Partition the source at those same pixel edges, including both endpoints.
    /// Keep static features separate so a receding pool reveals the current cuts.
    private final class Overview {
        let n, side: Int
        private let edges: [Int]
        private var dry, image: [SIMD3<Float>]
        private var dirty = hydro_water_auto()

        init(_ session: WaterSession) {
            let n = session.source.n, side = min(n,129), step = (n-1)/(side-1)
            self.n = n
            self.side = side
            edges = (0..<side).map { ($0*(n-1)+side-1)/side } + [n]
            dry = (0..<(side*side)).map { pixel in
                let i = ((pixel/side)*n+pixel%side)*step
                let f = Float(session.ground[i])/(Float(session.source.relief)*100)
                return SIMD3<Float>(0.15,0.19,0.2)+SIMD3(repeating:f*0.32)
            }
            image = []
            for i in session.support.keys where supported(session, at:i) {
                dry[pixel(i)] = SIMD3(0.43,0.79,0.35)
            }
            for i in session.blocked.indices where session.blocked[i] {
                dry[pixel(i)] = SIMD3(0.81,0.52,0.21)
            }
            if session.digs > 0 {
                for i in session.ground.indices where session.ground[i] < session.source.height[i] {
                    cut(session, at:i)
                }
            }
            image = dry
            refreshAll()
        }

        private func bin(_ x: Int) -> Int { min(side-1,x*side/(n-1)) }
        private func pixel(_ i: Int) -> Int { bin(i/n)*side+bin(i%n) }
        private func supported(_ session: WaterSession, at i: Int) -> Bool {
            let drop = Double(session.source.height[i]-session.ground[i])/100
            return session.support[i]?.contains(where: { drop <= $0 }) == true
        }

        func cut(_ session: WaterSession, at i: Int) {
            let p = pixel(i)
            if !supported(session, at:i) { dry[p] = SIMD3(0.85,0.44,0.35) }
            hydro_mark(&dirty,Int32(p%side),Int32(p/side))
        }

        func refreshAll() {
            dirty = hydro_region(x0:0,z0:0,x1:Int32(side),z1:Int32(side))
        }

        func refresh(_ region: hydro_region) {
            guard region.x1 > region.x0, region.z1 > region.z0 else { return }
            hydro_mark(&dirty,Int32(bin(Int(region.x0))),Int32(bin(Int(region.z0))))
            hydro_mark(&dirty,Int32(bin(Int(region.x1)-1)),Int32(bin(Int(region.z1)-1)))
        }

        func colors(_ session: WaterSession) -> [SIMD3<Float>] {
            guard dirty.x1 > dirty.x0 else { return image }
            let depth = UnsafeBufferPointer(start:session.state.depth,count:n*n)
            let blocked = session.blocked
            for z in Int(dirty.z0)..<Int(dirty.z1) {
                for x in Int(dirty.x0)..<Int(dirty.x1) {
                    let p = z*side+x
                    var deepest: UInt16 = 0
                    for row in edges[z]..<edges[z+1] {
                        let start = row*n
                        for i in (start+edges[x])..<(start+edges[x+1]) where depth[i] > deepest && !blocked[i] {
                            deepest = depth[i]
                        }
                    }
                    if deepest > 0 {
                        let f = min(1,Float(deepest)/200)
                        image[p] = SIMD3(0.08,0.64-0.32*f,0.89-0.16*f)
                    } else {
                        image[p] = dry[p]
                    }
                }
            }
            dirty = hydro_water_auto()
            return image
        }
    }

    public func frame(x: Int,z: Int) throws -> WaterFrame {
        let selected = try index(x,z)
        let map = overview ?? Overview(self)
        overview = map
        return WaterFrame(ledger:try ledger(),leveling:leveling,settling:settling,width:source.n,displayWidth:map.side,elevationCM:ground[selected],
            depthMM:state.depth[selected],blocked:blocked[selected],
            coordinate:source.gridReference?.coordinate(x:x,z:z,heightCM:ground[selected]),
            place:source.gridReference?.place(x:Double(x),z:Double(z)),colors:map.colors(self))
    }

    public func export(to folder: URL, replacing: Bool = false) throws {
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
        try TerrainWriter.write(map,to:folder,transient:water,scatter:surviving,volume:stack,simulation:totals,
                                replacing:replacing)
    }

    private struct SurfaceReceipt: Encodable {
        let simulation: WaterLedger
        let leveling: PoolLevelReport?
        let settling: WaterSettlingReport?
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count >= 6 else { throw StudioError(verbatim:Engine.help) }
        let p = try Project.read(Data(contentsOf:URL(fileURLWithPath:args[1])))
        var ticks: Int?, destination: URL?, rain: Int?, resume: URL?, session: URL?
        var rates = [SIMD2<Int>: WaterCellRates]()
        var specified = [String: Set<SIMD2<Int>>]()
        // Each cut is addressed by sample or by projected metres, in argument order.
        var operations = [(tick:Int,cell:(Int,Int)?,metres:(Double,Double)?,cut:Int)]()
        var surfaceOperation: String?, index = 2
        while index < args.count {
            let option = args[index]
            index += 1
            if option == "--level-pools" || option == "--settle-water" {
                guard surfaceOperation == nil else {
                    throw StudioError("Choose one surface operation, --level-pools or --settle-water.")
                }
                surfaceOperation = option
                continue
            }
            guard index < args.count else { throw StudioError(verbatim:Engine.help) }
            let value = args[index]
            index += 1
            switch option {
            case "--ticks" where ticks == nil:
                guard let t = Int(value), (0...120).contains(t) else { throw StudioError(verbatim:Engine.help) }
                ticks = t
            case "--rain-mm" where rain == nil:
                guard let r = Int(value), (0...10).contains(r) else { throw StudioError(verbatim:Engine.help) }
                rain = r
            case "--spring", "--evaporate", "--inflow", "--rain-at":
                let fields = value.split(separator:",",omittingEmptySubsequences:false)
                guard fields.count == 3, let x = Int(fields[0]), let z = Int(fields[1]),
                      let amount = Int(fields[2]) else { throw StudioError(verbatim:Engine.help) }
                let cell = SIMD2(x,z)
                guard specified[option, default: []].insert(cell).inserted else {
                    throw StudioError("Each cell may have only one value for \(option).")
                }
                var site = rates[cell] ?? WaterCellRates(x:x,z:z)
                switch option {
                case "--spring": site.springMM = amount
                case "--evaporate": site.evaporationMM = amount
                case "--inflow": site.inflowMM = amount
                default: site.rainMM = amount
                }
                rates[cell] = site
            case "--out" where destination == nil:
                guard !value.isEmpty, value.lowercased().hasSuffix(".terrain") else { throw StudioError(verbatim:Engine.help) }
                destination = URL(fileURLWithPath:value)
            case "--resume" where resume == nil:
                guard value.lowercased().hasSuffix("."+sessionExtension) else { throw StudioError(verbatim:Engine.help) }
                resume = URL(fileURLWithPath:value)
            case "--save-session" where session == nil:
                guard value.lowercased().hasSuffix("."+sessionExtension) else { throw StudioError(verbatim:Engine.help) }
                session = URL(fileURLWithPath:value)
            case "--dig":
                let fields = value.split(separator:",",omittingEmptySubsequences:false)
                let v = fields.compactMap { Int($0) }
                guard fields.count == 4, v.count == 4, v[0] >= (operations.last?.tick ?? 0),
                      operations.count < 512 else { throw StudioError(verbatim:Engine.help) }
                operations.append((v[0],(v[1],v[2]),nil,v[3]))
            case "--dig-at":
                let fields = value.split(separator:",",omittingEmptySubsequences:false)
                guard fields.count == 4, let tick = Int(fields[0]), let e = Double(fields[1]), let n = Double(fields[2]),
                      let cut = Int(fields[3]), e.isFinite, n.isFinite, tick >= (operations.last?.tick ?? 0),
                      operations.count < 512 else { throw StudioError(verbatim:Engine.help) }
                operations.append((tick,nil,(e,n),cut))
            default: throw StudioError(verbatim:Engine.help)
            }
        }
        guard let ticks, destination != nil || session != nil, (operations.last?.tick ?? 0) <= ticks else {
            throw StudioError(verbatim:Engine.help)
        }
        for url in [destination,session] {
            if let url, FileManager.default.fileExists(atPath:url.path) {
                throw StudioError("Choose a new path for \(url.lastPathComponent). The destination already exists.")
            }
        }
        let water: WaterSession
        if let resume {
            guard rates.isEmpty else { throw StudioError("Resume uses the saved cell rates. Start a new run to change them.") }
            water = try Self(project:p,resuming:Data(contentsOf:resume))
            let elapsed = try water.ledger()
            // Saved ticks and cuts are already part of the state. Later cuts keep their absolute ticks.
            guard rain == nil || rain == elapsed.rainMM, elapsed.ticks <= ticks,
                  (operations.first?.tick ?? elapsed.ticks) >= elapsed.ticks else {
                throw StudioError("The session stopped at tick \(elapsed.ticks) with \(elapsed.rainMM) mm of rain. Use that rain rate, a later --ticks and cuts from that tick onwards.")
            }
        } else {
            water = try Self(project:p,rainMM:rain ?? Int(p["waterRain"]))
            try water.setCellRates(Array(rates.values))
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
        if surfaceOperation == "--level-pools" { try water.levelStillPools() }
        if surfaceOperation == "--settle-water" { try water.settleWater() }
        // Build both results before installing either, so a failure leaves no partial pair.
        let record = try session.map { _ in try water.saved() }
        if let destination { try water.export(to:destination) }
        if let session, let record { try record.write(to:session,options:.withoutOverwriting) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        if surfaceOperation != nil {
            let result = try SurfaceReceipt(simulation:water.ledger(),leveling:water.leveling,settling:water.settling)
            return String(decoding:try encoder.encode(result),as:UTF8.self)
        }
        return String(decoding:try encoder.encode(water.ledger()),as:UTF8.self)
    }
}
