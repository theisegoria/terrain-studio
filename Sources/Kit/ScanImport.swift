import Foundation
import Darwin
import CompanionFormat

/// Ground Scan captures from the iPhone companion: import a field scan as a
/// centimetre project, and compare a scan with a project without importing it.
extension Engine {
    public static let scanHelp = """
    import-scan <scan.groundscan> --out <new.terrainproject>
        Check a field scan's hashes, import its height.u16 and link the scan as a capture reference.
        import-capture <scan.groundscan> --project <new.terrainproject> does the same.
    compare-scan <scan.groundscan> <project.terrainproject> [--region x,z,w,h] [--puddles [--wet-mm 1...1000]]
        [--bench history.jsonl]
        Report roughness, slope classes and depression volume of the scan beside a square project region (w = h),
        and with --puddles the overlap of outlined puddles with settled water. Appends scan-compare records.
    """

    /// The folder beside a project that holds its imported captures.
    public static let captureFolder = "captures"
    public static let scanReferenceKind = "capture"
    public static let scanReferenceRole = "ground-scan"

    /// Import a field scan into a new project file. The bundle is copied to
    /// `captures/` beside the project and pinned in the project's suite block.
    /// `progress` reports fractions up to 0.98, just before the final verification.
    /// Throwing from it stops the import and removes what it had copied.
    @discardableResult
    public static func importScan(_ bundle: URL, to project: URL,
                                  progress: (Double) throws -> Void = { _ in }) throws -> String {
        let bundle = bundle.absoluteURL.standardizedFileURL, project = project.absoluteURL.standardizedFileURL
        guard project.pathExtension.lowercased() == Studio.projectExtension else { throw StudioError(verbatim:scanHelp) }
        let capture: GroundScan.Capture
        do { capture = try GroundScan.read(bundle) { try progress(0.7 * (Double($0) / Double(max(1, $1)))) } }
        catch let error as CaptureError { throw StudioError(verbatim:error.message) }
        guard capture.manifest.studio.mode == .field, let heights = capture.heightCM else {
            throw StudioError("A patch scan is a reference, not terrain. Use compare-scan to read it against a project.")
        }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: project.path) else {
            throw StudioError("Choose a new project path. Existing files are preserved.")
        }
        let manifestHash = try CaptureBundle.sha256(of: bundle.appendingPathComponent(CaptureBundle.manifestName)).digest
        let folder = project.deletingLastPathComponent().appendingPathComponent(captureFolder, isDirectory: true)
        let hadFolder = fm.fileExists(atPath: folder.path)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw StudioError("Choose a project folder where captures is a local directory.")
        }
        var finished = false
        // rmdir only takes a folder away while it is empty.
        defer { if !finished && !hadFolder { rmdir(folder.path) } }
        let copy = folder.appendingPathComponent(bundle.lastPathComponent, isDirectory: true)
        guard !fm.fileExists(atPath: copy.path) else {
            throw StudioError("\(copy.lastPathComponent) already exists. Existing captures are kept.")
        }
        let staging = folder.appendingPathComponent(".scan-" + UUID().uuidString, isDirectory: true)
        do {
            try CaptureBundle.copy(bundle, files: capture.manifest.files.map(\.path), to: staging) {
                try progress(0.7 + 0.25 * Double($0) / Double(max(1, $1)))
            }
            var owned = stat()
            guard lstat(staging.path, &owned) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var cleanup = staging
            defer {
                var item = stat()
                if !finished, lstat(cleanup.path, &item) == 0,
                   item.st_dev == owned.st_dev, item.st_ino == owned.st_ino {
                    try? fm.removeItem(at: cleanup)
                }
            }
            var next = try importing(heights, named: "height.u16", into: Project())
            next.name = bundle.deletingPathExtension().lastPathComponent
            var history = try HistoryTimeline(data: next.encoded(), tool: Studio.cli)
            history.enable()
            try progress(0.98)
            // A callback can change a staged file even after its last chunk was
            // hashed. Keep all caller code before this pass and poll cancellation
            // directly while checking every payload against the source revision.
            try Task.checkCancellation()
            let copied: GroundScan.Manifest = try CaptureBundle.open(staging, format: GroundScan.format,
                                                                    maximumVersion: GroundScan.formatVersion) { _, _ in
                try Task.checkCancellation()
            }
            var checked = stat()
            guard copied == capture.manifest, lstat(staging.path, &checked) == 0,
                  checked.st_dev == owned.st_dev, checked.st_ino == owned.st_ino else {
                throw StudioError("The scan changed during import. Import the scan again.")
            }
            // Keep cancellation before publication. A concurrently arriving capture wins.
            try Task.checkCancellation()
            guard renamex_np(staging.path, copy.path, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST {
                    throw StudioError("\(copy.lastPathComponent) already exists. Existing captures are kept.")
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            cleanup = copy
            let reference = try HistoryReference.make(file: copy, relativeTo: project, kind: scanReferenceKind,
                                                       role: scanReferenceRole)
            guard reference.sha256 == manifestHash else {
                throw StudioError("The scan changed during import. Import the scan again.")
            }
            try history.link(reference)
            try history.encoded().write(to: project, options: .withoutOverwriting)
            finished = true
        } catch let error as CaptureError { throw StudioError(verbatim:error.message) }
        let studio = capture.manifest.studio
        var lines = ["Imported \(studio.side)² scan heights at one metre spacing from \(bundle.lastPathComponent)."]
        lines.append(String(format: "Lowest cell %.3f m in the scan frame. Measured %d cells, filled %d.",
                            studio.baseM, studio.measuredCells, studio.filledCells))
        if let loop = studio.loopClosureM {
            lines.append(String(format: "Loop closure %.3f m horizontal, %.3f m vertical%@.", loop.horizontal,
                                loop.vertical, loop.acceptable ? "" : " (above the 0.3 m vertical limit)"))
        } else {
            lines.append("No loop closure was recorded, so drift along the walk is unknown.")
        }
        lines.append("Grid north is the heading at the start of the scan, not true north.")
        lines.append("Linked \(captureFolder)/\(copy.lastPathComponent) as a \(scanReferenceKind) reference.")
        return lines.joined(separator: "\n")
    }

    static func importScanCommand(_ args: [String]) throws -> String {
        guard args.count == 4, args[2] == (args[0] == "import-capture" ? "--project" : "--out") else {
            throw StudioError(verbatim:scanHelp)
        }
        return try importScan(URL(fileURLWithPath: args[1]), to: URL(fileURLWithPath: args[3]))
    }
}

