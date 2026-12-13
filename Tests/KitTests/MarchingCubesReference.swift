import simd
import Testing
@testable import StudioKit

/// Independent marching cubes reference for isolated closed fixtures. Generate
/// the 256 cases from the six cube faces. Ambiguous faces connect around their
/// solid corners. Every vertex lies on a grid edge, shared by adjacent cubes.
enum MarchingCubesReference {
    typealias V = SIMD3<Double>
    typealias I = SIMD3<Int>
    private struct Key: Hashable { let start: I, axis: Int }
    private static let offsets = (0..<8).map { I($0&1,($0>>1)&1,$0>>2) }
    static let edges = [(0,1),(2,3),(4,5),(6,7),(0,2),(1,3),(4,6),(5,7),(0,4),(1,5),(2,6),(3,7)]
    private static let faces = [
        ([0,1,3,2],[0,5,1,4]), ([4,5,7,6],[2,7,3,6]),
        ([0,1,5,4],[0,9,2,8]), ([2,3,7,6],[1,11,3,10]),
        ([0,2,6,4],[4,10,6,8]), ([1,3,7,5],[5,11,7,9])
    ]
    static let cases = (0..<256).map(polygons)

    private static func polygons(mask: Int) -> [[Int]] {
        func solid(_ corner: Int) -> Bool { mask & (1<<corner) != 0 }
        var adjacent = [[Int]](repeating:[],count:12)
        func join(_ a: Int, _ b: Int) {
            adjacent[a].append(b)
            adjacent[b].append(a)
        }
        for (corners,ring) in faces {
            let cut = ring.filter { solid(edges[$0].0) != solid(edges[$0].1) }
            if cut.count == 2 { join(cut[0],cut[1]) }
            if cut.count == 4 {
                for i in 0..<4 where solid(corners[i]) { join(ring[(i+3)%4],ring[i]) }
            }
        }
        var loops = [[Int]](), visited = Set<Int>()
        for start in edges.indices where !adjacent[start].isEmpty && !visited.contains(start) {
            var path = [Int](), current = start
            while visited.insert(current).inserted {
                let next = adjacent[current].first { $0 != path.last }!
                path.append(current)
                current = next
            }
            loops.append(path)
        }
        return loops
    }

    static func extract(_ field: VolumeField, minCorner: V, maxCorner: V) throws -> VolumeMesh {
        let lower = I(floor(minCorner/field.spacing)), upper = I(ceil(maxCorner/field.spacing))
        var points = [SIMD3<Float>](), indices = [UInt32](), ids = [Key:UInt32]()
        for z in lower.z..<upper.z {
            try Task.checkCancellation()
            for y in lower.y..<upper.y { for x in lower.x..<upper.x {
                let base = I(x,y,z)
                let codes = offsets.map { field.sample(base &+ $0).code }
                var mask = 0
                for i in 0..<8 where codes[i] <= 0 { mask |= 1<<i }
                for loop in cases[mask] {
                    var polygon = [UInt32]()
                    for edge in loop {
                        let (a,b) = edges[edge]
                        let key = Key(start:base &+ offsets[a],axis:edge/4)
                        if let id = ids[key] { polygon.append(id); continue }
                        let wa = max(0.5,Double(abs(codes[a])))
                        let wb = max(0.5,Double(abs(codes[b])))
                        let p = V(key.start)+V(offsets[b] &- offsets[a])*(wa/(wa+wb))
                        let id = UInt32(points.count)
                        points.append(SIMD3<Float>(p*field.spacing))
                        ids[key] = id
                        polygon.append(id)
                    }
                    // Choose outward winding from the first crossed edge.
                    let first = loop[0], (a,b) = edges[first]
                    let out = V(offsets[b] &- offsets[a])*(codes[a] <= 0 ? 1.0 : -1.0)
                    let origin = V(points[Int(polygon[0])])
                    let before = V(points[Int(polygon.last!)])-origin
                    let after = V(points[Int(polygon[1])])-origin
                    if simd_dot(simd_cross(after,before),out) < 0 { polygon.reverse() }
                    for i in 1..<(polygon.count-1) {
                        indices.append(contentsOf:[polygon[0],polygon[i],polygon[i+1]])
                    }
                }
            }}
        }
        return VolumeMesh(positions:points,triangles:[1:indices])
    }
}

@Test func volumeMarchingCubesCasesCoverAllAndOnlyCrossedEdges() {
    let edges = MarchingCubesReference.edges
    for mask in 0..<256 {
        let loops = MarchingCubesReference.cases[mask]
        let expected = edges.indices.filter { i in
            let (a,b) = edges[i]
            return ((mask >> a) & 1) != ((mask >> b) & 1)
        }
        #expect(loops.allSatisfy { $0.count >= 3 })
        #expect(loops.flatMap { $0 }.sorted() == expected)
    }
}
