import Foundation

public enum Engine {
    public static let controls: [Control] = [
        Control("seed", "Landscape seed", 0...999, 19, 1),
        Control("relief", "Relief (m)", 5...500, 82, 1),
        Control("iterations", "Erosion passes", 0...40, 8, 1),
        Control("rain", "Stream power", 0...4, 1.2, 0.05),
        Control("talus", "Talus slope", 0...2, 0.56, 0.01),
        Control("plateau", "Protected radius", 0...0.22, 0, 0.005),
        Control("catchment", "River threshold (%)", 0.05...4, 0.75, 0.05),
        Control("power", "Grid exponent", 6...11, 8, 1)
    ]
    public static let layerControls: [Control] = [
        Control("ridges","Ridge height",0...1.4,1),
        Control("featureScale","Feature scale",0.5...2,1,0.05),
        Control("warp","Domain warp",0...1,0,0.025),
        Control("pickup","Pickup",0...2,1),
        Control("transport","Transport",0...2,1),
        Control("deposition","Deposition",0...2,1),
        Control("bedrockHardness","Bedrock",0...1,0.82),
        Control("soilHardness","Soil",0...1,0),
        Control("sandHardness","Sediment",0...1,0),
        Control("thermalEnabled","Thermal erosion",0...1,1,1),
        Control("hydraulicEnabled","Hydraulic erosion",0...1,1,1),
        Control("flowEnabled","Fluvial erosion",0...1,1,1),
        Control("waterEnabled","Transient water",0...1,0,1),
        Control("waterTicks","Water ticks",0...120,0,1),
        Control("waterRain","Rain (mm per tick)",0...10,0,1)
    ]
    public static let modes = ["Relief", "Flow", "Strata", "Changes", "U-Net", "Full"]
    public static let inputExtensions = ["pgm", "r16", "u16"]
    public static let outputExtension = "terrain"
    public static let help = """
    import-height <height.u16> [--origin-m easting,northing,datum [--rotation-deg bearing] [--utm-zone 1...60N|S]]
        --out <new.terrainproject>
    locate <project.terrainproject|folder.terrain|maps folder> --cell x,z | --projected easting,northing | --geodetic latitude,longitude
        Convert between samples, projected metres and WGS 84 degrees with the saved grid reference.
    simulate <project.terrainproject> --ticks 0...120 [--rain-mm 0...10] [--resume saved.terrainsession]
        [--spring x,z,mm] [--evaporate x,z,mm] [--inflow x,z,mm] [--rain-at x,z,mm]
        [--dig tick,x,z,cm] [--dig-at tick,easting,northing,cm] [--save-session new.terrainsession] [--out <new.terrain>]
        [--level-pools | --settle-water]
        Give --out, --save-session or both. A resumed run continues byte for byte from its saved tick.
        Set local mm per tick before starting. Rain overrides use 0...10, all other rates 0...65535.
        Inflow requires an edge. Resume restores all rates and cannot override them.
        Choose --level-pools to hold the shoreline or --settle-water to allow spreading before saving.
        Both require zero rain and no local rates. Neither advances the clock.
    export <project> --out <new.terrain> [--mesh 65|129|257|513|1025] [--glb]
        Set the vertices per side of scene.gltf, and also write it as scene.glb.
    \(EngineExport.usage)
        Write height.png and height.r16 (16 bits), one 8-bit weight map per layer, the scale and any grid reference.
        No caves, scatter or water.
    build [map.pgm|map.r16|height.u16] [--size 65|129|257|513|1025|2049] [--seed N] --out folder.terrain
    generate --landform valley|highlands|canyon|caldera|islands [--size N] [--seed 0...999]
        [--scale 0.5...2] [--warp 0...1] [--relief-m 5...500] [--erosion 0...40]
        --out <new.terrainproject|new.terrain>
        These procedural options also work with build when no input file is supplied.
    train-unet --out model.json [--steps 64]     Train a tiled U-Net on local simulations.
    compare-unet model.json [project.terrainproject]     Report same-resolution height error.
    train --out model.json                  Fit a local erosion predictor on six generated terrains.
    compare <model.json> [project.terrainproject]   Evaluate height error against the erosion solver.
    water <project.terrainproject> [--ticks 0...120] [--rain-mm 0...10] --out folder.terrain
    water-check <folder.terrain>             Validate transient water units, length and CRC.
    gameplay <project.terrainproject> [--max-grade-pct N] [--max-depth-mm N] --out <new directory>
        Export passability, fords, chokepoints and local height advantage. Defaults are 35% and 450 mm.
    scatter <project.terrainproject> [--rules layers.json] [--seed N] [--density instances-per-hectare]
        [--clustering 0...1] [--setback-m 0...32] [--max-slope degrees] [--max-water-mm N]
        [--mask gate.pgm] [--density-map density.pgm] --out folder.terrain|new.terrainproject
    scatter-check <folder.terrain>         Verify counts, transforms, support samples and CRCs.
    scatter-refresh <before.terrainproject> <after.terrainproject> [--runs odd 1...21]
        Compare incremental placement with a full solve, timing both and verifying identical scatter bytes.
    volume <project.terrainproject> --rules layers.json --out folder.terrain|new.terrainproject
    volume-check <folder.terrain>          Replay sparse distance bricks and the combined mesh.
    hydro <height.u16> --out directory     Recompute drainage from a square little-endian centimetre raster.
    """
    /// Decode the source raster before replacing the active document.
    public static func importing(_ data: Data, named name: String, into project: Project) throws -> Project {
        var next = project
        next.landform = nil
        next.values.removeValue(forKey:"featureScale")
        next.values.removeValue(forKey:"warp")
        next.input = data
        next.inputName = URL(fileURLWithPath:name).lastPathComponent
        next.gridReference = nil
        next.name = URL(fileURLWithPath:name).deletingPathExtension().lastPathComponent
        let map = try HeightMap(bytes:data,name:name)
        if next.usesCentimetres {
            next["power"] = Double((map.n-1).trailingZeroBitCount)
            next["iterations"] = 0
            next["plateau"] = 0
            try next.validateHeightInput()
            try next.validateVolume()
        }
        return next
    }

