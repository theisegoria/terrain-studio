import Foundation
import Testing
import simd
@testable import CompanionFormat

private func rms(_ raster: ScanRaster, _ truth: [Float]) -> Double {
    var total = 0.0
    for i in truth.indices { total += Double(raster.height[i] - truth[i]) * Double(raster.height[i] - truth[i]) }
    return (total / Double(truth.count)).squareRoot()
}

private func recording(_ walk: ScanFixture.Walk, name: String) -> ScanRecording {
    ScanRecording(name: name, mode: .field, placement: walk.placement, log: name + ".gsfl", frames: walk.frames.count,
                  startMarker: [walk.start.x, walk.start.y, walk.start.z],
                  endMarker: [walk.end.x, walk.end.y, walk.end.z], endFrame: walk.frames.count - 1)
}

@Test func walkedFractionRunsFromZeroToOneAndStopsAtTheMarker() {
    let positions: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 0, 3), SIMD3(1, 0, 3), SIMD3(5, 0, 3)]
    #expect(ScanRebuild.fractions(positions) == [0, 0.125, 0.5, 0.5, 1])
    #expect(ScanRebuild.fractions(positions, end: 2) == [0, 0.25, 1, 1, 1])
    #expect(ScanRebuild.fractions([SIMD3(2, 2, 2)]) == [0])
    #expect(ScanRebuild.fractions([]).isEmpty)
}

@Test func rebuildingAndStitchingRequireTheWholeRecordedWalk() throws {
    let walk = ScanFixture.field(passes: 0..<2)
    let description = recording(walk, name: "field")
    let complete = try FrameLog.encode(walk.frames)
    let partial = try FrameLog.encode(Array(walk.frames.prefix(walk.frames.count / 2)))
    let extra = try FrameLog.encode(walk.frames + [walk.frames[0]])
    #expect(try FrameLog.layout(partial).count == description.frames / 2)
    let whole = (recording: description, log: complete)
    let prefix = (recording: description, log: partial)
    for correct in [true, false] {
        let rebuilt = try ScanRebuild.grid(description, log: complete, correctDrift: correct)
        #expect(rebuilt.pointCount > 0)
        for data in [partial, extra] {
            #expect(throws: CaptureError.self) {
                try ScanRebuild.grid(description, log: data, correctDrift: correct)
            }
        }
        #expect(throws: CaptureError.self) { try ScanStitch.stitch([prefix, whole], correctDrift: correct) }
        #expect(throws: CaptureError.self) { try ScanStitch.stitch([whole, prefix], correctDrift: correct) }
    }
    var empty = description
    empty.frames = 0
    empty.endFrame = nil
    #expect(throws: CaptureError.self) {
        try ScanRebuild.grid(empty, log: Data(complete.prefix(FrameLog.headerBytes)), correctDrift: true)
    }
    var marker = description
    for end in [-1, description.frames] {
        marker.endFrame = end
        #expect(throws: CaptureError.self) { try ScanRebuild.grid(marker, log: complete, correctDrift: true) }
    }
    // A walk without a saved return index uses its last frame as before.
    marker.endFrame = nil
    #expect(try ScanRebuild.grid(marker, log: complete, correctDrift: true).pointCount > 0)
}

@Test func loopClosureSpreadAlongThePathRemovesDrift() throws {
    // Tracking that drifts 0.5 m east, 0.3 m up and 0.4 m north over the walk.
    let drift = SIMD3<Float>(0.5, 0.3, -0.4)
    let walk = ScanFixture.field(drift: drift)
    let described = recording(walk, name: "drifted")
    let closure = try #require(described.loopClosure)
    #expect(abs(closure.vertical - 0.3) < 0.01 && abs(closure.horizontal - 0.64) < 0.01)
    let log = try FrameLog.encode(walk.frames)

    let raw = try ScanRebuild.grid(described, log: log, correctDrift: false).raster()
    let corrected = try ScanRebuild.grid(described, log: log, correctDrift: true).raster()
    let before = rms(raw, walk.truth), after = rms(corrected, walk.truth)
    print(String(format: "drift correction: RMS %.4f m before, %.4f m after", before, after))
    #expect(before > 0.10)
    #expect(after < 0.02)

    // Without markers there is nothing to correct, and the result is the raw grid.
    var unmarked = described
    unmarked.endMarker = nil
    #expect(try ScanRebuild.grid(unmarked, log: log, correctDrift: true).raster() == raw)
}

