import Foundation
import simd

/// Ordered constructive geometry in world metres, Y up. Terrain physics uses
/// the original height field. A material labels the surface that won the CSG.
public struct VolumeLayer: Codable, Sendable, Equatable {
    public enum Operation: String, Codable, Sendable { case add, carve }
    public enum Shape: String, Codable, Sendable { case sphere, box, tunnel }
    public let operation: Operation
    public let shape: Shape
    public let material: UInt8
    public let points: [SIMD3<Double>]
    public let radius: Double?
    public let halfExtents: SIMD3<Double>?
    public let enabled: Bool?
    public let noise: VolumeNoise?

    public init(operation: Operation, shape: Shape, material: UInt8, points: [SIMD3<Double>],
                radius: Double? = nil, halfExtents: SIMD3<Double>? = nil, enabled: Bool? = nil,
                noise: VolumeNoise? = nil) {
        self.operation = operation
        self.shape = shape
        self.material = material
        self.points = points
        self.radius = radius
        self.halfExtents = halfExtents
        self.enabled = enabled
        self.noise = noise
    }

    func distance(_ p: SIMD3<Double>) -> Double {
        let d = primitiveDistance(p)
        guard let noise else { return d }
        return d-noise.displacement(p)
    }

    private func primitiveDistance(_ p: SIMD3<Double>) -> Double {
        switch shape {
        case .sphere: return simd_length(p-points[0])-radius!
        case .box:
            let delta = simd_abs(p-points[0])-halfExtents!
            return simd_length(simd_max(delta,.zero))+min(0,simd_reduce_max(delta))
        case .tunnel:
            var closest = Double.infinity
            for i in 1..<points.count {
                let edge = points[i]-points[i-1], v = p-points[i-1]
                let t = max(0,min(1,simd_dot(v,edge)/simd_length_squared(edge)))
                closest = min(closest,simd_length_squared(v-t*edge))
            }
            return sqrt(closest)-radius!
        }
    }
}

public struct VolumeStack: Codable, Sendable, Equatable {
    public enum Mesher: String, Codable, Equatable, Sendable {
        case surfaceNets, dualContouring
    }

    public var mesher: Mesher?
    public var reconstruction: Mesher { mesher ?? .surfaceNets }
    public var cellM: Double?
    public var layers: [VolumeLayer]
    public var spacing: Double { cellM ?? 0.5 }
    public var active: [VolumeLayer] { layers.filter { $0.enabled != false } }

    public init(cellM: Double? = nil, layers: [VolumeLayer], mesher: Mesher? = .dualContouring) {
        self.mesher = mesher
        self.cellM = cellM
        self.layers = layers
    }

    public func validate(width: Int) throws {
        let cell = spacing, limit = Double(width-1)
        guard [0.25,0.5,1,2].contains(cell), layers.count <= 32 else {
            throw StudioError("Use a 0.25, 0.5, 1 or 2 metre volume grid and at most 32 layers.")
        }
        if !active.isEmpty, limit/cell > 512 {
            throw StudioError("Use at most 512 volume cells across the map. Increase cell size or reduce the map resolution.")
        }
        let invalid = StudioError("Invalid volume layer. Check its shape, dimensions, material and map bounds.")
        for layer in layers {
            let extent: SIMD3<Double>
            guard layer.material != 0, !layer.points.isEmpty, layer.points.count <= 32 else { throw invalid }
            switch layer.shape {
            case .sphere, .tunnel:
                guard let radius = layer.radius, layer.halfExtents == nil,
                      layer.shape == .sphere ? layer.points.count == 1 : layer.points.count >= 2 else { throw invalid }
                extent = SIMD3(repeating:radius)
            case .box:
                guard let half = layer.halfExtents, layer.radius == nil, layer.points.count == 1 else { throw invalid }
                extent = half
            }
            guard (0..<3).allSatisfy({ (cell*0.5...128).contains(extent[$0]) }) else { throw invalid }
            try layer.noise?.validate(cell:cell,radius:simd_reduce_min(extent))
            let margin = cell + (layer.noise?.amplitudeM ?? 0)
            for (i,p) in layer.points.enumerated() {
                guard abs(p.y) <= 1024, p.x-extent.x >= margin, p.z-extent.z >= margin,
                      p.x+extent.x <= limit-margin, p.z+extent.z <= limit-margin,
                      i == 0 || simd_length_squared(p-layer.points[i-1]) >= 1e-12 else { throw invalid }
            }
        }
    }
}

/// Brick coordinates and local samples are both ordered by Z, then Y, then X.
/// A whole constant, saturated region still overrides the base sign. Dropping
/// these interiors would turn large caves back into solid terrain.
struct VolumeField {
    typealias I = SIMD3<Int>
    typealias D = SIMD3<Double>
    struct Brick: Codable, Equatable {
        let index: I
        let firstSample: Int?
        let constant: Int16?
        let material: UInt8?
    }
    struct Sample: Equatable {
        let code: Int16
        let material: UInt8
        var inside: Bool { code <= 0 }
    }
    static let band: Int16 = 24576
    let width: Int
    let spacing: Double
    let reconstruction: VolumeStack.Mesher
    let ground: [Double]
    let levels: [Int]
    private(set) var bricks = [Brick]()
    private(set) var distances = [Int16]()
    private(set) var materials = [UInt8]()
    private var lookup = [I:Int]()

