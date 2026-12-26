import Foundation
import Testing
@testable import StudioKit

private func freshSimulationFolder() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    return root
}

private func bowlSource() throws -> Project {
    var samples = [UInt16](repeating:2000,count:65*65)
    samples[20*65+20] = 1800
    var p = try Engine.importing(TerrainWriter.binary(samples),named:"bowl.u16",into:Project())
    p.gridReference = GridReference(eastingM:600_000,northingM:6_100_000,datumM:-120)
    p.brushes = [BrushLayer(kind:.protect,path:[SIMD2(0.125,0.125)],radius:0.05,strength:1)]
    p.volume = VolumeStack(cellM:1,layers:[VolumeLayer(operation:.add,shape:.sphere,material:2,
        points:[SIMD3(45,22,45)],radius:4)])
    var layer = ScatterLayer()
    layer.maxDepthMM = .max
    layer.riverSetbackM = 0
    p.scatterLayers = [layer]
    return p
}

@Test func centimetreRasterRoundTripsAtNativeScale() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    let url = root.appendingPathComponent("heights.u16")
    let file = root.appendingPathComponent("area.terrainproject")
    var samples = (0..<65*65).map { UInt16($0) }
    samples[200] = 65535
    let data = TerrainWriter.binary(samples)
    try data.write(to:url)
    let command = ["import-height",url.path,"--origin-m","600000,6100000,-120","--out",file.path]
    _ = try Engine.run(command)
    #expect(throws:Error.self) { try Engine.run(command) }
    var project = try Project.read(Data(contentsOf:file))
    #expect(project.inputName == "heights.u16" && project.input == data)
    #expect(project.usesCentimetres && project["power"] == 6 && project["iterations"] == 0)
    project["relief"] = 5
    let map = try Landscape(project,size:65)
    #expect(map.height == samples)
    #expect(map.gridReference?.coordinate(x:12,z:13,heightCM:65535) == SIMD3(600012,535.35,6099987))
    let folder = root.appendingPathComponent("map.terrain")
    try Engine.export(project,to:folder)
    #expect(try Data(contentsOf:folder.appendingPathComponent("height.u16")) == data)
    let metadata = try JSONSerialization.jsonObject(with:Data(contentsOf:folder.appendingPathComponent("manifest.json"))) as? [String:Any]
    #expect((metadata?["gridReference"] as? [String:Double])?["datumM"] == -120)
    project["power"] = 7
    #expect(throws:Error.self) { try project.encoded() }
    #expect(throws:Error.self) { try Engine.importing(data.dropLast(2),named:"bad.u16",into:Project()) }
    #expect(throws:Error.self) { try Engine.importing(Data(count:64*64*2),named:"small.u16",into:Project()) }
    #expect(throws:Error.self) { try GridReference(datumM:.infinity).validate() }
}

private func overviewWater(_ depth: UInt16) -> SIMD3<Float> {
    let f = min(1,Float(depth)/200)
    return SIMD3(0.08,0.64-0.32*f,0.89-0.16*f)
}

@Test func waterOverviewKeepsSingleCellPoolsAndCutsBetweenDisplaySamples() throws {
    let n = 257
    // Every odd/odd sample is a 10 cm cut in a slope rising 2 cm per row.
    // Its lowest neighbour is the preceding row, leaving exactly 80 mm of
    // water. A stride-two preview missed all 128 × 128 of these pools.
    var heights = (0..<(n*n)).map { UInt16(1000 + 2*($0/n)) }
    for z in stride(from:1,to:n,by:2) {
        for x in stride(from:1,to:n,by:2) { heights[z*n+x] -= 10 }
    }
    var project = try Engine.importing(TerrainWriter.binary(heights),named:"pools.u16",into:Project())
    project["catchment"] = 4
    let session = try WaterSession(project:project,rainMM:0)
    let initial = try session.saved()
    let pools = try session.frame(x:255,z:255)
    #expect(pools.displayWidth == 129 && pools.depthMM == 80)
    #expect(pools.colors.count(where: { $0 == overviewWater(80) }) == 128*128)
    #expect(pools.colors.first == overviewWater(80) && pools.colors.last == overviewWater(80))
    // The corner shares a pixel with the last pool but its own readout stays dry.
    let corner = try session.frame(x:256,z:256)
    #expect(corner.depthMM == 0 && corner.colors.last == overviewWater(80))
    #expect(try session.saved() == initial)

    try session.dig(x:255,z:255,centimetres:1)
    let cut = try session.frame(x:255,z:255)
    #expect(cut.depthMM == 0 && cut.ledger.drainedWaterL == 80)
    #expect(cut.colors.last == SIMD3<Float>(0.85,0.44,0.35))
    #expect(pools.colors.last == overviewWater(80)) // A published frame remains immutable.
    let resumed = try WaterSession(project:project,resuming:session.saved())
    let same = try resumed.frame(x:255,z:255).colors == cut.colors
    #expect(same)
}

@Test func waterOverviewRefreshesActiveCellsAcrossSkippedFrames() throws {
    let n = 257
    let heights = (0..<(n*n)).map { UInt16(1000 + 2*($0/n)) }
    var project = try Engine.importing(TerrainWriter.binary(heights),named:"slope.u16",into:Project())
    project["catchment"] = 4
    let session = try WaterSession(project:project,rainMM:0)
    var source = WaterCellRates(x:255,z:256)
    source.inflowMM = 90
    try session.setCellRates([source])
    let before = try session.frame(x:255,z:256)
    #expect(before.ledger.waterL == 0)
    try session.step()
    let first = try session.frame(x:255,z:256)
    #expect(first.depthMM == 90 && first.colors.last == overviewWater(90))
    try session.dig(x:255,z:256,centimetres:3)
    let dry = try session.frame(x:255,z:256)
    #expect(dry.colors.last == SIMD3<Float>(0.85,0.44,0.35))
    for _ in 0..<6 { try session.step() }
    let later = try session.frame(x:255,z:256)
    let resumed = try WaterSession(project:project,resuming:session.saved())
    let fresh = try resumed.frame(x:255,z:256)
    let equal = later.colors == fresh.colors
    #expect(equal && later.colors.last != dry.colors.last)
    #expect(later.ledger == fresh.ledger && later.depthMM == fresh.depthMM)
}

