import Foundation
import Testing
@testable import StudioKit

@Test func gameplayFindsTheOnlyCrossingAndRejectsABlockedBank() throws {
    let n = 7, heights = [UInt16](repeating: 50, count: n*n)
    var depths = [UInt16](repeating: 0, count: n*n)
    for z in 0..<n { for x in 2...4 { depths[z*n+x] = 451 } }
    for x in 2...4 { depths[3*n+x] = 450 }
    let maps = try GameplayMaps(height: heights, depthMM: depths, size: n, grade: 0, depth: 450)
    #expect(maps.fords.indices.filter { maps.fords[$0] != 0 } == [23,24,25])
    #expect(maps.chokepoints.indices.filter { maps.chokepoints[$0] != 0 } == [22,23,24,25,26])
    #expect(maps.passability[2] == 0 && maps.passability[23] == 255)
    #expect(maps.advantageCM.allSatisfy { $0 == 0 })
    depths[24] = 451
    let closed = try GameplayMaps(height: heights, depthMM: depths, size: n, grade: 0, depth: 450)
    #expect(closed.fords.allSatisfy { $0 == 0 })
    #expect(closed.chokepoints[24] == 0)
}

@Test func gameplayHandlesPeaksEdgesAndAlternatePaths() throws {
    let flat = [UInt16](repeating: 0, count: 25)
    var h = flat
    h[12] = 240
    let peak = try GameplayMaps(height: h, depthMM: flat, size: 5, grade: 35, depth: 0)
    #expect(peak.advantageCM[12] == 240 && peak.advantageCM[0] == -10)
    #expect(peak.passability[12] == 0 && peak.passability[7] == 0)
    let open = try GameplayMaps(height: h, depthMM: flat, size: 5, grade: 240, depth: 0)
    #expect(open.passability.allSatisfy { $0 == 255 })
    #expect(open.chokepoints.allSatisfy { $0 == 0 })
    var water = [UInt16](repeating: 999, count: 25)
    for i in [0,1,5,4] { water[i] = 0 }
    let corner = try GameplayMaps(height: flat, depthMM: water, size: 5, grade: 35, depth: 0)
    #expect(corner.chokepoints.indices.filter { corner.chokepoints[$0] > 0 } == [0])
}

@Test func gameplayExportIsRepeatableAndNeverOverwrites() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    var p = Project()
    p["power"] = 6
    p["waterEnabled"] = 1
    p["waterTicks"] = 1
    let source = dir.appendingPathComponent("sample.terrainproject")
    try p.encoded().write(to: source)
    let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
    let inspected = dir.appendingPathComponent("inspected")
    let snapshot = try TraversalSnapshot(project: p)
    let panel = try GameplayMaps(snapshot: snapshot, grade: 35, depth: 450)
    #expect(snapshot.waterTicks == 1)
    #expect(panel.passableCount == panel.passability.count { $0 == 255 })
    #expect(panel.fordCount == panel.fords.count { $0 == 255 })
    #expect(panel.chokepointCount == panel.chokepoints.count { $0 == 255 })
    try panel.export(to: inspected)
    #expect(throws: StudioError.self) { try panel.export(to: inspected) }
    func run(_ folder: URL, _ grade: String = "35") throws {
        _ = try Engine.run(["gameplay",source.path,"--max-grade-pct",grade,"--out",folder.path])
    }
    #expect(throws: StudioError.self) { try run(a,"-1") }
    try run(a)
    try run(b)
    #expect(throws: StudioError.self) { try run(a) }
    for file in ["passability.u8","fords.u8","chokepoints.u8","height_advantage.i32","manifest.json"] {
        let bytes = try Data(contentsOf: a.appendingPathComponent(file))
        #expect(try bytes == Data(contentsOf: b.appendingPathComponent(file)))
        #expect(try bytes == Data(contentsOf: inspected.appendingPathComponent(file)))
        if file == "manifest.json" {
            let meta = try #require(JSONSerialization.jsonObject(with: bytes) as? [String:Any])
            #expect(meta["waterSource"] as? String == "transient")
            #expect(meta["waterTicks"] as? Int == 1)
        } else { #expect(bytes.count == 65*65*(file.hasSuffix(".i32") ? 4 : 1)) }
    }
}

