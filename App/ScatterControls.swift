import SwiftUI
import StudioKit

struct ScatterControls: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var selected = ""
    private var layers: [ScatterLayer] { document.project.scatterLayers ?? [] }
    private var current: ScatterLayer? { layers.first { $0.id == selected } ?? layers.first }

    private func commit(_ next: [ScatterLayer], _ name: String) {
        var project = document.project
        project.scatterLayers = next.isEmpty ? nil : next
        document.change(project,undo:undo,name:NSLocalizedString(name,comment:"Scatter layer action"))
    }

    private func change(_ id: String, _ edit: (inout ScatterLayer) -> Void) {
        var next = layers
        guard let index = next.firstIndex(where: { $0.id == id }) else { return }
        edit(&next[index])
        commit(next,"Edit scatter layer")
    }

    private func add() {
        guard let index = (1...9).first(where: { i in !layers.contains { $0.id == "cover-\(i)" } }) else { return }
        var layer = ScatterLayer(id:"cover-\(index)")
        layer.seed += UInt32(index-1)
        commit(layers + [layer],"Add scatter layer")
        selected = layer.id
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Button("Add scatter layer",systemImage:"plus",action:add).disabled(layers.count>=8)
            if let layer = current {
                Picker("Scatter layer",selection:Binding(get:{layer.id},set:{selected=$0})) {
                    ForEach(layers) { Text(verbatim:$0.id).tag($0.id) }
                }
                Toggle("Enabled",isOn:Binding(get:{layer.enabled},set:{ v in change(layer.id){$0.enabled=v} }))
                if layer.enabled {
                    sliders(layer).id(layer.id)
                    Toggle("Allow protected areas",isOn:Binding(get:{layer.allowProtected},set:{ v in
                        change(layer.id){$0.allowProtected=v}
                    }))
                    Text("Prototype radius (m)").font(.caption.bold())
                    ForEach(layer.classes.indices,id:\.self) { i in
                        let c = layer.classes[i]
                        ScatterSlider(title:c.prototype,value:c.radiusM,range:0.05...max(8,c.radiusM),step:0.05) { v in
                            change(layer.id) { if $0.classes.indices.contains(i) { $0.classes[i].radiusM=v } }
                        }
                    }
                }
                Button("Remove layer",systemImage:"minus") {
                    commit(layers.filter { $0.id != layer.id },"Remove layer")
                }
            }
            Text("Full shows export placement. Markers represent prototype IDs.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func sliders(_ layer: ScatterLayer) -> some View {
        ScatterSlider(title:"Placement seed",value:Double(layer.seed),range:0...max(999,Double(layer.seed)),step:1) { v in
            change(layer.id){$0.seed=UInt32(v)}
        }
        ScatterSlider(title:"Density per hectare",value:layer.densityPerHectare,
                      range:0...max(1500,layer.densityPerHectare),step:1) { v in change(layer.id){$0.densityPerHectare=v} }
        ScatterSlider(title:"Clustering",value:layer.clustering,range:0...1,step:0.01) { v in
            change(layer.id){$0.clustering=v}
        }
        ScatterSlider(title:"Max slope (°)",value:layer.maxSlopeDegrees,range:0...90,step:1) { v in
            change(layer.id){$0.maxSlopeDegrees=v}
        }
        ScatterSlider(title:"River setback (m)",value:layer.riverSetbackM,range:0...32,step:0.25) { v in
            change(layer.id){$0.riverSetbackM=v}
        }
        ScatterSlider(title:"Max water (mm)",value:Double(layer.maxDepthMM),range:0...max(500,Double(layer.maxDepthMM)),step:1) { v in
            change(layer.id){$0.maxDepthMM=UInt16(v)}
        }
        ScatterSlider(title:"Keep height changes under (m)",value:layer.displacementM,range:0...max(2,layer.displacementM),step:0.01) { v in
            change(layer.id){$0.displacementM=v}
        }
    }
}

private struct ScatterSlider: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let commit: (Double) -> Void
    @State private var draft: Double?
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            LabeledContent(LocalizedStringKey(title),value:draft ?? value,format:.number.precision(.fractionLength(0...2)))
                .font(.callout).monospacedDigit()
            Slider(value:Binding(get:{draft ?? value},set:{ new in
                let v = min(range.upperBound,max(range.lowerBound,(new/step).rounded()*step))
                if draft == nil { commit(v) } else { draft = v }
            }),in:range) { Text(LocalizedStringKey(title)) } onEditingChanged: { editing in
                if editing { draft = value }
                else if let current = draft { draft = nil; if current != value { commit(current) } }
            }.labelsHidden()
        }
    }
}
