import Foundation
import Testing
import Darwin
@testable import CompanionFormat

private func fieldBundle(in folder: URL) throws -> (URL, ScanRaster, GroundScan.Manifest) {
    let grid = try #require(ScanFixture.sharedFieldGrid)
    let raster = try grid.raster()
    let url = folder.appendingPathComponent("Field.groundscan", isDirectory: true)
    let manifest = try GroundScan.write(raster, mode: .field,
                                        details: ScanFixture.details(grid, walk: ScanFixture.sharedField), to: url)
    return (url, raster, manifest)
}

private func rewrite(_ url: URL, _ change: (inout [String: Any]) -> Void) throws {
    let file = url.appendingPathComponent("manifest.json")
    var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    change(&object)
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: file)
}

private func message(_ body: () throws -> Void) -> String {
    do { try body() } catch { return error.localizedDescription }
    return ""
}

@Test func fieldBundleHoldsTheStudioFormatAndReadsBack() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, raster, manifest) = try fieldBundle(in: folder)
    #expect(manifest.format == "io.github.theisegoria.groundscan" && manifest.formatVersion == 1)
    #expect(manifest.files.map(\.path) == ["height.u16", "height.f32", "coverage.u8"])
    #expect(manifest.files.map(\.role) == ["height", "height-float", "coverage"])
    #expect(manifest.createdAt == "2026-12-11T14:40:00Z")
    #expect(manifest.clock.source == "ARFrame.timestamp" && manifest.device.capabilities == ["lidar"])
    let studio = manifest.studio
    #expect(studio.mode == .field && studio.cellM == 1 && studio.side == 65 && studio.north == "scan")
    #expect(studio.percentile == 0.20 && studio.pointCount > 200_000)
    #expect(studio.baseM == Double(try #require(raster.height.min())))
    #expect(studio.measuredCells + studio.filledCells == 65 * 65 && studio.filledCells > 0)
    #expect(try #require(studio.loopClosureM).acceptable)

    let capture = try GroundScan.read(url)
    #expect(capture.manifest == manifest && capture.raster == raster)
    let exact = try #require(capture.heightCM)
    #expect(exact.count == 65 * 65 * 2)
    let cm = exact.withUnsafeBytes { raw in (0..<65 * 65).map { UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self)) } }
    #expect(cm.min() == 0)
    for i in cm.indices {
        #expect(Double(cm[i]) == ((Double(raster.height[i]) - studio.baseM) * 100).rounded())
    }
    // Filled holes are class 1 in the coverage file itself.
    let coverage = try Data(contentsOf: url.appendingPathComponent("coverage.u8"))
    #expect(coverage.count { $0 == 1 } == studio.filledCells && coverage[32 * 65 + 31] == 1)
    #expect(!coverage.contains(0))
    // An existing bundle is never replaced.
    #expect(throws: CaptureError.self) {
        try GroundScan.write(raster, mode: .field, details: ScanFixture.details(try #require(ScanFixture.sharedFieldGrid), walk: ScanFixture.sharedField), to: url)
    }
}

