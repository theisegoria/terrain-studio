import Foundation
import Observation
import CoreGraphics
import UIKit
import CompanionFormat

/// What the Mode screen hands to the Scan screen.
struct ScanPlan: Hashable, Sendable {
    var mode: GroundScan.Mode
    var side: Int
    var cellM: Double
    /// Name of a bundled recording to replay instead of scanning live.
    var replay: String?
}

/// Owns the grid and the frame log off the main thread.
actor ScanWorker {
    struct Snapshot: Sendable {
        var rgba: [UInt8]
        var coverage: Double
        var side: Int
    }

    struct Outcome: Sendable {
        var raster: ScanRaster
        var slopeFill: ScanRaster.SlopeFill?
        var pointCount: Int
        var orthophoto: [UInt8]?
        var durationS: Double
        var frames: Int
    }

    private var grid: ScanGrid
    private var log: FileHandle?
    private var logSize: (width: Int, height: Int)?
    private var finished = false
    private var frames = 0
    private var firstTimestamp: Double?
    private var lastTimestamp = 0.0
    private(set) var logProblem: String?

    init(placement: GridPlacement, options: ScanGrid.Options, log url: URL?) throws {
        grid = try ScanGrid(placement: placement, options: options)
        if let url {
            let fm = FileManager.default
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Open while unlocked; the finished recording is fully protected on save.
            guard fm.createFile(atPath: url.path, contents: nil,
                                attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]) else {
                throw CaptureError("Could not create the recording of this walk.")
            }
            log = try FileHandle(forWritingTo: url)
        }
    }

    /// Add a frame to the grid and the log. Returns frames and points so far.
    func add(_ frame: DepthFrame, rgb: [UInt8]?) -> (frames: Int, points: Int)? {
        guard !finished else { return nil }
        if let rgb { grid.add(frame, rgb: rgb) } else { grid.add(frame) }
        frames += 1
        firstTimestamp = firstTimestamp ?? frame.timestamp
        lastTimestamp = frame.timestamp
        if let log {
            do {
                if logSize == nil {
                    logSize = (frame.width, frame.height)
                    try log.write(contentsOf: FrameLog.header(width: frame.width, height: frame.height))
                }
                if let logSize, logSize == (frame.width, frame.height) {
                    try log.write(contentsOf: FrameLog.encode(frame))
                }
            } catch {
                // The grid is still good. Only later drift correction needs the log.
                logProblem = error.localizedDescription
                try? log.close()
                self.log = nil
            }
        }
        return (frames, grid.pointCount)
    }

    func vote(_ votes: [MeshVote]) {
        guard !finished else { return }
        for vote in votes { grid.vote(vote.point, isGround: vote.isGround) }
    }

    func snapshot() -> Snapshot {
        let coverage = grid.coverage
        let measured = coverage.count { $0 >= 2 }
        return Snapshot(rgba: MapImage.coverage(heights: grid.meanHeights(), coverage: coverage, side: grid.placement.side),
                        coverage: Double(measured) / Double(max(1, coverage.count)), side: grid.placement.side)
    }

    func finish() throws -> Outcome {
        // An early Finish can fail before a cell has enough depth hits.
        // Keep the same grid and log open for the rest of that walk.
        let raster = try grid.raster()
        finished = true
        try? log?.synchronize()
        try? log?.close()
        log = nil
        return Outcome(raster: raster, slopeFill: raster.followingFieldSlopes(),
                       pointCount: grid.pointCount, orthophoto: grid.orthophoto(),
                       durationS: lastTimestamp - (firstTimestamp ?? lastTimestamp), frames: frames)
    }
}

/// Drives one scan from the start marker to a saved bundle.
@MainActor
@Observable
final class ScanController {
    enum Phase: Equatable { case aiming, scanning, finishing, review, saved }

    let plan: ScanPlan
    let options: ScanGrid.Options
    let recordColour: Bool
    private(set) var phase = Phase.aiming
    private(set) var tracking = TrackingQuality.unavailable
    private(set) var coverage = 0.0
    private(set) var frames = 0
    private(set) var points = 0
    private(set) var distanceM = 0.0
    private(set) var map: CGImage?
    private(set) var depthImage: CGImage?
    private(set) var camera: CGImage?
    private(set) var guide: PassPlan.Guide?
    /// Walker position as a fractional column and row, and heading in radians.
    private(set) var position: SIMD2<Double>?
    private(set) var heading = 0.0
    private(set) var placement: GridPlacement?
    private(set) var passPlan: PassPlan?
    private(set) var replayFinished = false
    private(set) var loopClosure: LoopClosure?
    private(set) var outcome: ScanWorker.Outcome?
    private(set) var followsSlopes = false
    var reviewRaster: ScanRaster? {
        if followsSlopes, let fill = outcome?.slopeFill { return fill.raster }
        return outcome?.raster
    }
    private(set) var shaded: CGImage?
    private(set) var savedURL: URL?
    private(set) var savedScan: StoredScan?
    private(set) var problem: String?
    private(set) var warnings: [String] = []
    var hasFrame: Bool { latest != nil }

