import Foundation
internal import TerrainWater

/// Optional, versioned mapping beyond a north-up origin. Readers that do not
/// know `version` must reject the reference rather than ignore the rotation.
public struct GridTransform: Codable, Sendable, Equatable {
    public var version = 1
    /// Bearing of grid north (−Z), in degrees clockwise from projected north.
    public var rotationDeg: Double?
    /// WGS 84 UTM zone of the projected frame, 1 through 60.
    public var utmZone: Int?
    public var southern: Bool?
    public init(rotationDeg: Double? = nil, utmZone: Int? = nil, southern: Bool? = nil) {
        self.rotationDeg = rotationDeg
        self.utmZone = utmZone
        self.southern = southern
    }
}

/// WGS 84 degrees with the projection's point scale and grid convergence.
public struct GridPlace: Sendable, Equatable {
    public let latitudeDeg, longitudeDeg, scale, convergenceDeg: Double
}

/// Position of sample (0,0) and elevation of local Y=0, all in metres.
/// Coordinates remain in the caller's projected metre frame.
public struct GridReference: Codable, Sendable, Equatable {
    public var eastingM: Double
    public var northingM: Double
    public var datumM: Double
    public var transform: GridTransform?
    public init(eastingM: Double = 0, northingM: Double = 0, datumM: Double = 0, transform: GridTransform? = nil) {
        self.eastingM = eastingM
        self.northingM = northingM
        self.datumM = datumM
        self.transform = transform
    }

    /// The same frame the C99 hosts use, so every tool shares one implementation.
    private var frame: terrain_grid_frame {
        terrain_grid_frame(easting_m:eastingM,northing_m:northingM,datum_m:datumM,
            rotation_deg:transform?.rotationDeg ?? 0,utm_zone:Int32(transform?.utmZone ?? 0),
            south:transform?.southern == true ? 1 : 0)
    }

    public func validate() throws {
        guard abs(eastingM) <= 1e9, abs(northingM) <= 1e9, abs(datumM) <= 1e6 else {
            throw StudioError("Check the reference easting, northing and elevation in metres.")
        }
        guard let transform else { return }
        guard transform.version == 1 else {
            throw StudioError("This grid transform needs a newer version of Terrain Studio.")
        }
        guard (1...60).contains(transform.utmZone ?? 1), transform.southern == nil || transform.utmZone != nil else {
            throw StudioError("Use a UTM zone from 1 through 60. A hemisphere needs a zone.")
        }
        var frame = frame
        guard terrain_grid_valid(&frame) != 0 else {
            throw StudioError("Use a grid rotation greater than −360° and less than 360°.")
        }
    }

    /// Easting, elevation and northing in metres.
    public func coordinate(x: Int, z: Int, heightCM: UInt16) -> SIMD3<Double> {
        coordinate(x:Double(x),z:Double(z),heightCM:Double(heightCM))
    }

    /// Easting, elevation and northing of a fractional grid position.
    public func coordinate(x: Double, z: Double, heightCM: Double) -> SIMD3<Double> {
        var frame = frame
        var out = (0.0,0.0,0.0)
        withUnsafeMutablePointer(to:&out) {
            $0.withMemoryRebound(to:Double.self,capacity:3) {
                terrain_grid_to_projected(&frame,x,z,heightCM,$0)
            }
        }
        return SIMD3(out.0,out.2,out.1)
    }

    /// Fractional grid X and Z of a projected position.
    public func position(eastingM: Double, northingM: Double) -> SIMD2<Double> {
        var frame = frame
        var out = (0.0,0.0)
        withUnsafeMutablePointer(to:&out) {
            $0.withMemoryRebound(to:Double.self,capacity:2) {
                terrain_grid_from_projected(&frame,eastingM,northingM,$0)
            }
        }
        return SIMD2(out.0,out.1)
    }

    /// Nearest sample on a grid of the given side, or nil outside it.
    public func cell(eastingM: Double, northingM: Double, side: Int) -> (x: Int, z: Int)? {
        var frame = frame
        var x: Int32 = 0, z: Int32 = 0
        guard eastingM.isFinite, northingM.isFinite,
              terrain_grid_cell(&frame,Int32(side),eastingM,northingM,&x,&z) != 0 else { return nil }
        return (Int(x),Int(z))
    }

    /// Latitude and longitude of a grid position. Needs a UTM zone inside its window.
    public func place(x: Double, z: Double) -> GridPlace? {
        var frame = frame
        var g = terrain_grid_geodetic()
        guard terrain_grid_to_geodetic(&frame,x,z,&g) != 0 else { return nil }
        return GridPlace(latitudeDeg:g.latitude_deg,longitudeDeg:g.longitude_deg,scale:g.scale,
            convergenceDeg:g.convergence_deg)
    }

