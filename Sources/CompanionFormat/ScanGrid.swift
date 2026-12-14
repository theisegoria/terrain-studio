import Foundation
import simd

/// Where a square height grid sits in the scan's world frame. Sample (0,0) is
/// the north-west sample centre; columns run east and rows run south, as in
/// the studio. "North" is the heading of the phone at the start marker.
public struct GridPlacement: Codable, Sendable, Equatable {
    /// World X and Z of sample (0,0), in metres.
    public var originX, originZ: Double
    /// Heading of grid north in radians, anticlockwise from world −Z seen from above.
    public var yaw: Double
    public var cellM: Double
    public var side: Int

    public init(originX: Double, originZ: Double, yaw: Double, cellM: Double, side: Int) {
        self.originX = originX
        self.originZ = originZ
        self.yaw = yaw
        self.cellM = cellM
        self.side = side
    }

    /// A grid whose south-west sample is the start marker, with north along `heading`.
    public static func field(startX: Double, startZ: Double, heading: Double, side: Int, cellM: Double = 1) -> Self {
        let span = Double(side - 1) * cellM
        return Self(originX: startX - sin(heading) * span, originZ: startZ - cos(heading) * span,
                    yaw: heading, cellM: cellM, side: side)
    }

    /// A grid centred on a point, for a small patch.
    public static func patch(centreX: Double, centreZ: Double, heading: Double, side: Int, cellM: Double) -> Self {
        let half = Double(side - 1) * cellM / 2
        // North-west corner: half a span north and half a span west of the centre.
        let x = centreX - sin(heading) * half - cos(heading) * half
        let z = centreZ - cos(heading) * half + sin(heading) * half
        return Self(originX: x, originZ: z, yaw: heading, cellM: cellM, side: side)
    }

    /// Fractional column and row of a world position.
    public func cell(x: Double, z: Double) -> SIMD2<Double> {
        let dx = x - originX, dz = z - originZ
        let east = dx * cos(yaw) - dz * sin(yaw), south = dx * sin(yaw) + dz * cos(yaw)
        return SIMD2(east / cellM, south / cellM)
    }

    /// World X and Z of a fractional column and row.
    public func world(column: Double, row: Double) -> SIMD2<Double> {
        let east = column * cellM, south = row * cellM
        return SIMD2(originX + east * cos(yaw) + south * sin(yaw), originZ - east * sin(yaw) + south * cos(yaw))
    }
}

/// A finished height grid in scan-frame metres with its coverage classes.
public struct ScanRaster: Sendable, Equatable {
    public enum Coverage: UInt8, Sendable {
        case none = 0, filled = 1, measuredLow = 2, measuredHigh = 3
    }

    public var side: Int
    public var cellM: Double
    /// Row-major from the north-west. Finite everywhere once holes are filled.
    public var height: [Float]
    public var coverage: [UInt8]

    public init(side: Int, cellM: Double, height: [Float], coverage: [UInt8]) {
        self.side = side
        self.cellM = cellM
        self.height = height
        self.coverage = coverage
    }

    public var measuredCells: Int { coverage.count { $0 >= Coverage.measuredLow.rawValue } }
    public var filledCells: Int { coverage.count { $0 == Coverage.filled.rawValue } }
    public var coverageFraction: Double { Double(measuredCells) / Double(max(1, coverage.count)) }
}

/// Accumulates world points into a height grid.
///
/// Each cell keeps a running minimum, sum and count, plus a bounded random
/// sample of its hits with their position inside the cell. The cell height is
/// a low percentile of those hits after sliding each one to the cell centre
/// along the local best-fit slope, so a slope across the cell does not read
/// as a lower ground and grass above the ground is ignored.
public struct ScanGrid: Sendable {
    public struct Options: Codable, Sendable, Equatable {
        /// Points farther than this from the camera are dropped.
        public var maximumDistanceM: Float = 4
        /// 2 keeps only high-confidence depth; 1 also keeps medium.
        public var minimumConfidence: UInt8 = 2
        /// The share of hits below the reported ground height.
        public var percentile: Double = 0.20
        /// Hits kept per cell for the percentile. More arrive than this on a walk.
        public var samplesPerCell = 64
        /// A cell with fewer hits than this stays a hole.
        public var minimumHits = 3
        /// A cell with at least this many high-confidence hits is class 3.
        public var confidentHits = 12
        public init() {}
    }

