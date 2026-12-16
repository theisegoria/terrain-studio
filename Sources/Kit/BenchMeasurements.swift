import Foundation

extension StudioBench {
    static func measure(_ gate: String) throws -> ([BenchMetric],Int) {
        guard ["cpu"].contains(gate) else {
            throw StudioError("Available benchmark gates for this build: cpu.")
        }
        func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds-start)/1e6 }
        var rows = [BenchMetric]()

        var p = Project()
        p["waterTicks"] = 20
        p["waterRain"] = 1
        let map = try Landscape(p,size:257)
        let start = DispatchTime.now().uptimeNanoseconds
        let water = try TransientWater(map,project:p)
        rows.append(BenchMetric("terrain.water.20ticks",elapsed(start),"ms"))
        let discrepancy = abs(Double(water.total)-Double(water.added)-Double(water.initial))
        rows.append(BenchMetric("terrain.water.massError",discrepancy,"mm-cells",threshold:0))
        rows.append(.bytes("terrain.water.depth",water.depth.withUnsafeBytes { Data($0) }))
        let scatStart = DispatchTime.now().uptimeNanoseconds
        let scatter = try Scatter.generate(map,water:nil,layers:[ScatterLayer()])
        rows.append(BenchMetric("terrain.scatter.generate",elapsed(scatStart),"ms"))
        let expected = scatter.reduce(0) { $0 + $1.expected }
        let actual = scatter.reduce(0) { $0 + $1.points.count }
        if expected > 0 {
            rows.append(BenchMetric("terrain.scatter.densityError",abs(Double(actual)-expected)/expected,"ratio"))
        }

        // Start with a settled working copy, then append one overlapping stroke.
        // Timings cover ground, erosion and drainage. Keep mesh drawing separate.
        var cache = TerrainPreviewCache()
        p.brushes = [BrushLayer(kind: .raise, path: [[0.25,0.3], [0.6,0.55]], radius: 0.08, strength: 0.5)]
        _ = try cache.prepare(p, size: 257)
        p.brushes?.append(BrushLayer(kind: .smooth, path: [[0.42,0.48]], radius: 0.055, strength: 0.7))
        let editStart = DispatchTime.now().uptimeNanoseconds
        let (edited, _) = try cache.prepare(p, size: 257)
        rows.append(BenchMetric("terrain.edit.incremental", elapsed(editStart), "ms"))
        let freshStart = DispatchTime.now().uptimeNanoseconds
        let fresh = try Landscape(p, size: 257)
        rows.append(BenchMetric("terrain.edit.cold", elapsed(freshStart), "ms"))
        guard cache.reused.strokes == 1, edited.height == fresh.height,
              edited.water.direction == fresh.water.direction, edited.water.area == fresh.water.area else {
            throw StudioError("Incremental terrain did not reproduce the fresh solve.")
        }
        rows.append(.bytes("terrain.edit.height", edited.height.withUnsafeBytes { Data($0) }))
        return (rows,Int(p["seed"]))
    }
}
