import Foundation

enum VolumeBundle {
    struct Member: Codable, Equatable {
        let path: String
        let bytes: Int
        let crc32: UInt32
    }
    struct Summary: Codable {
        let schemaVersion: Int
        let cellM: Double
        let brickSide, brickCount, denseBrickCount, vertices, triangles: Int
        let heightCRC32: UInt32
        let meshBytes: Int
        let meshCRC32: UInt32
        let members: [Member]
    }
    struct Index: Codable, Equatable {
        enum Topology: String, Codable { case separateFans }
        let schemaVersion: Int
        let cellM: Double
        let brickSide, unitsPerCell, bandCells: Int
        let layers: [VolumeLayer]
        let mesher: VolumeStack.Mesher?
        let topology: Topology?
        let bricks: [VolumeField.Brick]

        init(field: VolumeField, stack: VolumeStack, topology: Topology? = .separateFans) {
            schemaVersion = 1
            cellM = field.spacing
            brickSide = 8
            unitsPerCell = 8192
            bandCells = 3
            layers = stack.active
            mesher = stack.mesher
            self.topology = topology
            bricks = field.bricks
        }
    }
    private struct Manifest: Decodable {
        let format, layout, byteOrder, mesh: String
        let version, versionMinor, width, height: Int
        let meshStep, spacingMeters, verticalMetersPerUnit: Double
        let volume: Summary
    }
    static let paths = ["volume/bricks.json","volume/sdf.i16","volume/material.u8"]

