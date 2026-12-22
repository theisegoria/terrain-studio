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

struct StudioCommands: Commands {
    @Environment(\.newDocument) private var makeDocument
    @Environment(\.openWindow) private var openWindow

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
        CommandGroup(replacing:.help) {
            Button("\(Studio.name) Help") { openWindow(id:StudioGuide.window) }
                .keyboardShortcut("?",modifiers:.command)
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

/// The short offline guide, Guide.md, in the language the app is using.
struct StudioGuide: View {
    static let window = "guide"

    private enum Block {
        case title(AttributedString), heading(AttributedString), item(AttributedString), text(AttributedString)
    }
    private static let blocks: [Block] = {
        guard let url = Bundle.main.url(forResource:"Guide",withExtension:"md"),
              let source = try? String(contentsOf:url,encoding:.utf8) else { return [] }
        return source.split(separator:"\n").compactMap { line in
            func rich(_ dropped: Int) -> AttributedString {
                let words = String(line.dropFirst(dropped))
                return (try? AttributedString(markdown:words)) ?? AttributedString(words)
            }
            if line.hasPrefix("<!--") { return nil }
            if line.hasPrefix("## ") { return .heading(rich(3)) }
            if line.hasPrefix("# ") { return .title(rich(2)) }
            if line.hasPrefix("- ") { return .item(rich(2)) }
            return .text(rich(0))
        }
    }()

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:10) {
                ForEach(Array(Self.blocks.enumerated()),id:\.offset) { _,block in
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
                    }
                }
            }
            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            .frame(maxWidth:560,alignment:.leading).padding(28).frame(maxWidth:.infinity)
        }
        .frame(minWidth:460,idealWidth:620,minHeight:360,idealHeight:640)
    }
}