@Test func liveDigsObserveProtectionVolumeAndCumulativeSupport() throws {
    let p = try bowlSource()
    let s = try WaterSession(project:p,rainMM:1)
    let original = try s.ledger()
    #expect(try s.frame(x:8,z:8).blocked)
    #expect(try s.frame(x:37,z:45).blocked)
    #expect(try !s.frame(x:36,z:45).blocked)
    for (x,z) in [(-1,0),(0,65),(8,8),(45,45),(37,45)] {
        #expect(throws:Error.self) { try s.dig(x:x,z:z,centimetres:1) }
    }
    #expect(try s.ledger() == original)
    let bowl = try s.frame(x:20,z:20)
    #expect(bowl.depthMM == 2000 && bowl.coordinate == SIMD3(600020,-102,6099980))
    #expect(bowl.colors[20*65+20] == overviewWater(2000))
    #expect(bowl.colors[8*65+8] == SIMD3<Float>(0.81,0.52,0.21))
    let soil = s.soil[20*65+20]
    #expect(try s.dig(x:20,z:20,centimetres:100) == 100)
    #expect(s.soil[20*65+20] == soil-100)
    #expect(try s.frame(x:20,z:20).depthMM == 0)
    #expect(try s.dig(x:20,z:20,centimetres:65535) == 1700)
    #expect(try s.dig(x:20,z:20,centimetres:1) == 0)
    #expect(s.soil[20*65+20] == 0)
    let a = try s.ledger()
    #expect(a.drainedWaterL == 2000 && a.excavatedL == 18000 && a.digs == 2)
    let map = try Landscape(p,size:65)
    var zero = p
    zero["waterTicks"] = 0
    let scatter = try Scatter.generate(map,water:TransientWater(map,project:zero),layers:p.activeScatter)
    let point = try #require(scatter.first?.points.first { $0.cell%65 < 30 && $0.cell/65 > 25 })
    let x = point.cell%65, z = point.cell/65
    _ = try s.dig(x:x,z:z,centimetres:15)
    #expect(try s.ledger().displacedInstances == a.displacedInstances)
    _ = try s.dig(x:x,z:z,centimetres:1)
    _ = try s.dig(x:x,z:z,centimetres:20)
    #expect(try s.ledger().displacedInstances == a.displacedInstances+1)
    try s.step()
    let b = try s.ledger()
    #expect(b.suppliedWaterL == 4225)
    #expect(b.waterL+b.drainedWaterL+b.evaporatedWaterL == b.initialWaterL+b.suppliedWaterL)
}

@Test func sessionSnapshotAndScriptReplayAgreeAcrossEveryLayer() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    let file = root.appendingPathComponent("source.terrainproject")
    let a = root.appendingPathComponent("a.terrain"), b = root.appendingPathComponent("b.terrain")
    let p = try bowlSource()
    try p.encoded().write(to:file)
    let s = try WaterSession(project:p,rainMM:1)
    try s.dig(x:20,z:20,centimetres:10)
    try s.step()
    try s.step()
    try s.dig(x:20,z:20,centimetres:25)
    try s.export(to:a)
    let base = ["simulate",file.path,"--ticks","2","--rain-mm","1"]
    let rejected = [["2,3,3,1","1,4,4,1"],["3,20,20,1"],["0,8,8,1"],["1,45,45,1"],["0,20,20,0"]]
    for edits in rejected {
        let args = base + edits.flatMap { ["--dig",$0] } + ["--out",b.path]
        #expect(throws:Error.self) { try Engine.run(args) }
        #expect(!FileManager.default.fileExists(atPath:b.path))
    }
    let report = try Engine.run(base+["--dig","0,20,20,10","--dig","2,20,20,25","--out",b.path])
    #expect(try JSONDecoder().decode(WaterLedger.self,from:Data(report.utf8)) == s.ledger())
    for check in ["water-check","scatter-check","volume-check"] { _ = try Engine.run([check,b.path]) }
    let fm = FileManager.default
    #expect(try fm.subpathsOfDirectory(atPath:a.path).sorted() == fm.subpathsOfDirectory(atPath:b.path).sorted())
    for item in try fm.subpathsOfDirectory(atPath:a.path) {
        let left = a.appendingPathComponent(item), right = b.appendingPathComponent(item)
        guard try left.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { continue }
        #expect(try Data(contentsOf:left) == Data(contentsOf:right), "Replay differs for \(item)")
    }
    let metadata = b.appendingPathComponent("manifest.json")
    let bytes = try Data(contentsOf:metadata)
    var manifest = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
    var ledger = try #require(manifest["simulation"] as? [String:Any])
    ledger["initialWaterL"] = UInt64.max
    manifest["simulation"] = ledger
    try TerrainWriter.json(manifest,to:metadata)
    #expect(throws:Error.self) { try Engine.run(["water-check",b.path]) }
}

