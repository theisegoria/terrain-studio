import Foundation

/// RMS height left after removing the best-fit plane from a square window.
public enum Roughness {
    /// An odd window width in cells for a width in metres, at least 3.
    public static func cells(_ windowM: Double, cellM: Double) -> Int {
        max(3, Int((windowM / cellM).rounded()) | 1)
    }

    /// Roughness around every cell. A window that reaches past the edge is
    /// clipped to the grid, so every cell has a value.
    public static func map(_ raster: ScanRaster, windowM: Double) -> [Float] {
        map(raster, windowCells: cells(windowM, cellM: raster.cellM))
    }

    public static func map(_ raster: ScanRaster, windowCells: Int) -> [Float] {
        let n = raster.side, half = windowCells / 2
        // Work on heights about their mean so the sums stay well conditioned.
        let mean = raster.height.reduce(0.0) { $0 + Double($1) } / Double(max(1, raster.height.count))
        // Summed-area tables of h, h², column·h and row·h.
        let stride = n + 1
        var sh = [Double](repeating: 0, count: stride * stride), shh = sh, sxh = sh, szh = sh
        for row in 0..<n {
            var h = 0.0, hh = 0.0, xh = 0.0, zh = 0.0
            for column in 0..<n {
                let value = Double(raster.height[row * n + column]) - mean
                h += value; hh += value * value; xh += Double(column) * value; zh += Double(row) * value
                let at = (row + 1) * stride + column + 1, above = row * stride + column + 1
                sh[at] = sh[above] + h; shh[at] = shh[above] + hh
                sxh[at] = sxh[above] + xh; szh[at] = szh[above] + zh
            }
        }
        func box(_ table: [Double], _ r0: Int, _ r1: Int, _ c0: Int, _ c1: Int) -> Double {
            table[(r1 + 1) * stride + c1 + 1] - table[r0 * stride + c1 + 1]
                - table[(r1 + 1) * stride + c0] + table[r0 * stride + c0]
        }
        var result = [Float](repeating: 0, count: n * n)
        for row in 0..<n {
            let r0 = max(0, row - half), r1 = min(n - 1, row + half)
            for column in 0..<n {
                let c0 = max(0, column - half), c1 = min(n - 1, column + half)
                let width = Double(c1 - c0 + 1), depth = Double(r1 - r0 + 1), count = width * depth
                let h = box(sh, r0, r1, c0, c1), hh = box(shh, r0, r1, c0, c1)
                // On a full rectangle the centred column and row are orthogonal,
                // so the plane fit separates into a mean and two slopes.
                let xc = Double(c0 + c1) / 2, zc = Double(r0 + r1) / 2
                let xh = box(sxh, r0, r1, c0, c1) - xc * h, zh = box(szh, r0, r1, c0, c1) - zc * h
                let xx = depth * width * (width * width - 1) / 12, zz = width * depth * (depth * depth - 1) / 12
                var residual = hh - h * h / count
                if xx > 0 { residual -= xh * xh / xx }
                if zz > 0 { residual -= zh * zh / zz }
                result[row * n + column] = Float((max(0, residual) / count).squareRoot())
            }
        }
        return result
    }

    /// Mean roughness over the cells whose whole window lies inside the grid.
    public static func mean(_ raster: ScanRaster, windowCells: Int) -> Double? {
        let n = raster.side, half = windowCells / 2
        guard windowCells <= n else { return nil }
        let values = map(raster, windowCells: windowCells)
        var total = 0.0, count = 0
        for row in half..<(n - half) {
            for column in half..<(n - half) {
                total += Double(values[row * n + column])
                count += 1
            }
        }
        return count > 0 ? total / Double(count) : nil
    }

    public struct Band: Codable, Sendable, Equatable {
        public var windowM, rmsM: Double
        public init(windowM: Double, rmsM: Double) {
            self.windowM = windowM
            self.rmsM = rmsM
        }
    }

    /// Mean roughness at windows of 3, 5, 9, 17, 33 … cells, as far as the grid allows.
    public static func spectrum(_ raster: ScanRaster) -> [Band] {
        var bands = [Band](), window = 3
        while window <= raster.side {
            if let value = mean(raster, windowCells: window) {
                bands.append(Band(windowM: Double(window) * raster.cellM, rmsM: value))
            }
            window = (window - 1) * 2 + 1
        }
        return bands
    }

    /// Fit rms = amplitude · window^exponent through the bands. A self-affine
    /// surface has an exponent (its Hurst exponent) between 0 and 1.
    public static func powerLaw(_ bands: [Band]) -> (exponent: Double, amplitudeAt1M: Double)? {
        let usable = bands.filter { $0.rmsM > 0 && $0.windowM > 0 }
        guard usable.count >= 2 else { return nil }
        let xs = usable.map { log($0.windowM) }, ys = usable.map { log($0.rmsM) }
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        var sxx = 0.0, sxy = 0.0
        for i in xs.indices { sxx += (xs[i] - mx) * (xs[i] - mx); sxy += (xs[i] - mx) * (ys[i] - my) }
        guard sxx > 0 else { return nil }
        let exponent = sxy / sxx
        return (exponent, exp(my - exponent * mx))
    }
}

public enum TerrainShape {
    /// Upper edges in degrees of the slope classes. The last class is open-ended.
    public static let slopeEdgesDeg: [Double] = [2, 5, 10, 20, 30, 45]