    public let placement: GridPlacement
    public let options: Options
    public private(set) var pointCount = 0
    private var count: [UInt32]
    private var confident: [UInt32]
    private var minimum: [Float]
    private var sum: [Double]
    private var sampleX: [Int16]
    private var sampleZ: [Int16]
    private var sampleY: [Float]
    private var groundVotes: [UInt16]
    private var objectVotes: [UInt16]
    private var colourSum: [SIMD3<Float>] = []
    private var colourCount: [UInt32] = []

    public init(placement: GridPlacement, options: Options = Options()) throws {
        guard (3...2049).contains(placement.side), placement.cellM > 0, placement.cellM.isFinite,
              (1...1024).contains(options.samplesPerCell), (0...1).contains(options.percentile),
              options.minimumHits >= 1 else {
            throw CaptureError("Use a grid side of 3 to 2049 cells and a percentile from 0 to 1.")
        }
        self.placement = placement
        self.options = options
        let cells = placement.side * placement.side
        count = .init(repeating: 0, count: cells)
        confident = .init(repeating: 0, count: cells)
        minimum = .init(repeating: .infinity, count: cells)
        sum = .init(repeating: 0, count: cells)
        sampleX = .init(repeating: 0, count: cells * options.samplesPerCell)
        sampleZ = .init(repeating: 0, count: cells * options.samplesPerCell)
        sampleY = .init(repeating: 0, count: cells * options.samplesPerCell)
        groundVotes = .init(repeating: 0, count: cells)
        objectVotes = .init(repeating: 0, count: cells)
    }