@Test func groundScanChecksThePublishedManifestAtTheExactByteBoundary() throws {
    let folder = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: folder) }
    let raster = ScanRaster(side: 65, cellM: 1, height: .init(repeating: 2, count: 65 * 65),
                            coverage: .init(repeating: 3, count: 65 * 65))
    var details = GroundScan.Details(app: .init(name: "Ground Scan", version: "1", build: "2"),
                                     device: .init(model: "Test", systemVersion: "27", capabilities: ["replay"]))
    let text = "北側の斜面 / 水路 🌧️\n\"quoted\"\t\\trail\u{001F}e\u{0301}"
    details.notes = text
    details.orthophotoHEIC = Data(repeating: 0x71, count: 10_000)
    let small = folder.appendingPathComponent("small.groundscan")
    let saved = try GroundScan.write(raster, mode: .field, details: details, to: small)
    let metadata = small.appendingPathComponent(CaptureBundle.manifestName)
    let old = try Data(contentsOf: metadata)
    let limit = CaptureBundle.maximumManifestBytes
    #expect(limit == 1 << 20)
    #expect(saved.files.count == 4)
    let exact = text + String(repeating: "x", count: limit - old.count)
    details.notes = exact
    let atLimit = folder.appendingPathComponent("limit.groundscan")
    try GroundScan.write(raster, mode: .field, details: details, to: atLimit)
    let published = try Data(contentsOf: atLimit.appendingPathComponent(CaptureBundle.manifestName))
    #expect(published.count == limit)
    let reopened = try GroundScan.read(atLimit)
    let notes = try #require(reopened.manifest.notes)
    #expect(notes.utf8.elementsEqual(exact.utf8))
    #expect(reopened.raster == raster)
    let prepared = try GroundScan.bundle(raster, mode: .field, details: details)
    let total = published.count + reopened.manifest.files.reduce(0) { $0 + $1.bytes }
    try GroundScan.checkWriteSize(prepared.manifest, payloads: prepared.payloads, maximumBytes: total)
    #expect(throws: CaptureError.self) {
        try GroundScan.checkWriteSize(prepared.manifest, payloads: prepared.payloads, maximumBytes: total - 1)
    }
    // A later outline must also respect the cap without altering the original.
    #expect(throws: CaptureError.self) { try GroundScan.setPuddles(PuddleOutlines(outlines: []), in: atLimit) }
    #expect(try Data(contentsOf: atLimit.appendingPathComponent(CaptureBundle.manifestName)) == published)
    #expect(!fm.fileExists(atPath: atLimit.appendingPathComponent("puddles.json").path))

    let retry = folder.appendingPathComponent("retry.groundscan")
    details.notes = exact + "x"
    #expect(try #require(details.notes).utf8.count < limit)
    #expect(throws: CaptureError.self) { _ = try GroundScan.bundle(raster, mode: .field, details: details) }
    #expect(throws: CaptureError.self) { try GroundScan.write(raster, mode: .field, details: details, to: retry) }
    #expect(throws: CaptureError.self) { try GroundScan.write(raster, mode: .field, details: details, to: small) }
    #expect(try Data(contentsOf: metadata) == old)
    #expect(try GroundScan.read(small).manifest == saved)
    #expect(try Set(fm.contentsOfDirectory(atPath: folder.path)) == Set(["limit.groundscan", "small.groundscan"]))
    details.notes = text
    try GroundScan.write(raster, mode: .field, details: details, to: retry)
    #expect(try Data(contentsOf: retry.appendingPathComponent(CaptureBundle.manifestName)) == old)
}

@Test func patchManifestCountsUnicodeAndJSONEscapesBeforeWriting() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let raster = ScanRaster(side: 9, cellM: 0.05, height: .init(repeating: 0, count: 81),
                            coverage: .init(repeating: 3, count: 81))
    var details = GroundScan.Details(app: .init(name: "Ground Scan", version: "1", build: "2"),
                                     device: .init(model: "Test", systemVersion: "27", capabilities: []))
    let url = folder.appendingPathComponent("patch.groundscan")
    let limit = CaptureBundle.maximumManifestBytes
    for note in [String(repeating: "雪", count: limit / 3 + 1), String(repeating: "\"", count: limit / 2)] {
        details.notes = note
        #expect(note.count < limit)
        let issue = message { try GroundScan.write(raster, mode: .patch, details: details, to: url) }
        #expect(issue.contains("1 MiB"))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
    details.notes = "杭 3「水面」\nA/B"
    try GroundScan.write(raster, mode: .patch, details: details, to: url)
    #expect(try GroundScan.read(url).manifest.notes == details.notes)
}

