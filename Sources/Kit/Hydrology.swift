import Foundation

/// Integer priority flood. FIFO ties make the outlet of a flat repeatable.
struct Drainage {
    static let dx = [1, 1, 0, -1, -1, -1, 0, 1]
    static let dz = [0, 1, 1, 1, 0, -1, -1, -1]
    let size: Int
    let level: [UInt16]
    let direction: [UInt8]
    let area: [UInt32]

    init(_ heights: [UInt16], size n: Int) {
        self.init(heights, size: n, checkpoint: {})
    }

    init(_ heights: [UInt16], size n: Int, checkpoint: () throws -> Void) rethrows {
        try checkpoint()
        let count = heights.count
        let offsets = (0..<8).map { Self.dx[$0] + n * Self.dz[$0] }
        var level = heights
        var directions = [UInt8](repeating: 254, count: count)
        var heads = [Int32](repeating: -1, count: 65536)
        var tails = heads
        var next = [Int32](repeating: -1, count: count)
        var order = [Int32]()
        order.reserveCapacity(count)

        func insert(_ i: Int, direction: UInt8) {
            let h = Int(level[i])
            directions[i] = direction
            if heads[h] < 0 { heads[h] = Int32(i) }
            else { next[Int(tails[h])] = Int32(i) }
            tails[h] = Int32(i)
        }
        for x in 0..<n {
            insert(x, direction: 255)
            insert(count - n + x, direction: 255)
        }
        for z in 1..<(n - 1) {
            insert(z * n, direction: 255)
            insert(z * n + n - 1, direction: 255)
        }
        for h in 0..<65536 {
            while heads[h] >= 0 {
                if order.count.isMultiple(of: 16_384) { try checkpoint() }
                let i = Int(heads[h])
                heads[h] = next[i]
                order.append(Int32(i))
                let x = i % n, z = i / n
                for k in 0..<8 {
                    let xx = x + Self.dx[k], zz = z + Self.dz[k]
                    if xx <= 0 || xx >= n - 1 || zz <= 0 || zz >= n - 1 { continue }
                    let j = i + offsets[k]
                    if directions[j] != 254 { continue }
                    level[j] = max(level[j], level[i])
                    insert(j, direction: UInt8((k + 4) % 8))
                }
            }
        }
        var area = [UInt32](repeating: 1, count: count)
        for (offset, raw) in order.reversed().enumerated() {
            if offset.isMultiple(of: 16_384) { try checkpoint() }
            let i = Int(raw)
            if directions[i] == 255 { continue }
            // A strictly downhill neighbour was popped earlier. On flats retain
            // the flood parent, so every path reaches the boundary without cycles.
            // Twice the squared slope is exact for both unit and diagonal steps.
            // A full-height cardinal drop needs 33 bits.
            var best: Int64 = 0
            for k in 0..<8 {
                let drop = Int64(level[i]) - Int64(level[i + offsets[k]])
                guard drop > 0 else { continue }
                let score = drop * drop * (k % 2 == 0 ? 2 : 1)
                if score > best {
                    best = score
                    directions[i] = UInt8(k)
                }
            }
            area[i + offsets[Int(directions[i])]] += area[i]
        }
        self.size = n
        self.level = level
        direction = directions
        self.area = area
    }

    func downstream(_ i: Int) -> Int? {
        let d = Int(direction[i])
        guard d < 8 else { return nil }
        return i + Self.dx[d] + size * Self.dz[d]
    }

    /// A centimetre reservoir can hold 655,350 mm. Only the transient
    /// solver requires the initial column to fit in 16-bit millimetres.
    func seedDepthMM(at i: Int, groundCM: UInt16, threshold: UInt32) -> Int {
        max(10 * (Int(level[i]) - Int(groundCM)), area[i] >= threshold ? 10 : 0)
    }

    /// Segments terminate at a confluence or an outlet. Coordinates are grid [x,z].
    func rivers(threshold: UInt32) -> [[[Int]]] {
        var incoming = [UInt8](repeating: 0, count: area.count)
        for i in area.indices where area[i] >= threshold {
            if let j = downstream(i) { incoming[j] += 1 }
        }
        var lines = [[[Int]]]()
        for i in area.indices where area[i] >= threshold && incoming[i] != 1 {
            var line = [[i % size, i / size]]
            var current = i
            while let j = downstream(current) {
                line.append([j % size, j / size])
                if incoming[j] != 1 { break }
                current = j
            }
            if line.count > 1 { lines.append(line) }
        }
        return lines
    }