@Test func levelingAPoolPreservesTheLedgerAndCanResumeThroughTheCLI() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    func file(_ name:String) -> URL { root.appendingPathComponent(name) }
    let source = file("StillPool.terrainproject")
    let fixture = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples/Water/StillPool.terrainproject")
    let data = try Data(contentsOf:fixture)
    try data.write(to:source)
    let project = try Project.read(data)
    let session = try WaterSession(project:project,rainMM:0)
    #expect(try session.dig(x:34,z:32,centimetres:1) == 1)
    for _ in 0..<100 { try session.step() }
    func channel() throws -> [UInt16] {
        try (30...34).map { try session.frame(x:$0,z:32).depthMM }
    }
    let ledger = try session.ledger()
    let before = try session.saved()
    #expect(try channel() == [48,47,46,45,54])
    let result = try session.levelStillPools()
    #expect(result.leveled == 1 && result.changedCells == 4 && result.movedLitres == 3)
    #expect(result.spreadBeforeMM == 4 && result.spreadAfterMM == 0)
    #expect(try channel() == [46,46,46,46,56])
    #expect(try session.frame(x:33,z:32).colors[32*65+33] == overviewWater(46))
    #expect(try session.frame(x:33,z:32).leveling == result)
    #expect(try session.ledger() == ledger)
    let balanced = try session.saved()
    #expect(before != balanced && balanced[8] == 1 && before.count == balanced.count)
    #expect(try session.levelStillPools().changedCells == 0)
    #expect(try session.saved() == balanced)
    let args = ["simulate",source.path,"--ticks","100","--rain-mm","0","--dig","0,34,32,1"]
    let receipt = try Engine.run(args+["--level-pools","--save-session",file("After.terrainsession").path,
                                      "--out",file("Balanced.terrain").path])
    struct Receipt: Decodable {
        let simulation:WaterLedger
        let leveling:PoolLevelReport
    }
    let decoded = try JSONDecoder().decode(Receipt.self,from:Data(receipt.utf8))
    #expect(decoded.leveling == result && decoded.simulation == ledger)
    #expect(try Data(contentsOf:file("After.terrainsession")) == balanced)
    _ = try Engine.run(["water-check",file("Balanced.terrain").path])
    let plain = try Engine.run(args+["--save-session",file("Before.terrainsession").path])
    #expect(try JSONDecoder().decode(WaterLedger.self,from:Data(plain.utf8)) == ledger)
    #expect(try Data(contentsOf:file("Before.terrainsession")) == before)
    for _ in 0..<20 { try session.step() }
    #expect(try session.frame(x:32,z:32).leveling == nil)
    _ = try Engine.run(["simulate",source.path,"--ticks","120","--resume",file("After.terrainsession").path,
                        "--save-session",file("Resumed.terrainsession").path])
    #expect(try Data(contentsOf:file("Resumed.terrainsession")) == session.saved())
}

@Test func settlingMovesTheShorelineAndMatchesAResumedCLIExport() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    func file(_ name:String) -> URL { root.appendingPathComponent(name) }
    let source = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples/Water/StillPool.terrainproject")
    let project = try Project.read(Data(contentsOf:source))
    let session = try WaterSession(project:project,rainMM:0)
    #expect(try session.dig(x:34,z:32,centimetres:1) == 1)
    let before = try session.ledger()
    #expect(try session.frame(x:34,z:32).depthMM == 0)
    let result = try session.settleWater()
    #expect(result.cycleLimit == 64 && (1...result.cycleLimit).contains(result.cycles))
    #expect(result.edgeLitres > 0 && result.blockedEdges == 0)
    let after = try session.frame(x:34,z:32)
    #expect(after.depthMM == 56 && after.settling == result && after.leveling == nil)
    #expect(after.colors[32*65+34] == overviewWater(56))
    #expect(try session.ledger() == before && before.ticks == 0)
    let channel = try (30...34).map { try session.frame(x:$0,z:32).depthMM }
    #expect(channel == [46,46,46,46,56])
    let args = ["simulate",source.path,"--ticks","0","--rain-mm","0","--dig","0,34,32,1"]
    let destination = file("Settled.terrain")
    let save = file("Settled.terrainsession")
    for bad in [["--settle-water","--level-pools"],["--level-pools","--settle-water"],["--settle-water","--settle-water"]] {
        #expect(throws:StudioError.self) {
            try Engine.run(args+bad+["--out",destination.path,"--save-session",save.path])
        }
        #expect(!FileManager.default.fileExists(atPath:save.path) && !FileManager.default.fileExists(atPath:destination.path))
    }
    let output = try Engine.run(args+["--out",destination.path,"--save-session",save.path,"--settle-water"])
    struct Receipt: Decodable { let simulation:WaterLedger, settling:WaterSettlingReport }
    let receipt = try JSONDecoder().decode(Receipt.self,from:Data(output.utf8))
    #expect(receipt.simulation == before && receipt.settling == result)
    #expect(try Data(contentsOf:save) == session.saved())
    _ = try Engine.run(["water-check",destination.path])
    try session.export(to:file("Native.terrain"))
    try sameFiles(destination,file("Native.terrain"),"After settling")
    for _ in 0..<12 { try session.step() }
    #expect(try session.frame(x:34,z:32).settling == nil)
    _ = try Engine.run(["simulate",source.path,"--resume",save.path,"--ticks","12",
                        "--save-session",file("Resumed.terrainsession").path])
    #expect(try session.saved() == Data(contentsOf:file("Resumed.terrainsession")))
}

@Test func levelingRejectsSourcesWithoutChangingSavedWater() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    let p = try bowlSource()
    let project = root.appendingPathComponent("Source.terrainproject")
    let destination = root.appendingPathComponent("Rejected.terrain")
    try p.encoded().write(to:project)
    for uniform in [0,1] {
        let s = try WaterSession(project:p,rainMM:uniform)
        if uniform == 0 {
            var site = WaterCellRates(x:0,z:0)
            site.inflowMM = 1
            try s.setCellRates([site])
        }
        let before = try s.saved()
        #expect(throws:StudioError.self) { try s.levelStillPools() }
        #expect(throws:StudioError.self) { try s.settleWater() }
        #expect(try s.saved() == before)
    }
    for options in [["--rain-mm","1"],["--spring","4,4,1"],["--evaporate","3,4,1"],["--level-pools"]] {
        #expect(throws:StudioError.self) {
            try Engine.run(["simulate",project.path,"--ticks","1"]+options+["--out",destination.path,"--level-pools"])
        }
        #expect(!FileManager.default.fileExists(atPath:destination.path))
        #expect(throws:StudioError.self) {
            try Engine.run(["simulate",project.path,"--ticks","1"]+options+["--out",destination.path,"--settle-water"])
        }
        #expect(!FileManager.default.fileExists(atPath:destination.path))
    }
}

