import SwiftUI
import AppKit
import StudioKit

/// A sample project inside the app. Each studio lists its own in Examples.swift.
struct StudioExample: Identifiable {
    let file: String
    let title: LocalizedStringKey
    var id: String { file }

    func contents() throws -> StudioDocumentSnapshot {
        guard let url = Bundle.main.url(forResource:file,withExtension:Studio.projectExtension) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try StudioDocumentSnapshot(data:Data(contentsOf:url))
    }
}

extension KeyboardShortcut {
    /// Shared by export buttons that are never on screen together. Shortcuts typed in place must be unique.
    static let studioExport = KeyboardShortcut("e",modifiers:[.shift,.command])
}

/// Stands in for SwiftUI's InspectorCommands, whose Japanese menu title keeps the English word Show.
struct InspectorCommand: Commands {
    @FocusedBinding(\.inspector) private var shown: Bool?

    var body: some Commands {
        CommandGroup(before:.sidebar) {
            Button(shown == true ? "Hide Inspector" : "Show Inspector") { shown?.toggle() }
                .keyboardShortcut("i",modifiers:[.control,.command])
                .disabled(shown == nil)
        }
    }
}

extension FocusedValues {
    /// Whether the front document's inspector is open.
    @Entry var inspector: Binding<Bool>?
}

struct StudioCommands: Commands {
    @Environment(\.newDocument) private var makeDocument
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL

    var body: some Commands {
        CommandGroup(after:.newItem) {
            Button("Open Demo") { makeDocument(StudioDocument()) }
                .keyboardShortcut("n",modifiers:[.shift,.command])
            Menu("Open Example") {
                ForEach(StudioExample.all) { example in
                    Button(example.title) { open(example) }
                }
            }
        }
        CommandGroup(after:.appInfo) {
            Button("Acknowledgements") { openWindow(id:StudioArticle.credits) }
        }
        CommandGroup(replacing:.help) {
            Button("\(Studio.name) Help") { openWindow(id:StudioArticle.guide) }
                .keyboardShortcut("?",modifiers:.command)
            Button("Check for Updates…") { if let page = URL(string:Studio.releases) { openURL(page) } }
        }
    }

    /// Opens a copy without a file of its own, so the sample inside the app can't be changed.
    private func open(_ example: StudioExample) {
        do {
            let contents = try example.contents()
            makeDocument(StudioDocument(example:contents))
        } catch { NSAlert(error:error).runModal() }
    }
}

/// Shows text files from inside the app: the offline guide in the app's language, or the licenses and credits.
struct StudioArticle: View {
    static let guide = "guide", credits = "acknowledgements"

    private enum Block {
        case title(AttributedString), heading(AttributedString), item(AttributedString), text(AttributedString)
        case license(String)
    }
    private let blocks: [Block]

    init(_ window: String) {
        blocks = window == Self.guide ? Self.read(Self.file("Guide.md"))
            : Self.read(Self.file("NOTICE")) + Self.read(Self.file("THIRD_PARTY_NOTICES.md")) + [.license(Self.file("LICENSE"))]
    }

    private static func file(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource:name,withExtension:nil),
              let words = try? String(contentsOf:url,encoding:.utf8) else { return "" }
        return words
    }

    private static func read(_ source: String) -> [Block] {
        source.split(separator:"\n").compactMap { line in
            func rich(_ dropped: Int) -> AttributedString {
                let words = String(line.dropFirst(dropped))
                guard var text = try? AttributedString(markdown:words) else { return AttributedString(words) }
                // A path in the repository leads nowhere from inside the app.
                for run in text.runs where run.link != nil && run.link?.scheme == nil { text[run.range].link = nil }
                return text
            }
            if line.hasPrefix("<!--") { return nil }
            if line.hasPrefix("## ") { return .heading(rich(3)) }
            if line.hasPrefix("# ") { return .title(rich(2)) }
            if line.hasPrefix("- ") { return .item(rich(2)) }
            return .text(rich(0))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:10) {
                ForEach(Array(blocks.enumerated()),id:\.offset) { _,block in
                    switch block {
                    case .title(let words): Text(words).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    case .heading(let words):
                        Text(words).font(.title3.bold()).padding(.top,12).accessibilityAddTraits(.isHeader)
                    case .item(let words):
                        HStack(alignment:.firstTextBaseline,spacing:8) {
                            Text(verbatim:"•").accessibilityHidden(true)
                            Text(words)
                        }
                    case .text(let words): Text(words)
                    case .license(let words): Text(verbatim:words).font(.caption.monospaced()).padding(.top,12)
                    }
                }
            }
            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            .frame(maxWidth:560,alignment:.leading).padding(28).frame(maxWidth:.infinity)
        }
        .frame(minWidth:460,idealWidth:620,minHeight:360,idealHeight:640)
    }
}