@Test func fieldScanRejectsConflictingHeightMapsEvenWithValidHashes() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, _, _) = try fieldBundle(in: folder)
    var bytes = try Data(contentsOf: url.appendingPathComponent("height.u16"))
    bytes[1] ^= 1
    try CaptureBundle.update(url, payload: .init(path: "height.u16", role: GroundScan.Role.height, data: bytes))
    // The Mac imports these centimetres, while the phone and Compare use height.f32.
    let checked: GroundScan.Manifest = try CaptureBundle.open(url, format: GroundScan.format,
                                                              maximumVersion: GroundScan.formatVersion)
    #expect(checked.file(role: GroundScan.Role.height)?.sha256 == CaptureBundle.sha256(bytes))
    #expect(throws: CaptureError.self) { _ = try GroundScan.read(url) }
}

@Test(arguments: ["baseM", "measuredCells", "filledCells"])
func scanRejectsMetadataThatDisagreesWithItsRasters(key: String) throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, _, manifest) = try fieldBundle(in: folder)
    var changed = manifest
    switch key {
    case "baseM": changed.studio.baseM += 1
    case "measuredCells": changed.studio.measuredCells -= 1
    default: changed.studio.filledCells -= 1
    }
    try JSONEncoder().encode(changed).write(to: url.appendingPathComponent("manifest.json"))
    #expect(throws: CaptureError.self) { _ = try GroundScan.read(url) }
}

@Test func scanRejectsCoverageReplacedBetweenVerificationAndDecode() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, _, _) = try fieldBundle(in: folder)
    let file = url.appendingPathComponent("coverage.u8")
    var bytes = try Data(contentsOf: file)
    let i = try #require(bytes.firstIndex { $0 >= 2 })
    bytes[i] ^= 1 // Change confidence without changing the measured or filled totals.
    var replaced = false
    #expect(throws: CaptureError.self) {
        _ = try GroundScan.read(url) { done, total in
            guard done == total, !replaced else { return }
            try bytes.write(to: file, options: .atomic)
            replaced = true
        }
    }
    #expect(replaced)
}

@Test func damagedOrForeignBundlesAreRejectedWhole() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, _, _) = try fieldBundle(in: folder)
    let fm = FileManager.default
    func copy(_ name: String) throws -> URL {
        let target = folder.appendingPathComponent(name, isDirectory: true)
        try fm.copyItem(at: url, to: target)
        return target
    }
    // One changed byte in a payload.
    let tampered = try copy("Tampered.groundscan")
    var bytes = try Data(contentsOf: tampered.appendingPathComponent("height.u16"))
    bytes[100] ^= 1
    try bytes.write(to: tampered.appendingPathComponent("height.u16"))
    #expect(message { _ = try GroundScan.read(tampered) }.contains("height.u16 does not match its SHA-256"))
    // A truncated payload and a missing one.
    let short = try copy("Short.groundscan")
    try bytes.dropLast(2).write(to: short.appendingPathComponent("height.u16"))
    #expect(message { _ = try GroundScan.read(short) }.contains("bytes"))
    let missing = try copy("Missing.groundscan")
    try fm.removeItem(at: missing.appendingPathComponent("coverage.u8"))
    #expect(message { _ = try GroundScan.read(missing) }.contains("missing coverage.u8"))
    // A newer format version names both versions.
    let newer = try copy("Newer.groundscan")
    try rewrite(newer) { $0["formatVersion"] = 2 }
    let text = message { _ = try GroundScan.read(newer) }
    #expect(text.contains("version 2") && text.contains("up to version 1"))
    let foreign = try copy("Foreign.groundscan")
    try rewrite(foreign) { $0["format"] = "io.github.theisegoria.facecapture" }
    #expect(message { _ = try GroundScan.read(foreign) }.contains("Expected io.github.theisegoria.groundscan"))
    // A path that leaves the bundle.
    let escaping = try copy("Escaping.groundscan")
    try rewrite(escaping) { object in
        var files = object["files"] as? [[String: Any]] ?? []
        files[0]["path"] = "../Field.groundscan/height.u16"
        object["files"] = files
    }
    #expect(message { _ = try GroundScan.read(escaping) }.contains("unsafe"))
    #expect(message { _ = try GroundScan.read(folder) }.contains("no manifest.json"))
    // A symbolic link in place of a payload is not followed.
    let linked = try copy("Linked.groundscan")
    try fm.removeItem(at: linked.appendingPathComponent("coverage.u8"))
    try fm.createSymbolicLink(at: linked.appendingPathComponent("coverage.u8"),
                              withDestinationURL: url.appendingPathComponent("coverage.u8"))
    #expect(message { _ = try GroundScan.read(linked) }.contains("missing coverage.u8"))
}

