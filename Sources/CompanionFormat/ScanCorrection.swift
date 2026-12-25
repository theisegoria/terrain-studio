import Foundation
import simd

/// Rebuilds a grid from a recorded frame log with corrected camera positions.
///
/// Tracking drifts over a long walk. When the walker returns to the start
/// marker, the difference between the two marker positions is the error that
/// built up. Spreading it back along the path in proportion to the distance
/// walked removes most of it. Only position is corrected: a heading error
/// bends the map in a way one loop closure cannot measure.
public enum ScanRebuild {
    /// Camera position of every frame in a log.
    public static func positions(log: Data) throws -> [SIMD3<Float>] {
        let count = try FrameLog.layout(log).count
        return try (0..<count).map { try FrameLog.frame($0, in: log).position }
    }

    /// Share of the walked distance covered at each position: 0 at the first,
    /// 1 at `end` (the frame of the return to the marker) and after it.
    public static func fractions(_ positions: [SIMD3<Float>], end: Int? = nil) -> [Float] {
        guard !positions.isEmpty else { return [] }
        let last = min(max(end ?? positions.count - 1, 0), positions.count - 1)
        var walked = [Float](repeating: 0, count: positions.count)
        for i in positions.indices.dropFirst() {
            walked[i] = walked[i - 1] + (i <= last ? simd_distance(positions[i], positions[i - 1]) : 0)
        }
        let total = walked[last]
        return walked.map { total > 0 ? min(1, $0 / total) : 0 }
    }

    /// Add every frame of a log to a grid. `loopError` is the end marker
    /// position minus the start marker position and is removed in proportion
    /// to the distance walked; `shift` moves the whole walk.
    @discardableResult
    public static func add(log: Data, to grid: inout ScanGrid, loopError: SIMD3<Float> = .zero, end: Int? = nil,
                           shift: SIMD3<Float> = .zero) throws -> Int {
        let count = try FrameLog.layout(log).count
        let fractions = loopError == .zero ? [] : fractions(try positions(log: log), end: end)
        for index in 0..<count {
            var frame = try FrameLog.frame(index, in: log)
            if !fractions.isEmpty { frame.position -= loopError * fractions[index] }
            frame.position += shift
            grid.add(frame)
        }
        return count
    }

    /// The grid of one recorded walk, with its loop closure spread along the path when asked.
    public static func grid(_ recording: ScanRecording, log: Data, correctDrift: Bool) throws -> ScanGrid {
        // A failed write can leave a syntactically valid prefix of whole frames.
        // Never stretch a return marker to the end of that shorter walk.
        let count = try FrameLog.layout(log).count
        guard count > 0, count == recording.frames else {
            throw CaptureError("The walk describes \(recording.frames) frames but the log contains \(count). A complete recording is required.")
        }
        if let end = recording.endFrame, !(0..<count).contains(end) {
            throw CaptureError("The return to the marker is outside the recorded walk.")
        }
        var grid = try ScanGrid(placement: recording.placement, options: recording.options)
        var error = SIMD3<Float>.zero
        if correctDrift, let a = recording.startMarker, let b = recording.endMarker, a.count == 3, b.count == 3 {
            error = SIMD3(b[0] - a[0], b[1] - a[1], b[2] - a[2])
        }
        try add(log: log, to: &grid, loopError: error, end: recording.endFrame)
        return grid
    }
}

/// Joins walks of the same square that each cover part of it. The walks must
/// start on the same marker facing the same way, so their grids already agree
/// to within tracking error; the overlap then gives the remaining offset.
public enum ScanStitch {
    /// How far to move a walk so it lines up with the base, in grid axes.
    public struct Offset: Sendable, Equatable {
        public var eastM, southM, upM: Double
        /// Spread of the height differences left in the overlap.
        public var rmsM: Double
        /// Overlap cells the estimate rests on.
        public var cells: Int

        /// The same move in the scan's world axes.
        public func world(_ placement: GridPlacement) -> SIMD3<Float> {
            let x = eastM * cos(placement.yaw) + southM * sin(placement.yaw)
            let z = -eastM * sin(placement.yaw) + southM * cos(placement.yaw)
            return SIMD3(Float(x), Float(upM), Float(z))
        }
    }

    private static func sample(_ raster: ScanRaster, column: Double, row: Double) -> Float? {
        let n = raster.side
        guard column >= 0, row >= 0, column <= Double(n - 1), row <= Double(n - 1) else { return nil }
        let c0 = min(n - 2, Int(column)), r0 = min(n - 2, Int(row))
        let i = r0 * n + c0
        let measured = ScanRaster.Coverage.measuredLow.rawValue
        guard raster.coverage[i] >= measured, raster.coverage[i + 1] >= measured,
              raster.coverage[i + n] >= measured, raster.coverage[i + n + 1] >= measured else { return nil }
        let fx = Float(column - Double(c0)), fz = Float(row - Double(r0))
        let top = raster.height[i] * (1 - fx) + raster.height[i + 1] * fx
        let bottom = raster.height[i + n] * (1 - fx) + raster.height[i + n + 1] * fx
        return top * (1 - fz) + bottom * fz
    }