@Test func uneditedSessionMatchesExistingSolverAndStopsAtLimit() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    var p = try bowlSource()
    p.volume = nil
    p.scatterLayers = nil
    p["waterTicks"] = 120
    p["waterRain"] = 1
    let expected = try TransientWater(Landscape(p,size:65),project:p)
    let s = try WaterSession(project:p,rainMM:1)
    for _ in 0..<120 { try s.step() }
    #expect(throws:Error.self) { try s.step() }
    let target = root.appendingPathComponent("water.terrain")
    try s.export(to:target)
    #expect(try Data(contentsOf:target.appendingPathComponent("water_depth.u16")) == TerrainWriter.binary(expected.depth))
    #expect(try s.ledger().waterL == expected.total)
}

@Test func gridTransformRotatesProjectsAndRejectsUnknownVersions() throws {
    let plain = GridReference(eastingM:600_000,northingM:6_100_000,datumM:-120)
    let plainJSON = String(decoding:try JSONEncoder().encode(plain),as:UTF8.self)
    #expect(!plainJSON.contains("transform"))
    #expect(plain.coordinate(x:12,z:13,heightCM:65535) == SIMD3(600012,535.35,6099987))
    #expect(plain.place(x:0,z:0) == nil && plain.position(latitudeDeg:-33,longitudeDeg:151) == nil)
    let turned = GridReference(eastingM:334_000,northingM:6_252_000,datumM:-120,
        transform:GridTransform(rotationDeg:30,utmZone:56,southern:true))
    try turned.validate()
    #expect(try JSONDecoder().decode(GridReference.self,from:JSONEncoder().encode(turned)) == turned)
    // Grid north bears 30° east of projected north, so +X runs east-south-east.
    let p = turned.coordinate(x:100,z:40,heightCM:1500)
    let c = cos(Double.pi/6), s = sin(Double.pi/6)
    #expect(abs(p.x-(334_000+100*c-40*s)) < 1e-9 && abs(p.z-(6_252_000-100*s-40*c)) < 1e-9 && p.y == -105)
    let back = turned.position(eastingM:p.x,northingM:p.z)
    #expect(abs(back.x-100) < 1e-8 && abs(back.y-40) < 1e-8)
    #expect(turned.cell(eastingM:p.x+0.3,northingM:p.z,side:257).map { [$0.x,$0.z] } == [100,40])
    #expect(turned.cell(eastingM:334_000-2,northingM:6_252_000,side:257) == nil)
    #expect(turned.cell(eastingM:.nan,northingM:6_252_000,side:257) == nil)
    let place = try #require(turned.place(x:100,z:40))
    #expect((-34.0)...(-33.5) ~= place.latitudeDeg && 151.0...151.5 ~= place.longitudeDeg)
    #expect(0.9996...1.0 ~= place.scale && 0.9...1.1 ~= place.convergenceDeg)
    let again = try #require(turned.position(latitudeDeg:place.latitudeDeg,longitudeDeg:place.longitudeDeg))
    #expect(abs(again.x-100) < 1e-3 && abs(again.y-40) < 1e-3)
    #expect(turned.position(latitudeDeg:-33.8,longitudeDeg:170) == nil)
    var bad = turned
    bad.transform?.version = 2
    #expect(throws:Error.self) { try bad.validate() }
    for transform in [GridTransform(rotationDeg:360),GridTransform(rotationDeg:.nan),GridTransform(utmZone:0),
                      GridTransform(utmZone:61),GridTransform(southern:true)] {
        #expect(throws:Error.self) { try GridReference(transform:transform).validate() }
    }
    #expect(throws:Error.self) {
        try JSONDecoder().decode(GridReference.self,from:Data(#"{"eastingM":0,"northingM":0,"datumM":0,"transform":{"rotationDeg":5}}"#.utf8))
    }
    var project = try bowlSource()
    project.gridReference = bad
    #expect(throws:Error.self) { try project.encoded() }
}

@Test func locateAndProjectedDigsFollowTheSavedTransform() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    func path(_ name: String) -> String { root.appendingPathComponent(name).path }
    var samples = [UInt16](repeating:2000,count:65*65)
    samples[20*65+20] = 1800
    try TerrainWriter.binary(samples).write(to:URL(fileURLWithPath:path("bowl.u16")))
    let origin = ["--origin-m","334000,6252000,-120"]
    for extra in [["--rotation-deg","30"],["--utm-zone","56S"],["--out",path("x.terrainproject"),"--utm-zone","0N"],
                  ["--out",path("x.terrainproject"),"--utm-zone","56"],["--out",path("x.terrainproject"),"--rotation-deg","360"]] {
        let args = ["import-height",path("bowl.u16")]+(extra.first == "--out" ? origin+extra : extra+["--out",path("x.terrainproject")])
        #expect(throws:Error.self) { try Engine.run(args) }
    }
    #expect(!FileManager.default.fileExists(atPath:path("x.terrainproject")))
    _ = try Engine.run(["import-height",path("bowl.u16")]+origin+["--out",path("north.terrainproject")])
    let frame = ["--rotation-deg","30","--utm-zone","56S"]+origin
    _ = try Engine.run(["import-height",path("bowl.u16")]+frame+["--out",path("turned.terrainproject")])
    let north = try Project.read(Data(contentsOf:URL(fileURLWithPath:path("north.terrainproject"))))
    let turned = try Project.read(Data(contentsOf:URL(fileURLWithPath:path("turned.terrainproject"))))
    #expect(north.gridReference == GridReference(eastingM:334_000,northingM:6_252_000,datumM:-120))
    #expect(turned.gridReference?.transform == GridTransform(rotationDeg:30,utmZone:56,southern:true))
    func locate(_ file: String,_ option: String,_ value: String) throws -> [String:Any] {
        let text = try Engine.run(["locate",path(file),option,value])
        return try #require(JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any])
    }
    let cell = try locate("turned.terrainproject","--cell","20,20")
    #expect(cell["elevationM"] as? Double == -102 && cell["cellX"] as? Int == 20 && cell["inside"] as? Bool == true)
    let e = try #require(cell["eastingM"] as? Double), n = try #require(cell["northingM"] as? Double)
    let lat = try #require(cell["latitudeDeg"] as? Double), lon = try #require(cell["longitudeDeg"] as? Double)
    let bearing = try #require(cell["gridNorthBearingDeg"] as? Double)
    #expect(abs(bearing-30-(cell["convergenceDeg"] as? Double ?? 0)) < 1e-12 && bearing > 30.9 && bearing < 31.1)
    let metres = try locate("turned.terrainproject","--projected","\(e),\(n)")
    #expect(metres["cellX"] as? Int == 20 && metres["cellZ"] as? Int == 20)
    let degrees = try locate("turned.terrainproject","--geodetic","\(lat),\(lon)")
    #expect(degrees["cellX"] as? Int == 20 && degrees["cellZ"] as? Int == 20)
    #expect(abs((degrees["eastingM"] as? Double ?? 0)-e) < 1e-3 && abs((degrees["northingM"] as? Double ?? 0)-n) < 1e-3)
    let outside = try locate("turned.terrainproject","--projected","\(e-500),\(n)")
    #expect(outside["inside"] as? Bool == false && outside["cellX"] == nil && outside["elevationM"] == nil)
    let plain = try locate("north.terrainproject","--cell","20,20")
    #expect(plain["eastingM"] as? Double == 334_020 && plain["northingM"] as? Double == 6_251_980 && plain["latitudeDeg"] == nil)
    #expect(throws:Error.self) { try Engine.run(["locate",path("north.terrainproject"),"--geodetic","-33.8,151.2"]) }
    #expect(throws:Error.self) { try Engine.run(["locate",path("turned.terrainproject"),"--geodetic","-33.8,170"]) }
    #expect(throws:Error.self) { try Engine.run(["locate",path("turned.terrainproject"),"--cell","2.5,3"]) }
    #expect(throws:Error.self) { try Engine.run(["locate",path("turned.terrainproject"),"--projected","nan,3"]) }
    // A cut addressed in projected metres lands on the same sample as its grid address.
    let base = ["simulate",path("turned.terrainproject"),"--ticks","3","--rain-mm","1"]
    _ = try Engine.run(base+["--dig","1,20,20,30","--dig","2,21,20,5","--out",path("cells.terrain")])
    let next = try locate("turned.terrainproject","--cell","21,20")
    _ = try Engine.run(base+["--dig-at","1,\(e+0.2),\(n-0.2),30",
        "--dig-at","2,\(try #require(next["eastingM"] as? Double)),\(try #require(next["northingM"] as? Double)),5",
        "--out",path("metres.terrain")])
    let fm = FileManager.default
    let files = try fm.subpathsOfDirectory(atPath:path("cells.terrain")).sorted()
    #expect(try files == fm.subpathsOfDirectory(atPath:path("metres.terrain")).sorted() && files.contains("manifest.json"))
    for item in files {
        #expect(try Data(contentsOf:URL(fileURLWithPath:path("cells.terrain/"+item)))
            == Data(contentsOf:URL(fileURLWithPath:path("metres.terrain/"+item))),"Projected dig differs for \(item)")
    }
    let bundle = try locate("cells.terrain","--projected","\(e),\(n)")
    #expect(bundle["cellX"] as? Int == 20 && bundle["elevationM"] as? Double == -102.3)
    _ = try Engine.run(["water-check",path("cells.terrain")])
    for rejected in [["--dig-at","1,\(e-500),\(n),5"],["--dig-at","2,\(e),\(n),5","--dig","1,3,3,5"],["--dig-at","1,\(e),nan,5"]] {
        #expect(throws:Error.self) { try Engine.run(base+rejected+["--out",path("no.terrain")]) }
    }
    try Engine.export(Project(),to:URL(fileURLWithPath:path("flat.terrain")))
    #expect(throws:Error.self) { try Engine.run(["locate",path("flat.terrain"),"--cell","1,1"]) }
    var procedural = Project()
    procedural["power"] = 6
    try procedural.encoded().write(to:URL(fileURLWithPath:path("procedural.terrainproject")))
    #expect(throws:Error.self) {
        try Engine.run(["simulate",path("procedural.terrainproject"),"--ticks","1","--dig-at","0,10,10,5","--out",path("no.terrain")])
    }
    #expect(!fm.fileExists(atPath:path("no.terrain")))
    let metadata = URL(fileURLWithPath:path("cells.terrain/manifest.json"))
    var manifest = try #require(JSONSerialization.jsonObject(with:Data(contentsOf:metadata)) as? [String:Any])
    var reference = try #require(manifest["gridReference"] as? [String:Any])
    #expect((reference["transform"] as? [String:Any])?["utmZone"] as? Int == 56)
    reference["transform"] = ["version":2,"rotationDeg":30]
    manifest["gridReference"] = reference
    try TerrainWriter.json(manifest,to:metadata)
    #expect(throws:Error.self) { try Engine.run(["water-check",path("cells.terrain")]) }
    #expect(throws:Error.self) { try Engine.run(["locate",path("cells.terrain"),"--cell","1,1"]) }
}

