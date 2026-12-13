import Foundation

protocol HeightPredictor {
    func predict(_ heights: [UInt16], n: Int, project: Project, mask: [Bool]) throws -> [UInt16]
}

extension ErosionNetwork: HeightPredictor {}
extension TerrainUNet: HeightPredictor {}

struct Landscape {
    let gridReference: GridReference?
    let n: Int
    let height: [UInt16]
    let original: [UInt16]
    let soil: [UInt16]
    let sediment: [UInt16]
    let protected: [Bool]
    let water: Drainage
    let threshold: UInt32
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

    init(_ p: Project, size n: Int, model: (any HeightPredictor)? = nil, cancellable: Bool = true) throws {
        try p.validateHeightInput()
        gridReference = p.gridReference
        let source = try p.input.map { try HeightMap(bytes: $0, name: p.inputName ?? "height.pgm") }
        let seed = Int(p["seed"]), erosion = Int(p["iterations"])
        let exact = p.usesCentimetres
        let relief = exact ? max(5,Double(source?.samples.max() ?? 0)/100) : p["relief"]
        let rain = p["rain"], talus = p["talus"], protection = p["plateau"]
        let count = n * n
        let ridgeGain = p["ridges"]
        var h = [UInt16](repeating: 0, count: count)
        var mask = [Bool](repeating: false, count: count)
        for z in 0..<n {
            if cancellable && z % 64 == 0 { try Task.checkCancellation() }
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
                    let bank = min(1, abs(u - channel) * 2.8)
                    let ridge = Self.ridge(u, v, seed: seed)
                    f = 0.035 + 0.18 * (1 - v) + pow(bank, 0.82) * (0.12 + 0.62 * ridge * ridgeGain)
                    f += 0.035 * Self.noise(u * 18, v * 18, seed: seed)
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
        if let layers = p.brushes {
            try BrushLayer.validate(layers)
            for layer in layers {
                try layer.apply(to: &h, mask: &mask, size: n, relief: relief)
            }
        }
        let original = h
        var soil = h.map { min($0 / 7, 160) }
        var sediment = [UInt16](repeating: 0, count: count)
        if let model {
            h = try model.predict(h, n: n, project: p, mask: mask)
            soil = h.map { min($0 / 7, 160) }
        } else if erosion > 0 {
            let runoff = Drainage(h, size: n)
            let power = p["flowEnabled"] > 0.5 ? rain : 0
            let transport = p["transport"], pickup = p["pickup"], deposition = p["deposition"]
            let thermalFactor = p["thermalEnabled"] > 0.5 ? 0.18 : 0
            let hydraulicFactor = p["hydraulicEnabled"] > 0.5 ? pickup * transport : 0
            let bedrock = 1 - p["bedrockHardness"], earth = 1 - p["soilHardness"], sand = 1 - p["sandHardness"]
            let cut = runoff.area.map { area in
                let channel = min(8,sqrt(Double(area)) * 0.31)
                return hydraulicFactor * (rain * min(0.31,channel) + power * max(0,channel - 0.31))
            }
            let cardinal = [1, -1, n, -n]
            // Mutate pairs conservatively. Reverse scan order every pass to reduce directional bias.
            for pass in 0..<erosion {
                if cancellable { try Task.checkCancellation() }
                for index in (n + 1)..<(count - n - 1) {
                    let i = pass % 2 == 0 ? index : count - 1 - index
                    if i % n == 0 || i % n == n - 1 || mask[i] { continue }
                    var target = i
                    for d in cardinal where h[i + d] < h[target] && !mask[i + d] { target = i + d }
                    if target == i { continue }
                    let drop = Int(h[i]) - Int(h[target])
                    let thermal = max(0, Double(drop) - talus * 100) * thermalFactor
                    let hardness = sediment[i] > 0 ? sand : (soil[i] > 0 ? earth : bedrock)
                    let hydraulic = cut[i] * sqrt(Double(drop)) * hardness * (2 - deposition)
                    let transfer = UInt16(min(drop / 2, Int((thermal + hydraulic).rounded())))
                    if transfer == 0 { continue }
                    let loose = min(transfer, sediment[i])
                    sediment[i] -= loose
                    soil[i] -= min(soil[i], transfer - loose)
                    h[i] -= transfer
                    h[target] += transfer
                    sediment[target] += transfer
                }
            }
        }
        self.n = n
        self.height = h
        self.original = original
        self.soil = soil
        self.sediment = sediment
        self.protected = mask
        self.water = Drainage(h, size: n)
        self.threshold = UInt32(max(4, Double(count) * p["catchment"] / 100))
        self.relief = relief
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

    var wetness: [UInt8] {
        height.indices.map { i in
            if water.level[i] > height[i] { return 255 }
            return UInt8(min(255, UInt64(water.area[i]) * 255 / UInt64(threshold)))
        }
    }
}
