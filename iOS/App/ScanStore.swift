import Foundation
import Darwin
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
    let manifestHash: String
    var id: URL { url }

    static func == (a: Self, b: Self) -> Bool {
        a.url == b.url && a.captureId == b.captureId && a.manifestHash == b.manifestHash && a.bytes == b.bytes
            && a.hasPuddles == b.hasPuddles && a.hasRecording == b.hasRecording
    }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }

    /// Files can replace a scan under the same name or edit its manifest in place.
    func checkRevision(at folder: URL) throws {
        guard ScanStore.localDirectory(folder.deletingLastPathComponent()),
              try ScanStore.entry(at: folder).2 == manifestHash else {
            throw CaptureError("This scan changed. Reopen it in the Library.")
        }
    }

    func read() throws -> GroundScan.Capture {
        try checkRevision(at: url)
        let capture = try GroundScan.read(url) { _, _ in try Task.checkCancellation() }
        guard UUID(uuidString: capture.manifest.captureId) == captureId else {
            throw CaptureError("This scan changed. Reopen it in the Library.")
        }
        return capture
    }

    /// Hash the payloads in bounded chunks off the main actor. A replacement
    /// can have the original size, name and manifest but different contents.
    @concurrent func verifyForDeletion() async throws {
        try Task.checkCancellation()
        try checkRevision(at: url)
        let _: GroundScan.Manifest = try CaptureBundle.open(url, format: GroundScan.format,
                                                           maximumVersion: GroundScan.formatVersion) { _, _ in
            try Task.checkCancellation()
        }
    }

    /// Export only the listed files. A user can add unrelated documents to a
    /// saved scan through Files.
    @concurrent func prepareShare() async throws -> SharedScan {
        try Task.checkCancellation()
        let capture = try read()
        let share = try SharedScan(filename: url.lastPathComponent)
        try CaptureBundle.copy(url, files: capture.manifest.files.map(\.path), to: share.url) { _, _ in
            try Task.checkCancellation()
        }
        let _: GroundScan.Manifest = try CaptureBundle.open(share.url, format: GroundScan.format,
                                                           maximumVersion: GroundScan.formatVersion) { _, _ in
            try Task.checkCancellation()
        }
        try checkRevision(at: share.url)
        ScanStore.protect(share.url)
        return share
    }
}

/// Kept alive by the share sheet or link transfer until it finishes or is cancelled.
final class SharedScan: Sendable {
    let url: URL
    private let folder: URL

    fileprivate init(filename: String) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("GroundScan-" + UUID().uuidString,
                                                                              isDirectory: true)
        url = folder.appendingPathComponent(filename, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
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
    private(set) var deleting = false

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
    nonisolated static func localDirectory(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink == false
    }

    /// Files can replace either member of a walk. Read the header and size
    /// from the same regular file, never loading the depth payload to list it.
    private nonisolated static func prefix(of url: URL, limit: Int) -> (bytes: Data, size: Int)? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              let size = Int(exactly: info.st_size),
              let data = try? handle.read(upToCount: min(limit, size)), data.count == min(limit, size)
        else { return nil }
        return (data, size)
    }

    nonisolated static func completeLog(_ url: URL, frames: Int, expectedHeader: Data? = nil) -> Bool {
        let folder = url.deletingLastPathComponent()
        guard frames > 0, localDirectory(folder.deletingLastPathComponent()), localDirectory(folder),
              let header = prefix(of: url, limit: FrameLog.headerBytes),
              expectedHeader == nil || expectedHeader == header.bytes,
              let layout = try? FrameLog.layout(header.bytes) else { return false }
        let payload = header.size - FrameLog.headerBytes
        let stride = FrameLog.frameBytes(width: layout.width, height: layout.height)
        return payload % stride == 0 && payload / stride == frames
    }

    private nonisolated static func completeWalk(_ walk: ScanRecording, in folder: URL) -> Bool {
        guard walk.log == "frames.gsfl", walk.frames > 0 else { return false }
        if let end = walk.endFrame, !(0..<walk.frames).contains(end) { return false }
        return completeLog(folder.appendingPathComponent(walk.log), frames: walk.frames)
    }

    private nonisolated static func savedWalk(in folder: URL) -> ScanRecording? {
        guard localDirectory(folder.deletingLastPathComponent()), localDirectory(folder),
              let metadata = prefix(of: folder.appendingPathComponent("recording.json"), limit: 1 << 20),
              metadata.bytes.count == metadata.size,
              let walk = try? JSONDecoder().decode(ScanRecording.self, from: metadata.bytes),
              completeWalk(walk, in: folder) else { return nil }
        return walk
    }