    private static func score(_ walk: ScanRaster, _ base: ScanRaster, east: Double, south: Double)
        -> (up: Double, rms: Double, cells: Int) {
        var sum = 0.0, squares = 0.0, cells = 0
        let n = base.side
        for row in 0..<n {
            for column in 0..<n where base.coverage[row * n + column] >= ScanRaster.Coverage.measuredLow.rawValue {
                guard let moved = sample(walk, column: Double(column) - east, row: Double(row) - south) else { continue }
                let difference = Double(base.height[row * n + column] - moved)
                sum += difference
                squares += difference * difference
                cells += 1
            }
        }
        guard cells > 0 else { return (0, .infinity, 0) }
        let mean = sum / Double(cells)
        return (mean, max(0, squares / Double(cells) - mean * mean).squareRoot(), cells)
    }

    /// Find the move that best lines a walk up with the base where both have
    /// measured ground. Pass rasters with holes left open (`ScanGrid.measured`).
    /// Returns nil when fewer than `minimumCells` overlap.
    public static func offset(of walk: ScanRaster, onto base: ScanRaster, searchCells: Double = 3,
                              minimumCells: Int = 60) -> Offset? {
        guard walk.side == base.side, walk.cellM == base.cellM, walk.side >= 2 else { return nil }
        var best: (east: Double, south: Double, up: Double, rms: Double, cells: Int)?
        func search(centreEast: Double, centreSouth: Double, reach: Double, step: Double) {
            let steps = Int((reach / step).rounded())
            for j in -steps...steps {
                for i in -steps...steps {
                    let east = centreEast + Double(i) * step, south = centreSouth + Double(j) * step
                    let result = score(walk, base, east: east, south: south)
                    guard result.cells >= minimumCells else { continue }
                    if result.rms < (best?.rms ?? .infinity) {
                        best = (east, south, result.up, result.rms, result.cells)
                    }
                }
            }
        }
        search(centreEast: 0, centreSouth: 0, reach: searchCells, step: 0.25)
        guard let coarse = best else { return nil }
        search(centreEast: coarse.east, centreSouth: coarse.south, reach: 0.25, step: 0.05)
        guard let found = best else { return nil }
        return Offset(eastM: found.east * base.cellM, southM: found.south * base.cellM, upM: found.up,
                      rmsM: found.rms, cells: found.cells)
    }

    public struct Result: Sendable {
        public var grid: ScanGrid
        /// The move applied to each walk after the first.
        public var offsets: [Offset]
    }

    /// Stitch walks into the first walk's grid. Each later walk is lined up
    /// with what has been gathered so far, then its frames are added.
    public static func stitch(_ walks: [(recording: ScanRecording, log: Data)], correctDrift: Bool) throws -> Result {
        guard let first = walks.first else { throw CaptureError("There are no walks to stitch.") }
        var grid = try ScanRebuild.grid(first.recording, log: first.log, correctDrift: correctDrift)
        var offsets = [Offset]()
        for walk in walks.dropFirst() {
            guard walk.recording.placement.side == first.recording.placement.side,
                  walk.recording.placement.cellM == first.recording.placement.cellM,
                  walk.recording.mode == first.recording.mode else {
                throw CaptureError("\(walk.recording.name) was scanned on a different grid from \(first.recording.name), so the two cannot be stitched.")
            }
            // Each walk has its own tracking session and so its own world
            // axes. Both grids start on the same marker, so grid position is
            // what the two share.
            let alone = try ScanRebuild.grid(walk.recording, log: walk.log, correctDrift: correctDrift)
            guard let offset = offset(of: alone.measured(), onto: grid.measured()) else {
                throw CaptureError("\(walk.recording.name) does not overlap \(first.recording.name) enough to line them up. Walk a strip both scans share.")
            }
            try addRealigned(walk, to: &grid, target: first.recording.placement, offset: offset,
                             correctDrift: correctDrift)
            offsets.append(offset)
        }
        return Result(grid: grid, offsets: offsets)
    }

    private static func loopError(_ recording: ScanRecording, _ correctDrift: Bool) -> SIMD3<Float> {
        guard correctDrift, let a = recording.startMarker, let b = recording.endMarker, a.count == 3, b.count == 3 else {
            return .zero
        }
        return SIMD3(b[0] - a[0], b[1] - a[1], b[2] - a[2])
    }

    /// Turn each frame from the walk's grid into the target grid, then apply the offset.
    private static func addRealigned(_ walk: (recording: ScanRecording, log: Data), to grid: inout ScanGrid,
                                     target: GridPlacement, offset: Offset, correctDrift: Bool) throws {
        let own = walk.recording.placement
        let error = loopError(walk.recording, correctDrift)
        let fractions = error == .zero ? [] : ScanRebuild.fractions(try ScanRebuild.positions(log: walk.log),
                                                                      end: walk.recording.endFrame)
        let turn = simd_quatf(angle: Float(target.yaw - own.yaw), axis: SIMD3(0, 1, 0))
        let shift = offset.world(target)
        for index in 0..<(try FrameLog.layout(walk.log).count) {
            var frame = try FrameLog.frame(index, in: walk.log)
            if !fractions.isEmpty { frame.position -= error * fractions[index] }
            let cell = own.cell(x: Double(frame.position.x), z: Double(frame.position.z))
            let world = target.world(column: cell.x, row: cell.y)
            frame.position = SIMD3(Float(world.x), frame.position.y, Float(world.y)) + shift
            frame.orientation = turn * frame.orientation
            grid.add(frame)
        }
    }
}