    /// Exact lake footprints encoded as inclusive row spans [z, x0, x1, surfaceCM].
    func lakes(heights: [UInt16]) -> [[Int]] {
        var spans = [[Int]]()
        for z in 0..<size {
            var x = 0
            while x < size {
                let i = z * size + x
                if level[i] <= heights[i] { x += 1; continue }
                let first = x
                while x < size && level[z * size + x] == level[i] && heights[z * size + x] < level[i] {
                    x += 1
                }
                spans.append([z, first, x - 1, Int(level[i])])
            }
        }
        return spans
    }
}

/// An immutable, full-resolution terrain solve. Changing traversal limits
/// reuses the exact same ground, water, local grades and height advantages.
public struct TraversalSnapshot: Sendable {
    public let size: Int
    public let heightCM, gradePercent: [UInt16]
    /// Compact depths, saturated at 65,535 mm for deep static reservoirs.
    /// Use waterDepthMM(at:) for a measurement or a threshold comparison.
    public let depthMM: [UInt16]
    fileprivate let deepLevelsCM: [UInt16]?
    public let advantageCM: [Int32]
    public let waterTicks: Int?
    let gridReference: GridReference?

    public init(project: Project) throws {
        guard let power = Int(exactly: project["power"]), (6...11).contains(power) else {
            throw StudioError("Use a whole terrain grid exponent from 6 through 11.")
        }
        let map = try Landscape(project, size: (1 << power) + 1)
        if project["waterEnabled"] == 1 {
            let water = try TransientWater(map, project: project)
            try self.init(height: map.height, depthMM: water.depth, size: map.n, waterTicks: water.ticks,
                          gridReference: map.gridReference)
        } else {
            // Share the drainage levels only if some static depths overflow.
            // All other snapshots keep their original memory footprint.
            var deep = false
            let depths = try map.height.indices.map { i -> UInt16 in
                if i & 8191 == 0 { try Task.checkCancellation() }
                let mm = map.water.seedDepthMM(at: i, groundCM: map.height[i], threshold: map.threshold)
                if mm > UInt16.max { deep = true }
                return UInt16(clamping: mm)
            }
            try self.init(height: map.height, depthMM: depths, size: map.n, gridReference: map.gridReference,
                          deepLevelsCM: deep ? map.water.level : nil)
        }
    }

    /// Exact depth in millimetres at a row-major sample index.
    public func waterDepthMM(at i: Int) -> Int {
        let mm = depthMM[i]
        if mm == .max, let deepLevelsCM {
            return 10 * (Int(deepLevelsCM[i]) - Int(heightCM[i]))
        }
        return Int(mm)
    }

    init(height: [UInt16], depthMM: [UInt16], size n: Int, waterTicks: Int? = nil,
         gridReference: GridReference? = nil, deepLevelsCM: [UInt16]? = nil) throws {
        guard (2...2049).contains(n), height.count == n*n, depthMM.count == n*n,
              deepLevelsCM == nil || (waterTicks == nil && deepLevelsCM?.count == n*n) else {
            throw StudioError("Use matching square grids with at most 2049 cells on each side.")
        }
        size = n
        heightCM = height
        self.depthMM = depthMM
        self.deepLevelsCM = deepLevelsCM
        self.waterTicks = waterTicks
        self.gridReference = gridReference
        // A 1 cm rise over 1 m is a 1% grade. Opposing edges are separate
        // so the inspector and the solver both detect a one-cell peak.
        gradePercent = try height.indices.map { i in
            if i & 8191 == 0 { try Task.checkCancellation() }
            let x = i % n
            func rise(_ j: Int) -> Int { abs(Int(height[i]) - Int(height[j])) }
            return UInt16(max(x > 0 ? rise(i-1) : 0, x+1 < n ? rise(i+1) : 0,
                              i >= n ? rise(i-n) : 0, i+n < n*n ? rise(i+n) : 0))
        }
        advantageCM = try GameplayMaps.relief(height, n)
    }
}