private func sameFiles(_ a: URL,_ b: URL,_ label: String) throws {
    let fm = FileManager.default
    let names = try fm.subpathsOfDirectory(atPath:a.path).sorted()
    #expect(try names == fm.subpathsOfDirectory(atPath:b.path).sorted() && names.contains("water_depth.u16"))
    for item in names {
        let left = a.appendingPathComponent(item), right = b.appendingPathComponent(item)
        guard try left.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { continue }
        #expect(try Data(contentsOf:left) == Data(contentsOf:right),"\(label) differs for \(item)")
    }
}

@Test func resumedSessionsReproduceTheUninterruptedRunByteForByte() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    let p = try bowlSource()
    try p.encoded().write(to:url("source.terrainproject"))
    let map = try Landscape(p,size:65)
    var zero = p
    zero["waterTicks"] = 0
    let scatter = try Scatter.generate(map,water:TransientWater(map,project:zero),layers:p.activeScatter)
    let plant = try #require(scatter.first?.points.first { $0.cell%65 < 30 && $0.cell/65 > 25 })
    // Cuts drain the bowl, displace one plant and reopen the first cell after water has returned.
    let digs = [(0,20,20,10),(3,plant.cell%65,plant.cell/65,16),(3,21,20,40),(7,20,20,25),(10,22,21,300)]
    func arguments(_ range: ClosedRange<Int>) -> [String] {
        digs.filter { range.contains($0.0) }.flatMap { ["--dig","\($0.0),\($0.1),\($0.2),\($0.3)"] }
    }
    let base = ["simulate",url("source.terrainproject").path]
    let report = try Engine.run(base+["--ticks","12","--rain-mm","1"]+arguments(0...12)+["--out",url("whole.terrain").path,
        "--save-session",url("whole.terrainsession").path])
    let whole = try JSONDecoder().decode(WaterLedger.self,from:Data(report.utf8))
    #expect(whole.digs == 5 && whole.displacedInstances >= 1 && whole.ticks == 12)
    for split in [0,1,3,6,7,10,12] {
        let saved = url("at\(split).terrainsession"), out = url("at\(split).terrain")
        _ = try Engine.run(base+["--ticks","\(split)","--rain-mm","1"]+arguments(0...split)+["--save-session",saved.path])
        let later = split < 12 ? arguments(split+1...12) : []
        let outputs = ["--out",out.path,"--save-session",url("end\(split).terrainsession").path]
        let resumed = try Engine.run(base+["--ticks","12","--resume",saved.path]+later+outputs)
        #expect(try JSONDecoder().decode(WaterLedger.self,from:Data(resumed.utf8)) == whole)
        try sameFiles(url("whole.terrain"),out,"Resume at tick \(split)")
        #expect(try Data(contentsOf:url("end\(split).terrainsession")) == Data(contentsOf:url("whole.terrainsession")))
    }
    // Three segments, with the cuts of a shared tick divided between two commands.
    _ = try Engine.run(base+["--ticks","3","--rain-mm","1","--dig","0,20,20,10",
        "--dig","3,\(plant.cell%65),\(plant.cell/65),16","--save-session",url("a.terrainsession").path])
    _ = try Engine.run(base+["--ticks","8","--rain-mm","1","--resume",url("a.terrainsession").path,
        "--dig","3,21,20,40","--dig","7,20,20,25","--save-session",url("b.terrainsession").path])
    _ = try Engine.run(base+["--ticks","12","--resume",url("b.terrainsession").path,"--dig","10,22,21,300","--out",url("c.terrain").path])
    try sameFiles(url("whole.terrain"),url("c.terrain"),"Three segments")
    for check in ["water-check","scatter-check","volume-check"] { _ = try Engine.run([check,url("c.terrain").path]) }
    // The in-memory API continues the same way and a resumed session saves the same record.
    let s = try WaterSession(project:p,rainMM:1)
    try s.dig(x:20,z:20,centimetres:10)
    for _ in 0..<3 { try s.step() }
    try s.dig(x:plant.cell%65,z:plant.cell/65,centimetres:16)
    let record = try s.saved()
    #expect(try record == Data(contentsOf:url("a.terrainsession")))
    var renamed = p
    renamed.name = "Renamed"
    renamed.values["overlay.flow"] = 1
    renamed["waterTicks"] = 40
    let t = try WaterSession(project:renamed,resuming:record)
    #expect(try t.ledger() == s.ledger() && t.saved() == record && t.soil == s.soil && t.sediment == s.sediment)
    #expect(try t.frame(x:20,z:20).depthMM == s.frame(x:20,z:20).depthMM)
    for session in [s,t] {
        try session.dig(x:21,z:20,centimetres:40)
        for _ in 0..<4 { try session.step() }
    }
    try s.dig(x:20,z:20,centimetres:25)
    try t.dig(x:20,z:20,centimetres:25)
    try s.step()
    try t.step()
    #expect(try t.saved() == s.saved() && t.saved() == Data(contentsOf:url("b.terrainsession")))
}

