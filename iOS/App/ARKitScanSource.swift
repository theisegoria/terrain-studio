import Foundation
import ARKit
import CoreImage
import CompanionFormat

/// What this phone's sensors can do, checked at run time.
struct Capabilities: Sendable, Equatable {
    var lidar: Bool
    var meshClassification: Bool

    static var current: Capabilities {
        Capabilities(
            lidar: ARWorldTrackingConfiguration.isSupported
                && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
            meshClassification: ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification))
    }

    var names: [String] {
        (lidar ? ["lidar"] : []) + (meshClassification ? ["mesh-classification"] : [])
    }
}

/// Live depth from ARKit world tracking. Frames are thinned to a few per
/// second and every fourth depth pixel, which is what the grid and the frame
/// log both receive.
@MainActor
final class ARKitScanSource: ScanSource {
    let events: AsyncStream<ScanEvent>
    let isReplay = false
    let recordedPlacement: GridPlacement? = nil
    private let session = ARSession()
    private let receiver: Receiver

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: ScanEvent.self)
        events = stream
        receiver = Receiver(continuation: continuation)
        session.delegate = receiver
        session.delegateQueue = receiver.queue
    }

    func begin(mode: GroundScan.Mode, recordColour: Bool) {
        let capabilities = Capabilities.current
        guard capabilities.lidar else {
            receiver.continuation.yield(.failed("This iPhone has no LiDAR scanner, so it cannot measure the ground."))
            return
        }
        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity
        configuration.frameSemantics = [.sceneDepth]
        configuration.isAutoFocusEnabled = true
        if mode == .patch, capabilities.meshClassification {
            configuration.sceneReconstruction = .meshWithClassification
        }
        receiver.configure(interval: mode == .field ? 0.2 : 0.1, recordColour: recordColour)
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    func markerSet() {}

    func stop() {
        session.pause()
        receiver.continuation.finish()
    }

    /// Receives ARKit callbacks on its own queue and turns them into events.
    private final class Receiver: NSObject, ARSessionDelegate, @unchecked Sendable {
        let continuation: AsyncStream<ScanEvent>.Continuation
        let queue = DispatchQueue(label: "ground-scan.arkit")
        // Touched only on `queue` once the session runs.
        private var interval = 0.2
        private var recordColour = false
        private var lastFrame = -Double.infinity
        private var lastPreview = -Double.infinity
        private var lastVotes = -Double.infinity
        private var lastTracking: TrackingQuality?
        private let context = CIContext(options: [.cacheIntermediates: false])
        static let step = 4

        init(continuation: AsyncStream<ScanEvent>.Continuation) {
            self.continuation = continuation
        }

        func configure(interval: Double, recordColour: Bool) {
            queue.sync {
                self.interval = interval
                self.recordColour = recordColour
                lastFrame = -.infinity
            }
        }

        func session(_ session: ARSession, didUpdate frame: ARFrame) {
            report(frame.camera.trackingState)
            if frame.timestamp - lastPreview >= 0.1 {
                lastPreview = frame.timestamp
                let image = CIImage(cvPixelBuffer: frame.capturedImage)
                let scale = 320 / max(image.extent.width, 1)
                let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                if let rendered = context.createCGImage(small, from: small.extent) {
                    continuation.yield(.preview(PreviewImage(image: rendered)))
                }
            }
            guard frame.timestamp - lastFrame >= interval, case .normal = frame.camera.trackingState,
                  let depth = frame.sceneDepth, let confidence = depth.confidenceMap else { return }
            lastFrame = frame.timestamp
            guard let reduced = Self.reduce(frame, depth: depth.depthMap, confidence: confidence,
                                            colour: recordColour ? frame.capturedImage : nil) else { return }
            continuation.yield(.frame(reduced.frame, rgb: reduced.rgb))
        }

        func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
            // Mesh classification changes slowly. One pass a second is plenty.
            let now = session.currentFrame?.timestamp ?? 0
            guard now - lastVotes >= 1 else { return }
            lastVotes = now
            let votes = anchors.compactMap { $0 as? ARMeshAnchor }.flatMap(Self.votes)
            if !votes.isEmpty { continuation.yield(.votes(votes)) }
        }

        func session(_ session: ARSession, didFailWithError error: Error) {
            continuation.yield(.failed(error.localizedDescription))
        }

        func sessionWasInterrupted(_ session: ARSession) {
            continuation.yield(.tracking(.limited("The scan was interrupted. Tracking may jump when it resumes.")))
        }

        private func report(_ state: ARCamera.TrackingState) {
            let quality: TrackingQuality
            switch state {
            case .normal: quality = .normal
            case .notAvailable: quality = .unavailable
            case .limited(let reason):
                switch reason {
                case .initializing: quality = .limited("Starting up. Move the phone slowly.")
                case .excessiveMotion: quality = .limited("Moving too fast. Slow down.")
                case .insufficientFeatures: quality = .limited("Not enough detail in view. Point at textured ground.")
                case .relocalizing: quality = .limited("Finding its place again. Hold still.")
                @unknown default: quality = .limited("Tracking is limited.")
                }
            }
            if quality != lastTracking {
                lastTracking = quality
                continuation.yield(.tracking(quality))
            }
        }

        /// Take every fourth depth pixel, in millimetres, with its confidence
        /// and, when asked, the camera colour at the same place in the image.
        static func reduce(_ frame: ARFrame, depth: CVPixelBuffer, confidence: CVPixelBuffer,
                           colour: CVPixelBuffer?) -> (frame: DepthFrame, rgb: [UInt8]?)? {
            guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32,
                  CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8 else { return nil }
            CVPixelBufferLockBaseAddress(depth, .readOnly)
            CVPixelBufferLockBaseAddress(confidence, .readOnly)
            defer {
                CVPixelBufferUnlockBaseAddress(depth, .readOnly)
                CVPixelBufferUnlockBaseAddress(confidence, .readOnly)
            }
            let fullWidth = CVPixelBufferGetWidth(depth), fullHeight = CVPixelBufferGetHeight(depth)
            guard let depthBase = CVPixelBufferGetBaseAddress(depth),
                  let confidenceBase = CVPixelBufferGetBaseAddress(confidence),
                  CVPixelBufferGetWidth(confidence) == fullWidth, CVPixelBufferGetHeight(confidence) == fullHeight,
                  fullWidth >= step, fullHeight >= step else { return nil }
            let depthRow = CVPixelBufferGetBytesPerRow(depth), confidenceRow = CVPixelBufferGetBytesPerRow(confidence)
            let width = fullWidth / step, height = fullHeight / step, offset = step / 2
            var millimetres = [UInt16](repeating: 0, count: width * height)
            var levels = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                let row = y * step + offset
                let depths = (depthBase + row * depthRow).assumingMemoryBound(to: Float32.self)
                let marks = (confidenceBase + row * confidenceRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width {
                    let column = x * step + offset
                    let metres = depths[column]
                    guard metres.isFinite, metres > 0, metres < 65 else { continue }
                    millimetres[y * width + x] = UInt16((metres * 1000).rounded())
                    levels[y * width + x] = min(2, marks[column])
                }
            }
            // The intrinsics describe the full camera image. Scale them to the
            // depth map, then to the pixels kept from it.
            let camera = frame.camera
            let scaleX = Float(fullWidth) / Float(camera.imageResolution.width)
            let scaleY = Float(fullHeight) / Float(camera.imageResolution.height)
            let k = camera.intrinsics
            let intrinsics = SIMD4<Float>(k[0][0] * scaleX / Float(step), k[1][1] * scaleY / Float(step),
                                          (k[2][0] * scaleX - Float(offset)) / Float(step),
                                          (k[2][1] * scaleY - Float(offset)) / Float(step))
            let transform = camera.transform
            let reduced = DepthFrame(timestamp: frame.timestamp, width: width, height: height, intrinsics: intrinsics,
                                     position: SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z),
                                     orientation: simd_quatf(transform), depthMM: millimetres, confidence: levels)
            return (reduced, colour.flatMap { Self.colours($0, width: width, height: height) })
        }

        /// Full-range YCbCr (ITU-R 601) camera pixels at the depth sample positions, as RGB.
        static func colours(_ image: CVPixelBuffer, width: Int, height: Int) -> [UInt8]? {
            guard CVPixelBufferGetPlaneCount(image) == 2 else { return nil }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(image, 0),
                  let chromaBase = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { return nil }
            let imageWidth = CVPixelBufferGetWidthOfPlane(image, 0), imageHeight = CVPixelBufferGetHeightOfPlane(image, 0)
            let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
            let chromaWidth = CVPixelBufferGetWidthOfPlane(image, 1), chromaHeight = CVPixelBufferGetHeightOfPlane(image, 1)
            var rgb = [UInt8](repeating: 0, count: width * height * 3)
            for y in 0..<height {
                let v = min(imageHeight - 1, (2 * y + 1) * imageHeight / (2 * height))
                let luma = (lumaBase + v * lumaRow).assumingMemoryBound(to: UInt8.self)
                let chroma = (chromaBase + min(chromaHeight - 1, v / 2) * chromaRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<width {
                    let u = min(imageWidth - 1, (2 * x + 1) * imageWidth / (2 * width))
                    let c = min(chromaWidth - 1, u / 2)
                    let luminance = Float(luma[u]), cb = Float(chroma[2 * c]) - 128, cr = Float(chroma[2 * c + 1]) - 128
                    let at = (y * width + x) * 3
                    rgb[at] = UInt8(min(255, max(0, luminance + 1.402 * cr)))
                    rgb[at + 1] = UInt8(min(255, max(0, luminance - 0.3441 * cb - 0.7141 * cr)))
                    rgb[at + 2] = UInt8(min(255, max(0, luminance + 1.772 * cb)))
                }
            }
            return rgb
        }

        /// One vote per classified mesh face at its centre. Floors and
        /// unclassified faces count as ground; furniture, walls, doors,
        /// windows and ceilings count as objects standing on it.
        static func votes(_ anchor: ARMeshAnchor) -> [MeshVote] {
            let geometry = anchor.geometry
            guard let classes = geometry.classification, geometry.faces.indexCountPerPrimitive == 3,
                  geometry.faces.bytesPerIndex == 4, geometry.vertices.format == .float3 else { return [] }
            let vertices = geometry.vertices, faces = geometry.faces
            let vertexBase = vertices.buffer.contents() + vertices.offset
            let faceBase = faces.buffer.contents()
            let classBase = classes.buffer.contents() + classes.offset
            var result = [MeshVote]()
            result.reserveCapacity(faces.count)
            for face in 0..<faces.count {
                var centre = SIMD3<Float>.zero
                for corner in 0..<3 {
                    let index = Int((faceBase + (face * 3 + corner) * 4).loadUnaligned(as: UInt32.self))
                    guard index < vertices.count else { return result }
                    let p = (vertexBase + index * vertices.stride).loadUnaligned(as: (Float, Float, Float).self)
                    centre += SIMD3(p.0, p.1, p.2)
                }
                let world = anchor.transform * SIMD4(centre / 3, 1)
                let raw = Int((classBase + face * classes.stride).loadUnaligned(as: UInt8.self))
                let kind = ARMeshClassification(rawValue: raw) ?? .none
                result.append(MeshVote(point: SIMD3(world.x, world.y, world.z), isGround: kind == .floor || kind == .none))
            }
            return result
        }
    }
}