    private static func mix(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private func index(_ point: SIMD3<Float>) -> (cell: Int, dx: Double, dz: Double)? {
        let position = placement.cell(x: Double(point.x), z: Double(point.z))
        let column = position.x.rounded(), row = position.y.rounded()
        guard column >= 0, row >= 0, column < Double(placement.side), row < Double(placement.side) else { return nil }
        return (Int(row) * placement.side + Int(column), position.x - column, position.y - row)
    }

    /// Add one world point. Returns false when it falls outside the grid.
    @discardableResult
    public mutating func add(_ point: SIMD3<Float>, confidence: UInt8 = 2) -> Bool {
        guard point.x.isFinite, point.y.isFinite, point.z.isFinite, let (cell, dx, dz) = index(point) else {
            return false
        }
        let seen = Int(count[cell]), keep = options.samplesPerCell
        // Reservoir sampling with a hash of the cell and hit number, so the same
        // frames in the same order always keep the same samples.
        var slot: Int? = seen < keep ? seen : nil
        if slot == nil {
            let pick = Int(Self.mix(UInt64(cell) << 32 | UInt64(seen & 0xFFFF_FFFF)) % UInt64(seen + 1))
            if pick < keep { slot = pick }
        }
        if let slot {
            let at = cell * keep + slot
            sampleX[at] = Int16((dx * 65534).rounded())
            sampleZ[at] = Int16((dz * 65534).rounded())
            sampleY[at] = point.y
        }
        if count[cell] < .max { count[cell] += 1 }
        if confidence >= 2, confident[cell] < .max { confident[cell] += 1 }
        minimum[cell] = min(minimum[cell], point.y)
        sum[cell] += Double(point.y)
        pointCount += 1
        return true
    }

    /// Add every usable pixel of a depth frame. Returns how many points landed in the grid.
    @discardableResult
    public mutating func add(_ frame: DepthFrame) -> Int {
        var added = 0
        frame.forEachPoint(minimumConfidence: options.minimumConfidence,
                           maximumDistanceM: options.maximumDistanceM) { point, level in
            if add(point, confidence: level) { added += 1 }
        }
        return added
    }

    /// Add a depth frame together with the camera colour of each depth pixel,
    /// as 8-bit RGB triples in pixel order, for the orthophoto.
    @discardableResult
    public mutating func add(_ frame: DepthFrame, rgb: [UInt8]) -> Int {
        guard rgb.count == frame.width * frame.height * 3 else { return add(frame) }
        var added = 0
        frame.forEachPixel(minimumConfidence: options.minimumConfidence,
                           maximumDistanceM: options.maximumDistanceM) { point, level, pixel in
            guard add(point, confidence: level) else { return }
            added += 1
            addColour(SIMD3(Float(rgb[pixel * 3]), Float(rgb[pixel * 3 + 1]), Float(rgb[pixel * 3 + 2])) / 255,
                      at: point)
        }
        return added
    }

    /// Record that the scene mesh classified a surface here as ground or as
    /// something standing on it. Cells with more object than ground votes are
    /// left out of the height map.
    public mutating func vote(_ point: SIMD3<Float>, isGround: Bool) {
        guard let (cell, _, _) = index(point) else { return }
        if isGround { if groundVotes[cell] < .max { groundVotes[cell] += 1 } }
        else if objectVotes[cell] < .max { objectVotes[cell] += 1 }
    }

    /// Add a camera colour sample for the orthophoto. Components are 0 to 1.
    public mutating func addColour(_ colour: SIMD3<Float>, at point: SIMD3<Float>) {
        guard let (cell, _, _) = index(point) else { return }
        if colourSum.isEmpty {
            colourSum = .init(repeating: .zero, count: count.count)
            colourCount = .init(repeating: 0, count: count.count)
        }
        colourSum[cell] += colour
        colourCount[cell] += 1
    }

    public func hits(column: Int, row: Int) -> Int { Int(count[row * placement.side + column]) }
    public func minimumHeight(column: Int, row: Int) -> Float? {
        let cell = row * placement.side + column
        return count[cell] > 0 ? minimum[cell] : nil
    }
    public func meanHeight(column: Int, row: Int) -> Float? {
        let cell = row * placement.side + column
        return count[cell] > 0 ? Float(sum[cell] / Double(count[cell])) : nil
    }

    /// Mean hit height per cell, NaN where there is none. Cheap enough for a live map.
    public func meanHeights() -> [Float] {
        count.indices.map { count[$0] > 0 ? Float(sum[$0] / Double(count[$0])) : .nan }
    }

    private func excluded(_ cell: Int) -> Bool { objectVotes[cell] > groundVotes[cell] }

    /// Coverage class per cell before any hole is filled: 0, 2 or 3.
    public var coverage: [UInt8] {
        count.indices.map { cell in
            guard count[cell] >= UInt32(options.minimumHits), !excluded(cell) else { return 0 }
            return confident[cell] >= UInt32(options.confidentHits) ? 3 : 2
        }
    }

    /// Least-squares slope of the hits in a cell and the eight cells around it,
    /// in metres per cell east and south. Pooling the neighbours gives thinly
    /// covered cells a slope too. Too few hits, or hits bunched in one spot or
    /// along one line, give no trustworthy slope: the cell is treated as level.
    private func slope(around cell: Int) -> (x: Double, z: Double) {
        let side = placement.side, keep = options.samplesPerCell
        let row = cell / side, column = cell % side
        var n = 0.0, sx = 0.0, sz = 0.0, sy = 0.0, sxx = 0.0, sxz = 0.0, szz = 0.0, sxy = 0.0, szy = 0.0
        for dr in -1...1 {
            for dc in -1...1 {
                let r = row + dr, c = column + dc
                guard r >= 0, c >= 0, r < side, c < side else { continue }
                let other = r * side + c
                guard !excluded(other) else { continue }
                let base = other * keep
                for i in 0..<min(Int(count[other]), keep) {
                    let x = Double(sampleX[base + i]) / 65534 + Double(dc)
                    let z = Double(sampleZ[base + i]) / 65534 + Double(dr)
                    let y = Double(sampleY[base + i])
                    n += 1; sx += x; sz += z; sy += y
                    sxx += x * x; sxz += x * z; szz += z * z; sxy += x * y; szy += z * y
                }
            }
        }
        guard n >= 8 else { return (0, 0) }
        sxx -= sx * sx / n; sxz -= sx * sz / n; szz -= sz * sz / n
        sxy -= sx * sy / n; szy -= sz * sy / n
        let determinant = sxx * szz - sxz * sxz
        guard sxx > 0.01 * n, szz > 0.01 * n, determinant > 0.25 * sxx * szz else { return (0, 0) }
        let x = (sxy * szz - szy * sxz) / determinant, z = (szy * sxx - sxy * sxz) / determinant
        let limit = 2 * placement.cellM
        return abs(x) > limit || abs(z) > limit ? (0, 0) : (x, z)
    }

    /// The ground height of one cell, or nil while it is a hole.
    public func height(cell: Int) -> Float? {
        guard count[cell] >= UInt32(options.minimumHits), !excluded(cell) else { return nil }
        let keep = options.samplesPerCell, n = min(Int(count[cell]), keep), base = cell * keep
        let slope = slope(around: cell)
        // Slide every hit to the cell centre along the slope, then take the low percentile.
        var centred = (0..<n).map { i in
            Double(sampleY[base + i]) - slope.x * Double(sampleX[base + i]) / 65534
                - slope.z * Double(sampleZ[base + i]) / 65534
        }
        centred.sort()
        let rank = options.percentile * Double(n - 1)
        let low = Int(rank.rounded(.down)), high = min(n - 1, low + 1)
        let fraction = rank - Double(low)
        return Float(centred[low] * (1 - fraction) + centred[high] * fraction)
    }

    /// Heights with holes left as NaN and coverage 0, for the live map.
    public func measured() -> ScanRaster {
        let coverage = coverage
        let height = coverage.indices.map { coverage[$0] == 0 ? Float.nan : (height(cell: $0) ?? .nan) }
        return ScanRaster(side: placement.side, cellM: placement.cellM, height: height, coverage: coverage)
    }

    /// The finished raster: measured cells, and every hole filled by
    /// inverse-distance weighting from the measured cells around it.
    public func raster() throws -> ScanRaster {
        var result = measured()
        guard result.measuredCells > 0 else {
            throw CaptureError("The scan has no measured cells yet. Keep scanning the ground.")
        }
        ScanGrid.fill(&result)
        return result
    }

    /// Mean camera colour per cell as 8-bit RGB, or nil when no colour was added.
    /// Cells without colour are mid grey.
    public func orthophoto() -> [UInt8]? {
        guard !colourSum.isEmpty else { return nil }
        var pixels = [UInt8](repeating: 128, count: count.count * 3)
        for cell in count.indices where colourCount[cell] > 0 {
            let mean = colourSum[cell] / Float(colourCount[cell])
            for channel in 0..<3 {
                pixels[cell * 3 + channel] = UInt8((min(1, max(0, mean[channel])) * 255).rounded())
            }
        }
        return pixels
    }

    /// Fill coverage-0 cells from measured cells, weighting each by 1/d².
    /// The search widens until it finds data, then takes two more rings so a
    /// hole edge is not set by a single neighbour.
    public static func fill(_ raster: inout ScanRaster) {
        let n = raster.side
        guard (1...2049).contains(n), raster.coverage.count == n * n,
              raster.height.count == n * n, raster.coverage.contains(0), raster.measuredCells > 0 else { return }
        // Distance to the first occupied square ring is the shortest path with
        // eight-way steps. Two sweeps replace a growing square search per hole.
        var distance = [Int](repeating: n, count: n * n)
        var next = [Int](repeating: n, count: n * n)
        for row in 0..<n {
            for column in 0..<n {
                let i = row * n + column
                if raster.coverage[i] >= 2 { distance[i] = 0; continue }
                if column > 0 { distance[i] = distance[i - 1] + 1 }
                if row > 0 {
                    for c in max(0, column - 1)...min(n - 1, column + 1) {
                        distance[i] = min(distance[i], distance[(row - 1) * n + c] + 1)
                    }
                }
            }
        }
        for row in (0..<n).reversed() {
            var measured = n
            for column in (0..<n).reversed() {
                let i = row * n + column
                if raster.coverage[i] >= 2 { measured = column }
                // Jump to the next measured column without scanning empty runs.
                next[i] = measured
                if column + 1 < n { distance[i] = min(distance[i], distance[i + 1] + 1) }
                if row + 1 < n {
                    for c in max(0, column - 1)...min(n - 1, column + 1) {
                        distance[i] = min(distance[i], distance[(row + 1) * n + c] + 1)
                    }
                }
            }
        }
        for row in 0..<n {
            for column in 0..<n where raster.coverage[row * n + column] == 0 {
                let radius = distance[row * n + column] + 2
                let first = max(0, column - radius), last = min(n - 1, column + radius)
                var weighted = 0.0, weights = 0.0
                for r in max(0, row - radius)...min(n - 1, row + radius) {
                    var c = next[r * n + first]
                    while c <= last {
                        let d2 = Double((r - row) * (r - row) + (c - column) * (c - column))
                        weighted += Double(raster.height[r * n + c]) / d2
                        weights += 1 / d2
                        if c == last { break }
                        c = next[r * n + c + 1]
                    }
                }
                raster.height[row * n + column] = Float(weighted / weights)
                raster.coverage[row * n + column] = ScanRaster.Coverage.filled.rawValue
            }
        }
    }
}

extension ScanRaster {
    /// An alternative estimate for supported field holes. Every measured sample
    /// and coverage code is identical to the inverse-distance raster.
    public struct SlopeFill: Sendable {
        public let raster: ScanRaster
        public let cells: Int
        public let largestChangeM: Double
    }

