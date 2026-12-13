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