/// Statistics of one square height grid, in physical units.
public struct ScanStatistics: Codable, Sendable, Equatable {
    public var cellM: Double
    public var side: Int
    public var roughness: [Roughness.Band]
    /// Exponent and 1 m amplitude of rms = amplitude · window^exponent.
    public var roughnessExponent, roughnessAt1M: Double?
    /// Share of cells per slope class: below 2°, 5°, 10°, 20°, 30°, 45° and above.
    public var slopeShares: [Double]
    public var depressionM3: Double
    public var depressionMMPerM2: Double

    public init(_ raster: ScanRaster) {
        cellM = raster.cellM
        side = raster.side
        roughness = Roughness.spectrum(raster)
        let law = Roughness.powerLaw(roughness)
        roughnessExponent = law?.exponent
        roughnessAt1M = law?.amplitudeAt1M
        slopeShares = TerrainShape.slopeHistogram(raster)
        depressionM3 = TerrainShape.depressionVolume(raster)
        let area = Double(raster.side * raster.side) * raster.cellM * raster.cellM
        depressionMMPerM2 = depressionM3 / area * 1000
    }
}

public struct ScanComparison: Codable, Sendable, Equatable {
    /// The same deterministic report is exported by the studio and compare-scan.
    public func reportJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(self)
    }

    public struct Difference: Codable, Sendable, Equatable {
        /// Scan minus project at window sizes both grids have.
        public var roughness: [Roughness.Band]
        public var roughnessExponent: Double?
        /// The project's power law read at the scan's smallest window, against
        /// what the scan measured there. An extrapolation below the project's cell size.
        public var projectedRmsAtScanWindowM, scanRmsAtScanWindowM: Double?
        public var slopeShares: [Double]
        public var slopeSharesL1: Double
        public var depressionMMPerM2: Double
    }

    public struct Puddles: Codable, Sendable, Equatable {
        public var intersectionOverUnion: Double
        public var outlinedCells, settledWetCells, wetMM, ticks, rainMM: Int
    }

    public var scan, project: ScanStatistics
    /// Column, row and side of the project region, in samples.
    public var region: [Int]
    public var difference: Difference
    public var puddles: Puddles?

    public init(scan: ScanRaster, project: ScanRaster, region: [Int]) {
        self.scan = ScanStatistics(scan)
        self.project = ScanStatistics(project)
        self.region = region
        let a = self.scan, b = self.project
        let shared = a.roughness.compactMap { band -> Roughness.Band? in
            guard let other = b.roughness.first(where: { abs($0.windowM - band.windowM) <= 1e-9 * band.windowM }) else {
                return nil
            }
            return Roughness.Band(windowM: band.windowM, rmsM: band.rmsM - other.rmsM)
        }
        let shares = zip(a.slopeShares, b.slopeShares).map { $0 - $1 }
        var projected: Double?
        if let first = a.roughness.first, let exponent = b.roughnessExponent, let amplitude = b.roughnessAt1M {
            projected = amplitude * pow(first.windowM, exponent)
        }
        difference = Difference(
            roughness: shared,
            roughnessExponent: a.roughnessExponent.flatMap { x in b.roughnessExponent.map { x - $0 } },
            projectedRmsAtScanWindowM: projected, scanRmsAtScanWindowM: a.roughness.first?.rmsM,
            slopeShares: shares, slopeSharesL1: shares.reduce(0) { $0 + abs($1) },
            depressionMMPerM2: a.depressionMMPerM2 - b.depressionMMPerM2)
    }
}

