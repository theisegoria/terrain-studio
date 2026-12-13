import Foundation
import Testing
@testable import StudioKit

private func levelField() throws -> Project {
    var p = Project()
    p["iterations"] = 0
    p["power"] = 7
    p["relief"] = 100
    p.input = Data("P2\n2 2\n100\n20 20 20 20".utf8)
    p.inputName = "plain.pgm"
    return p
}

private func spaced(_ points: [ScatterPoint]) -> Bool {
    for i in points.indices {
        let a = points[i]
        for j in 0..<i {
            let b = points[j]
            let x = a.x-b.x, z = a.z-b.z, minimum = a.radius+b.radius
            if Double(x*x+z*z) < minimum*minimum { return false }
        }
    }
    return true
}

@Test func scatterDensitySpacingMasksAndRepeatability() throws {
    var p = Project()
    p["plateau"] = 0.1
    var rules = ScatterLayer()
    rules.maxSlopeDegrees = 35
    rules.riverSetbackM = 2.5
    rules.maxHeightM = 50
    rules.maxWetness = 200
    rules.maxFlowCells = 300
    rules.maxSedimentCM = 450
    rules.userMask = Data("P2\n2 2\n1\n0 1 0 1".utf8)
    let map = try Landscape(p,size:257)
    let data = try Scatter.generate(map,water:nil,layers:[rules])[0]
    let again = try Scatter.generate(map,water:nil,layers:[rules])[0]
    #expect(data.points == again.points)
    #expect(data.expected > 100)
    #expect(abs(Double(data.points.count)/data.expected-1) <= 0.05)
    #expect(Set(data.points.map(\.classIndex)).count == 2)
    #expect(spaced(data.points))
    let wet = map.wetness
    let slope = tan(rules.maxSlopeDegrees * .pi/180)
    let valid = data.points.allSatisfy { point in
        let i = point.cell
        return point.x >= 128 && !map.protected[i] && point.y <= 50 &&
            wet[i] <= 200 && map.water.area[i] <= 300 && map.sediment[i] <= 450 &&
            map.height[i] == map.water.level[i] && Scatter.slopeSquared(map,i) <= slope*slope &&
            point.y == Float(map.height[i])/100
    }
    #expect(valid)
    let segments = map.height.indices.compactMap { i -> (Int,Int)? in
        guard map.water.area[i] >= map.threshold, let j = map.water.downstream(i) else { return nil }
        return (i,j)
    }
    #expect(!segments.isEmpty)
    let separated = data.points.allSatisfy { p in
        segments.allSatisfy { i,j in
            let x = Double(p.x-i%map.n), z = Double(p.z-i/map.n)
            let dx = Double(j%map.n-i%map.n), dz = Double(j/map.n-i/map.n)
            let t = min(1,max(0,(x*dx+z*dz)/(dx*dx+dz*dz)))
            return (x-t*dx)*(x-t*dx)+(z-t*dz)*(z-t*dz) >= 6.25
        }
    }
    #expect(separated)
}

@Test func scatterLocalRegenerationAndCrossLayerSpacing() throws {
    var p = try levelField()
    var a = ScatterLayer(id:"plants")
    a.riverSetbackM = 0
    a.densityPerHectare = 120
    a.classes = [ScatterClass("shrub",kind:.plant,radiusM:1)]
    var b = ScatterLayer(id:"rocks")
    b.riverSetbackM = 0
    b.seed = 75
    b.densityPerHectare = 100
    b.classes = [ScatterClass("slate",kind:.rock,radiusM:1.4)]
    let flat = try Landscape(p,size:193)
    let before = try Scatter.generate(flat,water:nil,layers:[a,b])
    #expect(spaced(before.flatMap(\.points)))
    #expect(before.allSatisfy { abs(Double($0.points.count)/$0.expected-1) <= 0.05 })
    p.brushes = [BrushLayer(kind:.protect,path:[SIMD2(0.08,0.08)],radius:0.08,strength:1)]
    let protected = try Landscape(p,size:193)
    let after = try Scatter.generate(protected,water:nil,layers:[a,b])
    let tile = try Scatter.generate(protected,water:nil,layers:[a,b],tiles:[4])
    #expect(before[0].points != after[0].points)
    for l in before.indices {
        #expect(before[l].points.filter { $0.x >= 128 } == after[l].points.filter { $0.x >= 128 })
        #expect(after[l].points.allSatisfy { !protected.protected[$0.cell] })
        let center = after[l].points.filter { $0.x/64 == 1 && $0.z/64 == 1 }
        #expect(tile[l].points == center)
    }
}

