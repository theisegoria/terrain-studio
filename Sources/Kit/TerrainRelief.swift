import simd

/// Display data at each visible grid point. The original triangle vertices
/// remain the single source of positions, picking and diagnostic colours.
public struct TerrainRelief: Sendable {
    public let side: Int
    public var vertexCount: Int { (side-1)*(side-1)*6 }
    /// Two 8-byte textures, at most 257 × 257 × 16 bytes combined.
    public let normalLight: [SIMD4<Float16>]
    /// Ground centimetres, moisture byte, original depth units, protection.
    /// Keep the ground and depth separate. Their sum can exceed UInt16.max.
    public let material: [SIMD4<UInt16>]
    public let groundScale: Float
    public let millimetresPerDepthUnit: Float

    /// An estimate across a visible triangle and a separate, unmodified
    /// depth at the nearest visible vertex. Both depths are in millimetres.
    public struct Reading: Equatable, Sendable {
        public let depthMM: Double
        public let nearestDepthMM: Int
        /// Coordinates on this preview's visible grid, including the last row and column.
        public let nearestVertex: SIMD2<Int>
    }

    /// Uses the same b–c diagonal as the rasterizer. The grid may have
    /// fewer points than the solver, so the nearest sample is kept distinct
    /// from the interpolated depth and from full-resolution export data.
    public func reading(at point: SIMD2<Double>) -> Reading? {
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        let p = point * Double(side-1)
        let x = min(Int(p.x),side-2), z = min(Int(p.y),side-2)
        let u = p.x-Double(x), v = p.y-Double(z)
        let i = z*side+x
        let unit = Double(millimetresPerDepthUnit)
        let diagonal = u+v
        let second = diagonal > 1
        let a = material[second ? i+side+1 : i], b = material[i+1], c = material[i+side]
        let weights = second ? SIMD3(diagonal-1,1-v,1-u) : SIMD3(1-diagonal,u,v)
        let ground = SIMD3(Double(a.x),Double(b.x),Double(c.x)) * 10
        let depth = SIMD3(Double(a.z),Double(b.z),Double(c.z)) * unit
        var wet = 0.0, level = 0.0
        for j in 0..<3 where depth[j] > 0 {
            wet += weights[j]
            level += weights[j] * (ground[j] + depth[j])
        }
        var amount = simd_dot(weights,depth)
        if wet > 0 {
            // Only a bank rising above the local pool cuts the interpolated
            // column short. At a downhill spill the column tapers to zero.
            let surface = level / wet
            for j in 0..<3 where depth[j] == 0 {
                amount -= weights[j] * max(0,ground[j]-surface)
            }
        }
        let nearest = SIMD2(Int(p.x.rounded()),Int(p.y.rounded()))
        let column = material[nearest.y*side+nearest.x]
        return Reading(depthMM:max(0,amount),nearestDepthMM:Int(column.z) * Int(unit),nearestVertex:nearest)
    }

    init(_ grid: TerrainPickingGrid, map: Landscape, water: TransientWater?, protection: Bool) throws {
        let cells = grid.cells, side = cells+1, stride = (map.n-1)/cells
        let spacing = TerrainPickingGrid.span / Float(cells)
        let points = grid.points
        var normals = [SIMD4<Float16>](), materials = [SIMD4<UInt16>]()
        normals.reserveCapacity(side*side)
        materials.reserveCapacity(side*side)
        for z in 0...cells {
            try Task.checkCancellation()
            for x in 0...cells {
                let i = z*side+x, index = (z*map.n+x)*stride
                let west = max(0,x-1), east = min(cells,x+1)
                let north = max(0,z-1), south = min(cells,z+1)
                let l = points[z*side+west].y, r = points[z*side+east].y
                let u = points[north*side+x].y, d = points[south*side+x].y
                let nw = points[north*side+west].y, ne = points[north*side+east].y
                let sw = points[south*side+west].y, se = points[south*side+east].y
                let dx = (6*(l-r)+(nw-ne)+(sw-se)) / (8*spacing*Float(east-west))
                let dz = (6*(u-d)+(nw-sw)+(ne-se)) / (8*spacing*Float(south-north))
                let normal = simd_normalize(SIMD3<Float>(dx,1,dz))
                let y = points[i].y

                // Sample the skyline toward the fixed north-west key light.
                // Include a short-range valley term. All distances are in
                // the same display space as the mesh, including its relief.
                var horizon: Float = 0
                var offset = 2
                while offset <= min(x,cells/4), offset/2 <= z {
                    let rise = points[(z-offset/2)*side+x-offset].y - y
                    horizon = max(horizon,rise/(spacing*Float(offset)*1.118034))
                    offset *= 2
                }
                let valley = max(0,(l+r+u+d-4*y)/(4*spacing))
                let shelter = min(1,max(0,(horizon-0.48)/0.85))
                let light = 1 - 0.42*shelter*shelter*(3-2*shelter) - 0.2*min(1,valley)
                let ground = map.height[index]
                let depth = water?.depth[index] ?? (max(ground,map.water.level[index])-ground)
                let moisture = UInt16(map.wetness(at:index))
                let protected = protection && map.protected[index]
                normals.append(SIMD4(Float16(normal.x),Float16(normal.y),Float16(normal.z),Float16(light)))
                materials.append(SIMD4(ground,moisture,depth,protected ? 1 : 0))
            }
        }
        self.side = side
        groundScale = 1/(100*Float(map.relief))
        millimetresPerDepthUnit = water == nil ? 10 : 1
        self.normalLight = normals
        self.material = materials
    }
}
