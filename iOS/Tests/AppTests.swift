import Foundation
import Testing
import CompanionFormat
@testable import GroundScan

@MainActor
private func temporaryStore() throws -> ScanStore {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("store-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return ScanStore(root: root)
}

@MainActor
private func wait(_ what: String, seconds: Double = 60, until done: () -> Bool) async throws {
    let end = Date().addingTimeInterval(seconds)
    while !done() {
        guard Date() < end else { throw CaptureError("Timed out waiting for \(what).") }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

/// Let the test press Finish between the start frame and the rest of the walk.
@MainActor
private final class PausedWalk: ScanSource {
    private let feed = AsyncStream.makeStream(of: ScanEvent.self)
    var events: AsyncStream<ScanEvent> { feed.stream }
    let isReplay = true
    let recordedPlacement: GridPlacement?
    private(set) var stops = 0

    init(_ placement: GridPlacement) { recordedPlacement = placement }
    func begin(mode: GroundScan.Mode, recordColour: Bool) { send(.tracking(.normal)) }
    func markerSet() {}
    func send(_ event: ScanEvent) { feed.continuation.yield(event) }
    func stop() {
        stops += 1
        feed.continuation.finish()
    }
}

@Test @MainActor func earlyFinishKeepsTheWalkAndLogOpenUntilRetry() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let folder = try #require(ReplayScanSource.folder())
    let walk = try ReplayScanSource.recording(named: "patch-65", in: folder)
    let log = try Data(contentsOf: folder.appendingPathComponent(walk.log))
    var empty = try FrameLog.frame(0, in: log)
    empty.confidence = Array(repeating: 0, count: empty.confidence.count)
    let source = PausedWalk(walk.placement)
    let plan = ScanPlan(mode: walk.mode, side: walk.placement.side, cellM: walk.placement.cellM)
    let controller = ScanController(plan: plan, source: source, options: walk.options, recordColour: false,
                                    recordingsFolder: store.recordingsFolder)
    let running = Task { await controller.run() }
    defer { running.cancel() }
    try await wait("tracking") { controller.tracking == .normal }
    source.send(.frame(empty, rgb: nil))
    try await wait("a frame with no reliable depth") { controller.hasFrame }
    await controller.setStartMarker()
    #expect(controller.frames == 1 && controller.points == 0)
    await controller.finish()
    #expect(controller.phase == .scanning && controller.problem != nil && controller.outcome == nil)
    try #require(source.stops == 0)

    for index in 0..<walk.frames {
        source.send(.frame(try FrameLog.frame(index, in: log), rgb: nil))
    }
    source.send(.finished)
    try await wait("the continued walk") { controller.replayFinished }
    #expect(controller.frames == walk.frames + 1 && controller.points > 0)
    await controller.finish()
    try #require(controller.phase == .review && controller.problem == nil && source.stops == 1)
    await running.value
    controller.save(notes: "Retry", to: store)
    try #require(controller.phase == .saved && store.scans.count == 1)
    let scan = try #require(store.scans.first)
    let saved = try GroundScan.read(scan.url)
    #expect(scan.hasRecording && saved.raster == controller.reviewRaster)
    let directory = store.recording(for: scan.captureId)
    let metadata = try Data(contentsOf: directory.appendingPathComponent("recording.json"))
    let recording = try JSONDecoder().decode(ScanRecording.self, from: metadata)
    #expect(recording.frames == walk.frames + 1 && recording.placement == walk.placement)
    let bytes = try Data(contentsOf: directory.appendingPathComponent(recording.log))
    var expected = Data(log.prefix(FrameLog.headerBytes))
    expected.append(FrameLog.encode(empty))
    expected.append(log.dropFirst(FrameLog.headerBytes))
    #expect(bytes == expected)
}

/// Run a bundled replay through the same controller the Scan screen uses.
@MainActor
private func replay(_ name: String, into store: ScanStore, correctDrift: Bool = false,
                    followSlopes: Bool = false) async throws -> (ScanController, URL, ScanRecording) {
    let folder = try #require(ReplayScanSource.folder())
    let source = try ReplayScanSource(name: name, folder: folder, framesPerSecond: 6000)
    let recording = source.recording
    let plan = ScanPlan(mode: recording.mode, side: recording.placement.side, cellM: recording.placement.cellM, replay: name)
    let controller = ScanController(plan: plan, source: source, options: recording.options, recordColour: true,
                                    recordingsFolder: store.recordingsFolder)
    let running = Task { await controller.run() }
    try await wait("the first frame") { controller.hasFrame }
    #expect(controller.phase == .aiming && controller.tracking == .normal)
    await controller.setStartMarker()
    #expect(controller.phase == .scanning && controller.placement == recording.placement)
    try await wait("the replay to end") { controller.replayFinished }
    #expect(controller.frames == recording.frames)
    controller.markReturn()
    await controller.finish()
    #expect(controller.phase == .review)
    if followSlopes {
        let original = try #require(controller.reviewRaster)
        let proposal = try #require(controller.outcome?.slopeFill)
        #expect(!controller.followsSlopes)
        controller.followSlopes(true)
        #expect(controller.reviewRaster == proposal.raster && controller.reviewRaster != original)
        controller.followSlopes(false)
        #expect(controller.reviewRaster == original)
        controller.followSlopes(true)
    }
    if correctDrift {
        #expect(controller.canCorrectDrift)
        await controller.correctDrift()
        #expect(controller.driftCorrected && !controller.canCorrectDrift)
    }
    controller.save(notes: "  replayed  ", to: store)
    await running.value
    #expect(controller.phase == .saved && controller.problem == nil)
    return (controller, try #require(controller.savedURL), recording)
}

@Test @MainActor func slopeFillSurvivesDriftRebuildAndMatchesSavedField() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let (controller, url, _) = try await replay("field-65", into: store, correctDrift: true, followSlopes: true)
    let fit = try #require(controller.outcome?.slopeFill)
    let saved = try GroundScan.read(url)
    #expect(saved.manifest.studio.driftCorrected == true)
    #expect(saved.manifest.studio.slopeFilledCells == fit.cells)
    #expect(saved.raster == fit.raster && saved.raster == controller.reviewRaster)
    controller.followSlopes(false)
    #expect(controller.followsSlopes)
}

@Test @MainActor func fieldReplayFillsTheGridAndSavesTheStudioFormat() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let (controller, url, recording) = try await replay("field-65", into: store)
    #expect(controller.coverage > 0.95 && controller.map != nil && controller.shaded != nil)
    #expect(controller.distanceM > 1100 && controller.guide != nil)
    #expect(try #require(controller.loopClosure).acceptable)

    let capture = try GroundScan.read(url)
    let studio = capture.manifest.studio
    #expect(studio.mode == .field && studio.side == 65 && studio.filledCells > 0)
    #expect(capture.manifest.notes == "replayed" && capture.manifest.device.capabilities == ["replay"])
    #expect(capture.manifest.clock.source == "replay" && capture.heightCM?.count == 65 * 65 * 2)
    #expect(try #require(studio.durationS) > 1000)
    // The phone-side pipeline recovers the known surface to the same accuracy as the Mac test.
    let folder = try #require(ReplayScanSource.folder())
    let truthData = try Data(contentsOf: folder.appendingPathComponent(try #require(recording.truth)))
    let truth = truthData.withUnsafeBytes { raw in
        (0..<raw.count / 4).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
    }
    var total = 0.0
    for i in truth.indices { total += Double(capture.raster.height[i] - truth[i]) * Double(capture.raster.height[i] - truth[i]) }
    #expect((total / Double(truth.count)).squareRoot() < 0.02)

    // The walk's frames were recorded beside the library for later correction.
    let recorded = store.recording(for: try #require(UUID(uuidString: capture.manifest.captureId)))
    let saved = try JSONDecoder().decode(ScanRecording.self, from: Data(contentsOf: recorded.appendingPathComponent("recording.json")))
    #expect(saved.frames == recording.frames && saved.placement == recording.placement && saved.loopClosure != nil)
    let log = try Data(contentsOf: recorded.appendingPathComponent("frames.gsfl"))
    #expect(log == (try Data(contentsOf: folder.appendingPathComponent(recording.log))))

    #expect(store.scans.count == 1)
    let listed = try #require(store.scans.first)
    #expect(listed.mode == .field && listed.bytes > 30_000 && listed.hasRecording && !listed.hasPuddles)
    try store.setPuddles(PuddleOutlines(outlines: [[SIMD2(10, 10), SIMD2(14, 10), SIMD2(14, 13)]]), for: listed)
    #expect(store.scans.first?.hasPuddles == true)
    #expect(try GroundScan.read(url).puddles?.outlines.count == 1)
    await store.delete(try #require(store.scans.first))
    #expect(store.scans.isEmpty && !FileManager.default.fileExists(atPath: recorded.path))
}

@Test @MainActor func patchReplaySavesRoughnessAndStoreOrdersNewestFirst() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let (_, url, _) = try await replay("patch-65", into: store)
    let capture = try GroundScan.read(url)
    #expect(capture.manifest.studio.mode == .patch && capture.roughness?.count == 3 && capture.heightCM == nil)
    #expect(capture.manifest.studio.loopClosureM != nil)

    // A second, older capture sorts after it.
    var details = GroundScan.Details(app: .init(name: "Ground Scan", version: "0.1.0", build: "1"),
                                     device: .init(model: "iPhone17,1", systemVersion: "27.0", capabilities: ["lidar"]))
    details.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
    let older = try store.save(capture.raster, mode: .patch, details: details)
    #expect(store.scans.map(\.url.lastPathComponent) == [url.lastPathComponent, older.lastPathComponent])
    #expect(store.bytesUsed > 0)
    // Two scans in the same minute get different names.
    #expect(try store.save(capture.raster, mode: .patch, details: details) != older)
    await store.deleteAll()
    #expect(store.scans.isEmpty && store.bytesUsed == 0)
}

@Test @MainActor func driftCorrectionAndStitchingRebuildFromTheRecordedFrames() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let (_, first, recording) = try await replay("field-65", into: store)
    let (_, second, _) = try await replay("field-65", into: store, correctDrift: true)
    let original = try GroundScan.read(first)
    #expect(original.manifest.studio.driftCorrected == nil)
    let corrected = try GroundScan.read(second)
    #expect(corrected.manifest.studio.driftCorrected == true)
    // The sample walk has no drift, so the corrected map is the same map.
    #expect(corrected.raster == original.raster)

    // The temporary directory may appear as /var on save and /private/var
    // in a listing. Check both standardized file paths and recording identity.
    let base = try #require(store.scans.first { $0.url.standardizedFileURL.path == first.standardizedFileURL.path })
    #expect(base.captureId.uuidString == original.manifest.captureId)
    let partners = store.stitchPartners(for: base)
    #expect(partners.map(\.url.standardizedFileURL.path) == [second.standardizedFileURL.path])
    #expect(partners.map(\.captureId.uuidString) == [corrected.manifest.captureId])
    let stitched = try GroundScan.read(try await store.stitch(base, with: try #require(partners.first)))
    #expect(stitched.manifest.studio.walks == 2 && stitched.manifest.notes?.hasPrefix("Stitched from ") == true)
    #expect(stitched.manifest.captureId != corrected.manifest.captureId && store.scans.count == 3)
    let folder = try #require(ReplayScanSource.folder())
    let truthData = try Data(contentsOf: folder.appendingPathComponent(try #require(recording.truth)))
    var total = 0.0
    for i in 0..<65 * 65 {
        let truth = Float(bitPattern: UInt32(littleEndian: truthData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) }))
        total += Double(stitched.raster.height[i] - truth) * Double(stitched.raster.height[i] - truth)
    }
    #expect((total / Double(65 * 65)).squareRoot() < 0.02)
    // The stitched scan has no frames of its own, so it is not offered for stitching again.
    let result = try #require(store.scans.first { $0.captureId.uuidString == stitched.manifest.captureId })
    #expect(!result.hasRecording && store.stitchPartners(for: result).isEmpty)
}

@Test @MainActor func discardingAScanRemovesItsRecording() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let folder = try #require(ReplayScanSource.folder())
    let source = try ReplayScanSource(name: "patch-65", folder: folder, framesPerSecond: 6000)
    let controller = ScanController(plan: ScanPlan(mode: .patch, side: 65, cellM: 0.02, replay: "patch-65"), source: source,
                                    options: source.recording.options, recordColour: false,
                                    recordingsFolder: store.recordingsFolder)
    let running = Task { await controller.run() }
    try await wait("the first frame") { controller.hasFrame }
    await controller.setStartMarker()
    try await wait("some frames") { controller.frames > 20 }
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.recordingsFolder.path).count == 1)
    controller.discard()
    await running.value
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.recordingsFolder.path).isEmpty)
}

