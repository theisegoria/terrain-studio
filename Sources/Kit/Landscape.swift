import Foundation

protocol HeightPredictor {
    func predict(_ heights: [UInt16], n: Int, project: Project, mask: [Bool]) throws -> [UInt16]
}

extension ErosionNetwork: HeightPredictor {}
extension TerrainUNet: HeightPredictor {}

struct Landscape {
    private(set) var gridReference: GridReference?
    let n: Int
    let height: [UInt16]
    let original: [UInt16]
    let soil: [UInt16]
    let sediment: [UInt16]
    let protected: [Bool]
    let water: Drainage
    private(set) var threshold: UInt32
    let relief: Double

    static func noise(_ u: Double, _ v: Double, seed: Int) -> Double {
        func hash(_ x: Int, _ z: Int) -> Double {
            var h = UInt32(truncatingIfNeeded: x &* 374761393 &+ z &* 668265263 &+ seed &* 1013904223)
            h = (h ^ (h >> 13)) &* 1274126177
            return Double(h ^ (h >> 16)) / Double(UInt32.max)
        }
        let x = Int(floor(u)), z = Int(floor(v))
        let a = u - Double(x), b = v - Double(z)
        let s = a * a * (3 - 2 * a), t = b * b * (3 - 2 * b)
        let top = hash(x, z) * (1 - s) + hash(x + 1, z) * s
        let bottom = hash(x, z + 1) * (1 - s) + hash(x + 1, z + 1) * s
        return top * (1 - t) + bottom * t
    }

    static func ridge(_ u: Double, _ v: Double, seed: Int) -> Double {
        var result = 0.0, scale = 4.0, gain = 0.5
        for layer in 0..<6 {
            let nt = noise(u * scale + 1.4, v * scale + 1.7, seed: seed + layer)
            result += gain * (1 - abs(2 * nt - 1))
            gain *= 0.55
            scale *= 2.05
        }
        return result
    }

    /// Export, training and standalone previews always start from the source.
    init(_ p: Project, size n: Int, model: (any HeightPredictor)? = nil, cancellable: Bool = true) throws {
        var surface = try TerrainSource(p, size: n).generate(cancellable: cancellable)
        if let layers = p.brushes {
            try BrushLayer.validate(layers)
            for layer in layers { try surface.apply(layer) }
        }
        var area: [UInt32]?
        try self.init(p, surface: surface, settings: ErosionSettings(p, learned: model != nil),
                      model: model, runoff: &area, cancellable: cancellable)
    }

