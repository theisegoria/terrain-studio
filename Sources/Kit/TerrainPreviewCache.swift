import Foundation

/// Ground and cave previews need the count, never the exported coordinate lists.
/// Keep origins in grid order so the flow overlay draws exactly the same edges.
struct TerrainPreviewSummary: Sendable {
    let peak: UInt16
    let riverOrigins: [UInt32]
    let reaches: Int
    let mapStep, mapSide: Int
    let mapFlow: [Bool]

    init(_ map: Landscape) throws {
        try Task.checkCancellation()
        var highest: UInt16 = 0
        var origins = [UInt32]()
        var incoming = [UInt8](repeating: 0, count: map.height.count)
        // MapDrag uses normalized coordinates across the entire image. Bin all
        // river samples into those pixels, including the last row and column.
        // Reading just the terrain colour sample would miss subpixel channels.
        let span = map.n - 1, step = max(1, span / 128), side = span / step + 1
        let pixel = (0..<map.n).map { min(side - 1, $0 * side / span) }
        var flow = [Bool](repeating: false, count: side * side)
        for i in map.height.indices {
            if i.isMultiple(of: 16_384) { try Task.checkCancellation() }
            highest = max(highest, map.height[i])
            guard map.water.area[i] >= map.threshold else { continue }
            flow[pixel[i / map.n] * side + pixel[i % map.n]] = true
            guard let j = map.water.downstream(i) else { continue }
            origins.append(UInt32(i))
            incoming[j] += 1
        }
        // A reach starts at a source or a confluence with an outgoing edge.
        // Unlike the export path we need not walk it to the next junction.
        var count = 0
        for (offset, i) in origins.enumerated() {
            if offset.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if incoming[Int(i)] != 1 { count += 1 }
        }
        peak = highest
        riverOrigins = origins
        reaches = count
        mapStep = step
        mapSide = side
        mapFlow = flow
    }
}

/// One completed solve per editor. All storage is copy-on-write. Work on a copy
/// in the background and publish it together with the frame only on success.
public struct TerrainPreviewCache: Sendable {
    public private(set) var scatter = ScatterPreviewCache()
    private let patchBudget: Int
    private var previous: Solve?
    private var summary: TerrainPreviewSummary?
    private var scatterCurrent = false

    public init() { self.init(patchBudget: 16 * 1024 * 1024) }
    init(patchBudget: Int) { self.patchBudget = max(0, patchBudget) }

    struct Reuse: Sendable {
        var base = false
        var strokes = 0
        var restored = 0
        var runoff = false
        var landscape = false
        var summary = false
        var water = false
    }

    private(set) var reused = Reuse()
    var patchBytes: Int { previous?.journal.bytes ?? 0 }

    mutating func placement(_ map: Landscape, water: TransientWater?, layers: [ScatterLayer]) throws -> [ScatterResult] {
        let result = try Scatter.update(map, water: water, layers: layers, cache: &scatter,
                                        unchangedGroundAndWater: scatterCurrent)
        scatterCurrent = true
        return result
    }

    private struct Solve: Sendable {
        let source: TerrainSource
        let base: TerrainSurface
        let layers: [BrushLayer]
        let journal: BrushJournal
        let settings: ErosionSettings
        let runoff: [UInt32]?
        let map: Landscape
        let water: TransientWater?
        let rain: Double
    }

    /// Solve-only callers do not need to build a display index.
    mutating func prepareFrame(_ project: Project, size: Int, learned: Bool = false,
                               includeWater: Bool = true) throws -> (Landscape, TransientWater?, TerrainPreviewSummary) {
        let (map, water) = try prepare(project, size: size, learned: learned, includeWater: includeWater)
        if let summary {
            reused.summary = true
            return (map, water, summary)
        }
        let index = try TerrainPreviewSummary(map)
        summary = index
        return (map, water, index)
    }