extension Engine {
    /// A square block of a project's centimetre heights as a metre raster.
    static func raster(_ map: Landscape, column: Int, row: Int, side: Int) throws -> ScanRaster {
        guard side >= 3, side <= map.n, column >= 0, row >= 0, column <= map.n - side, row <= map.n - side else {
            throw StudioError("The region must be a square of at least 3 samples inside the \(map.n)² map.")
        }
        var height = [Float]()
        height.reserveCapacity(side * side)
        for z in row..<(row + side) {
            for x in column..<(column + side) { height.append(Float(map.height[z * map.n + x]) / 100) }
        }
        return ScanRaster(side: side, cellM: 1, height: height, coverage: .init(repeating: 3, count: side * side))
    }

    public static func compareScan(_ bundle: URL, project url: URL, region: [Int]? = nil, puddles: Bool = false,
                                   wetMM: Int = 5) throws -> ScanComparison {
        try compareScan(bundle, project: Project.read(Data(contentsOf: url)), region: region,
                        puddles: puddles, wetMM: wetMM)
    }

    /// The history pin is checked before reading its manifest. The capture reader
    /// checks the payloads as well. Never accept a changed reference implicitly.
    public static func compareScan(_ reference: HistoryReference, relativeTo file: URL, project: Project,
                                   region: [Int]? = nil, puddles: Bool = false, wetMM: Int = 5) throws -> ScanComparison {
        guard reference.kind == scanReferenceKind, reference.status(relativeTo: file) == "current" else {
            throw StudioError("The project scan is missing or changed. Check its reference in Project History.")
        }
        let bundle = file.deletingLastPathComponent().appendingPathComponent(reference.path, isDirectory: true)
        return try compareScan(bundle, project: project, region: region, puddles: puddles, wetMM: wetMM)
    }