    /// Fractional grid X and Z of a latitude and longitude in degrees.
    public func position(latitudeDeg: Double, longitudeDeg: Double) -> SIMD2<Double>? {
        var frame = frame
        var out = (0.0,0.0)
        let found = withUnsafeMutablePointer(to:&out) {
            $0.withMemoryRebound(to:Double.self,capacity:2) {
                terrain_grid_from_geodetic(&frame,latitudeDeg,longitudeDeg,$0)
            }
        }
        return found != 0 ? SIMD2(out.0,out.1) : nil
    }
}

extension Project {
    public var usesCentimetres: Bool { inputName?.lowercased().hasSuffix(".u16") == true }

    func validateHeightInput() throws {
        guard (0.5...2.0).contains(self["featureScale"]), (0...1).contains(self["warp"]),
              input == nil || (landform == nil && self["featureScale"] == 1 && self["warp"] == 0) else {
            throw StudioError("Landform controls apply only to a procedural map.")
        }
        if usesCentimetres {
            guard let power = Int(exactly:self["power"]), (6...11).contains(power),
                  input?.count == 2*((1<<power)+1)*((1<<power)+1) else {
                throw StudioError("Keep the native resolution of a centimetre map. Import a new height.u16 to change it.")
            }
        }
        if let gridReference {
            guard usesCentimetres else { throw StudioError("A grid reference needs a centimetre height source.") }
            try gridReference.validate()
        }
    }
}

extension Engine {
    private static func numbers(_ text: String, count: Int) throws -> [Double] {
        let fields = text.split(separator:",",omittingEmptySubsequences:false)
        let values = fields.compactMap { Double($0) }
        guard fields.count == count, values.count == count, values.allSatisfy(\.isFinite) else { throw StudioError(verbatim:help) }
        return values
    }

    static func heightCommand(_ args: [String]) throws -> String {
        guard args.count >= 4, args.count.isMultiple(of:2), args[1].lowercased().hasSuffix(".u16") else {
            throw StudioError(verbatim:help)
        }
        var output: String?, origin: [Double]?, transform = GridTransform(), seen = Set<String>()
        for i in stride(from:2,to:args.count,by:2) {
            let value = args[i+1]
            guard seen.insert(args[i]).inserted else { throw StudioError(verbatim:help) }
            switch args[i] {
            case "--out": output = value
            case "--origin-m": origin = try numbers(value,count:3)
            case "--rotation-deg": transform.rotationDeg = try numbers(value,count:1)[0]
            case "--utm-zone":
                guard let hemisphere = value.last, "NnSs".contains(hemisphere),
                      let zone = Int(value.dropLast()), (1...60).contains(zone) else { throw StudioError(verbatim:help) }
                transform.utmZone = zone
                transform.southern = hemisphere.lowercased() == "s"
            default: throw StudioError(verbatim:help)
            }
        }
        guard let output, output.lowercased().hasSuffix("."+Studio.projectExtension),
              origin != nil || transform == GridTransform() else { throw StudioError(verbatim:help) }
        let url = URL(fileURLWithPath:args[1])
        var p = try importing(Data(contentsOf:url),named:url.lastPathComponent,into:Project())
        if let origin {
            p.gridReference = GridReference(eastingM:origin[0],northingM:origin[1],datumM:origin[2],
                transform:transform == GridTransform() ? nil : transform)
        }
        try p.encoded().write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        return "Saved \((1<<Int(p["power"]))+1)² centimetre heights at one metre spacing."
    }

    private struct Location: Encodable {
        var gridX, gridZ, eastingM, northingM: Double
        var inside: Bool
        var cellX, cellZ: Int?
        var elevationM, latitudeDeg, longitudeDeg, pointScale, convergenceDeg, gridNorthBearingDeg: Double?
    }

    /// A terrain folder stores centimetres directly. A maps folder stores the
    /// same samples stretched over a 16-bit range. Identify them by manifest,
    /// since the save panel allows arbitrary folder names.
    private struct ExportGrid {
        let reference: GridReference?
        let side: Int
        let raster: URL
        let scale: EngineExport.Scale?