@Test func scatterZeroDensityOversizeAndTransientFlood() throws {
    var project = try levelField()
    let map = try Landscape(project,size:129)
    var rule = ScatterLayer()
    rule.riverSetbackM = 0
    rule.densityPerHectare = 0
    #expect(try Scatter.generate(map,water:nil,layers:[rule])[0].points.isEmpty)
    rule.densityPerHectare = 3
    rule.classes = [ScatterClass("giant",kind:.rock,radiusM:70)]
    let giant = try Scatter.generate(map,water:nil,layers:[rule])[0]
    #expect(!giant.points.isEmpty)
    #expect(spaced(giant.points))
    project["waterRain"] = 2
    project["waterTicks"] = 1
    let water = try TransientWater(map,project:project)
    #expect(try Scatter.generate(map,water:water,layers:[rule])[0].points.isEmpty)
    rule.maxDepthMM = 50
    #expect(try Scatter.generate(map,water:water,layers:[rule])[0].points == giant.points)
    rule.densityMap = Data("P2\n2 2\n1\n0 0 0 0".utf8)
    #expect(try Scatter.generate(map,water:nil,layers:[rule])[0].points.isEmpty)
    #expect(throws: StudioError.self) { try ScatterLayer.validate([ScatterLayer(id:"../unsafe")]) }
    #expect(throws: StudioError.self) { try ScatterLayer.validate([rule,rule]) }
}

@Test func scatterCLIAndEditorExportIdenticalBundles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:root) }
    let base = root.appendingPathComponent("base.terrainproject")
    let authored = root.appendingPathComponent("cover.terrainproject")
    let a = root.appendingPathComponent("a.terrain"), b = root.appendingPathComponent("b.terrain")
    var p = try levelField()
    p["power"] = 6
    p["waterEnabled"] = 1
    try p.encoded().write(to:base)
    let options = ["--seed","83","--density","450","--clustering","0.55","--setback-m","1"]
    _ = try Engine.run(["scatter",base.path,"--out",authored.path]+options)
    let next = try Project.read(Data(contentsOf:authored))
    #expect(!Engine.supportsNeuralPreview(next))
    let preview = try Engine.preview(next,mode:0,time:0)
    #expect(preview.metrics.last?.0 == "Instances")
    #expect(preview.mesh.vertices.count > (try Engine.preview(p,mode:0,time:0)).mesh.vertices.count)
    try Engine.export(next,to:a)
    _ = try Engine.run(["scatter",base.path,"--out",b.path]+options)
    _ = try Engine.run(["scatter-check",a.path])
    _ = try Engine.run(["water-check",a.path])
    for file in try FileManager.default.subpathsOfDirectory(atPath:a.path) where file != "scatter" {
        let first = try Data(contentsOf:a.appendingPathComponent(file))
        let second = try Data(contentsOf:b.appendingPathComponent(file))
        #expect(first == second)
    }
    let file = a.appendingPathComponent("scatter/ground-cover.instances.f32")
    var bytes = try Data(contentsOf:file)
    #expect(bytes.count == (Int(preview.metrics.last?.1 ?? "0") ?? 0)*20)
    bytes[0] ^= 1
    try bytes.write(to:file)
    #expect(throws: StudioError.self) { try ScatterBundle.verify(a) }
    try bytes.dropLast().write(to:file)
    #expect(throws: StudioError.self) { try ScatterBundle.verify(a) }
}

