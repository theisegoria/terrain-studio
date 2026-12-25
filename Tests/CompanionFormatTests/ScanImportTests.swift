import Testing
import CompanionFormat

#if os(macOS)
import Foundation
@testable import StudioKit

private func bundle(_ mode: GroundScan.Mode, in folder: URL, name: String = "Paddock") throws -> (URL, GroundScan.Capture) {
    let field = mode == .field
    let grid = try #require(field ? ScanFixture.sharedFieldGrid : ScanFixture.sharedPatchGrid)
    let url = folder.appendingPathComponent(name + ".groundscan", isDirectory: true)
    try GroundScan.write(try grid.raster(), mode: mode,
                         details: ScanFixture.details(grid, walk: field ? ScanFixture.sharedField : ScanFixture.sharedPatch),
                         to: url)
    return (url, try GroundScan.read(url))
}

private func centimetres(_ data: Data) -> [UInt16] {
    data.withUnsafeBytes { raw in
        (0..<raw.count / 2).map { UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self)) }
    }
}

@Test func fixtureHeightImportsWithTheStudiosOwnCommandAndKeepsItsCentimetres() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, capture) = try bundle(.field, in: folder)
    let exact = try #require(capture.heightCM)
    let project = folder.appendingPathComponent("Real.terrainproject")
    let reply = try Engine.run(["import-height", url.appendingPathComponent("height.u16").path, "--out", project.path])
    #expect(reply == "Saved 65² centimetre heights at one metre spacing.")
    let saved = try Project.read(Data(contentsOf: project))
    #expect(saved.input == exact && saved.usesCentimetres && saved["power"] == 6)
    // The studio's own terrain holds the same centimetres the phone wrote.
    let map = try Landscape(saved, size: 65, cancellable: false)
    #expect(map.height == centimetres(exact))
    // And those centimetres are the known surface: within 2 cm RMS including the rounding.
    let truth = ScanFixture.sharedField.truth
    let base = capture.manifest.studio.baseM
    var total = 0.0
    for i in truth.indices {
        let e = Double(map.height[i]) / 100 + base - Double(truth[i])
        total += e * e
    }
    let error = (total / Double(truth.count)).squareRoot()
    print(String(format: "import-height round trip: %.4f m RMS against the known surface", error))
    #expect(error < 0.02)
}

@Test func importScanCopiesTheBundleAndLinksItAsACapture() throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, capture) = try bundle(.field, in: folder)
    let work = folder.appendingPathComponent("Work", isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let project = work.appendingPathComponent("Paddock.terrainproject")
    let reply = try Engine.run(["import-scan", url.path, "--out", project.path])
    #expect(reply.contains("Imported 65² scan heights") && reply.contains("Loop closure 0.000 m horizontal"))
    #expect(reply.contains("Linked captures/Paddock.groundscan as a capture reference."))

    let bytes = try Data(contentsOf: project)
    let saved = try Project.read(bytes)
    #expect(saved.input == capture.heightCM && saved.name == "Paddock" && saved.gridReference == nil)
    let history = try HistoryTimeline(data: bytes, tool: Studio.cli)
    #expect(history.enrolled && history.references.count == 1)
    let reference = try #require(history.references.first)
    let copied = work.appendingPathComponent("captures/Paddock.groundscan", isDirectory: true)
    #expect(reference.kind == "capture" && reference.role == "ground-scan")
    #expect(reference.path == "captures/Paddock.groundscan")
    // A folder reference pins its manifest, which in turn pins every payload hash.
    #expect(reference.sha256 == CaptureBundle.sha256(try Data(contentsOf: url.appendingPathComponent("manifest.json"))))
    #expect(reference.status(relativeTo: project) == "current")
    #expect(try GroundScan.read(copied).raster == capture.raster)
    let verified = try HistoryCommand.run(["verify", project.path], tool: Studio.cli,
                                          extensions: [Studio.projectExtension]) { data, _ in _ = try Project.read(data) }
    #expect(verified.contains("\"verified\" : true") && verified.contains("\"status\" : \"current\""))
    // The other spelling from the shared spec does the same work.
    let second = work.appendingPathComponent("Second.terrainproject")
    #expect(throws: StudioError.self) { try Engine.run(["import-capture", url.path, "--project", second.path]) }
    try fm.removeItem(at: copied)
    #expect(try Engine.run(["import-capture", url.path, "--project", second.path]).contains("Imported 65²"))
    // Existing projects are never replaced.
    #expect(throws: StudioError.self) { try Engine.run(["import-scan", url.path, "--out", project.path]) }
    #expect(throws: StudioError.self) { try Engine.run(["import-scan", url.path]) }
}