    /// Fit local planes only inside a ring of measurements. A one-sided edge,
    /// a narrow track or an unsupported interior keeps the original estimate.
    /// The search is bounded to six one-metre rings and never feeds an
    /// estimated sample into another fit.
    public func followingFieldSlopes() -> SlopeFill? {
        guard GroundScan.fieldSides.contains(side), cellM == 1,
              height.count == side * side, coverage.count == height.count,
              coverage.contains(Coverage.filled.rawValue), measuredCells >= 6,
              coverage.allSatisfy({ (1...3).contains($0) }), height.allSatisfy(\.isFinite) else { return nil }
        var result = self
        var cells = 0
        var largest = 0.0
        for i in coverage.indices where coverage[i] == Coverage.filled.rawValue {
            let x = i % side, z = i / side
            guard x > 0, z > 0, x < side - 1, z < side - 1 else { continue }
            var fit = FieldPlane()
            for radius in 1...6 {
                for dz in max(-radius, -z)...min(radius, side - z - 1) {
                    for dx in max(-radius, -x)...min(radius, side - x - 1)
                    where max(abs(dx), abs(dz)) == radius {
                        let other = i + dz * side + dx
                        guard coverage[other] >= Coverage.measuredLow.rawValue else { continue }
                        fit.add(x: Double(dx), z: Double(dz), y: Double(height[other]))
                    }
                }
                guard let estimate = fit.atCentre else { continue }
                result.height[i] = Float(estimate)
                largest = max(largest, abs(Double(result.height[i]) - Double(height[i])))
                cells += 1
                break
            }
        }
        return cells == 0 ? nil : SlopeFill(raster: result, cells: cells, largestChangeM: largest)
    }
}

/// Inverse-square weighted least-squares plane centred on the hole.
/// Requiring support in all four compass sectors keeps the target inside
/// the sample hull. Relative heights limit cancellation at high elevations.
private struct FieldPlane {
    var sectors = 0, count = 0
    var weight = 0.0, sx = 0.0, sz = 0.0, sy = 0.0
    var xx = 0.0, xz = 0.0, zz = 0.0, xy = 0.0, zy = 0.0
    var base = 0.0, low = Double.infinity, high = -Double.infinity

