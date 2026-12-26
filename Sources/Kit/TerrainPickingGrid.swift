import Foundation
import simd

/// The same orbit camera is used by the Metal viewport and the picking ray.
public struct TerrainCamera: Sendable, Equatable {
    public var yaw: Double
    public var pitch: Double
    public var zoom: Double

    public init(yaw: Double = Studio.yaw, pitch: Double = Studio.pitch, zoom: Double = 1) {
        self.yaw = yaw
        self.pitch = pitch
        self.zoom = zoom
    }

    private func inverseRotate(_ p: SIMD3<Double>) -> SIMD3<Double> {
        let y = cos(pitch)*p.y + sin(pitch)*p.z
        let z = cos(pitch)*p.z - sin(pitch)*p.y
        return SIMD3(cos(yaw)*p.x - sin(yaw)*z, y, sin(yaw)*p.x + cos(yaw)*z)
    }

    /// Screen coordinates are fractions measured from the top left. At view
    /// depth z the inverse of sceneVertex scales x and y by (1 - 0.105*z).
    fileprivate func ray(_ point: SIMD2<Double>, aspect: Double) -> (SIMD3<Double>, SIMD3<Double>)? {
        guard (0...1).contains(point.x), (0...1).contains(point.y),
              aspect > 0, aspect.isFinite, zoom > 0, zoom.isFinite, yaw.isFinite, pitch.isFinite else { return nil }
        let scale = min(0.78, 0.61*aspect)*zoom
        let x = (2*point.x - 1)*aspect/scale, y = (1 - 2*point.y)/scale
        guard x.isFinite, y.isFinite else { return nil }
        // Metal clips at 0 <= 0.5 - 0.18*z <= 1 - 0.105*z.
        let near = 0.5/0.18
        let start = inverseRotate(SIMD3(x*(1-0.105*near), y*(1-0.105*near), near))
        let direction = inverseRotate(SIMD3(0.105*x, 0.105*y, -1))
        return (start,direction)
    }
}

/// A single press produces at most one normalized BrushLayer path. Interpolate
/// fast pointer movements in screen space before picking. Never join two sides
/// of a gap in the silhouette or bridge a distant, newly exposed hillside.
public struct TerrainStroke: Sendable {
    public private(set) var path: [SIMD2<Double>] = []
    public private(set) var stopped = false
    private var previousScreen: SIMD2<Double>?
    private var lastHit: SIMD2<Double>?
    private let spacing = 0.003

    public init() {}

    /// Map and surface drags share the document's 256-point limit. Keep the
    /// press and latest hit. At capacity, discard the point whose removal
    /// changes its local path least. Distance to the finite segment preserves
    /// a reversal even when all three points lie on a straight line.
    public static func append(_ point: SIMD2<Double>, to path: inout [SIMD2<Double>]) {
        path.append(point)
        guard path.count > 256 else { return }
        var remove = 1, minimum = Double.infinity
        for i in 1..<(path.count - 1) {
            let a = path[i-1], ab = path[i+1] - a, ap = path[i] - a
            let t = min(1,max(0,simd_dot(ap,ab)/max(1e-18,simd_length_squared(ab))))
            let error = simd_length_squared(ap - t * ab)
            if error < minimum {
                remove = i
                minimum = error
                if minimum == 0 { break }
            }
        }
        path.remove(at: remove)
    }

    public mutating func extend(to screen: SIMD2<Double>, on surface: TerrainPickingGrid, aspect: Double,
                                camera: TerrainCamera, final: Bool = false) {
        guard !stopped else { return }
        let start = previousScreen ?? screen
        let delta = screen-start
        let length = simd_length(SIMD2(delta.x*aspect,delta.y))
        guard length.isFinite else { stopped = true; return }
        let steps = Int(max(1,min(512,ceil(length*384))))
        previousScreen = screen
        for s in 1...steps {
            let p = start+delta*(Double(s)/Double(steps))
            guard let hit = surface.hit(at:p,aspect:aspect,camera:camera),
                  lastHit.map({ simd_distance($0,hit) <= max(0.04,2/Double(surface.cells)) }) ?? true else {
                stopped = true
                return
            }
            lastHit = hit
            if let prior = path.last {
                let distance = simd_distance(prior,hit)
                if distance < 1e-10 || (distance < spacing && !(final && s == steps)) { continue }
            }
            Self.append(hit, to: &path)
        }
    }
}