@Test(arguments: [false, true])
func importRejectsSourceChangesWhileCopying(changeManifest: Bool) throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, capture) = try bundle(.field, in: folder)
    let work = folder.appendingPathComponent("Work", isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let project = work.appendingPathComponent("Paddock.terrainproject")
    let copies = work.appendingPathComponent("captures")
    var changed = false
    #expect(throws: StudioError.self) {
        _ = try Engine.importScan(url, to: project) { _ in
            guard !changed, fm.fileExists(atPath: copies.path) else { return }
            changed = true
            if changeManifest {
                var revision = capture.manifest
                revision.notes = "A different revision"
                try JSONEncoder().encode(revision).write(to: url.appendingPathComponent("manifest.json"), options: .atomic)
            } else {
                var bytes = try #require(capture.heightCM)
                bytes[0] ^= 1
                try bytes.write(to: url.appendingPathComponent("height.u16"), options: .atomic)
            }
        }
    }
    #expect(changed)
    #expect(try fm.contentsOfDirectory(atPath: work.path).isEmpty)
    #expect(fm.fileExists(atPath: url.path))
}

@Test(arguments: [false, true])
func importRejectsStagedHeightChangeAtFinalProgress(existingFolder: Bool) throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, capture) = try bundle(.field, in: folder)
    let original = try #require(capture.heightCM)
    let project = folder.appendingPathComponent("Out.terrainproject")
    let copies = folder.appendingPathComponent("captures")
    let note = copies.appendingPathComponent("keep.txt")
    let sentinel = Data("Keep this file".utf8)
    if existingFolder {
        try fm.createDirectory(at: copies, withIntermediateDirectories: false)
        try sentinel.write(to: note)
    }
    var changed = false
    #expect(throws: StudioError.self) {
        _ = try Engine.importScan(url, to: project) { fraction in
            guard fraction >= 0.98 else { return }
            let names = try fm.contentsOfDirectory(atPath: copies.path)
            let staging = try #require(names.first { $0.hasPrefix(".scan-") })
            let file = copies.appendingPathComponent(staging).appendingPathComponent("height.u16")
            var bytes = try Data(contentsOf: file)
            try #require(bytes == original)
            bytes[0] ^= 1
            try bytes.write(to: file)
            changed = true
        }
    }
    #expect(changed)
    #expect(!fm.fileExists(atPath: project.path))
    #expect(try GroundScan.read(url).heightCM == original)
    if existingFolder {
        #expect(try fm.contentsOfDirectory(atPath: copies.path) == [note.lastPathComponent])
        #expect(try Data(contentsOf: note) == sentinel)
    } else {
        #expect(!fm.fileExists(atPath: copies.path))
    }
}