@Test @MainActor func settingsKeepTheirDefaultsAndRejectStoredNonsense() throws {
    let suite = "settings-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = ScanSettings(defaults: defaults)
    #expect(settings.percentile == 0.20 && settings.maximumDistanceM == 4 && settings.fieldSide == 65)
    #expect(settings.options == ScanGrid.Options() && settings.recordColour)
    settings.includeMediumConfidence = true
    settings.fieldSide = 129
    defaults.set(9.0, forKey: "percentile")
    let again = ScanSettings(defaults: defaults)
    #expect(again.options.minimumConfidence == 1 && again.fieldSide == 129 && again.percentile == 0.20)
    let launch = LaunchOptions(arguments: ["app", "-skipFirstRun", "-replayRate", "300"])
    #expect(launch.skipFirstRun && !launch.resetStore && launch.replayRate == 300)
}

@Test func mapImagesHaveTheGridSizeAndTheOrthophotoRoundTrips() throws {
    let side = 9
    let raster = ScanRaster(side: side, cellM: 1, height: (0..<side * side).map { Float($0 % side) * 0.1 },
                            coverage: (0..<side * side).map { $0 == 40 ? 1 : 3 })
    let shaded = MapImage.shaded(raster)
    #expect(shaded.count == side * side * 4)
    // A filled cell is tinted blue against its measured neighbours.
    #expect(Int(shaded[40 * 4 + 2]) > Int(shaded[39 * 4 + 2]))
    let image = try #require(MapImage.image(width: side, height: side, rgba: shaded))
    #expect(image.width == side && image.height == side)
    let live = MapImage.coverage(heights: raster.height, coverage: (0..<side * side).map { $0 < side ? 0 : 3 }, side: side)
    #expect(live[0] < 40 && live[side * 4 + 1] > 60)
    var rgb = [UInt8](repeating: 0, count: 64 * 64 * 3)
    for i in 0..<64 * 64 { rgb[i * 3 + 1] = 200 }
    if let heic = MapImage.heic(rgb: rgb, side: 64) {
        let decoded = try #require(MapImage.decode(heic))
        #expect(decoded.width == 64 && decoded.height == 64)
    } else {
        print("HEIC encoding is not available here; the orthophoto is optional and is left out.")
    }
    #expect(MapImage.heic(rgb: [1, 2, 3], side: 64) == nil)
}

