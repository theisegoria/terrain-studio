import StudioKit
import SwiftUI

/// What the Export button writes. The save panel edits it and the editor keeps it for the next export.
@MainActor @Observable final class ExportChoice {
    enum Kind { case folder, maps }
    var kind = Kind.folder
    var mesh = TerrainMesh()

    func configure(_ panel: NSSavePanel, for project: Project) {
        // Caves set their own density, and a smaller map has fewer samples to offer.
        if project.volume?.active.isEmpty == false || mesh.side > project.samplesPerSide { mesh.side = 65 }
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
            HStack(spacing:20) {
                if project.volume?.active.isEmpty != false {
                    Picker("Mesh",selection:$choice.mesh.side) {
                        ForEach(TerrainMesh.sides.filter { $0 <= project.samplesPerSide },id:\.self) { side in
                            Text("\(side) × \(side)").tag(side)
                        }
                    }
                    .fixedSize()
                }
                Toggle("Also write scene.glb",isOn:$choice.mesh.binary)
            }
            .disabled(choice.kind == .maps)
            Group {
                if choice.kind == .folder && project.volume?.active.isEmpty == false {
                    Text("Heights, ground layers, rivers and a mesh. The cell size of the caves sets the mesh density.")
                } else if choice.kind == .folder {
                    Text("Heights, ground layers, rivers and a mesh, with any caves, scatter and water.")
                } else if left {
                    Text("A 16-bit PNG and raw heightmap, 8-bit weight maps and their scale. Caves, scatter and water are left out.")
                } else {
                    Text("A 16-bit PNG and raw heightmap, 8-bit weight maps and their scale.")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .frame(width:420,height:34,alignment:.topLeading)
            if project.gridReference != nil {
                Label("The manifest includes this map’s location.", systemImage: "location")
                    .font(.callout)
            }
        }
        .padding(16)
    }
}
