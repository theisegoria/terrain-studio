import CryptoKit
import Foundation
import Testing
@testable import StudioKit

@Suite struct LandformTests {
    @Test func legacyValleyStillReplaysThePublishedSample() throws {
        let p = Project()
        let map = try Landscape(p,size:257)
        let hash = map.height.withUnsafeBytes { SHA256.hash(data:Data($0)) }
        // Changed once, when drainage began to compare exact slopes (365b051). See docs/Engine.md.
        #expect(hash.map { String(format:"%02x",$0) }.joined() ==
                "ce075eab24a51f4847939665df759be144f1a01c74dff6315cc23c4fe9168400")
        let json = String(decoding: try p.encoded(),as:UTF8.self)
        #expect(!json.contains("landform") && !json.contains("featureScale") && !json.contains("warp"))
        #expect(Engine.supportsNeuralPreview(p))
    }

    @Test func seededShapesRemainDistinctAndUseSharedSampleCoordinates() throws {
        var p = Project()
        p["iterations"] = 0
        for seed in [0,19,999] {
            p["seed"] = Double(seed)
            var variants = Set<[UInt16]>()
            for shape in Landform.allCases {
                p.sourceLandform = shape
                let map = try Landscape(p,size:65)
                #expect(variants.insert(map.height).inserted)
                let large = try Landscape(p,size:129)
                var shared = [UInt16]()
                for z in 0..<65 {
                    for x in 0..<65 { shared.append(large.height[z * 258 + x * 2]) }
                }
                #expect(shared == map.height)
                #expect(Engine.supportsNeuralPreview(p) == (shape == .valley))
                let restored = try Project.read(p.encoded())
                #expect(restored == p)
                let repeated = try Landscape(restored,size:65)
                #expect(repeated.height == map.height)
                p["seed"] = Double((seed+1)%1000)
                let nextSeed = try Landscape(p,size:65)
                #expect(nextSeed.height != map.height)
                p["seed"] = Double(seed)
                if shape == .caldera {
                    let centre = 32*65+32
                    #expect(map.water.level[centre] > map.height[centre] + 1000)
                }
                if shape == .islands {
                    #expect(map.height.prefix(65).allSatisfy { $0 == 0 })
                    #expect(map.height.suffix(65).allSatisfy { $0 == 0 })
                    #expect(map.height.max()! > 1000)
                }
            }
        }
    }

    @Test func galleryUsesTheActualGroundAndPreservesBrushLayers() throws {
        var p = Project()
        p["power"] = 6
        p["warp"] = 0.45
        p["featureScale"] = 1.25
        p.brushes = [BrushLayer(kind:.raise,path:[SIMD2(0.25,0.5)],radius:0.09,strength:0.4)]
        #expect(!Engine.supportsNeuralPreview(p))
        for shape in Landform.allCases {
            p.sourceLandform = shape
            let actual = try Landscape(p,size:65)
            let preview = try LandformPreview(project:p,shape:shape)
            #expect(preview.pixels.count == 65*65*4)
            #expect(preview.lowCM == Int(actual.height.min()!) && preview.highCM == Int(actual.height.max()!))
            var other = p
            other.brushes = nil
            let unpainted = try Landscape(other,size:65)
            #expect(actual.height != unpainted.height)
            let restored = try Project.read(p.encoded())
            #expect(restored.brushes == p.brushes && restored.sourceLandform == shape)
        }
        let source = Data("P2\n2 2\n255\n0 64 128 255\n".utf8)
        let imported = try Engine.importing(source,named:"map.pgm",into:p)
        #expect(imported.landform == nil && imported["featureScale"] == 1 && imported["warp"] == 0)
        #expect(throws:StudioError.self) { try LandformPreview(project:imported,shape:.canyon) }
    }

    @Test func commandCreatesEditableProjectsAndMatchingBundlesWithoutOverwriting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let path = root.appendingPathComponent("Landscape.terrainproject")
        let args = ["generate","--landform","canyon","--size","65","--seed","71","--scale","0.75",
                    "--warp","0.4","--relief-m","108","--erosion","2","--out"]
        _ = try Engine.run(args+[path.path])
        let saved = try Data(contentsOf:path)
        let p = try Project.read(saved)
        #expect(p.sourceLandform == .canyon && p["iterations"] == 2 && p["seed"] == 71)
        #expect(p["warp"] == 0.4 && p["featureScale"] == 0.75 && p["relief"] == 108)
        #expect(throws:(any Error).self) { try Engine.run(args+[path.path]) }
        #expect(try Data(contentsOf:path) == saved)
        let a = root.appendingPathComponent("A.terrain"), b = root.appendingPathComponent("B.terrain")
        _ = try Engine.run(args+[a.path])
        try Engine.export(p,to:b)
        let files = try FileManager.default.contentsOfDirectory(atPath:a.path)
        #expect(files.contains("height.u16") && files.contains("rivers.json"))
        for name in files {
            let bytes = try Data(contentsOf:a.appendingPathComponent(name))
            #expect(try Data(contentsOf:b.appendingPathComponent(name)) == bytes)
        }
        let unknown = root.appendingPathComponent("Unknown.terrainproject")
        #expect(throws:StudioError.self) { try Engine.run(["generate","--landform","unknown","--out",unknown.path]) }
        #expect(throws:StudioError.self) { try Engine.run(["generate","--out",unknown.path]) }
        for flags in [["--landform","bad"],["--seed","3"],["--scale","0"],["--warp","nan"],
                      ["--relief-m","501"],["--erosion","2.5"],["--scale","1","--scale","1"]] {
            let invalid = root.appendingPathComponent("Invalid.terrainproject")
            #expect(throws:StudioError.self) { try Engine.run(["generate","--landform","islands","--seed","0"]+flags+["--out",invalid.path]) }
            #expect(!FileManager.default.fileExists(atPath:invalid.path))
        }
    }
}