/// Regular, decimated grid used to emit the two triangles in each tile of
/// the visible surface. Rivers and scatter markers are decorations. A brush
/// on a lake edits the underlying map at that point on the water plane.
public struct TerrainPickingGrid: Sendable {
    public static let span: Float = 2.15
    /// Number of visible cells along either axis, excluding the shared outer vertex.
    public let cells: Int
    let points: [SIMD3<Float>]
    public var vertexCount: Int { 6*cells*cells }

    init(cells: Int, point: (Int,Int) -> SIMD3<Float>) {
        self.cells = cells
        var samples = [SIMD3<Float>]()
        samples.reserveCapacity((cells+1)*(cells+1))
        for z in 0...cells {
            for x in 0...cells { samples.append(point(x,z)) }
        }
        points = samples
    }

    /// Walk grid cells front to back. At most 2*N+1 visits, including on a
    /// near-horizontal ray. Each half-cell is a plane with a shared diagonal.
    public func hit(at screen: SIMD2<Double>, aspect: Double, camera: TerrainCamera) -> SIMD2<Double>? {
        guard let (origin, direction) = camera.ray(screen,aspect:aspect) else { return nil }
        let n = Double(cells), scale = n/Double(Self.span)
        let o = SIMD2(origin.x,origin.z)*scale + SIMD2(repeating:n*0.5)
        let d = SIMD2(direction.x,direction.z)*scale
        var entry = 0.0, exit = 0.5/0.18 + 0.5/(0.18 - 0.105)
        let epsilon = 1e-8
        for axis in 0..<2 {
            guard o[axis].isFinite, d[axis].isFinite else { return nil }
            if abs(d[axis]) < 1e-14 {
                guard o[axis] >= -epsilon && o[axis] <= n+epsilon else { return nil }
            } else {
                let a = -o[axis]/d[axis], b = (n-o[axis])/d[axis]
                entry = max(entry,min(a,b))
                exit = min(exit,max(a,b))
            }
        }
        guard entry <= exit + epsilon else { return nil }
        let first = o + d*entry
        func cell(_ v: Double) -> Int { min(cells-1, max(0,Int(floor(min(n,max(0,v)))))) }
        var x = cell(first.x), z = cell(first.y)
        let sx = d.x < 0 ? -1 : 1, sz = d.y < 0 ? -1 : 1
        func crossing(_ cell: Int, _ a: Double, _ b: Double) -> Double {
            if abs(b) < 1e-14 { return .infinity }
            return (Double(b > 0 ? cell+1 : cell) - a) / b
        }
        for _ in 0...(2*cells) {
            guard x >= 0 && x < cells && z >= 0 && z < cells else { break }
            let tx = crossing(x,o.x,d.x), tz = crossing(z,o.y,d.y)
            let end = min(exit,tx,tz)
            let index = z*(cells+1) + x
            let a = Double(points[index].y), b = Double(points[index+1].y)
            let c = Double(points[index+cells+1].y), e = Double(points[index+cells+2].y)
            let local = o - SIMD2(Double(x),Double(z))
            func intersect(_ base: Double, _ gradient: SIMD2<Double>, upper: Bool) -> Double {
                let slope = direction.y - simd_dot(gradient,d)
                guard abs(slope) > 1e-14 else { return .infinity }
                let t = (base + simd_dot(gradient,local) - origin.y) / slope
                guard t >= entry-epsilon && t <= end+epsilon else { return .infinity }
                let v = local + d*t
                guard upper ? v.x+v.y >= 1-epsilon : v.x+v.y <= 1+epsilon else { return .infinity }
                return t
            }
            let t = min(intersect(a,SIMD2(b-a,c-a),upper:false),
                        intersect(b+c-e,SIMD2(e-c,e-b),upper:true))
            if t.isFinite {
                let uv = (o+d*t)/n
                return SIMD2(min(1,max(0,uv.x)),min(1,max(0,uv.y)))
            }
            if end >= exit { break }
            if tx <= tz { x += sx }
            if tz <= tx { z += sz }
            entry = end
        }
        return nil
    }
}