@Test func unknownFieldsSurviveAndPuddlesJoinTheBundle() throws {
    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (url, _, _) = try fieldBundle(in: folder)
    try rewrite(url) { object in
        object["futureField"] = ["kept": true]
        var studio = object["studio"] as? [String: Any] ?? [:]
        studio["futureStudioField"] = 7
        object["studio"] = studio
    }
    #expect(try GroundScan.read(url).puddles == nil)
    let outlines = PuddleOutlines(outlines: [[SIMD2(19.5, 29.5), SIMD2(29.5, 29.5), SIMD2(29.5, 35.5), SIMD2(19.5, 35.5)]])
    try GroundScan.setPuddles(outlines, in: url)
    try GroundScan.setPuddles(outlines, in: url)
    let capture = try GroundScan.read(url)
    #expect(capture.puddles == outlines)
    #expect(capture.manifest.files.map(\.role) == ["height", "height-float", "coverage", "puddles"])
    let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url.appendingPathComponent("manifest.json"))) as? [String: Any])
    #expect((object["futureField"] as? [String: Bool]) == ["kept": true])
    #expect(((object["studio"] as? [String: Any])?["futureStudioField"] as? Int) == 7)
    #expect(throws: CaptureError.self) {
        try GroundScan.setPuddles(PuddleOutlines(outlines: [[SIMD2(1, 1), SIMD2(2, 2)]]), in: url)
    }
}

@Suite struct PuddleSaveTests {
    private let empty = PuddleOutlines(outlines: [])
    private let drawn = PuddleOutlines(outlines: [[[3, 4], [10, 7], [3, 9]]])

    private func payload(_ path: String = "puddles.json") throws -> CapturePayload {
        CapturePayload(path: path, role: GroundScan.Role.puddles, data: try CaptureBundle.encode(drawn))
    }

    @Test(arguments: ["private", "different-role", "symlink", "linked-parent"])
    func conflictingFilesStayOutOfTheEdit(kind: String) throws {
        let folder = try ScanFixture.temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        let (url, _, _) = try fieldBundle(in: folder)
        let target = url.appendingPathComponent("puddles.json")
        let foreign = folder.appendingPathComponent("puddles.json")
        let note = Data("Unrelated notes".utf8)
        try note.write(to: foreign)
        switch kind {
        case "private": try note.write(to: target)
        case "different-role": try CaptureBundle.update(url, payload: .init(path: "puddles.json", role: "notes", data: note))
        case "symlink": try fm.createSymbolicLink(at: target, withDestinationURL: foreign)
        default: try fm.createSymbolicLink(at: url.appendingPathComponent("extra"), withDestinationURL: folder)
        }
        let prior = try GroundScan.read(url)
        if kind == "linked-parent" {
            #expect(throws: CaptureError.self) { try CaptureBundle.updatePuddles(url, payload: payload("extra/new.json"), validateManifest: { _ in }) }
            #expect(!fm.fileExists(atPath: folder.appendingPathComponent("new.json").path))
        } else {
            #expect(throws: CaptureError.self) { try GroundScan.setPuddles(drawn, in: url) }
            #expect(try Data(contentsOf: target) == note)
        }
        #expect(try GroundScan.read(url).manifest == prior.manifest)
        #expect(try Data(contentsOf: foreign) == note)
    }

