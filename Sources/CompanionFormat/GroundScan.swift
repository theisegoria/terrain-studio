import Foundation

/// The pose mismatch between leaving the start marker and returning to it.
public struct LoopClosure: Codable, Sendable, Equatable {
    public var horizontal, vertical: Double
    public init(horizontal: Double, vertical: Double) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    public init(start: SIMD3<Float>, end: SIMD3<Float>) {
        let d = end - start
        horizontal = Double((d.x * d.x + d.z * d.z).squareRoot())
        vertical = Double(abs(d.y))
    }

    /// Above this the app warns and offers a new walk.
    public static let verticalLimitM = 0.3
    public var acceptable: Bool { vertical <= Self.verticalLimitM }
}

/// The `.groundscan` capture: a companion bundle holding a height grid.
public enum GroundScan {
    public static let format = "io.github.theisegoria.groundscan"
    public static let formatVersion = 1
    public static let fileExtension = "groundscan"
    /// Sides the studio's centimetre import accepts and field mode writes.
    public static let fieldSides = [65, 129, 257]

    public enum Mode: String, Codable, Sendable { case field, patch }

    public enum Role {
        public static let height = "height", heightFloat = "height-float", coverage = "coverage"
        public static let roughness = "roughness", image = "image", puddles = "puddles"
    }

    /// The `studio` block of the manifest.
    public struct Studio: Codable, Sendable, Equatable {
        public var mode: Mode
        public var cellM: Double
        public var side: Int
        /// Scan-frame height of the lowest cell. `height.u16` counts centimetres above it.
        public var baseM: Double
        public var percentile: Double
        public var loopClosureM: LoopClosure?
        public var pointCount: Int
        /// Always "scan": grid north is the heading at the start, not true north.
        public var north = "scan"
        public var measuredCells: Int
        public var filledCells: Int
        /// Number of coverage-1 cells fitted from a surrounding slope, when enabled.
        public var slopeFilledCells: Int?
        /// Patch mode: window widths in metres of the three rasters in `roughness.f32`.
        public var roughnessWindowsM: [Double]?
        /// True when the loop-closure error was spread along the walk.
        public var driftCorrected: Bool?
        /// How many walks were stitched into this grid, when more than one.
        public var walks: Int?
        /// Seconds from the start marker to the end of the scan.
        public var durationS: Double?

        public init(mode: Mode, cellM: Double, side: Int, baseM: Double, percentile: Double,
                    loopClosureM: LoopClosure?, pointCount: Int, measuredCells: Int, filledCells: Int,
                    roughnessWindowsM: [Double]? = nil, driftCorrected: Bool? = nil, walks: Int? = nil,
                    durationS: Double? = nil, slopeFilledCells: Int? = nil) {
            self.mode = mode
            self.cellM = cellM
            self.side = side
            self.baseM = baseM
            self.percentile = percentile
            self.loopClosureM = loopClosureM
            self.pointCount = pointCount
            self.measuredCells = measuredCells
            self.filledCells = filledCells
            self.slopeFilledCells = slopeFilledCells
            self.roughnessWindowsM = roughnessWindowsM
            self.driftCorrected = driftCorrected
            self.walks = walks
            self.durationS = durationS
        }
    }

    public typealias Manifest = CaptureManifest<Studio>

    /// What the phone knows about itself and the scan when it writes a bundle.
    public struct Details: Sendable {
        public var captureId = UUID()
        public var createdAt = Date()
        public var app: Manifest.App
        public var device: Manifest.Device
        public var clock = Manifest.Clock(source: "ARFrame.timestamp", unit: "s")
        public var notes: String?
        public var percentile = 0.20
        public var pointCount = 0
        public var loopClosure: LoopClosure?
        public var driftCorrected: Bool?
        public var walks: Int?
        public var durationS: Double?
        public var slopeFilledCells: Int?
        public var orthophotoHEIC: Data?
        public init(app: Manifest.App, device: Manifest.Device) {
            self.app = app
            self.device = device
        }
    }