@Test func importLeavesAReplacedStagingFolderAlone() throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, capture) = try bundle(.field, in: folder)
    let project = folder.appendingPathComponent("Out.terrainproject")
    let copies = folder.appendingPathComponent("captures")
    let moved = folder.appendingPathComponent("Moved.groundscan")
    var replacement: URL?
    #expect(throws: StudioError.self) {
        _ = try Engine.importScan(url, to: project) { fraction in
            guard fraction >= 0.98 else { return }
            let names = try fm.contentsOfDirectory(atPath: copies.path)
            let name = try #require(names.first { $0.hasPrefix(".scan-") })
            let staging = copies.appendingPathComponent(name)
            try fm.moveItem(at: staging, to: moved)
            try fm.copyItem(at: url, to: staging)
            replacement = staging
        }
    }
    let kept = try #require(replacement)
    #expect(!fm.fileExists(atPath: project.path))
    #expect(try fm.contentsOfDirectory(atPath: copies.path) == [kept.lastPathComponent])
    #expect(try GroundScan.read(kept).heightCM == capture.heightCM)
    #expect(try GroundScan.read(moved).heightCM == capture.heightCM)
}

@Test func cancelledImportKeepsACompetingCaptureAtTheDestination() throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, _) = try bundle(.field, in: folder)
    let project = folder.appendingPathComponent("Out.terrainproject")
    let target = folder.appendingPathComponent("captures/Paddock.groundscan")
    let other = Data("Another writer's capture".utf8)
    #expect(throws: CancellationError.self) {
        _ = try Engine.importScan(url, to: project) { fraction in
            guard fraction >= 0.98 else { return }
            if fm.fileExists(atPath: target.path) {
                try fm.moveItem(at: target, to: folder.appendingPathComponent("Moved.groundscan"))
            }
            try other.write(to: target, options: .withoutOverwriting)
            throw CancellationError()
        }
    }
    #expect(!fm.fileExists(atPath: project.path))
    #expect((try? Data(contentsOf: target)) == other)
    #expect(try fm.contentsOfDirectory(atPath: target.deletingLastPathComponent().path) == [target.lastPathComponent])
}

@Test(arguments: [false, true])
func importDoesNotReplaceALateDestination(projectAppears: Bool) throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, _) = try bundle(.field, in: folder)
    let project = folder.appendingPathComponent("Out.terrainproject")
    let copies = folder.appendingPathComponent("captures")
    let target = copies.appendingPathComponent("Paddock.groundscan")
    let contested = projectAppears ? project : target
    let other = Data("Keep this file".utf8)
    #expect(throws: (any Error).self) {
        _ = try Engine.importScan(url, to: project) { fraction in
            guard fraction >= 0.98 else { return }
            #expect(!fm.fileExists(atPath: target.path))
            try other.write(to: contested, options: .withoutOverwriting)
        }
    }
    #expect(try Data(contentsOf: contested) == other)
    if projectAppears {
        #expect(!fm.fileExists(atPath: copies.path))
    } else {
        #expect(!fm.fileExists(atPath: project.path))
        #expect(try fm.contentsOfDirectory(atPath: copies.path) == [target.lastPathComponent])
    }
}

@Test func largeCaptureReportsProgressAndStopsWithoutLeavingAnything() throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, _) = try bundle(.field, in: folder)
    try CaptureBundle.update(url, payload: .init(path: "large.bin", role: "test-large", data: Data(count: 64 << 20)))
    let work = folder.appendingPathComponent("Work", isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let project = work.appendingPathComponent("Paddock.terrainproject")

    // Stop while the files are being checked, and again after they are copied.
    for limit in [0.3, 0.96] {
        #expect(throws: CancellationError.self) {
            try Engine.importScan(url, to: project) { if $0 >= limit { throw CancellationError() } }
        }
        #expect(try fm.contentsOfDirectory(atPath: work.path).isEmpty)
    }
    #expect(try GroundScan.read(url).manifest.files.contains { $0.path == "large.bin" })

    var seen = [Double]()
    try Engine.importScan(url, to: project) { seen.append($0) }
    #expect(seen.count > 50 && seen == seen.sorted() && seen.allSatisfy { (0...1).contains($0) })
    #expect(try GroundScan.read(work.appendingPathComponent("captures/Paddock.groundscan")).manifest.files.count
        == GroundScan.read(url).manifest.files.count)
    // A folder that was there before stays, even when the import is stopped.
    let other = work.appendingPathComponent("Other.terrainproject")
    try fm.moveItem(at: work.appendingPathComponent("captures/Paddock.groundscan"), to: work.appendingPathComponent("captures/Kept.groundscan"))
    #expect(throws: CancellationError.self) {
        try Engine.importScan(url, to: other) { if $0 >= 0.96 { throw CancellationError() } }
    }
    #expect(try fm.contentsOfDirectory(atPath: work.appendingPathComponent("captures").path) == ["Kept.groundscan"])
}