@Test func flatWalksStayOnTheSharedMarkerWhenOnlyElevationDiffers() throws {
    let n = 65, cells = n * n
    let base = ScanRaster(side: n, cellM: 1, height: Array(repeating: 0, count: cells),
                          coverage: Array(repeating: 3, count: cells))
    var walk = base
    walk.height = Array(repeating: 0.25, count: cells)
    let offset = try #require(ScanStitch.offset(of: walk, onto: base))
    #expect(offset.eastM == 0 && offset.southM == 0)
    #expect(offset.upM == -0.25 && offset.rmsM == 0)
    #expect(offset.cells == cells)
}

@Test func floatNoiseOnAFlatStripDoesNotDisplaceTheBank() throws {
    let n = 65
    var base = ScanRaster(side: n, cellM: 1, height: Array(repeating: .nan, count: n * n),
                          coverage: Array(repeating: 0, count: n * n))
    var walk = base
    for row in 0..<n {
        for x in 30...34 {
            let i = row * n + x
            walk.coverage[i] = 3
            walk.height[i] = x == 30 ? 0.75 : 0.25
            if x >= 32 {
                base.coverage[i] = 3
                base.height[i] = x == 32 ? 0 : Float.ulpOfOne
            }
        }
    }
    // A shift west can achieve exactly zero RMS by discarding two columns.
    let aligned = try #require(ScanStitch.offset(of: walk, onto: base))
    #expect(aligned.eastM == 0 && aligned.southM == 0 && aligned.cells == 195)
    #expect(aligned.rmsM > 5e-8 && aligned.rmsM < 6e-8)
    #expect(abs(aligned.upM + 0.25 - 2 * Double(Float.ulpOfOne) / 3) < 1e-12)
}

@Test func nearTiesStayWithinToleranceOfTheBestMeasuredFit() throws {
    let n = 65
    var base = ScanRaster(side: n, cellM: 1, height: Array(repeating: .nan, count: n * n),
                          coverage: Array(repeating: 0, count: n * n))
    var walk = base
    for row in 0..<n {
        base.coverage[row * n + 32] = 3
        base.height[row * n + 32] = 0
        for x in 32...34 {
            let i = row * n + x
            walk.coverage[i] = 3
            walk.height[i] = Float((34 - x) * row) * 0.000002
        }
    }
    // At -2 m RMS is zero. At -1.75 m it is 9.38 µm. Each subsequent
    // fine step adds only 1.88 µm, but none remain within 10 µm of zero.
    let fit = try #require(ScanStitch.offset(of: walk, onto: base))
    #expect(fit.eastM == -1.75 && fit.southM == 0 && fit.cells == n)
    #expect(fit.rmsM > 9e-6 && fit.rmsM <= 1e-5)
}

@Test func narrowWalkOverlapUsesOnlyContributingMeasuredCorners() throws {
    let n = 65
    var walk = ScanRaster(side: n, cellM: 1, height: Array(repeating: .nan, count: n * n),
                          coverage: Array(repeating: 0, count: n * n))
    // Only the east edge was measured. There is no adjacent column to blend.
    for row in 0..<n {
        let i = row * n + n - 1
        walk.height[i] = Float((17 * row + 11 * row * row) % 37) / 16
        walk.coverage[i] = 2
    }
    let aligned = try #require(ScanStitch.offset(of: walk, onto: walk))
    #expect(aligned.cells == 65 && aligned.eastM == 0 && aligned.southM == 0 && aligned.upM == 0)

    // Shift by half a row. Both vertical contributors must be real hits.
    var base = walk
    base.coverage[n - 1] = 0
    for row in 1..<n {
        let i = row * n + n - 1
        base.height[i] = (walk.height[i] + walk.height[i - n]) / 2 + 0.25
    }
    let moved = try #require(ScanStitch.offset(of: walk, onto: base))
    #expect(moved.cells == 64 && moved.rmsM == 0)
    #expect(moved.southM == 0.5 && moved.eastM == 0 && moved.upM == 0.25)
    let fixed = try #require(ScanStitch.offset(of: walk, onto: base, searchCells: 0))
    #expect(fixed.eastM == 0 && fixed.southM == 0 && fixed.rmsM > 0)

    // A filled height is finite but cannot stand in for a measurement.
    for row in 0..<6 { walk.coverage[row * n + n - 1] = 1 }
    #expect(ScanStitch.offset(of: walk, onto: base) == nil)
}

