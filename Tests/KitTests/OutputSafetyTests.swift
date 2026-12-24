import Foundation
import Testing
@testable import StudioKit

private struct Sandbox {
    let folder: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("output-safety-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }
    func item(_ name: String) -> URL { folder.appendingPathComponent(name) }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}

private func small(_ seed: Double = 1) -> Project {
    var p = Project()
    p["power"] = 6
    p["seed"] = seed
    return p
}

private func contents(_ folder: URL) throws -> [String: Data] {
    var files = [String: Data]()
    for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
        files[path] = try? Data(contentsOf: folder.appendingPathComponent(path))
    }
    return files
}

@Test func commandsRefuseTheirInputAsOutput() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let fm = FileManager.default
    let project = box.item("Hill.terrainproject"), link = box.item("Link.terrainproject")
    let hard = box.item("Hard.terrainproject"), indirect = box.item("Folder")
    try small().encoded().write(to: project)
    try fm.createSymbolicLink(at: link, withDestinationURL: project)
    try fm.linkItem(at: project, to: hard)
    try fm.createSymbolicLink(at: indirect, withDestinationURL: box.folder)
    let same = [project.path, link.path, hard.path, box.folder.path + "/./Hill.terrainproject",
                indirect.appendingPathComponent("Hill.terrainproject").path]
    for path in same {
        for flag in ["--out", "--save-session", "--bench"] {
            #expect(throws: StudioError.self) { try OutputSafety.check(["export", project.path, flag, path]) }
        }
        #expect(throws: StudioError.self) { try OutputSafety.check(["volume", "Other", "--rules", project.path, "--out", path]) }
    }
    try OutputSafety.check(["export", project.path, "--out", box.item("New.terrain").path])
    try OutputSafety.check(["train", "--out", project.path])
    try OutputSafety.check(["export", project.path, "--out"])
}

@Test func confirmedReplaceSwapsAnEarlierExport() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill.terrain"), fresh = box.item("Fresh.terrain")
    try Engine.export(small(1), to: target)
    let first = try contents(target)
    #expect(throws: StudioError.self) { try Engine.export(small(2), to: target) }
    #expect(try contents(target) == first)
    try Engine.export(small(2), to: target, replacing: true)
    try Engine.export(small(2), to: fresh)
    #expect(try contents(target) == contents(fresh))
    #expect(try contents(target) != first)
    #expect(try FileManager.default.contentsOfDirectory(atPath: box.folder.path).sorted() == ["Fresh.terrain", "Hill.terrain"])
}

@Test func replaceKeepsFilesTheExportDidNotWriteAndDropsStaleOnes() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill.terrain")
    var watered = small()
    watered["waterEnabled"] = 1
    watered["waterTicks"] = 1
    try Engine.export(watered, to: target)
    let sidecars = ["height.u16.meta", "notes.txt", "scatter/pines.json.meta"]
    try FileManager.default.createDirectory(at: target.appendingPathComponent("scatter"), withIntermediateDirectories: true)
    for path in sidecars { try Data(path.utf8).write(to: target.appendingPathComponent(path)) }
    #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("water_depth.u16").path))
    try Engine.export(small(), to: target, replacing: true)
    for path in sidecars { #expect(try Data(contentsOf: target.appendingPathComponent(path)) == Data(path.utf8)) }
    #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("water_depth.u16").path))
}

@Test func replacingTerrainRemovesOnlyManifestScatterFiles() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let fm = FileManager.default
    let target = box.item("Hill.terrain")
    var forest = small()
    forest.scatterLayers = [ScatterLayer(id: "pines")]
    try Engine.export(forest, to: target)
    let generated = target.appendingPathComponent("scatter/pines.json")
    #expect(fm.fileExists(atPath: generated.path))
    let sidecars = ["scene.glb", "water_depth.u16", "passability.u8", "volume/material.u8",
                    "scatter/custom.json", "scatter/temp.instances.f32", "scatter/pines.json.meta",
                    "scatter/work/pines.json", "scatter/work/survey.cell.u32"]
    let empty = target.appendingPathComponent("scatter/work/empty")
    try fm.createDirectory(at: target.appendingPathComponent("volume"), withIntermediateDirectories: true)
    try fm.createDirectory(at: empty, withIntermediateDirectories: true)
    for path in sidecars { try Data(path.utf8).write(to: target.appendingPathComponent(path)) }
    try Engine.export(small(2), to: target, replacing: true)
    #expect(!fm.fileExists(atPath: generated.path))
    #expect(fm.fileExists(atPath: empty.path))
    for path in sidecars { #expect(try Data(contentsOf: target.appendingPathComponent(path)) == Data(path.utf8)) }
}

