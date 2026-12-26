import Foundation
import simd
import Testing
import CompanionFormat
@testable import GroundScan

@MainActor
private func temporaryStore() throws -> ScanStore {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("store-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return ScanStore(root: root)
}

@MainActor @Test func testLaunchDoesNotResetExistingWalksOrPreferences() throws {
    let fm = FileManager.default
    let original = try temporaryStore()
    defer { try? fm.removeItem(at: original.root) }
    let normal = LaunchOptions(arguments: [])
    let test = LaunchOptions(arguments: ["-resetFirstRun", "-resetStore"])
    #expect(normal.libraryRoot(documents: original.root) == original.root)
    let first = test.libraryRoot(documents: original.root)
    let next = test.libraryRoot(documents: original.root)
    try #require(first != next && first != original.root && next != original.root)
    try #require(first.deletingLastPathComponent().standardizedFileURL.path == fm.temporaryDirectory.standardizedFileURL.path)
    try fm.createDirectory(at: first, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: first) }
    let marker = first.appendingPathComponent("walk.gsfl")
    try Data([42]).write(to:marker)
    let reopened = ScanStore(root: next)
    defer { try? fm.removeItem(at: next) }
    #expect(reopened.scansFolder.deletingLastPathComponent().path == next.path)
    #expect(try Data(contentsOf:marker) == Data([42]))
    let suite = "GroundScanTests-" + UUID().uuidString
    let saved = try #require(UserDefaults(suiteName:suite))
    defer { saved.removePersistentDomain(forName:suite) }
    saved.set(0.4, forKey:"percentile")
    let local = test.settings(defaults:saved)
    #expect(local.percentile == 0.2)
    local.percentile = 0.1
    #expect(normal.settings(defaults:saved).percentile == 0.4)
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

/// Add synthetic camera colour and a known loop error to the bundled field.
@MainActor
private func colouredField(in store: ScanStore, drift: SIMD3<Float>, resize: Bool = false) async throws -> ScanController {
    let folder = try #require(ReplayScanSource.folder())
    let walk = try ReplayScanSource.recording(named: "field-65", in: folder)
    let log = try Data(contentsOf: folder.appendingPathComponent(walk.log))
    let first = try FrameLog.frame(0, in: log)
    let source = PausedWalk(walk.placement)
    let plan = ScanPlan(mode: walk.mode, side: walk.placement.side, cellM: walk.placement.cellM)
    let controller = ScanController(plan: plan, source: source, options: walk.options, recordColour: true,
                                    recordingsFolder: store.recordingsFolder)
    let running = Task { await controller.run() }
    defer { running.cancel() }
    source.send(.frame(first, rgb: nil))
    try await wait("the first field frame") { controller.hasFrame }
    await controller.setStartMarker()
    let rgb = [UInt8](repeating: 94, count: first.width * first.height * 3)
    for i in 1..<walk.frames {
        var frame = try FrameLog.frame(i, in: log)
        if resize && i == walk.frames / 2 {
            // A valid frame of another size. The live map must keep updating.
            frame.width = 1
            frame.height = 1
            frame.depthMM = [0]
            frame.confidence = [0]
        }
        if i == walk.frames - 1 { frame.position = first.position + drift }
        source.send(.frame(frame, rgb: rgb))
    }
    source.send(.finished)
    try await wait("the coloured field") { controller.replayFinished }
    controller.markReturn()
    await controller.finish()
    try #require(controller.phase == .review && controller.frames == walk.frames)
    await running.value
    try #require(controller.outcome?.orthophoto != nil && controller.coverage > 0.95)
    return controller
}

@Test @MainActor func changedFrameSizeKeepsTheWholeMapWithoutPublishingAPartialWalk() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let controller = try await colouredField(in: store, drift: SIMD3(2, 0, 0), resize: true)
    let live = try #require(controller.outcome)
    #expect(controller.incompleteWalk && !controller.canCorrectDrift)
    await controller.correctDrift(allowPhotoOmission: true)
    #expect(!controller.driftCorrected && controller.reviewRaster == live.raster)
    #expect(controller.outcome?.orthophoto == live.orthophoto)
    controller.save(notes: "full map", to: store, omitPhoto: true)
    let scan = try #require(controller.savedScan)
    let saved = try GroundScan.read(scan.url)
    #expect(!scan.hasRecording && saved.raster == live.raster)
    #expect(saved.manifest.studio.pointCount == live.pointCount && saved.manifest.studio.durationS == live.durationS)
    #expect(saved.manifest.notes == "full map" && saved.manifest.studio.driftCorrected == nil)
    #expect(saved.manifest.studio.loopClosureM == controller.loopClosure)
    #expect(!FileManager.default.fileExists(atPath: store.recording(for: scan.captureId).appendingPathComponent("recording.json").path))
}

