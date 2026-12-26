import Foundation
import Metal
import simd
import Testing
@testable import StudioKit

private func brush(_ kind: BrushKind, strength: Double = 0.64) -> BrushLayer {
    BrushLayer(kind: kind, path: [[0.31, 0.37], [0.49, 0.4], [0.59, 0.59]], radius: 0.095, strength: strength)
}

private func compareFields(_ project: Project, _ cache: inout TerrainPreviewCache, size: Int = 65) throws {
    let (a, water) = try cache.prepare(project, size: size)
    let b = try Landscape(project, size: size)
    #expect(a.n == b.n && a.relief == b.relief && a.gridReference == b.gridReference)
    #expect(a.original == b.original && a.protected == b.protected)
    #expect(a.height == b.height && a.soil == b.soil && a.sediment == b.sediment)
    #expect(a.water.level == b.water.level && a.water.direction == b.water.direction)
    #expect(a.water.area == b.water.area && a.threshold == b.threshold)
    if project["waterEnabled"] == 1 {
        let cold = try TransientWater(b, project: project)
        #expect(water?.depth == cold.depth && water?.ticks == cold.ticks && water?.total == cold.total)
        #expect(water?.initial == cold.initial && water?.added == cold.added)
    } else {
        #expect(water == nil)
    }
}

private func sameFrame(_ a: Preview, _ b: Preview) -> Bool {
    a.metrics.elementsEqual(b.metrics, by: ==) && a.curves == b.curves && a.labels == b.labels
        && a.mapColors == b.mapColors && a.mesh.vertices.elementsEqual(b.mesh.vertices) {
            $0.position == $1.position && $0.normal == $1.normal && $0.color == $1.color
        }
}

