import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CompanionFormat
import StudioKit

/// File > Import Capture…: makes a new project from a Ground Scan field
/// capture and opens it. The capture is copied beside the project and listed
/// among its references, exactly as `terrain-studio import-scan` does.
struct CaptureCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .importExport) {
            Button("Import Capture…") { CaptureImport.run() }
            Button("Import Received Capture…") { CaptureImport.run(in: PhoneInbox.inbox) }
            Button("Pair iPhone…") { openWindow(id: "pair-iphone") }
        }
    }
}

@MainActor
enum CaptureImport {
    static func run(in folder: URL? = nil) {
        let open = NSOpenPanel()
        open.directoryURL = folder
        open.title = String(localized: "Import Capture")
        open.message = String(localized: "Choose a Ground Scan field capture.")
        open.prompt = String(localized: "Import")
        open.canChooseFiles = true
        open.canChooseDirectories = true
        open.allowsMultipleSelection = false
        open.treatsFilePackagesAsDirectories = false
        open.allowedContentTypes = [UTType(filenameExtension: GroundScan.fileExtension) ?? .folder, .folder]
        guard open.runModal() == .OK, let capture = open.url else { return }

        let save = NSSavePanel()
        save.title = String(localized: "Save the New Project")
        save.message = String(localized: "The capture is copied into a captures folder beside the project.")
        save.nameFieldStringValue = capture.deletingPathExtension().lastPathComponent
        save.allowedContentTypes = [UTType(exportedAs: Studio.identifier + ".project", conformingTo: .json)]
        guard save.runModal() == .OK, let project = save.url else { return }
        do {
            _ = try Engine.importScan(capture, to: project)
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        NSDocumentController.shared.openDocument(withContentsOf: project, display: true) { _, _, error in
            if let error { NSAlert(error: error).runModal() }
        }
    }
}