@Test @MainActor func horizontalCorrectionRequiresConsentAndRestoresTheOriginalPhotoOnUndo() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let controller = try await colouredField(in: store, drift: SIMD3(2, 0, 0))
    let live = try #require(controller.outcome)
    let filled = try #require(live.slopeFill)
    controller.followSlopes(true)
    #expect(controller.canCorrectDrift && controller.correctionRemovesPhoto)
    await controller.correctDrift()
    #expect(!controller.driftCorrected && controller.reviewRaster == filled.raster)
    #expect(controller.outcome?.orthophoto == live.orthophoto)
    await controller.correctDrift(allowPhotoOmission: true)
    try #require(controller.driftCorrected && controller.correctionOmittedPhoto)
    #expect(controller.outcome?.orthophoto == nil && controller.reviewRaster != filled.raster)
    controller.followSlopes(false)
    controller.undoDriftCorrection()
    #expect(!controller.driftCorrected && controller.followsSlopes && controller.canCorrectDrift)
    #expect(controller.outcome?.orthophoto == live.orthophoto && controller.reviewRaster == filled.raster)
    #expect(controller.outcome?.pointCount == live.pointCount && controller.outcome?.durationS == live.durationS)
    await controller.correctDrift(allowPhotoOmission: true)
    controller.save(notes: "moved", to: store)
    let saved = try GroundScan.read(try #require(controller.savedURL))
    #expect(saved.manifest.file(role: GroundScan.Role.image) == nil && saved.manifest.studio.driftCorrected == true)
    #expect(saved.manifest.notes == "moved" && saved.raster == controller.reviewRaster)
    controller.undoDriftCorrection()
    #expect(controller.driftCorrected && controller.outcome?.orthophoto == nil)
}

@Test @MainActor func damagedLogCannotReplaceTheLiveReviewOrItsPhoto() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let controller = try await colouredField(in: store, drift: SIMD3(2, 0, 0))
    let live = try #require(controller.outcome)
    let folders = try FileManager.default.contentsOfDirectory(at: store.recordingsFolder, includingPropertiesForKeys: nil)
    let url = try #require(folders.first).appendingPathComponent("frames.gsfl")
    var bytes = try Data(contentsOf: url)
    let layout = try FrameLog.layout(bytes)
    let frameBytes = FrameLog.frameBytes(width: layout.width, height: layout.height)
    try Data(bytes.dropLast(frameBytes)).write(to: url)
    #expect(controller.incompleteWalk && !controller.canCorrectDrift)
    try bytes.write(to: url)
    #expect(controller.canCorrectDrift)
    bytes[0] ^= 1
    try bytes.write(to: url)
    await controller.correctDrift(allowPhotoOmission: true)
    #expect(controller.problem != nil && !controller.driftCorrected)
    #expect(controller.reviewRaster == live.raster && controller.outcome?.orthophoto == live.orthophoto)
    #expect(controller.incompleteWalk && !controller.canCorrectDrift)
    controller.save(notes: "still complete", to: store, omitPhoto: true)
    let scan = try #require(controller.savedScan)
    let saved = try GroundScan.read(scan.url)
    #expect(!scan.hasRecording && saved.raster == live.raster)
}

@Test @MainActor func savingWithoutDriftCorrectionRejectsAChangedHeader() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let controller = try await colouredField(in: store, drift: SIMD3(2, 0, 0))
    let original = try #require(controller.reviewRaster)
    let folders = try fm.contentsOfDirectory(at: store.recordingsFolder, includingPropertiesForKeys: nil)
    let folder = try #require(folders.first)
    let url = folder.appendingPathComponent("frames.gsfl")
    var damaged = try Data(contentsOf: url)
    damaged[4] ^= 1 // Same byte count, unsupported GSFL version.
    try damaged.write(to: url)
    #expect(controller.incompleteWalk && !controller.canCorrectDrift)
    let result = controller.save(notes: "safe map", to: store, omitPhoto: true)
    #expect(result == .saved)
    let scan = try #require(controller.savedScan)
    #expect(!scan.hasRecording)
    #expect(try scan.read().raster == original)
    #expect(!fm.fileExists(atPath: folder.appendingPathComponent("recording.json").path))
    #expect(try Data(contentsOf: url) == damaged)
}

