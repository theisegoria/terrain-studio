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
