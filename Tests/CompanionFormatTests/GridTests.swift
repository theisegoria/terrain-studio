import Foundation
import simd
import Testing
import CompanionFormat

func accumulate(_ walk: ScanFixture.Walk, options: ScanGrid.Options = .init()) throws -> ScanGrid {
    var grid = try ScanGrid(placement: walk.placement, options: options)
    for frame in walk.frames { grid.add(frame) }
    return grid
}

func rms(_ a: [Float], _ b: [Float], where keep: (Int) -> Bool = { _ in true }) -> Double {
    var total = 0.0, count = 0
    for i in a.indices where keep(i) {
        total += Double(a[i] - b[i]) * Double(a[i] - b[i])
        count += 1
    }
    return (total / Double(max(1, count))).squareRoot()
}

@Test func placementMapsStartMarkerToSouthWestSample() {
    let heading = 0.7
    let placement = GridPlacement.field(startX: 12, startZ: -5, heading: heading, side: 65)
    let start = placement.cell(x: 12, z: -5)
    #expect(abs(start.x) < 1e-9 && abs(start.y - 64) < 1e-9)
    // Ten metres along the heading is ten rows north; ten metres to the right is ten columns east.
    let north = placement.cell(x: 12 - sin(heading) * 10, z: -5 - cos(heading) * 10)
    #expect(abs(north.x) < 1e-9 && abs(north.y - 54) < 1e-9)
    let east = placement.cell(x: 12 + cos(heading) * 10, z: -5 - sin(heading) * 10)
    #expect(abs(east.x - 10) < 1e-9 && abs(east.y - 64) < 1e-9)
    let back = placement.world(column: east.x, row: east.y)
    #expect(abs(back.x - (12 + cos(heading) * 10)) < 1e-9)
    let patch = GridPlacement.patch(centreX: 3, centreZ: 4, heading: heading, side: 65, cellM: 0.02)
    let centre = patch.cell(x: 3, z: 4)
    #expect(abs(centre.x - 32) < 1e-9 && abs(centre.y - 32) < 1e-9)
}

