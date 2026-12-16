import Foundation

public struct ScatterClass: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case plant, rock }
    public var prototype: String
    public var kind: Kind
    public var radiusM: Double
    public var minScale = 0.8
    public var maxScale = 1.2
    public var minYawDegrees = 0.0
    public var maxYawDegrees = 360.0
    public var weight = 1.0

    public init(_ prototype: String, kind: Kind, radiusM: Double, weight: Double = 1) {
        self.prototype = prototype
        self.kind = kind
        self.radiusM = radiusM
        self.weight = weight
    }
}

public struct ScatterLayer: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var enabled = true
    public var seed: UInt32 = 19
    public var densityPerHectare = 350.0
    public var clustering = 0.35
    public var minHeightM = 0.0
    public var maxHeightM = 655.35
    public var maxSlopeDegrees = 40.0
    public var minWetness: UInt8 = 0
    public var maxWetness: UInt8 = 255
    public var minFlowCells: UInt32 = 1
    public var maxFlowCells: UInt32 = 16_785_409
    public var minSedimentCM: UInt16 = 0
    public var maxSedimentCM: UInt16 = 65535
    public var maxDepthMM: UInt16 = 0
    public var riverSetbackM = 2.0
    public var allowProtected = false
    public var displacementM = 0.15
    public var classes = [ScatterClass("pine",kind:.plant,radiusM:1.4,weight:3),
                          ScatterClass("boulder",kind:.rock,radiusM:0.9)]
    /// Embedded square PGM maps. User masks are gates, density maps are continuous.
    public var userMask: Data?
    public var densityMap: Data?

    public init(id: String = "ground-cover") { self.id = id }

    static func validID(_ value: String) -> Bool {
        (1...48).contains(value.utf8.count) && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func validate(_ layers: [Self]) throws {
        guard layers.count <= 8, Set(layers.map(\.id)).count == layers.count else {
            throw StudioError("Use up to eight uniquely named scatter layers.")
        }
        for layer in layers {
            guard validID(layer.id), (1...32).contains(layer.classes.count),
                  Set(layer.classes.map(\.prototype)).count == layer.classes.count,
                  (0...10_000).contains(layer.densityPerHectare), (0...1).contains(layer.clustering),
                  (0...655.35).contains(layer.minHeightM), layer.maxHeightM >= layer.minHeightM,
                  layer.maxHeightM <= 655.35, (0...90).contains(layer.maxSlopeDegrees),
                  (0...32).contains(layer.riverSetbackM), (0...100).contains(layer.displacementM),
                  layer.minFlowCells <= layer.maxFlowCells, layer.minWetness <= layer.maxWetness,
                  layer.minSedimentCM <= layer.maxSedimentCM else {
                throw StudioError("Invalid scatter layer ID, sampling range or physical filter.")
            }
            for item in layer.classes {
                guard validID(item.prototype), (0.05...128).contains(item.radiusM),
                      (0.1...2).contains(item.minScale), item.maxScale >= item.minScale,
                      item.maxScale <= 2, (-360...360).contains(item.minYawDegrees),
                      item.maxYawDegrees >= item.minYawDegrees, item.maxYawDegrees <= 360,
                      (0.001...10_000).contains(item.weight) else {
                    throw StudioError("Invalid scatter prototype, radius, scale, yaw or weight.")
                }
            }
            for bytes in [layer.userMask, layer.densityMap].compactMap({ $0 }) {
                guard bytes.count <= 8_000_000 else { throw StudioError("Scatter masks must be at most 8 MB.") }
                _ = try HeightMap(bytes: bytes, name: "mask.pgm")
            }
        }
    }
}

public extension Project {
    var activeScatter: [ScatterLayer] { (scatterLayers ?? []).filter(\.enabled) }
}

/// Positions are whole-metre support samples. Radius includes the actual encoded scale,
/// and a shrunken prototype still reserves its authored footprint.
struct ScatterPoint: Equatable, Sendable {
    let cell: Int
    let classIndex: Int
    let x, z: Int
    let y, yaw, scale: Float
    let radius: Double
    let priority: UInt64
    let layer: Int