    static func write(_ stack: VolumeStack, map: Landscape, into folder: URL) throws -> Any {
        let field = try VolumeField(heights:map.height,size:map.n,stack:stack)
        let mesh = try VolumeMesh.build(field), gltf = try mesh.gltf()
        try gltf.write(to:folder.appendingPathComponent("scene.gltf"))
        try FileManager.default.createDirectory(at:folder.appendingPathComponent("volume"),withIntermediateDirectories:false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        let files = [try encoder.encode(Index(field:field,stack:stack)),
                     TerrainWriter.binary(field.distances),Data(field.materials)]
        var members = [Member]()
        for (path,data) in zip(paths,files) {
            try data.write(to:folder.appendingPathComponent(path))
            members.append(Member(path:path,bytes:data.count,crc32:TransientWater.checksum(data)))
        }
        let summary = Summary(schemaVersion:1,cellM:field.spacing,brickSide:8,
            brickCount:field.bricks.count,denseBrickCount:field.distances.count/512,
            vertices:mesh.positions.count,triangles:mesh.count,
            heightCRC32:TransientWater.checksum(TerrainWriter.binary(map.height)),
            meshBytes:gltf.count,meshCRC32:TransientWater.checksum(gltf),members:members)
        return try JSONSerialization.jsonObject(with:encoder.encode(summary))
    }

    static func verify(_ folder: URL, replay: Bool = true) throws -> String {
        let invalid = StudioError("Invalid Terrain 1.3 volume metadata, dimensions or brick layout.")
        func load(_ path: String, limit: Int, expected: Int? = nil, crc: UInt32? = nil) throws -> Data {
            let url = folder.appendingPathComponent(path)
            let meta = try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink == false,
                  let size = meta.fileSize, (1...limit).contains(size), expected == nil || expected == size else {
                throw StudioError("Unexpected file type or length for \(path)")
            }
            let data = try Data(contentsOf:url)
            guard data.count == size, crc == nil || crc == TransientWater.checksum(data) else {
                throw StudioError("Volume checksum failed for \(path)")
            }
            return data
        }
        let decoder = JSONDecoder()
        let manifest = try decoder.decode(Manifest.self,from:load("manifest.json",limit:1<<20))
        let summary = manifest.volume, n = manifest.width
        guard manifest.format == "terrain", manifest.version == 1, manifest.versionMinor == 3,
              [65,129,257,513,1025,2049].contains(n), n == manifest.height,
              manifest.layout == "row-major-zx", manifest.byteOrder == "little",
              manifest.spacingMeters == 1, manifest.verticalMetersPerUnit == 0.01,
              manifest.mesh == "scene.gltf", manifest.meshStep == summary.cellM,
              summary.schemaVersion == 1, [0.25,0.5,1,2].contains(summary.cellM), summary.brickSide == 8,
              (1...4096).contains(summary.brickCount), (1...summary.brickCount).contains(summary.denseBrickCount),
              (1...900_000).contains(summary.vertices), (1...900_000).contains(summary.triangles),
              summary.members.map(\.path) == paths else { throw invalid }
        let dir = try folder.appendingPathComponent("volume").resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard dir.isDirectory == true, dir.isSymbolicLink == false else { throw invalid }
        let raster = try load("height.u16",limit:n*n*2,expected:n*n*2,crc:summary.heightCRC32)
        let gltf = try load("scene.gltf",limit:48<<20,expected:summary.meshBytes,crc:summary.meshCRC32)
        let files = try summary.members.map { try load($0.path,limit:4<<20,expected:$0.bytes,crc:$0.crc32) }
        let index = try decoder.decode(Index.self,from:files[0])
        guard index.schemaVersion == 1, index.brickSide == 8, index.bandCells == 3,
              index.unitsPerCell == 8192, index.cellM == summary.cellM,
              index.bricks.count == summary.brickCount,
              files[1].count == summary.denseBrickCount*1024,
              files[2].count == summary.denseBrickCount*512 else { throw invalid }
        var dense = 0
        for (i,brick) in index.bricks.enumerated() {
            if i > 0 && !VolumeField.ordered(index.bricks[i-1].index,brick.index) { throw invalid }
            if let offset = brick.firstSample {
                guard offset == dense*512, brick.constant == nil, brick.material == nil else { throw invalid }
                dense += 1
            } else {
                guard let d = brick.constant, d == VolumeField.band || d == -VolumeField.band,
                      brick.material != nil else { throw invalid }
            }
        }
        guard dense == summary.denseBrickCount else { throw invalid }
        let stack = VolumeStack(cellM:index.cellM,layers:index.layers,mesher:index.mesher)
        try stack.validate(width:n)
        if replay {
            let heights = (0..<(n*n)).map { UInt16(raster[2*$0]) | UInt16(raster[2*$0+1]) << 8 }
            let field = try VolumeField(heights:heights,size:n,stack:stack)
            guard Index(field:field,stack:stack,topology:index.topology) == index,
                  TerrainWriter.binary(field.distances) == files[1], Data(field.materials) == files[2] else {
                throw StudioError("Volume replay differs from the exported bricks.")
            }
            // Indexes written before the topology field used one vertex per
            // cell. Only archive replay retains that rule.
            let mesh = try VolumeMesh.build(field,separateFans:index.topology == .separateFans)
            guard mesh.positions.count == summary.vertices, mesh.count == summary.triangles,
                  try mesh.gltf() == gltf else { throw StudioError("Volume replay differs from scene.gltf.") }
        }
        return "Verified \(summary.brickCount) volume bricks (\(dense) dense), \(summary.vertices) vertices and \(summary.triangles) triangles."
    }

    static func command(_ args: [String]) throws -> String {
        guard args.count == 6, args[2] == "--rules", args[4] == "--out" else { throw StudioError(verbatim:Engine.help) }
        var timeline = try HistoryTimeline(data:Data(contentsOf:URL(fileURLWithPath:args[1])),tool:Studio.cli)
        var project = try Project.read(timeline.current)
        let rules = try Data(contentsOf:URL(fileURLWithPath:args[3]))
        guard rules.count <= 1<<20 else { throw StudioError("Volume rules must fit within 1 MiB.") }
        let stack = try JSONDecoder().decode(VolumeStack.self,from:rules)
        try stack.validate(width:(1 << Int(project["power"]))+1)
        project.volume = stack
        let url = URL(fileURLWithPath:args[5])
        switch url.pathExtension {
        case Studio.projectExtension:
            try timeline.record(project.encoded(),op:"Import volume layers",
                                params:["layers":String(stack.layers.count),"cellM":String(stack.spacing)])
            try timeline.encoded().write(to:url,options:.withoutOverwriting)
            return "Saved \(stack.active.count) active volume layers in \(url.lastPathComponent)."
        case "terrain":
            try Engine.export(project,to:url)
            return "Exported \(stack.active.count) active volume layers into \(url.lastPathComponent)."
        default: throw StudioError(verbatim:Engine.help)
        }
    }
}
