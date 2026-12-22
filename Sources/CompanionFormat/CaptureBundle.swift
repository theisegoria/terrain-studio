import Foundation
import CryptoKit

public struct CaptureError: LocalizedError, Sendable, Equatable {
    public let message: String
    /// A literal is looked up in the app's string catalog. The command-line
    /// tool has no catalog and prints the English text. The fixed locale leaves
    /// numbers as 1234, not 1,234, in every region.
    public init(_ message: String.LocalizationValue) {
        self.message = String(localized:message,locale:Locale(identifier:"en_US_POSIX"))
    }
    public init(verbatim message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The `manifest.json` every companion capture bundle carries. `Studio` holds
/// the fields one studio defines for its own captures.
public struct CaptureManifest<Studio: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    public struct App: Codable, Sendable, Equatable {
        public var name, version, build: String
        public init(name: String, version: String, build: String) {
            self.name = name
            self.version = version
            self.build = build
        }
    }

    public struct Device: Codable, Sendable, Equatable {
        /// A model identifier such as `iPhone17,1`, never a marketing name.
        public var model: String
        public var systemVersion: String
        public var capabilities: [String]
        public init(model: String, systemVersion: String, capabilities: [String]) {
            self.model = model
            self.systemVersion = systemVersion
            self.capabilities = capabilities
        }
    }

    public struct Clock: Codable, Sendable, Equatable {
        public var source, unit: String
        public init(source: String, unit: String) {
            self.source = source
            self.unit = unit
        }
    }

    public struct File: Codable, Sendable, Equatable {
        public var path, role: String
        public var bytes: Int
        public var sha256: String
        public init(path: String, role: String, bytes: Int, sha256: String) {
            self.path = path
            self.role = role
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    public var format: String
    public var formatVersion: Int
    public var captureId: String
    public var createdAt: String
    public var app: App
    public var device: Device
    public var clock: Clock
    public var files: [File]
    public var notes: String?
    public var studio: Studio

    public init(format: String, formatVersion: Int, captureId: UUID, createdAt: Date, app: App, device: Device,
                clock: Clock, files: [File] = [], notes: String? = nil, studio: Studio) {
        self.format = format
        self.formatVersion = formatVersion
        self.captureId = captureId.uuidString
        self.createdAt = CaptureBundle.timestamp(createdAt)
        self.app = app
        self.device = device
        self.clock = clock
        self.files = files
        self.notes = notes
        self.studio = studio
    }

    public func file(role: String) -> File? { files.first { $0.role == role } }
}

/// One payload file to store in a bundle.
public struct CapturePayload: Sendable, Equatable {
    public var path, role: String
    public var data: Data
    public init(path: String, role: String, data: Data) {
        self.path = path
        self.role = role
        self.data = data
    }
}

/// Reads, checks and writes the directory bundle shared by the companion apps.
public enum CaptureBundle {
    public static let manifestName = "manifest.json"
    /// Studio Link's payload cap, which a capture bundle must also respect.
    public static let maximumBytes = 1 << 30
    static let maximumManifestBytes = 1 << 20

    /// Called with the bytes handled so far and in all. Throwing stops the work and leaves nothing half made.
    public typealias Progress = (_ done: Int, _ total: Int) throws -> Void

    public static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Hash a file in pieces so a large payload never has to fit in memory.
    public static func sha256(of url: URL, each: (Int) throws -> Void = { _ in }) throws -> (digest: String, bytes: Int) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256(), total = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
            total += chunk.count
            try each(total)
        }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), total)
    }

    /// A payload path stays inside the bundle and never names the manifest.
    static func safe(_ path: String) -> Bool {
        guard (1...512).contains(path.utf8.count), !path.hasPrefix("/"), !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix(".") }
            && path.lowercased() != manifestName
    }

    private struct Header: Decodable {
        let format: String
        let formatVersion: Int
    }

    private static func regularFile(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
            throw CaptureError("\(url.lastPathComponent) is not a regular file inside the capture.")
        }
        return size
    }

    /// Decode the manifest and check every listed file's size and hash.
    /// A capture with a wrong, missing or oversized file is rejected whole.
    public static func open<Studio>(_ bundle: URL, format: String, maximumVersion: Int,
                                    studio: Studio.Type = Studio.self,
                                    progress: Progress = { _, _ in }) throws -> CaptureManifest<Studio> {
        func checkDirectory(_ url: URL) throws {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else {
                throw CaptureError("Capture folders cannot be symbolic links.")
            }
        }
        try checkDirectory(bundle)
        let manifestURL = bundle.appendingPathComponent(manifestName)
        guard let size = try? regularFile(manifestURL) else {
            throw CaptureError("This folder is not a capture: it has no manifest.json.")
        }
        guard size <= maximumManifestBytes else { throw CaptureError("The capture manifest is too large.") }
        let bytes = try Data(contentsOf: manifestURL)
        guard let header = try? JSONDecoder().decode(Header.self, from: bytes) else {
            throw CaptureError("The capture manifest is not valid JSON with a format and version.")
        }
        guard header.format == format else {
            throw CaptureError("This capture has format \(header.format). Expected \(format).")
        }
        guard header.formatVersion >= 1 else { throw CaptureError("The capture format version must be 1 or more.") }
        guard header.formatVersion <= maximumVersion else {
            throw CaptureError("This capture uses format version \(header.formatVersion). This build reads up to version \(maximumVersion).")
        }
        let manifest: CaptureManifest<Studio>
        do { manifest = try JSONDecoder().decode(CaptureManifest<Studio>.self, from: bytes) }
        catch { throw CaptureError("The capture manifest is missing required fields.") }
        guard UUID(uuidString: manifest.captureId) != nil else {
            throw CaptureError("The capture identifier is not a UUID.")
        }
        var seen = Set<String>(), total = size
        let listed = manifest.files.reduce(0) { min(maximumBytes, $0 + max(0, min(maximumBytes, $1.bytes))) }
        var checked = 0
        for file in manifest.files {
            guard safe(file.path), seen.insert(file.path.lowercased()).inserted, file.bytes >= 0 else {
                throw CaptureError("The capture lists an unsafe or repeated file path.")
            }
            guard file.bytes <= maximumBytes - total else { throw CaptureError("The capture is larger than 1 GiB.") }
            total += file.bytes
            var directory = bundle
            for part in file.path.split(separator: "/").dropLast() {
                directory.appendPathComponent(String(part), isDirectory: true)
                try checkDirectory(directory)
            }
            let url = bundle.appendingPathComponent(file.path)
            guard let actual = try? regularFile(url) else {
                throw CaptureError("The capture is missing \(file.path).")
            }
            guard actual == file.bytes else {
                throw CaptureError("\(file.path) has \(actual) bytes. The manifest lists \(file.bytes).")
            }
            guard try sha256(of: url, each: { try progress(checked + $0, listed) }).digest == file.sha256 else {
                throw CaptureError("\(file.path) does not match its SHA-256 in the manifest.")
            }
            checked += file.bytes
        }
        return manifest
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// Write a new bundle. The folder appears under its final name only when
    /// every file is on disk, and an existing bundle is never replaced.
    @discardableResult
    public static func write<Studio>(_ manifest: CaptureManifest<Studio>, payloads: [CapturePayload],
                                     to bundle: URL) throws -> CaptureManifest<Studio> {
        var manifest = manifest
        var total = 0, seen = Set<String>()
        manifest.files = try payloads.map { payload in
            guard safe(payload.path), seen.insert(payload.path.lowercased()).inserted else {
                throw CaptureError("Unsafe or repeated payload path \(payload.path).")
            }
            total += payload.data.count
            return .init(path: payload.path, role: payload.role, bytes: payload.data.count,
                         sha256: sha256(payload.data))
        }
        guard total <= maximumBytes else { throw CaptureError("The capture is larger than 1 GiB.") }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: bundle.path) else {
            throw CaptureError("A capture named \(bundle.lastPathComponent) already exists.")
        }
        let staging = bundle.deletingLastPathComponent()
            .appendingPathComponent(".capture-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            for payload in payloads {
                let url = staging.appendingPathComponent(payload.path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try payload.data.write(to: url)
            }
            try encode(manifest).write(to: staging.appendingPathComponent(manifestName))
            try fm.moveItem(at: staging, to: bundle)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return manifest
    }

    /// Copy a checked bundle: the manifest bytes as they are, so unknown fields
    /// survive, and only the files the manifest lists.
    /// `progress` counts files here, because the system copies each one in a single step.
    public static func copy(_ bundle: URL, files: [String], to destination: URL,
                            progress: Progress = { _, _ in }) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else {
            throw CaptureError("\(destination.lastPathComponent) already exists. Existing captures are kept.")
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".capture-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            for (done, path) in ([manifestName] + files).enumerated() {
                try progress(done, files.count + 1)
                let target = staging.appendingPathComponent(path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: bundle.appendingPathComponent(path), to: target)
            }
            try progress(files.count + 1, files.count + 1)
            try fm.moveItem(at: staging, to: destination)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// Add or replace one payload in an existing bundle. The manifest is edited
    /// as a JSON object, so fields this build does not know stay in place.
    public static func update(_ bundle: URL, payload: CapturePayload,
                              studio changes: [String: Any] = [:]) throws {
        guard safe(payload.path) else { throw CaptureError("Unsafe payload path \(payload.path).") }
        let manifestURL = bundle.appendingPathComponent(manifestName)
        guard var object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any],
              var files = object["files"] as? [[String: Any]] else {
            throw CaptureError("The capture manifest is not valid.")
        }
        files.removeAll { ($0["path"] as? String)?.lowercased() == payload.path.lowercased() }
        files.append(["path": payload.path, "role": payload.role, "bytes": payload.data.count,
                      "sha256": sha256(payload.data)])
        let total = files.reduce(0) { $0 + (($1["bytes"] as? Int) ?? 0) }
        guard total <= maximumBytes else { throw CaptureError("The capture is larger than 1 GiB.") }
        object["files"] = files
        if !changes.isEmpty {
            var studio = object["studio"] as? [String: Any] ?? [:]
            for (key, value) in changes { studio[key] = value }
            object["studio"] = studio
        }
        try payload.data.write(to: bundle.appendingPathComponent(payload.path), options: .atomic)
        let bytes = try JSONSerialization.data(withJSONObject: object,
                                               options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        try bytes.write(to: manifestURL, options: .atomic)
    }
}