@Test func simulatorReportsNoLidar() {
    #if targetEnvironment(simulator)
    #expect(!Capabilities.current.lidar && Capabilities.current.names.isEmpty)
    #endif
}

@MainActor
private func libraryField(in store: ScanStore) throws -> (scan: StoredScan, frames: URL) {
    let raster = ScanRaster(side: 65, cellM: 1, height: Array(repeating: 0, count: 65 * 65),
                            coverage: Array(repeating: 3, count: 65 * 65))
    let details = GroundScan.Details(app: .init(name: "Ground Scan", version: "0.1.0", build: "1"),
                                     device: .init(model: "Test", systemVersion: "27", capabilities: []))
    let folder = store.recordingsFolder.appendingPathComponent(details.captureId.uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let frames = folder.appendingPathComponent("frames.gsfl")
    try Data("walk".utf8).write(to: frames)
    try Data("{}".utf8).write(to: folder.appendingPathComponent("recording.json"))
    let url = try store.save(raster, mode: .field, details: details)
    return (try #require(store.scans.first { $0.url.lastPathComponent == url.lastPathComponent }), frames)
}

@Test @MainActor func copiedScansShareTheWalkUntilTheLastCopyIsDeleted() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, frames) = try libraryField(in: store)
    let copy = store.scansFolder.appendingPathComponent("Duplicate.groundscan", isDirectory: true)
    // A copy made in Files after the library was shown must keep the walk.
    try fm.copyItem(at: scan.url, to: copy)
    await store.delete(scan)
    #expect(fm.fileExists(atPath: frames.path))
    let remaining = try #require(store.scans.first)
    #expect(remaining.hasRecording && remaining.url.lastPathComponent == copy.lastPathComponent)
    try fm.copyItem(at: copy, to: scan.url)
    store.reload()
    #expect(store.stitchPartners(for: remaining).isEmpty)
    await store.delete(remaining)
    #expect(fm.fileExists(atPath: frames.path))
    await store.delete(try #require(store.scans.first))
    #expect(!fm.fileExists(atPath: frames.path) && store.scans.isEmpty)
}

@Test @MainActor func staleDeleteCannotRemoveAReplacementScan() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let first = try libraryField(in: store)
    let second = try libraryField(in: store)
    try fm.removeItem(at: first.scan.url)
    try fm.moveItem(at: second.scan.url, to: first.scan.url)
    await store.delete(first.scan)
    #expect(store.problem != nil)
    #expect(fm.fileExists(atPath: first.scan.url.path))
    #expect(fm.fileExists(atPath: first.frames.path) && fm.fileExists(atPath: second.frames.path))
    #expect(store.scans.first?.captureId == second.scan.captureId)
}