    /// Compare the in-memory project, including unsaved edits, without writing a
    /// temporary project or recording an automatic benchmark.
    public static func compareScan(_ bundle: URL, project: Project, region: [Int]? = nil, puddles: Bool = false,
                                   wetMM: Int = 5) throws -> ScanComparison {
        guard let power = Int(exactly: project["power"]), (6...11).contains(power) else {
            throw StudioError("Use a whole terrain grid exponent from 6 through 11.")
        }
        let n = (1 << power) + 1
        let area = region ?? [0, 0, n]
        guard area.count == 3, (3...n).contains(area[2]),
              (0...(n - area[2])).contains(area[0]), (0...(n - area[2])).contains(area[1]) else {
            throw StudioError("The region must be a square of at least 3 samples inside the \(n)² map.")
        }
        guard (1...1000).contains(wetMM) else { throw StudioError("Use a wet depth of 1 through 1000 mm.") }
        try Task.checkCancellation()
        let capture: GroundScan.Capture
        do { capture = try GroundScan.read(bundle) } catch let error as CaptureError { throw StudioError(verbatim:error.message) }
        if puddles {
            guard capture.puddles != nil else {
                throw StudioError("This scan has no puddle outlines. Mark them on the phone's Puddles screen first.")
            }
            guard capture.raster.side == n, capture.raster.cellM == 1 else {
                throw StudioError("Puddles compare a field scan with the project imported from it: both must be \(n)² at one metre.")
            }
            guard project["waterTicks"] > 0 else {
                throw StudioError("Set the project's water ticks above zero so there is settled water to compare.")
            }
        }
        let map = try Landscape(project, size: n)
        try Task.checkCancellation()
        var result = ScanComparison(scan: capture.raster,
                                    project: try raster(map, column: area[0], row: area[1], side: area[2]),
                                    region: area)
        try Task.checkCancellation()
        if puddles, let outlines = capture.puddles {
            var wetProject = project
            wetProject["waterEnabled"] = 1
            let water = try TransientWater(map, project: wetProject)
            let outlined = outlines.mask(side: n), settled = PuddleCheck.wet(depthMM: water.depth, thresholdMM: wetMM)
            result.puddles = .init(intersectionOverUnion: PuddleCheck.intersectionOverUnion(outlined, settled),
                                   outlinedCells: outlined.count { $0 }, settledWetCells: settled.count { $0 },
                                   wetMM: wetMM, ticks: water.ticks, rainMM: Int(project["waterRain"]))
        }
        return result
    }

    static func compareScanCommand(_ args: [String]) throws -> String {
        guard args.count >= 3 else { throw StudioError(verbatim:scanHelp) }
        var region: [Int]?, puddles = false, wetMM: Int?, bench: URL?, seen = Set<String>()
        var rest = args.dropFirst(3)
        while let flag = rest.popFirst() {
            guard seen.insert(flag).inserted else { throw StudioError(verbatim:scanHelp) }
            if flag == "--puddles" { puddles = true; continue }
            guard let value = rest.popFirst() else { throw StudioError(verbatim:scanHelp) }
            switch flag {
            case "--region":
                let fields = value.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count == 4, let x = Int(fields[0]), let z = Int(fields[1]),
                      let width = Int(fields[2]), let height = Int(fields[3]), width == height else {
                    throw StudioError(verbatim:scanHelp)
                }
                region = [x, z, width]
            case "--wet-mm":
                guard let depth = Int(value), (1...1000).contains(depth) else { throw StudioError(verbatim:scanHelp) }
                wetMM = depth
            case "--bench": bench = URL(fileURLWithPath: value)
            default: throw StudioError(verbatim:scanHelp)
            }
        }
        guard wetMM == nil || puddles else { throw StudioError(verbatim:scanHelp) }
        let projectURL = URL(fileURLWithPath: args[2])
        let project = try Project.read(Data(contentsOf: projectURL))
        let result = try compareScan(URL(fileURLWithPath: args[1]), project: project, region: region,
                                     puddles: puddles, wetMM: wetMM ?? 5)
        let seed = Int(project["seed"])
        var metrics = result.difference.roughness.map {
            BenchMetric("terrain.scan.roughnessGap.\(Self.label($0.windowM))", abs($0.rmsM), "m")
        }
        if let exponent = result.difference.roughnessExponent {
            metrics.append(BenchMetric("terrain.scan.roughnessExponentGap", abs(exponent), "exponent"))
        }
        metrics.append(BenchMetric("terrain.scan.slopeSharesL1", result.difference.slopeSharesL1, "ratio"))
        metrics.append(BenchMetric("terrain.scan.depressionGap", abs(result.difference.depressionMMPerM2), "mm"))
        if let check = result.puddles {
            metrics.append(BenchMetric("terrain.scan.puddleIoU", check.intersectionOverUnion, "ratio", better: "higher"))
        }
        try ScanBench.append(metrics, seed: seed, to: bench ?? URL(fileURLWithPath: ".bench/history.jsonl"))
        return String(decoding: try result.reportJSON(), as: UTF8.self)
    }

