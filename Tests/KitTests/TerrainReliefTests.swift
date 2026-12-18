import Foundation
import simd
import Testing
@testable import StudioKit

@Suite struct TerrainReliefTests {
    @Test func reliefIsAnOptionalDisplayLayer() throws {
        var p = Project(), cache = TerrainPreviewCache()
        p["power"] = 9
        p["overlay.flow"] = 0
        p["plateau"] = 0.11
        p["waterEnabled"] = 1
        p["waterTicks"] = 3
        let original = try p.encoded()
        let standard = try Engine.preview(p,mode:5,time:0,cache:&cache)
        #expect(standard.mesh.relief == nil)
        var request = p
        request["overlay.relief"] = 1
        let shaded = try Engine.preview(request,mode:5,time:0,cache:&cache)
        #expect(cache.reused.landscape && cache.reused.water)
        #expect(try p.encoded() == original)
        let field = try #require(shaded.mesh.relief)
        let surface = try #require(shaded.surface)
        #expect(field.side == 257 && field.vertexCount == surface.vertexCount)
        let size = field.normalLight.count * MemoryLayout<SIMD4<Float16>>.stride
                 + field.material.count * MemoryLayout<SIMD4<UInt16>>.stride
        #expect(size == 257*257*16)
        #expect(shaded.mesh.vertices.elementsEqual(standard.mesh.vertices) {
            $0.position == $1.position && $0.normal == $1.normal && $0.color == $1.color
        })
        #expect(standard.surface?.points == surface.points)
        #expect(shaded.mapColors == standard.mapColors && shaded.curves == standard.curves)
        #expect(shaded.metrics.elementsEqual(standard.metrics,by:==))
        let camera = TerrainCamera(yaw:0.45,pitch:0.86,zoom:1.18)
        for z in 0..<16 {
            for x in 0..<16 {
                let p = SIMD2((Double(x)+0.5)/16,(Double(z)+0.5)/16)
                #expect(surface.hit(at:p,aspect:1.6,camera:camera) == standard.surface?.hit(at:p,aspect:1.6,camera:camera))
            }
        }
    }

    @Test func edgeNormalsDoNotWrapBetweenRows() throws {
        let map = try Landscape(Project(),size:65)
        let slope = SIMD3<Float>(0.30,1,-0.45)
        let grid = TerrainPickingGrid(cells:64) { x,z in
            let dx = Float(x)/64 * TerrainPickingGrid.span
            let dz = Float(z)/64 * TerrainPickingGrid.span
            return SIMD3(dx,-slope.x*dx - slope.z*dz,dz)
        }
        let field = try TerrainRelief(grid,map:map,water:nil,protection:false)
        let normal = simd_normalize(slope)
        let valid = grid.points.indices.allSatisfy { i in
            let value = field.normalLight[i]
            let actual = SIMD3(Float(value.x),Float(value.y),Float(value.z))
            return simd_distance(normal,actual)<0.001 && (0...1).contains(value.w)
        }
        #expect(valid)
    }

    @Test func attributesFollowTheActualDrainageOrTransientDepth() throws {
        var project = Project()
        project["plateau"] = 0.10
        let map = try Landscape(project,size:129)
        let grid = TerrainPickingGrid(cells:64) { x,z in SIMD3(Float(x),0,Float(z)) }
        var depths = [UInt16](repeating:0,count:map.height.count)
        depths[0] = 35
        depths[2] = 70
        let water = TransientWater(depth:depths,ticks:0,initial:105,total:105,added:0)
        let wet = try TerrainRelief(grid,map:map,water:water,protection:false)
        let staticField = try TerrainRelief(grid,map:map,water:nil,protection:true)
        #expect(wet.millimetresPerDepthUnit == 1 && staticField.millimetresPerDepthUnit == 10)
        #expect(wet.material[0].z == 35 && wet.material[1].z == 70)
        var protectedPoints = 0
        for i in grid.points.indices {
            let index = (i/65*129+i%65)*2
            let lake = staticField.material[i], transient = wet.material[i]
            guard lake.x == map.height[index], Int(lake.x)+Int(lake.z) == Int(map.water.level[index]),
                  lake.y == UInt16(map.wetness(at:index)),
                  transient.w == 0, transient.z == depths[index],
                  (lake.w == 1) == map.protected[index] else {
                Issue.record("Wrong terrain material at visible vertex \(i)")
                return
            }
            if map.protected[index] { protectedPoints += 1 }
        }
        #expect(protectedPoints > 0)
    }

    @Test func diagnosticsUseTheirOriginalInputs() throws {
        var request = Project()
        request["overlay.relief"] = 1
        for mode in 1...3 {
            #expect(try Engine.preview(request,mode:mode,time:0).mesh.relief == nil)
        }
        for key in ["overlay.wet","overlay.strata"] {
            request[key] = 1
            #expect(try Engine.preview(request,mode:0,time:0).mesh.relief == nil)
            request[key] = 0
        }
        #expect(try Engine.preview(request,mode:0,time:0).mesh.relief?.side == 65)
    }

    @Test func shorelineInterpolatesToTheSolvedLevelAcrossABank() throws {
        let map = try Landscape(Project(),size:65)
        let grid = TerrainPickingGrid(cells:64) { x,z in SIMD3(Float(x),0,Float(z)) }
        let wet = try #require(map.height.indices.first { i in
            i%65 < 64 && Int(map.height[i+1])-Int(map.height[i]) > 30
        })
        let rise = (Int(map.height[wet+1])-Int(map.height[wet]))*10
        for fraction in [0.15,0.5,0.85] {
            var depths = [UInt16](repeating:0,count:map.height.count)
            let millimetres = Int((Double(rise)*fraction).rounded())
            depths[wet] = try #require(UInt16(exactly:millimetres))
            let water = TransientWater(depth:depths,ticks:0,initial:UInt64(millimetres),total:UInt64(millimetres),added:0)
            let field = try TerrainRelief(grid,map:map,water:water,protection:false)
            let a = field.material[wet], b = field.material[wet+1]
            let positive = Double(a.z)
            let negative = (Double(a.x)-Double(b.x))*10 + positive
            #expect(positive > 0 && negative < 0 && b.z == 0)
            #expect(abs(positive/(positive-negative)-Double(millimetres)/Double(rise)) < 0.001)
            #expect(field.material.indices.allSatisfy { $0 == wet || field.material[$0].z == 0 })
        }
    }

    @Test func deepestReservoirAndLargestTransientSurfaceRemainExact() throws {
        let source = try Landscape(Project(),size:65)
        var heights = [UInt16](repeating:.max,count:65*65)
        heights[66] = 0
        let map = Landscape(rebuilding:source,heights:heights,soil:source.soil,sediment:source.sediment)
        let grid = TerrainPickingGrid(cells:64) { x,z in SIMD3(Float(x),0,Float(z)) }
        let still = try TerrainRelief(grid,map:map,water:nil,protection:false)
        let basin = still.material[66]
        #expect(basin.x == 0 && basin.z == UInt16.max)
        #expect(Float(basin.z)*still.millimetresPerDepthUnit == 655350)
        var depths = [UInt16](repeating:0,count:65*65)
        depths[0] = .max
        depths[1] = 1
        let water = TransientWater(depth:depths,ticks:0,initial:65536,total:65536,added:0)
        let transient = try TerrainRelief(grid,map:map,water:water,protection:false)
        func surfaceMM(_ index: Int) -> Float {
            let point = transient.material[index]
            return Float(point.x)*10 + Float(point.z)*transient.millimetresPerDepthUnit
        }
        #expect(surfaceMM(0) == 720885 && surfaceMM(1) == 655351)
        #expect(transient.reading(at:.zero)?.depthMM == 65535)
        #expect(transient.reading(at:[1.0/64,0])?.depthMM == 1)
        #expect(still.reading(at:[1.0/64,1.0/64])?.depthMM == 655350)
        #expect(still.reading(at:[1.0/64,1.0/64])?.nearestDepthMM == 655350)
    }

    /// One pair of triangles in a valid grid, indexed in row order.
    private func quad(_ height: [UInt16], _ water: [UInt16]) throws -> TerrainRelief {
        let source = try Landscape(Project(),size:65)
        var heights = [UInt16](repeating:0,count:65*65)
        var depths = heights
        for (i,index) in [0,1,65,66].enumerated() {
            heights[index] = height[i]
            depths[index] = water[i]
        }
        let map = Landscape(rebuilding:source,heights:heights,soil:source.soil,sediment:source.sediment)
        let amount = water.reduce(0) { $0 + UInt64($1) }
        let transient = TransientWater(depth:depths,ticks:0,initial:amount,total:amount,added:0)
        let grid = TerrainPickingGrid(cells:64) { x,z in SIMD3(Float(x),0,Float(z)) }
        return try TerrainRelief(grid,map:map,water:transient,protection:false)
    }

    @Test func disconnectedPoolsEndAtDifferentBanksOnOneQuad() throws {
        let field = try quad([100,200,200,150],[300,0,0,200])
        func at(_ x: Double,_ z: Double) throws -> TerrainRelief.Reading {
            try #require(field.reading(at:SIMD2(x,z)/64))
        }
        let slope = try at(0.125,0)
        #expect(slope.depthMM == 175 && slope.nearestDepthMM == 300)
        #expect(slope.nearestVertex == [0,0])
        #expect(try at(0.3,0).depthMM < 1e-8)
        #expect(try at(0.4,0).nearestDepthMM == 300)
        #expect(try at(0.4,0).depthMM == 0)
        #expect(try at(0.5,0.5).depthMM == 0)
        let opposite = try at(0.875,0.875)
        #expect(opposite.depthMM == 75 && opposite.nearestDepthMM == 200)
        #expect(opposite.nearestVertex == [1,1])
        #expect(try at(0.6,1).depthMM < 1e-8)
        #expect(try at(0.5,1).depthMM == 0)
    }

    @Test func bankReadsBothWetLevelsAndTapersAtADownhillSpill() throws {
        let field = try quad([149,100,120,80],[0,100,300,0])
        // Upper triangle, level (2×1100 + 1500)/3 mm at the dry vertex.
        let bank = try #require(field.reading(at:SIMD2(0.5,0.25)/64))
        #expect(abs(bank.depthMM - (125 - (1490 - 3700.0/3)/4)) < 1e-8)
        // Across the diagonal both wet vertices are above the dry corner.
        let spill = try #require(field.reading(at:SIMD2(0.75,0.75)/64))
        #expect(spill.depthMM == 100 && spill.nearestDepthMM == 0)
        let diagonal = try #require(field.reading(at:SIMD2(0.75,0.25)/64))
        #expect(diagonal.depthMM == 150)
    }

    @Test func probeHonoursTheLastRowAndRejectsPointsOutsideTheMap() throws {
        let field = try quad([100,100,100,100],[0,0,0,0])
        let corner = try #require(field.reading(at:[1,1]))
        #expect(corner.nearestVertex == [64,64] && corner.depthMM == 0)
        for p: SIMD2<Double> in [[1.1,0],[-0.01,1],[0,.nan],[.infinity,0],[1,-0.1],[0,1.1]] {
            #expect(field.reading(at:p) == nil)
        }
    }
}