    public static func supportsNeuralPreview(_ project: Project) -> Bool {
        guard project.sourceLandform == .valley, !project.usesCentimetres, project["waterEnabled"] == 0, project.activeScatter.isEmpty else { return false }
        return layerControls.allSatisfy { control in
            control.key == "ridges" || control.key.hasPrefix("water") || project[control.key] == control.initial
        }
    }

    public static func preview(_ project: Project, mode: Int, time: Double) throws -> Preview {
        var cache = ScatterPreviewCache()
        return try preview(project,mode:mode,time:time,scatterCache:&cache)
    }

    /// Standalone callers can reuse only the scatter tiles.
    public static func preview(_ project: Project, mode: Int, time: Double, scatterCache: inout ScatterPreviewCache) throws -> Preview {
        let model = mode == 4 && supportsNeuralPreview(project) ? try TerrainUNet.cached.get() : nil
        let size = (1 << Int(project["power"])) + 1
        let width = mode == 5 ? size : (model == nil ? 65 : min(257,size))
        let map = try Landscape(project, size: width, model: model)
        let transient = project["waterEnabled"] == 1 ? try TransientWater(map, project: project) : nil
        let scatter = try Scatter.update(map, water: transient, layers: project.activeScatter, cache: &scatterCache)
        return try render(project, mode: mode, learned: model != nil, map: map, summary: TerrainPreviewSummary(map),
                          transient: transient, scatter: scatter)
    }

