import SwiftUI
import UniformTypeIdentifiers
import StudioKit

@main struct StudioApp: App {
    var body: some Scene {
        DocumentGroup { (document: StudioDocument) in
            Editor(document: document)
                .studioHistory(document)
                .frame(minWidth: 960, minHeight: 620)
        } makeDocument: { configuration, _ in StudioDocument(configuration: configuration) }
        .defaultSize(width: 1000, height: 640)
        .commands { InspectorCommands(); StudioCommands(); CaptureCommands() }
        Window("Pair iPhone", id: "pair-iphone") { PairPhoneWindow() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
        Window("Import Capture", id: CaptureImport.window) { CaptureImportWindow() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .commandsRemoved()
        Window("\(Studio.name) Help", id: StudioArticle.guide) { StudioArticle(StudioArticle.guide) }
            .windowResizability(.contentMinSize)
            .defaultSize(width: 620, height: 640)
            .restorationBehavior(.disabled)
            .commandsRemoved()
        Window("Acknowledgements", id: StudioArticle.credits) { StudioArticle(StudioArticle.credits) }
            .windowResizability(.contentMinSize)
            .defaultSize(width: 620, height: 640)
            .restorationBehavior(.disabled)
            .commandsRemoved()
        Settings {
            Form {
                Toggle("Show viewport metrics", isOn: $showMetrics)
                Toggle("Show interaction hints", isOn: $hints)
            }.padding(24).frame(width: 330)
        }
    }
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true
}

extension Color {
    static let studio = Color(red: Double(Studio.accent >> 16) / 255, green: Double(Studio.accent >> 8 & 255) / 255, blue: Double(Studio.accent & 255) / 255)
}