    @Test func aListedNestedOutlineStaysInPlaceAndKeepsItsMetadata() throws {
        let folder = try ScanFixture.temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        let (url, _, _) = try fieldBundle(in: folder)
        try fm.createDirectory(at: url.appendingPathComponent("extra"), withIntermediateDirectories: false)
        try CaptureBundle.update(url, payload: payload("extra/pond.json"))
        let privateURL = url.appendingPathComponent("puddles.json")
        try Data("Private".utf8).write(to: privateURL)
        try rewrite(url) { object in
            var files = object["files"] as? [[String: Any]] ?? []
            files[files.count - 1]["future"] = "keep"
            object["files"] = files
        }
        let manifest = url.appendingPathComponent(CaptureBundle.manifestName)
        let revision = try CaptureBundle.sha256(of: manifest).digest
        try GroundScan.setPuddles(empty, in: url, matching: revision)
        #expect(throws: CaptureError.self) { try GroundScan.setPuddles(drawn, in: url, matching: revision) }
        let capture = try GroundScan.read(url)
        #expect(capture.puddles == empty && capture.manifest.files.last?.path == "extra/pond.json")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        #expect((object["files"] as? [[String: Any]])?.last?["future"] as? String == "keep")
        #expect(try Data(contentsOf: privateURL) == Data("Private".utf8))
        try CaptureBundle.update(url, payload: payload("extra/second.json"))
        #expect(throws: CaptureError.self) { try GroundScan.setPuddles(drawn, in: url) }
    }

    @Test(arguments: [false, true])
    func cancelledPublicationRestoresThePreviousPair(replacing: Bool) throws {
        let folder = try ScanFixture.temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        let (url, _, _) = try fieldBundle(in: folder)
        if replacing { try GroundScan.setPuddles(empty, in: url) }
        let before = try GroundScan.read(url)
        let files = try fm.contentsOfDirectory(atPath: url.path).sorted()
        #expect(throws: CancellationError.self) {
            try CaptureBundle.updatePuddles(url, payload: payload(), validateManifest: { _ in }) {
                throw CancellationError()
            }
        }
        let after = try GroundScan.read(url)
        #expect(after.manifest == before.manifest && after.puddles == before.puddles)
        #expect(try fm.contentsOfDirectory(atPath: url.path).sorted() == files)
    }

    @Test func movedFolderRollsBackWithoutWritingIntoItsReplacement() throws {
        let folder = try ScanFixture.temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        let (url, _, _) = try fieldBundle(in: folder)
        try GroundScan.setPuddles(empty, in: url)
        let moved = folder.appendingPathComponent("Previous.groundscan")
        #expect(throws: CaptureError.self) {
            try CaptureBundle.updatePuddles(url, payload: payload(), validateManifest: { _ in }) {
                try fm.moveItem(at: url, to: moved)
                _ = try fieldBundle(in: folder)
            }
        }
        #expect(try GroundScan.read(url).puddles == nil)
        #expect(try GroundScan.read(moved).puddles == empty)
    }

    @Test(arguments: [false, true])
    func aConcurrentReplacementSurvivesAndTheOriginalIsRecoverable(inPlace: Bool) throws {
        let folder = try ScanFixture.temporary(), fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        let (url, _, _) = try fieldBundle(in: folder)
        try GroundScan.setPuddles(empty, in: url)
        let member = url.appendingPathComponent("puddles.json")
        let original = try Data(contentsOf: member)
        var competing = try payload().data
        competing[0] ^= 1
        #expect(throws: CaptureError.self) {
            try CaptureBundle.updatePuddles(url, payload: payload(), validateManifest: { _ in }) {
                if inPlace {
                    var prior = stat()
                    try #require(lstat(member.path, &prior) == 0)
                    let file = try FileHandle(forWritingTo: member)
                    try file.write(contentsOf: competing)
                    try file.close()
                    let times = [prior.st_atimespec, prior.st_mtimespec]
                    try #require(utimensat(AT_FDCWD, member.path, times, 0) == 0)
                } else {
                    try competing.write(to: member, options: .atomic)
                }
            }
        }
        #expect(try Data(contentsOf: member) == competing)
        let backups = try fm.contentsOfDirectory(atPath: url.path).filter { $0.hasPrefix(".capture-") }
        try #require(backups.count == 1)
        #expect(try Data(contentsOf: url.appendingPathComponent(backups[0])) == original)
        #expect(throws: CaptureError.self) { try GroundScan.read(url) }
    }
}