    /// The editor has exactly one immutable, process-local U-Net. Training and
    /// externally supplied models run through the independent cold path.
    mutating func prepare(_ project: Project, size: Int, learned: Bool = false,
                          includeWater: Bool = true) throws -> (Landscape, TransientWater?) {
        try Task.checkCancellation()
        let source = try TerrainSource(project, size: size)
        let layers = project.brushes ?? []
        try BrushLayer.validate(layers)
        let settings = ErosionSettings(project, learned: learned)
        let old = previous?.source == source ? previous : nil
        var reuse = Reuse()
        reuse.base = old != nil
        let base = try old?.base ?? source.generate()
        var surface = base
        var journal = BrushJournal(budget: patchBudget)
        var runoff: [UInt32]?
        var unchanged = false
        if let old {
            var common = 0
            while common < min(old.layers.count, layers.count), old.layers[common] == layers[common] { common += 1 }
            let rewind = old.layers.count - common
            // The retained patches form a consecutive suffix. If the edit is
            // older than that suffix, replay from the cached, unpainted base.
            if rewind <= old.journal.count {
                surface.height = old.map.original
                surface.protected = old.map.protected
                journal = old.journal
                for _ in 0..<rewind {
                    try Task.checkCancellation()
                    journal.rewind(&surface)
                }
                reuse.strokes = common
                reuse.restored = rewind
                unchanged = rewind == 0 && common == layers.count
                if unchanged {
                    // With erosion bypassed the output drainage is already
                    // the painted input's drainage. Share its area on restart.
                    runoff = old.settings.skipsErosion ? old.map.water.area : old.runoff
                }
            }
        }
        for layer in layers.dropFirst(reuse.strokes) {
            try Task.checkCancellation()
            let bounds = try layer.bounds(size: size)
            journal.record(layer, bounds: bounds, before: surface)
            try surface.apply(layer, bounds: bounds)
        }

        let map: Landscape
        if let old, unchanged, settings == old.settings || (settings.skipsErosion && old.settings.skipsErosion) {
            reuse.landscape = true
            map = old.map.updatingMetadata(project)
        } else {
            reuse.runoff = runoff != nil && settings.needsRunoff
            let model = learned ? try TerrainUNet.cached.get() : nil
            map = try Landscape(project, surface: surface, settings: settings, model: model, runoff: &runoff)
        }

        let rain = project["waterRain"]
        var water: TransientWater?
        if includeWater && project["waterEnabled"] == 1 {
            if let old, reuse.landscape, old.map.threshold == map.threshold,
               let saved = old.water, Double(saved.ticks) == project["waterTicks"], old.rain == rain {
                reuse.water = true
                water = saved
            } else {
                water = try TransientWater(map, project: project)
            }
        }
        try Task.checkCancellation()
        // A volume frame can come between two ground frames without running
        // placement. Invalidate eagerly and let the next ground frame refill it.
        let drainageChanged = !reuse.landscape || old?.map.threshold != map.threshold
        if drainageChanged { summary = nil }
        if drainageChanged || !reuse.water && (water != nil || old?.water != nil) {
            scatterCurrent = false
        }
        previous = Solve(source: source, base: base, layers: layers, journal: journal,
                         settings: settings, runoff: runoff, map: map, water: water, rain: rain)
        reused = reuse
        return (map, water)
    }
}

/// An edit affects either the protection mask or the height field. Only save
/// the affected channel inside its bounds. Reversing in stack order also
/// restores overlapping strokes and the original neighbours used by Smooth.
private struct BrushJournal: Sendable {
    private struct Patch: Sendable {
        let bounds: BrushLayer.Bounds
        let heights: [UInt16]
        let protection: [Bool]

        var bytes: Int {
            bounds.bytes + heights.capacity * MemoryLayout<UInt16>.stride + protection.capacity * MemoryLayout<Bool>.stride
        }

        init(_ layer: BrushLayer, bounds: BrushLayer.Bounds, before surface: TerrainSurface) {
            self.bounds = bounds
            func copy<T>(_ field: [T]) -> [T] {
                var samples = [T]()
                samples.reserveCapacity(bounds.count)
                for row in bounds.z {
                    let x = bounds.row(row).x
                    let start = row * surface.n + x.lowerBound
                    samples.append(contentsOf: field[start..<(start + x.count)])
                }
                return samples
            }
            heights = layer.kind == .protect ? [] : copy(surface.height)
            protection = layer.kind == .protect ? copy(surface.protected) : []
        }

        func restore(_ surface: inout TerrainSurface) {
            let n = surface.n
            func write<T>(_ samples: [T], into field: inout [T]) {
                guard !samples.isEmpty else { return }
                for row in bounds.z {
                    let slice = bounds.row(row)
                    let x = slice.x, i = slice.offset
                    let start = row * n + x.lowerBound
                    field.replaceSubrange(start..<(start + x.count), with: samples[i..<(i + x.count)])
                }
            }
            write(heights, into: &surface.height)
            write(protection, into: &surface.protected)
        }
    }

    let budget: Int
    private(set) var bytes = 0
    private var patches = [Patch]()
    var count: Int { patches.count }

    init(budget: Int) { self.budget = budget }

    mutating func record(_ layer: BrushLayer, bounds: BrushLayer.Bounds, before surface: TerrainSurface) {
        let patch = Patch(layer, bounds: bounds, before: surface)
        patches.append(patch)
        bytes += patch.bytes
        while bytes > budget { bytes -= patches.removeFirst().bytes }
    }

    mutating func rewind(_ surface: inout TerrainSurface) {
        let patch = patches.removeLast()
        patch.restore(&surface)
        bytes -= patch.bytes
    }
}