@Test @MainActor func incompleteLibraryDoesNotLoseWalksOrCrashOnInvalidGridSizes() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, frames) = try libraryField(in: store)
    let broken = store.scansFolder.appendingPathComponent("Incomplete.groundscan", isDirectory: true)
    try fm.copyItem(at: scan.url, to: broken)
    let file = broken.appendingPathComponent(CaptureBundle.manifestName)
    var manifest = try JSONDecoder().decode(GroundScan.Manifest.self, from: Data(contentsOf: file))
    manifest.studio.side = Int.max
    try JSONEncoder().encode(manifest).write(to: file)
    store.reload()
    #expect(store.scans == [scan])
    await store.delete(scan)
    #expect(store.scans.isEmpty && fm.fileExists(atPath: frames.path))
    manifest.studio.side = 65
    manifest.captureId = "invalid"
    try JSONEncoder().encode(manifest).write(to: file)
    store.reload()
    #expect(store.scans.isEmpty)
}

@Test @MainActor func failedWalkMetadataSaveCanRetryWithoutDuplicateScan() throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let raster = ScanRaster(side: 65, cellM: 1, height: Array(repeating: 0, count: 65 * 65),
                            coverage: Array(repeating: 3, count: 65 * 65))
    let details = GroundScan.Details(app: .init(name: "Ground Scan", version: "0.1.0", build: "1"),
                                     device: .init(model: "Test", systemVersion: "27", capabilities: []))
    let folder = store.recording(for: details.captureId)
    let metadata = folder.appendingPathComponent("recording.json")
    let frames = folder.appendingPathComponent("frames.gsfl")
    let walk = ScanRecording(name: "", mode: .field,
                             placement: .field(startX: 0, startZ: 0, heading: 0, side: 65),
                             log: "frames.gsfl", frames: 1)
    // Force the atomic metadata write to fail with an occupied destination.
    try fm.createDirectory(at: metadata, withIntermediateDirectories: true)
    try Data("walk".utf8).write(to: frames)
    #expect(throws: (any Error).self) { try store.save(raster, mode: .field, details: details, walk: walk) }
    store.reload()
    #expect(store.scans.isEmpty)
    #expect(try Data(contentsOf: frames) == Data("walk".utf8))
    try fm.removeItem(at: metadata)
    let url = try store.save(raster, mode: .field, details: details, walk: walk)
    #expect(store.scans.count == 1 && store.scans.first?.hasRecording == true)
    let saved = try JSONDecoder().decode(ScanRecording.self, from: Data(contentsOf: metadata))
    #expect(saved.name == url.deletingPathExtension().lastPathComponent)
    #expect(try Data(contentsOf: frames) == Data("walk".utf8))
}