    private static func code(_ cells: Double) -> Int16 {
        Int16((max(-3,min(3,cells))*8192).rounded())
    }

    static func origin(_ key: I) -> I { I(key.x*8,key.y*8,key.z*8) }
    static func local(_ i: Int) -> I { I(i & 7,(i>>3) & 7,i>>6) }
    private static func key(_ p: I) -> I { I(p.x>>3,p.y>>3,p.z>>3) }
    static func ordered(_ a: I,_ b: I) -> Bool {
        a.z != b.z ? a.z < b.z : (a.y != b.y ? a.y < b.y : a.x < b.x)
    }

    init(heights: [UInt16], size: Int, stack: VolumeStack) throws {
        guard (2...2049).contains(size), heights.count == size*size else { throw StudioError("Invalid volume ground.") }
        try stack.validate(width:size)
        let active = stack.active
        let cell = stack.spacing
        guard !active.isEmpty, let span = Int(exactly:Double(size-1)/cell), (1...512).contains(span) else {
            throw StudioError("Enable a volume layer and use at most 512 volume cells across the map. Increase cell size.")
        }
        spacing = cell
        reconstruction = stack.reconstruction
        width = span+1
        // Bilinear interpolation of the original centimetre raster. Store just
        // one elevation and one transition level per XZ sample, never a 3D slab.
        var surface = [Double](), crossings = [Int]()
        for z in 0...span {
            let fz = Double(z)*cell, z0 = min(size-2,Int(fz)), v = fz-Double(z0)
            for x in 0...span {
                let fx = Double(x)*cell, x0 = min(size-2,Int(fx)), u = fx-Double(x0)
                let i = z0*size+x0
                let a = Double(heights[i])*(1-u)+Double(heights[i+1])*u
                let b = Double(heights[i+size])*(1-u)+Double(heights[i+size+1])*u
                let h = ((1-v)*a+v*b)/100
                surface.append(h)
                let level = Int(floor(h/cell))
                crossings.append(level+(Self.code(Double(level+1)-h/cell) <= 0 ? 1 : 0))
            }
        }
        ground = surface
        levels = crossings
        var keys = Set<I>()
        let capacity = StudioError("Volume exceeds 4,096 candidate bricks or 48 million shape tests. Reduce the edit size or increase cell size.")
        let shapeCost = active.reduce(0) { $0 + max(1,$1.points.count-1) + ($1.noise == nil ? 0 : 8) }
        for layer in active {
            let reach = cell*3 + (layer.noise?.amplitudeM ?? 0)
            let pad = (layer.halfExtents ?? D(repeating:layer.radius!)) + D(repeating:reach)
            for i in 0..<max(1,layer.points.count-1) {
                let a = layer.points[i], b = layer.points[min(i+1,layer.points.count-1)]
                let lo = I(floor((simd_min(a,b)-pad)/(8*cell)))
                let hi = I(floor((simd_max(a,b)+pad)/(8*cell)))
                for z in lo.z...hi.z { for y in lo.y...hi.y { for x in lo.x...hi.x {
                    keys.insert(I(x,y,z))
                    guard keys.count <= 4096, keys.count*512*shapeCost <= 48_000_000 else { throw capacity }
                }}}
            }
        }
        for key in keys.sorted(by:Self.ordered) {
            try Task.checkCancellation()
            let start = Self.origin(key)
            var samples = [Sample]()
            samples.reserveCapacity(512)
            var modified = false
            for i in 0..<512 {
                let q = start &+ Self.local(i)
                let p = D(q)*cell
                let terrain = groundHeight(q)
                var distance = p.y-terrain, material: UInt8 = 0
                for layer in active {
                    let d = layer.distance(p)
                    switch layer.operation {
                    case .add where d < distance: distance = d; material = layer.material
                    case .carve where -d > distance: distance = -d; material = layer.material
                    default: break
                    }
                }
                let code = Self.code(distance/cell)
                if code != Self.code((p.y-terrain)/cell) || (material != 0 && abs(code) < Self.band) { modified = true }
                samples.append(Sample(code:code,material:material))
            }
            if !modified { continue }
            lookup[key] = bricks.count
            let first = samples[0]
            if abs(first.code) == Self.band && samples.allSatisfy({ $0 == first }) {
                bricks.append(Brick(index:key,firstSample:nil,constant:first.code,material:first.material))
            } else {
                bricks.append(Brick(index:key,firstSample:distances.count,constant:nil,material:nil))
                distances.append(contentsOf:samples.map(\.code))
                materials.append(contentsOf:samples.map(\.material))
            }
        }
        guard !distances.isEmpty else { throw StudioError("No volume surface changed. Move a layer towards the terrain or adjust its size.") }
    }

    func groundHeight(_ p: I) -> Double {
        ground[min(width-1,max(0,p.z))*width+min(width-1,max(0,p.x))]
    }

    func sample(_ p: I) -> Sample {
        if let index = lookup[Self.key(p)] {
            let brick = bricks[index]
            if let first = brick.firstSample {
                let i = first+(p.x & 7)+8*(p.y & 7)+64*(p.z & 7)
                return Sample(code:distances[i],material:materials[i])
            }
            return Sample(code:brick.constant!,material:brick.material!)
        }
        return Sample(code:Self.code(Double(p.y)-groundHeight(p)/spacing),material:0)
    }
}