@Test func importScanRejectsTamperedAndPatchBundles() throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let (url, _) = try bundle(.field, in: folder)
    var bytes = try Data(contentsOf: url.appendingPathComponent("height.u16"))
    bytes[4000] &+= 1
    try bytes.write(to: url.appendingPathComponent("height.u16"))
    let project = folder.appendingPathComponent("Out/Bad.terrainproject")
    try fm.createDirectory(at: project.deletingLastPathComponent(), withIntermediateDirectories: true)
    do {
        _ = try Engine.run(["import-scan", url.path, "--out", project.path])
        Issue.record("A tampered scan imported.")
    } catch {
        #expect(error.localizedDescription == "height.u16 does not match its SHA-256 in the manifest.")
    }
    // Nothing is left behind: no project and no copied capture.
    #expect(!fm.fileExists(atPath: project.path))
    #expect(try fm.contentsOfDirectory(atPath: project.deletingLastPathComponent().path).isEmpty)
    let (patch, _) = try bundle(.patch, in: folder, name: "Bed")
    do {
        _ = try Engine.run(["import-scan", patch.path, "--out", project.path])
        Issue.record("A patch scan imported as terrain.")
    } catch {
        #expect(error.localizedDescription.contains("Use compare-scan"))
    }
    #expect(!fm.fileExists(atPath: project.path))
}

@Test func compareScanOfTheSameRegionReportsZeroDifference() throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    // A generated project, and a scan bundle holding exactly one square region of it.
    var source = Project()
    source["power"] = 7
    let project = folder.appendingPathComponent("Valley.terrainproject")
    try source.encoded().write(to: project)
    let map = try Landscape(source, size: 129, cancellable: false)
    let region = try Engine.raster(map, column: 40, row: 24, side: 65)
    let grid = try #require(ScanFixture.sharedPatchGrid)
    let scan = folder.appendingPathComponent("Copy.groundscan", isDirectory: true)
    try GroundScan.write(region, mode: .patch, details: ScanFixture.details(grid, walk: ScanFixture.sharedPatch), to: scan)
    let history = folder.appendingPathComponent("bench/history.jsonl")
    let reply = try Engine.run(["compare-scan", scan.path, project.path, "--region", "40,24,65,65",
                                "--bench", history.path])
    let result = try JSONDecoder().decode(ScanComparison.self, from: Data(reply.utf8))
    #expect(result.scan == result.project && result.region == [40, 24, 65])
    #expect(result.scan.roughness.map(\.windowM) == [3, 5, 9, 17, 33, 65])
    #expect(result.scan.roughness.allSatisfy { $0.rmsM > 0 } && result.scan.depressionM3 >= 0)
    #expect(result.difference.roughness.count == 6 && result.difference.roughness.allSatisfy { $0.rmsM == 0 })
    #expect(result.difference.roughnessExponent == 0 && result.difference.slopeSharesL1 == 0)
    #expect(result.difference.slopeShares.allSatisfy { $0 == 0 } && result.difference.depressionMMPerM2 == 0)
    #expect(result.puddles == nil)
    // Another region of the same project differs.
    let other = try Engine.compareScan(scan, project: project, region: [0, 0, 65])
    #expect(other.difference.roughness.contains { $0.rmsM != 0 })
    // The run appended studio.bench records for the scan-compare gate, all zero here.
    let records = try StudioBench.read(Data(contentsOf: history))
    #expect(records.count == 9 && records.allSatisfy { $0.gate == "scan-compare" && $0.value == 0 && $0.tool == Studio.cli })
    #expect(records.map(\.metric).contains("terrain.scan.roughnessGap.3m"))
    #expect(Set(records.map(\.metric)).isSuperset(of: ["terrain.scan.slopeSharesL1", "terrain.scan.depressionGap",
                                                         "terrain.scan.roughnessExponentGap"]))
    // Bad arguments are refused before anything is written.
    for bad in [["--region", "40,24,65,64"], ["--region", "100,100,65,65"], ["--wet-mm", "5"], ["--bench", "x.txt"]] {
        #expect(throws: StudioError.self) { try Engine.run(["compare-scan", scan.path, project.path] + bad) }
    }
}