    /// A capture read back from disk with its hashes checked.
    public struct Capture: Sendable {
        public var manifest: Manifest
        public var raster: ScanRaster
        /// Centimetres above `baseM`, present in field mode.
        public var heightCM: Data?
        public var roughness: [[Float]]?
        public var puddles: PuddleOutlines?
    }

    static func bytes(_ values: [Float]) -> Data {
        var data = Data(capacity: values.count * 4)
        for value in values { withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    static func floats(_ data: Data) -> [Float] {
        data.withUnsafeBytes { raw in
            (0..<raw.count / 4).map {
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)))
            }
        }
    }

    /// The studio's `height.u16`: little-endian centimetres above the lowest cell.
    public static func centimetres(_ raster: ScanRaster) throws -> (data: Data, baseM: Double) {
        guard let lowest = raster.height.min(), let highest = raster.height.max(),
              lowest.isFinite, highest.isFinite else {
            throw CaptureError("The height grid has cells without a value.")
        }
        guard Double(highest) - Double(lowest) <= 655.35 else {
            throw CaptureError("The scan spans more than 655.35 m of height, the limit of a centimetre map.")
        }
        var data = Data(capacity: raster.height.count * 2)
        for value in raster.height {
            let cm = UInt16(min(65535, max(0, ((Double(value) - Double(lowest)) * 100).rounded())))
            withUnsafeBytes(of: cm.littleEndian) { data.append(contentsOf: $0) }
        }
        return (data, Double(lowest))
    }

    /// Default patch roughness windows in metres.
    public static let roughnessWindowsM = [0.1, 0.3, 0.9]

    private static func checkSlopeCount(_ count: Int?, mode: Mode, raster: ScanRaster) throws {
        if let count, mode != .field || count < 1 || count > raster.filledCells {
            throw CaptureError("The slope fill count must fit within the filled cells of a field scan.")
        }
    }

    /// Build the payload files and the manifest for a finished raster.
    public static func bundle(_ raster: ScanRaster, mode: Mode,
                              details: Details) throws -> (manifest: Manifest, payloads: [CapturePayload]) {
        guard raster.height.count == raster.side * raster.side, raster.coverage.count == raster.height.count,
              raster.height.allSatisfy(\.isFinite) else {
            throw CaptureError("Fill the holes in the height grid before export.")
        }
        try checkSlopeCount(details.slopeFilledCells, mode: mode, raster: raster)
        var payloads = [CapturePayload]()
        var baseM = Double(raster.height.min() ?? 0)
        var windows: [Double]?
        switch mode {
        case .field:
            guard fieldSides.contains(raster.side), raster.cellM == 1 else {
                throw CaptureError("A field scan is 65, 129 or 257 samples per side at one metre per sample.")
            }
            let exact = try centimetres(raster)
            baseM = exact.baseM
            payloads.append(.init(path: "height.u16", role: Role.height, data: exact.data))
        case .patch:
            guard (3...1025).contains(raster.side) else {
                throw CaptureError("A patch scan is 3 to 1025 samples per side.")
            }
            let usable = roughnessWindowsM.filter { Roughness.cells($0, cellM: raster.cellM) <= raster.side }
            guard !usable.isEmpty else { throw CaptureError("The patch is smaller than the smallest roughness window.") }
            windows = usable
            let layers = usable.flatMap { Roughness.map(raster, windowM: $0) }
            payloads.append(.init(path: "roughness.f32", role: Role.roughness, data: bytes(layers)))
        }
        payloads.insert(.init(path: "height.f32", role: Role.heightFloat, data: bytes(raster.height)),
                        at: mode == .field ? 1 : 0)
        payloads.append(.init(path: "coverage.u8", role: Role.coverage, data: Data(raster.coverage)))
        if let image = details.orthophotoHEIC {
            payloads.append(.init(path: "ortho.heic", role: Role.image, data: image))
        }
        let studio = Studio(mode: mode, cellM: raster.cellM, side: raster.side, baseM: baseM,
                            percentile: details.percentile, loopClosureM: details.loopClosure,
                            pointCount: details.pointCount, measuredCells: raster.measuredCells,
                            filledCells: raster.filledCells, roughnessWindowsM: windows,
                            driftCorrected: details.driftCorrected, walks: details.walks,
                            durationS: details.durationS, slopeFilledCells: details.slopeFilledCells)
        let manifest = Manifest(format: format, formatVersion: formatVersion, captureId: details.captureId,
                                createdAt: details.createdAt, app: details.app, device: details.device,
                                clock: details.clock, notes: details.notes, studio: studio)
        return (manifest, payloads)
    }

    @discardableResult
    public static func write(_ raster: ScanRaster, mode: Mode, details: Details, to url: URL) throws -> Manifest {
        let (manifest, payloads) = try bundle(raster, mode: mode, details: details)
        return try CaptureBundle.write(manifest, payloads: payloads, to: url)
    }

    /// Check a bundle's manifest and hashes, then decode its rasters.
    public static func read(_ url: URL, progress: CaptureBundle.Progress = { _, _ in }) throws -> Capture {
        let manifest: Manifest = try CaptureBundle.open(url, format: format, maximumVersion: formatVersion,
                                                        progress: progress)
        let studio = manifest.studio
        guard (3...2049).contains(studio.side), studio.cellM > 0, studio.cellM.isFinite, studio.baseM.isFinite,
              studio.north == "scan" else {
            throw CaptureError("The ground scan has an invalid grid description.")
        }
        let cells = studio.side * studio.side
        // Files or Studio Link can replace a payload after the streamed verification.
        // Check the actual bytes we decode before indexing into a raster.
        func payload(_ file: Manifest.File) throws -> Data {
            let bytes = try Data(contentsOf: url.appendingPathComponent(file.path))
            guard bytes.count == file.bytes, CaptureBundle.sha256(bytes) == file.sha256 else {
                throw CaptureError("\(file.path) changed while the scan was opening. Open the scan again.")
            }
            return bytes
        }
        func data(_ role: String, bytes: Int) throws -> Data? {
            guard let file = manifest.file(role: role) else { return nil }
            guard file.bytes == bytes else {
                throw CaptureError("\(file.path) does not hold \(studio.side) by \(studio.side) samples.")
            }
            return try payload(file)
        }
        guard let heightBytes = try data(Role.heightFloat, bytes: cells * 4),
              let coverage = try data(Role.coverage, bytes: cells) else {
            throw CaptureError("The ground scan needs height.f32 and coverage.u8.")
        }
        let height = floats(heightBytes)
        guard height.allSatisfy(\.isFinite), coverage.allSatisfy({ $0 <= 3 }) else {
            throw CaptureError("The ground scan has heights or coverage classes outside their range.")
        }
        let raster = ScanRaster(side: studio.side, cellM: studio.cellM, height: height, coverage: [UInt8](coverage))
        guard studio.measuredCells == raster.measuredCells, studio.filledCells == raster.filledCells else {
            throw CaptureError("The measured and filled cell counts do not match coverage.u8.")
        }
        guard Float(studio.baseM) == height.min() else {
            throw CaptureError("The scan base does not match the lowest cell in height.f32.")
        }
        try checkSlopeCount(studio.slopeFilledCells, mode: studio.mode, raster: raster)
        var capture = Capture(manifest: manifest, raster: raster)
        if studio.mode == .field {
            guard fieldSides.contains(studio.side), studio.cellM == 1,
                  let exact = try data(Role.height, bytes: cells * 2) else {
                throw CaptureError("A field scan needs a height.u16 of 65, 129 or 257 samples per side.")
            }
            guard try centimetres(raster).data == exact else {
                throw CaptureError("height.u16 does not match the centimetres derived from height.f32.")
            }
            capture.heightCM = exact
        }
        if let windows = studio.roughnessWindowsM, let file = manifest.file(role: Role.roughness) {
            guard file.bytes == cells * 4 * windows.count else {
                throw CaptureError("roughness.f32 does not hold one raster per window.")
            }
            let all = floats(try payload(file))
            capture.roughness = windows.indices.map { Array(all[($0 * cells)..<(($0 + 1) * cells)]) }
        }
        if let file = manifest.file(role: Role.puddles) {
            let outlines = try JSONDecoder().decode(PuddleOutlines.self, from: payload(file))
            try outlines.validate(side: studio.side)
            capture.puddles = outlines
        }
        return capture
    }

    /// Store puddle outlines in an existing bundle, replacing any earlier set.
    public static func setPuddles(_ outlines: PuddleOutlines, in url: URL) throws {
        let capture = try read(url)
        try outlines.validate(side: capture.raster.side)
        let data = try CaptureBundle.encode(outlines)
        try CaptureBundle.update(url, payload: .init(path: "puddles.json", role: Role.puddles, data: data))
    }
}

