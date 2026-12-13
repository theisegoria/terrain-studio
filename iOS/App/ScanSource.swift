import Foundation
import CoreGraphics
import CompanionFormat

/// A finished `CGImage` is immutable, so it is safe to hand between tasks.
struct PreviewImage: @unchecked Sendable {
    let image: CGImage
}

enum TrackingQuality: Sendable, Equatable {
    case normal
    case limited(String)
    case unavailable
}

struct MeshVote: Sendable {
    var point: SIMD3<Float>
    var isGround: Bool
}

enum ScanEvent: Sendable {
    /// A depth frame, with the camera colour of each depth pixel when colour is recorded.
    case frame(DepthFrame, rgb: [UInt8]?)
    case preview(PreviewImage)
    case tracking(TrackingQuality)
    case votes([MeshVote])
    /// A replay reached its last frame.
    case finished
    case failed(String)
}

/// Where depth frames come from: the phone's LiDAR, or a recorded walk.
/// Both feed the same pipeline, so tests on the replay exercise the real one.
@MainActor
protocol ScanSource: AnyObject {
    var events: AsyncStream<ScanEvent> { get }
    var isReplay: Bool { get }
    /// A replay fills the grid it was recorded on; a live scan places its grid at the start marker.
    var recordedPlacement: GridPlacement? { get }
    /// Start delivering frames so the start marker can be set.
    func begin(mode: GroundScan.Mode, recordColour: Bool)
    /// The start marker is set; the walk begins.
    func markerSet()
    func stop()
}

/// Plays a recorded frame log from the app bundle in frame order.
@MainActor
final class ReplayScanSource: ScanSource {
    let recording: ScanRecording
    let events: AsyncStream<ScanEvent>
    let isReplay = true
    var recordedPlacement: GridPlacement? { recording.placement }
    private let log: Data
    private let framesPerSecond: Double
    private let continuation: AsyncStream<ScanEvent>.Continuation
    private var task: Task<Void, Never>?

    static let names = ["field-65", "patch-65"]

    static func folder(in bundle: Bundle = .main) -> URL? {
        bundle.resourceURL?.appendingPathComponent("Fixtures", isDirectory: true)
    }

    static func recording(named name: String, in folder: URL) throws -> ScanRecording {
        try JSONDecoder().decode(ScanRecording.self, from: Data(contentsOf: folder.appendingPathComponent(name + ".json")))
    }

    init(name: String, folder: URL, framesPerSecond: Double) throws {
        recording = try Self.recording(named: name, in: folder)
        log = try Data(contentsOf: folder.appendingPathComponent(recording.log), options: .mappedIfSafe)
        guard try FrameLog.layout(log).count == recording.frames, recording.frames > 0 else {
            throw CaptureError("The replay \(name) does not hold the frames its description lists.")
        }
        self.framesPerSecond = max(1, framesPerSecond)
        (events, continuation) = AsyncStream.makeStream(of: ScanEvent.self)
    }

    func begin(mode: GroundScan.Mode, recordColour: Bool) {
        continuation.yield(.tracking(.normal))
        // The first frame stands on the start marker. The rest wait for the marker to be set.
        if let first = try? FrameLog.frame(0, in: log) { continuation.yield(.frame(first, rgb: nil)) }
    }

    func markerSet() {
        guard task == nil else { return }
        let log = log, count = recording.frames, continuation = continuation
        let perTick = max(1, Int((framesPerSecond / 60).rounded(.up)))
        let pause = UInt64(1_000_000_000 * Double(perTick) / framesPerSecond)
        task = Task.detached(priority: .userInitiated) {
            var index = 1
            while index < count, !Task.isCancelled {
                for _ in 0..<perTick where index < count {
                    do { continuation.yield(.frame(try FrameLog.frame(index, in: log), rgb: nil)) }
                    catch {
                        continuation.yield(.failed(error.localizedDescription))
                        return
                    }
                    index += 1
                }
                try? await Task.sleep(nanoseconds: pause)
            }
            if !Task.isCancelled { continuation.yield(.finished) }
        }
    }

    func stop() {
        task?.cancel()
        continuation.finish()
    }
}
