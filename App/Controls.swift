import SwiftUI
import StudioKit

enum TerrainSection: String, CaseIterable, Hashable {
    case base = "fBm base", ridge = "Ridged noise", strokes = "Brush strokes", plateau = "Plateau, protected"
    case thermal = "Thermal erosion", hydraulic = "Hydraulic erosion", fluvial = "Fluvial erosion", water = "Hydrology solve"
    case scatter = "Plants and rocks"
    case volume = "Caves and overhangs"
    case traversal = "Traversal"
    var keys: [String] {
        switch self {
        case .base: ["seed","relief","power"]
        case .ridge: ["ridges","seed"]
        case .strokes,.scatter,.volume,.traversal: []
        case .plateau: ["plateau"]
        case .thermal: ["thermalEnabled","talus","iterations"]
        case .hydraulic: ["hydraulicEnabled","pickup","transport","deposition","iterations"]
        case .fluvial: ["flowEnabled","rain","iterations"]
        case .water: ["catchment","power","waterEnabled"]
        }
    }
    var icon: String {
        switch self {
        case .base,.ridge:"mountain.2"
        case .strokes:"paintbrush.pointed"
        case .scatter:"leaf"
        case .volume:"cube.transparent"
        case .traversal:"figure.walk"
        case .plateau:"square.3.layers.3d"
        case .thermal:"waveform"
        case .hydraulic,.fluvial,.water:"drop"
        }
    }
}

struct TerrainLayers: View {
    let document: StudioDocument
    @Binding var selected: TerrainSection?
    @Binding var brush: BrushKind
    @Binding var painting: Bool
    @Environment(\.undoManager) private var undo
    @State private var active: UUID?
    private var layers: [BrushLayer] { document.project.brushes ?? [] }
    private func change(_ title: String, _ action:(inout [BrushLayer]) -> Void) {
        var next = document.project, result = layers
        action(&result)
        next.brushes = result.isEmpty ? nil : result
        document.change(next,undo:undo,name:NSLocalizedString(title,comment:"Layer undo action"))
    }
    private func move(_ delta:Int) {
        guard let i = layers.firstIndex(where: { $0.id == active }), layers.indices.contains(i+delta) else { return }
        change("Move layer") { $0.swapAt(i,i+delta) }
    }
    var body: some View {
        VStack(spacing:0) {
            List(selection:$selected) {
                Section("Layer stack") {
                    ForEach(TerrainSection.allCases.filter { $0 != .traversal },id:\.self) { layer in
                        Label(LocalizedStringKey(layer.rawValue),systemImage:layer.icon).tag(layer)
                    }
                }
                Section("Analysis") {
                    Label("Traversal",systemImage:TerrainSection.traversal.icon).tag(TerrainSection.traversal)
                }
                if !layers.isEmpty {
                    Section("Strokes") {
                        ForEach(layers) { layer in
                            HStack {
                                Toggle("Enabled",isOn:Binding(get:{layer.enabled},set:{ enabled in
                                    change("Toggle layer") { list in
                                        if let i = list.firstIndex(where:{$0.id == layer.id}) { list[i].enabled = enabled }
                                    }
                                })).toggleStyle(.checkbox).labelsHidden().accessibilityLabel(Text(LocalizedStringKey(layer.kind.rawValue)))
                                Button(LocalizedStringKey(layer.kind.rawValue)) { active = layer.id; selected = .strokes }
                                    .buttonStyle(.plain).fontWeight(active == layer.id ? .bold : .regular)
                                Spacer()
                                Button("Remove",systemImage:"trash") { change("Remove stroke"){ $0.removeAll { $0.id == layer.id } } }
                                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                        }.onMove { indices,to in change("Move layer") { $0.move(fromOffsets:indices,toOffset:to) } }
                    }
                }
            }.listStyle(.sidebar)
            .onDeleteCommand {
                if let active { change("Remove stroke") { $0.removeAll { $0.id == active } } }
            }
            Divider()
            HStack {
                Menu("Add brush",systemImage:"plus") {
                    ForEach(BrushKind.allCases,id:\.self) { kind in
                        Button(LocalizedStringKey(kind.rawValue)) { brush = kind; selected = .strokes; painting = true }
                    }
                }.menuStyle(.borderlessButton).fixedSize()
                Spacer()
                Button("Move earlier",systemImage:"chevron.up") { move(-1) }
                    .keyboardShortcut(.upArrow,modifiers:[.option,.command])
                Button("Move later",systemImage:"chevron.down") { move(1) }
                    .keyboardShortcut(.downArrow,modifiers:[.option,.command])
            }.labelStyle(.iconOnly).buttonStyle(.borderless).padding(12)
        }
    }
}

struct OverlayOptions: Equatable {
    var flow = true, wet = false, strata = false, protection = true
    var relief = false, inspectDepth = false
}

struct PlacementSummary: Equatable {
    let regenerated, reconciled, total: Int

