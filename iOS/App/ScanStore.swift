import Foundation
import Observation
import CompanionFormat

/// One capture in the library.
struct StoredScan: Identifiable, Hashable, Sendable {
    var url: URL
    var name: String
    var mode: GroundScan.Mode
    var side: Int
    var cellM: Double
    var created: Date
    var bytes: Int
    var durationS: Double?
    var coverage: Double
    var loopClosure: LoopClosure?
    var hasPuddles: Bool
    var hasRecording: Bool
    var captureId: UUID
    var id: URL { url }

    static func == (a: Self, b: Self) -> Bool {
        a.url == b.url && a.captureId == b.captureId && a.bytes == b.bytes
            && a.hasPuddles == b.hasPuddles && a.hasRecording == b.hasRecording
    }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

/// Captures live in the app's Documents folder, protected while the phone is
/// locked: finished bundles under `Scans`, and the depth frames of each walk
/// under `Recordings` so a walk can be corrected or stitched later.
@MainActor
@Observable
final class ScanStore {
    let root: URL
    private(set) var scans: [StoredScan] = []
    private(set) var problem: String?

    var scansFolder: URL { root.appendingPathComponent("Scans", isDirectory: true) }
    var recordingsFolder: URL { root.appendingPathComponent("Recordings", isDirectory: true) }

    init(root: URL) {
        self.root = root
        reload()
    }

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Mark a file or folder, and everything in it, unreadable while the phone is locked.
    nonisolated static func protect(_ url: URL) {
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        try? fm.setAttributes(attributes, ofItemAtPath: url.path)
        if let children = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let child as URL in children { try? fm.setAttributes(attributes, ofItemAtPath: child.path) }
        }
    }

