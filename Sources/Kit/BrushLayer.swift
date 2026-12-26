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
    public enum AnchorSampling: String, Codable, Sendable { case surface }
    public enum MinimumRadius: String, Codable, Sendable { case oneCell }
    public enum RampGrade: String, Codable, Sendable { case path }

    public let id: UUID
    public var kind: BrushKind
    public var path: [SIMD2<Double>]
    public var radius: Double
    public var strength: Double
    public var enabled: Bool
    /// Missing in earlier projects. Those strokes keep their nearest-vertex anchors.
    public let anchorSampling: AnchorSampling?
    /// Older documents replay the exact fractional footprint, even if it
    /// missed every sample on the smallest grid.
    public let minimumRadius: MinimumRadius?
    /// Unmarked ramps project onto the straight line between their endpoints.
    public let rampGrade: RampGrade?

    public init(kind: BrushKind, path: [SIMD2<Double>], radius: Double, strength: Double) {
        id = UUID()
        self.kind = kind
        self.path = path
        self.radius = radius
        self.strength = strength
        self.enabled = true
        anchorSampling = kind == .flatten || kind == .ramp ? .surface : nil
        minimumRadius = radius < 1.0 / 64 ? .oneCell : nil
        rampGrade = kind == .ramp ? .path : nil
    }

    /// Display and solve use the same minimum support. A 1% dab at the
    /// centre of a 65 × 65 grid cell otherwise misses all four corners.
    public static func effectiveRadius(_ requested: Double, cells: Int) -> Double {
        guard cells > 0 else { return requested }
        return max(requested, 1 / Double(cells))
    }

    private func radiusInCells(size n: Int) -> Double {
        let fraction = minimumRadius == .oneCell ? Self.effectiveRadius(radius, cells: n-1) : radius
        return fraction * Double(n-1)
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

    /// A point within r of this segment is at most r away in each axis.
    /// Intersect the expanded segment with each grid row. The extra sample
    /// covers rounding and the inclusive endpoints of the original box.
    private struct Segment {
        let a: SIMD2<Double>
        let x, z: Range<Int>
        let slope, reach: Double

        init(_ a: SIMD2<Double>, _ b: SIMD2<Double>, radius r: Double, size n: Int) {
            self.a = a
            let line = b - a
            func range(_ u: Double, _ v: Double) -> Range<Int> {
                max(0, Int(floor(min(u,v) - r)))..<min(n, Int(ceil(max(u,v) + r)) + 1)
            }
            x = range(a.x, b.x)
            z = range(a.y, b.y)
            // Dabs, nearly axial lines and short segments keep the simple box.
            slope = abs(line.y) > 2*r && abs(line.x) > 2*r ? line.x / line.y : 0
            reach = (r + 1) * (1 + abs(slope))
        }

        func columns(_ row: Int) -> Range<Int> {
            guard slope != 0 else { return x }
            let center = a.x + (Double(row) - a.y) * slope
            return max(x.lowerBound, Int(floor(center - reach)))..<min(x.upperBound, Int(ceil(center + reach)) + 1)
        }
    }

    /// A single contiguous run per row, shared by the weights and undo patch.
    /// Folded strokes can include gaps. Their exact weights still come from
    /// the closest point on each segment.
    struct Bounds: Sendable {
        struct Row: Sendable {
            var x: Range<Int>
            var offset: Int
        }
        let x, z: Range<Int>
        let count: Int
        let rows: [Row]
        var bytes: Int { rows.capacity * MemoryLayout<Row>.stride }
        func row(_ index: Int) -> Row {
            let i = index - z.lowerBound
            return rows.isEmpty ? Row(x: x, offset: i * x.count) : rows[i]
        }
    }

    func bounds(size n: Int) throws -> Bounds {
        guard enabled, let first = path.first else { return Bounds(x: 0..<0, z: 0..<0, count: 0, rows: []) }
        let span = Double(n - 1), r = radiusInCells(size: n)
        var low = first, high = first
        for point in path.dropFirst() {
            low = simd_min(low, point)
            high = simd_max(high, point)
        }
        let envelope = Segment(low * span, high * span, radius: r, size: n)
        let x = envelope.x, z = envelope.z
        let box = Bounds(x: x, z: z, count: x.count * z.count, rows: [])
        let stride = kind == .protect ? MemoryLayout<Bool>.stride : MemoryLayout<UInt16>.stride
        guard path.count > 1, x.count * stride > MemoryLayout<Bounds.Row>.stride else { return box }
        var rows = [Bounds.Row](repeating: .init(x: 0..<0, offset: 0), count: z.count)
        var a = first * span
        for point in path {
            try Task.checkCancellation()
            let b = point * span
            let segment = Segment(a, b, radius: r, size: n)
            for row in segment.z {
                let i = row - z.lowerBound
                let old = rows[i].x, next = segment.columns(row)
                rows[i].x = old.isEmpty ? next : min(old.lowerBound, next.lowerBound)..<max(old.upperBound, next.upperBound)
            }
            a = b
        }
        var count = 0
        for i in rows.indices {
            rows[i].offset = count
            count += rows[i].x.count
        }
        // Only retain the index when the saved channel pays for it.
        let compact = Bounds(x: x, z: z, count: count, rows: rows)
        return compact.bytes < (box.count - count) * stride ? compact : box
    }

    func apply(to h: inout [UInt16], mask: inout [Bool], size n: Int, relief: Double, bounds: Bounds) throws {
        guard enabled, let first = path.first, let last = path.last else { return }
        let span = Double(n - 1)
        let r = radiusInCells(size: n)
        let start = first * span, end = last * span
        // Grade from the pre-stroke ground at each pointer location. Snapping
        // only the sampled height would shift a ramp on an already planar slope.
        func elevation(_ point: SIMD2<Double>) -> Double {
            guard anchorSampling == .surface else {
                return Double(h[Int(point.y.rounded()) * n + Int(point.x.rounded())])
            }
            let (indices, weights) = TerrainSurface.triangle(at: point, side: n)
            let cm = SIMD3(Double(h[indices.x]), Double(h[indices.y]), Double(h[indices.z]))
            return simd_dot(cm, weights)
        }
        let from = kind == .flatten || kind == .ramp ? elevation(start) : 0
        let to = kind == .ramp ? elevation(end) : 0
        func offset(_ x: Int, _ z: Int) -> Int {
            let row = bounds.row(z)
            return row.offset + x - row.x.lowerBound
        }
        var weight = [Float](repeating: 0, count: bounds.count)
        // Grade switchbacks by the distance walked along the stroke. A map
        // drag can visit one sample several times. Keep the strongest pass
        // (first on ties) using one byte per sample for up to 256 points.
        let followsPath = kind == .ramp && rampGrade == .path && path.count > 2 && from != to
        var nearest = [UInt8](repeating: 0, count: followsPath ? bounds.count : 0)
        var distanceAlongPath = [Double]()
        var touched = [Int]()
        var a = start
        for (index, point) in path.enumerated() {
            try Task.checkCancellation()
            let b = point * span, line = b - a
            if followsPath { distanceAlongPath.append((distanceAlongPath.last ?? 0) + simd_length(line)) }
            let length = max(1e-12, simd_length_squared(line))
            let segment = Segment(a, b, radius: r, size: n)
            for z in segment.z {
                if z.isMultiple(of: 64) { try Task.checkCancellation() }
                let base = offset(0, z)
                for x in segment.columns(z) {
                    let i = z*n + x
                    if mask[i] { continue }
                    let p = SIMD2(Double(x),Double(z)) - a
                    let fraction = min(1,max(0,simd_dot(p,line) / length))
                    let distance = simd_length(p - line * fraction) / r
                    if distance >= 1 { continue }
                    let value = Float((1 - distance) * (1 - distance) * (1 + 2 * distance))
                    let local = base + x
                    if weight[local] == 0 { touched.append(i) }
                    if followsPath && value > weight[local] { nearest[local] = UInt8(index) }
                    weight[local] = max(weight[local],value)
                }
            }
            a = b
        }
        // Smooth samples the pre-stroke field. Overlapping dabs have one effect per layer.
        let original = kind == .smooth ? h : []
        for (position, i) in touched.enumerated() {
            if position.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let local = offset(i % n, i / n)
            let current = Double(h[i])
            let target: Double
            switch kind {
            case .protect: mask[i] = true; continue
            case .raise: target = current + relief * 25
            case .lower: target = current - relief * 25
            case .flatten: target = from
            case .ramp:
                let point = SIMD2(Double(i % n),Double(i / n))
                let f: Double
                if let total = distanceAlongPath.last, total > 0 {
                    // A stroke can end on an earlier leg. The endpoint
                    // itself always retains its original sampled elevation.
                    if point == end { continue }
                    let j = Int(nearest[local]), k = max(0, j - 1)
                    let origin = path[k] * span, direction = path[j] * span - origin
                    let length = distanceAlongPath[j] - distanceAlongPath[k]
                    let along = length > 0 ? simd_dot(point - origin, direction) / length : 0
                    f = (distanceAlongPath[k] + min(length, max(0, along))) / total
                } else {
                    let axis = end - start
                    f = max(0,min(1,simd_dot(point - start,axis) / max(1e-12,simd_length_squared(axis))))
                }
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
            let value = current + (target - current) * strength * Double(weight[local])
            h[i] = UInt16(min(65535,max(0,value.rounded())))
        }
    }
}
