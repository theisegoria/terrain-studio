import Foundation
import simd

/// A Hermite QEF locates dual vertices. Earlier recipes retain surface nets.
/// A separate, bounded dual grid joins four such vertices per sign change.
struct VolumeMesh {
    typealias I = VolumeField.I
    typealias V = SIMD3<Double>
    let positions: [SIMD3<Float>]
    let triangles: [UInt8:[UInt32]]
    var count: Int { triangles.values.reduce(0) { $0+$1.count/3 } }

    static func build(_ field: VolumeField) throws -> Self {
        let width = field.width, span = width-1
        let axes = [I(1,0,0),I(0,1,0),I(0,0,1)]
        var ids = [I:UInt32](), points = [SIMD3<Float>](), groups = [UInt8:[UInt32]]()
        struct Saddle: Hashable { let corner, diagonal: I }
        var saddles = [Saddle:UInt32]()
        var triangles = 0
        let limit = StudioError("Volume surface exceeds 900,000 triangles or vertices. Increase the cell size or reduce map size.")
        let edges = [(0,1),(2,3),(4,5),(6,7),(0,2),(1,3),(4,6),(5,7),(0,4),(1,5),(2,6),(3,7)]
        let corners = (0..<8).map { I($0&1,($0>>1)&1,$0>>2) }

        func vertex(_ lower: I) throws -> UInt32 {
            if let id = ids[lower] { return id }
            guard points.count < 900_000 else { throw limit }
            let samples = corners.map { field.sample(lower &+ $0).code }
            var sum = V.zero, count = 0
            var planes = HermiteCell()
            for (a,b) in edges where (samples[a] <= 0) != (samples[b] <= 0) {
                // Zero belongs to the solid. A half-quantum bias avoids duplicate
                // vertices at exact corners without changing any sign decision.
                let pa = V(corners[a]), pb = V(corners[b])
                let wa = max(0.5,Double(abs(samples[a])))
                let wb = max(0.5,Double(abs(samples[b])))
                let fraction = wa/(wa+wb)
                let crossing = pa+(pb-pa)*fraction
                sum += crossing
                if field.reconstruction == .dualContouring {
                    let initial = field.gradient(at:lower &+ corners[a])
                    let final = field.gradient(at:lower &+ corners[b])
                    planes.add(point:crossing,normal:initial+(final-initial)*fraction)
                }
                count += 1
            }
            guard count > 0 else { throw StudioError("Volume edge has no matching crossing cell.") }
            let centroid = sum/Double(count)
            let local = field.reconstruction == .dualContouring ? planes.vertex(around:centroid) : centroid
            var position = V(lower)+local
            // A one-cell ghost ring clips the open map neatly to its perimeter.
            position.x = max(0,min(Double(span),position.x))
            position.z = max(0,min(Double(span),position.z))
            let id = UInt32(points.count)
            points.append(SIMD3<Float>(position*field.spacing))
            ids[lower] = id
            return id
        }

        func edge(_ p: I, _ axis: Int) throws {
            let a = field.sample(p), b = field.sample(p &+ axes[axis])
            guard a.inside != b.inside else { return }
            let u = axes[(axis+1)%3], v = axes[(axis+2)%3]
            let i0 = try vertex(p &- u &- v), i1 = try vertex(p &- v)
            let i2 = try vertex(p), i3 = try vertex(p &- u)
            let mat: UInt8
            if a.material == 0 || b.material == 0 { mat = max(a.material,b.material) }
            else { mat = abs(a.code) <= abs(b.code) ? a.material : b.material }
            // Four sign changes around a lattice face would share one dual
            // edge between four triangles. Split the two paths consistently
            // around the two solid corners, even across material/brick seams.
            let ring = [i0,i1,i2,i3], offsets = [I.zero &- v,u,v,I.zero &- u]
            var polygon = [UInt32]()
            let q = p &+ axes[axis]
            for i in 0..<4 {
                polygon.append(ring[i])
                let side = offsets[i]
                let c = field.sample(p &+ side)
                guard c.inside != a.inside else { continue }
                let d = field.sample(q &+ side)
                guard d.inside != b.inside else { continue }
                let from = a.inside ? p:q
                let to = a.inside ? q:p
                let key = Saddle(corner:from,diagonal:to &- from &+ side)
                if let found = saddles[key] { polygon.append(found); continue }
                let w = max(0.5,Double(abs(a.inside ? a.code:b.code)))
                let first = w/(w+Double(a.inside ? b.code:a.code))
                let second = w/(w+Double(a.inside ? c.code:d.code))
                let middle = V(from)+(V(to &- from)*first+V(side)*second)*0.5
                let id = UInt32(points.count)
                points.append(SIMD3<Float>(middle*field.spacing))
                saddles[key] = id
                polygon.append(id)
            }
            if polygon.count == 4 {
                let indices = a.inside ? [i0,i1,i2,i0,i2,i3] : [i0,i3,i2,i0,i2,i1]
                groups[mat,default:[]].append(contentsOf:indices)
                triangles += 2
            } else {
                if !a.inside { polygon.reverse() }
                let middle = ring.reduce(SIMD3<Float>.zero) { $0+points[Int($1)] }*0.25
                let id = UInt32(points.count)
                points.append(middle)
                for i in polygon.indices {
                    groups[mat,default:[]].append(contentsOf:[id,polygon[i],polygon[(i+1)%polygon.count]])
                }
                triangles += polygon.count
            }
            guard triangles <= 900_000, points.count <= 900_000 else { throw limit }
        }

        // Every edge crossing the old height surface is considered once.
        // Follow the height transitions instead of scanning the full Y axis.
        for z in 0..<width {
            try Task.checkCancellation()
            for x in 0..<width {
                let i = z*width+x, y = field.levels[i]
                try edge(I(x,y,z),1)
                if x < span {
                    let next = field.levels[i+1]
                    for j in min(y,next)..<max(y,next) { try edge(I(x,j+1,z),0) }
                }
                if z < span {
                    let next = field.levels[i+width]
                    for j in min(y,next)..<max(y,next) { try edge(I(x,j+1,z),2) }
                }
            }
        }
        // New crossings whose previous signs agreed have exactly one changed
        // endpoint. Visiting just that endpoint prevents double emission, even
        // on a brick boundary or next to a constant-filled interior.
        for brick in field.bricks {
            try Task.checkCancellation()
            let start = VolumeField.origin(brick.index)
            for i in 0..<512 {
                let p = start &+ VolumeField.local(i)
                guard (0..<width).contains(p.x), (0..<width).contains(p.z) else { continue }
                let old = p.y <= field.levels[p.z*width+p.x]
                guard field.sample(p).inside != old else { continue }
                for axis in 0...2 {
                    for sign in [-1,1] {
                        var q = p
                        q[axis] += sign
                        guard (0..<width).contains(q.x), (0..<width).contains(q.z),
                              (q.y <= field.levels[q.z*width+q.x]) == old else { continue }
                        try edge(sign < 0 ? q:p,axis)
                    }
                }
            }
        }
        return Self(positions:points,triangles:groups)
    }

