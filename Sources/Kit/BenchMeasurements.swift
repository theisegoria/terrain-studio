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
        return (rows,Int(p["seed"]))
    }
}
