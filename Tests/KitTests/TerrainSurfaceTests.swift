import Foundation
import simd
import Testing
@testable import StudioKit

/// Independent reference. Project actual triangle vertices into the viewport
/// and resolve depth using perspective-correct barycentrics at a pixel.
private struct ProjectedVertex {
    var screen: SIMD2<Double>
    var uv: SIMD2<Double>
    var depth, reciprocal: Double

    init(_ position: SIMD3<Float>, _ camera: TerrainCamera, _ aspect: Double) {
        let p = SIMD3<Double>(position)
        let x = cos(camera.yaw)*p.x + sin(camera.yaw)*p.z
        let r = cos(camera.yaw)*p.z - sin(camera.yaw)*p.x
        let y = cos(camera.pitch)*p.y - sin(camera.pitch)*r
        let z = sin(camera.pitch)*p.y + cos(camera.pitch)*r
        reciprocal = 1/(1-0.105*z)
        depth = (0.5-0.18*z)*reciprocal
        let k = min(0.78,0.61*aspect)*camera.zoom*reciprocal
        screen = SIMD2(0.5+0.5*x*k/aspect,0.5-0.5*y*k)
        uv = SIMD2(p.x,p.z)/Double(TerrainPickingGrid.span)+SIMD2(repeating:0.5)
    }

    static func trace(_ point: SIMD2<Double>, _ triangles: [Self]) -> (SIMD2<Double>?, Int) {
        func det(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x*b.y-a.y*b.x }
        var best = 1.0, result: SIMD2<Double>?, hits = 0
        for i in stride(from:0,to:triangles.count,by:3) {
            let a = triangles[i], b = triangles[i+1], c = triangles[i+2]
            let e = b.screen-a.screen, f = c.screen-a.screen, r = point-a.screen
            let area = det(e,f)
            guard abs(area) > 1e-14 else { continue }
            let v = det(r,f)/area, w = det(e,r)/area, u = 1-v-w
            guard min(u,v,w) >= -1e-10 else { continue }
            let z = u*a.depth + v*b.depth + w*c.depth
            if z < 0 || z > 1 { continue }
            hits += 1
            if z > best { continue }
            let x = u*a.reciprocal, y = v*b.reciprocal, t = w*c.reciprocal
            result = (a.uv*x+b.uv*y+c.uv*t)/(x+y+t)
            best = z
        }
        return (result,hits)
    }
}

private func flat(_ cells: Int = 64) -> TerrainPickingGrid {
    TerrainPickingGrid(cells:cells) { x,z in
        let k = TerrainPickingGrid.span
        return SIMD3((Float(x)/Float(cells)-0.5)*k,0,(Float(z)/Float(cells)-0.5)*k)
    }
}

@Suite struct TerrainSurfaceTests {
    @Test func nearestRenderedTriangle() throws {
        var project = Project()
        project.brushes = [.init(kind:.raise,path:[[0.16,0.77],[0.78,0.38]],radius:0.055,strength:1)]
        let preview = try Engine.preview(project,mode:0,time:0.25)
        let surface = try #require(preview.surface)
        #expect(surface.cells == 64)
        var hits = 0, occluded = 0, misses = 0, worst = 0.0
        let angles: [(Double,Double,Double,Double)] = [
            (0.55,0.52,1,1.7),(1.2,0.28,1.5,0.65),(0,0.075,2.2,1.2),
            (-2.9,1.55,0.8,1),(0.35,-0.45,1.6,1.25),(0,0,1.9,1)]
        for (yaw,pitch,zoom,aspect) in angles {
            let camera = TerrainCamera(yaw:yaw,pitch:pitch,zoom:zoom)
            let triangles = preview.mesh.vertices.prefix(surface.vertexCount).map { ProjectedVertex($0.position,camera,aspect) }
            for y in 0..<13 {
                for x in 0..<19 {
                    let p = SIMD2((Double(x)+0.31)/19,(Double(y)+0.57)/13)
                    let (target,count) = ProjectedVertex.trace(p,triangles)
                    let actual = surface.hit(at:p,aspect:aspect,camera:camera)
                    switch (target,actual) {
                    case (.some(let expected),.some(let hit)):
                        if count > 1 { occluded += 1 }
                        hits += 1
                        worst = max(worst,simd_distance(expected,hit))
                    case (nil,nil): misses += 1
                    default: Issue.record("Visibility mismatch at \(p), camera \(camera)")
                    }
                }
            }
        }
        print("Terrain hits",hits,"occlusions",occluded,"misses",misses,"worst UV",worst)
        #expect(hits > 120 && occluded > 10 && misses > 120)
        #expect(worst < 1e-5)
    }