@Test @MainActor func deleteAllLeavesUnlistedFilesAndUnfinishedWalksAlone() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, frames) = try libraryField(in: store)
    let note = store.scansFolder.appendingPathComponent("Notes.txt")
    let walk = store.recording(for: UUID()).appendingPathComponent("frames.gsfl")
    let extra = store.recordingsFolder.appendingPathComponent("Original.bin")
    try fm.createDirectory(at: walk.deletingLastPathComponent(), withIntermediateDirectories: true)
    for file in [note, walk, extra] { try Data("Keep me".utf8).write(to: file) }
    await store.deleteAll()
    #expect(!fm.fileExists(atPath: scan.url.path))
    #expect(!fm.fileExists(atPath: frames.path))
    for file in [note, walk, extra] { #expect((try? Data(contentsOf: file)) == Data("Keep me".utf8)) }
}

@Test @MainActor func deletionKeepsUnlistedFilesInsideScansAndRecordings() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let first = try libraryField(in: store)
    let second = try libraryField(in: store)
    let note = first.scan.url.appendingPathComponent("private.txt")
    let extra = second.frames.deletingLastPathComponent().appendingPathComponent("backup.txt")
    for file in [note, extra] { try Data("Keep me".utf8).write(to: file) }
    await store.deleteAll()
    #expect(store.problem != nil)
    for file in [note, extra] { #expect((try? Data(contentsOf: file)) == Data("Keep me".utf8)) }
    #expect(fm.fileExists(atPath: first.frames.path))
    #expect(fm.fileExists(atPath: first.scan.url.path))
}