    private static let palette: [[Double]] = [
        [0.35,0.46,0.25,1],[0.58,0.44,0.32,1],[0.29,0.35,0.39,1],[0.72,0.64,0.49,1]
    ]

    static func color(_ slot: UInt8) -> [Double] {
        palette[slot == 0 ? 0 : 1+(Int(slot)-1)%3]
    }

    func gltf() throws -> Data {
        var lo = SIMD3<Float>(repeating:.greatestFiniteMagnitude)
        var hi = -lo
        var xyz = [UInt32]()
        xyz.reserveCapacity(positions.count*3)
        for p in positions {
            lo = simd_min(lo,p)
            hi = simd_max(hi,p)
            xyz.append(contentsOf:[p.x.bitPattern,p.y.bitPattern,p.z.bitPattern])
        }
        var buffer = TerrainWriter.binary(xyz)
        var views = [["buffer":0,"byteOffset":0,"byteLength":buffer.count,"target":34962]]
        var accessors: [[String:Any]] = [["bufferView":0,"componentType":5126,"count":positions.count,
            "type":"VEC3","min":[lo.x,lo.y,lo.z],"max":[hi.x,hi.y,hi.z]]]
        var primitives = [[String:Any]](), materials = [[String:Any]]()
        for slot in triangles.keys.sorted() {
            guard let indices = triangles[slot] else { continue }
            let color = Self.color(slot)
            let pbr: [String:Any] = ["baseColorFactor":color,"metallicFactor":0,"roughnessFactor":1]
            let index = views.count
            primitives.append(["attributes":["POSITION":0],"indices":index,"mode":4,"material":materials.count])
            materials.append(["name":"terrain-\(slot)","pbrMetallicRoughness":pbr,"extras":["materialSlot":Int(slot)]])
            accessors.append(["bufferView":index,"componentType":5125,"count":indices.count,"type":"SCALAR"])
            views.append(["buffer":0,"byteOffset":buffer.count,"byteLength":indices.count*4,"target":34963])
            buffer.append(TerrainWriter.binary(indices))
        }
        let object: [String:Any] = [
            "asset":["version":"2.0","generator":"Terrain Studio"],"scene":0,"scenes":[["nodes":[0]]],
            "nodes":[["mesh":0]],"meshes":[["primitives":primitives]],"materials":materials,
            "buffers":[["byteLength":buffer.count,"uri":"data:application/octet-stream;base64,"+buffer.base64EncodedString()]],
            "bufferViews":views,"accessors":accessors
        ]
        return try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys,.withoutEscapingSlashes])
    }
}