    fileprivate nonisolated static func entry(at url: URL) throws -> (GroundScan.Manifest, UUID, String) {
        let bundle = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let file = url.appendingPathComponent(CaptureBundle.manifestName)
        guard bundle.isDirectory == true, bundle.isSymbolicLink == false else {
            throw CaptureError("Expected a scan folder.")
        }
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false,
              let bytes = info.fileSize, (1...GroundScan.maximumManifestBytes).contains(bytes) else {
            throw CaptureError("The scan manifest is missing or too large.")
        }
        let data = try Data(contentsOf: file)
        let manifest = try JSONDecoder().decode(GroundScan.Manifest.self, from: data)
        let studio = manifest.studio
        guard manifest.format == GroundScan.format, manifest.formatVersion == GroundScan.formatVersion,
              let id = UUID(uuidString: manifest.captureId), (3...2049).contains(studio.side),
              studio.cellM > 0, (0...(studio.side * studio.side)).contains(studio.measuredCells),
              studio.durationS.map({ $0 >= 0 && $0 < Double(Int64.max) }) ?? true else {
            throw CaptureError("This scan has invalid or unsupported metadata.")
        }
        return (manifest, id, CaptureBundle.sha256(data))
    }

    func reload() {
        problem = nil
        if !refreshLibrary(), problem == nil {
            problem = "Some scans could not be read. Check the Scans folder in Files."
        }
    }

