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
    private let importer = CaptureImport.shared

    var body: some Commands {
        CommandGroup(after: .importExport) {
            Button("Import Capture…") { start() }.disabled(importer.running)
            Button("Import Received Capture…") { start(in: PhoneInbox.inbox) }.disabled(importer.running)
            Button("Pair iPhone…") { openWindow(id: "pair-iphone") }
        }
    }

    private func start(in folder: URL? = nil) {
        if importer.choose(in: folder) { openWindow(id: CaptureImport.window) }
    }
}

/// One import at a time. The files are checked and copied away from the main thread.
@MainActor @Observable final class CaptureImport {
    static let shared = CaptureImport()
    static let window = "import-capture"
    private(set) var name = ""
    private(set) var fraction = 0.0
    private(set) var running = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func cancel() { task?.cancel() }

    /// Asks for the capture and the new project, then starts. False when nothing was chosen.
    func choose(in folder: URL?) -> Bool {
        guard !running else { return false }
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
        guard open.runModal() == .OK, let capture = open.url else { return false }

        let save = NSSavePanel()
        save.title = String(localized: "Save the New Project")
        save.message = String(localized: "The capture is copied into a captures folder beside the project.")
        save.nameFieldStringValue = capture.deletingPathExtension().lastPathComponent
        save.allowedContentTypes = [UTType(exportedAs: Studio.identifier + ".project", conformingTo: .json)]
        guard save.runModal() == .OK, let project = save.url else { return false }
        begin(capture, project)
        return true
    }

    private func begin(_ capture: URL, _ project: URL) {
        name = capture.deletingPathExtension().lastPathComponent
        fraction = 0
        running = true
        task = Task {
            defer { running = false }
            do {
                try await Self.work(capture, project) { value in
                    Task { @MainActor in Self.shared.fraction = value }
                }
                NSDocumentController.shared.openDocument(withContentsOf: project, display: true) { _, _, error in
                    if let error { NSAlert(error: error).runModal() }
                }
            } catch is CancellationError {
                // Nothing was left behind, so there is nothing to say.
            } catch { NSAlert(error: error).runModal() }
        }
    }

    @concurrent private static func work(_ capture: URL, _ project: URL,
                                         report: @escaping @Sendable (Double) -> Void) async throws {
        var shown = 0.0
        try Engine.importScan(capture, to: project) { value in
            try Task.checkCancellation()
            if value - shown >= 0.01 { shown = value; report(value) }
        }
    }
}

struct CaptureImportWindow: View {
    @Environment(\.dismissWindow) private var dismissWindow
    private let importer = CaptureImport.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Importing \(importer.name)").font(.headline)
            ProgressView(value: importer.fraction)
            HStack {
                Text("Checking and copying the capture…").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { importer.cancel() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 380)
        .onChange(of: importer.running, initial: true) {
            if !importer.running { dismissWindow(id: CaptureImport.window) }
        }
        .onDisappear { importer.cancel() }
    }
}