    /// Publish an entire generation or leave the previous one untouched.
    public static func preview(_ project: Project, mode: Int, time: Double, cache: inout TerrainPreviewCache) throws -> Preview {
        let learned = mode == 4 && supportsNeuralPreview(project)
        let size = (1 << Int(project["power"])) + 1
        let width = mode == 5 ? size : (learned ? min(257, size) : 65)
        var next = cache
        let (map, transient, summary) = try next.prepareFrame(project, size: width, learned: learned)
        let scatter = try next.placement(map, water: transient, layers: project.activeScatter)
        let frame = try render(project, mode: mode, learned: learned, map: map, summary: summary,
                               transient: transient, scatter: scatter)
        try Task.checkCancellation()
        cache = next
        return frame
    }

    private static func render(_ project: Project, mode: Int, learned: Bool, map: Landscape, summary: TerrainPreviewSummary,
                               transient: TransientWater?, scatter: [ScatterResult]) throws -> Preview {
        let size = (1 << Int(project["power"])) + 1
        let showFlow = project.values["overlay.flow"] != 0
        let showProtection = project.values["overlay.protection"] != 0
        let paint = project.values["overlay.strata"] == 1 ? 2 : (project.values["overlay.wet"] == 1 ? 1 : mode)
        let n = map.n
        var mesh = Mesh()
        typealias V = SIMD3<Float>
        func point(_ i: Int) -> V {
            let x = Float(i % n) / Float(n - 1), z = Float(i / n) / Float(n - 1)
            let surface = transient.map { Float(map.height[i]) + Float($0.depth[i]) / 10 } ?? Float(map.water.level[i])
            let h = surface / (Float(map.relief) * 100)
            return V((x - 0.5) * TerrainPickingGrid.span, h * 0.98 - 0.35, (z - 0.5) * TerrainPickingGrid.span)
        }
        func color(_ i: Int) -> V {
            let h = Float(map.height[i]) / (Float(map.relief) * 100)
            let moisture = Float(map.wetness(at: i)) / 255
            if showProtection && map.protected[i] { return V(0.84,0.58,0.14) }
            switch paint {
            case 1: return V(0.21, 0.23, 0.28) + V(-0.14, 0.51, 0.65) * moisture
            case 2:
                let soil = Float(map.soil[i]) / 160
                let sand = min(1, Float(map.sediment[i]) / 160)
                return V(0.33,0.33,0.34) + V(0.08,0.25,-0.04) * soil + V(0.45,0.25,0.02) * sand
            case 3:
                let delta = max(-1, min(1, (Float(map.height[i]) - Float(map.original[i])) / 80))
                return V(repeating: 0.48) + V(-0.4,0.13,0.41) * delta
            default:
                if let transient {
                    let depth = Float(transient.depth[i])
                    if depth > 0 {
                        let tint = depth / (depth + 20)
                        let shallow = V(0.18, 0.40, 0.22) + V(repeating: h * 0.26)
                        return shallow + (V(0.07, 0.48, 0.81) - shallow) * tint
                    }
                } else if map.water.level[i] > map.height[i] {
                    return V(0.09, 0.53, 0.76)
                }
                if h > 0.79 { return V(0.84,0.87,0.88) }
                // The brush map includes the last row and column. Take a
                // backward difference there, never a step into another row
                // or a jump along the southern edge to the final sample.
                let across = i % n == n-1 ? i-1 : i+1
                let along = i >= map.height.count-n ? i-n : i+n
                let rise = max(abs(Int(map.height[across])-Int(map.height[i])),abs(Int(map.height[along])-Int(map.height[i])))
                if rise > 150 { return V(0.44,0.40,0.35) + V(repeating:h * 0.28) }
                if moisture > 0.55 { return V(0.73,0.57,0.34) }
                return V(0.21,0.38,0.12) + V(0.34,0.24,0.17) * h
            }
        }
        let increment = max(1,(n - 1) / 192)
        let step = 1 << (Int.bitWidth - 1 - increment.leadingZeroBitCount)
        let surface = TerrainPickingGrid(cells:(n-1)/step) { x,z in point((z*n+x)*step) }
        if project.values["overlay.relief"] == 1, ![1,2,3].contains(paint) {
            mesh.relief = try TerrainRelief(surface,map:map,water:transient,protection:showProtection)
        }
        let row = surface.cells + 1
        let points = surface.points
        // Full solves can be up to eight times denser than the displayed
        // surface. Anchor decorations to the triangles the user can pick,
        // including the water plane, even at omitted solver samples.
        func visiblePoint(_ i: Int) -> V {
            if step == 1 { return points[i] }
            let p = SIMD2(Double(i % n), Double(i / n)) / Double(step)
            let (indices, weights) = TerrainSurface.triangle(at: p, side: row)
            return points[indices.x] * Float(weights.x) + points[indices.y] * Float(weights.y)
                 + points[indices.z] * Float(weights.z)
        }
        for z in 0..<surface.cells {
            try Task.checkCancellation()
            for x in 0..<surface.cells {
                let i = z * row + x, c = color((z*n+x)*step)
                mesh.triangle(points[i], points[i+row], points[i+1], c)
                mesh.triangle(points[i+1], points[i+row], points[i+row+1], c)
            }
        }
        if showFlow {
            for (offset, origin) in summary.riverOrigins.enumerated() {
                if offset.isMultiple(of: 4096) { try Task.checkCancellation() }
                let i = Int(origin)
                guard let j = map.water.downstream(i) else { continue }
                let lift = V(0,0.006,0)
                let width = min(0.021, 0.005 * sqrt(Float(map.water.area[i]) / Float(map.threshold)))
                let a = visiblePoint(i) + lift, b = visiblePoint(j) + lift
                let tint = V(0.10,0.69,0.95)
                // A single D8 step can cross the b–c seam only on the
                // opposite diagonal, halfway between its endpoints.
                let first = min(i, j)
                if abs(j - i) == n + 1 && (first % n + first / n + 1).isMultiple(of: step) {
                    let mid = (visiblePoint(first + 1) + visiblePoint(first + n)) * 0.5 + lift
                    if abs(mid.y - (a.y + b.y) * 0.5) > 1e-6 {
                        mesh.line(a, mid, tint, width: width)
                        mesh.line(mid, b, tint, width: width)
                        continue
                    }
                }
                mesh.line(a, b, tint, width: width)
            }
        }
        let instanceCount = scatter.reduce(0) { $0 + $1.points.count }
        let interval = max(1,(instanceCount+11999)/12000)
        var drawn = 0
        for layer in scatter {
            for site in layer.points {
                defer { drawn += 1 }
                guard drawn % interval == 0 else { continue }
                let plant = layer.rules.classes[site.classIndex].kind == .plant
                let base = visiblePoint(site.cell) + V(0,0.003,0)
                let radius = max(0.003,min(0.035,Float(site.radius)*1.7/Float(n-1)))
                let apex = base + V(0,radius*(plant ? 3.4 : 1.15),0)
                let tint = plant ? V(0.07,0.40,0.24) : V(0.76,0.64,0.53)
                let u = V(cos(site.yaw),0,sin(site.yaw))*radius
                let v = V(-u.z,0,u.x)
                mesh.triangle(base+u,apex,base+v,tint)
                mesh.triangle(base+v,apex,base-u,tint)
                mesh.triangle(base-u,apex,base-v,tint)
                mesh.triangle(base-v,apex,base+u,tint)
            }
        }
        let profile = (0..<n).map { ($0 * n) + n / 2 }
        var metrics: [(String, String)] = [
            (mode == 5 ? "Full" : (learned ? "U-Net" : "Preview"), "\(n) × \(n)"), ("Export", "\(size)²"),
            ("Peak", String(format: "%.1f m", Double(summary.peak) / 100)),
            ("River reaches", String(summary.reaches))
        ]
        if let transient { metrics.append(("Water", "\(transient.total) L")) }
        if !scatter.isEmpty { metrics.append(("Instances", String(instanceCount))) }
        var preview = Preview(mesh: mesh, metrics: metrics, curves: [profile.map { Float(map.original[$0]) / 100 }, profile.map { Float(map.height[$0]) / 100 }],
           labels: ["Start · m", learned ? "Estimate · m" : "Eroded · m"])
        preview.surface = surface
        let mapStep = summary.mapStep, mapSize = summary.mapSide
        preview.mapColors = (0..<(mapSize*mapSize)).map { position in
            let i = ((position / mapSize) * n + position % mapSize) * mapStep
            if showProtection && map.protected[i] { return V(0.98, 0.78, 0.26) }
            if showFlow && summary.mapFlow[position] { return V(0.09, 0.53, 0.76) }
            return color(i)
        }
        return preview
    }