@Test func gameplayThresholdChangesReuseTheSameGroundAndWater() throws {
    var h = [UInt16](repeating:0,count:9)
    h[4] = 101
    var water = [UInt16](repeating:0,count:9)
    water[0] = 451
    let snapshot = try TraversalSnapshot(height:h,depthMM:water,size:3)
    #expect(snapshot.gradePercent == [0,101,0,101,101,101,0,101,0])
    let a = try GameplayMaps(snapshot:snapshot,grade:100,depth:450)
    let b = try GameplayMaps(snapshot:snapshot,grade:101,depth:451)
    #expect(a.passableCount == 3)
    #expect(b.passableCount == 9)
    #expect(a.advantageCM == b.advantageCM)
    #expect(a.snapshot.depthMM == water && b.snapshot.heightCM == h)
    #expect(throws:StudioError.self) { try GameplayMaps(snapshot:snapshot,grade:1001,depth:450) }
    #expect(throws:StudioError.self) { try GameplayMaps(snapshot:snapshot,grade:35,depth:65536) }
    var p = Project()
    p["power"] = .nan
    #expect(throws:StudioError.self) { try TraversalSnapshot(project:p) }
}

@Test func gameplayKeepsDeepStaticLakesOutOfFordsAndExportsExactDepths() throws {
    // Each pool has a flat centre, so only the water limit can block it.
    let n = 65
    var ground = [UInt16](repeating: .max, count: n*n)
    for (x,drop) in [(10,6553),(32,6554),(54,65535)] {
        for z in 31...33 { for col in (x-1)...(x+1) {
            ground[z*n+col] -= UInt16(drop)
        }}
    }
    var p = try Engine.importing(TerrainWriter.binary(ground),named:"reservoirs.u16",into:Project())
    let snapshot = try TraversalSnapshot(project:p)
    let shallow = 32*n+10, deep = 32*n+32, bottom = 32*n+54
    #expect(snapshot.waterTicks == nil)
    #expect(snapshot.waterDepthMM(at:shallow) == 65_530)
    #expect(snapshot.waterDepthMM(at:deep) == 65_540)
    #expect(snapshot.waterDepthMM(at:bottom) == 655_350)
    let maps = try GameplayMaps(snapshot:snapshot,grade:0,depth:65_535)
    #expect(maps.passability[shallow] == 255 && maps.passability[0] == 255)
    for i in [deep,bottom] {
        #expect(snapshot.gradePercent[i] == 0)
        #expect(maps.passability[i] == 0 && maps.fords[i] == 0 && maps.chokepoints[i] == 0)
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:root) }
    let project = root.appendingPathComponent("reservoirs.terrainproject")
    let output = root.appendingPathComponent("maps")
    try p.encoded().write(to:project)
    _ = try Engine.run(["gameplay",project.path,"--max-grade-pct","0","--max-depth-mm","65535","--out",output.path])
    let pass = try Data(contentsOf:output.appendingPathComponent("passability.u8"))
    #expect(pass == Data(maps.passability))
    let bytes = try Data(contentsOf:output.appendingPathComponent("manifest.json"))
    let meta = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
    #expect(meta["waterSource"] as? String == "drainage-seed")
    #expect(meta["waterSampleBits"] as? Int == 32)
    let map = try Landscape(p,size:n)
    let expected = ground.indices.map { i -> UInt32 in
        let lake = 10 * UInt32(UInt16.max-ground[i])
        return max(lake, map.water.area[i] >= map.threshold ? 10 : 0)
    }
    #expect(meta["waterCRC32"] as? UInt32 == TransientWater.checksum(TerrainWriter.binary(expected)))
    p["waterEnabled"] = 1
    #expect(throws: StudioError.self) { try TraversalSnapshot(project:p) }
}

@Test func gameplayPreservesTheCompactSeedAndExactTransientMaximum() throws {
    var project = Project()
    project["power"] = 6
    let map = try Landscape(project,size:65)
    let seed = try TransientWater.seed(ground:map.height,drainage:map.water,threshold:map.threshold)
    let snapshot = try TraversalSnapshot(project:project)
    #expect(snapshot.depthMM == seed)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:root) }
    try GameplayMaps(snapshot:snapshot,grade:35,depth:450).export(to:root)
    let bytes = try Data(contentsOf:root.appendingPathComponent("manifest.json"))
    let meta = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
    #expect(meta["waterSampleBits"] == nil)
    #expect(meta["waterCRC32"] as? UInt32 == TransientWater.checksum(TerrainWriter.binary(seed)))

    let exact = try TraversalSnapshot(height:[0,0,0,0],depthMM:[65535,0,0,0],size:2,waterTicks:1)
    #expect(exact.waterDepthMM(at:0) == 65_535)
    let maps = try GameplayMaps(snapshot:exact,grade:0,depth:65_535)
    #expect(maps.passability[0] == 255)
}