@Test @MainActor func occupiedSidecarKeepsTheOriginalReviewAndSurvivesDiscard() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let controller = try await colouredField(in: store, drift: SIMD3(2, 0, 0))
    let live = try #require(controller.outcome)
    await controller.correctDrift(allowPhotoOmission: true)
    try #require(controller.driftCorrected)
    let folders = try fm.contentsOfDirectory(at: store.recordingsFolder, includingPropertiesForKeys: nil)
    let folder = try #require(folders.first)
    let metadata = folder.appendingPathComponent("recording.json")
    let other = Data("Keep the existing sidecar".utf8)
    try other.write(to: metadata)
    let result = controller.save(notes: "retry", to: store)
    #expect(result == .failed && controller.phase == .review && store.scans.isEmpty)
    #expect(controller.problem != nil && controller.savedURL == nil)
    controller.undoDriftCorrection()
    #expect(controller.reviewRaster == live.raster && controller.outcome?.orthophoto == live.orthophoto)
    controller.discard()
    #expect(try Data(contentsOf: metadata) == other)
    #expect(fm.fileExists(atPath: folder.appendingPathComponent("frames.gsfl").path))
}

@Test @MainActor func oversizedNotesKeepReviewUndoAndTheWalkUntilRetry() async throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let controller = try await colouredField(in: store, drift: SIMD3(2, 0, 0))
    let live = try #require(controller.outcome)
    let folders = try fm.contentsOfDirectory(at: store.recordingsFolder, includingPropertiesForKeys: nil)
    let folder = try #require(folders.first)
    let frames = folder.appendingPathComponent("frames.gsfl")
    let original = try Data(contentsOf: frames)
    await controller.correctDrift(allowPhotoOmission: true)
    try #require(controller.driftCorrected && controller.correctionOmittedPhoto)
    let reviewed = try #require(controller.reviewRaster)
    let notes = String(repeating: "\"", count: GroundScan.maximumManifestBytes / 2)
    let result = controller.save(notes: notes, to: store)
    #expect(result == .failed && controller.phase == .review)
    #expect(controller.problem?.contains("1 MiB") == true)
    #expect(controller.savedURL == nil && controller.savedScan == nil && store.scans.isEmpty)
    #expect(controller.reviewRaster == reviewed && controller.correctionOmittedPhoto)
    #expect(try fm.contentsOfDirectory(atPath: store.scansFolder.path).isEmpty)
    #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["frames.gsfl"])
    #expect(try Data(contentsOf: frames) == original)

    controller.undoDriftCorrection()
    #expect(controller.reviewRaster == live.raster && controller.outcome?.orthophoto == live.orthophoto)
    let shorter = "北側の杭 🌧️\n\"water\" / 12"
    let retry = controller.save(notes: shorter, to: store, omitPhoto: true)
    #expect(retry == .saved && controller.phase == .saved && controller.problem == nil)
    let scan = try #require(controller.savedScan)
    let saved = try scan.read()
    #expect(store.scans.count == 1 && scan.hasRecording)
    #expect(saved.manifest.notes == shorter && saved.raster == live.raster)
    #expect(try Data(contentsOf: frames) == original)
}

