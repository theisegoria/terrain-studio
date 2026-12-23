import Foundation
import Testing
@testable import StudioKit

/// Reads the app's source, because menus and toolbars only exist while it runs.
private enum Shortcuts {
    /// Shortcuts macOS or the standard menus already use.
    static let taken: Set<String> = [
        "⌥⌘d", "⌥⌘m", "⌥⌘h", "⌥⌘w", "⌥⌘.escape", "⌥⌘.space", "⌃⌘d", "⌃⌘f", "⌃⌘q", "⌃⌘s", "⌃⌘.space",
        "⇧⌘s", "⇧⌘z", "⇧⌘p", "⇧⌘q", "⇧⌘3", "⇧⌘4", "⇧⌘5",
        "⌘n", "⌘o", "⌘s", "⌘w", "⌘q", "⌘h", "⌘m", "⌘p", "⌘z", "⌘x", "⌘c", "⌘v", "⌘a", "⌘,", "⌘.space", "⌘.tab"
    ]

    static func normal(_ key: Substring, _ modifiers: Substring?) -> String {
        let words = modifiers.map(String.init) ?? ".command"
        let signs = [("control", "⌃"), ("option", "⌥"), ("shift", "⇧"), ("command", "⌘")]
        return signs.filter { words.contains("." + $0.0) }.map(\.1).joined()
            + key.replacingOccurrences(of: "\"", with: "").lowercased()
    }

    static func read(_ source: String) -> [String] {
        // A named shortcut, such as .studioExport, is counted once, where it is declared.
        let pattern = /[kK]eyboardShortcut\(\s*("[^"]+"|\.[a-zA-Z]+)\s*(?:,\s*modifiers:\s*(\[[^\]]*\]|\.[a-z]+))?\s*\)/
        return source.matches(of: pattern).compactMap { match in
            if match.1.hasPrefix("."), match.2 == nil { return nil }
            return normal(match.1, match.2)
        }
    }
}

@Test func shortcutsAreUniqueAndLeaveSystemOnesAlone() throws {
    let app = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")
    let files = try FileManager.default.contentsOfDirectory(at: app, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "swift" }
    let sources = try files.map { try String(contentsOf: $0, encoding: .utf8) }
    let found = sources.flatMap(Shortcuts.read)
    #expect(found.contains("⇧⌘n") && found.contains("⌘?"))
    let repeated = Dictionary(grouping: found) { $0 }.filter { $0.value.count > 1 }.keys.sorted()
    #expect(repeated.isEmpty, "Used twice: \(repeated)")
    // The app's own inspector command has the standard shortcut in place of SwiftUI's, so only one of them may be there.
    #expect(found.filter { $0 == "⌃⌘i" }.count == 1)
    #expect(!sources.contains { $0.contains("InspectorCommands()") })
    let clashes = Set(found).intersection(Shortcuts.taken).sorted()
    #expect(clashes.isEmpty, "Already used by macOS: \(clashes)")
}

@Test func shortcutReaderSeesEverySpelling() {
    #expect(Shortcuts.read(#".keyboardShortcut("d", modifiers: [.option,.command])"#) == ["⌥⌘d"])
    #expect(Shortcuts.read(#".keyboardShortcut("D",modifiers:[.command, .option])"#) == ["⌥⌘d"])
    #expect(Shortcuts.read(#".keyboardShortcut("k")"#) == ["⌘k"])
    #expect(Shortcuts.read(".keyboardShortcut(.space,modifiers:[])") == [".space"])
    #expect(Shortcuts.read(".keyboardShortcut(.cancelAction)").isEmpty)
    #expect(Shortcuts.read(#"KeyboardShortcut("e",modifiers:[.shift,.command])"#) == ["⇧⌘e"])
}
