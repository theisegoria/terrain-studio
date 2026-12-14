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
    let recorded = store.recording(for: capture.manifest.captureId)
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
    store.delete(try #require(store.scans.first))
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
    store.deleteAll()
    #expect(store.scans.isEmpty && store.bytesUsed == 0)
}

@Test @MainActor func driftCorrectionAndStitchingRebuildFromTheRecordedFrames() async throws {
    let store = try temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.root) }
    let (_, first, recording) = try await replay("field-65", into: store)
    let (_, second, _) = try await replay("field-65", into: store, correctDrift: true)
    #expect(try GroundScan.read(first).manifest.studio.driftCorrected == nil)
    let corrected = try GroundScan.read(second)
    #expect(corrected.manifest.studio.driftCorrected == true)
    // The sample walk has no drift, so the corrected map is the same map.
    #expect(corrected.raster == (try GroundScan.read(first).raster))

    let base = try #require(store.scans.first { $0.url == first })
    let partners = store.stitchPartners(for: base)
    #expect(partners.map(\.url) == [second])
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
    let result = try #require(store.scans.first { $0.captureId == stitched.manifest.captureId })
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