    /// `replacing` lets a save panel that has asked swap an earlier export. The command line never sets it.
    public static func export(_ project: Project, to url: URL, mesh: TerrainMesh = TerrainMesh(), replacing: Bool = false) throws {
        try project.validateVolume()
        let size = (1 << Int(project["power"])) + 1
        let terrain = try Landscape(project, size: size)
        let water = project["waterEnabled"] == 1 ? try TransientWater(terrain, project: project) : nil
        let scatter = try Scatter.generate(terrain,water:water,layers:project.activeScatter)
        try TerrainWriter.write(terrain, to: url, transient: water, scatter: scatter, volume: project.volume,
                                mesh: mesh, replacing: replacing)
    }

    /// `export` with the mesh options after the output, in either order.
    public static func exportCommand(_ arguments: [String]) throws -> String {
        guard arguments.count >= 4, arguments[2] == "--out" else { throw StudioError(verbatim:help) }
        var mesh = TerrainMesh(), rest = arguments.dropFirst(4)
        while let flag = rest.popFirst() {
            if flag == "--glb", !mesh.binary { mesh.binary = true }
            else if flag == "--mesh", mesh.side == 65, let side = rest.popFirst().flatMap(Int.init), TerrainMesh.sides.contains(side) { mesh.side = side }
            else { throw StudioError(verbatim:help) }
        }
        let project = try Project.read(Data(contentsOf:URL(fileURLWithPath:arguments[1])))
        try export(project,to:URL(fileURLWithPath:arguments[3]),mesh:mesh)
        return arguments[3]
    }