@Test @MainActor func puddleSaveKeepsAPrivateFileAndOnlySharesTheRetriedEdit() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, frames) = try libraryField(in: store)
    let file = scan.url.appendingPathComponent("puddles.json")
    let note = Data("Do not share".utf8)
    try note.write(to: file)
    let outlines = PuddleOutlines(outlines: [[[10, 10], [14, 10], [14, 13]]])
    #expect(throws: CaptureError.self) { try store.setPuddles(outlines, for: scan) }
    #expect(try Data(contentsOf: file) == note)
    let prior = try await scan.prepareShare()
    #expect(!fm.fileExists(atPath: prior.url.appendingPathComponent("puddles.json").path))
    let privateFile = scan.url.appendingPathComponent("notes.json")
    try fm.moveItem(at: file, to: privateFile)
    try store.setPuddles(outlines, for: scan)
    let saved = try #require(store.scans.first)
    #expect(saved.hasPuddles && saved.hasRecording)
    let shared = try await saved.prepareShare()
    #expect(try GroundScan.read(shared.url).puddles == outlines)
    #expect(!fm.fileExists(atPath: shared.url.appendingPathComponent("notes.json").path))
    #expect(try Data(contentsOf: privateFile) == note)
    #expect(try Data(contentsOf: frames) == Data("walk".utf8))
}

