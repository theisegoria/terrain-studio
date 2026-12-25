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

    @Test func longSurfaceProtectionSurvivesRaiseUndoRedoAndExport() throws {
        // The pointer traces 13 switchbacks on a flat 129 × 129 map. The
        // screen-space interpolator supplies over 2,600 hits between turns.
        let n = 129, grid = flat(n-1), camera = TerrainCamera(yaw: 0, pitch: .pi/2)
        var corners = [SIMD2<Double>]()
        for row in 0...12 {
            let z = Double(16 + row * 8) / 128
            let start = row.isMultiple(of: 2) ? 0.125 : 0.875
            corners += [SIMD2(start, z), SIMD2(1 - start, z)]
        }
        var stroke = TerrainStroke()
        let middle = SIMD2<Double>(repeating: 0.5)
        for (i, corner) in corners.enumerated() {
            let screen = middle + (corner - middle) * (Double(TerrainPickingGrid.span) * 0.305)
            stroke.extend(to: screen, on: grid, aspect: 1, camera: camera, final: i == corners.count - 1)
        }
        #expect(!stroke.stopped && stroke.path.count == 256)
        let lost = corners.filter { turn in !stroke.path.contains { simd_distance($0, turn) < 1e-8 } }
        #expect(lost.isEmpty)

        let flatHeights = [UInt16](repeating: 500, count: n*n)
        var project = try Engine.importing(TerrainWriter.binary(flatHeights), named: "pad.u16", into: Project())
        let protect = BrushLayer(kind: .protect, path: stroke.path, radius: 0.01, strength: 1)
        let raise = BrushLayer(kind: .raise, path: corners, radius: 0.02, strength: 1)
        var history = try HistoryTimeline(data: project.encoded(), tool: Studio.cli)
        history.enable()
        project.brushes = [protect]
        try history.record(project.encoded(), op: "Protect")
        project.brushes = [protect, raise]
        try history.record(project.encoded(), op: "Raise")

        // Ground truth is the piecewise-linear trace of the actual pointer
        // targets, with no sampling, decimation or picking in the reference.
        var ideal = project
        ideal.brushes?[0].path = corners
        let reference = try Landscape(ideal, size: n)
        var cache = TerrainPreviewCache()
        let painted = try cache.prepare(project, size: n).0
        let holes = reference.protected.indices.filter { reference.protected[$0] && !painted.protected[$0] }.count
        let extras = reference.protected.indices.filter { !reference.protected[$0] && painted.protected[$0] }.count
        let wrong = reference.height.indices.filter { reference.height[$0] != painted.height[$0] }.count
        print("Switchbacks: lost turns", lost.count, "missed cells", holes, "extra cells", extras, "wrong heights", wrong)
        #expect(holes == 0 && extras == 0 && wrong == 0)
        #expect(painted.height[16*n+112] == 500 && painted.height[14*n+64] > 500)

        var restored = try HistoryTimeline(data: history.encoded(), tool: Studio.cli)
        try restored.undo()
        let undone = try cache.prepare(Project.read(restored.current), size: n).0
        #expect(cache.reused.restored == 1 && undone.height == flatHeights)
        #expect(undone.protected == reference.protected)
        try restored.redo()
        let reopened = try Project.read(restored.current)
        #expect(reopened == project)
        let redone = try cache.prepare(reopened, size: n).0
        #expect(redone.height == painted.height && redone.protected == painted.protected)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Engine.export(reopened, to: folder)
        let result = try Data(contentsOf: folder.appendingPathComponent("height.u16"))
        #expect(result == TerrainWriter.binary(reference.height))
    }

    @Test func longStrokeKeepsCollinearReversalsAndReleasePoint() throws {
        let grid = flat(), camera = TerrainCamera(yaw: 0, pitch: .pi/2)
        var stroke = TerrainStroke()
        let waypoints: [Double] = [0.26, 0.78, 0.28, 0.74, 0.22, 0.72, 0.7199]
        for (i, x) in waypoints.enumerated() {
            stroke.extend(to: [x, 0.5], on: grid, aspect: 1, camera: camera, final: i == waypoints.count - 1)
        }
        var remaining = stroke.path[...]
        for x in waypoints {
            let hit = try #require(grid.hit(at: [x, 0.5], aspect: 1, camera: camera))
            let i = try #require(remaining.firstIndex { simd_distance($0, hit) < 1e-8 })
            remaining = remaining.dropFirst(i - remaining.startIndex + 1)
        }
        #expect(remaining.isEmpty && !stroke.stopped && stroke.path.count == 256)
    }

    @Test func riversAndScatterFollowRenderedTrianglesAcrossNarrowValleys() throws {
        // One sample wide. At 65 the banks make a ridge across the centre
        // of each diagonal step. At 513 the entire channel falls between
        // visible samples. Reverse the flow so both directions are covered.
        for n in [65, 513] {
            let offset = n == 65 ? 0 : 1
            var heights = [UInt16]()
            for z in 0..<n {
                let floorCM = 1000 + 2 * (n == 65 ? n - 1 - z : z)
                for x in 0..<n {
                    let bank = abs(x - z - offset)
                    heights.append(UInt16(floorCM + (bank == 0 ? 0 : 2000 + 8 * bank)))
                }
            }
            var project = try Engine.importing(TerrainWriter.binary(heights), named: "valley.u16", into: Project())
            project["overlay.flow"] = 1
            project["overlay.relief"] = 1
            var layer = ScatterLayer()
            layer.classes = [ScatterClass("pebble", kind: .rock, radiusM: 0.1)]
            layer.maxHeightM = 22 // Only the original channel qualifies.
            layer.densityPerHectare = 10_000
            layer.riverSetbackM = 0
            layer.maxSlopeDegrees = 90
            project.scatterLayers = [layer]
            let preview = try Engine.preview(project, mode: 5, time: 0)
            let surface = try #require(preview.surface)
            let vertices = preview.mesh.vertices
            let cells = surface.cells
            // Interpolate the emitted triangle's three vertices directly.
            func ground(_ p: SIMD3<Float>) -> Float {
                let x = (p.x / TerrainPickingGrid.span + 0.5) * Float(cells)
                let z = (p.z / TerrainPickingGrid.span + 0.5) * Float(cells)
                let col = min(cells - 1, max(0, Int(x))), row = min(cells - 1, max(0, Int(z)))
                let u = x - Float(col), v = z - Float(row)
                let i = (row * cells + col) * 6
                if u + v <= 1 {
                    return (1 - u - v) * vertices[i].position.y + v * vertices[i + 1].position.y
                         + u * vertices[i + 2].position.y
                }
                return (1 - v) * vertices[i + 3].position.y + (1 - u) * vertices[i + 4].position.y
                     + (u + v - 1) * vertices[i + 5].position.y
            }
            var index = surface.vertexCount, segments = 0, markers = 0
            var flowError: Float = 0, markerError: Float = 0
            while index < vertices.count, vertices[index].color == SIMD3<Float>(0.10, 0.69, 0.95) {
                try #require(index + 24 <= vertices.count)
                // Recover both ends of the centreline from opposite sides of the tube.
                let a = (vertices[index].position + vertices[index + 12].position) * 0.5
                let b = (vertices[index + 1].position + vertices[index + 13].position) * 0.5
                for p in [a, b, (a + b) * 0.5] {
                    flowError = max(flowError, abs(p.y - ground(p) - 0.006))
                }
                index += 24
                segments += 1
            }
            try #require((vertices.count - index).isMultiple(of: 12))
            while index < vertices.count {
                let base = (vertices[index].position + vertices[index + 6].position) * 0.5
                markerError = max(markerError, abs(base.y - ground(base) - 0.003))
                index += 12
                markers += 1
            }
            print("Terrain decorations", n, "segments", segments, "markers", markers,
                  "maximum centreline error", flowError, "maximum base error", markerError)
            #expect(segments > 0 && markers == n - 1 - offset)
            #expect(flowError < 0.00005 && markerError < 0.00005)
        }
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