    /// Share of interior cells in each slope class, from central differences.
    public static func slopeHistogram(_ raster: ScanRaster) -> [Double] {
        let n = raster.side
        var bins = [Int](repeating: 0, count: slopeEdgesDeg.count + 1), total = 0
        guard n >= 3 else { return bins.map { _ in 0 } }
        for row in 1..<(n - 1) {
            for column in 1..<(n - 1) {
                let i = row * n + column
                let gx = Double(raster.height[i + 1] - raster.height[i - 1]) / (2 * raster.cellM)
                let gz = Double(raster.height[i + n] - raster.height[i - n]) / (2 * raster.cellM)
                let degrees = atan((gx * gx + gz * gz).squareRoot()) * 180 / .pi
                bins[slopeEdgesDeg.firstIndex { degrees < $0 } ?? slopeEdgesDeg.count] += 1
                total += 1
            }
        }
        return bins.map { Double($0) / Double(max(1, total)) }
    }

    /// Volume in cubic metres that water could hold before spilling off the
    /// edge of the grid: the filled surface minus the ground, over every cell.
    public static func depressionVolume(_ raster: ScanRaster) -> Double {
        let n = raster.side
        var level = [Float](repeating: .infinity, count: n * n)
        var closed = [Bool](repeating: false, count: n * n)
        var heap = [(Float, Int)]()
        func push(_ item: (Float, Int)) {
            heap.append(item)
            var child = heap.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard heap[child].0 < heap[parent].0 else { break }
                heap.swapAt(child, parent)
                child = parent
            }
        }
        func pop() -> (Float, Int) {
            let top = heap[0], last = heap.removeLast()
            if !heap.isEmpty {
                heap[0] = last
                var parent = 0
                while true {
                    let left = 2 * parent + 1, right = left + 1
                    var least = parent
                    if left < heap.count, heap[left].0 < heap[least].0 { least = left }
                    if right < heap.count, heap[right].0 < heap[least].0 { least = right }
                    guard least != parent else { break }
                    heap.swapAt(parent, least)
                    parent = least
                }
            }
            return top
        }
        for row in 0..<n {
            for column in 0..<n where row == 0 || column == 0 || row == n - 1 || column == n - 1 {
                let i = row * n + column
                level[i] = raster.height[i]
                closed[i] = true
                push((level[i], i))
            }
        }
        var volume = 0.0
        while !heap.isEmpty {
            let (spill, i) = pop()
            let row = i / n, column = i % n
            for dr in -1...1 {
                for dc in -1...1 where dr != 0 || dc != 0 {
                    let r = row + dr, c = column + dc
                    guard r >= 0, c >= 0, r < n, c < n, !closed[r * n + c] else { continue }
                    let j = r * n + c
                    closed[j] = true
                    level[j] = max(raster.height[j], spill)
                    volume += Double(level[j] - raster.height[j])
                    push((level[j], j))
                }
            }
        }
        return volume * raster.cellM * raster.cellM
    }
}

/// The back-and-forth lines of a field walk.
public struct PassPlan: Sendable, Equatable {
    public let placement: GridPlacement
    public let spacingM: Double
    /// Column of each pass line, west to east.
    public let columns: [Double]

    public init(placement: GridPlacement, spacingM: Double = 4) {
        self.placement = placement
        self.spacingM = spacingM
        let span = Double(placement.side - 1) * placement.cellM
        let count = max(1, Int((span / spacingM).rounded(.up)))
        let step = span / Double(count)
        columns = (0..<count).map { (Double($0) + 0.5) * step / placement.cellM }
    }

    public struct Guide: Sendable, Equatable {
        /// Zero-based pass nearest to the walker.
        public var pass: Int
        /// Metres east (positive) or west of that pass line.
        public var offsetM: Double
        /// Even passes run north from the start edge; odd passes run back south.
        public var northbound: Bool
        /// 0 at the start of the pass, 1 at its end.
        public var progress: Double
    }

    public func guide(x: Double, z: Double) -> Guide {
        let cell = placement.cell(x: x, z: z)
        var best = 0
        for (i, column) in columns.enumerated() where abs(column - cell.x) < abs(columns[best] - cell.x) { best = i }
        let north = best.isMultiple(of: 2)
        let along = min(1, max(0, cell.y / Double(placement.side - 1)))
        return Guide(pass: best, offsetM: (cell.x - columns[best]) * placement.cellM, northbound: north,
                     progress: north ? 1 - along : along)
    }

    /// Total length of the planned lines and the steps between them, in metres.
    public var lengthM: Double {
        let span = Double(placement.side - 1) * placement.cellM
        return Double(columns.count) * span + Double(columns.count - 1) * span / Double(columns.count)
    }
}

/// Horizontal distance walked, ignoring hand shake below a small step.
public struct PathLength: Sendable, Equatable {
    public private(set) var metres = 0.0
    private var anchor: SIMD3<Float>?
    public init() {}

    public mutating func add(_ position: SIMD3<Float>) {
        guard let last = anchor else { anchor = position; return }
        let dx = Double(position.x - last.x), dz = Double(position.z - last.z)
        let step = (dx * dx + dz * dz).squareRoot()
        if step >= 0.05 {
            metres += step
            anchor = position
        }
    }
}
