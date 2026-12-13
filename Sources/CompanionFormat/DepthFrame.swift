import Foundation
import simd

/// One depth image with the camera pose that took it. The live source and the
/// replay source both produce these, so the grid sees the same values either way.
public struct DepthFrame: Sendable, Equatable {
    /// Seconds on the capture clock (`ARFrame.timestamp` for a live scan).
    public var timestamp: Double
    public var width, height: Int
    /// Focal lengths and principal point in depth pixels: fx, fy, cx, cy.
    public var intrinsics: SIMD4<Float>
    /// Camera position in the gravity-aligned world frame, in metres. Y is up.
    public var position: SIMD3<Float>
    /// Camera-to-world rotation. The camera looks along its −Z axis, +X is
    /// image right and +Y is image up, as ARKit defines camera space.
    public var orientation: simd_quatf
    /// Depth along the optical axis in millimetres. 0 means no reading.
    public var depthMM: [UInt16]
    /// 0 low, 1 medium, 2 high, matching `ARConfidenceLevel`.
    public var confidence: [UInt8]

    public init(timestamp: Double, width: Int, height: Int, intrinsics: SIMD4<Float>, position: SIMD3<Float>,
                orientation: simd_quatf, depthMM: [UInt16], confidence: [UInt8]) {
        self.timestamp = timestamp
        self.width = width
        self.height = height
        self.intrinsics = intrinsics
        self.position = position
        self.orientation = orientation
        self.depthMM = depthMM
        self.confidence = confidence
    }

    /// Camera-space ray through a pixel centre, scaled so its −Z part is 1.
    public func ray(x: Int, y: Int) -> SIMD3<Float> {
        SIMD3((Float(x) - intrinsics.z) / intrinsics.x, -(Float(y) - intrinsics.w) / intrinsics.y, -1)
    }

    /// World points of every pixel that has a reading, at least `minimumConfidence`
    /// and lies within `maximumDistanceM` of the camera.
    public func forEachPoint(minimumConfidence: UInt8, maximumDistanceM: Float,
                             _ body: (_ point: SIMD3<Float>, _ confidence: UInt8) -> Void) {
        forEachPixel(minimumConfidence: minimumConfidence, maximumDistanceM: maximumDistanceM) { point, level, _ in
            body(point, level)
        }
    }

    /// The same points with the index of the pixel each came from.
    public func forEachPixel(minimumConfidence: UInt8, maximumDistanceM: Float,
                             _ body: (_ point: SIMD3<Float>, _ confidence: UInt8, _ pixel: Int) -> Void) {
        guard depthMM.count == width * height, confidence.count == width * height else { return }
        let limit = maximumDistanceM * maximumDistanceM
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let level = confidence[i]
                guard depthMM[i] > 0, level >= minimumConfidence else { continue }
                let local = ray(x: x, y: y) * (Float(depthMM[i]) / 1000)
                guard simd_length_squared(local) <= limit else { continue }
                body(position + orientation.act(local), level, i)
            }
        }
    }

    /// Horizontal heading in radians, anticlockwise seen from above, where 0
    /// faces world −Z. A phone pointing almost straight down has no forward
    /// direction on the ground, so its top edge (camera −X in portrait) is used.
    public var heading: Float {
        var forward = orientation.act(SIMD3<Float>(0, 0, -1))
        if forward.x * forward.x + forward.z * forward.z < 0.09 {
            forward = orientation.act(SIMD3<Float>(-1, 0, 0))
        }
        return atan2(-forward.x, -forward.z)
    }
}

/// A compact binary log of depth frames: the replay fixtures and the app's own
/// record of a walk use the same layout. All values are little-endian.
///
///     header   "GSFL", u32 version (1), u16 width, u16 height
///     frame    f64 timestamp, f32 position[3], f32 quaternion xyzw[4],
///              f32 fx fy cx cy, u16 depthMM[width*height],
///              confidence packed two bits per pixel, low bits first
public enum FrameLog {
    public static let magic: [UInt8] = [0x47, 0x53, 0x46, 0x4C]
    public static let version: UInt32 = 1
    public static let headerBytes = 12

    public static func frameBytes(width: Int, height: Int) -> Int {
        8 + 28 + 16 + 2 * width * height + (width * height + 3) / 4
    }