@Test func scatterPhysicalGatesAndScaleRanges() throws {
    var p = try levelField()
    p["plateau"] = 0
    let flat = try Landscape(p,size:65)
    var layer = ScatterLayer()
    layer.riverSetbackM = 0
    layer.classes = [ScatterClass("spruce",kind:.plant,radiusM:0.5)]
    layer.classes[0].minScale = 1.5
    layer.classes[0].maxScale = 1.75
    layer.classes[0].minYawDegrees = 90
    layer.classes[0].maxYawDegrees = 120
    let first = try Scatter.generate(flat,water:nil,layers:[layer])[0]
    #expect(!first.points.isEmpty)
    #expect(first.points.allSatisfy { (1.5...1.75).contains($0.scale) && $0.yaw >= Float.pi/2 && $0.yaw <= 2.095 })
    layer.densityMap = Data("P2\n2 2\n2\n1 1 1 1".utf8)
    let half = try Scatter.generate(flat,water:nil,layers:[layer])[0]
    #expect(abs(half.expected/first.expected-0.5)<0.0001)
    layer.seed += 1
    #expect(try Scatter.generate(flat,water:nil,layers:[layer])[0].points != half.points)
    layer.minFlowCells = UInt32.max
    layer.maxFlowCells = UInt32.max
    #expect(try Scatter.generate(flat,water:nil,layers:[layer])[0].points.isEmpty)
    layer.minFlowCells = 1
    layer.minSedimentCM = 1
    #expect(try Scatter.generate(flat,water:nil,layers:[layer])[0].points.isEmpty)
    layer.minSedimentCM = 0
    layer.minHeightM = 21
    #expect(try Scatter.generate(flat,water:nil,layers:[layer])[0].points.isEmpty)
    layer.minHeightM = 0
    layer.maxWetness = 0
    #expect(try Scatter.generate(flat,water:nil,layers:[layer])[0].points.isEmpty)
    layer.enabled = false
    #expect(try Scatter.generate(flat,water:nil,layers:[layer]).isEmpty)
}

private func confirmPlacement(_ map: Landscape, _ layers: [ScatterLayer], _ cache: inout ScatterPreviewCache,
                              water: TransientWater? = nil) throws -> [ScatterResult] {
    let incremental = try Scatter.update(map,water:water,layers:layers,cache:&cache)
    let baseline = try Scatter.generate(map,water:water,layers:layers)
    #expect(incremental.map(\.expected) == baseline.map(\.expected))
    #expect(incremental.map(\.points) == baseline.map(\.points))
    return incremental
}

@Test func scatterResamplesOnlyChangedTilesAndRestoresBlockersOnUndo() throws {
    var p = try levelField()
    var a = ScatterLayer(id:"bush")
    a.riverSetbackM = 0
    a.densityMap = Data("P2\n2 2\n4\n4 2 1 0".utf8)
    var b = ScatterLayer(id:"stone")
    b.classes = [ScatterClass("granite",kind:.rock,radiusM:1)]
    b.riverSetbackM = 0
    b.allowProtected = true
    let rules = [a,b]
    var state = ScatterPreviewCache()
    let original = try Landscape(p,size:257)
    let before = try confirmPlacement(original,rules,&state)
    #expect(state.regenerated == Set(0..<16))
    _ = try confirmPlacement(original,rules,&state)
    #expect(state.regenerated.isEmpty && state.reconciled.isEmpty)
    p.brushes = [BrushLayer(kind:.protect,path:[SIMD2(0.125,0.125)],radius:0.06,strength:1)]
    let changed = try Landscape(p,size:257)
    let after = try confirmPlacement(changed,rules,&state)
    #expect(state.regenerated == [0])
    #expect(state.reconciled == [0,1,4,5])
    #expect(before[0].points != after[0].points)
    for i in rules.indices {
        let farBefore = before[i].points.filter { $0.x >= 128 || $0.z >= 128 }
        let farAfter = after[i].points.filter { $0.x >= 128 || $0.z >= 128 }
        #expect(farBefore == farAfter)
    }
    let undo = try confirmPlacement(original,rules,&state)
    #expect(undo.map(\.points) == before.map(\.points))
    #expect(state.regenerated == [0])
    b.classes[0].radiusM = 70
    _ = try confirmPlacement(original,[a,b],&state)
    #expect(state.regenerated.count == 16)
    _ = try confirmPlacement(changed,[a,b],&state)
    #expect(state.regenerated == [0])
    #expect(state.reconciled.count == 16)
}