    private let source: any ScanSource
    private let recordingsFolder: URL?
    private var worker: ScanWorker?
    private var latest: DepthFrame?
    private var path = PathLength()
    private var startMarker: SIMD3<Float>?
    private var endMarker: SIMD3<Float>?
    private var endFrame: Int?
    private(set) var driftCorrected = false
    private(set) var correcting = false
    private var captureId = UUID()
    private var created = Date()
    private var lastSnapshot = Date.distantPast
    private var lastDepthImage = Date.distantPast

    init(plan: ScanPlan, source: any ScanSource, options: ScanGrid.Options, recordColour: Bool,
         recordingsFolder: URL?) {
        self.plan = plan
        self.source = source
        self.options = options
        self.recordColour = recordColour
        self.recordingsFolder = recordingsFolder
    }

    /// Consume the source until it stops. Call once, from the Scan screen's task.
    func run() async {
        UIDevice.current.isBatteryMonitoringEnabled = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        source.begin(mode: plan.mode, recordColour: recordColour)
        for await event in source.events {
            switch event {
            case .frame(let frame, let rgb): await consume(frame, rgb: rgb)
            case .preview(let preview): camera = preview.image
            case .tracking(let quality): tracking = quality
            case .votes(let votes): await worker?.vote(votes)
            case .finished:
                replayFinished = true
                await refreshMap()
            case .failed(let message): problem = message
            }
        }
    }

    private func consume(_ frame: DepthFrame, rgb: [UInt8]?) async {
        latest = frame
        let now = Date()
        if now.timeIntervalSince(lastDepthImage) >= 0.1 {
            lastDepthImage = now
            depthImage = MapImage.depth(frame)
        }
        // A frame can arrive while Finish is waiting for the worker. The
        // worker accepts it after a failed attempt and ignores it after success.
        guard phase == .scanning || phase == .finishing, let worker, let placement,
              let progress = await worker.add(frame, rgb: rgb) else { return }
        frames = progress.frames
        points = progress.points
        path.add(frame.position)
        distanceM = path.metres
        position = placement.cell(x: Double(frame.position.x), z: Double(frame.position.z))
        heading = Double(frame.heading) - placement.yaw
        guide = passPlan?.guide(x: Double(frame.position.x), z: Double(frame.position.z))
        if now.timeIntervalSince(lastSnapshot) >= 0.5 {
            lastSnapshot = now
            await refreshMap()
            refreshWarnings()
        }
    }

    private func refreshMap() async {
        guard let worker else { return }
        let snapshot = await worker.snapshot()
        coverage = snapshot.coverage
        map = MapImage.image(width: snapshot.side, height: snapshot.side, rgba: snapshot.rgba)
    }

    private func refreshWarnings() {
        var found = [String]()
        let level = UIDevice.current.batteryLevel
        if level >= 0, level < 0.2 { found.append("Battery below 20%. Finish this pass and save.") }
        switch ProcessInfo.processInfo.thermalState {
        case .serious: found.append("The phone is hot. Depth quality may drop; consider pausing in the shade.")
        case .critical: found.append("The phone is very hot. Finish now so the scan is not lost.")
        default: break
        }
        warnings = found
    }

    /// Stand on the start marker facing along the first pass, then call this.
    func setStartMarker() async {
        guard phase == .aiming, let frame = latest else { return }
        let x = Double(frame.position.x), z = Double(frame.position.z), facing = Double(frame.heading)
        let placement = source.recordedPlacement ?? (plan.mode == .field
            ? GridPlacement.field(startX: x, startZ: z, heading: facing, side: plan.side, cellM: plan.cellM)
            : GridPlacement.patch(centreX: x, centreZ: z, heading: facing, side: plan.side, cellM: plan.cellM))
        captureId = UUID()
        created = Date()
        let log = recordingsFolder?.appendingPathComponent(captureId.uuidString, isDirectory: true)
            .appendingPathComponent("frames.gsfl")
        do { worker = try ScanWorker(placement: placement, options: options, log: log) }
        catch {
            problem = error.localizedDescription
            return
        }
        self.placement = placement
        passPlan = plan.mode == .field ? PassPlan(placement: placement) : nil
        startMarker = frame.position
        phase = .scanning
        await consume(frame, rgb: nil)
        source.markerSet()
    }

    /// Back on the start marker: record the pose so the loop error is known.
    func markReturn() {
        guard phase == .scanning, let frame = latest, let startMarker else { return }
        endMarker = frame.position
        endFrame = max(0, frames - 1)
        loopClosure = LoopClosure(start: startMarker, end: frame.position)
    }

    func finish() async {
        guard phase == .scanning, let worker else { return }
        phase = .finishing
        do {
            outcome = try await worker.finish()
            source.stop()
            problem = nil
            refreshReview()
            phase = .review
        } catch {
            problem = error.localizedDescription
            phase = .scanning
        }
    }