    init?(_ cache: ScatterPreviewCache) {
        guard cache.tileCount > 0 else { return nil }
        regenerated = cache.regenerated.count
        reconciled = cache.reconciled.count
        total = cache.tileCount
    }
}

struct Controls: View {
    let document: StudioDocument
    let selected: TerrainSection
    @Binding var painting: Bool
    @Binding var brush: BrushKind
    @Binding var radius: Double
    @Binding var strength: Double
    @Binding var overlays: OverlayOptions
    @Binding var learned: Bool
    @Binding var numeric: Bool
    var placement: PlacementSummary? = nil
    @State private var waterSheet = false
    @State private var compareScan = false
    @Environment(\.undoManager) private var undo
    private func header(_ title: String) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text(LocalizedStringKey(title)).font(.caption.bold()).textCase(.uppercase).foregroundStyle(.secondary)
            Divider()
        }
    }
    private func parameters(_ keys:[String]) -> some View {
        ForEach(keys,id:\.self) { key in
            if let control = (Engine.controls + Engine.layerControls).first(where:{$0.key == key}) {
                ParameterRow(control:control,document:document)
                    .disabled(document.project.usesCentimetres && ["power","relief","ridges","seed"].contains(key))
                    .tint(key == "bedrockHardness" ? Theme.color(0x7C746A) : key == "soilHardness" ? Theme.color(0x9B7B52) : key == "sandHardness" ? Theme.color(0xD2BD8C) : Theme.accent)
            }
        }
    }
    var body: some View {
        ScrollView {
            if selected == .volume {
                VolumeControls(document:document)
                    .padding(Theme.Spacing.inspector).controlSize(.small)
            } else {
            VStack(alignment:.leading,spacing:12) {
                header(selected.rawValue)
                if selected == .base && document.project.input == nil {
                    Picker("Landform", selection:Binding(get:{ document.project.sourceLandform },set:{ shape in
                        var next = document.project
                        if Landform.allCases.contains(where:{ $0.title == next.name }) { next.name = shape.title }
                        next.sourceLandform = shape
                        document.change(next,undo:undo,name:String(localized:"Change landform"))
                    })) {
                        ForEach(Landform.allCases,id:\.self) { shape in
                            Text(LocalizedStringKey(shape.title)).tag(shape)
                        }
                    }
                    parameters(["featureScale","warp"])
                }
                if document.project.usesCentimetres && selected == .base {
                    GridOriginControls(document:document)
                } else {
                    parameters(selected.keys)
                }
                if selected == .base || selected == .water {
                    Button("Compare Ground Scan…", systemImage: "square.split.2x1") { compareScan = true }
                        .sheet(isPresented: $compareScan) { ScanComparisonSheet(document: document) }
                }
                if selected == .water {
                    Button("Dig and flow…",systemImage:"drop") { waterSheet = true }
                        .sheet(isPresented:$waterSheet) { WaterSheet(project:document.project) }
                }
                if selected == .scatter || selected == .strokes, let placement {
                    VStack(alignment:.leading,spacing:4) {
                        Text("Scatter tiles").font(.caption.bold())
                        LabeledContent("Resampled", value:"\(placement.regenerated) / \(placement.total)")
                        LabeledContent("Spacing checked", value:"\(placement.reconciled) / \(placement.total)")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("The editor resamples tiles where placement inputs changed. It also checks spacing in nearby tiles.")
                }
                if selected == .scatter { ScatterControls(document:document) }
                if selected == .water && document.project["waterEnabled"] == 1 {
                    parameters(["waterTicks", "waterRain"])
                    Text("Each tick advances 50 ms. Export includes the resulting water depth.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if selected == .strokes || painting {
                    Picker("Tool",selection:$brush) {
                        ForEach(BrushKind.allCases,id:\.self) { kind in Text(LocalizedStringKey(kind.rawValue)).tag(kind) }
                    }
                    LabeledContent("Radius",value:radius,format:.percent.precision(.fractionLength(1)))
                    Slider(value:$radius,in:0.01...0.2) { Text("Radius") }.labelsHidden()
                    if brush != .protect {
                        LabeledContent("Strength",value:strength,format:.percent)
                        Slider(value:$strength,in:0.05...1) { Text("Strength") }.labelsHidden()
                    }
                    Text(LocalizedStringKey(brush.hint)).font(.caption).foregroundStyle(.secondary)
                    Button("Apply at coordinates…") { numeric = true }
                }
                if [.thermal,.hydraulic,.fluvial].contains(selected) {
                    header("Strata hardness")
                    parameters(["bedrockHardness","soilHardness","sandHardness"])
                }
                header("Overlays")
                Toggle("Shaded relief",isOn:$overlays.relief)
                    .keyboardShortcut("r",modifiers:[.command,.shift])
                    .help("Shade the 3D terrain using slope, height, moisture and water depth. Wetness and Strata take precedence.")
                if overlays.relief && (overlays.wet || overlays.strata) {
                    Text("Shaded relief resumes when Wetness and Strata are off.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if overlays.relief && !painting {
                    Toggle("Inspect water depth",isOn:$overlays.inspectDepth)
                        .keyboardShortcut("d",modifiers:[.command,.shift])
                        .help("Compare the estimated depth under the pointer with the nearest visible grid sample.")
                    if overlays.inspectDepth {
                        Text("Move over the terrain or orbit to inspect the centre. Depths use the visible grid.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle("Flow",isOn:$overlays.flow)
                Toggle("Wetness",isOn:$overlays.wet)
                Toggle("Strata",isOn:$overlays.strata)
                Toggle("Protected regions",isOn:$overlays.protection)
                header("Simulation")
                Toggle("U-Net preview",isOn:$learned)
                    .disabled(!Engine.supportsNeuralPreview(document.project))
                if !document.project.activeScatter.isEmpty {
                    Text("Scatter uses the solver preview.").font(.caption).foregroundStyle(.secondary)
                } else if document.project["waterEnabled"] == 1 {
                    Text("Transient water uses the solver preview.").font(.caption).foregroundStyle(.secondary)
                } else if document.project.sourceLandform != .valley || document.project["featureScale"] != 1 || document.project["warp"] != 0 {
                    Text("Custom landforms use the erosion solver.").font(.caption).foregroundStyle(.secondary)
                } else if learned && !Engine.supportsNeuralPreview(document.project) {
                    Text("Custom erosion controls use the solver preview.").font(.caption).foregroundStyle(.secondary)
                }
                if !selected.keys.contains("power") { parameters(["power"]) }
                Button("Reset controls") {
                    var next = document.project
                    next.values = Project().values
                    if next.input == nil && Landform.allCases.contains(where:{ $0.title == next.name }) {
                        next.name = Studio.sample
                    }
                    next.landform = nil
                    if next.usesCentimetres || next.volume != nil { next["power"] = document.project["power"] }
                    if next.usesCentimetres { next["iterations"] = 0 }
                    document.change(next,undo:undo,name:"Reset controls")
                }
                if document.project.input != nil {
                    Button("Use sample") { document.change(Project(),undo:undo,name:"Use sample") }
                }
            }.padding(Theme.Spacing.inspector).toggleStyle(.switch).controlSize(.small)
            }
        }
    }
}
private struct ParameterRow: View {
    let control: Control
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var draft: Double?
    private var value: Double { draft ?? document.project[control.key] }
    private func update(_ newValue: Double) {
        var next = document.project
        next[control.key] = newValue
        document.change(next, undo: undo, name: NSLocalizedString(control.title,comment:"Control undo action"))
    }
    var body: some View {
        if control.step == 1 && control.range == 0...1 {
            Toggle(LocalizedStringKey(control.title), isOn: Binding(get: { value > 0.5 }, set: { update($0 ? 1 : 0) }))
        } else {
            VStack(spacing: 5) {
                HStack {
                    Text(LocalizedStringKey(control.title)).font(.callout)
                    Spacer()
                    Text(value, format: .number.precision(.fractionLength(0...3))).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { value }, set: { newValue in
                    // Quantize the value without asking SwiftUI to lay out thousands of tick labels.
                    let start = control.range.lowerBound
                    let ticks = ((newValue - start) / control.step).rounded()
                    let next = min(control.range.upperBound, max(start, start + ticks * control.step))
                    if draft == nil { update(next) } else { draft = next }
                }), in: control.range) {
                    Text(LocalizedStringKey(control.title))
                } onEditingChanged: { editing in
                    if editing { draft = value }
                    else if let current = draft { draft = nil; update(current) }
                }.labelsHidden().controlSize(.small)
            }
        }
    }
}

private extension BrushKind {
    var hint: String {
        switch self {
        case .raise: "Lift the surface along a stroke."
        case .lower: "Cut a channel along a stroke."
        case .smooth: "Blend neighbouring elevations."
        case .flatten: "Use the starting elevation throughout the stroke."
        case .ramp: "Grade the path from its starting height to its end height."
        case .protect: "Lock terrain against later strokes and erosion. Protected areas appear gold."
        }
    }
}
