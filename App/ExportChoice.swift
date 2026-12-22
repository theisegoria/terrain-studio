import StudioKit
import SwiftUI

/// What the Export button writes. The save panel edits it and the editor keeps it for the next export.
@MainActor @Observable final class ExportChoice {
    enum Kind { case folder, maps }
    var kind = Kind.folder

    func configure(_ panel: NSSavePanel, for project: Project) {
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = filename(project.name)
        let view = NSHostingView(rootView:ExportOptions(choice:self,project:project) { [weak self,weak panel] in
            guard let self, let panel else { return }
            panel.nameFieldStringValue = self.filename(self.stem(panel.nameFieldStringValue))
        })
        view.frame.size = view.fittingSize
        panel.accessoryView = view
    }

    private static let mapsSuffix = " Maps"

    private func filename(_ stem: String) -> String {
        kind == .folder ? stem + "." + Engine.outputExtension : stem + Self.mapsSuffix
    }

    /// Keeps a name the user typed when the format changes.
    private func stem(_ name: String) -> String {
        for suffix in ["." + Engine.outputExtension,Self.mapsSuffix] where name.hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return name
    }
}

private struct ExportOptions: View {
    @Bindable var choice: ExportChoice
    let project: Project
    let changed: () -> Void

    private var left: Bool {
        project.volume?.active.isEmpty == false || !project.activeScatter.isEmpty || project["waterEnabled"] == 1
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Picker("Format",selection:$choice.kind) {
                Text("Terrain folder").tag(ExportChoice.Kind.folder)
                Text("Heightmap and weight maps").tag(ExportChoice.Kind.maps)
            }
            .pickerStyle(.radioGroup)
            .fixedSize()
            .onChange(of:choice.kind) { changed() }
            Group {
                if choice.kind == .folder {
                    Text("Heights, ground layers, rivers and a mesh, with any caves, scatter and water.")
                } else if left {
                    Text("A 16-bit PNG and raw heightmap, 8-bit weight maps and their scale. Caves, scatter and water are left out.")
                } else {
                    Text("A 16-bit PNG and raw heightmap, 8-bit weight maps and their scale.")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .frame(width:420,height:34,alignment:.topLeading)
        }
        .padding(16)
    }
}
