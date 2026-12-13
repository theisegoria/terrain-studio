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
    public let colors: [SIMD3<Float>]
}

/// Single-owner, non-Sendable session. Retains pipe remainders and drainage
/// counters through edits. The app confines it to an actor and the CLI to one thread.
public final class WaterSession {
    private let source: Landscape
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

    public init(project: Project, rainMM: Int) throws {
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
            coordinate:source.gridReference?.coordinate(x:x,z:z,heightCM:ground[selected]),colors:colors)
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
        var ticks: Int?, destination: URL?, rain: Int?
        var operations = [(Int,Int,Int,Int)]()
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
            case "--dig":
                let fields = value.split(separator:",",omittingEmptySubsequences:false)
                let v = fields.compactMap { Int($0) }
                guard fields.count == 4, v.count == 4, v[0] >= (operations.last?.0 ?? 0),
                      operations.count < 512 else { throw StudioError(Engine.help) }
                operations.append((v[0],v[1],v[2],v[3]))
            default: throw StudioError(Engine.help)
            }
        }
        guard let ticks, let destination, (operations.last?.0 ?? 0) <= ticks else { throw StudioError(Engine.help) }
        let session = try Self(project:p,rainMM:rain ?? Int(p["waterRain"]))
        var i = 0
        for tick in 0...ticks {
            if tick > 0 { try session.step() }
            while i < operations.count && operations[i].0 == tick {
                let (_,x,z,cut) = operations[i]
                try session.dig(x:x,z:z,centimetres:cut)
                i += 1
            }
        }
        try session.export(to:destination)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        return String(decoding:try encoder.encode(session.ledger()),as:UTF8.self)
    }
}