/// Wet areas Ben outlined on the map after rain. Points are fractional
/// columns and rows of the scan grid.
public struct PuddleOutlines: Codable, Sendable, Equatable {
    public var version = 1
    public var outlines: [[SIMD2<Double>]]

    public init(outlines: [[SIMD2<Double>]]) { self.outlines = outlines }

    private enum CodingKeys: String, CodingKey { case version, outlines }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        outlines = try fields.decode([[[Double]]].self, forKey: .outlines).map { ring in
            try ring.map { pair in
                guard pair.count == 2 else { throw CaptureError("A puddle point needs a column and a row.") }
                return SIMD2(pair[0], pair[1])
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(version, forKey: .version)
        try fields.encode(outlines.map { $0.map { [$0.x, $0.y] } }, forKey: .outlines)
    }

    public func validate(side: Int) throws {
        guard version == 1 else { throw CaptureError("These puddle outlines need a newer version.") }
        let limit = Double(side)
        guard outlines.count <= 4096, outlines.allSatisfy({ ring in
            (3...4096).contains(ring.count) && ring.allSatisfy {
                $0.x.isFinite && $0.y.isFinite && $0.x >= -1 && $0.y >= -1 && $0.x <= limit && $0.y <= limit
            }
        }) else { throw CaptureError("Each puddle outline needs at least three points inside the map.") }
    }

