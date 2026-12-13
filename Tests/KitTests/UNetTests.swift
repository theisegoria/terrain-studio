import Foundation
import Metal
import Testing
@testable import StudioKit

@Test func overlapFeatherSumsToUnity() {
    for size in [65,129,256,257,481,513,1025,2049] {
        var weights = [Float](repeating:0,count:size)
        for x in TerrainUNet.starts(size) {
            for i in 0..<min(size - x,TerrainUNet.tile) {
                weights[x+i] += TerrainUNet.feather(i,origin:x,n:size)
            }
        }
        #expect(weights.allSatisfy { abs($0 - 1) < 0.00001 })
    }
}

@Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires Metal for native U-Net training"))
func unetTrainsAndRunsAcrossOverlaps() throws {
    let model = try TerrainUNet.train(steps:16)
    #expect((1_000_000...2_000_000).contains(model.parameters))
    #expect(model.losses.count == 16)
    #expect(model.losses.allSatisfy { $0.isFinite })
    #expect(model.losses.prefix(8).reduce(0,+) > model.losses.suffix(8).reduce(0,+))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:file) }
    try JSONEncoder().encode(model).write(to:file)
    let restored = try TerrainUNet.load(file.path)
    #expect(restored.kernels == model.kernels)
    var p = Project()
    p["plateau"] = 0.08
    let terrain = try Landscape(p,size:257,model:restored)
    #expect(terrain.height.count == 257 * 257)
    #expect(terrain.height != terrain.original)
    #expect(terrain.height.indices.allSatisfy { !terrain.protected[$0] || terrain.height[$0] == terrain.original[$0] })
    let reference = try Landscape(p,size:257)
    #expect(terrain.original == reference.original)
    #expect(terrain.height != reference.height)
    p["iterations"] = 0
    let unchanged = try restored.predict(terrain.original,n:257,project:p,mask:terrain.protected)
    #expect(unchanged == terrain.original)
}