extension Engine {
    /// Full, uniformly scaled geometry. This deliberately uses the export path
    /// rather than a lower-resolution approximation of the constructive edits.
    public static func volumePreview(_ project: Project) throws -> Preview {
        try project.validateVolume()
        guard let stack = project.volume, !stack.active.isEmpty else {
            throw StudioError("Enable at least one volume layer.")
        }
        let size = (1 << Int(project["power"]))+1
        let terrain = try Landscape(project,size:size)
        let field = try VolumeField(heights:terrain.height,size:size,stack:stack)
        let surface = try VolumeMesh.build(field)
        let minY = surface.positions.lazy.map(\.y).min() ?? 0
        let maxY = surface.positions.lazy.map(\.y).max() ?? 0
        let span = Float(size-1)
        let scale = 2.15/max(span,maxY-minY)
        let center = SIMD3<Float>(span/2,(maxY+minY)/2,span/2)
        let points = surface.positions.map { ($0-center)*scale }
        var mesh = Mesh()
        for slot in surface.triangles.keys.sorted() {
            guard let ids = surface.triangles[slot] else { continue }
            let rgba = VolumeMesh.color(slot)
            let rgb = SIMD3<Float>(Float(rgba[0]),Float(rgba[1]),Float(rgba[2]))
            for i in stride(from:0,to:ids.count,by:3) {
                if i%12_288 == 0 { try Task.checkCancellation() }
                mesh.triangle(points[Int(ids[i])],points[Int(ids[i+1])],points[Int(ids[i+2])],rgb)
            }
        }
        let metrics = [("Full","\(size) × \(size)"),("Export","\(size)²"),
            ("Peak",String(format:"%.1f m",Double(terrain.height.max() ?? 0)/100)),
            ("River reaches",String(terrain.water.rivers(threshold:terrain.threshold).count)),
            ("Volume layers",String(stack.active.count)),("Cell size","\(stack.spacing) m"),
            ("Bricks",String(field.bricks.count)),("Triangles",String(surface.count)),
            ("Materials",String(surface.triangles.count))]
        let profile = (0..<size).map { Float(terrain.height[$0*size+size/2])/100 }
        var view = Preview(mesh:mesh,metrics:metrics,curves:[profile],labels:["Eroded · m"])
        // The brush pad is still the height-field authoring surface.
        let step = max(1,(size-1)/128), n = (size-1)/step+1
        view.mapColors = (0..<(n*n)).map { i in
            let j = ((i/n)*size+i%n)*step
            let t = Float(terrain.height[j])/(Float(terrain.relief)*100)
            return SIMD3<Float>(0.21,0.38,0.12)+SIMD3<Float>(0.34,0.24,0.17)*t
        }
        return view
    }
}