        init(_ folder: URL) throws {
            struct Header: Decodable {
                let format: String
                let version: Int
                let gridReference: GridReference?
            }
            let data = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
            let decoder = JSONDecoder()
            let header = try decoder.decode(Header.self, from: data)
            reference = header.gridReference
            if header.format == "terrain-maps" {
                struct Maps: Decodable {
                    struct Height: Decodable {
                        let raw, rawByteOrder: String
                        let bits: Int
                        let minimumMeters, maximumMeters, metersPerStep: Double
                    }
                    let samplesPerSide, spacingMeters, sizeMeters: Int
                    let height: Height
                }
                let maps = try decoder.decode(Maps.self, from: data)
                let h = maps.height
                guard header.version == 1, (2...4097).contains(maps.samplesPerSide),
                      maps.spacingMeters == 1, maps.sizeMeters == maps.samplesPerSide - 1,
                      h.raw == "height.r16", h.rawByteOrder == "little", h.bits == 16,
                      let scale = EngineExport.Scale(minimumMeters: h.minimumMeters, maximumMeters: h.maximumMeters,
                                                    metersPerStep: h.metersPerStep) else {
                    throw StudioError("Check the heightmap size, scale and raw format in the maps manifest.")
                }
                side = maps.samplesPerSide
                raster = folder.appendingPathComponent("height.r16")
                self.scale = scale
            } else {
                struct Terrain: Decodable { let width, height: Int }
                let terrain = try decoder.decode(Terrain.self, from: data)
                guard header.format == "terrain", header.version == 1, (2...4097).contains(terrain.width),
                      terrain.height == terrain.width else {
                    throw StudioError("Expected a terrain bundle with square centimetre heights.")
                }
                side = terrain.width
                raster = folder.appendingPathComponent("height.u16")
                scale = nil
            }
            let info = try raster.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, info.fileSize == 2 * side * side else {
                throw StudioError("Incorrect raster length for \(raster.lastPathComponent)")
            }
        }

        /// Locating one cell need not load or rescale every height on a large grid.
        func height(at index: Int) throws -> UInt16 {
            let file = try FileHandle(forReadingFrom: raster)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(2 * index))
            guard let bytes = try file.read(upToCount: 2), bytes.count == 2 else {
                throw StudioError("Incorrect raster length for \(raster.lastPathComponent)")
            }
            let value = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
            guard let scale else { return value }
            guard let cm = scale.centimetres(value) else {
                throw StudioError("The height sample does not match the exported scale.")
            }
            return cm
        }
    }

    /// Convert between samples, projected metres and WGS 84 degrees with the saved reference.
    static func locateCommand(_ args: [String]) throws -> String {
        guard args.count == 4 else { throw StudioError(verbatim:help) }
        let url = URL(fileURLWithPath:args[1])
        let reference: GridReference?, height: (Int) throws -> UInt16, n: Int
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
            let grid = try ExportGrid(url)
            reference = grid.reference
            n = grid.side
            height = grid.height(at:)
        } else {
            let project = try Project.read(Data(contentsOf:url))
            n = (1<<Int(project["power"]))+1
            reference = project.gridReference
            let heights = reference == nil ? [] : try Landscape(project,size:n).height
            height = { heights[$0] }
        }
        guard let reference else { throw StudioError("This map has no grid reference. Import it with --origin-m.") }
        try reference.validate()
        let position: SIMD2<Double>
        switch args[2] {
        case "--cell":
            let v = try numbers(args[3],count:2)
            guard let x = Int(exactly:v[0]), let z = Int(exactly:v[1]) else { throw StudioError(verbatim:help) }
            position = SIMD2(Double(x),Double(z))
        case "--projected":
            let v = try numbers(args[3],count:2)
            position = reference.position(eastingM:v[0],northingM:v[1])
        case "--geodetic":
            let v = try numbers(args[3],count:2)
            guard reference.transform?.utmZone != nil else {
                throw StudioError("Latitude and longitude need a UTM zone. Import with --utm-zone.")
            }
            guard let p = reference.position(latitudeDeg:v[0],longitudeDeg:v[1]) else {
                throw StudioError("The position lies outside 80° S to 84° N or more than 6° from the zone's central meridian.")
            }
            position = p
        default: throw StudioError(verbatim:help)
        }
        guard abs(position.x) <= 1e9, abs(position.y) <= 1e9 else { throw StudioError("The position is too far from the grid.") }
        let x = position.x.rounded(), z = position.y.rounded()
        let inside = x >= 0 && z >= 0 && x <= Double(n-1) && z <= Double(n-1)
        let frame = reference.coordinate(x:position.x,z:position.y,heightCM:0)
        var result = Location(gridX:position.x,gridZ:position.y,eastingM:frame.x,northingM:frame.z,inside:inside)
        if inside {
            result.cellX = Int(x)
            result.cellZ = Int(z)
            let cm = try height(Int(z)*n+Int(x))
            result.elevationM = reference.coordinate(x:Int(x),z:Int(z),heightCM:cm).y
        }
        if let place = reference.place(x:position.x,z:position.y) {
            result.latitudeDeg = place.latitudeDeg
            result.longitudeDeg = place.longitudeDeg
            result.pointScale = place.scale
            result.convergenceDeg = place.convergenceDeg
            result.gridNorthBearingDeg = (reference.transform?.rotationDeg ?? 0)+place.convergenceDeg
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        return String(decoding:try encoder.encode(result),as:UTF8.self)
    }
}