    private static func label(_ windowM: Double) -> String {
        String(format: "%gm", locale: Locale(identifier: "en_US_POSIX"), windowM)
    }
}

/// Appends `studio.bench` records for the scan-compare gate. The vendored
/// StudioBench keeps its machine and file helpers private, so this writer
/// reads the same installation file and follows the same append rules.
enum ScanBench {
    static let gate = "scan-compare"

    private static func system(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func git(_ arguments: [String]) -> String? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-optional-locks"] + arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The random installation identifier StudioBench created, or a new one.
    private static func installation() throws -> UUID {
        let fm = FileManager.default
        let folder = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("StudioBench", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.appendingPathComponent("installation.txt").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw StudioError("Unable to access the benchmark installation ID.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? file.close() }
        var info = stat()
        guard flock(fd, LOCK_EX) == 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size <= 36 else { throw StudioError("Invalid local benchmark installation file.") }
        let bytes = try file.readToEnd() ?? Data()
        if bytes.isEmpty {
            let id = UUID()
            try file.write(contentsOf: Data(id.uuidString.utf8))
            try file.synchronize()
            return id
        }
        guard let id = UUID(uuidString: String(decoding: bytes, as: UTF8.self)) else {
            throw StudioError("Invalid local benchmark installation ID.")
        }
        return id
    }

    static func append(_ metrics: [BenchMetric], seed: Int, to url: URL) throws {
        guard url.pathExtension == "jsonl" else { throw StudioError("Choose a .jsonl history file.") }
        let info = ProcessInfo.processInfo
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        let machine = StudioBench.Machine(id: try installation(), model: system("hw.model"),
                                          chip: system("machdep.cpu.brand_string"), memory: info.physicalMemory,
                                          os: info.operatingSystemVersionString, configuration: configuration)
        var commit = "unknown", dirty = true
        if FileManager.default.fileExists(atPath: ".git"),
           let studio = try? String(contentsOfFile: "Sources/Kit/Studio.swift", encoding: .utf8),
           studio.contains(Studio.identifier), let sha = git(["rev-parse", "--verify", "HEAD"]),
           let changes = git(["status", "--porcelain"]) {
            commit = sha
            dirty = !changes.isEmpty
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.string(from: Date()), run = UUID()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for metric in metrics {
            let record = StudioBench.Record(
                runID: run, format: "studio.bench", schemaVersion: 1, tool: Studio.cli, toolVersion: Studio.version,
                gitCommit: commit, dirty: dirty, date: date, machine: machine, gate: gate, metric: metric.name,
                value: metric.value, unit: metric.unit, better: metric.better, item: "ground-scan",
                threshold: metric.threshold, seed: seed, hash: metric.hash)
            try record.validate()
            data.append(try encoder.encode(record))
            data.append(10)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw StudioError("Cannot open the history for appending.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
              flock(fd, LOCK_EX) == 0 else { throw StudioError("Expected a regular, writable history file.") }
        let old = try file.readToEnd() ?? Data()
        if !old.isEmpty {
            guard old.last == 10 else { throw StudioError("History ends with an incomplete record. Original file preserved.") }
            _ = try StudioBench.read(old)
        }
        try file.seekToEnd()
        do {
            try file.write(contentsOf: data)
            try file.synchronize()
        } catch {
            try? file.truncate(atOffset: UInt64(old.count))
            throw error
        }
    }
}
