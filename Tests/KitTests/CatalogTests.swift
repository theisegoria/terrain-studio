import Foundation
import Testing
@testable import StudioKit

private struct Catalog: Decodable {
    struct Entry: Decodable {
        struct Localization: Decodable {
            struct Unit: Decodable { var value: String }
            var stringUnit: Unit?
        }
        var localizations: [String: Localization]?
        var japanese: String? { localizations?["ja"]?.stringUnit?.value }
    }
    var strings: [String: Entry]

    static func read() throws -> Catalog {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Catalog.self,from:Data(contentsOf:root.appendingPathComponent("App/Localizable.xcstrings")))
    }
}

/// script/check_strings.sh covers every literal. These names reach the interface through variables.
@Test func namesShownByTheEditorAreTranslated() throws {
    let catalog = try Catalog.read()
    let names = Engine.controls.map(\.title) + Landform.allCases.map(\.title) + BrushKind.allCases.map(\.rawValue)
    for name in names {
        #expect(catalog.strings[name]?.japanese?.isEmpty == false,"\(name) has no Japanese")
    }
}

/// A missing or changed placeholder would print the wrong value, or crash.
@Test func translationsKeepEveryPlaceholder() throws {
    let pattern = /%(?:(\d+)\$)?(@|(?:\.\d+)?(?:lld|llu|ld|lu|lf|d|u|f))|%%/
    func placeholders(_ text: String) -> [String] {
        var next = 0
        return text.matches(of:pattern).compactMap { match -> String? in
            guard let type = match.output.2 else { return nil }
            next += 1
            return "\(match.output.1.map(String.init) ?? String(next))\(type)"
        }.sorted()
    }
    for (key,entry) in try Catalog.read().strings {
        guard let japanese = entry.japanese else { continue }
        #expect(placeholders(key) == placeholders(japanese),"\(key)")
    }
}

@Test func errorsKeepNumbersPlain() {
    #expect(StudioError("Row \(12345) of \(UInt64(9876543)).").message == "Row 12345 of 9876543.")
}

/// Markdown leaves bold marks as they are when a mark sits between punctuation and a Japanese letter.
@Test func guidesHaveNoMarkdownLeftOver() throws {
    let app = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("App/Guide")
    for language in ["en","ja"] {
        let guide = try String(contentsOf:app.appendingPathComponent("\(language).lproj/Guide.md"),encoding:.utf8)
        for line in guide.split(separator:"\n") where !line.hasPrefix("<!--") {
            let shown = String(try AttributedString(markdown:String(line)).characters)
            #expect(!shown.contains("*") && !shown.contains("`") && !shown.contains("]("),"\(shown)")
        }
    }
}