    /// Cells whose centre lies inside any outline (even-odd rule).
    public func mask(side: Int) -> [Bool] {
        var wet = [Bool](repeating: false, count: side * side)
        for ring in outlines where ring.count >= 3 {
            let rows = ring.map(\.y), columns = ring.map(\.x)
            let r0 = max(0, Int((rows.min() ?? 0).rounded(.up))), r1 = min(side - 1, Int((rows.max() ?? 0).rounded(.down)))
            let c0 = max(0, Int((columns.min() ?? 0).rounded(.up)))
            let c1 = min(side - 1, Int((columns.max() ?? 0).rounded(.down)))
            guard r0 <= r1, c0 <= c1 else { continue }
            for row in r0...r1 {
                for column in c0...c1 {
                    let x = Double(column), y = Double(row)
                    var inside = false, j = ring.count - 1
                    for i in ring.indices {
                        let a = ring[i], b = ring[j]
                        if (a.y > y) != (b.y > y), x < (b.x - a.x) * (y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
                        j = i
                    }
                    if inside { wet[row * side + column] = true }
                }
            }
        }
        return wet
    }
}

public enum PuddleCheck {
    /// Intersection over union of two wet-cell masks. Two dry maps agree fully.
    public static func intersectionOverUnion(_ a: [Bool], _ b: [Bool]) -> Double {
        var both = 0, either = 0
        for i in 0..<min(a.count, b.count) {
            if a[i] && b[i] { both += 1 }
            if a[i] || b[i] { either += 1 }
        }
        return either == 0 ? 1 : Double(both) / Double(either)
    }

    /// Cells at least `thresholdMM` deep in a settled-water raster.
    public static func wet(depthMM: [UInt16], thresholdMM: Int) -> [Bool] {
        depthMM.map { Int($0) >= thresholdMM }
    }
}
