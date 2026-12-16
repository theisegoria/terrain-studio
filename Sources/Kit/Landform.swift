import Foundation

/// Stable command-line and document identifiers. Absent means the original
/// river valley. All distances here are fractions of the map before erosion.
public enum Landform: String, CaseIterable, Codable, Sendable {
    case valley, highlands, canyon, caldera, islands

    public var title: String {
        switch self {
        case .valley: "River valley"
        case .highlands: "Highlands"
        case .canyon: "Terraced canyon"
        case .caldera: "Caldera"
        case .islands: "Island chain"
        }
    }
}

public extension Project {
    var sourceLandform: Landform {
        get { landform ?? .valley }
        set { landform = newValue == .valley ? nil : newValue }
    }
}

struct LandformGenerator: Equatable, Sendable {
    let shape: Landform
    let seed: Int
    let ridges, scale, warp: Double
    let shiftX, shiftZ: Double

    init(_ project: Project) {
        shape = project.sourceLandform
        seed = Int(project["seed"])
        ridges = project["ridges"]
        scale = project["featureScale"]
        warp = project["warp"]
        shiftX = 0.08 * (Landscape.noise(1,0,seed:seed+110) - 0.5)
        shiftZ = 0.08 * (Landscape.noise(0,1,seed:seed+111) - 0.5)
    }

    private func ramp(_ low: Double, _ high: Double, _ value: Double) -> Double {
        let t = min(1,max(0,(value-low)/(high-low)))
        return t*t*(3-2*t)
    }

    func value(_ u: Double, _ v: Double, channel: Double) -> Double {
        let baseX = (u-0.5)/scale, baseZ = (v-0.5)/scale
        var x = scale == 1 ? u : baseX+0.5
        var z = scale == 1 ? v : baseZ+0.5
        if warp > 0 {
            let bend = 0.22 * warp
            x += bend * (Landscape.noise(baseX*3,baseZ*3,seed:seed+61)-0.5)
            z += bend * (Landscape.noise(baseX*3,baseZ*3,seed:seed+79)-0.5)
        }
        let ridge = Landscape.ridge(x,z,seed:seed)
        let rough = Landscape.noise(x*18,z*18,seed:seed)
        switch shape {
        case .valley:
            // Preserve the original operation order at the default settings.
            let bank = min(1,abs(x-channel)*2.8)
            var f = 0.035 + 0.18*(1-v) + pow(bank,0.82)*(0.12 + 0.62*ridge*ridges)
            f += 0.035*rough
            return f
        case .highlands:
            let massif = Landscape.noise(x*2.8,z*2.8,seed:seed+23)
            let spine = ramp(0.12,0.9,massif)
            let divide = abs(2*Landscape.noise(x*3.3,z*3.3,seed:seed+8)-1)
            let peaks = 0.17 + 0.64*ridge*ridge*ridges + 0.16*spine
            return 0.045 + peaks*(0.4 + 0.6*ramp(0,0.24,divide)) + 0.05*rough
        case .canyon:
            let bend = 0.055*(Landscape.noise(x*3,z*5,seed:seed+9)-0.5)
            let d = abs(x-channel+bend)
            let step = 0.08*ramp(0.028,0.065,d) + 0.24*ramp(0.078,0.098,d)
                     + 0.19*ramp(0.14,0.165,d) + 0.16*ramp(0.22,0.235,d)
            let rim = ramp(0.04,0.28,d)
            return 0.025 + 0.13*(1-v) + step + rim*(0.14*ridge*ridges+0.026*rough)
        case .caldera:
            // Anchor the ring to the map and vary its radius with erosion-resistant spurs.
            let dx = (x-0.5-shiftX)*1.07, dz = z-0.5-shiftZ
            let radius = (dx*dx+dz*dz).squareRoot()
            let rim = 0.26 + (Landscape.noise(x*6,z*6,seed:seed+12)-0.5)*0.055
            let wall = ramp(rim-0.105,rim,radius)*(1-ramp(rim,rim+0.21,radius))
            return 0.05 + wall*(0.52 + 0.39*ridge*ridges) + 0.045*rough + 0.07*ramp(0.15,0.48,radius)
        case .islands:
            let distance = abs(z-0.48-(x-0.5)*0.42 + shiftZ)
            let chain = 1-ramp(0.08,0.44,distance)
            let headland = Landscape.noise(x*5.8,z*5.8,seed:seed+28)
            let shoal = Landscape.noise(x*11,z*11,seed:seed+35)
            let coastline = min(min(u,1-u),min(v,1-v))
            let coast = 0.65*headland + 0.23*shoal + 0.4*chain - 0.695
            return max(0,coast)*(0.8 + 0.95*ridge*ridges)*ramp(0.015,0.13,coastline)
        }
    }
}

/// Shaded surface at a reduced resolution. Use the physical solver, including
/// the document's strokes and protected plateau. Water and instancing are
/// separate stages and would obscure the differences between ground shapes.
public struct LandformPreview: Sendable {
    public let shape: Landform
    public let side: Int
    public let lowCM, highCM: Int
    public let pixels: Data

    public init(project: Project, shape: Landform) throws {
        guard project.input == nil else { throw StudioError("Choose a procedural landscape.") }
        var draft = project
        draft.sourceLandform = shape
        guard let power = Int(exactly:project["power"]), (6...11).contains(power) else {
            throw StudioError("Choose a grid exponent from 6 to 11.")
        }
        let n = min(257,(1 << power)+1)
        let map = try Landscape(draft,size:n)
        self.shape = shape
        side = n
        lowCM = Int(map.height.min() ?? 0)
        highCM = Int(map.height.max() ?? 0)
        let spacing = max(0.1, map.relief / Double(n-1))
        let stops: [SIMD3<Double>] = [
            .init(40,76,70), .init(94,133,86), .init(169,167,104),
            .init(157,129,103), .init(201,195,177), .init(247,247,241)
        ]
        var data = Data(capacity:n*n*4)
        for z in 0..<n {
            try Task.checkCancellation()
            for x in 0..<n {
                let i = z*n+x
                let h = Double(map.height[i])
                let dx = Double(Int(map.height[x+1 < n ? i+1:i])-Int(map.height[x > 0 ? i-1:i])) / (200*spacing)
                let dz = Double(Int(map.height[z+1 < n ? i+n:i])-Int(map.height[z > 0 ? i-n:i])) / (200*spacing)
                let light = (0.64 + 0.51*dx + 0.57*dz) / sqrt(1+dx*dx+dz*dz)
                let ramp = min(5, h/(100*map.relief)*5)
                let k = min(4,Int(ramp)), u = ramp-Double(k)
                let base = stops[k]*(1-u) + stops[k+1]*u
                let rgb = h == 0 ? SIMD3<Double>(26,51,62) : base * (0.65 + 0.55*light)
                for channel in 0..<3 { data.append(UInt8(clamping:Int(rgb[channel].rounded()))) }
                data.append(255)
            }
        }
        pixels = data
    }
}