@Test func damagedOrForeignSessionsAreRejected() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    let p = try bowlSource()
    try p.encoded().write(to:url("source.terrainproject"))
    let s = try WaterSession(project:p,rainMM:2)
    try s.dig(x:20,z:20,centimetres:30)
    for _ in 0..<118 { try s.step() }
    let good = try s.saved()
    try good.write(to:url("good.terrainsession"))
    #expect(good.count == 80+64+65*65*28+4+4)
    func resealed(_ edit: (inout Data) -> Void) -> Data {
        var data = good
        edit(&data)
        func store(_ value: UInt32,at offset: Int) { for i in 0..<4 { data[offset+i] = UInt8(truncatingIfNeeded:value >> UInt32(8*i)) } }
        store(TransientWater.checksum(data.subdata(in:80..<data.count-8)),at:data.count-8)
        store(TransientWater.checksum(data.subdata(in:0..<data.count-4)),at:data.count-4)
        return data
    }
    #expect(try WaterSession(project:p,resuming:resealed { _ in }).saved() == good)
    let ground = 80+64, depth = ground+2*65*65, rates = depth+2*65*65+16*65*65
    var damaged: [Data] = [Data(),good.dropLast(1),good+Data([0]),Data(good.dropFirst(1))]
    for offset in [0,9,13,17,21,29,33,41,50,81,ground+2*(20*65+20),depth+7,rates+3,good.count-1] {
        var flipped = good
        flipped[offset] ^= 1
        damaged.append(flipped)
    }
    damaged.append(resealed { $0[8] = 2 })                              // newer file version
    damaged.append(resealed { $0[12] = 129 })                           // another grid side
    damaged.append(resealed { $0[16] = 3 })                             // rain differs from the stored rates
    damaged.append(resealed { $0[16] = 11 })
    damaged.append(resealed { $0[20] = 0 })                             // fewer digs than cut cells
    damaged.append(resealed { $0[20] = 31 })                            // more digs than centimetres removed
    damaged.append(resealed { $0[21] = 3 })                             // more than 512 digs
    damaged.append(resealed { $0[24] ^= 1 })                            // scatter count
    damaged.append(resealed { $0[28] ^= 1 })                            // displaced count
    damaged.append(resealed { $0[32] ^= 1 })                            // initial water
    damaged.append(resealed { $0[40] ^= 1 })                            // excavated volume
    damaged.append(resealed { $0[48] ^= 1 })                            // project fingerprint
    damaged.append(resealed { $0[ground+2*(8*65+8)] -= 1 })             // cut inside a protected cell
    damaged.append(resealed { $0[ground+2*(45*65+45)] -= 1 })           // cut inside a cave footprint
    damaged.append(resealed { $0[ground+2*(30*65+30)] += 1 })           // ground above its source
    damaged.append(resealed { $0[depth+2*(30*65+30)] += 1 })            // water that breaks the balance
    damaged.append(resealed { $0[rates+8*(30*65+30)+2] = 1 })           // a spring the session never sets
    damaged.append(resealed { $0[80+32] = 121 })                        // beyond the tick limit
    for (index,data) in damaged.enumerated() {
        #expect(throws:Error.self,"Accepted damaged session \(index)") { try WaterSession(project:p,resuming:data) }
    }
    var other = p
    other.brushes = nil
    #expect(throws:Error.self) { try WaterSession(project:other,resuming:good) }
    other = p
    other.gridReference?.transform = GridTransform(rotationDeg:1)
    #expect(throws:Error.self) { try WaterSession(project:other,resuming:good) }
    let base = ["simulate",url("source.terrainproject").path]
    let resume = ["--resume",url("good.terrainsession").path]
    let out = ["--out",url("out.terrain").path]
    for arguments in [["--ticks","117"]+resume+out,["--ticks","120","--rain-mm","1"]+resume+out,
                      ["--ticks","120"]+resume+["--dig","117,21,20,5"]+out,["--ticks","120"]+resume,
                      ["--ticks","120","--resume",url("source.terrainproject").path]+out,
                      ["--ticks","120"]+resume+resume+out,["--ticks","120"]+resume+["--save-session",url("x.session").path],
                      ["--ticks","120"]+resume+["--save-session",url("good.terrainsession").path]+out,
                      ["--ticks","121"]+resume+out] {
        #expect(throws:Error.self) { try Engine.run(base+arguments) }
        #expect(!FileManager.default.fileExists(atPath:url("out.terrain").path))
    }
    let last = try Engine.run(base+["--ticks","120","--rain-mm","2"]+resume+["--dig","118,21,20,5"]+out)
    let ledger = try JSONDecoder().decode(WaterLedger.self,from:Data(last.utf8))
    #expect(ledger.ticks == 120 && ledger.digs == 2 && ledger.suppliedWaterL == 65*65*2*120)
    let t = try WaterSession(project:p,resuming:good)
    try t.step()
    try t.step()
    #expect(throws:Error.self) { try t.step() }
}