    /// The worker keeps the original estimate intact. Previewing the alternate
    /// fill can always be undone, even after rebuilding a walk for drift.
    func followSlopes(_ enabled: Bool) {
        guard phase == .review, !correcting, outcome?.slopeFill != nil else { return }
        followsSlopes = enabled
        refreshReview()
    }

    private func refreshReview() {
        if outcome?.slopeFill == nil { followsSlopes = false }
        guard let raster = reviewRaster else { return }
        shaded = MapImage.image(width: raster.side, height: raster.side, rgba: MapImage.shaded(raster))
        coverage = raster.coverageFraction
    }

    private var logURL: URL? {
        recordingsFolder?.appendingPathComponent(captureId.uuidString, isDirectory: true)
            .appendingPathComponent("frames.gsfl")
    }

    /// Whether the loop closure can be spread back along the recorded walk.
    var canCorrectDrift: Bool {
        guard phase == .review, !driftCorrected, plan.mode == .field, startMarker != nil, endMarker != nil,
              let logURL else { return false }
        return FileManager.default.fileExists(atPath: logURL.path)
    }

    /// Rebuild the map from the recorded frames with the loop-closure error
    /// removed in proportion to the distance walked.
    func correctDrift() async {
        guard canCorrectDrift, !correcting, let placement, let logURL, let startMarker, let endMarker,
              let current = outcome else { return }
        correcting = true
        defer { correcting = false }
        let recording = ScanRecording(name: "walk", mode: plan.mode, placement: placement, options: options,
                                      log: logURL.lastPathComponent, frames: current.frames,
                                      startMarker: [startMarker.x, startMarker.y, startMarker.z],
                                      endMarker: [endMarker.x, endMarker.y, endMarker.z], endFrame: endFrame)
        do {
            outcome = try await Task.detached(priority: .userInitiated) { () -> ScanWorker.Outcome in
                let log = try Data(contentsOf: logURL, options: .mappedIfSafe)
                let grid = try ScanRebuild.grid(recording, log: log, correctDrift: true)
                var rebuilt = current
                rebuilt.raster = try grid.raster()
                rebuilt.slopeFill = rebuilt.raster.followingFieldSlopes()
                rebuilt.pointCount = grid.pointCount
                return rebuilt
            }.value
            refreshReview()
            driftCorrected = true
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    func stop() { source.stop() }

    static var deviceModel: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func details(notes: String) -> GroundScan.Details {
        let info = Bundle.main.infoDictionary
        var details = GroundScan.Details(
            app: .init(name: "Ground Scan", version: info?["CFBundleShortVersionString"] as? String ?? "0",
                       build: info?["CFBundleVersion"] as? String ?? "0"),
            device: .init(model: Self.deviceModel, systemVersion: UIDevice.current.systemVersion,
                          capabilities: source.isReplay ? ["replay"] : Capabilities.current.names))
        details.captureId = captureId
        details.createdAt = created
        if source.isReplay { details.clock = .init(source: "replay", unit: "s") }
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        details.notes = trimmed.isEmpty ? nil : trimmed
        details.percentile = options.percentile
        details.pointCount = outcome?.pointCount ?? 0
        details.loopClosure = loopClosure
        details.durationS = outcome?.durationS
        details.driftCorrected = driftCorrected ? true : nil
        details.slopeFilledCells = followsSlopes ? outcome?.slopeFill?.cells : nil
        if let outcome, let rgb = outcome.orthophoto {
            details.orthophotoHEIC = MapImage.heic(rgb: rgb, side: outcome.raster.side)
        }
        return details
    }

    /// Write the bundle and the description of its recording.
    func save(notes: String, to store: ScanStore) {
        guard phase == .review, !correcting, let outcome, let raster = reviewRaster, let placement else { return }
        do {
            let folder = store.recording(for: captureId)
            var recording: ScanRecording?
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("frames.gsfl").path) {
                recording = ScanRecording(
                    name: "", mode: plan.mode, placement: placement,
                    options: options, log: "frames.gsfl", frames: outcome.frames,
                    startMarker: startMarker.map { [$0.x, $0.y, $0.z] }, endMarker: endMarker.map { [$0.x, $0.y, $0.z] },
                    endFrame: endFrame)
            }
            savedURL = try store.save(raster, mode: plan.mode, details: details(notes: notes), walk: recording)
            savedScan = store.scans.first { $0.captureId == captureId && $0.url.lastPathComponent == savedURL?.lastPathComponent }
            problem = nil
            phase = .saved
        } catch { problem = error.localizedDescription }
    }

    /// Throw away an unsaved scan and its recording.
    func discard() {
        source.stop()
        if phase != .saved, let recordingsFolder {
            try? FileManager.default.removeItem(at: recordingsFolder.appendingPathComponent(captureId.uuidString))
        }
    }
}