/// Full-resolution masks, shared by the traversal inspector and CLI.
/// Masks are 255 for true and 0 for false. These maps do not change the simulation.
public struct GameplayMaps: Sendable {
    public let snapshot: TraversalSnapshot
    public let grade, depth: Int
    public let passability, fords, chokepoints: [UInt8]
    public var advantageCM: [Int32] { snapshot.advantageCM }
    public let passableCount, fordCount, chokepointCount: Int

    init(height: [UInt16], depthMM: [UInt16], size n: Int, grade: Int, depth: Int) throws {
        try self.init(snapshot: TraversalSnapshot(height: height, depthMM: depthMM, size: n), grade: grade, depth: depth)
    }

    public init(snapshot: TraversalSnapshot, grade: Int, depth: Int) throws {
        guard (0...1000).contains(grade), (0...65535).contains(depth) else {
            throw StudioError("Use 0–1000% grade and 0–65535 mm depth.")
        }
        self.snapshot = snapshot
        self.grade = grade
        self.depth = depth
        let n = snapshot.size, depthMM = snapshot.depthMM
        var pass = [UInt8](repeating: 0, count: n*n), count = 0
        for i in pass.indices {
            if i & 8191 == 0 { try Task.checkCancellation() }
            if snapshot.waterDepthMM(at: i) <= depth && snapshot.gradePercent[i] <= grade {
                pass[i] = 255
                count += 1
            }
        }
        passability = pass
        passableCount = count

        // A ford crosses a contiguous, shallow run between two dry, walkable banks.
        // Scan both axes, terminating a run at an obstacle or the edge of the grid.
        var ford = [UInt8](repeating: 0, count: n*n)
        for stride in [1,n] {
            for lane in 0..<n {
                if lane & 63 == 0 { try Task.checkCancellation() }
                let base = stride == 1 ? lane*n : lane
                var bank: Int?
                for offset in 0..<n {
                    let i = base + offset*stride
                    if pass[i] == 0 { bank = nil; continue }
                    if depthMM[i] > 0 { continue }
                    if let start = bank {
                        for k in (start+1)..<offset { ford[base + k*stride] = 255 }
                    }
                    bank = offset
                }
            }
        }
        fords = ford
        chokepoints = try Self.cutVertices(pass, n)
        fordCount = ford.count { $0 != 0 }
        chokepointCount = chokepoints.count { $0 != 0 }
    }

