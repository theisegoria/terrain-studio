import Foundation
import Testing
import simd
@testable import StudioKit

private typealias P = SIMD3<Double>
private func volumeMap(_ layers: [VolumeLayer], cell: Double = 0.5, ground: UInt16 = 0) throws -> VolumeField {
    try VolumeField(heights:[UInt16](repeating:ground,count:65*65),size:65,stack:VolumeStack(cellM:cell,layers:layers))
}

@Test func volumeSamplesAgreeWithAnalyticShapesAndRespectOrder() throws {
    let center = P(16.12,10.22,16.29)
    let sphere = VolumeLayer(operation:.add,shape:.sphere,material:1,points:[center],radius:3.7)
    let segment = VolumeLayer(operation:.add,shape:.tunnel,material:2,points:[P(8,10,12),P(19,10,12)],radius:2.8)
    let box = VolumeLayer(operation:.add,shape:.box,material:3,points:[P(12,10,14)],halfExtents:P(2,3,4))
    for layer in [sphere,segment,box] {
        let map = try volumeMap([layer])
        var peak = 0.0, tested = 0
        for z in 14...44 { for y in 9...31 { for x in 8...48 {
            let q = SIMD3(x,y,z), p = P(q)*0.5
            let expected: Double
            switch layer.shape {
            case .sphere: expected = simd_distance(p,center)-3.7
            case .tunnel: expected = simd_distance(p,P(min(19,max(8,p.x)),10,12))-2.8
            case .box:
                let d = simd_abs(p-P(12,10,14))-P(2,3,4)
                let outer = P(max(0,d.x),max(0,d.y),max(0,d.z))
                expected = sqrt(simd_dot(outer,outer))+min(0,max(d.x,d.y,d.z))
            }
            guard abs(expected) < 1.5 else { continue }
            let actual = map.sample(q)
            if actual.material != layer.material { Issue.record("Unexpected winning material"); return }
            peak = max(peak,abs(Double(actual.code)*0.5/8192-expected))
            tested += 1
        }}}
        print("Volume \(layer.shape) · \(tested) narrow-band samples · peak \(peak) m")
        #expect(tested > 500 && peak <= 0.5/16384+1e-12)
    }
    let tunnel = VolumeLayer(operation:.carve,shape:.tunnel,material:4,
                             points:[P(8,10,14),P(12,10,14),P(12,10,20)],radius:1.2)
    let cut = try volumeMap([box,tunnel]), added = try volumeMap([tunnel,box])
    #expect(!cut.sample([24,20,28]).inside && !cut.sample([24,20,31]).inside)
    #expect(cut.sample([24,20,28]).material == 4)
    #expect(added.sample([24,20,28]).inside && added.sample([24,20,28]).material == 3)
    #expect(cut.sample([80,-2,80]).inside && !cut.sample([80,2,80]).inside)
}

