import Foundation
import simd

public enum BrushKind: String, Codable, Sendable, CaseIterable {
    case raise = "Raise"
    case lower = "Lower"
    case smooth = "Smooth"
    case flatten = "Flatten"
    case ramp = "Ramp"
    case protect = "Protect"
}

/// Positions and radius are fractions of the square map, so editing survives
/// a change of export resolution. A layer stores a complete mouse stroke.
public struct BrushLayer: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var kind: BrushKind
    public var path: [SIMD2<Double>]
    public var radius: Double
    public var strength: Double
    public var enabled: Bool

    public init(kind: BrushKind, path: [SIMD2<Double>], radius: Double, strength: Double) {
        id = UUID()
        self.kind = kind
        self.path = path
        self.radius = radius
        self.strength = strength
        self.enabled = true
    }

    static func validate(_ layers: [BrushLayer]) throws {
        guard layers.count <= 256, Set(layers.map(\.id)).count == layers.count,
              layers.allSatisfy({ layer in
                  (1...256).contains(layer.path.count) && (0.01...0.2).contains(layer.radius) &&
                  (0...1).contains(layer.strength) && layer.path.allSatisfy { point in
                      (0...1).contains(point.x) && (0...1).contains(point.y)
                  }
              }) else { throw StudioError("Invalid terrain brush layers or points outside the map.") }
    }

    /// Conservative sample bounds, including both ends of every line segment.
    /// Shared by the weight buffer and the editor's reversible patch.
    func bounds(size n: Int) -> (x: Range<Int>, z: Range<Int>) {
        guard enabled, let first = path.first else { return (0..<0, 0..<0) }
        let span = Double(n - 1), r = radius * span
        var low = first, high = first
        for point in path.dropFirst() {
            low = simd_min(low, point)
            high = simd_max(high, point)
        }
        func interval(_ a: Double, _ b: Double) -> Range<Int> {
            max(0, Int(floor(a * span - r)))..<min(n, Int(ceil(b * span + r)) + 1)
        }
        return (interval(low.x, high.x), interval(low.y, high.y))
    }

    func apply(to h: inout [UInt16], mask: inout [Bool], size n: Int, relief: Double) throws {
        guard enabled, let first = path.first, let last = path.last else { return }
        let span = Double(n - 1)
        let r = radius * span
        let start = first * span, end = last * span
        func index(_ point: SIMD2<Double>) -> Int { Int(point.y.rounded()) * n + Int(point.x.rounded()) }
        let from = Double(h[index(start)]), to = Double(h[index(end)])
        let box = bounds(size: n)
        func offset(_ x: Int, _ z: Int) -> Int {
            (z - box.z.lowerBound) * box.x.count + x - box.x.lowerBound
        }
        var weight = [Float](repeating: 0, count: box.x.count * box.z.count)
        var touched = [Int]()
        var a = start
        for point in path {
            try Task.checkCancellation()
            let b = point * span, line = b - a
            let length = max(1e-12, simd_length_squared(line))
            let minX = max(0, Int(floor(min(a.x,b.x) - r)))
            let maxX = min(n - 1, Int(ceil(max(a.x,b.x) + r)))
            let minZ = max(0, Int(floor(min(a.y,b.y) - r)))
            let maxZ = min(n - 1, Int(ceil(max(a.y,b.y) + r)))
            for z in minZ...maxZ {
                if z.isMultiple(of: 64) { try Task.checkCancellation() }
                for x in minX...maxX {
                    let i = z*n + x
                    if mask[i] { continue }
                    let p = SIMD2(Double(x),Double(z)) - a
                    let fraction = min(1,max(0,simd_dot(p,line) / length))
                    let distance = simd_length(p - line * fraction) / r
                    if distance >= 1 { continue }
                    let value = Float((1 - distance) * (1 - distance) * (1 + 2 * distance))
                    let local = offset(x, z)
                    if weight[local] == 0 { touched.append(i) }
                    weight[local] = max(weight[local],value)
                }
            }
            a = b
        }
        // Smooth samples the pre-stroke field. Overlapping dabs have one effect per layer.
        let original = kind == .smooth ? h : []
        for (position, i) in touched.enumerated() {
            if position.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let current = Double(h[i])
            let target: Double
            switch kind {
            case .protect: mask[i] = true; continue
            case .raise: target = current + relief * 25
            case .lower: target = current - relief * 25
            case .flatten: target = from
            case .ramp:
                let p = SIMD2(Double(i % n),Double(i / n)) - start
                let axis = end - start
                let f = max(0,min(1,simd_dot(p,axis) / max(1e-12,simd_length_squared(axis))))
                target = from + f * (to - from)
            case .smooth:
                let x = i % n, z = i / n
                var total = 0, count = 0
                for row in max(0,z-1)...min(n-1,z+1) {
                    for col in max(0,x-1)...min(n-1,x+1) {
                        total += Int(original[row * n + col])
                        count += 1
                    }
                }
                target = Double(total) / Double(count)
            }
            let value = current + (target - current) * strength * Double(weight[offset(i % n, i / n)])
            h[i] = UInt16(min(65535,max(0,value.rounded())))
        }
    }
}
