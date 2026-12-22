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
    /// same manifest format and nothing else. `owns` names the paths an export writes; anything else in
    /// the old folder, such as the sidecar files a game engine adds, moves to the new one.
    static func write(to destination: URL, replacing: Bool = false, owns: (String) -> Bool,
                      body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let target = replacing ? destination.resolvingSymlinksInPath() : destination
        var earlier: String?
        if fm.fileExists(atPath:target.path) {
            guard replacing else {
                throw StudioError("Choose a new folder for this export. The destination already exists.")
            }
            earlier = format(target)
            guard earlier != nil else { throw unrelated(target) }
        }
        let folder = target.deletingLastPathComponent().appendingPathComponent(".export-" + UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:folder) }
        try body(folder)
        guard let earlier else { return try fm.moveItem(at:folder,to:target) }
        guard format(folder) == earlier else { throw unrelated(target) }
        for path in try fm.subpathsOfDirectory(atPath:target.path) where !owns(path) {
            let old = target.appendingPathComponent(path), new = folder.appendingPathComponent(path)
            let isFolder = try old.resourceValues(forKeys:[.isDirectoryKey]).isDirectory == true
            guard !isFolder, old.lastPathComponent != ".DS_Store", !fm.fileExists(atPath:new.path) else { continue }
            try fm.createDirectory(at:new.deletingLastPathComponent(),withIntermediateDirectories:true)
            try fm.copyItem(at:old,to:new)
        }
        _ = try fm.replaceItemAt(target,withItemAt:folder,options:.usingNewMetadataOnly)
    }

    private static func unrelated(_ target: URL) -> StudioError {
        StudioError("\(target.lastPathComponent) is not an earlier export of this kind, so it was kept. Choose another name.")
    }

    private static func format(_ folder: URL) -> String? {
        guard let data = try? Data(contentsOf:folder.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return nil }
        return manifest["format"] as? String
    }
}