@Test func puddleOutlineOverlapMatchesSettledWater() {
    // A settled-water raster with one 10 by 6 cell pond 30 mm deep and a 2 mm film elsewhere.
    let side = 65
    var depth = [UInt16](repeating: 2, count: side * side)
    for row in 30...35 { for column in 20...29 { depth[row * side + column] = 30 } }
    let wet = PuddleCheck.wet(depthMM: depth, thresholdMM: 5)
    #expect(wet.count { $0 } == 60)
    func outline(shift: Double) -> PuddleOutlines {
        PuddleOutlines(outlines: [[SIMD2(19.5 + shift, 29.5), SIMD2(29.5 + shift, 29.5),
                                   SIMD2(29.5 + shift, 35.5), SIMD2(19.5 + shift, 35.5)]])
    }
    #expect(PuddleCheck.intersectionOverUnion(outline(shift: 0).mask(side: side), wet) == 1)
    // Two columns east: 8 by 6 cells still overlap, and 12 by 6 are wet in either map.
    #expect(PuddleCheck.intersectionOverUnion(outline(shift: 2).mask(side: side), wet) == 48.0 / 72.0)
    #expect(PuddleCheck.intersectionOverUnion(outline(shift: 10).mask(side: side), wet) == 0)
    // A triangle covers the cell centres inside it, whichever way it is wound.
    let triangle = PuddleOutlines(outlines: [[SIMD2(0.5, 0.5), SIMD2(4.5, 0.5), SIMD2(0.5, 4.5)]])
    let reversed = PuddleOutlines(outlines: [triangle.outlines[0].reversed()])
    #expect(triangle.mask(side: 6).count { $0 } == 6 && triangle.mask(side: 6) == reversed.mask(side: 6))
    #expect(PuddleCheck.intersectionOverUnion([false, false], [false, false]) == 1)
}

/// Roughness by the textbook route: fit a plane to each full window by solving
/// the normal equations, with no summed-area tables.
private func directRoughness(_ height: [Float], side: Int, window: Int) -> Double {
    let half = window / 2
    var total = 0.0, count = 0
    for row in half..<(side - half) {
        for column in half..<(side - half) {
            var n = 0.0, sx = 0.0, sz = 0.0, sy = 0.0, sxx = 0.0, szz = 0.0, sxz = 0.0, sxy = 0.0, szy = 0.0
            for r in (row - half)...(row + half) {
                for c in (column - half)...(column + half) {
                    let x = Double(c - column), z = Double(r - row), y = Double(height[r * side + c])
                    n += 1; sx += x; sz += z; sy += y; sxx += x * x; szz += z * z; sxz += x * z
                    sxy += x * y; szy += z * y
                }
            }
            let mean = sy / n, b = sxy / sxx, c = szy / szz   // sx, sz and sxz are zero on a centred window
            var residual = 0.0
            for r in (row - half)...(row + half) {
                for col in (column - half)...(column + half) {
                    let e = Double(height[r * side + col]) - mean - b * Double(col - column) - c * Double(r - row)
                    residual += e * e
                }
            }
            #expect(abs(sx) + abs(sz) + abs(sxz) == 0)
            total += (residual / n).squareRoot()
            count += 1
        }
    }
    return total / Double(count)
}