    func outranks(_ other: Self) -> Bool {
        if priority != other.priority { return priority < other.priority }
        return layer != other.layer ? layer < other.layer : cell < other.cell
    }
}

struct ScatterResult {
    var rules: ScatterLayer
    var expected = 0.0
    var points: [ScatterPoint] = []
}

enum Scatter {
    static let tileM = 64
    private static let limit = 1_000_000

    /// Stateless SplitMix64 finalizer. Independent streams avoid shifting downstream
    /// candidates when a mask or protected stroke excludes one location.
    private static func hash(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9e3779b97f4a7c15
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
    private static func unit(_ value: UInt64) -> Double {
        (Double(hash(value) >> 12) + 0.5) / 4_503_599_627_370_496
    }

    /// Exact D8 line distance at integer candidates. The nearest point is an
    /// endpoint, or the midpoint of a diagonal edge. Strictly less excludes.
    static func riverMask(_ map: Landscape, setback: Double) throws -> [Bool] {
        let n = map.n
        var blocked = [Bool](repeating:false,count:n*n)
        guard setback > 0 else { return blocked }
        let extent = Int(ceil(setback))
        func stamp(_ x: Double, _ z: Double) {
            for row in max(0,Int(z)-extent)...min(n-1,Int(z)+extent) {
                let dz = Double(row)-z
                let range = setback*setback-dz*dz
                guard range > 0 else { continue }
                let dx = sqrt(range)
                let first = max(0,Int(floor(x-dx))+1), last = min(n-1,Int(ceil(x+dx))-1)
                if first <= last {
                    for col in first...last { blocked[row*n+col] = true }
                }
            }
        }
        for i in map.water.area.indices {
            if i % 8192 == 0 { try Task.checkCancellation() }
            guard map.water.area[i] >= map.threshold else { continue }
            let x = i%n, z = i/n
            stamp(Double(x),Double(z))
            if let j = map.water.downstream(i), j%n != x, j/n != z {
                stamp(Double(x+j%n)*0.5,Double(z+j/n)*0.5)
            }
        }
        try Task.checkCancellation()
        return blocked
    }

    static func slopeSquared(_ map: Landscape, _ i: Int) -> Double {
        let h = map.height, n = map.n, x = i%n, z = i/n
        let dx = Double(Int(h[i+1])-Int(h[x==0 ? i : i-1])) / (x==0 ? 100.0 : 200.0)
        let dz = Double(Int(h[i+n])-Int(h[z==0 ? i : i-n])) / (z==0 ? 100.0 : 200.0)
        return dx*dx+dz*dz
    }

    private struct Filters {
        let rule: ScatterLayer
        let river: [Bool]
        let density: HeightMap?
        let mask: HeightMap?
        let slopeLimit: Double
        let weight: Double

        init(_ layer: ScatterLayer, _ map: Landscape) throws {
            rule = layer
            river = try Scatter.riverMask(map, setback: layer.riverSetbackM)
            density = try layer.densityMap.map { try HeightMap(bytes:$0,name:"density.pgm") }
            mask = try layer.userMask.map { try HeightMap(bytes:$0,name:"mask.pgm") }
            let t = tan(layer.maxSlopeDegrees * .pi / 180)
            slopeLimit = layer.maxSlopeDegrees == 90 ? .infinity : t*t
            weight = layer.classes.reduce(0) { $0 + $1.weight }
        }

        func multiplier(_ map: Landscape, water: TransientWater?, wet: [UInt8], i: Int) -> Double {
            guard !river[i], rule.allowProtected || !map.protected[i],
                  map.sediment[i] >= rule.minSedimentCM, map.sediment[i] <= rule.maxSedimentCM,
                  map.water.area[i] >= rule.minFlowCells, map.water.area[i] <= rule.maxFlowCells,
                  wet[i] >= rule.minWetness, wet[i] <= rule.maxWetness else { return 0 }
            let height = Double(map.height[i])/100
            guard height >= rule.minHeightM, height <= rule.maxHeightM else { return 0 }
            let depth = water.map { Int($0.depth[i]) } ?? (10 * (Int(map.water.level[i])-Int(map.height[i])))
            guard depth <= Int(rule.maxDepthMM), Scatter.slopeSquared(map,i) <= slopeLimit else { return 0 }
            let u = Double(i%map.n)/Double(map.n-1), v = Double(i/map.n)/Double(map.n-1)
            if let mask, mask.value(u,v) < 0.5 { return 0 }
            return density?.value(u,v) ?? 1
        }
    }

    /// Each accepted point lives in one bin. Neighbour lookups inspect only
    /// bins within the candidate's radius plus the largest existing radius.
    private struct Bins {
        var items = [Int:[ScatterPoint]]()
        var largest = 0.0
        mutating func insert(_ p: ScatterPoint) {
            largest = max(largest,p.radius)
            items[(p.z/8)*1024+p.x/8,default:[]].append(p)
        }
        func blocks(_ p: ScatterPoint, higherOnly: Bool) -> Bool {
            let margin = Int(ceil(p.radius+largest))
            for z in (max(0,p.z-margin)/8)...((p.z+margin)/8) {
                for x in (max(0,p.x-margin)/8)...((p.x+margin)/8) {
                    guard let bucket = items[z*1024+x] else { continue }
                    for q in bucket {
                        if higherOnly && !q.outranks(p) { continue }
                        let dx = p.x-q.x, dz = p.z-q.z, distance = p.radius+q.radius
                        if Double(dx*dx+dz*dz) < distance*distance { return true }
                    }
                }
            }
            return false
        }
    }

    private struct Candidate {
        let index: Int
        let key: UInt64
        let rank: Double
    }

    /// Generate independent weighted Poisson-disk proposals in each 64 m tile.
    /// A second, non-iterative priority pass settles conflicts across margins.
    static func generate(_ map: Landscape, water: TransientWater?, layers: [ScatterLayer],
                         tiles: Set<Int>? = nil) throws -> [ScatterResult] {
        try ScatterLayer.validate(layers)
        let enabled = layers.filter(\.enabled)
        guard !enabled.isEmpty else { return [] }
        let n = map.n, edge = n-1, width = (edge+tileM-1)/tileM
        let filters = try enabled.map { try Filters($0,map) }
        var results = enabled.map { ScatterResult(rules:$0) }
        let wet = map.wetness
        let largest = enabled.flatMap(\.classes).map { $0.radiusM * max(1,$0.maxScale) }.max() ?? 0
        let halo = Int(ceil(2*largest/Double(tileM))) + 1
        var proposals = [ScatterPoint](), all = Bins()
        for tile in 0..<(width*width) {
            let tx = tile%width, tz = tile/width
            let wanted = tiles?.contains(tile) ?? true
            if !wanted, let tiles, !tiles.contains(where: { abs($0%width-tx) <= halo && abs($0/width-tz) <= halo }) { continue }
            let part = try propose(tile, map, water, wet, filters, capacity:limit-proposals.count)
            if wanted {
                for i in results.indices { results[i].expected += part.expected[i] }
            }
            for p in part.proposals { all.insert(p) }
            proposals.append(contentsOf:part.proposals)
        }
        for (j,p) in proposals.enumerated() {
            if j % 1024 == 0 { try Task.checkCancellation() }
            let tile = (p.z/tileM)*width+p.x/tileM
            guard tiles?.contains(tile) ?? true, !all.blocks(p,higherOnly:true) else { continue }
            results[p.layer].points.append(p)
        }
        return results
    }

    fileprivate struct Tile: Sendable {
        // Whole metres in a 64 m tile, including excluded sites. The low byte
        // stores layer eligibility and the next two bytes store support height.
        var inputs = [UInt32]()
        var expected: [Double]
        var proposals = [ScatterPoint]()
        var accepted = [Int]()
    }

    private static func propose(_ tile: Int, _ map: Landscape, _ water: TransientWater?,
                                _ wet: [UInt8], _ filters: [Filters], capacity: Int) throws -> Tile {
        let n = map.n, edge = n-1, width = (edge+tileM-1)/tileM
        let tx = tile%width, tz = tile/width
        var result = Tile(expected:Array(repeating:0, count:filters.count))
        var local = Bins()
        for (l,f) in filters.enumerated() {
            try Task.checkCancellation()
            let rule = f.rule
            guard rule.densityPerHectare > 0 else { continue }
            let seed = hash((UInt64(rule.seed) << 32) | (UInt64(tz)<<16) | UInt64(tx))
            var candidates = [Candidate]()
            var area = 0.0
            for z in (tz*tileM)..<min(edge,(tz+1)*tileM) {
                for x in (tx*tileM)..<min(edge,(tx+1)*tileM) {
                    let i = z*n+x
                    let density = f.multiplier(map,water:water,wet:wet,i:i)
                    guard density > 0 else { continue }
                    area += density
                    let key = hash(seed ^ UInt64(z*4096+x))
                    let patch = unit(seed ^ UInt64((z/8)*4096+x/8) ^ 0x69ad3677)
                    let weight = density * (1-rule.clustering + rule.clustering*patch*patch*patch)
                    let rank = -log(unit(key))/weight
                    candidates.append(Candidate(index:i,key:key,rank:rank))
                }
            }
            let target = area*rule.densityPerHectare/10000
            result.expected[l] = target
            var remaining = Int(floor(target+unit(seed)))
            guard remaining > 0 else { continue }
            candidates.sort { $0.rank == $1.rank ? $0.index < $1.index : $0.rank < $1.rank }
            for candidate in candidates {
                let key = candidate.key, i = candidate.index
                var choice = unit(key &+ 1) * f.weight
                let id = rule.classes.firstIndex { choice -= $0.weight; return choice <= 0 } ?? rule.classes.count-1
                let item = rule.classes[id]
                let scale = Float(item.minScale + (item.maxScale-item.minScale)*unit(key &+ 2))
                let yaw = item.minYawDegrees + (item.maxYawDegrees-item.minYawDegrees)*unit(key &+ 3)
                let p = ScatterPoint(cell:i,classIndex:id,x:i%n,z:i/n,y:Float(map.height[i])/100,
                                     yaw:Float(yaw * .pi / 180),scale:scale,
                                     radius:item.radiusM*max(1,Double(scale)),priority:hash(key &+ 4),layer:l)
                guard !local.blocks(p,higherOnly:false) else { continue }
                local.insert(p)
                guard result.proposals.count < capacity else { throw StudioError("Scatter exceeds one million candidates. Reduce density.") }
                result.proposals.append(p)
                remaining -= 1
                if remaining == 0 { break }
            }
        }
        return result
    }

    // The terrain can change nonlocally through erosion, drainage and water.
    // Compare the actual gate results, rather than guessing an edit rectangle.
    // A positive density multiplier depends only on the unchanged layer, grid
    // size and cell. Therefore eligibility and support height suffice exactly.
    private static func inputs(_ tile: Int, _ map: Landscape, _ water: TransientWater?,
                               _ wet: [UInt8], _ filters: [Filters]) throws -> [UInt32] {
        let n = map.n, edge = n-1, width = (edge+tileM-1)/tileM
        let tx = tile%width, tz = tile/width
        var keys = [UInt32]()
        keys.reserveCapacity(tileM*tileM)
        for z in (tz*tileM)..<min(edge,(tz+1)*tileM) {
            try Task.checkCancellation()
            for x in (tx*tileM)..<min(edge,(tx+1)*tileM) {
                let i = z*n+x
                var mask: UInt32 = 0
                for (layer, filter) in filters.enumerated() where filter.rule.densityPerHectare > 0 {
                    if filter.multiplier(map,water:water,wet:wet,i:i) > 0 { mask |= 1 << layer }
                }
                keys.append(mask == 0 ? 0 : mask | (UInt32(map.height[i]) << 8))
            }
        }
        return keys
    }

    private static func expanded(_ ids: Set<Int>, width: Int, halo: Int) -> Set<Int> {
        guard ids.count != width*width else { return ids }
        var result = ids
        for id in ids {
            let x = id%width, z = id/width
            for row in max(z-halo,0)...min(z+halo,width-1) {
                for col in max(x-halo,0)...min(x+halo,width-1) { result.insert(row*width+col) }
            }
        }
        return result
    }

    /// Reuse complete proposal lists across edits. A priority decision only
    /// reads the *original* proposals in range, so it cannot cascade.
    static func update(_ map: Landscape, water: TransientWater?, layers: [ScatterLayer],
                       cache: inout ScatterPreviewCache, unchangedGroundAndWater: Bool = false) throws -> [ScatterResult] {
        try Task.checkCancellation()
        let enabled = layers.filter(\.enabled)
        let reuse = cache.n == map.n && cache.layers == enabled
        if unchangedGroundAndWater && reuse {
            let results = try placedPoints(enabled, tiles: cache.tiles)
            cache = ScatterPreviewCache(n:map.n,layers:enabled,tiles:cache.tiles,regenerated:[],reconciled:[])
            return results
        }
        try ScatterLayer.validate(layers)
        guard !enabled.isEmpty else { cache = ScatterPreviewCache(); return [] }
        let width = (map.n-1+tileM-1)/tileM
        let filters = try enabled.map { try Filters($0,map) }
        let wet = map.wetness
        var parts = [Tile]()
        parts.reserveCapacity(width*width)
        var changed = Set<Int>()
        var count = 0
        for id in 0..<(width*width) {
            let keys = try inputs(id,map,water,wet,filters)
            if reuse, cache.tiles[id].inputs == keys {
                parts.append(cache.tiles[id])
            } else {
                var tile = try propose(id,map,water,wet,filters,capacity:limit-count)
                tile.inputs = keys
                parts.append(tile)
                changed.insert(id)
            }
            count += parts[id].proposals.count
            guard count <= limit else { throw StudioError("Scatter exceeds one million candidates. Reduce density.") }
        }

        // Use the encoded Float scale bound. A neighbouring tile can lose a
        // blocker as well as gain one, including beyond the first ring.
        let largest = enabled.flatMap(\.classes).map { $0.radiusM * max(1,Double(Float($0.maxScale))) }.max() ?? 0
        let halo = Int(ceil(2*largest/Double(tileM)))
        let reconsider = expanded(changed,width:width,halo:halo)
        let needed = expanded(reconsider,width:width,halo:halo)
        var bins = Bins()
        for id in parts.indices where needed.contains(id) {
            try Task.checkCancellation()
            for p in parts[id].proposals { bins.insert(p) }
        }
        for id in parts.indices {
            try Task.checkCancellation()
            let proposals = parts[id].proposals
            if reconsider.contains(id) {
                var accepted = [Int]()
                for (j,p) in proposals.enumerated() {
                    if j % 256 == 0 { try Task.checkCancellation() }
                    if !bins.blocks(p,higherOnly:true) { accepted.append(j) }
                }
                parts[id].accepted = accepted
            }
        }
        let results = try placedPoints(enabled, tiles: parts)
        try Task.checkCancellation()
        cache = ScatterPreviewCache(n:map.n,layers:enabled,tiles:parts,regenerated:changed,reconciled:reconsider)
        return results
    }

    private static func placedPoints(_ layers: [ScatterLayer], tiles: [Tile]) throws -> [ScatterResult] {
        var results = layers.map { ScatterResult(rules:$0) }
        for tile in tiles {
            try Task.checkCancellation()
            for i in results.indices { results[i].expected += tile.expected[i] }
            for j in tile.accepted {
                let p = tile.proposals[j]
                results[p.layer].points.append(p)
            }
        }
        return results
    }
}

/// Editor-owned, copy-on-write state. A cancelled job cannot publish a partial
/// generation. Nothing in this value is written to the project or export.
public struct ScatterPreviewCache: Sendable {
    fileprivate let n: Int
    fileprivate let layers: [ScatterLayer]
    fileprivate let tiles: [Scatter.Tile]
    public let regenerated: Set<Int>
    public let reconciled: Set<Int>
    public var tileCount: Int { tiles.count }

    public init() {
        self.init(n:0,layers:[],tiles:[],regenerated:[],reconciled:[])
    }

    fileprivate init(n: Int, layers: [ScatterLayer], tiles: [Scatter.Tile],
                     regenerated: Set<Int>, reconciled: Set<Int>) {
        self.n = n
        self.layers = layers
        self.tiles = tiles
        self.regenerated = regenerated
        self.reconciled = reconciled
    }
}
