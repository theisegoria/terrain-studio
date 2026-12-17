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