    /// Input runoff depends on the painted height field alone. Keep just the
    /// area array when the editor changes transport or erosion parameters.
    init(_ p: Project, surface: TerrainSurface, settings: ErosionSettings, model: (any HeightPredictor)?,
         runoff: inout [UInt32]?, cancellable: Bool = true) throws {
        func checkpoint() throws { if cancellable { try Task.checkCancellation() } }
        try checkpoint()
        let n = surface.n, count = n * n
        let mask = surface.protected
        var h = surface.height
        var soil = h.map { min($0 / 7, 160) }
        var sediment = [UInt16](repeating: 0, count: count)
        if let model {
            h = try model.predict(h, n: n, project: p, mask: mask)
            soil = h.map { min($0 / 7, 160) }
        } else if !settings.skipsErosion {
            // Each sample contributes at least itself, so the rain term is
            // constant. Only fluvial incision needs the initial drainage.
            let rain = settings.rain * 0.31
            let constantCut = settings.hasHydraulicErosion ? settings.hydraulicFactor * rain : 0
            let cut: [Double]?
            if settings.needsRunoff {
                let areas: [UInt32]
                if let runoff { areas = runoff }
                else {
                    areas = try Drainage(h, size: n, checkpoint: checkpoint).area
                    runoff = areas
                }
                cut = areas.map { area in
                    let channel = min(8,sqrt(Double(area)) * 0.31)
                    return settings.hydraulicFactor * (rain + settings.power * max(0,channel - 0.31))
                }
            } else {
                cut = nil
            }
            let cardinal = [1, -1, n, -n]
            // Mutate pairs conservatively. Reverse scan order every pass to reduce directional bias.
            for pass in 0..<Int(settings.passes) {
                if cancellable { try Task.checkCancellation() }
                var moved = false
                for index in (n + 1)..<(count - n - 1) {
                    if cancellable && index.isMultiple(of: 16_384) { try Task.checkCancellation() }
                    let i = pass % 2 == 0 ? index : count - 1 - index
                    if i % n == 0 || i % n == n - 1 || mask[i] { continue }
                    var target = i
                    for d in cardinal where h[i + d] < h[target] && !mask[i + d] { target = i + d }
                    if target == i { continue }
                    let drop = Int(h[i]) - Int(h[target])
                    let thermal = max(0, Double(drop) - settings.talus * 100) * settings.thermalFactor
                    let rate = cut?[i] ?? constantCut
                    var hydraulic = 0.0
                    if rate > 0 {
                        let hardness = sediment[i] > 0 ? settings.sand : (soil[i] > 0 ? settings.earth : settings.bedrock)
                        hydraulic = rate * sqrt(Double(drop)) * hardness * (2 - settings.deposition)
                    }
                    let transfer = UInt16(min(drop / 2, Int((thermal + hydraulic).rounded())))
                    if transfer == 0 { continue }
                    moved = true
                    let loose = min(transfer, sediment[i])
                    sediment[i] -= loose
                    soil[i] -= min(soil[i], transfer - loose)
                    h[i] -= transfer
                    h[target] += transfer
                    sediment[target] += transfer
                }
                // With no changes, reversing the visit order cannot change
                // any sample's chosen neighbour, material or transfer.
                if !moved { break }
            }
        }
        gridReference = p.gridReference
        self.n = n
        self.height = h
        self.original = surface.height
        self.soil = soil
        self.sediment = sediment
        self.protected = mask
        self.water = try Drainage(h, size: n, checkpoint: checkpoint)
        self.threshold = UInt32(max(4, Double(count) * p["catchment"] / 100))
        self.relief = surface.relief
    }

    func updatingMetadata(_ p: Project) -> Self {
        var copy = self
        copy.gridReference = p.gridReference
        copy.threshold = UInt32(max(4, Double(height.count) * p["catchment"] / 100))
        return copy
    }

    init(rebuilding source: Landscape, heights: [UInt16], soil: [UInt16], sediment: [UInt16]) {
        gridReference = source.gridReference
        n = source.n
        height = heights
        original = source.original
        self.soil = soil
        self.sediment = sediment
        protected = source.protected
        water = Drainage(heights,size:n)
        threshold = source.threshold
        relief = source.relief
    }

    func wetness(at i: Int) -> UInt8 {
        if water.level[i] > height[i] { return 255 }
        return UInt8(min(255, UInt64(water.area[i]) * 255 / UInt64(threshold)))
    }

    var wetness: [UInt8] { height.indices.map(wetness(at:)) }
}

/// The generator and its cache key are one value. Inputs are compared by
/// content, so replacing a raster under the same file name invalidates it.
struct TerrainSource: Equatable, Sendable {
    let n: Int
    let input: Data?
    let inputName: String?
    let exact: Bool
    let generator: LandformGenerator
    let relief, protection: Double

    init(_ p: Project, size: Int) throws {
        try p.validateHeightInput()
        n = size
        input = p.input
        inputName = p.inputName
        exact = p.usesCentimetres
        generator = LandformGenerator(p)
        relief = p["relief"]
        protection = p["plateau"]
    }

