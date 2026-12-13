import Foundation
import Testing
@testable import StudioKit

@Test func waterConservationAcrossAuthoringAndExport() throws {
    var p = Project()
    p["power"] = 6
    p["waterEnabled"] = 1
    p["waterTicks"] = 12
    p["waterRain"] = 1
    let map = try Landscape(p, size: 65)
    let simulation = try TransientWater(map, project: p)
    #expect(simulation.added == 65*65*12)
    #expect(simulation.total == simulation.initial + simulation.added)
    #expect(simulation.depth == (try TransientWater(map, project: p)).depth)
    #expect(!Engine.supportsNeuralPreview(p))
    let preview = try Engine.preview(p, mode: 0, time: 0)
    #expect(preview.metrics.last?.1 == "\(simulation.total) L")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("water.terrain")
    try Engine.export(p, to: folder)
    let depth = folder.appendingPathComponent("water_depth.u16")
    let raster = try Data(contentsOf: depth)
    #expect(raster == TerrainWriter.binary(simulation.depth))
    #expect(try Engine.run(["water-check", folder.path]).contains("12 ticks"))
    var bad = raster
    bad[0] ^= 1
    try bad.write(to: depth)
    #expect(throws: StudioError.self) { try TransientWater.verify(folder) }
    try bad.dropLast().write(to: depth)
    #expect(throws: StudioError.self) { try TransientWater.verify(folder) }
}

@Test func legacyAndOptInBundlesRemainCompatible() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let plain = root.appendingPathComponent("dry.terrain")
    let wet = root.appendingPathComponent("wet.terrain")
    let project = root.appendingPathComponent("demo.terrainproject")
    var p = Project()
    p["power"] = 6
    try Engine.export(p, to: plain)
    try p.encoded().write(to: project)
    _ = try Engine.run(["water", project.path, "--ticks", "4", "--out", wet.path])
    let files = try FileManager.default.contentsOfDirectory(atPath: plain.path)
    #expect(!files.contains("water_depth.u16"))
    for file in files where file != "manifest.json" {
        let first = try Data(contentsOf: plain.appendingPathComponent(file))
        let second = try Data(contentsOf: wet.appendingPathComponent(file))
        #expect(first == second)
    }
    let manifest = try Data(contentsOf: plain.appendingPathComponent("manifest.json"))
    #expect(!String(decoding: manifest, as: UTF8.self).contains("versionMinor"))
    #expect(throws: StudioError.self) { try TransientWater.verify(plain) }
    #expect(throws: StudioError.self) {
        try Engine.run(["water", project.path, "--ticks", "-1", "--out", wet.path])
    }
}

@Test func waterSeedRejectsDeepLakesAndUsesStandardCRC() throws {
    var ground = [UInt16](repeating: 65535, count: 9)
    ground[4] = 0
    let flow = Drainage(ground, size: 3)
    #expect(throws: StudioError.self) { try TransientWater.seed(ground: ground, drainage: flow, threshold: 3) }
    #expect(TransientWater.checksum(Data("123456789".utf8)) == 0xcbf43926)
}