    nonisolated static func size(of url: URL) -> Int {
        let fm = FileManager.default
        var total = 0
        if let children = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let child as URL in children {
                total += (try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
        }
        return total
    }

    func recording(for captureId: UUID) -> URL {
        recordingsFolder.appendingPathComponent(captureId.uuidString, isDirectory: true)
    }

    // Files can copy or replace bundles between visits to the library. Validate
    // the index without hashing the large rasters until the scan is opened.
    private func entry(at url: URL) throws -> (GroundScan.Manifest, UUID) {
        let bundle = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let file = url.appendingPathComponent(CaptureBundle.manifestName)
        guard bundle.isDirectory == true, bundle.isSymbolicLink == false else {
            throw CaptureError("Expected a scan folder.")
        }
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false,
              let bytes = info.fileSize, (1...(1 << 20)).contains(bytes) else {
            throw CaptureError("The scan manifest is missing or too large.")
        }
        let manifest = try JSONDecoder().decode(GroundScan.Manifest.self, from: Data(contentsOf: file))
        let studio = manifest.studio
        guard manifest.format == GroundScan.format, manifest.formatVersion == GroundScan.formatVersion,
              let id = UUID(uuidString: manifest.captureId), (3...2049).contains(studio.side),
              studio.cellM > 0, (0...(studio.side * studio.side)).contains(studio.measuredCells),
              studio.durationS.map({ $0 >= 0 && $0 < Double(Int64.max) }) ?? true else {
            throw CaptureError("This scan has invalid or unsupported metadata.")
        }
        return (manifest, id)
    }

    func reload() {
        problem = nil
        _ = refreshLibrary()
    }

    /// Absence from a partial listing is insufficient to delete a recording.
    private func refreshLibrary() -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: scansFolder, withIntermediateDirectories: true)
        try? fm.createDirectory(at: recordingsFolder, withIntermediateDirectories: true)
        Self.protect(root.appendingPathComponent("Scans"))
        let formatter = ISO8601DateFormatter()
        guard let urls = try? fm.contentsOfDirectory(at: scansFolder, includingPropertiesForKeys: nil) else {
            scans = []
            return false
        }
        var complete = true
        var found = [StoredScan]()
        for url in urls where url.pathExtension.lowercased() == GroundScan.fileExtension {
            guard let (manifest, id) = try? entry(at: url) else {
                complete = false
                continue
            }
            let studio = manifest.studio
            let cells = studio.side * studio.side
            let folder = recording(for: id)
            let recorded = fm.fileExists(atPath: folder.appendingPathComponent("recording.json").path)
                && fm.fileExists(atPath: folder.appendingPathComponent("frames.gsfl").path)
            found.append(StoredScan(
                url: url, name: url.deletingPathExtension().lastPathComponent, mode: studio.mode, side: studio.side,
                cellM: studio.cellM, created: formatter.date(from: manifest.createdAt) ?? .distantPast,
                bytes: Self.size(of: url), durationS: studio.durationS,
                coverage: Double(studio.measuredCells) / Double(cells), loopClosure: studio.loopClosureM,
                hasPuddles: manifest.file(role: GroundScan.Role.puddles) != nil,
                hasRecording: recorded, captureId: id))
        }
        scans = found.sorted { ($0.created, $0.name) > ($1.created, $1.name) }
        return complete
    }

    /// A bundle URL that is not taken yet, named after the mode and the time.
    func newURL(mode: GroundScan.Mode, date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let stem = (mode == .field ? "Field " : "Patch ") + formatter.string(from: date)
        var url = scansFolder.appendingPathComponent(stem + "." + GroundScan.fileExtension, isDirectory: true)
        var copy = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = scansFolder.appendingPathComponent("\(stem) \(copy)." + GroundScan.fileExtension, isDirectory: true)
            copy += 1
        }
        return url
    }

    @discardableResult
    func save(_ raster: ScanRaster, mode: GroundScan.Mode, details: GroundScan.Details,
              walk: ScanRecording? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: scansFolder, withIntermediateDirectories: true)
        let url = newURL(mode: mode, date: details.createdAt)
        // Publish the bundle last. If the recording metadata cannot be written,
        // the walk is still in Review and retrying Save cannot duplicate the scan.
        if var walk {
            let folder = recording(for: details.captureId)
            walk.name = url.deletingPathExtension().lastPathComponent
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try encoder.encode(walk).write(to: folder.appendingPathComponent("recording.json"), options: .atomic)
            Self.protect(folder)
        }
        try GroundScan.write(raster, mode: mode, details: details, to: url)
        Self.protect(url)
        reload()
        return url
    }

    func setPuddles(_ outlines: PuddleOutlines, for scan: StoredScan) throws {
        try GroundScan.setPuddles(outlines, in: scan.url)
        Self.protect(scan.url)
        reload()
    }

    private nonisolated static func walk(in folder: URL) throws -> (recording: ScanRecording, log: Data) {
        let recording = try JSONDecoder().decode(
            ScanRecording.self, from: Data(contentsOf: folder.appendingPathComponent("recording.json")))
        return (recording, try Data(contentsOf: folder.appendingPathComponent(recording.log), options: .mappedIfSafe))
    }

    /// Scans that can be stitched with this one: field walks of the same
    /// square whose depth frames are still on the phone.
    func stitchPartners(for scan: StoredScan) -> [StoredScan] {
        guard scan.mode == .field, scan.hasRecording else { return [] }
        return scans.filter { $0.captureId != scan.captureId && $0.mode == .field && $0.hasRecording && $0.side == scan.side }
    }

    /// Join two walks of the same square into a new scan. Both must have
    /// started on the same marker facing the same way and share a strip.
    @discardableResult
    func stitch(_ base: StoredScan, with other: StoredScan) async throws -> URL {
        guard base.captureId != other.captureId else { throw CaptureError("Choose two different walks.") }
        let manifest = try GroundScan.read(base.url).manifest
        let folders = [recording(for: base.captureId), recording(for: other.captureId)]
        let built = try await Task.detached(priority: .userInitiated) { () -> (ScanRaster, Int, Bool) in
            let walks = try folders.map { try Self.walk(in: $0) }
            let result = try ScanStitch.stitch(walks, correctDrift: true)
            let corrected = walks.contains { $0.recording.loopClosure != nil }
            return (try result.grid.raster(), result.grid.pointCount, corrected)
        }.value
        var details = GroundScan.Details(app: manifest.app, device: manifest.device)
        details.percentile = manifest.studio.percentile
        details.pointCount = built.1
        details.walks = 2
        details.driftCorrected = built.2 ? true : nil
        details.notes = "Stitched from \(base.name) and \(other.name)."
        return try save(built.0, mode: .field, details: details)
    }

    func delete(_ scan: StoredScan) {
        let fm = FileManager.default
        do {
            guard scans.contains(where: { $0.url == scan.url && $0.captureId == scan.captureId }),
                  try entry(at: scan.url).1 == scan.captureId else {
                throw CaptureError("This scan changed. Check the library before deleting it.")
            }
            try fm.removeItem(at: scan.url)
            let folder = recording(for: scan.captureId)
            if refreshLibrary(), !scans.contains(where: { $0.captureId == scan.captureId }),
               fm.fileExists(atPath: folder.path) {
                try fm.removeItem(at: folder)
            }
            problem = nil
        } catch {
            reload()
            problem = error.localizedDescription
        }
    }

    func deleteAll() {
        let fm = FileManager.default
        for folder in [scansFolder, recordingsFolder] {
            for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try? fm.removeItem(at: url)
            }
        }
        reload()
    }

    var bytesUsed: Int { Self.size(of: scansFolder) + Self.size(of: recordingsFolder) }
}