@Test func volumeSaturatedInteriorsAndBoundedValidation() throws {
    let cut = VolumeLayer(operation:.carve,shape:.sphere,material:7,points:[P(20,20,20)],radius:10)
    let field = try volumeMap([cut],ground:4000)
    #expect(field.bricks.contains { $0.constant == VolumeField.band })
    #expect(field.sample([40,40,40]) == .init(code:VolumeField.band,material:7))
    #expect(field.sample([4,40,4]).inside)
    #expect(field.distances.count < field.bricks.count*512)
    let wrong = [VolumeLayer(operation:.add,shape:.sphere,material:0,points:[P(3,3,3)],radius:1),
                 VolumeLayer(operation:.add,shape:.box,material:1,points:[P(4,4,4)],radius:1),
                 VolumeLayer(operation:.add,shape:.tunnel,material:2,points:[P(4,4,4),P(4,4,4)],radius:1),
                 VolumeLayer(operation:.add,shape:.sphere,material:3,points:[P(0,0,0)],radius:1),
                 VolumeLayer(operation:.add,shape:.sphere,material:4,points:[P(4,.nan,4)],radius:1)]
    for layer in wrong { #expect(throws:StudioError.self) { try volumeMap([layer]) } }
    #expect(throws:StudioError.self) { try volumeMap([cut],cell:0.125) }
    #expect(throws:StudioError.self) { try volumeMap([VolumeLayer](repeating:cut,count:33)) }
    let giant = VolumeLayer(operation:.add,shape:.sphere,material:1,points:[P(32,40,32)],radius:30)
    #expect(throws:StudioError.self) { try volumeMap([giant],cell:0.25) }
}

/// Measure only the closed shape above a flat floor. Perimeter edges on the
/// separate ground surface intentionally remain open.
private func measuredVolume(_ mesh: VolumeMesh, center: P) throws -> Double {
    let indices = try #require(mesh.triangles[1])
    var edges = [UInt64:(Int,Int)](), sum = 0.0
    for i in stride(from:0,to:indices.count,by:3) {
        let a = indices[i], b = indices[i+1], c = indices[i+2]
        for (u,v) in [(a,b),(b,c),(c,a)] {
            let key = (UInt64(min(u,v))<<32) | UInt64(max(u,v))
            let old = edges[key] ?? (0,0)
            edges[key] = (old.0+1,old.1+(u<v ? 1 : -1))
        }
        let p = P(mesh.positions[Int(a)])-center
        let q = P(mesh.positions[Int(b)])-center
        let r = P(mesh.positions[Int(c)])-center
        sum += simd_dot(p,simd_cross(q,r))/6
    }
    #expect(!edges.isEmpty && edges.values.allSatisfy { $0 == (2,0) })
    return sum
}

@Test func volumeClosedShapeConvergenceAndMeshDistance() throws {
    let center = P(16.14,12.23,16.12), r = 3.2
    for length in [0.0, 6.0] {
        let a = center-P(length/2,0,0), b = center+P(length/2,0,0)
        let layer = VolumeLayer(operation:.add,shape:length == 0 ? .sphere : .tunnel,material:1,
                                points:length == 0 ? [center] : [a,b],radius:r)
        let expected = 4*Double.pi*r*r*r/3+Double.pi*r*r*length
        var prior = Double.infinity
        for cell in [1.0,0.5,0.25] {
            let field = try volumeMap([layer],cell:cell)
            let mesh = try VolumeMesh.build(field)
            let volume = try measuredVolume(mesh,center:center)
            let error = abs(volume-expected)
            let shape = try #require(mesh.triangles[1])
            var peak = 0.0
            for id in Set(shape) {
                let p = P(mesh.positions[Int(id)])
                let q = P(min(b.x,max(a.x,p.x)),center.y,center.z)
                peak = max(peak,abs(simd_distance(p,q)-r))
            }
            print("Closed \(layer.shape) · \(cell) m · \(shape.count/3) triangles · \(volume)/\(expected) m³ · peak \(peak) m")
            #expect(error < prior && peak < cell/2)
            prior = error
        }
        #expect(prior/expected < 0.01)
    }
}

@Test func volumeCLIProjectsBundleAndPhysicsIsolation() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fm = FileManager.default
    try fm.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:dir) }
    func item(_ name: String) -> URL { dir.appendingPathComponent(name) }
    var p = Project()
    p["power"] = 6
    p["iterations"] = 0
    p["waterEnabled"] = 1
    p["waterTicks"] = 2
    p["waterRain"] = 1
    p.scatterLayers = [ScatterLayer()]
    let base = item("Plain.terrain"), cave = item("Cave.terrain"), again = item("Again.terrain")
    let project = item("Base.terrainproject"), saved = item("Cave.terrainproject"), rules = item("Rules.json")
    try p.encoded().write(to:project)
    try Engine.export(p,to:base)
    let edit = VolumeLayer(operation:.add,shape:.sphere,material:2,points:[P(24,70,30)],radius:4)
    try JSONEncoder().encode(VolumeStack(cellM:1,layers:[edit])).write(to:rules)
    let args = ["volume",project.path,"--rules",rules.path,"--out"]
    _ = try Engine.run(args+[saved.path])
    let imported = try Project.read(Data(contentsOf:saved))
    #expect(imported.volume?.layers == [edit])
    var timeline = try HistoryTimeline(data:p.encoded(),tool:Studio.cli)
    timeline.enable()
    let enrolled = item("Enrolled.terrainproject"), applied = item("Edited.terrainproject")
    try timeline.encoded().write(to:enrolled)
    _ = try Engine.run(["volume",enrolled.path,"--rules",rules.path,"--out",applied.path])
    var changed = try HistoryTimeline(data:Data(contentsOf:applied),tool:Studio.cli)
    #expect(changed.projectId == timeline.projectId && changed.steps.count == 1)
    #expect(try changed.current == imported.encoded())
    try changed.undo()
    #expect(changed.current == timeline.current)
    try Engine.export(imported,to:cave)
    _ = try Engine.run(args+[again.path])
    #expect(try Engine.run(["volume-check",cave.path]).contains("Verified"))
    #expect(try Engine.run(["water-check",cave.path]).contains("Verified"))
    #expect(try Engine.run(["scatter-check",cave.path]).contains("Verified"))
    let sent = try StudioLink.bundle(cave,scatter:false)
    let presentation = try StudioLink.bundle(cave,scatter:true)
    for member in StudioLink.VolumeAssets.paths + ["scene.gltf","height.u16"] {
        // Manifest file names may appear as text. Compare the actual file bodies.
        let contents = try Data(contentsOf:cave.appendingPathComponent(member))
        #expect(sent.range(of:contents) != nil)
        #expect(presentation.range(of:contents) == nil)
    }
    func files(_ root: URL) throws -> [String:Data] {
        var result = [String:Data]()
        for file in fm.subpaths(atPath:root.path) ?? [] {
            let url = root.appendingPathComponent(file)
            if try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true {
                result[file] = try Data(contentsOf:url)
            }
        }
        return result
    }
    let original = try files(base), edited = try files(cave)
    #expect(try files(again) == edited)
    for key in original.keys where !["manifest.json","scene.gltf"].contains(key) {
        #expect(edited[key] == original[key])
    }
    var disabled = p
    disabled.volume = VolumeStack(layers:[VolumeLayer(operation:.add,shape:.sphere,material:2,
        points:edit.points,radius:4,enabled:false)])
    try Engine.export(disabled,to:item("Disabled.terrain"))
    #expect(try files(item("Disabled.terrain")) == original)
    for path in VolumeBundle.paths+["scene.gltf","height.u16"] {
        let file = cave.appendingPathComponent(path)
        var bytes = try Data(contentsOf:file)
        bytes[bytes.count/2] ^= 1
        try bytes.write(to:file)
        #expect(throws:(any Error).self) { try VolumeBundle.verify(cave) }
        try edited[path]!.write(to:file)
    }
}