@Test func compareScanOnARealPatchReadsBothScales() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (patch, _) = try bundle(.patch, in: folder, name: "Bed")
    var source = Project()
    source["power"] = 6
    let project = folder.appendingPathComponent("Valley.terrainproject")
    try source.encoded().write(to: project)
    let result = try Engine.compareScan(patch, project: project)
    // A 2 cm patch and a 1 m project share no window size, so the gap is read from the project's power law.
    #expect(result.scan.cellM == 0.02 && result.project.cellM == 1 && result.difference.roughness.isEmpty)
    #expect(result.scan.roughness.map(\.windowM).first == 0.06)
    #expect(try #require(result.difference.projectedRmsAtScanWindowM) > 0)
    #expect(result.difference.scanRmsAtScanWindowM == result.scan.roughness.first?.rmsM)
    #expect(abs(result.scan.slopeShares.reduce(0, +) - 1) < 1e-12)
}

@Test func comparePuddlesAgainstSettledWaterOnTheImportedScan() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, _) = try bundle(.field, in: folder)
    let project = folder.appendingPathComponent("Paddock.terrainproject")
    _ = try Engine.importScan(url, to: project)
    let history = folder.appendingPathComponent("history.jsonl")
    // No outlines yet, and no water ticks yet.
    #expect(throws: StudioError.self) { try Engine.compareScan(url, project: project, puddles: true) }
    var wet = try Project.read(Data(contentsOf: project))
    wet["waterTicks"] = 40
    wet["waterRain"] = 1
    let rained = folder.appendingPathComponent("Rained.terrainproject")
    try wet.encoded().write(to: rained)
    // Outline every run of settled wet cells exactly, as Ben would trace the puddles he saw.
    let map = try Landscape(wet, size: 65, cancellable: false)
    var enabled = wet
    enabled["waterEnabled"] = 1
    let settled = PuddleCheck.wet(depthMM: try TransientWater(map, project: enabled).depth, thresholdMM: 60)
    var rings = [[SIMD2<Double>]]()
    for row in 0..<65 {
        var column = 0
        while column < 65 {
            guard settled[row * 65 + column] else { column += 1; continue }
            var end = column
            while end + 1 < 65, settled[row * 65 + end + 1] { end += 1 }
            let r = Double(row), a = Double(column) - 0.5, b = Double(end) + 0.5
            rings.append([SIMD2(a, r - 0.5), SIMD2(b, r - 0.5), SIMD2(b, r + 0.5), SIMD2(a, r + 0.5)])
            column = end + 1
        }
    }
    #expect(!rings.isEmpty)
    try GroundScan.setPuddles(PuddleOutlines(outlines: rings), in: url)
    #expect(throws: StudioError.self) { try Engine.compareScan(url, project: project, puddles: true) }
    let reply = try Engine.run(["compare-scan", url.path, rained.path, "--puddles", "--wet-mm", "60", "--bench", history.path])
    let result = try JSONDecoder().decode(ScanComparison.self, from: Data(reply.utf8))
    let check = try #require(result.puddles)
    print("puddle check on the fixture: \(check.settledWetCells) settled wet cells, IoU \(check.intersectionOverUnion)")
    #expect(check.intersectionOverUnion == 1 && check.outlinedCells == check.settledWetCells)
    #expect(check.settledWetCells == settled.count { $0 } && check.ticks == 40 && check.rainMM == 1 && check.wetMM == 60)
    #expect(check.settledWetCells > 10 && check.settledWetCells < 2000)
    // The scan and the project imported from it are the same heights to the centimetre.
    #expect(result.difference.roughness.allSatisfy { abs($0.rmsM) < 0.005 })
    // Shift every outline two columns east and the overlap drops.
    try GroundScan.setPuddles(PuddleOutlines(outlines: rings.map { $0.map { SIMD2(min(64.5, $0.x + 2), $0.y) } }), in: url)
    let shifted = try Engine.compareScan(url, project: rained, puddles: true, wetMM: 60)
    #expect(try #require(shifted.puddles).intersectionOverUnion < 1)
    let records = try StudioBench.read(Data(contentsOf: history))
    #expect(records.first { $0.metric == "terrain.scan.puddleIoU" }?.value == 1)
    #expect(records.first { $0.metric == "terrain.scan.puddleIoU" }?.better == "higher")
}