@Test func roughnessOfAPureWaveIsItsAmplitudeOverRootTwo() throws {
    let side = 129, amplitude = 0.02
    let height = (0..<side * side).map { i -> Float in
        let x = Double(i % side), z = Double(i / side)
        return Float(0.3 * x - 0.1 * z + amplitude * sin(2 * .pi * (0.6 * x + 0.8 * z) / 8))
    }
    let raster = ScanRaster(side: side, cellM: 0.02, height: height, coverage: .init(repeating: 3, count: side * side))
    let wide = try #require(Roughness.mean(raster, windowCells: 65))
    #expect(abs(wide - amplitude / 2.0.squareRoot()) < 0.03 * amplitude)
    // A plane alone has no roughness at any window.
    let plane = ScanRaster(side: side, cellM: 1, height: (0..<side * side).map { Float($0 % side) * 0.5 },
                           coverage: raster.coverage)
    #expect(Roughness.map(plane, windowCells: 9).allSatisfy { $0 < 1e-4 })
    #expect(Roughness.cells(0.1, cellM: 0.02) == 5 && Roughness.cells(0.9, cellM: 0.02) == 45)
    #expect(Roughness.mean(raster, windowCells: 131) == nil)
}

@Test func patchFixtureRecoversKnownRoughnessAtThreeScales() throws {
    let walk = ScanFixture.sharedPatch
    let grid = try #require(ScanFixture.sharedPatchGrid)
    let raster = try grid.raster()
    let error = rms(raster.height, walk.truth)
    print(String(format: "patch fixture: %d frames, %d points, %d measured, %d filled, RMS %.5f m",
                 walk.frames.count, grid.pointCount, raster.measuredCells, raster.filledCells, error))
    #expect(error < 0.002 && raster.coverageFraction > 0.98)

    let folder = try ScanFixture.temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Patch.groundscan", isDirectory: true)
    let manifest = try GroundScan.write(raster, mode: .patch, details: ScanFixture.details(grid, walk: walk), to: url)
    #expect(manifest.files.map(\.path) == ["height.f32", "roughness.f32", "coverage.u8"])
    #expect(manifest.studio.roughnessWindowsM == [0.1, 0.3, 0.9] && manifest.studio.cellM == 0.02)
    let capture = try GroundScan.read(url)
    let layers = try #require(capture.roughness)
    #expect(layers.count == 3 && capture.heightCM == nil)
    for (index, windowM) in [0.1, 0.3, 0.9].enumerated() {
        let window = Roughness.cells(windowM, cellM: 0.02), half = window / 2
        // Known value: the analytic surface at the cell centres, by the direct method.
        let known = directRoughness(walk.truth, side: 65, window: window)
        var total = 0.0, count = 0
        for row in half..<(65 - half) {
            for column in half..<(65 - half) { total += Double(layers[index][row * 65 + column]); count += 1 }
        }
        let recovered = total / Double(count)
        print(String(format: "patch roughness %.1f m window: known %.5f m, recovered %.5f m (%+.1f%%)",
                     windowM, known, recovered, (recovered / known - 1) * 100))
        #expect(abs(recovered / known - 1) < 0.10)
        // The summed-area route agrees with the direct one on the same heights.
        let same = try #require(Roughness.mean(ScanRaster(side: 65, cellM: 0.02, height: walk.truth,
                                                          coverage: raster.coverage), windowCells: window))
        #expect(abs(same / known - 1) < 1e-3)
    }
    // The three scales are distinct: each wider window takes in a longer wave.
    let means = [5, 15, 45].map { directRoughness(walk.truth, side: 65, window: $0) }
    #expect(means[0] * 2 < means[1] && means[1] * 1.5 < means[2])
}