@Test @MainActor func verticalCorrectionRetainsPhotoAndEncodingFailureLeavesReviewOpen() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let controller = try await colouredField(in: store, drift: SIMD3(0, 0.25, 0))
    let photo = try #require(controller.outcome?.orthophoto)
    #expect(!controller.correctionRemovesPhoto)
    await controller.correctDrift()
    #expect(controller.driftCorrected && controller.outcome?.orthophoto == photo)
    let result = controller.save(notes: "vertical", to: store, encodePhoto: { _, _ in nil })
    #expect(result == .photoUnavailable && store.scans.isEmpty && controller.phase == .review)
    #expect(controller.outcome?.orthophoto == photo && controller.savedURL == nil)
    controller.save(notes: "vertical", to: store, omitPhoto: true)
    let saved = try GroundScan.read(try #require(controller.savedURL))
    #expect(saved.manifest.file(role: GroundScan.Role.image) == nil && saved.manifest.notes == "vertical")
    #expect(saved.manifest.studio.driftCorrected == true && saved.raster == controller.reviewRaster)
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

@Test @MainActor func stitchingFlatStripsPreservesTheBankAndBothRecordings() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }

    // A downward ray at each cell centre. Three observations qualify as a hit.
    // The west pass has a 25 cm vertical bias and a 50 cm bank at column 30.
    @MainActor
    func strip(_ columns: ClosedRange<Int>, bias: Float) async throws -> StoredScan {
        let source = PausedWalk(.field(startX: 0, startZ: 64, heading: 0, side: 65))
        let controller = ScanController(plan: ScanPlan(mode: .field, side: 65, cellM: 1), source: source,
                                        options: .init(), recordColour: false, recordingsFolder: store.recordingsFolder)
        let running = Task { await controller.run() }
        defer { running.cancel() }
        var frame = DepthFrame(timestamp: 0, width: 1, height: 1, intrinsics: SIMD4(1, 1, 0, 0),
                               position: SIMD3(0, 1 + bias, 64),
                               orientation: simd_quatf(ix: -0.5, iy: 0.5, iz: 0.5, r: 0.5),
                               depthMM: [0], confidence: [2])
        source.send(.frame(frame, rgb: nil))
        try await wait("the shared start marker") { controller.hasFrame }
        await controller.setStartMarker()
        for x in columns {
            frame.depthMM = [x == 30 ? 500 : 1000]
            for z in 0..<65 {
                frame.position = SIMD3(Float(x), 1 + bias, Float(z))
                for _ in 0..<3 {
                    frame.timestamp += 0.2
                    source.send(.frame(frame, rgb: nil))
                }
            }
        }
        source.send(.finished)
        try await wait("the strip to finish") { controller.replayFinished }
        await controller.finish()
        controller.save(notes: "Bank", to: store)
        return try #require(controller.savedScan)
    }

    let east = try await strip(32...34, bias: 0)
    let west = try await strip(30...32, bias: 0.25)
    let result = try GroundScan.read(try await store.stitch(east, with: west))
    #expect(result.manifest.studio.walks == 2 && result.raster.measuredCells == 5 * 65)
    let bank = 32 * 65 + 30
    #expect(result.raster.coverage[bank] == 2 && result.raster.height[bank] == 0.5)
    #expect(result.raster.height[bank + 1] == 0 && result.raster.height[bank + 2] == 0)
    let exact = try #require(result.heightCM)
    #expect(exact[bank * 2] == 50 && exact[bank * 2 + 1] == 0)
    store.reload()
    #expect(store.scans.count == 3 && store.scans.count(where: { $0.hasRecording }) == 2)
    #expect(try GroundScan.read(west.url).raster.height[bank] == 0.75)
    #expect(try GroundScan.read(east.url).raster.measuredCells == 3 * 65)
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

private func shortWalk() throws -> (recording: ScanRecording, log: Data) {
    var frame = DepthFrame(timestamp: 0, width: 2, height: 1, intrinsics: SIMD4(1, 1, 0, 0),
                           position: .zero, orientation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
                           depthMM: [1000, 1100], confidence: [2, 2])
    let first = frame
    frame.timestamp = 1
    let recording = ScanRecording(name: "", mode: .field,
                                  placement: .field(startX: 0, startZ: 0, heading: 0, side: 65),
                                  log: "frames.gsfl", frames: 2, endFrame: 1)
    return (recording, try FrameLog.encode([first, frame]))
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
    let walk = try shortWalk()
    try walk.log.write(to: frames)
    let url = try store.save(raster, mode: .field, details: details, walk: walk.recording)
    return (try #require(store.scans.first { $0.url.lastPathComponent == url.lastPathComponent }), frames)
}

@Test @MainActor func libraryRequiresACompleteWalkBeforeOfferingStitching() throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let (scan, frames) = try libraryField(in: store)
    let (other, _) = try libraryField(in: store)
    let (walk, bytes) = try shortWalk()
    let metadata = frames.deletingLastPathComponent().appendingPathComponent("recording.json")
    let original = try Data(contentsOf: metadata)
    #expect(store.stitchPartners(for: other) == [scan])
    var damaged = bytes
    damaged[0] ^= 1
    let one = Data(bytes.dropLast(FrameLog.frameBytes(width: 2, height: 1)))
    #expect(try FrameLog.layout(one).count == 1)
    for log in [damaged, one, Data(bytes.dropLast()), Data(bytes.prefix(3))] {
        try log.write(to: frames)
        store.reload()
        #expect(store.scans.first(where: { $0.captureId == scan.captureId })?.hasRecording == false)
        #expect(store.stitchPartners(for: other).isEmpty)
    }
    try bytes.write(to: frames)
    var badEnd = walk
    badEnd.endFrame = walk.frames
    var huge = walk
    huge.frames = Int.max
    for invalid in [try JSONEncoder().encode(badEnd), try JSONEncoder().encode(huge), Data("{}".utf8)] {
        try invalid.write(to: metadata)
        store.reload()
        #expect(store.stitchPartners(for: other).isEmpty)
    }
    try original.write(to: metadata)
    store.reload()
    #expect(store.stitchPartners(for: other) == [scan])
}