@Test func volumePreviewUsesExportGeometryAndRejectsInvalidResolution() throws {
    var p = Project()
    p["power"] = 6
    p["iterations"] = 0
    p.volume = VolumeStack(cellM:1,layers:[
        VolumeLayer(operation:.add,shape:.box,material:3,points:[P(25,72,20)],halfExtents:P(4,3,4)),
        VolumeLayer(operation:.carve,shape:.tunnel,material:2,points:[P(18,72,20),P(32,72,20)],radius:1.6)
    ])
    let view = try Engine.volumePreview(p)
    let terrain = try Landscape(p,size:65)
    let field = try VolumeField(heights:terrain.height,size:65,stack:p.volume!)
    let surface = try VolumeMesh.build(field)
    #expect(view.mesh.vertices.count == surface.count*3)
    #expect(view.mapColors.count == 65*65)
    #expect(view.metrics.suffix(5).map(\.0) == ["Volume layers","Cell size","Bricks","Triangles","Materials"])
    #expect(view.metrics[7].1 == String(surface.count))
    #expect(view.metrics[8].1 == String(surface.triangles.count))
    let colors = Set(view.mesh.vertices.map(\.color))
    for slot in surface.triangles.keys {
        let c = VolumeMesh.color(slot)
        #expect(colors.contains(SIMD3<Float>(Float(c[0]),Float(c[1]),Float(c[2]))))
    }
    for invalid in [6.5,5,12,11,Double.infinity] {
        p["power"] = invalid
        #expect(throws:StudioError.self) { try p.encoded() }
        #expect(throws:StudioError.self) { try Engine.volumePreview(p) }
    }
    p["power"] = 6
    p.volume = VolumeStack(layers:[VolumeLayer(operation:.add,shape:.sphere,material:1,points:[P(100,20,30)],radius:2)])
    #expect(throws:StudioError.self) { try p.encoded() }
    p.volume = nil
    #expect(throws:StudioError.self) { try Engine.volumePreview(p) }
}

@Test func volumeSaddlesHaveNoInteriorBoundaryOrFourWayEdges() throws {
    var h = [UInt16](repeating:0,count:65*65)
    h[31*65+31] = 225
    h[32*65+32] = 225
    let shape = VolumeLayer(operation:.add,shape:.sphere,material:2,points:[P(15,10,15)],radius:4)
    let field = try VolumeField(heights:h,size:65,stack:VolumeStack(cellM:1,layers:[shape]))
    let surface = try VolumeMesh.build(field)
    var edges = [UInt64:(Int,Int)]()
    for tri in surface.triangles.values {
        for i in stride(from:0,to:tri.count,by:3) {
            for j in 0...2 {
                let a = tri[i+j], b = tri[i+(j+1)%3]
                let key = (UInt64(min(a,b))<<32) | UInt64(max(a,b))
                let previous = edges[key] ?? (0,0)
                edges[key] = (previous.0+1,previous.1+(a<b ? 1 : -1))
            }
        }
    }
    var bad = 0
    for (key,pair) in edges {
        if pair == (2,0) { continue }
        let a = surface.positions[Int(key>>32)], b = surface.positions[Int(key&0xffff_ffff)]
        if pair.0 != 1 || ![0,2].contains(where:{ a[$0] == b[$0] && (a[$0] == 0 || a[$0] == 64) }) { bad += 1 }
    }
    #expect(bad == 0)
}