@Test func drainageRoutesNearTiesToTheSteepestOutletAndWritesItsCatchment() throws {
    // 99² = 9801 beats 2 × 70² = 9800. The old diagonal weight rounded this down.
    let heights: [UInt16] = [1000, 1000, 1000,
                             1000, 1000,  930,
                             1000, 1000,  901]
    let flow = Drainage(heights, size: 3)
    #expect(flow.downstream(4) == 8)
    #expect(flow.rivers(threshold: 1) == [[[1, 1], [2, 2]]])

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("height.u16")
    let output = root.appendingPathComponent("drainage")
    try TerrainWriter.binary(heights).write(to: input)
    _ = try Engine.run(["hydro", input.path, "--out", output.path])
    let directions = try Data(contentsOf: output.appendingPathComponent("flow_direction.u8"))
    let areas = try Data(contentsOf: output.appendingPathComponent("flow_accumulation.u32"))
    #expect(directions == Data([255, 255, 255, 255, 1, 255, 255, 255, 255]))
    let expected: [UInt32] = [1, 1, 1, 1, 1, 1, 1, 1, 2]
    #expect(areas == TerrainWriter.binary(expected))
    #expect(try Data(contentsOf: output.appendingPathComponent("filled.u16")) == TerrainWriter.binary(heights))
}

@Test func drainageHandlesFullRangeDropsUphillNeighboursAndEqualSlopes() {
    func outlet(_ centre: UInt16, east: UInt16, southeast: UInt16, north: UInt16) -> Int? {
        var heights = [UInt16](repeating: centre, count: 9)
        heights[5] = east
        heights[8] = southeast
        heights[1] = north
        return Drainage(heights, size: 3).downstream(4)
    }
    // A 50,000 cm cardinal drop scores 5,000,000,000, beyond the UInt32 range.
    #expect(outlet(65535, east: 15535, southeast: 20535, north: 65535) == 5)
    #expect(outlet(1, east: 0, southeast: 65535, north: 1) == 5)
    // 2 × 29² beats 41² by one. Equal cardinal drops retain east before north.
    #expect(outlet(100, east: 71, southeast: 59, north: 71) == 5)
}

@Test func floodFillsBasinAndDrainsFlats() {
    let n = 9
    var data = [UInt16](repeating: 20, count: n * n)
    for z in 2...6 { for x in 2...6 { data[n * z + x] = 2 } }
    let flow = Drainage(data, size: n)
    #expect(flow.level.allSatisfy { $0 == 20 })
    #expect(flow.lakes(heights: data).count == 5)
    #expect(flow.area.indices.filter { flow.downstream($0) == nil }.reduce(0) { $0 + Int(flow.area[$1]) } == 81)
    for i in data.indices {
        var p = i, steps = 0
        while let next = flow.downstream(p), steps < data.count {
            #expect(flow.area[next] > flow.area[p])
            p = next
            steps += 1
        }
        #expect(steps < data.count)
    }
    #expect(flow.direction == Drainage(data, size: n).direction)
}

@Test func conservationAndProtection() throws {
    var project = Project()
    project["plateau"] = 0.13
    let result = try Landscape(project, size: 65)
    #expect(result.height != result.original)
    let total = result.height.reduce(0) { $0 + Int($1) }
    let start = result.original.reduce(0) { $0 + Int($1) }
    #expect(total == start)
    #expect(result.protected.contains(true))
    #expect(result.height.indices.allSatisfy {
        !result.protected[$0] || result.original[$0] == result.height[$0]
    })
    #expect(result.height.indices.allSatisfy { result.soil[$0] + result.sediment[$0] <= result.height[$0] })
}

@Test func importsSixteenBitAndRejectsTruncation() throws {
    let pgm = Data("P5\n# binary\n2 2\n65535\n".utf8) + Data([0,0,255,255,0,128,1,0])
    let map = try HeightMap(bytes: pgm, name: "source.pgm")
    #expect(map.samples == [0,65535,128,256])
    #expect(map.value(0.5,0) == 0.5)
    let r16 = try HeightMap(bytes: Data([0,0,255,255,128,0,0,1]), name: "source.r16")
    #expect(map.samples == r16.samples)
    #expect(throws: StudioError.self) { try HeightMap(bytes: pgm.dropLast(), name: "truncated.pgm") }
    #expect(throws: StudioError.self) { try HeightMap(bytes: Data([0,1,2,3,4]), name: "bad.r16") }
}

