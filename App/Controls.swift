import SwiftUI
import StudioKit

struct Controls: View {
    let document: StudioDocument
    @Binding var painting: Bool
    @Binding var brush: BrushKind
    @Binding var radius: Double
    @Binding var strength: Double
    @Environment(\.undoManager) private var undo
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if painting {
                        Text("Brush").font(.headline)
                        Picker("Tool", selection: $brush) {
                            ForEach(BrushKind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                        }
                        LabeledContent("Radius", value: radius, format: .percent.precision(.fractionLength(1)))
                        Slider(value: $radius, in: 0.01...0.2, step: 0.005) { Text("Radius") }.labelsHidden()
                        if brush != .protect {
                            LabeledContent("Strength", value: strength, format: .percent)
                            Slider(value: $strength, in: 0.05...1, step: 0.05) { Text("Strength") }.labelsHidden()
                        }
                        Text(brush.hint).font(.caption).foregroundStyle(.secondary)
                    }
                    if painting || !(document.project.brushes ?? []).isEmpty {
                        StrokeList(document: document)
                        Divider()
                    }
                    Text(Workspace.section).font(.headline)
                    ForEach(Engine.controls) { control in
                        ParameterRow(control: control, document: document)
                    }
                    Divider()
                    Text("Export").font(.headline)
                    Text(Workspace.details).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Label("." + Engine.outputExtension, systemImage: "doc").font(.system(.caption, design: .monospaced))
                }.padding(18)
            }
            Divider()
            HStack {
                Button("Reset Controls") {
                    var updated = document.project
                    updated.values = Project().values
                    document.change(updated, undo: undo, name: "Reset Controls")
                }
                Spacer()
                if document.project.input != nil {
                    Button("Use Sample") { document.change(Project(), undo: undo, name: "Use Sample") }
                }
            }.controlSize(.small).padding(14)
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
        document.change(next, undo: undo, name: control.title)
    }
    var body: some View {
        if control.step == 1 && control.range == 0...1 {
            Toggle(control.title, isOn: Binding(get: { value > 0.5 }, set: { update($0 ? 1 : 0) }))
        } else {
            VStack(spacing: 5) {
                HStack {
                    Text(control.title).font(.callout)
                    Spacer()
                    Text(value, format: .number.precision(.fractionLength(0...3))).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { value }, set: { newValue in
                    if draft == nil { update(newValue) } else { draft = newValue }
                }), in: control.range, step: control.step) {
                    Text(control.title)
                } onEditingChanged: { editing in
                    if editing { draft = value }
                    else if let current = draft { draft = nil; update(current) }
                }.labelsHidden().controlSize(.small)
            }
        }
    }
}

struct Signals: View {
    let data: [[Float]]
    let labels: [String]
    @Binding var time: Double
    private let colors: [Color] = [.studio, .teal, .indigo, .orange, .pink, .green]
    var body: some View {
        let series = Array(data.enumerated())
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                ForEach(labels, id: \.self) { name in
                    let i = labels.firstIndex(of: name) ?? 0
                    Label { Text(name).lineLimit(1) } icon: {
                        Circle().fill(colors[i % colors.count]).frame(width: 7, height: 7)
                    }
                }
            }.font(.caption)
            GeometryReader { geometry in
                Canvas { context, size in
                    for i in 0...8 {
                        let x = CGFloat(i) * size.width / 8
                        context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(.secondary.opacity(0.16)))
                    }
                    for (index, values) in series where values.count > 1 {
                        let minY = min(0, data.compactMap { $0.min() }.min() ?? 0), maxY = max(0.001, data.compactMap { $0.max() }.max() ?? 1)
                        var line = Path()
                        for (i,v) in values.enumerated() {
                            let p = CGPoint(x: Double(i) * size.width / Double(values.count-1),
                                y: 2 + Double((maxY - v)/(maxY - minY)) * (size.height - 4))
                            if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
                        }
                        context.stroke(line, with: .color(colors[index % colors.count]), lineWidth: 1.5)
                    }
                    context.fill(Path(CGRect(x: time * size.width, y: 0, width: 1.5, height: size.height)), with: .color(.primary))
                }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    time = min(1, max(0, event.location.x / max(1, geometry.size.width)))
                })
            }
        }.accessibilityElement(children: .combine)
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

private struct StrokeList: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo

    private var layers: [BrushLayer] { document.project.brushes ?? [] }
    private func change(_ layer: BrushLayer, _ name: String, _ edit: (inout [BrushLayer],Int) -> Void) {
        var next = document.project
        var list = next.brushes ?? []
        guard let i = list.firstIndex(where: { $0.id == layer.id }) else { return }
        edit(&list,i)
        next.brushes = list.isEmpty ? nil : list
        document.change(next,undo:undo,name:name)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("Layer stack").font(.headline)
            Label(document.project.inputName ?? "Ridged landscape",systemImage:"mountain.2")
                .foregroundStyle(.secondary).lineLimit(1)
            ForEach(layers) { layer in
                HStack(spacing:7) {
                    Button(layer.enabled ? "Hide" : "Show", systemImage:layer.enabled ? "eye" : "eye.slash") {
                        change(layer, "Toggle layer") { $0[$1].enabled.toggle() }
                    }.help("Toggle layer")
                    Text(layer.kind.rawValue).foregroundStyle(layer.enabled ? .primary : .secondary)
                    Spacer()
                    Button("Move earlier",systemImage:"chevron.up") {
                        change(layer,"Move earlier") { $0.swapAt($1,$1-1) }
                    }.disabled(layer.id == layers.first?.id).help("Apply earlier")
                    Button("Move later",systemImage:"chevron.down") {
                        change(layer,"Move later") { $0.swapAt($1,$1+1) }
                    }.disabled(layer.id == layers.last?.id).help("Apply later")
                    Button("Remove layer",systemImage:"trash") {
                        change(layer,"Remove layer") { $0.remove(at:$1) }
                    }.help("Remove layer")
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly)
            }
            Label("Erosion and drainage",systemImage:"drop").foregroundStyle(.secondary)
            if layers.count >= 256 { Text("Remove a layer to add more strokes.").foregroundStyle(.secondary) }
        }.font(.callout)
    }
}