    public static func header(width: Int, height: Int) -> Data {
        var data = Data(magic)
        append(version, to: &data)
        append(UInt16(width), to: &data)
        append(UInt16(height), to: &data)
        return data
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    public static func encode(_ frame: DepthFrame) -> Data {
        var data = Data(capacity: frameBytes(width: frame.width, height: frame.height))
        append(frame.timestamp.bitPattern, to: &data)
        let q = frame.orientation.vector
        for value in [frame.position.x, frame.position.y, frame.position.z, q.x, q.y, q.z, q.w,
                      frame.intrinsics.x, frame.intrinsics.y, frame.intrinsics.z, frame.intrinsics.w] {
            append(value.bitPattern, to: &data)
        }
        for depth in frame.depthMM { append(depth, to: &data) }
        var packed = [UInt8](repeating: 0, count: (frame.confidence.count + 3) / 4)
        for (i, level) in frame.confidence.enumerated() { packed[i / 4] |= min(level, 3) << UInt8(2 * (i % 4)) }
        data.append(contentsOf: packed)
        return data
    }

    public static func encode(_ frames: [DepthFrame]) throws -> Data {
        guard let first = frames.first else { throw CaptureError("A frame log needs at least one frame.") }
        var data = header(width: first.width, height: first.height)
        for frame in frames {
            guard frame.width == first.width, frame.height == first.height,
                  frame.depthMM.count == first.width * first.height,
                  frame.confidence.count == frame.depthMM.count else {
                throw CaptureError("Every frame in a log must have the same size.")
            }
            data.append(encode(frame))
        }
        return data
    }

    /// Frame size and count, after checking the header and the length.
    public static func layout(_ data: Data) throws -> (width: Int, height: Int, count: Int) {
        guard data.count >= headerBytes, Array(data.prefix(4)) == magic else {
            throw CaptureError("This file is not a depth frame log.")
        }
        let bytes = [UInt8](data.prefix(headerBytes))
        let found = UInt32(bytes[4]) | UInt32(bytes[5]) << 8 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24
        guard found == version else {
            throw CaptureError("This frame log has version \(found). This build reads version \(version).")
        }
        let width = Int(bytes[8]) | Int(bytes[9]) << 8, height = Int(bytes[10]) | Int(bytes[11]) << 8
        guard (1...1024).contains(width), (1...1024).contains(height) else {
            throw CaptureError("The frame log has an invalid frame size.")
        }
        let size = frameBytes(width: width, height: height)
        guard (data.count - headerBytes) % size == 0 else {
            throw CaptureError("The frame log ends in the middle of a frame.")
        }
        return (width, height, (data.count - headerBytes) / size)
    }

    public static func frame(_ index: Int, in data: Data) throws -> DepthFrame {
        let (width, height, count) = try layout(data)
        guard (0..<count).contains(index) else { throw CaptureError("The frame log has no frame \(index).") }
        let pixels = width * height, size = frameBytes(width: width, height: height)
        return data.withUnsafeBytes { raw in
            let base = headerBytes + index * size
            func float(_ slot: Int) -> Float {
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: base + 8 + 4 * slot,
                                                                         as: UInt32.self)))
            }
            let time = Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: base,
                                                                                as: UInt64.self)))
            var depth = [UInt16](repeating: 0, count: pixels), levels = [UInt8](repeating: 0, count: pixels)
            let packed = base + 52 + 2 * pixels
            for i in 0..<pixels {
                depth[i] = UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: base + 52 + 2 * i, as: UInt16.self))
                levels[i] = raw[packed + i / 4] >> UInt8(2 * (i % 4)) & 3
            }
            return DepthFrame(timestamp: time, width: width, height: height,
                              intrinsics: SIMD4(float(7), float(8), float(9), float(10)),
                              position: SIMD3(float(0), float(1), float(2)),
                              orientation: simd_quatf(vector: SIMD4(float(3), float(4), float(5), float(6))),
                              depthMM: depth, confidence: levels)
        }
    }

    public static func frames(_ data: Data) throws -> [DepthFrame] {
        let count = try layout(data).count
        return try (0..<count).map { try frame($0, in: data) }
    }
}

/// Describes a recorded walk: the grid it fills and the frame log beside it.
/// The replay fixtures and the app's own recordings use the same description.
public struct ScanRecording: Codable, Sendable, Equatable {
    public var name: String
    public var mode: GroundScan.Mode
    public var placement: GridPlacement
    public var options: ScanGrid.Options
    /// File name of the frame log in the same folder.
    public var log: String
    public var frames: Int
    /// Fixtures only: file name of the known surface as little-endian Float32 metres.
    public var truth: String?
    /// Camera position at the start marker and on the return to it.
    public var startMarker, endMarker: [Float]?
    /// Index of the frame at which the return to the marker was recorded.
    public var endFrame: Int?

    public init(name: String, mode: GroundScan.Mode, placement: GridPlacement, options: ScanGrid.Options = .init(),
                log: String, frames: Int, truth: String? = nil, startMarker: [Float]? = nil,
                endMarker: [Float]? = nil, endFrame: Int? = nil) {
        self.name = name
        self.mode = mode
        self.placement = placement
        self.options = options
        self.log = log
        self.frames = frames
        self.truth = truth
        self.startMarker = startMarker
        self.endMarker = endMarker
        self.endFrame = endFrame
    }

    public var loopClosure: LoopClosure? {
        guard let a = startMarker, let b = endMarker, a.count == 3, b.count == 3 else { return nil }
        return LoopClosure(start: SIMD3(a[0], a[1], a[2]), end: SIMD3(b[0], b[1], b[2]))
    }
}