@Test func scatterRefreshChecksWaterGatesAllEightLayersAndSupportHeight() throws {
    let p = try levelField()
    let map = try Landscape(p,size:129)
    var layers = (0..<8).map { ScatterLayer(id:"cover-\($0)") }
    for i in layers.indices {
        layers[i].riverSetbackM = 0
        layers[i].maxSlopeDegrees = 90
        layers[i].maxDepthMM = i == 7 ? 0 : 80
        layers[i].densityPerHectare = i == 7 ? 300 : 20
        layers[i].classes = [ScatterClass("grass",kind:.plant,radiusM:0.2)]
    }
    var state = ScatterPreviewCache()
    let start = try confirmPlacement(map,layers,&state)
    let site = try #require(start[7].points.first { $0.x >= 64 && $0.z >= 64 })
    var depths = [UInt16](repeating:0,count:map.height.count)
    depths[site.cell] = 1
    let rain = TransientWater(depth:depths,ticks:1,initial:0,total:1,added:1)
    let flooded = try confirmPlacement(map,layers,&state,water:rain)
    #expect(state.regenerated == [3])
    #expect(!flooded[7].points.contains(site))
    var h = map.height
    h[site.cell] += 1
    let higher = Landscape(rebuilding:map,heights:h,soil:map.soil,sediment:map.sediment)
    _ = try confirmPlacement(map,layers,&state)
    let moved = try confirmPlacement(higher,layers,&state)
    #expect(state.regenerated == [3])
    #expect(moved[7].points.first { $0.cell == site.cell }?.y == Float(h[site.cell])/100)
    let snapshot = state
    #expect(throws:StudioError.self) { try Scatter.update(map,water:nil,layers:layers+[layers[0]],cache:&state) }
    #expect(snapshot.regenerated == state.regenerated)
    _ = try confirmPlacement(higher,layers,&state)
    #expect(state.regenerated.isEmpty)
    _ = try confirmPlacement(higher,[],&state)
    #expect(state.tileCount == 0)
}

@Test func scatterEditorPreviewRetainsExactPositionsAcrossModesAndBranches() throws {
    var p = try levelField()
    p.scatterLayers = [ScatterLayer()]
    var state = ScatterPreviewCache()
    _ = try Engine.preview(p,mode:5,time:0,scatterCache:&state)
    #expect(state.tileCount == 4)
    let copy = state
    p.values["overlay.strata"] = 1
    _ = try Engine.preview(p,mode:5,time:1,scatterCache:&state)
    #expect(state.regenerated.isEmpty)
    p.brushes = [BrushLayer(kind:.lower,path:[SIMD2(0.5,0.33)],radius:0.08,strength:0.15)]
    let frame = try Engine.preview(p,mode:5,time:0,scatterCache:&state)
    let rebuilt = try Engine.preview(p,mode:5,time:0)
    #expect(frame.mapColors == rebuilt.mapColors)
    #expect(frame.mesh.vertices.map(\.position) == rebuilt.mesh.vertices.map(\.position))
    #expect(!state.regenerated.isEmpty)
    _ = try Engine.preview(p,mode:0,time:0,scatterCache:&state)
    #expect(state.tileCount == 1 && state.regenerated == [0])
    #expect(copy.tileCount == 4)
}

@Test func scatterRefreshCommandVerifiesShippedRecordsAndRejectsInvalidRuns() throws {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let examples = root.appendingPathComponent("Examples")
    let edited = examples.appendingPathComponent("Glade.terrainproject")
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".terrainproject")
    defer { try? FileManager.default.removeItem(at:path) }
    _ = try Engine.run(["scatter",examples.appendingPathComponent("Sample.terrainproject").path,
                        "--rules",examples.appendingPathComponent("Forest.json").path,"--out",path.path])
    let args = ["scatter-refresh",path.path,edited.path]
    let json = try Engine.run(args)
    let report = try #require(try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any])
    #expect(report["tiles"] as? Int == 16)
    #expect(report["regenerated"] as? [Int] == [0])
    #expect(report["spacingChecked"] as? [Int] == [0,1,4,5])
    #expect((report["equalBytesPerRun"] as? Int ?? 0) > 0)
    for invalid in [["--runs","0"],["--runs","2"],["--runs","23"],["--extra","1"],["--runs"]] {
        #expect(throws:StudioError.self) { try Engine.run(args+invalid) }
    }
}