@Test func newScatterLayerCannotOverwriteAnUnlistedFile() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill.terrain")
    try Engine.export(small(), to: target)
    try FileManager.default.createDirectory(at: target.appendingPathComponent("scatter"), withIntermediateDirectories: true)
    try Data("hand edited".utf8).write(to: target.appendingPathComponent("scatter/pines.json"))
    let before = try contents(target)
    var forest = small(2)
    forest.scatterLayers = [ScatterLayer(id: "pines")]
    #expect(throws: StudioError.self) { try Engine.export(forest, to: target, replacing: true) }
    #expect(try contents(target) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: box.folder.path) == ["Hill.terrain"])
}

@Test func replacePreservesFilesFromOtherExportFormats() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let maps = box.item("Walk")
    let walk = try GameplayMaps(snapshot: TraversalSnapshot(project: small()), grade: 35, depth: 450)
    try walk.export(to: maps)
    let userFile = maps.appendingPathComponent("height.u16")
    try Data([42]).write(to: userFile)
    try walk.export(to: maps, replacing: true)
    #expect(try Data(contentsOf: userFile) == Data([42]))
}

@Test(arguments: [false, true]) func replaceRefusesChangesDuringStaging(swapDirectory: Bool) throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill.terrain")
    try Engine.export(small(), to: target)
    let fm = FileManager.default
    let file = target.appendingPathComponent("manifest.json")
    let manifest = try Data(contentsOf: file)
    let sentinel = target.appendingPathComponent("height.u16")
    #expect(throws: StudioError.self) {
        try TerrainWriter.stage(target, replacing: true) { folder in
            try manifest.write(to: folder.appendingPathComponent("manifest.json"))
            if swapDirectory {
                try fm.moveItem(at: target, to: box.item("Moved.terrain"))
                try fm.createDirectory(at: target, withIntermediateDirectories: false)
                try manifest.write(to: file)
            } else {
                try (manifest + Data([10])).write(to: file)
            }
            try Data([77]).write(to: sentinel)
        }
    }
    #expect(try Data(contentsOf: sentinel) == Data([77]))
    #expect(try !fm.contentsOfDirectory(atPath: box.folder.path).contains { $0.hasPrefix(".export-") })
}

@Test(arguments: ["incomplete", "future", "1", "2", "3", "null-water", "short-water", "invalid-volume", "invalid-scatter", "maps", "gameplay"])
func replaceRejectsMalformedManifest(kind: String) throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill")
    try Engine.export(small(), to: target)
    let file = target.appendingPathComponent("manifest.json")
    var header = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    switch kind {
    case "incomplete": header = ["format": "terrain", "version": 1]
    case "future": header["versionMinor"] = 4
    case "1", "2", "3": header["versionMinor"] = Int(kind)
    case "null-water", "short-water":
        header["versionMinor"] = 1
        header["water_bytes"] = 2
        header["water_crc32"] = 0
        if kind == "null-water" {
            header["water_bytes"] = 65 * 65 * 2
            header["water_crc32"] = NSNull()
        }
    case "invalid-volume":
        header["versionMinor"] = 3
        header["volume"] = ["members": VolumeBundle.paths.map { ["path": $0] } + [[:]]]
    case "invalid-scatter":
        header["versionMinor"] = 2
        header["scatter"] = [["id": "handmade"]]
    case "maps": header = ["format": "terrain-maps", "version": 1]
    default: header["format"] = "terrain-gameplay"
    }
    try TerrainWriter.json(header, to: file)
    for name in ["water_depth.u16", "height.png", "passability.u8"] {
        try Data([11, 77]).write(to: target.appendingPathComponent(name))
    }
    let before = try contents(target)
    #expect(throws: StudioError.self) {
        if kind == "maps" {
            try EngineExport.export(small(), to: target, replacing: true)
        } else if kind == "gameplay" {
            try GameplayMaps(snapshot: TraversalSnapshot(project: small()), grade: 35, depth: 450)
                .export(to: target, replacing: true)
        } else {
            try Engine.export(small(2), to: target, replacing: true)
        }
    }
    #expect(try contents(target) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: box.folder.path) == ["Hill"])
}