    /// Absence from a partial listing is insufficient to delete a recording.
    private func refreshLibrary() -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: scansFolder, withIntermediateDirectories: true)
        try? fm.createDirectory(at: recordingsFolder, withIntermediateDirectories: true)
        guard Self.localDirectory(scansFolder) else {
            problem = "The Scans folder is unavailable. Check it in Files."
            scans = []
            return false
        }
        Self.protect(root.appendingPathComponent("Scans"))
        let formatter = ISO8601DateFormatter()
        guard let urls = try? fm.contentsOfDirectory(at: scansFolder, includingPropertiesForKeys: nil) else {
            scans = []
            return false
        }
        var complete = true
        var found = [StoredScan]()
        for url in urls where url.pathExtension.lowercased() == GroundScan.fileExtension {
            guard let (manifest, id, digest) = try? Self.entry(at: url) else {
                complete = false
                continue
            }
            let studio = manifest.studio
            let cells = studio.side * studio.side
            let folder = recording(for: id)
            let walk = Self.savedWalk(in: folder)
            let recorded = walk?.mode == studio.mode && walk?.placement.side == studio.side
                && walk?.placement.cellM == studio.cellM
            found.append(StoredScan(
                url: url, name: url.deletingPathExtension().lastPathComponent, mode: studio.mode, side: studio.side,
                cellM: studio.cellM, created: formatter.date(from: manifest.createdAt) ?? .distantPast,
                bytes: Self.size(of: url), durationS: studio.durationS,
                coverage: Double(studio.measuredCells) / Double(cells), loopClosure: studio.loopClosureM,
                hasPuddles: manifest.file(role: GroundScan.Role.puddles) != nil,
                hasRecording: recorded, captureId: id, manifestHash: digest))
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
              walk: ScanRecording? = nil,
              beforePublish: () throws -> Void = { try Task.checkCancellation() }) throws -> URL {
        // Check the encoded manifest and the full bundle before creating a walk sidecar.
        let prepared = try GroundScan.bundle(raster, mode: mode, details: details)
        try FileManager.default.createDirectory(at: scansFolder, withIntermediateDirectories: true)
        let url = newURL(mode: mode, date: details.createdAt)
        func publish() throws {
            try beforePublish()
            try CaptureBundle.write(prepared.manifest, payloads: prepared.payloads, to: url)
        }
        // Publish the bundle last. If the recording metadata cannot be written,
        // the walk is still in Review and retrying Save cannot duplicate the scan.
        if var walk {
            let folder = recording(for: details.captureId)
            guard walk.mode == mode, walk.placement.side == raster.side, walk.placement.cellM == raster.cellM,
                  Self.completeWalk(walk, in: folder) else {
                throw CaptureError("The depth recording changed. Review the scan and save again.")
            }
            walk.name = url.deletingPathExtension().lastPathComponent
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let bytes = try encoder.encode(walk)
            let metadata = folder.appendingPathComponent("recording.json")
            let staged = folder.appendingPathComponent(".recording-" + UUID().uuidString)
            try bytes.write(to: staged, options: .withoutOverwriting)
            defer { _ = unlink(staged.path) }
            var pending = stat()
            guard lstat(staged.path, &pending) == 0 else { throw CaptureError("The recording metadata is unavailable.") }
            // An occupied destination belongs to another writer.
            try FileManager.default.moveItem(at: staged, to: metadata)
            Self.protect(folder)
            do {
                try publish()
            } catch {
                // Withdraw only our own unmodified sidecar. Keep the depth log for retry.
                var current = stat()
                if lstat(metadata.path, &current) == 0, current.st_ino == pending.st_ino,
                   current.st_dev == pending.st_dev, current.st_size == pending.st_size,
                   Self.prefix(of: metadata, limit: bytes.count)?.bytes == bytes {
                    _ = unlink(metadata.path)
                }
                throw error
            }
        } else {
            try publish()
        }
        Self.protect(url)
        reload()
        return url
    }

    func setPuddles(_ outlines: PuddleOutlines, for scan: StoredScan) throws {
        try scan.checkRevision(at: scan.url)
        try GroundScan.setPuddles(outlines, in: scan.url, matching: scan.manifestHash)
        Self.protect(scan.url)
        reload()
    }

    private nonisolated static func walk(in folder: URL) throws -> (recording: ScanRecording, log: Data) {
        guard let recording = savedWalk(in: folder) else { throw CaptureError("The depth recording is incomplete.") }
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
        let manifest = try base.read().manifest
        try other.checkRevision(at: other.url)
        let folders = [recording(for: base.captureId), recording(for: other.captureId)]
        let built = try await Task.detached(priority: .userInitiated) { () -> (ScanRaster, Int, Bool) in
            let walks = try folders.map { try Self.walk(in: $0) }
            let result = try ScanStitch.stitch(walks, correctDrift: true)
            let corrected = walks.contains { $0.recording.loopClosure != nil }
            return (try result.grid.raster(), result.grid.pointCount, corrected)
        }.value
        try base.checkRevision(at: base.url)
        try other.checkRevision(at: other.url)
        var details = GroundScan.Details(app: manifest.app, device: manifest.device)
        details.percentile = manifest.studio.percentile
        details.pointCount = built.1
        details.walks = 2
        details.driftCorrected = built.2 ? true : nil
        details.notes = "Stitched from \(base.name) and \(other.name)."
        return try save(built.0, mode: .field, details: details)
    }

    // A recursive removal is safe only for a folder that contains exactly the
    // regular files belonging to the selected scan or its completed recording.
    private func removeManagedFolder(_ folder: URL, files: Set<String>) throws {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let unsafe = CaptureError("Some items were kept because they contain missing or unexpected files. Check them in Files.")
        guard Self.localDirectory(folder.deletingLastPathComponent()), Self.localDirectory(folder) else { throw unsafe }
        var remaining = files
        var pending = [(folder, "")]
        while let (directory, prefix) = pending.popLast() {
            for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) {
                let info = try url.resourceValues(forKeys: Set(keys))
                let relative = prefix + url.lastPathComponent
                guard info.isSymbolicLink == false else { throw unsafe }
                if info.isDirectory == true {
                    guard files.contains(where: { $0.hasPrefix(relative + "/") }) else { throw unsafe }
                    pending.append((url, relative + "/"))
                } else {
                    guard info.isRegularFile == true, remaining.remove(relative) != nil else { throw unsafe }
                }
            }
        }
        guard remaining.isEmpty else { throw unsafe }
        try fm.removeItem(at: folder)
    }

    func delete(_ scan: StoredScan) async { await deleteAll([scan]) }

    /// Delete only the revisions confirmed by the user. Files may have added
    /// other captures, a second copy of a walk, or unrelated documents since.
    func deleteAll(_ selection: [StoredScan]? = nil) async {
        guard !deleting else { return }
        deleting = true
        defer { deleting = false }
        let visible = Set(scans)
        var recordings = Set<UUID>()
        var failure: String?
        for scan in selection ?? scans {
            do {
                guard visible.contains(scan), Self.localDirectory(scansFolder) else {
                    throw CaptureError("This scan changed. Check the library before deleting it.")
                }
                try await scan.verifyForDeletion()
                try Task.checkCancellation()
                let (manifest, id, digest) = try Self.entry(at: scan.url)
                guard id == scan.captureId, digest == scan.manifestHash else {
                    throw CaptureError("This scan changed. Check the library before deleting it.")
                }
                try removeManagedFolder(scan.url, files: Set(manifest.files.map(\.path) + [CaptureBundle.manifestName]))
                if scan.hasRecording { recordings.insert(id) }
            } catch { failure = error.localizedDescription }
        }
        guard refreshLibrary() else {
            problem = failure ?? "The library is incomplete. Recordings were kept. Check the Scans folder in Files."
            return
        }
        for id in recordings.subtracting(scans.map(\.captureId)) {
            do { try removeManagedFolder(recording(for: id), files: ["recording.json", "frames.gsfl"]) }
            catch { failure = error.localizedDescription }
        }
        problem = failure
    }

    var bytesUsed: Int { Self.size(of: scansFolder) + Self.size(of: recordingsFolder) }
}