    /// Iterative articulation-point search on the four-neighbour walkable graph.
    /// The explicit stack handles a winding, single-cell path across an entire map.
    private static func cutVertices(_ pass: [UInt8], _ n: Int) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: pass.count)
        var next = result
        var order = [Int32](repeating: 0, count: pass.count), low = order
        var stack = [Int32](), clock: Int32 = 0
        let offsets = [-n,1,n,-1]
        var steps = 0
        for root in pass.indices {
            if root & 8191 == 0 { try Task.checkCancellation() }
            guard pass[root] > 0 && order[root] == 0 else { continue }
            var branches = 0
            clock += 1
            order[root] = clock
            low[root] = clock
            stack.append(Int32(root))
            while let tip = stack.last {
                // A broad shallow graph may never reach a large stack depth.
                steps += 1
                if steps & 8191 == 0 { try Task.checkCancellation() }
                let i = Int(tip), edge = Int(next[i])
                if edge == 4 {
                    stack.removeLast()
                    guard let last = stack.last else { break }
                    let parent = Int(last)
                    low[parent] = min(low[parent], low[i])
                    if parent != root && low[i] >= order[parent] { result[parent] = 255 }
                    continue
                }
                next[i] += 1
                if (edge == 1 && i%n == n-1) || (edge == 3 && i%n == 0) { continue }
                let j = i + offsets[edge]
                guard pass.indices.contains(j), pass[j] > 0 else { continue }
                if order[j] == 0 {
                    if i == root { branches += 1 }
                    clock += 1
                    order[j] = clock
                    low[j] = clock
                    stack.append(Int32(j))
                } else if stack.count < 2 || stack[stack.count-2] != j {
                    low[i] = min(low[i], order[j])
                }
            }
            if branches > 1 { result[root] = 255 }
        }
        return result
    }

    /// Signed height above the rounded mean of the surrounding 17×17 m window.
    /// Use a summed-area table and clip the window to the map, excluding the centre.
    fileprivate static func relief(_ h: [UInt16], _ n: Int) throws -> [Int32] {
        let width = n+1
        var sums = [Int64](repeating: 0, count: width*width)
        for z in 0..<n {
            if z & 63 == 0 { try Task.checkCancellation() }
            var row: Int64 = 0
            for x in 0..<n {
                row += Int64(h[z*n+x])
                sums[(z+1)*width+x+1] = sums[z*width+x+1] + row
            }
        }
        return try h.indices.map { i in
            if i & 8191 == 0 { try Task.checkCancellation() }
            let x = i%n, z = i/n, centre = Int64(h[i])
            let a = max(0,x-8), b = min(n,x+9), c = max(0,z-8), d = min(n,z+9)
            let area = Int64((b-a)*(d-c)-1)
            let total = sums[d*width+b] - sums[c*width+b] - sums[d*width+a] + sums[c*width+a] - centre
            return Int32(centre - (total + area/2)/area)
        }
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count >= 4, args.count.isMultiple(of: 2) else { throw StudioError(verbatim:Engine.help) }
        var grade = 35, depth = 450, output: URL?
        var seen = Set<String>()
        for i in stride(from: 2, to: args.count, by: 2) {
            guard seen.insert(args[i]).inserted else { throw StudioError(verbatim:Engine.help) }
            switch args[i] {
            case "--max-grade-pct": grade = Int(args[i+1]) ?? -1
            case "--max-depth-mm": depth = Int(args[i+1]) ?? -1
            case "--out": output = URL(fileURLWithPath: args[i+1])
            default: throw StudioError(verbatim:Engine.help)
            }
        }
        guard let output, (0...1000).contains(grade), (0...65535).contains(depth) else {
            throw StudioError(verbatim:Engine.help)
        }
        let project = try Project.read(Data(contentsOf: URL(fileURLWithPath: args[1])))
        let maps = try GameplayMaps(snapshot: TraversalSnapshot(project: project), grade: grade, depth: depth)
        try maps.export(to: output)
        let n = maps.snapshot.size
        return "Exported four \(n) × \(n) gameplay maps to \(output.path)"
    }

    /// Publish the exact inspected masks without rerunning terrain or water.
    public func export(to output: URL, replacing: Bool = false) throws {
        let n = snapshot.size
        try TerrainWriter.stage(output, replacing: replacing) { folder in
            let layers = [("passability.u8", Data(passability)), ("fords.u8", Data(fords)),
                          ("chokepoints.u8", Data(chokepoints)),
                          ("height_advantage.i32", TerrainWriter.binary(advantageCM))]
            var crc = [String: UInt32]()
            for (name, bytes) in layers {
                try bytes.write(to: folder.appendingPathComponent(name))
                crc[name] = TransientWater.checksum(bytes)
            }
            var manifest: [String: Any] = [
                "format": "terrain-gameplay", "version": 1, "width": n, "height": n,
                "layout": "row-major-zx", "byteOrder": "little", "spacingMeters": 1,
                "maxGradePercent": grade, "maxDepthMM": depth, "neighbours": 4,
                "advantageRadiusMeters": 8, "advantageUnit": "cm", "trueValue": 255,
                "waterSource": snapshot.waterTicks == nil ? "drainage-seed" : "transient",
                "waterTicks": snapshot.waterTicks ?? 0, "crc32": crc,
                "heightCRC32": TransientWater.checksum(TerrainWriter.binary(snapshot.heightCM))
            ]
            if snapshot.deepLevelsCM != nil {
                let depths = try snapshot.depthMM.indices.map { i -> UInt32 in
                    if i & 8191 == 0 { try Task.checkCancellation() }
                    return UInt32(snapshot.waterDepthMM(at: i))
                }
                manifest["waterSampleBits"] = 32
                manifest["waterCRC32"] = TransientWater.checksum(TerrainWriter.binary(depths))
            } else {
                manifest["waterCRC32"] = TransientWater.checksum(TerrainWriter.binary(snapshot.depthMM))
            }
            if let reference = snapshot.gridReference {
                manifest["gridReference"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference))
            }
            try TerrainWriter.json(manifest, to: folder.appendingPathComponent("manifest.json"))
        }
    }
}