@Test func depthPixelUnprojectsAlongTheCameraAxes() {
    // A level camera at 1 m facing −Z: the principal pixel 2 m away lands 2 m north.
    var frame = DepthFrame(timestamp: 0, width: 3, height: 3, intrinsics: SIMD4(2, 2, 1, 1),
                           position: SIMD3(0, 1, 0), orientation: simd_quatf(angle: 0, axis: SIMD3(0, 1, 0)),
                           depthMM: .init(repeating: 0, count: 9), confidence: .init(repeating: 2, count: 9))
    frame.depthMM[4] = 2000
    frame.depthMM[5] = 2000   // one pixel right of centre
    frame.depthMM[7] = 2000   // one pixel below centre
    frame.confidence[7] = 1
    var points = [SIMD3<Float>]()
    frame.forEachPoint(minimumConfidence: 2, maximumDistanceM: 4) { point, _ in points.append(point) }
    #expect(points.count == 2)
    #expect(simd_distance(points[0], SIMD3(0, 1, -2)) < 1e-5)
    #expect(simd_distance(points[1], SIMD3(1, 1, -2)) < 1e-5)
    frame.forEachPoint(minimumConfidence: 1, maximumDistanceM: 4) { point, level in
        if level == 1 { #expect(simd_distance(point, SIMD3(0, 0, -2)) < 1e-5) }
    }
    // The distance limit is the straight-line range, not the depth along the axis.
    frame.forEachPoint(minimumConfidence: 1, maximumDistanceM: 2.1) { point, _ in
        #expect(simd_distance(point, SIMD3(0, 1, -2)) < 1e-5)
    }
    #expect(abs(frame.heading) < 1e-6)
    frame.orientation = simd_quatf(angle: .pi / 2, axis: SIMD3(0, 1, 0))
    #expect(abs(frame.heading - .pi / 2) < 1e-5)
}

@Test func frameLogRoundTripsAndRejectsDamage() throws {
    let walk = ScanFixture.sharedPatch
    let some = Array(walk.frames.prefix(3))
    let data = try FrameLog.encode(some)
    #expect(data.count == FrameLog.headerBytes + 3 * FrameLog.frameBytes(width: 48, height: 36))
    #expect(try FrameLog.frames(data) == some)
    #expect(throws: CaptureError.self) { try FrameLog.frames(data.dropLast(1)) }
    var foreign = data
    foreign[0] = 0
    #expect(throws: CaptureError.self) { try FrameLog.layout(foreign) }
    var newer = data
    newer[4] = 2
    #expect(throws: CaptureError.self) { try FrameLog.layout(newer) }
}

@Test func slopedCellUnderGrassReportsTheGroundAtItsCentre() throws {
    // One cell on a 20% slope, with 60% of hits up to 2 cm above the ground.
    let placement = GridPlacement(originX: 0, originZ: 0, yaw: 0, cellM: 1, side: 3)
    var grid = try ScanGrid(placement: placement)
    var random = ScanFixture.Generator(seed: 7)
    for _ in 0..<400 {
        let x = 1 + random.next() - 0.5, z = 1 + random.next() - 0.5
        let grass = random.next() < 0.6 ? random.next() * 0.02 : 0
        grid.add(SIMD3(Float(x), Float(5 + 0.2 * (x - 1) - 0.1 * (z - 1) + grass), Float(z)))
    }
    let height = try #require(grid.height(cell: 4))
    #expect(abs(height - 5) < 0.004)
    #expect(grid.hits(column: 1, row: 1) == 400)
    #expect(try #require(grid.minimumHeight(column: 1, row: 1)) < 4.92)
    #expect(try #require(grid.meanHeight(column: 1, row: 1)) > 5.003)
    #expect(grid.coverage[4] == 3 && grid.coverage[0] == 0)
    // Out-of-grid and non-finite points are ignored.
    #expect(!grid.add(SIMD3(9, 0, 9)) && !grid.add(SIMD3(.nan, 0, 1)))
    #expect(grid.pointCount == 400)
}

@Test func holesAreFilledByInverseDistanceAndMarked() throws {
    let placement = GridPlacement(originX: 0, originZ: 0, yaw: 0, cellM: 1, side: 5)
    var grid = try ScanGrid(placement: placement)
    #expect(throws: CaptureError.self) { try grid.raster() }
    // A plane rising 1 m per column, measured everywhere except the centre cell.
    for row in 0..<5 {
        for column in 0..<5 where !(row == 2 && column == 2) {
            for _ in 0..<12 { grid.add(SIMD3(Float(column), Float(column), Float(row))) }
        }
    }
    // Two medium-confidence hits measure a cell at low confidence only when it has three.
    grid.add(SIMD3(2, 9, 2), confidence: 1)
    grid.add(SIMD3(2, 9, 2), confidence: 1)
    let open = grid.measured()
    #expect(open.coverage[12] == 0 && open.height[12].isNaN)
    let raster = try grid.raster()
    #expect(raster.coverage[12] == 1 && raster.filledCells == 1 && raster.measuredCells == 24)
    #expect(abs(raster.height[12] - 2) < 1e-5)
    #expect(raster.height.allSatisfy { $0.isFinite })
    grid.add(SIMD3(2, 9, 2), confidence: 1)
    #expect(grid.coverage[12] == 2)
}

@Test func meshVotesExcludeObjectCells() throws {
    let placement = GridPlacement(originX: 0, originZ: 0, yaw: 0, cellM: 0.02, side: 3)
    var grid = try ScanGrid(placement: placement)
    for cell in 0..<9 {
        for _ in 0..<5 { grid.add(SIMD3(Float(cell % 3) * 0.02, cell == 4 ? 0.4 : 0, Float(cell / 3) * 0.02)) }
    }
    grid.vote(SIMD3(0.02, 0.4, 0.02), isGround: false)
    grid.vote(SIMD3(0, 0, 0), isGround: true)
    let raster = try grid.raster()
    #expect(raster.coverage[4] == 1 && abs(raster.height[4]) < 1e-6)
    #expect(raster.coverage[0] == 2)
}

@Test func fieldFixtureMatchesTheKnownSurfaceDespiteGrass() throws {
    let walk = ScanFixture.sharedField
    let grid = try #require(ScanFixture.sharedFieldGrid)
    let raster = try grid.raster()
    let measured = rms(raster.height, walk.truth) { raster.coverage[$0] >= 2 }
    let everywhere = rms(raster.height, walk.truth)
    print("field fixture: \(walk.frames.count) frames, \(grid.pointCount) points, "
        + "\(raster.measuredCells) measured, \(raster.filledCells) filled, "
        + String(format: "RMS %.4f m measured, %.4f m all cells", measured, everywhere))
    #expect(measured < 0.02)
    #expect(everywhere < 0.02)
    // The stretch where the phone was lowered is a hole that export fills and marks.
    #expect(raster.filledCells > 0)
    #expect(raster.coverage[32 * 65 + 31] == 1)
    let filled = rms(raster.height, walk.truth) { raster.coverage[$0] == 1 }
    print(String(format: "field fixture: filled cells RMS %.4f m", filled))
    #expect(filled < 0.15)
    #expect(raster.coverageFraction > 0.95)
    // The mean of all hits sits in the grass; the low percentile does not.
    var meanError = 0.0, count = 0
    for i in raster.coverage.indices where raster.coverage[i] >= 2 {
        meanError += Double(try #require(grid.meanHeight(column: i % 65, row: i / 65)) - walk.truth[i])
        count += 1
    }
    #expect(meanError / Double(count) > 0.004)
    // The walk returns to the start marker, so the loop closes.
    let closure = LoopClosure(start: walk.start, end: walk.end)
    #expect(closure.horizontal < 1e-4 && closure.vertical < 1e-4 && closure.acceptable)
    #expect(!LoopClosure(start: .zero, end: SIMD3(0.1, 0.35, 0)).acceptable)
}

@Test func passPlanGuidesSixteenLinesAcrossTheField() {
    let walk = ScanFixture.field(passes: 0..<1, hole: false)
    let plan = PassPlan(placement: walk.placement)
    #expect(plan.columns.count == 16 && plan.columns[0] == 2 && plan.columns[15] == 62)
    let guide = plan.guide(x: 6.5, z: 48)
    #expect(guide.pass == 1 && !guide.northbound && abs(guide.offsetM - 0.5) < 1e-9)
    #expect(abs(guide.progress - 0.75) < 1e-9)
    #expect(abs(plan.lengthM - (16 * 64 + 15 * 4)) < 1e-9)
    var path = PathLength()
    for frame in walk.frames { path.add(frame.position) }
    #expect(abs(path.metres - 146.6) < 2)
}

@Test func slopeFillPreservesMeasurementsAndImprovesFieldGaps() throws {
    let grid = try #require(ScanFixture.sharedFieldGrid)
    let raster = try grid.raster()
    let fit = try #require(raster.followingFieldSlopes())
    let truth = ScanFixture.sharedField.truth
    let before = rms(raster.height, truth) { raster.coverage[$0] == 1 }
    let after = rms(fit.raster.height, truth) { raster.coverage[$0] == 1 }
    print(String(format: "slope fill: %d of %d field gaps, RMS %.6f m to %.6f m, largest shift %.6f m",
                 fit.cells, raster.filledCells, before, after, fit.largestChangeM))
    #expect(after < before)
    #expect(fit.raster.coverage == raster.coverage)
    #expect(fit.raster.height.indices.allSatisfy { raster.coverage[$0] == 1 || fit.raster.height[$0].bitPattern == raster.height[$0].bitPattern })
    #expect(fit.raster.followingFieldSlopes()?.raster == fit.raster)
    #expect(fit.cells > 0 && fit.cells <= raster.filledCells && fit.largestChangeM > 0)

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".groundscan")
    defer { try? FileManager.default.removeItem(at: url) }
    var details = ScanFixture.details(grid, walk: ScanFixture.sharedField)
    let plain = try GroundScan.bundle(raster, mode: .field, details: details).manifest
    #expect(plain.studio.slopeFilledCells == nil)
    let plainData = try JSONEncoder().encode(plain)
    #expect(!String(decoding: plainData, as: UTF8.self).contains("slopeFilledCells"))
    details.slopeFilledCells = fit.cells
    try GroundScan.write(fit.raster, mode: .field, details: details, to: url)
    let capture = try GroundScan.read(url)
    #expect(capture.manifest.studio.slopeFilledCells == fit.cells)
    let expected = try GroundScan.centimetres(fit.raster)
    #expect(capture.raster == fit.raster && capture.heightCM == expected.data)
    for invalid in [-1, 0, raster.filledCells + 1] {
        details.slopeFilledCells = invalid
        #expect(throws: CaptureError.self) { _ = try GroundScan.bundle(fit.raster, mode: .field, details: details) }
    }
}

@Test func slopeFillRecoversARampWithoutExtrapolating() throws {
    let side = 65
    let truth: [Float] = (0..<(side * side)).map { i in
        Float(300 + 0.25 * Double(i % side) - 0.125 * Double(i / side))
    }
    var raster = ScanRaster(side: side, cellM: 1, height: truth, coverage: .init(repeating: 3, count: truth.count))
    #expect(raster.followingFieldSlopes() == nil)
    for i in raster.coverage.indices {
        let x = i % side, z = i / side
        if x == 0 || ((29...35).contains(x) && (29...35).contains(z)) {
            raster.coverage[i] = 0
            raster.height[i] = .nan
        }
    }
    ScanGrid.fill(&raster)
    let fit = try #require(raster.followingFieldSlopes())
    #expect(fit.cells == 49)
    for i in raster.height.indices {
        #expect(fit.raster.height[i] == (i % side == 0 ? raster.height[i] : truth[i]))
    }
    // The estimate must not use the old values lurking in filled cells.
    for i in raster.coverage.indices where raster.coverage[i] == 1 { raster.height[i] = -999 }
    let changed = try #require(raster.followingFieldSlopes())
    #expect(changed.raster.height[32 * side + 32] == truth[32 * side + 32])
    #expect(changed.raster.height[32 * side] == -999)

    var line = raster
    line.coverage = (0..<truth.count).map { $0 % side == 10 ? 2 : 1 }
    #expect(line.followingFieldSlopes() == nil)
    raster.cellM = 0.02
    #expect(raster.followingFieldSlopes() == nil)
}

@Test func sparseDistanceTransformMatchesSquareSearchBitForBit() {
    // Independent exhaustive reference for the first occupied square + 2 rings.
    for side in [3, 9, 23, 37] {
        for divisor in [2, 7, 17, 127] {
            let ids = Array(0..<(side * side))
            let codes = ids.map { i -> UInt8 in
                if i == side * side - 1 || (i * 37 + 5) % divisor == 0 { return i % 2 == 0 ? 2 : 3 }
                return i % 13 == 0 ? 1 : 0
            }
            let heights = ids.map { Float(sin(0.51 * Double($0))) }
            var raster = ScanRaster(side: side, cellM: 1, height: heights, coverage: codes)
            ScanGrid.fill(&raster)
            let samples = ids.filter { codes[$0] >= 2 }
            var expected = heights
            for i in ids where codes[i] == 0 {
                func distance(_ j: Int) -> Int {
                    max(abs(i % side - j % side), abs(i / side - j / side))
                }
                let radius = (samples.map(distance).min() ?? side) + 2
                var weight = 0.0, total = 0.0
                for j in samples where distance(j) <= radius {
                    let x = i % side - j % side, z = i / side - j / side
                    let d2 = Double(x * x + z * z)
                    weight += 1 / d2
                    total += Double(heights[j]) / d2
                }
                expected[i] = Float(total / weight)
            }
            #expect(expected.map(\.bitPattern) == raster.height.map(\.bitPattern))
            #expect(raster.coverage == codes.map { max(1, $0) })
        }
    }
}

@Test func sparseFieldCanFinishAfterOnlyOneMeasurement() {
    let side = 257
    var raster = ScanRaster(side: side, cellM: 1, height: .init(repeating: .nan, count: side * side),
                            coverage: .init(repeating: 0, count: side * side))
    ScanGrid.fill(&raster)
    #expect(raster.filledCells == 0)
    raster.coverage[0] = 2
    raster.height[0] = 123.75
    ScanGrid.fill(&raster)
    #expect(raster.filledCells == side * side - 1)
    #expect(raster.height.allSatisfy { $0 == 123.75 })
}