@Test @MainActor func failedBundleSaveWithdrawsOnlyItsOwnSidecarBeforeMapOnlyRetry() throws {
    let store = try temporaryStore()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: store.root) }
    let raster = ScanRaster(side: 65, cellM: 1, height: Array(repeating: 0, count: 65 * 65),
                            coverage: Array(repeating: 3, count: 65 * 65))
    let details = GroundScan.Details(app: .init(name: "Ground Scan", version: "0.1.0", build: "1"),
                                     device: .init(model: "Test", systemVersion: "27", capabilities: []))
    let folder = store.recording(for: details.captureId)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let frames = folder.appendingPathComponent("frames.gsfl")
    let metadata = folder.appendingPathComponent("recording.json")
    let (walk, bytes) = try shortWalk()
    try bytes.write(to: frames)
    #expect(throws: CancellationError.self) {
        try store.save(raster, mode: .field, details: details, walk: walk) {
            guard fm.fileExists(atPath: metadata.path) else { throw CaptureError("Expected the pending sidecar.") }
            throw CancellationError()
        }
    }
    #expect(!fm.fileExists(atPath: metadata.path) && store.scans.isEmpty)
    #expect(try Data(contentsOf: frames) == bytes)
    let prefix = Data(bytes.dropLast(FrameLog.frameBytes(width: 2, height: 1)))
    try prefix.write(to: frames)
    #expect(throws: CaptureError.self) { try store.save(raster, mode: .field, details: details, walk: walk) }
    #expect(!fm.fileExists(atPath: metadata.path))
    let saved = try store.save(raster, mode: .field, details: details)
    #expect(store.scans.count == 1 && store.scans.first?.hasRecording == false)
    #expect(try GroundScan.read(saved).raster == raster)
    #expect(try Data(contentsOf: frames) == prefix)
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
    let (walk, bytes) = try shortWalk()
    // Force the atomic metadata write to fail with an occupied destination.
    try fm.createDirectory(at: metadata, withIntermediateDirectories: true)
    try bytes.write(to: frames)
    #expect(throws: (any Error).self) { try store.save(raster, mode: .field, details: details, walk: walk) }
    store.reload()
    #expect(store.scans.isEmpty)
    #expect(try Data(contentsOf: frames) == bytes)
    try fm.removeItem(at: metadata)
    let prior = Data("A pre-existing recording description".utf8)
    try prior.write(to: metadata)
    #expect(throws: (any Error).self) { try store.save(raster, mode: .field, details: details, walk: walk) }
    #expect(try Data(contentsOf: metadata) == prior)
    try fm.removeItem(at: metadata)
    let url = try store.save(raster, mode: .field, details: details, walk: walk)
    #expect(store.scans.count == 1 && store.scans.first?.hasRecording == true)
    let saved = try JSONDecoder().decode(ScanRecording.self, from: Data(contentsOf: metadata))
    #expect(saved.name == url.deletingPathExtension().lastPathComponent)
    #expect(try Data(contentsOf: frames) == bytes)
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
    let original = try Data(contentsOf: frames)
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
    #expect(try Data(contentsOf: frames) == original)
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
    let original = try Data(contentsOf: frames)
    let selected = store.scans
    let file = scan.url.appendingPathComponent("height.f32")
    var replacement = try Data(contentsOf: file)
    replacement[0] ^= 1
    try replacement.write(to: file, options: .atomic)
    await store.deleteAll(selected)
    #expect(store.problem != nil && !store.deleting)
    #expect(try Data(contentsOf: file) == replacement)
    #expect(try Data(contentsOf: frames) == original)
    await store.delete(scan)
    #expect(store.problem != nil && store.scans.count == 1)
    #expect(try Data(contentsOf: file) == replacement)
    #expect(try Data(contentsOf: frames) == original)
}