@Test func localWaterRatesMatchTheCLIAndResumeWithDigsScatterAndCaves() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    func file(_ name: String) -> URL { root.appendingPathComponent(name) }
    let p = try bowlSource()
    try p.encoded().write(to: file("Bowl.terrainproject"))
    var spring = WaterCellRates(x: 20, z: 20)
    spring.springMM = 70
    spring.evaporationMM = 4
    spring.rainMM = 0
    var edge = WaterCellRates(x: 0, z: 18)
    edge.inflowMM = 37
    let s = try WaterSession(project: p, rainMM: 2)
    try s.setCellRates([spring, edge])
    #expect(s.cellRates == [edge, spring])
    let start = try s.saved()
    #expect(start[8] == 2)
    #expect(try WaterSession(project: p, resuming: start).saved() == start)
    let initial = try s.ledger().initialWaterL
    for tick in 1...24 {
        try s.step()
        if tick == 5 { try s.dig(x: 20, z: 20, centimetres: 15) }
        let l = try s.ledger()
        #expect(l.suppliedWaterL == UInt64(tick * (65 * 65 * 2 - 2 + 70 + 37)))
        #expect(l.evaporatedWaterL == UInt64(tick * 4))
        #expect(l.waterL + l.drainedWaterL + l.evaporatedWaterL == initial + l.suppliedWaterL)
    }
    let expected = try s.ledger()
    #expect(expected.drainedWaterL > 0 && expected.excavatedL == 150)
    #expect(throws: StudioError.self) { try s.setCellRates([]) }
    try s.export(to: file("Direct.terrain"))
    let base = ["simulate",file("Bowl.terrainproject").path]
    _ = try Engine.run(base + ["--ticks","12","--rain-mm","2","--inflow","0,18,37","--evaporate","20,20,4",
                               "--spring","20,20,70","--rain-at","20,20,0","--dig","5,20,20,15",
                               "--save-session",file("Half.terrainsession").path])
    let resumed = base + ["--ticks","24","--resume",file("Half.terrainsession").path]
    let line = try Engine.run(resumed + ["--out",file("Resumed.terrain").path,
                                         "--save-session",file("End.terrainsession").path])
    #expect(try JSONDecoder().decode(WaterLedger.self,from:Data(line.utf8)) == expected)
    #expect(try Data(contentsOf:file("End.terrainsession")) == s.saved())
    try sameFiles(file("Direct.terrain"), file("Resumed.terrain"), "Water rates")
    for check in ["water-check","scatter-check","volume-check"] {
        _ = try Engine.run([check,file("Resumed.terrain").path])
    }
    #expect(throws: Error.self) {
        try Engine.run(resumed + ["--spring","0,0,1","--out",file("Changed.terrain").path])
    }
    print("Water rates · 24 ticks · supplied \(expected.suppliedWaterL) L · evaporated \(expected.evaporatedWaterL) L · drained \(expected.drainedWaterL) L · remaining \(expected.waterL) L")
}

