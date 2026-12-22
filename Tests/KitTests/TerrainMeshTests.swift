import Foundation
import Testing
@testable import StudioKit

/// A small reader for the two files the exporter writes.
private struct Scene {
    var positions = [Float](), indices = [UInt32]()

    init(gltf: Data) throws {
        let object = try #require(try JSONSerialization.jsonObject(with:gltf) as? [String:Any])
        let uri = try #require((object["buffers"] as? [[String:Any]])?.first?["uri"] as? String)
        try self.init(object,buffer:#require(Data(base64Encoded:String(uri.drop { $0 != "," }.dropFirst()))))
    }

    init(glb: Data) throws {
        func word(_ i: Int) -> Int { (0..<4).reduce(0) { $0 | Int(glb[i + $1]) << (8 * $1) } }
        #expect(word(0) == 0x46546C67 && word(4) == 2 && word(8) == glb.count && glb.count % 4 == 0)
        let length = word(12), next = 20 + length
        #expect(length % 4 == 0 && word(16) == 0x4E4F534A && word(next + 4) == 0x004E4942 && next + 8 + word(next) == glb.count)
        let object = try #require(try JSONSerialization.jsonObject(with:glb.subdata(in:20..<next)) as? [String:Any])
        #expect((object["buffers"] as? [[String:Any]])?.first?["uri"] == nil)
        try self.init(object,buffer:glb.subdata(in:(next + 8)..<glb.count))
    }

    private init(_ object: [String:Any], buffer: Data) throws {
        let accessors = try #require(object["accessors"] as? [[String:Any]]), views = try #require(object["bufferViews"] as? [[String:Any]])
        func bytes(_ k: Int) throws -> [UInt8] {
            let start = views[k]["byteOffset"] as? Int ?? 0
            return [UInt8](buffer.subdata(in:start..<(start + (try #require(views[k]["byteLength"] as? Int)))))
        }
        let raw = try bytes(0), corners = try bytes(1), wide = accessors[1]["componentType"] as? Int == 5125
        func word(_ b: [UInt8], _ i: Int, _ size: Int) -> UInt32 { (0..<size).reduce(0) { $0 | UInt32(b[i + $1]) << (8 * $1) } }
        positions = stride(from:0,to:raw.count,by:4).map { Float(bitPattern:word(raw,$0,4)) }
        indices = stride(from:0,to:corners.count,by:wide ? 4 : 2).map { word(corners,$0,wide ? 4 : 2) }
        #expect(positions.count == 3 * (accessors[0]["count"] as? Int ?? 0) && indices.count == accessors[1]["count"] as? Int)
    }
}

@Test(arguments:[65,129,257]) func meshVerticesMatchTheHeightFile(side: Int) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    try Engine.export(Project(),to:folder,mesh:TerrainMesh(side:side,binary:true))
    let raster = [UInt8](try Data(contentsOf:folder.appendingPathComponent("height.u16"))), n = 257, step = (n - 1) / (side - 1)
    let manifest = try #require(try JSONSerialization.jsonObject(with:Data(contentsOf:folder.appendingPathComponent("manifest.json"))) as? [String:Any])
    #expect(manifest["meshStep"] as? Int == step && manifest["meshBinary"] as? String == "scene.glb")
    let scene = try Scene(gltf:Data(contentsOf:folder.appendingPathComponent("scene.gltf")))
    let binary = try Scene(glb:Data(contentsOf:folder.appendingPathComponent("scene.glb")))
    #expect(scene.positions == binary.positions && scene.indices == binary.indices)
    #expect(scene.positions.count == side * side * 3 && scene.indices.count == (side - 1) * (side - 1) * 6)
    #expect(scene.indices.max() == UInt32(side * side - 1))
    for z in 0..<side {
        for x in 0..<side {
            let v = (z * side + x) * 3, i = (z * n + x) * step * 2
            let metres = Float(Int(raster[i]) | Int(raster[i + 1]) << 8) / 100
            #expect(scene.positions[v] == Float(x * step) && scene.positions[v + 1] == metres && scene.positions[v + 2] == Float(z * step))
        }
    }
}

@Test func meshDensityHasLimitsAndTheDefaultHasNoBinaryFile() throws {
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:work,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:work) }
    let folder = work.appendingPathComponent("Ground.terrain")
    #expect(throws:StudioError.self) { try Engine.export(Project(),to:folder,mesh:TerrainMesh(side:513)) }
    #expect(throws:StudioError.self) { try Engine.export(Project(),to:folder,mesh:TerrainMesh(side:100)) }
    try Engine.export(Project(),to:folder,mesh:TerrainMesh(binary:true))
    // An earlier scene.glb belongs to the export, so a new one without it leaves no stale mesh behind.
    try Engine.export(Project(),to:folder,replacing:true)
    #expect(!FileManager.default.fileExists(atPath:folder.appendingPathComponent("scene.glb").path))
    let manifest = try #require(try JSONSerialization.jsonObject(with:Data(contentsOf:folder.appendingPathComponent("manifest.json"))) as? [String:Any])
    #expect(manifest["meshStep"] as? Int == 4 && manifest["meshBinary"] == nil)
}