@Test func slopeClassesDepressionVolumeAndPowerLaw() {
    let side = 33
    func raster(_ height: (Int, Int) -> Float, cellM: Double = 1) -> ScanRaster {
        ScanRaster(side: side, cellM: cellM, height: (0..<side * side).map { height($0 % side, $0 / side) },
                   coverage: .init(repeating: 3, count: side * side))
    }
    // A plane at atan(0.2) = 11.3° falls in the 10–20° class.
    #expect(TerrainShape.slopeHistogram(raster { x, _ in Float(x) * 0.2 }) == [0, 0, 0, 1, 0, 0, 0])
    #expect(TerrainShape.slopeHistogram(raster { _, _ in 4 })[0] == 1)
    // A level field with a 5 by 5 cell pit 0.1 m deep holds 2.5 m³; at 2 cm cells, 0.001 m³.
    let pit: (Int, Int) -> Float = { x, z in (10...14).contains(x) && (10...14).contains(z) ? 0.9 : 1 }
    #expect(abs(TerrainShape.depressionVolume(raster(pit)) - 2.5) < 1e-5)
    #expect(abs(TerrainShape.depressionVolume(raster(pit, cellM: 0.02)) - 0.001) < 1e-8)
    // A slope drains: no closed depression, and a pit open to the edge holds nothing.
    #expect(TerrainShape.depressionVolume(raster { x, _ in Float(x) * 0.1 }) == 0)
    #expect(TerrainShape.depressionVolume(raster { x, z in x < 5 && z == 10 ? 0.5 : 1 }) == 0)
    let bands = [0.1, 0.2, 0.4, 0.8].map { Roughness.Band(windowM: $0, rmsM: 0.03 * pow($0, 0.7)) }
    let law = Roughness.powerLaw(bands)
    #expect(abs((law?.exponent ?? 0) - 0.7) < 1e-9 && abs((law?.amplitudeAt1M ?? 0) - 0.03) < 1e-9)
    #expect(Roughness.powerLaw([bands[0]]) == nil)
}

@Test func committedFixturesMatchTheGenerator() throws {
    let fm = FileManager.default
    let write = ProcessInfo.processInfo.environment["GROUNDSCAN_WRITE_FIXTURES"] == "1"
    if write { try fm.createDirectory(at: ScanFixture.folder, withIntermediateDirectories: true) }
    for (name, mode, walk) in [("field-65", GroundScan.Mode.field, ScanFixture.sharedField),
                               ("patch-65", GroundScan.Mode.patch, ScanFixture.sharedPatch)] {
        let log = try FrameLog.encode(walk.frames), truth = ScanFixture.floats(walk.truth)
        let recording = ScanRecording(
            name: name, mode: mode, placement: walk.placement, log: name + ".gsfl", frames: walk.frames.count,
            truth: name + ".truth.f32", startMarker: [walk.start.x, walk.start.y, walk.start.z],
            endMarker: [walk.end.x, walk.end.y, walk.end.z])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let description = try encoder.encode(recording)
        #expect(log.count < 2 << 20)
        for (file, data) in [(name + ".gsfl", log), (name + ".truth.f32", truth), (name + ".json", description)] {
            let url = ScanFixture.folder.appendingPathComponent(file)
            if write { try data.write(to: url, options: .atomic) }
            #expect(try Data(contentsOf: url) == data, "Regenerate \(file) with GROUNDSCAN_WRITE_FIXTURES=1.")
        }
        #expect(try FrameLog.frames(log).count == walk.frames.count)
    }
}

@Test func groundScanRefusesLinkedBundlesAndIntermediateFolders() throws {
    let root = try ScanFixture.temporary()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let (bundle, _, _) = try fieldBundle(in: root)
    let alias = root.appendingPathComponent("Alias.groundscan")
    try fm.createSymbolicLink(at: alias, withDestinationURL: bundle)
    #expect(throws: CaptureError.self) { try GroundScan.read(alias) }
    let parent = bundle.appendingPathComponent("measurements")
    try fm.createDirectory(at: parent, withIntermediateDirectories: false)
    try fm.moveItem(at: bundle.appendingPathComponent("coverage.u8"), to: parent.appendingPathComponent("coverage.u8"))
    try rewrite(bundle) { object in
        var files = object["files"] as? [[String: Any]] ?? []
        for index in files.indices where files[index]["path"] as? String == "coverage.u8" {
            files[index]["path"] = "measurements/coverage.u8"
        }
        object["files"] = files
    }
    _ = try GroundScan.read(bundle)
    let moved = root.appendingPathComponent("moved")
    try fm.moveItem(at: parent, to: moved)
    try fm.createSymbolicLink(at: parent, withDestinationURL: moved)
    #expect(throws: CaptureError.self) { try GroundScan.read(bundle) }
}