@Test(arguments: ["height.u16", "new.txt", "notes.txt", "removed.txt"])
func replaceDetectsFileChangesWithAnUnchangedManifest(path: String) throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill.terrain")
    try Engine.export(small(), to: target)
    let file = target.appendingPathComponent(path)
    let fm = FileManager.default
    if path.hasSuffix(".txt") && path != "new.txt" { try Data([1]).write(to: file) }
    let manifest = try Data(contentsOf: target.appendingPathComponent("manifest.json"))
    var edited = Data()
    if path != "new.txt" { edited = try Data(contentsOf: file) }
    if edited.isEmpty { edited.append(0) }
    edited[0] ^= 255
    #expect(throws: StudioError.self) {
        try TerrainWriter.stage(target, replacing: true) { folder in
            try manifest.write(to: folder.appendingPathComponent("manifest.json"))
            if path == "removed.txt" { try fm.removeItem(at: file) }
            else { try edited.write(to: file, options: .atomic) }
        }
    }
    if path == "removed.txt" { #expect(!fm.fileExists(atPath: file.path)) }
    else { #expect(try Data(contentsOf: file) == edited) }
    #expect(try Data(contentsOf: target.appendingPathComponent("manifest.json")) == manifest)
    #expect(try fm.contentsOfDirectory(atPath: box.folder.path) == ["Hill.terrain"])
}

@Test(arguments: [-1, 1_000_001, 0])
func invalidScatterLengthsCannotClaimUserFiles(count: Int) throws {
    let paths = ["json", "instances.f32", "class.u16", "cell.u32"]
    let members: [[String: Any]] = paths.map { ["path": "scatter/pines." + $0, "bytes": 1, "crc32": 0] }
    let layer: [String: Any] = ["id":"pines", "count":count, "members":members]
    let data = try JSONSerialization.data(withJSONObject: [
        "format":"terrain", "layout":"row-major-zx", "byteOrder":"little", "width":65, "height":65,
        "version":1, "versionMinor":2, "scatter":[layer]
    ] as [String: Any])
    #expect(ScatterBundle.exportedPaths(in: data) == nil)
}

@Test func failedReplaceLeavesTheOldExport() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill.terrain")
    try Engine.export(small(), to: target)
    let before = try contents(target)
    #expect(throws: CancellationError.self) {
        try TerrainWriter.stage(target, replacing: true) { folder in
            try Data("partial".utf8).write(to: folder.appendingPathComponent("height.u16"))
            throw CancellationError()
        }
    }
    #expect(try contents(target) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: box.folder.path) == ["Hill.terrain"])
}

@Test func replaceNeverTouchesAnUnrelatedFolder() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let fm = FileManager.default
    let photos = box.item("Photos"), other = box.item("Other"), file = box.item("File"), maps = box.item("Maps")
    for folder in [photos, other] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
    try Data("picture".utf8).write(to: photos.appendingPathComponent("a.jpg"))
    try Data(#"{"format":"another-tool"}"#.utf8).write(to: other.appendingPathComponent("manifest.json"))
    try Data("text".utf8).write(to: file)
    try GameplayMaps(snapshot: TraversalSnapshot(project: small()), grade: 35, depth: 450).export(to: maps)
    let before = try [photos, other, maps].map(contents)
    for target in [photos, other, file, maps] {
        #expect(throws: StudioError.self) { try Engine.export(small(), to: target, replacing: true) }
    }
    #expect(try [photos, other, maps].map(contents) == before)
    #expect(try Data(contentsOf: file) == Data("text".utf8))
}

@Test func replaceWritesThroughALinkedFolder() throws {
    let box = try Sandbox()
    defer { box.remove() }
    let target = box.item("Hill.terrain"), link = box.item("Link.terrain")
    try Engine.export(small(1), to: target)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let before = try contents(target)
    try Engine.export(small(2), to: link, replacing: true)
    #expect(try contents(target) != before)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
}

/// A new export file must join `TerrainWriter.owns`, or a replaced folder would keep a stale copy.
@Test func everyExportedFileIsOwned() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let box = try Sandbox()
    defer { box.remove() }
    var p = try Project.read(Data(contentsOf: root.appendingPathComponent("Examples/Glade.terrainproject")))
    p["power"] = 6
    p["waterEnabled"] = 1
    p["waterTicks"] = 1
    let cave = #"{"cellM":1,"layers":[{"operation":"add","shape":"sphere","material":1,"points":[[32,34,32]],"radius":6}]}"#
    p.volume = try JSONDecoder().decode(VolumeStack.self, from: Data(cave.utf8))
    let target = box.item("Full.terrain")
    try Engine.export(p, to: target)
    let files = try contents(target).keys
    #expect(files.contains("water_depth.u16") && files.contains("scene.gltf"))
    #expect(files.contains { $0.hasPrefix("scatter/") } && files.contains { $0.hasPrefix("volume/") })
    #expect(files.filter { !TerrainWriter.owns($0) }.isEmpty)
    try Engine.export(small(), to: target, replacing: true)
    let fresh = box.item("Fresh.terrain")
    try Engine.export(small(), to: fresh)
    #expect(try contents(target) == contents(fresh))
}