    public static func run(_ arguments: [String]) throws -> String {
        if arguments.first == "export-maps" { return try EngineExport.command(arguments) }
        if arguments.first == "gameplay" { return try GameplayMaps.command(arguments) }
        if arguments.first == "import-height" { return try heightCommand(arguments) }
        if arguments.first == "locate" { return try locateCommand(arguments) }
        if arguments.first == "import-scan" || arguments.first == "import-capture" { return try importScanCommand(arguments) }
        if arguments.first == "compare-scan" { return try compareScanCommand(arguments) }
        if arguments.first == "simulate" { return try WaterSession.command(arguments) }
        if arguments.first == "volume" { return try VolumeBundle.command(arguments) }
        if arguments.first == "volume-check", arguments.count == 2 {
            return try VolumeBundle.verify(URL(fileURLWithPath:arguments[1]))
        }
        if arguments.first == "scatter" { return try ScatterBundle.command(arguments) }
        if arguments.first == "scatter-refresh" { return try ScatterBundle.refresh(arguments) }
        if arguments.first == "scatter-check", arguments.count == 2 {
            return try ScatterBundle.verify(URL(fileURLWithPath:arguments[1]))
        }
        if arguments.first == "water" { return try TransientWater.command(arguments) }
        if arguments.first == "water-check", arguments.count == 2 {
            return try TransientWater.verify(URL(fileURLWithPath: arguments[1]))
        }
        if arguments.first == "train-unet" || arguments.first == "compare-unet" {
            return try TerrainUNet.command(arguments)
        }
        if arguments.first == "train", arguments.count == 3, arguments[1] == "--out" {
            let model = try ErosionNetwork.trained.get()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(model).write(to: URL(fileURLWithPath: arguments[2]), options: .atomic)
            return try model.report(project: Project())
        }
        if arguments.first == "compare", (2...3).contains(arguments.count) {
            let model = try ErosionNetwork.load(arguments[1])
            let project = arguments.count == 3 ? try Project.read(Data(contentsOf: URL(fileURLWithPath: arguments[2]))) : Project()
            return try model.report(project: project)
        }
        guard let command = arguments.first, ["build", "generate", "hydro"].contains(command),
              let output = arguments.firstIndex(of: "--out"), output + 1 < arguments.count else {
            throw StudioError(verbatim:help)
        }
        let destination = URL(fileURLWithPath: arguments[output + 1])
        if command == "hydro" {
            guard output > 1 else { throw StudioError(verbatim:help) }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
            let map = try HeightMap(bytes: bytes, name: "height.r16")
            try TerrainWriter.stage(destination) { folder in
                let hydro = Drainage(map.samples, size: map.n)
                try TerrainWriter.hydro(hydro, to: folder)
            }
            return "Computed \(map.n)² integer drainage."
        }
        var project = Project()
        var i = 1
        var seen = Set<String>()
        if i < arguments.count && !arguments[i].hasPrefix("--") {
            guard command == "build" else { throw StudioError(verbatim:help) }
            let url = URL(fileURLWithPath:arguments[i])
            project = try importing(Data(contentsOf:url),named:url.lastPathComponent,into:project)
            i += 1
        }
        while i < arguments.count {
            guard i + 1 < arguments.count, seen.insert(arguments[i]).inserted,
                  !arguments[i+1].hasPrefix("--") else { throw StudioError(verbatim:help) }
            let value = arguments[i + 1]
            switch arguments[i] {
            case "--out": break
            case "--landform":
                guard project.input == nil, let shape = Landform(rawValue:value) else { throw StudioError(verbatim:help) }
                project.sourceLandform = shape
                project.name = shape.title
            case "--scale", "--warp", "--relief-m", "--erosion":
                let keys = ["--scale":"featureScale","--warp":"warp","--relief-m":"relief","--erosion":"iterations"]
                guard project.input == nil, let key = keys[arguments[i]],
                      let spec = (controls + layerControls).first(where: { $0.key == key }),
                      let number = Double(value), spec.range.contains(number),
                      key != "iterations" || Int(exactly:number) != nil else { throw StudioError(verbatim:help) }
                if number != spec.initial || controls.contains(where: { $0.key == key }) { project[key] = number }
            case "--size":
                guard let number = Int(value), let k = (6...11).first(where: { (1 << $0) + 1 == number }) else { throw StudioError(verbatim:help) }
                project["power"] = Double(k)
            case "--seed":
                guard let seed = Int(value), (0...999).contains(seed) else { throw StudioError(verbatim:help) }
                project["seed"] = Double(seed)
            default: throw StudioError(verbatim:help)
            }
            i += 2
        }
        if command == "generate" {
            guard seen.contains("--landform") else { throw StudioError(verbatim:help) }
            if destination.pathExtension.lowercased() == Studio.projectExtension {
                try project.encoded().write(to:destination,options:.withoutOverwriting)
                return "Saved \(destination.lastPathComponent)."
            }
            guard destination.pathExtension.lowercased() == "terrain",
                  !FileManager.default.fileExists(atPath:destination.path) else {
                throw StudioError("Choose a new .terrainproject file or .terrain folder.")
            }
        }
        try export(project, to: destination)
        return "Exported \(destination.lastPathComponent)."
    }
}