@Test func overlappingWalksFromSeparateSessionsStitchIntoOneField() throws {
    // Two walks of the same square. Each covers nine pass lines and they share two.
    let west = ScanFixture.field(passes: 0..<9, hole: false)
    var east = ScanFixture.field(passes: 7..<16, seed: 66, hole: false)
    // The second walk comes from its own tracking session: its world axes are
    // turned 25 degrees and its start marker was found 0.6 m, 0.2 m and 0.45 m off.
    let error = SIMD3<Float>(0.6, 0.2, -0.45)
    let angle: Float = 25 * .pi / 180
    let turn = simd_quatf(angle: angle, axis: SIMD3(0, 1, 0))
    for i in east.frames.indices {
        east.frames[i].position = turn.act(east.frames[i].position + error)
        east.frames[i].orientation = turn * east.frames[i].orientation
    }
    let marker = turn.act(SIMD3<Float>(0, 0, 64))
    east.placement = GridPlacement.field(startX: Double(marker.x), startZ: Double(marker.z), heading: Double(angle),
                                         side: 65)
    east.start = east.frames[0].position
    east.end = east.frames[east.frames.count - 1].position

    let walks = [(recording: recording(west, name: "west"), log: try FrameLog.encode(west.frames)),
                 (recording: recording(east, name: "east"), log: try FrameLog.encode(east.frames))]
    let alone = try ScanRebuild.grid(walks[0].recording, log: walks[0].log, correctDrift: false)
    #expect(alone.measured().coverageFraction < 0.65)

    let stitched = try ScanStitch.stitch(walks, correctDrift: false)
    let offset = try #require(stitched.offsets.first)
    print(String(format: "stitch: move %.2f m east, %.2f m south, %.3f m up; overlap %d cells, residual %.4f m",
                 offset.eastM, offset.southM, offset.upM, offset.cells, offset.rmsM))
    // The walk has to move back by the error it was given.
    #expect(abs(offset.eastM + 0.6) < 0.15 && abs(offset.southM - 0.45) < 0.15 && abs(offset.upM + 0.2) < 0.02)
    #expect(offset.cells > 500)
    let raster = try stitched.grid.raster()
    let result = rms(raster, west.truth)
    print(String(format: "stitch: %.1f%% measured, RMS %.4f m against the known surface",
                 raster.coverageFraction * 100, result))
    #expect(raster.coverageFraction > 0.99)
    #expect(result < 0.02)

    // Adding the second walk without lining it up is visibly worse.
    var careless = alone
    try ScanRebuild.add(log: try FrameLog.encode(ScanFixture.field(passes: 7..<16, seed: 66, hole: false).frames.map {
        var frame = $0
        frame.position += error
        return frame
    }), to: &careless)
    #expect(rms(try careless.raster(), west.truth) > 2 * result)
}

@Test func walksThatDoNotOverlapOrDoNotMatchAreRefused() throws {
    let west = ScanFixture.field(passes: 0..<3, hole: false)
    var east = ScanFixture.field(passes: 13..<16, seed: 66, hole: false)
    // Keep only the far passes: the walk out and back along the south edge would overlap the west walk.
    east.frames.removeAll { $0.position.x < 45 }
    let a = (recording: recording(west, name: "west"), log: try FrameLog.encode(west.frames))
    let b = (recording: recording(east, name: "east"), log: try FrameLog.encode(east.frames))
    #expect(throws: CaptureError.self) { try ScanStitch.stitch([a, b], correctDrift: false) }
    var other = b
    other.recording.placement = GridPlacement.field(startX: 0, startZ: 128, heading: 0, side: 129)
    #expect(throws: CaptureError.self) { try ScanStitch.stitch([a, other], correctDrift: false) }
    #expect(throws: CaptureError.self) { try ScanStitch.stitch([], correctDrift: false) }
}