@Test func compareScanUsesCurrentEditsAndHonoursThePinnedManifest() throws {
    let root = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let (scan, _) = try bundle(.field, in: root)
    let file = root.appendingPathComponent("Capture.terrainproject")
    try Engine.importScan(scan, to: file)
    let original = try Data(contentsOf: file)
    var project = try Project.read(original)
    let timeline = try HistoryTimeline(data: original, tool: Studio.cli)
    let reference = try #require(timeline.references.first)
    let report = try Engine.compareScan(reference, relativeTo: file, project: project)
    #expect(try Engine.compareScan(scan, project: file) == report)
    let reply = try Engine.run(["compare-scan", scan.path, file.path, "--bench", root.appendingPathComponent("history.jsonl").path])
    #expect(try report.reportJSON() == Data(reply.utf8))

    // A new in-memory landscape represents edits that have never been saved.
    project = Project()
    project["power"] = 6
    let edited = try Engine.compareScan(reference, relativeTo: file, project: project, region: [1, 3, 29])
    #expect(edited.scan == report.scan && edited.project != report.project)
    #expect(edited.region == [1, 3, 29] && edited.project.side == 29)
    #expect(try Data(contentsOf: file) == original)

    let manifest = root.appendingPathComponent(reference.path).appendingPathComponent("manifest.json")
    try (Data(contentsOf: manifest) + Data("\n".utf8)).write(to: manifest)
    #expect(throws: StudioError.self) { try Engine.compareScan(reference, relativeTo: file, project: project) }
}

@Test func compareScanRejectsInvalidRegionsBeforeSolving() throws {
    let root = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let (scan, _) = try bundle(.patch, in: root)
    var project = Project()
    project["power"] = 6
    let file = root.appendingPathComponent("Scan.terrainproject")
    try project.encoded().write(to: file)
    for values in [[], [1, 2], [0, 0, 65, 65], [Int.max, 0, 3], [0, Int.max, 3], [0, 0, Int.max], [-1, 0, 3], [0, 0, 2]] {
        #expect(throws: StudioError.self) { try Engine.compareScan(scan, project: project, region: values) }
    }
    #expect(throws: StudioError.self) { try Engine.compareScan(scan, project: project, wetMM: 0) }
    #expect(throws: StudioError.self) { try Engine.compareScan(scan, project: project, wetMM: 1001) }
    let history = root.appendingPathComponent("history.jsonl")
    for value in ["1,,2,3,3", "x,1,2,3,3", "1,2,3,3,", "\(Int.max),0,3,3"] {
        #expect(throws: StudioError.self) {
            try Engine.run(["compare-scan", scan.path, file.path, "--region", value, "--bench", history.path])
        }
    }
    #expect(!FileManager.default.fileExists(atPath: history.path))
}
#endif

@Test func captureErrorsKeepNumbersPlain() {
    #expect(CaptureError("\(12345) points.").message == "12345 points.")
}