    func generate(cancellable: Bool = true) throws -> TerrainSurface {
        if cancellable { try Task.checkCancellation() }
        let source = try input.map { try HeightMap(bytes: $0, name: inputName ?? "height.pgm") }
        let seed = generator.seed
        let relief = exact ? max(5,Double(source?.samples.max() ?? 0)/100) : self.relief
        let count = n * n
        var h = [UInt16](repeating: 0, count: count)
        var mask = [Bool](repeating: false, count: count)
        for z in 0..<n {
            if cancellable && z % 16 == 0 { try Task.checkCancellation() }
            let v = Double(z) / Double(n - 1)
            let channel = 0.5 + 0.105 * sin(7.8 * v + Double(seed % 31) * 0.12) + 0.035 * sin(16 * v)
            for x in 0..<n {
                let u = Double(x) / Double(n - 1), i = z * n + x
                var f: Double
                if let source, exact {
                    let stride = (source.n-1)/(n-1)
                    guard stride > 0, stride*(n-1) == source.n-1 else {
                        throw StudioError("Centimetre previews must use an exact grid subdivision.")
                    }
                    let cm = source.samples[z*stride*source.n + x*stride]
                    if protection <= 0 { h[i] = cm; continue }
                    f = Double(cm)/(100*relief)
                } else if let source { f = source.value(u, v) }
                else {
                    f = generator.value(u,v,channel:channel)
                }
                if protection > 0 {
                    let dx = u - 0.235, dz = v - 0.585
                    let radius = sqrt(dx * dx + dz * dz)
                    let blend = max(0, min(1, 1 + (protection - radius) * 35))
                    f += (0.45 - f) * blend
                    mask[i] = radius < protection
                }
                h[i] = UInt16(min(65535, max(0, (f * relief * 100).rounded())))
            }
        }
        return TerrainSurface(n: n, relief: relief, height: h, protected: mask)
    }
}

struct TerrainSurface: Sendable {
    let n: Int
    let relief: Double
    var height: [UInt16]
    var protected: [Bool]

    /// Grid coordinates, including the last row and column. Match the b–c
    /// diagonal used for picking, the visible mesh and the glTF export.
    static func triangle(at p: SIMD2<Double>, side: Int) -> (indices: SIMD3<Int>, weights: SIMD3<Double>) {
        let x = min(Int(p.x), side - 2), z = min(Int(p.y), side - 2)
        let u = p.x - Double(x), v = p.y - Double(z)
        let i = z * side + x
        if u + v > 1 {
            return (SIMD3(i + side + 1, i + 1, i + side), SIMD3(u + v - 1, 1 - v, 1 - u))
        }
        return (SIMD3(i, i + 1, i + side), SIMD3(1 - (u + v), u, v))
    }

    mutating func apply(_ brush: BrushLayer, bounds: BrushLayer.Bounds? = nil) throws {
        try brush.apply(to: &height, mask: &protected, size: n, relief: relief, bounds: bounds ?? brush.bounds(size: n))
    }
}

struct ErosionSettings: Equatable, Sendable {
    let learned: Bool
    let passes, rain, talus, power, deposition: Double
    let thermalFactor, hydraulicFactor, bedrock, earth, sand: Double

    var hasHydraulicErosion: Bool {
        hydraulicFactor > 0 && rain > 0 && deposition < 2 && (bedrock > 0 || earth > 0 || sand > 0)
    }

    var skipsErosion: Bool {
        !learned && (passes < 1 || (thermalFactor == 0 && !hasHydraulicErosion))
    }

    var needsRunoff: Bool {
        !learned && passes >= 1 && hasHydraulicErosion && power > 0
    }

    init(_ p: Project, learned: Bool) {
        self.learned = learned
        passes = p["iterations"]
        rain = p["rain"]
        talus = p["talus"]
        power = p["flowEnabled"] > 0.5 ? rain : 0
        deposition = p["deposition"]
        thermalFactor = p["thermalEnabled"] > 0.5 ? 0.18 : 0
        hydraulicFactor = p["hydraulicEnabled"] > 0.5 ? p["pickup"] * p["transport"] : 0
        bedrock = 1 - p["bedrockHardness"]
        earth = 1 - p["soilHardness"]
        sand = 1 - p["sandHardness"]
    }
}