@Test @MainActor func staleScanCannotOverwritePuddlesOrDeleteAnotherRevision() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, frames) = try libraryField(in: store)
    let other = PuddleOutlines(outlines: [[SIMD2(10, 10), SIMD2(14, 10), SIMD2(14, 13)]])
    try GroundScan.setPuddles(other, in: scan.url)
    #expect(throws: CaptureError.self) { try store.setPuddles(PuddleOutlines(outlines: []), for: scan) }
    #expect(try GroundScan.read(scan.url).puddles == other)
    await store.delete(scan)
    #expect(store.problem != nil)
    #expect(fm.fileExists(atPath: frames.path))
    #expect(fm.fileExists(atPath: scan.url.path))
}

@Test @MainActor func sharedScanContainsOnlyVerifiedFilesAndOutlivesTheSource() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, _) = try libraryField(in: store)
    let extra = scan.url.appendingPathComponent("not-for-sharing.txt")
    try Data("Keep this private".utf8).write(to: extra)
    let capture = try scan.read()
    let staging: URL
    do {
        let snapshot = try await scan.prepareShare()
        staging = snapshot.url.deletingLastPathComponent()
        #expect(snapshot.url.lastPathComponent == scan.url.lastPathComponent)
        #expect(try Set(fm.contentsOfDirectory(atPath: snapshot.url.path)) ==
                Set(capture.manifest.files.map(\.path) + [CaptureBundle.manifestName]))
        #expect(try Data(contentsOf: extra) == Data("Keep this private".utf8))
        try fm.removeItem(at: scan.url)
        #expect(try GroundScan.read(snapshot.url).manifest == capture.manifest)
    }
    #expect(!fm.fileExists(atPath: staging.path))
}

@Test @MainActor func sharingRejectsStaleAndCorruptCaptures() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let first = try libraryField(in: store)
    let second = try libraryField(in: store)
    let cancelled = Task { @MainActor in try await first.scan.prepareShare() }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
    try fm.removeItem(at: first.scan.url)
    try fm.moveItem(at: second.scan.url, to: first.scan.url)
    await #expect(throws: CaptureError.self) { _ = try await first.scan.prepareShare() }
    store.reload()
    let fresh = try #require(store.scans.first)
    try Data("broken".utf8).write(to: fresh.url.appendingPathComponent("height.u16"))
    await #expect(throws: CaptureError.self) { _ = try await fresh.prepareShare() }
}

@Test @MainActor func confirmedDeletionKeepsNewScansAndSharedRecordings() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let first = try libraryField(in: store)
    let selected = store.scans
    let next = try libraryField(in: store)
    let copy = store.scansFolder.appendingPathComponent("Copy.groundscan", isDirectory: true)
    try fm.copyItem(at: first.scan.url, to: copy)
    await store.deleteAll(selected)
    #expect(!fm.fileExists(atPath: first.scan.url.path))
    #expect(fm.fileExists(atPath: first.frames.path))
    #expect(fm.fileExists(atPath: next.frames.path))
    #expect(store.scans.count == 2)
    #expect(store.scans.contains { $0.captureId == next.scan.captureId })
    #expect(store.scans.contains { $0.url.lastPathComponent == copy.lastPathComponent })
}

@Test @MainActor func changedPayloadWithTheSameSizeKeepsItsScanAndWalk() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, frames) = try libraryField(in: store)
    let selected = store.scans
    let file = scan.url.appendingPathComponent("height.f32")
    var replacement = try Data(contentsOf: file)
    replacement[0] ^= 1
    try replacement.write(to: file, options: .atomic)
    await store.deleteAll(selected)
    #expect(store.problem != nil && !store.deleting)
    #expect(try Data(contentsOf: file) == replacement)
    #expect(try Data(contentsOf: frames) == Data("walk".utf8))
    await store.delete(scan)
    #expect(store.problem != nil && store.scans.count == 1)
    #expect(try Data(contentsOf: file) == replacement)
    #expect(try Data(contentsOf: frames) == Data("walk".utf8))
}
