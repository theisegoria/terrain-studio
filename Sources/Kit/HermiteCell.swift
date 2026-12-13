import simd

/// One Hermite plane per crossed lattice edge. Solve in local cell coordinates
/// to avoid loss of precision on high terrain or near the edge of the map.
struct HermiteCell {
    typealias V = SIMD3<Double>
    private var rowX = V.zero
    private var rowY = V.zero
    private var rowZ = V.zero
    private var rhs = V.zero

    mutating func add(point: V, normal gradient: V) {
        let squared = simd_length_squared(gradient)
        guard squared > 1e-18 else { return }
        let n = gradient / squared.squareRoot()
        rowX += n.x*n
        rowY += n.y*n
        rowZ += n.z*n
        rhs += n*simd_dot(n,point)
    }

    func vertex(around centroid: V) -> V {
        // Minimise Σ (n·(x-p))² + 0.01 |x-centroid|². The regulariser fixes
        // rank-deficient planar crossings without pulling them to the cell centre.
        let weight = 0.01
        let m = simd_double3x3(columns:(rowX,rowY,rowZ)) + simd_double3x3(diagonal:V(repeating:weight))
        let answer = m.inverse * (rhs + weight*centroid)
        // Keep each vertex within its own cell. Adjacent cells must not
        // collapse onto a single grid corner if the solid touches it exactly.
        let inset = 1.0 / 1024
        return simd_clamp(answer,V(repeating:inset),V(repeating:1-inset))
    }
}

extension VolumeField {
    /// Central differences of the sampled, quantised CSG field, including
    /// neighbour bricks and the implicit height field across brick boundaries.
    func gradient(at p: I) -> D {
        func difference(_ axis: I) -> Double {
            Double(sample(p &+ axis).code) - Double(sample(p &- axis).code)
        }
        return D(difference([1,0,0]),difference([0,1,0]),difference([0,0,1]))
    }
}