@Test func exportAndRecomputeHydrology() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let folder = dir.appendingPathComponent("valley.terrain")
    let water = dir.appendingPathComponent("water")
    _ = try Engine.run(["build","--size","65","--out",folder.path])
    let height = folder.appendingPathComponent("height.u16")
    #expect(try Data(contentsOf: height).count == 65 * 65 * 2)
    _ = try Engine.run(["hydro",height.path,"--out",water.path])
    for file in ["flow_direction.u8","flow_accumulation.u32","filled.u16"] {
        let original = try Data(contentsOf: folder.appendingPathComponent(file))
        #expect(try Data(contentsOf: water.appendingPathComponent(file)) == original)
    }
    for file in ["manifest.json","scene.gltf","rivers.json","lakes.json"] {
        _ = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(file)))
    }
    #expect(throws: StudioError.self) { try Engine.run(["build","--size","65","--out",folder.path]) }
}

@Test func learnedPreviewStaysSeparateFromExport() throws {
    let model = try ErosionNetwork.trained.get()
    let project = Project()
    let reference = try Landscape(project, size: 65)
    let learned = try Landscape(project, size: 65, model: model)
    #expect(learned.height != reference.original)
    #expect(learned.height != reference.height)
    #expect(try Landscape(project,size:65).height == reference.height)
    let report = try model.report(project:project)
    #expect(report.contains("learnedRMSEcm"))
    #expect(report.contains("unmodifiedRMSEcm"))
}

@Test func orderedBrushLayersAreReplayable() throws {
    let center = SIMD2<Double>(0.5,0.5)
    let raise = BrushLayer(kind:.raise,path:[center],radius:0.1,strength:0.6)
    let protect = BrushLayer(kind:.protect,path:[center],radius:0.06,strength:1)
    var project = Project()
    project["iterations"] = 0
    let base = try Landscape(project,size:65)
    let i = 32 * 65 + 32
    project.brushes = [raise,protect]
    let raised = try Landscape(project,size:65)
    #expect(raised.height[i] > base.height[i])
    #expect(raised.protected[i])
    project.brushes = [protect,raise]
    let locked = try Landscape(project,size:65)
    #expect(locked.height[i] == base.height[i])
    #expect(try Project.read(project.encoded()) == project)
    for kind in BrushKind.allCases {
        let stroke = BrushLayer(kind:kind,path:[.zero,center,SIMD2(1,1)],radius:0.05,strength:1)
        project.brushes = [stroke]
        let a = try Landscape(project,size:65)
        #expect(try Landscape(project,size:65).height == a.height)
    }
    project.brushes = [raise,raise]
    #expect(throws:StudioError.self) { try Project.read(project.encoded()) }
}

@Test func terrainControlsChangeTheSimulation() throws {
    var p = Project()
    p["power"] = 7
    let initial = try Landscape(p,size:65)
    p["hydraulicEnabled"] = 0
    p["thermalEnabled"] = 0
    let still = try Landscape(p,size:65)
    #expect(still.height == still.original)
    #expect(still.height != initial.height)
    p["ridges"] = 0
    #expect(try Landscape(p,size:65).original != initial.original)
    let full = try Engine.preview(p,mode:5,time:0)
    #expect(full.metrics.first?.1 == "129 × 129")
    #expect(!full.mesh.vertices.isEmpty)
    p.values["overlay.flow"] = 0
    let hidden = try Engine.preview(p,mode:5,time:0)
    #expect(hidden.mesh.vertices.count < full.mesh.vertices.count)
}

@Test func failedRasterImportAndCustomErosionDoNotCorruptPreview() throws {
    let base = Project()
    let original = try Engine.importing(Data("P2\n2 2\n255\n0 20 50 220".utf8),named:"input.pgm",into:base)
    #expect(throws: StudioError.self) { try Engine.importing(Data([1,2,3]),named:"broken.r16",into:original) }
    #expect(original.inputName == "input.pgm")
    #expect(Engine.supportsNeuralPreview(original))
    var adjusted = original
    adjusted["pickup"] = 0.2
    #expect(!Engine.supportsNeuralPreview(adjusted))
    let preview = try Engine.preview(adjusted,mode:4,time:0)
    let physical = try Engine.preview(adjusted,mode:0,time:0)
    #expect(preview.metrics.first?.0 == "Preview")
    #expect(preview.curves == physical.curves)
}