@Test func localWaterRatesKeepLegacyBytesAndRejectInvalidEdits() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    var p = try bowlSource()
    p.volume = nil
    p.scatterLayers = nil
    let session = try WaterSession(project: p, rainMM: 0)
    let uniform = try session.saved()
    #expect(uniform[8] == 1)
    let legacy = try JSONEncoder().encode(session.ledger())
    #expect(!String(decoding: legacy,as: UTF8.self).contains("cellRates"))
    var edge = WaterCellRates(x: 0, z: 64)
    edge.inflowMM = 14
    try session.setCellRates([edge])
    let water = try session.saved()
    var bad = WaterCellRates(x: 9,z: 1)
    bad.inflowMM = 2
    #expect(throws: StudioError.self) { try session.setCellRates([edge,bad]) }
    #expect(throws: StudioError.self) { try session.setCellRates([edge,edge]) }
    #expect(try session.saved() == water)
    try session.setCellRates([])
    #expect(try session.saved() == uniform)

    let source = root.appendingPathComponent("Map.terrainproject")
    try p.encoded().write(to: source)
    let output = root.appendingPathComponent("Test.terrain")
    for invalid in [["--inflow","8,8,12"], ["--spring","65,0,10"], ["--rain-at","0,0,11"],
                    ["--evaporate","20,20,-1"], ["--spring","1,1,65536"], ["--spring","1,1,3","--spring","1,1,2"],
                    ["--inflow","0,,2"], ["--spring","\(Int.max),0,1"]] {
        #expect(throws: Error.self) {
            try Engine.run(["simulate",source.path,"--ticks","1"] + invalid + ["--out",output.path])
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    var rate = WaterCellRates(x: 20,z: 20)
    rate.springMM = 65535
    try session.setCellRates([rate])
    let before = try session.saved()
    #expect(throws: StudioError.self) { try session.step() }
    #expect(try session.saved() == before)
    rate.springMM = 0
    rate.evaporationMM = 65535
    try session.setCellRates([rate])
    try session.step()
    let ledger = try session.ledger()
    #expect(ledger.evaporatedWaterL > 0 && ledger.evaporatedWaterL < 65535)
    #expect(ledger.waterL + ledger.evaporatedWaterL == ledger.initialWaterL)
    #expect(try session.frame(x: 20,z: 20).depthMM == 0)
}

@Test func localWaterRatesRejectInconsistentSnapshotsAndSessions() throws {
    let root = try freshSimulationFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let p = try bowlSource()
    let water = try WaterSession(project: p, rainMM: 1)
    var spring = WaterCellRates(x: 20, z: 20)
    spring.springMM = 31
    spring.evaporationMM = 8
    try water.setCellRates([spring])
    try water.step()
    let output = root.appendingPathComponent("Field.terrain")
    try water.export(to: output)
    let url = output.appendingPathComponent("manifest.json")
    var metadata = try #require(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
    let original = try #require(metadata["simulation"] as? [String:Any])
    let sites = try #require(original["cellRates"] as? [[String:Any]])
    for field in ["springMM","evaporationMM","inflowMM","x","rainMM"] {
        var modified = original, rates = sites
        rates[0][field] = Int.max
        modified["cellRates"] = rates
        metadata["simulation"] = modified
        try TerrainWriter.json(metadata,to:url)
        #expect(throws: Error.self) { try Engine.run(["water-check",output.path]) }
    }
    var changed = original
    changed["evaporatedWaterL"] = UInt64.max
    metadata["simulation"] = changed
    try TerrainWriter.json(metadata,to:url)
    #expect(throws: Error.self) { try Engine.run(["water-check",output.path]) }

    let record = try water.saved()
    func resealed(_ offset: Int, _ value: UInt8) -> Data {
        var bytes = record
        bytes[offset] = value
        func crc(_ range: Range<Int>) {
            let value = TransientWater.checksum(bytes.subdata(in:range))
            for i in 0..<4 { bytes[range.upperBound+i] = UInt8(truncatingIfNeeded:value >> UInt32(i*8)) }
        }
        crc(80..<bytes.count-8)
        crc(0..<bytes.count-4)
        return bytes
    }
    let rates = 80+64+65*65*20
    let site = rates+8*(20*65+20)
    for bad in [resealed(8,1),resealed(site+2,30),resealed(site+4,0),resealed(site+6,5),
                resealed(site,11),resealed(80+16,1),resealed(80+48,255)] {
        #expect(throws: Error.self) { try WaterSession(project:p,resuming:bad) }
    }
}