    mutating func add(x: Double, z: Double, y: Double) {
        if x >= abs(z) { sectors |= 1 }
        if x <= -abs(z) { sectors |= 2 }
        if z >= abs(x) { sectors |= 4 }
        if z <= -abs(x) { sectors |= 8 }
        if count == 0 { base = y }
        count += 1
        low = min(low, y)
        high = max(high, y)
        let w = 1 / (x * x + z * z)
        weight += w
        sx += w * x
        sz += w * z
        sy += w * (y - base)
        xx += w * x * x
        xz += w * x * z
        zz += w * z * z
        xy += w * x * (y - base)
        zy += w * z * (y - base)
    }

    var atCentre: Double? {
        guard sectors == 15, count >= 6 else { return nil }
        let a = xx - sx * sx / weight, b = xz - sx * sz / weight, c = zz - sz * sz / weight
        let u = xy - sx * sy / weight, v = zy - sz * sy / weight
        let det = a * c - b * b
        guard a > 0, c > 0, det > 0.25 * a * c else { return nil }
        let dx = (c * u - b * v) / det, dz = (a * v - b * u) / det
        guard abs(dx) <= 2, abs(dz) <= 2 else { return nil }
        let y = base + (sy - dx * sx - dz * sz) / weight
        return low...high ~= y ? y : nil
    }
}
