import Foundation
import simd
import CompanionFormat

/// Builds the synthetic walks documented in iOS/docs/FIXTURES.md: a known
/// surface, a walking path over it and the depth frames a phone would see.
/// Everything is computed here. No recorded or downloaded data is involved.
enum ScanFixture {
    struct Camera {
        var width = 24, height = 18
        var horizontalFOVDeg = 64.0
        var eyeHeightM = 1.4
        var pitchDownDeg = 28.0
        /// Depth beyond this reads as no return.
        var rangeM = 5.0
        var highConfidenceM = 3.6, mediumConfidenceM = 4.6
    }

    struct Walk: Sendable {
        var frames: [DepthFrame]
        var truth: [Float]
        var placement: GridPlacement
        var start: SIMD3<Float>
        var end: SIMD3<Float>
    }

    struct Generator {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
        }
    }

    /// A tilted field with one hill and one valley. X and Z are metres east
    /// and south of sample (0,0); total relief is about five metres.
    static func fieldSurface(_ x: Double, _ z: Double) -> Double {
        let hill = 3.0 * exp(-((x - 22) * (x - 22) + (z - 40) * (z - 40)) / (2 * 12 * 12))
        let valley = 2.0 * exp(-((x - 46) * (x - 46) + (z - 20) * (z - 20)) / (2 * 10 * 10))
        return 0.03 * x + 0.015 * z + hill - valley
    }

    /// Bare soil with relief at three wavelengths: 0.16 m, 0.5 m and 1.6 m.
    static func patchSurface(_ x: Double, _ z: Double) -> Double {
        0.05 * x
            + 0.003 * sin(2 * .pi * (0.8 * x + 0.6 * z) / 0.16)
            + 0.008 * sin(2 * .pi * (0.6 * x - 0.8 * z) / 0.5 + 0.7)
            + 0.025 * sin(2 * .pi * (0.28 * x + 0.96 * z) / 1.6 + 1.9)
    }

    static func truth(_ placement: GridPlacement, surface: (Double, Double) -> Double) -> [Float] {
        (0..<placement.side * placement.side).map { i in
            let p = placement.world(column: Double(i % placement.side), row: Double(i / placement.side))
            return Float(surface(p.x, p.y))
        }
    }

    /// Walk a polyline over a surface and record one frame per `stepM`.
    /// `grass` is the share of pixels that hit a blade up to `grassM` above
    /// the ground. `blind` marks ground positions where the phone saw nothing.
    /// `drift` is a pose error that grows evenly with distance to this value.
    static func frames(surface: (Double, Double) -> Double, waypoints: [SIMD2<Double>], firstHeading: Double,
                       stepM: Double, secondsPerStep: Double, camera: Camera, grass: Double, grassM: Double,
                       noiseM: Double, seed: UInt64, drift: SIMD3<Float> = .zero,
                       blind: (SIMD2<Double>) -> Bool = { _ in false }) -> [DepthFrame] {
        var stops: [(SIMD2<Double>, Double)] = [(waypoints[0], firstHeading)]
        for (a, b) in zip(waypoints, waypoints.dropFirst()) {
            let length = simd_distance(a, b), count = max(1, Int((length / stepM).rounded()))
            let heading = atan2(-(b.x - a.x), -(b.y - a.y))
            for k in 1...count { stops.append((a + (b - a) * (Double(k) / Double(count)), heading)) }
        }
        let fx = Float(Double(camera.width) / 2 / tan(camera.horizontalFOVDeg * .pi / 360))
        let intrinsics = SIMD4<Float>(fx, fx, Float(camera.width - 1) / 2, Float(camera.height - 1) / 2)
        let pitch = simd_quatf(angle: Float(-camera.pitchDownDeg * .pi / 180), axis: SIMD3(1, 0, 0))
        var random = Generator(seed: seed)
        var result = [DepthFrame]()
        for (index, (stop, heading)) in stops.enumerated() {
            let eye = SIMD3<Double>(stop.x, surface(stop.x, stop.y) + camera.eyeHeightM, stop.y)
            let orientation = simd_quatf(angle: Float(heading), axis: SIMD3(0, 1, 0)) * pitch
            var frame = DepthFrame(timestamp: Double(index) * secondsPerStep, width: camera.width,
                                   height: camera.height, intrinsics: intrinsics, position: SIMD3<Float>(eye),
                                   orientation: orientation,
                                   depthMM: .init(repeating: 0, count: camera.width * camera.height),
                                   confidence: .init(repeating: 0, count: camera.width * camera.height))
            let unseen = blind(stop)
            for y in 0..<camera.height {
                for x in 0..<camera.width {
                    // Draw the three random numbers for every pixel so one frame's
                    // content never shifts the sequence of the frames after it.
                    let blade = random.next(), bladeHeight = random.next() * grassM
                    let noise = (random.next() * 2 - 1) * noiseM
                    let ray = SIMD3<Double>(orientation.act(frame.ray(x: x, y: y)))
                    guard !unseen, ray.y < -1e-6 else { continue }
                    func gap(_ t: Double) -> Double { eye.y + t * ray.y - surface(eye.x + t * ray.x, eye.z + t * ray.z) }
                    var near = 0.0, far = 0.0
                    while far < camera.rangeM + 1, gap(far) > 0 { near = far; far += 0.1 }
                    guard gap(far) <= 0 else { continue }
                    for _ in 0..<40 {
                        let middle = (near + far) / 2
                        if gap(middle) > 0 { near = middle } else { far = middle }
                    }
                    var depth = (near + far) / 2
                    if blade < grass { depth -= bladeHeight / -ray.y }
                    depth += noise
                    let distance = depth * simd_length(ray)
                    guard depth > 0.05, distance <= camera.rangeM else { continue }
                    let i = y * camera.width + x
                    frame.depthMM[i] = UInt16((depth * 1000).rounded())
                    frame.confidence[i] = distance <= camera.highConfidenceM ? 2
                        : (distance <= camera.mediumConfidenceM ? 1 : 0)
                }
            }
            // Tracking error moves the pose the phone reports, not what it sees.
            frame.position += drift * (Float(index) / Float(max(1, stops.count - 1)))
            result.append(frame)
        }
        return result
    }

    /// The 65 by 65 m field walk: sixteen passes four metres apart, starting
    /// and ending on the south-west sample, under grass up to 2 cm tall.
    /// `passes` selects a run of pass lines, for walks that are stitched later.
    static func field(drift: SIMD3<Float> = .zero, passes: Range<Int> = 0..<16, seed: UInt64 = 65,
                      hole: Bool = true) -> Walk {
        let placement = GridPlacement.field(startX: 0, startZ: 64, heading: 0, side: 65)
        var points = [SIMD2<Double>(0, 64)]
        for pass in passes {
            let x = 2 + 4 * Double(pass)
            points += pass.isMultiple(of: 2) ? [SIMD2(x, 67), SIMD2(x, -3)] : [SIMD2(x, -3), SIMD2(x, 67)]
        }
        // Come back along the south edge to stand on the start marker again.
        points += [SIMD2(points[points.count - 1].x, 66), SIMD2(0, 66), SIMD2(0, 64)]
        let recorded = frames(surface: fieldSurface, waypoints: points, firstHeading: 0, stepM: 1,
                            secondsPerStep: 1 / 1.2, camera: Camera(), grass: 0.6, grassM: 0.02, noiseM: 0.0015,
                            seed: seed, drift: drift) { stop in
            // The phone is lowered over one stretch, which leaves a hole to fill.
            hole && (29...31).contains(stop.x) && (28...34).contains(stop.y)
        }
        return Walk(frames: recorded, truth: truth(placement, surface: fieldSurface), placement: placement,
                    start: recorded[0].position, end: recorded[recorded.count - 1].position)
    }

    /// A 1.28 m patch at 2 cm cells, scanned from 0.9 m in three close passes.
    static func patch(seed: UInt64 = 129) -> Walk {
        let placement = GridPlacement.patch(centreX: 0.64, centreZ: 0.64, heading: 0, side: 65, cellM: 0.02)
        var camera = Camera()
        camera.width = 48
        camera.height = 36
        camera.eyeHeightM = 0.9
        camera.pitchDownDeg = 60
        let points: [SIMD2<Double>] = [SIMD2(0.64, 0.64), SIMD2(0.24, 2.0), SIMD2(0.24, 0.1), SIMD2(0.64, -0.6),
                                       SIMD2(0.64, 1.4), SIMD2(1.04, 2.0), SIMD2(1.04, 0.1)]
        let recorded = frames(surface: patchSurface, waypoints: points, firstHeading: 0, stepM: 0.04,
                            secondsPerStep: 0.2, camera: camera, grass: 0, grassM: 0, noiseM: 0.001, seed: seed)
        return Walk(frames: recorded, truth: truth(placement, surface: patchSurface), placement: placement,
                    start: recorded[0].position, end: recorded[recorded.count - 1].position)
    }

    /// The committed fixtures live beside the iPhone project.
    static var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("iOS/Fixtures", isDirectory: true)
    }

    static let sharedField = field()
    static let sharedPatch = patch()
    static let sharedFieldGrid: ScanGrid? = {
        guard var grid = try? ScanGrid(placement: sharedField.placement) else { return nil }
        for frame in sharedField.frames { grid.add(frame) }
        return grid
    }()
    static let sharedPatchGrid: ScanGrid? = {
        guard var grid = try? ScanGrid(placement: sharedPatch.placement) else { return nil }
        for frame in sharedPatch.frames { grid.add(frame) }
        return grid
    }()

    static func details(_ grid: ScanGrid, walk: Walk) -> GroundScan.Details {
        var details = GroundScan.Details(app: .init(name: "Ground Scan", version: "0.1.0", build: "1"),
                                         device: .init(model: "iPhone17,1", systemVersion: "27.0",
                                                       capabilities: ["lidar"]))
        details.captureId = UUID(uuidString: "5B1F0C52-7C0B-4C55-9B0B-6D1D5E1F0A65") ?? UUID()
        details.createdAt = Date(timeIntervalSince1970: 1_797_000_000)
        details.pointCount = grid.pointCount
        details.loopClosure = LoopClosure(start: walk.start, end: walk.end)
        return details
    }

    static func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("groundscan-" + UUID().uuidString,
                                                                                isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func floats(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * 4)
        for value in values { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }
}