@Suite struct TerrainPreviewTests {
    @Test func previewSummaryMatchesExportedReachesAndFlowOrder() throws {
        let n = 65
        for channel in [false, true] {
            // Parallel rows drain due east. The second raster instead routes
            // both banks into one channel with a junction at almost every row.
            var heights = [UInt16]()
            for z in 0..<n {
                for x in 0..<n {
                    let valley = 800 + abs(x - 32) * 25 + (64 - z) * 5
                    heights.append(UInt16(channel ? valley : 8_000 - 4 * x))
                }
            }
            if channel { heights[0] = .max } // The peak is not itself a river edge.
            var p = try Engine.importing(TerrainWriter.binary(heights), named: "banks.u16", into: Project())
            for threshold in [0.05, 0.75, 4.0] {
                p["catchment"] = threshold
                let map = try Landscape(p, size: n)
                let lines = map.water.rivers(threshold: map.threshold)
                let origins = map.height.indices.filter {
                    map.water.area[$0] >= map.threshold && map.water.downstream($0) != nil
                }
                let summary = try TerrainPreviewSummary(map)
                #expect(summary.peak == heights.max())
                #expect(summary.reaches == lines.count)
                #expect(summary.mapSide == n && summary.mapStep == 1)
                #expect(summary.mapFlow == map.water.area.map { $0 >= map.threshold })
                #expect(summary.riverOrigins.map { Int($0) } == origins)
                #expect(summary.riverOrigins.count == lines.reduce(0) { $0 + $1.count - 1 })
                if threshold == 0.05 {
                    #expect(channel ? summary.reaches > 63 : summary.reaches == 63)
                }
                if !channel && threshold == 4 { #expect(summary.riverOrigins.isEmpty && summary.reaches == 0) }
            }
        }
    }

    @Test func brushMapGradesTheLastRowAndColumnAgainstLocalNeighbours() throws {
        for n in [65, 257] {
            // A uniform eastward descent of 20 or 5 cm per cell. The west
            // edge is 12.8 m higher and cannot describe the eastern slope.
            let heights = (0..<(n*n)).map { UInt16(2000 - 1280 * ($0 % n) / (n-1)) }
            let side = min(129,n), last = side-1, centre = last/2
            func preview(_ h: [UInt16]) throws -> Preview {
                var p = try Engine.importing(TerrainWriter.binary(h), named: "grade.u16", into: Project())
                p["catchment"] = 4
                p["overlay.flow"] = 0
                return try Engine.preview(p, mode: 5, time: 0)
            }
            let ramp = try preview(heights)
            #expect(ramp.mapColors.count == side*side)
            for (x,z) in [(last,centre), (centre,last), (last,last)] {
                let fraction = Float(2000 - 1280*x/last) / 2000
                let grass = SIMD3<Float>(0.21,0.38,0.12) + SIMD3<Float>(0.34,0.24,0.17) * fraction
                #expect(ramp.mapColors[z*side+x] == grass)
            }
            // A real 2 m step one solver sample inland must still show
            // rock, including when the brush map skips that inland row.
            var ledges = heights
            ledges[(n/2)*n+n-2] += 200
            ledges[(n-2)*n+n/2] += 200
            let cliff = try preview(ledges)
            for (x,z) in [(last,centre), (centre,last)] {
                let fraction = Float(2000 - 1280*x/last) / 2000
                let rock = SIMD3<Float>(0.44,0.40,0.35) + SIMD3<Float>(repeating:fraction * 0.28)
                #expect(cliff.mapColors[z*side+x] == rock)
            }
        }
    }

    @Test func brushMapKeepsNarrowRiversBetweenDisplaySamples() throws {
        let n = 257, side = 129
        let blue = SIMD3<Float>(0.09, 0.53, 0.76), gold = SIMD3<Float>(0.98, 0.78, 0.26)
        for westbound in [false, true] {
            // A one-metre channel between the even-numbered rows or columns.
            // The banks run directly to it, then the water drains south or west.
            let channel = westbound ? 129 : 127
            var heights = [UInt16]()
            for z in 0..<n {
                for x in 0..<n {
                    let bank = abs((westbound ? z : x) - channel)
                    let rise = westbound ? x : n - 1 - z
                    heights.append(UInt16(1000 + bank * 10 + rise))
                }
            }
            var p = try Engine.importing(TerrainWriter.binary(heights), named: "stream.u16", into: Project())
            p["catchment"] = 0.75
            p["overlay.flow"] = 1
            let map = try Landscape(p, size: n)
            let lines = map.water.rivers(threshold: map.threshold)
            try #require(lines.count == 1)
            // Project the exported centreline through the brush's normalized
            // image coordinates, independently of the preview's integer bins.
            func pixel(_ coordinate: Int) -> Int {
                let fraction = Double(coordinate) / Double(n - 1)
                return min(side - 1, Int(fraction * Double(side)))
            }
            let expected = Set(lines[0].map { pixel($0[1]) * side + pixel($0[0]) })
            let oldCount = map.height.indices.count { i in
                (i / n).isMultiple(of: 2) && (i % n).isMultiple(of: 2) && map.water.area[i] >= map.threshold
            }
            #expect(oldCount == 0 && expected.count == 128)
            let outlet = westbound ? pixel(channel) * side : (side - 1) * side + pixel(channel)
            var cache = TerrainPreviewCache()
            func colors() throws -> [SIMD3<Float>] {
                let frame = try Engine.preview(p, mode: 5, time: 0, cache: &cache)
                #expect(frame.metrics[3].1 == "1")
                return frame.mapColors
            }
            let shown = try colors()
            try #require(shown.count == side * side)
            let actual = Set(shown.indices.filter { shown[$0] == blue })
            print("Brush map river pixels, stride sampling", oldCount, "projected", actual.count,
                  "expected", expected.count, "outlet", outlet)
            #expect(actual == expected && shown[outlet] == blue)
            p["overlay.flow"] = 0
            let hidden = try colors()
            #expect(cache.reused.summary && !hidden.contains(blue))
            #expect(Set(shown.indices.filter { shown[$0] != hidden[$0] }) == expected)

            p["overlay.flow"] = 1
            p["overlay.protection"] = 1
            p.brushes = [BrushLayer(kind: .protect, path: [[0.5, 0.5]], radius: 0.025, strength: 1)]
            let protected = try colors()
            #expect(expected.contains { protected[$0] == gold })
            #expect(protected[outlet] == blue)
            p["overlay.protection"] = 0
            let restored = try colors()
            #expect(cache.reused.summary && restored == shown)
        }
    }

    @Test func previewSummaryTracksTheSolvedTerrainAndEffectiveThreshold() throws {
        var cache = TerrainPreviewCache(), p = Project()
        p["power"] = 6
        p["catchment"] = 0.05
        func check(reused: Bool) throws {
            let frame = try Engine.preview(p, mode: 5, time: 0, cache: &cache)
            let map = try Landscape(p, size: 65)
            #expect(cache.reused.summary == reused)
            #expect(frame.metrics[2].1 == String(format: "%.1f m", Double(map.height.max() ?? 0) / 100))
            #expect(frame.metrics[3].1 == String(map.water.rivers(threshold: map.threshold).count))
            #expect(try sameFrame(frame, Engine.preview(p, mode: 5, time: 0)))
        }
        try check(reused: false)
        p["overlay.flow"] = 0
        p["overlay.wet"] = 1
        try check(reused: true)
        p["catchment"] = 0.10 // Both percentages give a threshold of four cells here.
        p["overlay.flow"] = 1
        try check(reused: true)
        p["catchment"] = 4
        try check(reused: false)
        #expect(cache.reused.landscape)
        p["waterEnabled"] = 1
        p["waterTicks"] = 2
        p["waterRain"] = 1
        try check(reused: true)
        p.brushes = [brush(.raise)]
        try check(reused: false)
        // A solve without a render must invalidate the display data as well.
        p.brushes = nil
        _ = try cache.prepare(p, size: 65)
        try check(reused: false)
        #expect(cache.reused.landscape)
        try check(reused: true)
    }

    @Test func minimumBrushReachesCellCornersWithoutChangingOldProjects() throws {
        let n = 65
        let flat = [UInt16](repeating: 400, count: n*n)
        var project = try Engine.importing(TerrainWriter.binary(flat), named: "pad.u16", into: Project())
        let point = SIMD2(10.5, 20.5) / 64
        let raise = BrushLayer(kind: .raise, path: [point], radius: 0.01, strength: 1)
        project.brushes = [raise]
        let reopened = try Project.read(project.encoded())
        #expect(reopened.brushes == [raise] && raise.radius == 0.01)
        #expect(BrushLayer.effectiveRadius(raise.radius, cells: 64) == 1.0 / 64)
        #expect(BrushLayer.effectiveRadius(raise.radius, cells: 128) == raise.radius)

        var cache = TerrainPreviewCache()
        let result = try cache.prepare(reopened, size: n).0
        var expected = flat
        // At sqrt(0.5) samples from the centre, the smooth falloff gives
        // 20.71% of a 125 cm rise. The four corners get the same 26 cm.
        for z in 20...21 { for x in 10...11 { expected[z*n+x] += 26 } }
        #expect(result.height == expected)

        var json = try #require(try JSONSerialization.jsonObject(with: project.encoded()) as? [String: Any])
        var layers = try #require(json["brushes"] as? [[String: Any]])
        #expect(layers[0]["minimumRadius"] as? String == "oneCell")
        layers[0].removeValue(forKey: "minimumRadius")
        json["brushes"] = layers
        let old = try Project.read(JSONSerialization.data(withJSONObject: json))
        let original = try cache.prepare(old, size: n).0
        #expect(cache.reused.restored == 1 && original.height == flat)
        let saved = String(decoding: try old.encoded(), as: UTF8.self)
        #expect(!saved.contains("minimumRadius"))
        let replayed = try cache.prepare(reopened, size: n).0
        #expect(replayed.height == expected)

        // Replaying the same path on a finer grid keeps its precise radius.
        var fine = TerrainSurface(n: 129, relief: 5, height: Array(repeating: 400, count: 129*129),
                                  protected: Array(repeating: false, count: 129*129))
        var legacy = fine
        try fine.apply(raise)
        let originalLayer = try #require(old.brushes?.first)
        try legacy.apply(originalLayer)
        #expect(fine.height == legacy.height && fine.height[41*129+21] == 525)
    }

    @Test func minimumProtectSurvivesUndoRedoAndExportAtTheOuterEdge() throws {
        let n = 65
        let flat = [UInt16](repeating: 500, count: n*n)
        var project = try Engine.importing(TerrainWriter.binary(flat), named: "pad.u16", into: Project())
        let path = [SIMD2(63.5, 63.5) / 64]
        let protect = BrushLayer(kind: .protect, path: path, radius: 0.01, strength: 1)
        let lower = BrushLayer(kind: .lower, path: path, radius: 0.01, strength: 1)
        var expected = [Bool](repeating: false, count: n*n)
        for z in 63...64 { for x in 63...64 { expected[z*n+x] = true } }
        var cache = TerrainPreviewCache()
        project.brushes = [protect, lower]
        let locked = try cache.prepare(project, size: n).0
        #expect(locked.protected == expected && locked.height == flat)
        project.brushes = [lower]
        let unlocked = try cache.prepare(project, size: n).0
        #expect(cache.reused.restored == 2 && !unlocked.protected.contains(true))
        #expect(unlocked.height.last == 474)
        project.brushes = [protect, lower]
        let reopened = try Project.read(project.encoded())
        let restored = try cache.prepare(reopened, size: n).0
        #expect(restored.protected == expected && restored.height == flat)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Engine.export(reopened, to: folder)
        let mask = try Data(contentsOf: folder.appendingPathComponent("protected.u8"))
        let heights = try Data(contentsOf: folder.appendingPathComponent("height.u16"))
        #expect(mask == Data(expected.map { $0 ? 255 : 0 }) && heights == TerrainWriter.binary(flat))
    }

    @Test func fractionalAnchorsPreserveUnmarkedLayersAndMixedProjectReplay() throws {
        let n = 65
        let heights = (0..<(n * n)).map { UInt16(1000 + 100 * ($0 % n)) }
        var project = try Engine.importing(TerrainWriter.binary(heights), named: "plane.u16", into: Project())
        func stroke(_ kind: BrushKind, row: Double) -> BrushLayer {
            BrushLayer(kind: kind, path: [SIMD2(10.25, row) / 64, SIMD2(20.25, row) / 64], radius: 0.05, strength: 1)
        }
        project.brushes = [stroke(.ramp, row: 8), stroke(.flatten, row: 24)]
        var cache = TerrainPreviewCache()
        let current = try cache.prepare(project, size: n).0
        #expect(current.height[8 * n + 14] == 2400 && current.height[24 * n + 14] == 2025)

        // Strip just the new JSON field. Same UUIDs and paths must invalidate
        // the brush journal when crossing between sampling conventions.
        var object = try #require(try JSONSerialization.jsonObject(with: project.encoded()) as? [String: Any])
        var layers = try #require(object["brushes"] as? [[String: Any]])
        for i in layers.indices {
            #expect(layers[i]["anchorSampling"] as? String == "surface")
            layers[i].removeValue(forKey: "anchorSampling")
        }
        object["brushes"] = layers
        let old = try Project.read(JSONSerialization.data(withJSONObject: object))
        let historical = try cache.prepare(old, size: n).0
        #expect(cache.reused.strokes == 0 && cache.reused.restored == 2)
        #expect(historical.height[8 * n + 14] == 2375 && historical.height[24 * n + 14] == 2000)
        let saved = String(decoding: try old.encoded(), as: UTF8.self)
        #expect(!saved.contains("anchorSampling"))

        var mixed = old
        mixed.brushes?.append(stroke(.ramp, row: 40))
        mixed.brushes?.append(stroke(.flatten, row: 56))
        let reopened = try Project.read(mixed.encoded())
        let markers = try #require(reopened.brushes).map(\.anchorSampling)
        #expect(markers == [nil, nil, .surface, .surface])
        let replay = try cache.prepare(reopened, size: n).0
        #expect(cache.reused.strokes == 2)
        #expect(replay.height[8 * n + 14] == 2375 && replay.height[24 * n + 14] == 2000)
        #expect(replay.height[40 * n + 14] == 2400 && replay.height[56 * n + 14] == 2025)
        #expect(try Landscape(reopened, size: n).height == replay.height)
    }

    @Test func fractionalRampKeepsAnExistingStraightGradeInBothDirections() throws {
        let n = 65, span = Double(n - 1)
        let heights = (0..<(n * n)).map { UInt16(1000 + 100 * ($0 % n)) }
        let a = SIMD2(10.25, 32.0) / span, b = SIMD2(20.25, 32.0) / span
        for path in [[a, b], [b, a]] {
            var surface = TerrainSurface(n: n, relief: 74, height: heights, protected: Array(repeating: false, count: heights.count))
            try surface.apply(BrushLayer(kind: .ramp, path: path, radius: 0.05, strength: 1))
            // The source rises one metre per cell. Rounding both endpoints
            // down to the nearest sample used to cut a 25 cm trench here.
            let row = (32 * n + 11)...(32 * n + 20)
            #expect(surface.height[row] == heights[row])
        }
    }

    @Test func switchbackRampFollowsThePathAcrossPreviewUndoAndExport() throws {
        let n = 65
        let ground = (0..<(n*n)).map { UInt16(400 + 75 * ($0 / n)) }
        var project = try Engine.importing(TerrainWriter.binary(ground), named: "hill.u16", into: Project())
        func point(_ x: Double, _ z: Double) -> SIMD2<Double> { SIMD2(x, z) / 64 }
        let path = [point(8, 8), point(40, 8), point(40, 40), point(8, 40)]
        let locked = BrushLayer(kind: .protect, path: [point(16, 8)], radius: 1.0 / 64, strength: 1)
        let ramp = BrushLayer(kind: .ramp, path: path, radius: 1.0 / 64, strength: 1)
        project.brushes = [locked, ramp]
        // Three 32 m legs climb 24 m in total. The two horizontal legs
        // used to be level, with the entire climb on the middle leg.
        var expected = ground
        for step in 0...32 {
            expected[8*n + 8 + step] = UInt16(1000 + 25*step)
            expected[(8 + step)*n + 40] = UInt16(1800 + 25*step)
            expected[40*n + 40 - step] = UInt16(2600 + 25*step)
        }
        expected[8*n + 16] = ground[8*n + 16]
        let reopened = try Project.read(project.encoded())
        var cache = TerrainPreviewCache()
        let current = try cache.prepare(reopened, size: n).0
        #expect(current.height == expected && current.protected[8*n + 16])

        // The same layer IDs, anchors and geometry with the historical
        // straight-line grade must invalidate just the ramp's undo patch.
        var json = try #require(try JSONSerialization.jsonObject(with: project.encoded()) as? [String: Any])
        var layers = try #require(json["brushes"] as? [[String: Any]])
        #expect(layers[0]["rampGrade"] == nil && layers[1]["rampGrade"] as? String == "path")
        layers[1].removeValue(forKey: "rampGrade")
        json["brushes"] = layers
        let old = try Project.read(JSONSerialization.data(withJSONObject: json))
        let historical = try cache.prepare(old, size: n).0
        #expect(cache.reused.strokes == 1 && cache.reused.restored == 1)
        #expect(historical.height == ground)
        #expect(try Project.read(old.encoded()).brushes?.last?.rampGrade == nil)
        var reverse = reopened
        reverse.brushes?[1].path.reverse()
        let downhill = try cache.prepare(reverse, size: n).0
        #expect(downhill.height == expected)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Engine.export(reopened, to: folder)
        #expect(try Data(contentsOf: folder.appendingPathComponent("height.u16")) == TerrainWriter.binary(expected))
    }

    @Test func switchbackRampMeasuresDiagonalDistanceBetweenFractionalAnchors() throws {
        let n = 65
        let ground = (0..<(n*n)).map { UInt16(1000 + 90 * ($0 % n)) }
        var surface = TerrainSurface(n: n, relief: 70, height: ground, protected: Array(repeating: false, count: n*n))
        let points: [SIMD2<Double>] = [[8.25, 8], [16, 8], [28, 24], [36.25, 24]]
        try surface.apply(BrushLayer(kind: .ramp, path: points.map { $0 / 64 }, radius: 0.04, strength: 1))
        // 7.75 + 20 (the 12 by 16 diagonal) + 8.25 = 36 m.
        // The 1742.5 and 4262.5 cm anchors give a grade of 70 cm per metre.
        #expect(surface.height[8*n + 16] == 2285)
        #expect(surface.height[16*n + 22] == 2985)
        #expect(surface.height[24*n + 28] == 3685)
    }

    @Test func switchbackRampChoosesOnePassAtCrossingsAndRetainsTheEndAnchor() throws {
        let n = 65
        func point(_ x: Double, _ z: Double) -> SIMD2<Double> { SIMD2(x, z) / 64 }
        // Repeated points don't add distance. The last segment uses the
        // final slot of the 256-point path.
        var path = Array(repeating: point(8, 16), count: 252)
        path += [point(56, 16), point(56, 24), point(32, 24), point(32, 8)]
        var surface = TerrainSurface(n: n, relief: 30, height: Array(repeating: 1000, count: n*n),
                                     protected: Array(repeating: false, count: n*n))
        surface.height[8*n + 32] = 2920
        try surface.apply(BrushLayer(kind: .ramp, path: path, radius: 2.0 / 64, strength: 0.5))
        // 20 cm per metre at half strength. First pass wins the exact
        // crossing at 24 m, the later pass wins one metre away at 87 m.
        #expect(surface.height[16*n + 32] == 1240)
        #expect(surface.height[17*n + 32] == 1870)
        #expect(surface.height[17*n + 24] == 1080) // Half falloff at 16 m.
        path[255] = point(32, 16)
        surface.height[16*n + 32] = 2760
        try surface.apply(BrushLayer(kind: .ramp, path: path, radius: 2.0 / 64, strength: 1))
        #expect(surface.height[16*n + 32] == 2760)
    }

    @Test func fractionalFlattenSamplesBothTrianglesAndOuterEdges() throws {
        let n = 65, last = n * n - 1
        var heights = [UInt16](repeating: 0, count: n * n)
        heights[last - n - 1] = 200
        heights[last - n] = 600
        heights[last - 1] = 1000
        heights[last] = 2200
        // This quad is deliberately non-planar. A bilinear average would
        // give 1000 cm on the central diagonal instead of 800 cm.
        let cases: [(Double, Double, UInt16)] = [
            (0.25, 0.25, 500), (0.75, 0.75, 1500), (0.5, 0.5, 800),
            (1, 0.25, 1000), (0.25, 1, 1300), (1, 1, 2200)
        ]
        for (u, v, expected) in cases {
            var surface = TerrainSurface(n: n, relief: 22, height: heights, protected: Array(repeating: false, count: heights.count))
            let start = SIMD2(63 + u, 63 + v) / 64
            let end = SIMD2(60.0, 60.0) / 64
            try surface.apply(BrushLayer(kind: .flatten, path: [start, end], radius: 0.05, strength: 1))
            #expect(surface.height[60 * n + 60] == expected)
        }
    }

    @Test func fractionalFlattenUsesEarlierStrokesAndSurvivesUndoAndExport() throws {
        let n = 65, row = 32 * n
        let heights = (0..<(n * n)).map { UInt16(1000 + 100 * ($0 % n)) }
        var project = try Engine.importing(TerrainWriter.binary(heights), named: "plane.u16", into: Project())
        func point(_ x: Double) -> SIMD2<Double> { SIMD2(x, 32) / 64 }
        let raise = BrushLayer(kind: .raise, path: [point(10)], radius: 0.01, strength: 0.4)
        let protect = BrushLayer(kind: .protect, path: [point(13)], radius: 0.01, strength: 1)
        let flatten = BrushLayer(kind: .flatten, path: [point(10.25), point(22)], radius: 0.05, strength: 1)
        var cache = TerrainPreviewCache()
        project.brushes = [raise, protect, flatten]
        let edited = try cache.prepare(project, size: n).0
        // After Raise the endpoint lies a quarter of the way from 2740 to 2100 cm.
        #expect(edited.height[row + 12] == 2580)
        #expect(edited.height[row + 13] == 2300 && edited.protected[row + 13])
        #expect(edited.height[row + 22] == 2580)
        project.brushes?.removeLast()
        let undone = try cache.prepare(project, size: n).0
        #expect(cache.reused.restored == 1)
        #expect(undone.height[row + 10] == 2740 && undone.height[row + 12] == heights[row + 12])
        project.brushes?.append(flatten)
        let reopened = try Project.read(project.encoded())
        let redone = try cache.prepare(reopened, size: n).0
        #expect(redone.height == edited.height)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Engine.export(reopened, to: folder)
        let exported = try Data(contentsOf: folder.appendingPathComponent("height.u16"))
        #expect(exported == TerrainWriter.binary(edited.height))
    }

    @Test func brushRowsMatchExhaustiveDistances() throws {
        let n = 129, span = Double(n - 1)
        let paths: [[SIMD2<Double>]] = [
            [[0,0], [1,1]], [[0,1], [1,0]], [[0.01,0.41], [0.97,0.44]],
            [[0.56,0], [0.49,1]], [[0.19,0.36]], [[0,0], [0,0], [0,1], [1,1]],
            [[0.98,0.1], [0,0.91], [0.87,0.95], [0.06,0.13], [0.98,0.1]]
        ]
        for path in paths {
            for radius in [0.01, 0.0625, 0.2] {
                let original = [UInt16](repeating: 400, count: n*n)
                let mask = (0..<(n*n)).map { $0.isMultiple(of: 37) }
                var raised = TerrainSurface(n: n, relief: 160, height: original, protected: mask)
                var protected = raised
                try raised.apply(BrushLayer(kind: .raise, path: path, radius: radius, strength: 1))
                try protected.apply(BrushLayer(kind: .protect, path: path, radius: radius, strength: 1))
                var heights = original, covered = mask
                // Visit every sample without using either bounding implementation.
                for i in original.indices where !mask[i] {
                    let p = SIMD2(Double(i % n), Double(i / n))
                    var a = path[0] * span, weight: Float = 0
                    for point in path {
                        let b = point * span, ab = b - a
                        let t = min(1, max(0, simd_dot(p-a,ab) / max(1e-12,simd_length_squared(ab))))
                        let d = simd_length((p-a) - ab*t) / (radius * span)
                        if d < 1 {
                            covered[i] = true
                            weight = max(weight, Float((1-d)*(1-d)*(1+2*d)))
                        }
                        a = b
                    }
                    heights[i] = UInt16((400 + 4000 * Double(weight)).rounded())
                }
                #expect(raised.height == heights && raised.protected == mask)
                #expect(protected.height == original && protected.protected == covered)
            }
        }
    }

    @Test func diagonalBrushHistory() throws {
        let large = ProcessInfo.processInfo.environment["TERRAIN_TIMING_2049"] == "1"
        let n = large ? 2049 : 129
        var p = Project()
        p["power"] = large ? 11 : 7
        p["iterations"] = 0
        let kinds: [BrushKind] = [.raise, .lower, .smooth, .protect, .ramp, .flatten]
        p.brushes = kinds.enumerated().map { i, kind in
            let inset = Double(i / 2) * 0.04
            let start = i.isMultiple(of: 2) ? inset : 1 - inset
            return BrushLayer(kind: kind, path: [[0,start], [1,1-start]], radius: 0.015, strength: 0.8)
        }
        var reduced = p
        reduced.brushes?.removeLast(3)
        let expected = try Landscape(reduced, size: n)
        var cache = large ? TerrainPreviewCache() : TerrainPreviewCache(patchBudget: 4*n*n)
        _ = try cache.prepare(p, size: n)
        let painted = try TerrainSource(p, size: n).generate()
        var paintMS = [Double](), undoMS = [Double]()
        for pass in 0..<(large ? 6 : 1) {
            var sample = painted
            let t = DispatchTime.now().uptimeNanoseconds
            for layer in reduced.brushes ?? [] { try sample.apply(layer) }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
            #expect(sample.height == expected.original)
            var copy = cache
            let u = DispatchTime.now().uptimeNanoseconds
            let (map, _) = try copy.prepare(reduced, size: n)
            let undo = Double(DispatchTime.now().uptimeNanoseconds - u) / 1e6
            #expect(copy.reused.restored == 3 && copy.reused.strokes == 3)
            #expect(map.height == expected.height && map.protected == expected.protected)
            #expect(map.water.direction == expected.water.direction && map.water.area == expected.water.area)
            if pass > 0 { paintMS.append(elapsed); undoMS.append(undo) }
            if large && pass == 0 {
                let digest = BenchMetric.bytes("height", map.height.withUnsafeBytes { Data($0) }).hash ?? ""
                print("Terrain diagonal height=\(digest) retainedBytes=\(cache.patchBytes) restored=\(copy.reused.restored) reused=\(copy.reused.strokes)")
            }
        }
        if large { print("Terrain diagonal paintMS=\(paintMS) undoMS=\(undoMS)") }
    }

    /// Repeat the same edit against an immutable baseline. Alternate call
    /// order and keep the pixel-data comparisons outside the timed interval.
    @Test func fullResolutionRefresh() throws {
        let large = ProcessInfo.processInfo.environment["TERRAIN_TIMING_2049"] == "1"
        var p = Project(), baseline = TerrainPreviewCache()
        p["power"] = large ? 11 : 7
        p.brushes = [brush(.raise), brush(.smooth), brush(.ramp), brush(.protect)]
        _ = try Engine.preview(p, mode: 5, time: 0, cache: &baseline)
        var stroke = p, pickup = p, overlay = p
        stroke.brushes?.append(BrushLayer(kind: .lower, path: [[0.72, 0.8], [0.75, 0.83]], radius: 0.03, strength: 0.65))
        pickup["pickup"] = 1.4
        overlay["overlay.wet"] = 1

        func timed(_ solve: () throws -> Preview) throws -> (Preview, Double) {
            let t = DispatchTime.now().uptimeNanoseconds
            let result = try solve()
            return (result, Double(DispatchTime.now().uptimeNanoseconds - t) / 1_000_000)
        }
        for (edit, project) in [("stroke", stroke), ("pickup", pickup), ("overlay", overlay)] {
            var coldMS = [Double](), warmMS = [Double]()
            for pass in 0..<(large ? 5 : 1) {
                var copy = baseline
                func incremental() throws -> Preview { try Engine.preview(project, mode: 5, time: 0, cache: &copy) }
                func cold() throws -> Preview { try Engine.preview(project, mode: 5, time: 0) }
                let a, b: (Preview, Double)
                if pass.isMultiple(of: 2) { a = try timed(incremental); b = try timed(cold) }
                else { b = try timed(cold); a = try timed(incremental) }
                #expect(sameFrame(a.0, b.0))
                #expect(copy.reused.strokes == 4 && copy.reused.base)
                #expect(copy.reused.landscape == (edit == "overlay"))
                #expect(copy.reused.summary == (edit == "overlay"))
                #expect(copy.reused.runoff == (edit == "pickup"))
                warmMS.append(a.1)
                coldMS.append(b.1)
            }
            if large {
                print("Terrain 2049 \(edit) coldMS=\(coldMS) cachedMS=\(warmMS) patchBytes=\(baseline.patchBytes)")
            }
        }
    }

    @Test func cachedGroundAndPlacementProduceByteIdenticalExport() throws {
        var p = Project(), cache = TerrainPreviewCache()
        p["power"] = 7
        p["waterEnabled"] = 1
        p["waterTicks"] = 3
        p["waterRain"] = 1
        p.brushes = [brush(.raise), brush(.protect), brush(.smooth), brush(.ramp)]
        p.scatterLayers = [ScatterLayer()]
        _ = try Engine.preview(p, mode: 5, time: 0, cache: &cache)
        p.brushes?[1].enabled = false
        let (map, water) = try cache.prepare(p, size: 129)
        let scatter = try cache.placement(map, water: water, layers: p.activeScatter)
        #expect(cache.reused.strokes == 1 && cache.reused.restored == 3)
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let a = root.appendingPathComponent("Cached.terrain"), b = root.appendingPathComponent("Cold.terrain")
        try TerrainWriter.write(map, to: a, transient: water, scatter: scatter)
        try Engine.export(p, to: b)
        let names = try files.subpathsOfDirectory(atPath: a.path).sorted()
        #expect(try names == files.subpathsOfDirectory(atPath: b.path).sorted())
        #expect(names.contains("water_depth.u16") && names.contains { $0.hasSuffix(".instances.f32") })
        for name in names {
            let url = a.appendingPathComponent(name)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            #expect(try Data(contentsOf: url) == Data(contentsOf: b.appendingPathComponent(name)), "\(name) differs")
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires Metal for the editor's learned preview"))
    func learnedAndPhysicalSolversDoNotShareOutputsAtTheSameResolution() throws {
        var p = Project(), cache = TerrainPreviewCache()
        p["power"] = 6
        p.brushes = [brush(.raise)]
        let physical = try Engine.preview(p, mode: 5, time: 0, cache: &cache)
        let learned = try Engine.preview(p, mode: 4, time: 0, cache: &cache)
        #expect(cache.reused.strokes == 1 && !cache.reused.landscape)
        #expect(learned.metrics.first?.0 == "U-Net")
        #expect(try sameFrame(learned, Engine.preview(p, mode: 4, time: 0)))
        _ = try Engine.preview(p, mode: 4, time: 0, cache: &cache)
        #expect(cache.reused.landscape)
        let back = try Engine.preview(p, mode: 5, time: 0, cache: &cache)
        #expect(cache.reused.runoff && !cache.reused.landscape)
        #expect(sameFrame(physical, back))
    }

    @Test func overlappingEditsUndoAndReorderRestoreOnlyTheInvalidatedSuffix() throws {
        var cache = TerrainPreviewCache(), p = Project()
        p["plateau"] = 0.07
        var stack = [BrushLayer]()
        for kind in [BrushKind.raise, .ramp, .smooth, .protect, .lower, .flatten] {
            stack.append(brush(kind))
            p.brushes = stack
            try compareFields(p, &cache)
            #expect(cache.reused.base == (stack.count > 1))
            #expect(cache.reused.strokes == stack.count - 1 && cache.reused.restored == 0)
        }
        let original = p
        p.brushes?[3].enabled = false
        try compareFields(p, &cache)
        #expect(cache.reused.strokes == 3 && cache.reused.restored == 3)
        p.brushes?.swapAt(1, 4)
        try compareFields(p, &cache)
        #expect(cache.reused.strokes == 1 && cache.reused.restored == 5)
        p.brushes?[2].path = [[0, 0], [0, 1], [1, 1], [1, 0]]
        try compareFields(p, &cache)
        #expect(cache.reused.strokes == 2)
        try compareFields(original, &cache)
        p = original
        p.brushes?.removeLast()
        try compareFields(p, &cache)
        #expect(cache.reused.strokes == 5 && cache.reused.restored == 1)
        try compareFields(original, &cache)
        #expect(cache.reused.strokes == 5 && cache.reused.restored == 0)
        p.brushes = nil
        try compareFields(p, &cache)
        #expect(cache.reused.restored == 6 && cache.patchBytes == 0)
    }

    @Test func boundedPatchesFallBackToUnpaintedSourceAndThenResume() throws {
        let budget = 2_200
        var cache = TerrainPreviewCache(patchBudget: budget), p = Project()
        p.brushes = (0..<16).map { brush($0.isMultiple(of: 2) ? .raise : .smooth, strength: 0.1) }
        try compareFields(p, &cache)
        #expect(cache.patchBytes > 0 && cache.patchBytes <= budget)
        p.brushes?[15].strength = 0.2
        try compareFields(p, &cache)
        #expect(cache.reused.strokes == 15 && cache.reused.restored == 1)
        p.brushes?[2].kind = .protect
        try compareFields(p, &cache)
        #expect(cache.reused.base && cache.reused.strokes == 0 && cache.reused.restored == 0)
        #expect(cache.patchBytes <= budget)
        p.brushes?.append(brush(.flatten))
        try compareFields(p, &cache)
        #expect(cache.reused.strokes == 16 && cache.patchBytes <= budget)
    }

    @Test func sourceChangesInvalidateTheBaseAndTheBrushJournal() throws {
        var p = Project(), cache = TerrainPreviewCache()
        p.brushes = [brush(.smooth), brush(.protect)]
        try compareFields(p, &cache)
        for (key, value) in ["seed": 161.0, "ridges": 1.2, "warp": 0.5, "featureScale": 1.5, "relief": 135.0, "plateau": 0.15] {
            p[key] = value
            try compareFields(p, &cache)
            #expect(!cache.reused.base && cache.reused.strokes == 0)
        }
        p.sourceLandform = .islands
        try compareFields(p, &cache)
        #expect(!cache.reused.base)
        try compareFields(p, &cache, size: 129)
        #expect(!cache.reused.base)
        var bytes = Data(repeating: 0, count: 2 * 65 * 65)
        p = try Engine.importing(bytes, named: "input.u16", into: p)
        try compareFields(p, &cache)
        bytes[4] = 234
        p.input = bytes
        try compareFields(p, &cache)
        #expect(!cache.reused.base)
        p.gridReference = GridReference(eastingM: 1500, northingM: 5000, datumM: 25)
        try compareFields(p, &cache)
        #expect(cache.reused.landscape)
        p.gridReference = nil
        p.inputName = "input.r16"
        try compareFields(p, &cache)
        #expect(!cache.reused.base)
    }

    @Test func inactiveErosionPreservesPaintAndSharesDrainageWhenReenabled() throws {
        var p = Project(), cache = TerrainPreviewCache()
        p.brushes = [brush(.raise), brush(.protect)]
        p["iterations"] = 40
        p["thermalEnabled"] = 0
        p["hydraulicEnabled"] = 0
        p["waterEnabled"] = 1
        p["waterTicks"] = 2
        let (painted, water) = try cache.prepare(p, size: 65)
        #expect(painted.height == painted.original && painted.protected.contains(true))
        #expect(water != nil)

        // Each setting below independently suppresses hydraulic transfer.
        // The original frame, including its water, is still valid.
        for key in ["pickup", "transport", "rain", "deposition", "hardness", "iterations"] {
            var edit = p
            edit["hydraulicEnabled"] = 1
            switch key {
            case "hardness":
                edit["soilHardness"] = 1
                edit["bedrockHardness"] = 1
                edit["sandHardness"] = 1
            case "deposition": edit[key] = 2
            default: edit[key] = 0
            }
            try compareFields(edit, &cache)
            #expect(cache.reused.landscape && cache.reused.water && !cache.reused.runoff)
        }

        p["hydraulicEnabled"] = 1
        p["iterations"] = 3
        try compareFields(p, &cache)
        #expect(cache.reused.runoff && !cache.reused.landscape && !cache.reused.water)
        p.brushes?.append(brush(.lower))
        try compareFields(p, &cache)
        #expect(!cache.reused.runoff && !cache.reused.landscape)
    }

    @Test func thermalAndUniformRainTransferExactCentimetresWithoutInputRunoff() throws {
        let n = 65, peak = 32 * n + n - 2
        var heights = [UInt16](repeating: 1000, count: n * n)
        heights[peak] = 1100
        var p = try Engine.importing(TerrainWriter.binary(heights), named: "mound.u16", into: Project())
        p["iterations"] = 1
        p["talus"] = 0
        p["rain"] = 2
        p["pickup"] = 0.5
        p["transport"] = 1.5
        p["deposition"] = 0.5
        // The first downhill neighbour is the east boundary. Thermal
        // transport moves 18 cm and uniform rain moves round(6.975) cm.
        for (thermal, hydraulic, flow, cm) in [(false,false,true,0), (true,false,true,18),
                                               (false,true,false,7), (true,true,false,25)] {
            p["thermalEnabled"] = thermal ? 1 : 0
            p["hydraulicEnabled"] = hydraulic ? 1 : 0
            p["flowEnabled"] = flow ? 1 : 0
            let settings = ErosionSettings(p, learned: false)
            let surface = try TerrainSource(p, size: n).generate()
            var runoff: [UInt32]?
            let map = try Landscape(p, surface: surface, settings: settings, model: nil, runoff: &runoff)
            #expect(runoff == nil)
            var expected = heights
            expected[peak] -= UInt16(cm)
            expected[peak + 1] += UInt16(cm)
            #expect(map.height == expected)
            #expect(map.soil[peak] == 157 - UInt16(cm) && map.sediment[peak + 1] == UInt16(cm))
            let final = Drainage(expected, size: n)
            #expect(map.water.direction == final.direction && map.water.area == final.area)
        }
    }

    @Test func erosionDrainageAndRainHaveSeparateReuseBoundaries() throws {
        var p = Project(), cache = TerrainPreviewCache()
        p.brushes = [brush(.lower)]
        p["waterEnabled"] = 1
        p["waterTicks"] = 2
        try compareFields(p, &cache)
        for (key, value) in [("iterations", 3.0), ("talus", 0.3), ("rain", 2.2), ("transport", 0.5),
                             ("pickup", 0.7), ("deposition", 0.3), ("bedrockHardness", 0.5),
                             ("soilHardness", 0.8), ("sandHardness", 0.9), ("thermalEnabled", 0.0),
                             ("flowEnabled", 0.0), ("hydraulicEnabled", 0.0)] {
            p[key] = value
            try compareFields(p, &cache)
            #expect(cache.reused.strokes == 1)
            #expect(cache.reused.runoff == (key != "flowEnabled" && key != "hydraulicEnabled"))
            #expect(!cache.reused.landscape && !cache.reused.water)
        }
        for (key, value) in [("catchment", 0.15), ("waterTicks", 5.0), ("waterRain", 2.0)] {
            p[key] = value
            try compareFields(p, &cache)
            #expect(cache.reused.landscape && !cache.reused.water)
        }
        p["overlay.wet"] = 1
        try compareFields(p, &cache)
        #expect(cache.reused.water && cache.reused.landscape)
        p["waterEnabled"] = 0
        try compareFields(p, &cache)
        #expect(!cache.reused.water && cache.reused.landscape)
    }

    @Test func editorFramesMatchColdViewAcrossScatterAndVolumeChanges() throws {
        var p = Project(), cache = TerrainPreviewCache()
        p["power"] = 7
        p.scatterLayers = [ScatterLayer()]
        p["waterEnabled"] = 1
        p["waterTicks"] = 1
        func check(_ mode: Int = 5) throws {
            let a = try Engine.preview(p, mode: mode, time: 0, cache: &cache)
            let b = try Engine.preview(p, mode: mode, time: 0)
            #expect(sameFrame(a, b))
        }
        try check()
        p["overlay.flow"] = 0
        p["overlay.strata"] = 1
        try check()
        #expect(cache.reused.water && cache.scatter.regenerated.isEmpty)
        p.scatterLayers?[0].seed = 33
        try check()
        #expect(cache.reused.water && !cache.scatter.regenerated.isEmpty)
        p.brushes = [brush(.protect)]
        try check()
        #expect(cache.reused.base && !cache.reused.landscape)
        try check(0)
        #expect(!cache.reused.base)
        p["power"] = 6
        p.volume = VolumeStack(cellM: 1, layers: [
            VolumeLayer(operation: .add, shape: .sphere, material: 2, points: [[30, 40, 30]], radius: 3)
        ])
        let volume = try Engine.volumePreview(p, cache: &cache)
        #expect(cache.reused.landscape && cache.reused.summary)
        #expect(try sameFrame(volume, Engine.volumePreview(p)))
        try check()
        #expect(cache.reused.landscape && cache.reused.summary && !cache.reused.water)
    }

    @Test func failedAndCancelledJobsKeepLastCompleteGeneration() async throws {
        var cache = TerrainPreviewCache(), p = Project()
        p["power"] = 6
        p.brushes = [brush(.raise)]
        let before = try Engine.preview(p, mode: 5, time: 0, cache: &cache)
        var bad = p
        bad.brushes?.append(brush(.smooth))
        bad.scatterLayers = [ScatterLayer(id: "bad id")]
        #expect(throws: StudioError.self) { try Engine.preview(bad, mode: 5, time: 0, cache: &cache) }
        bad = p
        bad.brushes?[0].radius = 0
        #expect(throws: StudioError.self) { try Engine.preview(bad, mode: 5, time: 0, cache: &cache) }
        let original = cache
        let cancelled = Task.detached { [p] in
            var copy = original
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try Engine.preview(p, mode: 5, time: 0, cache: &copy) }
            catch is CancellationError { return true }
            return false
        }
        #expect(try await cancelled.value)
        var checkpoints = 0
        #expect(throws: CancellationError.self) {
            try Drainage([UInt16](repeating: 1, count: 257 * 257), size: 257) {
                checkpoints += 1
                if checkpoints == 4 { throw CancellationError() }
            }
        }
        #expect(checkpoints == 4)
        let after = try Engine.preview(p, mode: 5, time: 0, cache: &cache)
        #expect(cache.reused.landscape && cache.reused.summary && cache.reused.restored == 0)
        #expect(sameFrame(after, before))
    }
}