    @Test func verticalAndInvalidRays() throws {
        let grid = flat(256)
        let camera = TerrainCamera(yaw:0,pitch:.pi/2,zoom:1)
        let center = try #require(grid.hit(at:[0.5,0.5],aspect:1,camera:camera))
        #expect(simd_distance(center,[0.5,0.5]) < 1e-9)
        let edge = Double(TerrainPickingGrid.span)*0.61/4
        for sign in [-1.0,1.0] {
            let corner = try #require(grid.hit(at:SIMD2(repeating:0.5+edge*sign),aspect:1,camera:camera))
            #expect(simd_distance(corner,SIMD2(repeating:sign > 0 ? 1 : 0)) < 1e-8)
        }
        for uv in [SIMD2<Double>(0,0),[-1,0.5],[1.1,0.5],[.nan,0.5],[0.5,.infinity]] {
            #expect(grid.hit(at:uv,aspect:1,camera:camera) == nil)
        }
        for aspect in [0.0,-1,.nan,.infinity] {
            #expect(grid.hit(at:[0.5,0.5],aspect:aspect,camera:camera) == nil)
        }
        #expect(grid.hit(at:[0.5,0.4],aspect:1,camera:.init(yaw:0,pitch:0)) == nil)
        #expect(grid.hit(at:[0.5,0.5],aspect:1,camera:.init(zoom:0)) == nil)
    }

    @Test func strokeBoundariesAndRamps() throws {
        let grid = flat(), camera = TerrainCamera(yaw:0,pitch:.pi/2)
        var outside = TerrainStroke()
        outside.extend(to:[0,0],on:grid,aspect:1,camera:camera)
        outside.extend(to:[0.5,0.5],on:grid,aspect:1,camera:camera)
        #expect(outside.path.isEmpty && outside.stopped)
        var stroke = TerrainStroke()
        stroke.extend(to:[0.5,0.5],on:grid,aspect:1,camera:camera)
        stroke.extend(to:[0.5,0.5],on:grid,aspect:1,camera:camera,final:true)
        #expect(stroke.path.count == 1)
        stroke.extend(to:[0.99,0.5],on:grid,aspect:1,camera:camera)
        let firstPart = stroke.path
        stroke.extend(to:[0.2,0.5],on:grid,aspect:1,camera:camera)
        #expect(stroke.stopped && firstPart == stroke.path)
        #expect((firstPart.last?.x ?? 0) > 0.99)
        var ramp = TerrainStroke()
        let end = SIMD2<Double>(0.72,0.58)
        ramp.extend(to:[0.25,0.26],on:grid,aspect:1,camera:camera)
        for i in 0..<16 {
            ramp.extend(to:[i.isMultiple(of:2) ? 0.78 : 0.26,0.48],on:grid,aspect:1,camera:camera)
        }
        ramp.extend(to:end,on:grid,aspect:1,camera:camera,final:true)
        #expect(ramp.path.count <= 256 && !ramp.stopped)
        #expect(ramp.path.first == grid.hit(at:[0.25,0.26],aspect:1,camera:camera))
        let endpoint = try #require(grid.hit(at:end,aspect:1,camera:camera))
        #expect(simd_distance(try #require(ramp.path.last),endpoint) < 1e-9)
        let layers = BrushKind.allCases.map { BrushLayer(kind:$0,path:ramp.path,radius:0.05,strength:0.5) }
        try BrushLayer.validate(layers)
    }

    @Test func fullPreviewUsesTheVisibleGrid() throws {
        var project = Project()
        project["power"] = 9
        project["waterEnabled"] = 1
        project["waterTicks"] = 2
        let preview = try Engine.preview(project,mode:5,time:0)
        let surface = try #require(preview.surface)
        #expect(surface.cells == 256)
        let v = preview.mesh.vertices
        var matched = true
        for cell in 0..<(surface.cells*surface.cells) {
            let row = surface.cells+1
            let i = cell/surface.cells*row+cell%surface.cells
            for (k,offset) in [0,row,1,1,row,row+1].enumerated() {
                if v[6*cell+k].position != surface.points[i+offset] { matched = false }
            }
        }
        #expect(matched)
        var hits = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for n in 0..<8_192 {
            let screen = SIMD2(Double(n%128)/128,Double(n/128)/64)
            if surface.hit(at:screen,aspect:1.5,camera:TerrainCamera()) != nil { hits += 1 }
        }
        print("Full terrain 8192 rays, hits",hits,"mean microseconds",Double(DispatchTime.now().uptimeNanoseconds-start)/8_192_000)
        #expect(hits > 500)
    }
}
