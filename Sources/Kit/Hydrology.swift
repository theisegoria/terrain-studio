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
        for raw in order.reversed() {
            let i = Int(raw)
            if directions[i] == 255 { continue }
            // A strictly downhill neighbour was popped earlier. On flats retain
            // the flood parent, so every path reaches the boundary without cycles.
            var best = 0
            for k in 0..<8 {
                let drop = Int(level[i]) - Int(level[i + offsets[k]])
                let score = drop * (k % 2 == 0 ? 1000 : 707)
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

/// Offline analysis of one heightfield snapshot on the 1 m grid used by TerrainWriter.
/// Masks are 255 for true and 0 for false. These maps do not change the simulation.
struct GameplayMaps {
    let passability, fords, chokepoints: [UInt8]
    let advantageCM: [Int32]

    init(height: [UInt16], depthMM: [UInt16], size n: Int, grade: Int, depth: Int) throws {
        guard (2...2049).contains(n), height.count == n*n, depthMM.count == n*n,
              (0...1000).contains(grade), (0...65535).contains(depth) else {
            throw StudioError("Use matching square grids, 0–1000% grade and 0–65535 mm depth.")
        }
        var pass = [UInt8](repeating: 0, count: n*n)
        for i in height.indices where depthMM[i] <= depth {
            // A 1 cm rise over 1 m is a 1% grade. Test opposing edges separately
            // so a one-cell peak cannot disappear in a central difference.
            let x = i % n
            func steep(_ j: Int) -> Bool { abs(Int(height[i]) - Int(height[j])) > grade }
            if (x > 0 && steep(i-1)) || (x+1 < n && steep(i+1)) ||
                (i >= n && steep(i-n)) || (i+n < n*n && steep(i+n)) { continue }
            pass[i] = 255
        }
        passability = pass

        // A ford crosses a contiguous, shallow run between two dry, walkable banks.
        // Scan both axes, terminating a run at an obstacle or the edge of the grid.
        var ford = [UInt8](repeating: 0, count: n*n)
        for stride in [1,n] {
            for lane in 0..<n {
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
        chokepoints = Self.cutVertices(pass, n)
        advantageCM = Self.relief(height, n)
    }

    /// Iterative articulation-point search on the four-neighbour walkable graph.
    /// The explicit stack handles a winding, single-cell path across an entire map.
    private static func cutVertices(_ pass: [UInt8], _ n: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: pass.count)
        var next = result
        var order = [Int32](repeating: 0, count: pass.count), low = order
        var stack = [Int32](), clock: Int32 = 0
        let offsets = [-n,1,n,-1]
        for root in pass.indices where pass[root] > 0 && order[root] == 0 {
            var branches = 0
            clock += 1
            order[root] = clock
            low[root] = clock
            stack.append(Int32(root))
            while let tip = stack.last {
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
    private static func relief(_ h: [UInt16], _ n: Int) -> [Int32] {
        let width = n+1
        var sums = [Int64](repeating: 0, count: width*width)
        for z in 0..<n {
            var row: Int64 = 0
            for x in 0..<n {
                row += Int64(h[z*n+x])
                sums[(z+1)*width+x+1] = sums[z*width+x+1] + row
            }
        }
        return h.indices.map { i in
            let x = i%n, z = i/n, centre = Int64(h[i])
            let a = max(0,x-8), b = min(n,x+9), c = max(0,z-8), d = min(n,z+9)
            let area = Int64((b-a)*(d-c)-1)
            let total = sums[d*width+b] - sums[c*width+b] - sums[d*width+a] + sums[c*width+a] - centre
            return Int32(centre - (total + area/2)/area)
        }
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count >= 4, args.count.isMultiple(of: 2) else { throw StudioError(Engine.help) }
        var grade = 35, depth = 450, output: URL?
        var seen = Set<String>()
        for i in stride(from: 2, to: args.count, by: 2) {
            guard seen.insert(args[i]).inserted else { throw StudioError(Engine.help) }
            switch args[i] {
            case "--max-grade-pct": grade = Int(args[i+1]) ?? -1
            case "--max-depth-mm": depth = Int(args[i+1]) ?? -1
            case "--out": output = URL(fileURLWithPath: args[i+1])
            default: throw StudioError(Engine.help)
            }
        }
        guard let output, (0...1000).contains(grade), (0...65535).contains(depth) else {
            throw StudioError(Engine.help)
        }
        let project = try Project.read(Data(contentsOf: URL(fileURLWithPath: args[1])))
        let n = (1 << Int(project["power"])) + 1
        let map = try Landscape(project, size: n)
        let water = project["waterEnabled"] == 1 ? try TransientWater(map, project: project) : nil
        let depths = try water?.depth ?? TransientWater.seed(ground: map.height, drainage: map.water, threshold: map.threshold)
        let maps = try GameplayMaps(height: map.height, depthMM: depths, size: n, grade: grade, depth: depth)
        try TerrainWriter.stage(output) { folder in
            let layers = [("passability.u8", Data(maps.passability)), ("fords.u8", Data(maps.fords)),
                          ("chokepoints.u8", Data(maps.chokepoints)),
                          ("height_advantage.i32", TerrainWriter.binary(maps.advantageCM))]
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
                "waterSource": water == nil ? "drainage-seed" : "transient",
                "waterTicks": water?.ticks ?? 0, "crc32": crc,
                "heightCRC32": TransientWater.checksum(TerrainWriter.binary(map.height)),
                "waterCRC32": TransientWater.checksum(TerrainWriter.binary(depths))
            ]
            if let reference = map.gridReference {
                manifest["gridReference"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference))
            }
            try TerrainWriter.json(manifest, to: folder.appendingPathComponent("manifest.json"))
        }
        return "Exported four \(n) × \(n) gameplay maps to \(output.path)"
    }
}
