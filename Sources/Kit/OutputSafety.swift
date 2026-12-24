import Foundation

/// Keeps commands and exports from destroying files the user did not offer up.
public enum OutputSafety {
    /// Flags whose value is a path that a command of any studio writes.
    private static let outputs: Set<String> = ["--out","--patch-out","--capsule-out","--save-session","--bench","--library"]

    private static func identity(_ path: String) -> [UInt64]? {
        var info = stat()
        guard stat(path,&info) == 0 else { return nil }
        return [UInt64(bitPattern:Int64(info.st_dev)),UInt64(info.st_ino)]
    }

    /// Refuses a command whose output is also one of its inputs. This compares the files, not the
    /// spelling, so links, relative paths and letter case make no difference.
    public static func check(_ arguments: [String]) throws {
        for i in arguments.indices.dropLast() where outputs.contains(arguments[i]) {
            guard let output = identity(arguments[i+1]) else { continue }
            for j in arguments.indices where j != i+1 && identity(arguments[j]) == output {
                throw StudioError("Choose another output. \(arguments[i+1]) is also an input of this command.")
            }
        }
    }

    /// Builds a folder beside its destination and puts it in place only when it is complete.
    ///
    /// `replacing` is for a save panel that has already asked. It accepts an earlier export with the
    /// same manifest format and nothing else. Only files declared by the old export can be replaced. Other files in
    /// the old folder, such as the sidecar files a game engine adds, moves to the new one.
    static func write(to destination: URL, replacing: Bool = false, owns: (String) -> Bool,
                      previousFiles: (Data) -> Set<String>?,
                      body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let target = replacing ? destination.resolvingSymlinksInPath() : destination
        var earlier: Snapshot?
        if fm.fileExists(atPath:target.path) {
            guard replacing else {
                throw StudioError("Choose a new folder for this export. The destination already exists.")
            }
            earlier = snapshot(target)
            guard earlier != nil else { throw unrelated(target) }
        }
        let folder = target.deletingLastPathComponent().appendingPathComponent(".export-" + UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:folder) }
        try body(folder)
        try Task.checkCancellation()
        guard let earlier else { return try fm.moveItem(at:folder,to:target) }
        guard snapshot(folder)?.format == earlier.format, snapshot(target) == earlier else { throw unrelated(target) }
        guard let declared = previousFiles(earlier.bytes) else { throw unrelated(target) }
        for path in try fm.subpathsOfDirectory(atPath:target.path) {
            try Task.checkCancellation()
            let old = target.appendingPathComponent(path), new = folder.appendingPathComponent(path)
            let type = try fm.attributesOfItem(atPath: old.path)[.type] as? FileAttributeType
            if type == .typeDirectory {
                var directory: ObjCBool = false
                if fm.fileExists(atPath: new.path, isDirectory: &directory), !directory.boolValue {
                    throw unrelated(target)
                }
                try fm.createDirectory(at: new, withIntermediateDirectories: true)
                continue
            }
            if type == .typeRegular && ((declared.contains(path) && owns(path)) || old.lastPathComponent == ".DS_Store") {
                continue
            }
            // A generated path can collide with an earlier sidecar (including
            // a differently cased name on APFS). Never silently drop that file.
            guard !fm.fileExists(atPath: new.path) else { throw unrelated(target) }
            try fm.createDirectory(at:new.deletingLastPathComponent(),withIntermediateDirectories:true)
            try fm.copyItem(at:old,to:new)
        }
        try Task.checkCancellation()
        guard snapshot(target) == earlier else { throw unrelated(target) }
        _ = try fm.replaceItemAt(target,withItemAt:folder,options:.usingNewMetadataOnly)
    }

    private static func unrelated(_ target: URL) -> StudioError {
        StudioError("\(target.lastPathComponent) is not an earlier export of this kind, so it was kept. Choose another name.")
    }

    private struct Snapshot: Equatable {
        let folderID: [UInt64]
        let format: String
        let bytes: Data
    }

    private static func snapshot(_ folder: URL) -> Snapshot? {
        let fm = FileManager.default
        let file = folder.appendingPathComponent("manifest.json")
        guard let id = identity(folder.path),
              (try? fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType) == .typeDirectory,
              (try? fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular,
              let data = try? Data(contentsOf: file),
              let manifest = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let format = manifest["format"] as? String else { return nil }
        return Snapshot(folderID: id, format: format, bytes: data)
    }
}
