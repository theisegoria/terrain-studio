import SwiftUI
import StudioKit
import UniformTypeIdentifiers

private struct VolumeDraft: Identifiable {
    let id = UUID()
    let index: Int?
    let original: VolumeStack?
    var operation: VolumeLayer.Operation
    var shape: VolumeLayer.Shape
    var points: [SIMD3<Double>]
    var radius: Double
    var half: SIMD3<Double>
    var material: Int
    var enabled: Bool?
    var displaced: Bool
    var amplitude: Double
    var wavelength: Double
    var seed: UInt32

    init(stack: VolumeStack?, index: Int?, center: Double) {
        let source = index.flatMap { i in
            stack.flatMap { $0.layers.indices.contains(i) ? $0.layers[i] : nil }
        }
        self.index = index
        original = stack
        operation = source?.operation ?? .carve
        shape = source?.shape ?? .sphere
        points = source?.points ?? [SIMD3(center,30,center)]
        radius = source?.radius ?? 4
        half = source?.halfExtents ?? SIMD3(6,3,4)
        material = Int(source?.material ?? 1)
        enabled = source?.enabled
        displaced = source?.noise != nil
        amplitude = source?.noise?.amplitudeM ?? 0.5
        wavelength = source?.noise?.wavelengthM ?? 4
        seed = source?.noise?.seed ?? 73
    }

    var layer: VolumeLayer {
        VolumeLayer(operation:operation,shape:shape,material:UInt8(clamping:material),
                    points:shape == .tunnel ? points : Array(points.prefix(1)),
                    radius:shape == .box ? nil : radius,halfExtents:shape == .box ? half : nil,enabled:enabled,
                    noise:displaced ? VolumeNoise(amplitudeM:amplitude,wavelengthM:wavelength,seed:seed) : nil)
    }
}

struct VolumeControls: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var draft: VolumeDraft?
    @State private var importing = false
    @State private var issue: String?
    private var width: Int { 1 << Int(document.project["power"]) }
    private var layers: [VolumeLayer] { document.project.volume?.layers ?? [] }
    // Reserve room for a sloped full-resolution surface within the triangle budget.
    private var spacing: Double { document.project.volume?.spacing ?? max(0.5,min(2,Double(width)/256)) }
    private var mesher: VolumeStack.Mesher? {
        if let stack = document.project.volume { return stack.mesher }
        return .dualContouring
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("Caves and overhangs").font(.headline)
            Text("Edits change the visible surface. Water, erosion and plant placement use the original ground.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if !layers.isEmpty {
                Picker("Cell size",selection:Binding(get:{ spacing },set:{ step in
                    commit(VolumeStack(cellM:step,layers:layers,mesher:mesher),action:"Change volume spacing")
                })) {
                    ForEach([0.25,0.5,1.0,2.0],id:\.self) { cell in
                        Text(verbatim:cell.formatted()+" m").tag(cell)
                    }
                }
                Picker("Mesher",selection:Binding(get:{ mesher ?? .surfaceNets },set:{ method in
                    commit(VolumeStack(cellM:spacing,layers:layers,mesher:method),action:"Change volume mesher")
                })) {
                    Text("Dual contouring").tag(VolumeStack.Mesher.dualContouring)
                    Text("Surface nets").tag(VolumeStack.Mesher.surfaceNets)
                }
                ForEach(layers.indices,id:\.self) { index in
                    row(index,layers[index])
                    Divider()
                }
            }
            Button("Add volume layer",systemImage:"plus") { edit(nil) }.disabled(layers.count >= 32)
            if layers.isEmpty {
                if width == 256 {
                    Button("Try three caves",systemImage:"mountain.2.fill") {
                        if let url = Bundle.main.url(forResource:"ThreeCaves",withExtension:"json") { load(url) }
                        else { issue = String(localized:"Cave example unavailable.") }
                    }
                    Button("Try the cave example",systemImage:"mountain.2") {
                        if let url = Bundle.main.url(forResource:"Caves",withExtension:"json") { load(url) }
                        else { issue = String(localized:"Cave example unavailable.") }
                    }
                }
                Button("Import volume layers…",systemImage:"square.and.arrow.down") { importing = true }
            }
            if let issue { Text(verbatim:issue).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
        }
        .sheet(item:$draft) { item in
            VolumeEditor(initial:item,width:width,spacing:spacing) { value in
                guard value.original == document.project.volume else { throw StudioError(String(localized:"The stack changed. Reopen the layer.")) }
                var updated = layers
                if let i = value.index { updated[i] = value.layer } else { updated.append(value.layer) }
                let stack = VolumeStack(cellM:spacing,layers:updated,mesher:mesher)
                try stack.validate(width:width+1)
                commit(stack,action:value.index == nil ? "Add volume layer" : "Edit volume layer")
            }
        }
        .fileImporter(isPresented:$importing,allowedContentTypes:[.json]) { result in
            do { load(try result.get()) }
            catch { if (error as NSError).code != NSUserCancelledError { issue = error.localizedDescription } }
        }
    }

    private func edit(_ index: Int?) {
        guard index.map(layers.indices.contains) ?? true else { return }
        draft = VolumeDraft(stack:document.project.volume,index:index,center:Double(width)/2)
    }

    private func commit(_ stack: VolumeStack?,action: String) {
        var next = document.project
        next.volume = stack
        do {
            try stack?.validate(width:width+1)
            document.change(next,undo:undo,name:action)
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func mutate(_ index: Int,action: String,body: (inout [VolumeLayer]) -> Void) {
        var next = layers
        guard next.indices.contains(index) else { return }
        body(&next)
        commit(next.isEmpty ? nil : VolumeStack(cellM:spacing,layers:next,mesher:mesher),action:action)
    }

    private func load(_ url: URL) {
        do {
            let scope = url.startAccessingSecurityScopedResource()
            defer { if scope { url.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom:url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount:1_048_577) ?? Data()
            guard data.count <= 1_048_576 else { throw StudioError(String(localized:"Use a volume recipe under 1 MiB.")) }
            let stack = try JSONDecoder().decode(VolumeStack.self,from:data)
            guard !stack.layers.isEmpty else { throw StudioError(String(localized:"No volume layers found.")) }
            commit(stack,action:"Import volume layers")
        } catch { issue = error.localizedDescription }
    }

    private func row(_ i: Int,_ layer: VolumeLayer) -> some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Toggle("Enabled",isOn:Binding(get:{layer.enabled != false},set:{ value in
                    mutate(i,action:"Toggle volume layer") { list in
                        var modified = VolumeDraft(stack:document.project.volume,index:i,center:0)
                        modified.enabled = value ? nil : false
                        list[i] = modified.layer
                    }
                })).toggleStyle(.checkbox).labelsHidden()
                Text(LocalizedStringKey(layer.operation == .carve ? "Carve" : "Add")).bold()
                Text(LocalizedStringKey(layer.shape == .sphere ? "Sphere" : layer.shape == .tunnel ? "Tunnel" : "Box"))
                Spacer()
                if layer.noise != nil {
                    Image(systemName:"waveform.path").accessibilityLabel("Noise displacement").help("Noise displacement")
                }
            }
            HStack {
                Button("Edit…") { edit(i) }
                Spacer()
                Button("Move up",systemImage:"chevron.up") {
                    mutate(i,action:"Move volume layer") { list in if i>0 { list.swapAt(i,i-1) } }
                }.disabled(i == 0)
                Button("Move down",systemImage:"chevron.down") {
                    mutate(i,action:"Move volume layer") { list in if i+1<list.count { list.swapAt(i,i+1) } }
                }.disabled(i+1 == layers.count)
                Button("Remove",systemImage:"trash") { mutate(i,action:"Remove volume layer") { $0.remove(at:i) } }
            }.labelStyle(.iconOnly)
        }
    }
}

private struct VolumeEditor: View {
    @State private var draft: VolumeDraft
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss
    let width: Int
    let spacing: Double
    let save: (VolumeDraft) throws -> Void

    init(initial: VolumeDraft,width: Int,spacing: Double,save: @escaping (VolumeDraft) throws -> Void) {
        _draft = State(initialValue:initial)
        self.width = width
        self.spacing = spacing
        self.save = save
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text(LocalizedStringKey(draft.index == nil ? "Add volume layer" : "Edit volume layer")).font(.title2.bold())
            Text("Enter metres in X, Y, Z order. Y is elevation. Keep the entire shape at least one cell inside the map.")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Picker("Operation",selection:$draft.operation) {
                    Text("Carve").tag(VolumeLayer.Operation.carve)
                    Text("Add").tag(VolumeLayer.Operation.add)
                }.pickerStyle(.segmented)
                Picker("Shape",selection:$draft.shape) {
                    Text("Sphere").tag(VolumeLayer.Shape.sphere)
                    Text("Box").tag(VolumeLayer.Shape.box)
                    Text("Tunnel").tag(VolumeLayer.Shape.tunnel)
                }
            }
            Text(verbatim:"X, Z  0–\(width) m   ·   Δ \(spacing.formatted()) m").font(.caption.monospacedDigit())
            if draft.shape == .tunnel {
                ScrollView {
                    VStack(spacing:6) {
                        ForEach(draft.points.indices,id:\.self) { i in
                            HStack {
                                Text(verbatim:"#\(i+1)").frame(width:28)
                                xyz($draft.points[i])
                                Button("Remove",systemImage:"minus.circle") {
                                    if draft.points.count > 2 { draft.points.remove(at:i) }
                                }.labelStyle(.iconOnly).disabled(draft.points.count <= 2)
                            }
                        }
                    }
                }.frame(height:110)
                Button("Add tunnel point",systemImage:"plus",action:addPoint).disabled(draft.points.count >= 32)
            } else {
                Text("Centre").font(.headline)
                xyz($draft.points[0])
            }
            if draft.shape == .box {
                Text("Half extents").font(.headline)
                xyz($draft.half)
            } else {
                HStack {
                    Text("Radius (m)")
                    TextField("Radius (m)",value:$draft.radius,format:.number).labelsHidden().frame(width:110)
                }
            }
            Toggle("Noise displacement",isOn:$draft.displaced)
            if draft.displaced {
                HStack {
                    VStack(alignment:.leading) {
                        Text("Amplitude (m)")
                        TextField("Amplitude (m)",value:$draft.amplitude,format:.number).labelsHidden()
                    }
                    VStack(alignment:.leading) {
                        Text("Wavelength (m)")
                        TextField("Wavelength (m)",value:$draft.wavelength,format:.number).labelsHidden()
                    }
                    VStack(alignment:.leading) {
                        Text("Noise seed")
                        TextField("Noise seed",value:$draft.seed,format:.number.grouping(.never)).labelsHidden()
                    }
                }.textFieldStyle(.roundedBorder).monospacedDigit()
                Text("Amplitude can reach half the smallest radius or half extent. Use a wavelength of at least two cells.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Stepper(value:$draft.material,in:1...255) {
                HStack { Text("Material"); Text(verbatim:String(draft.material)).monospacedDigit() }
            }.fixedSize()
            if let issue { Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.orange) }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    do { try save(draft); dismiss() }
                    catch { issue = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width:490)
        .onChange(of:draft.shape) { if draft.shape == .tunnel && draft.points.count == 1 { addPoint() } }
    }

    private func addPoint() {
        guard var p = draft.points.last, draft.points.count < 32 else { return }
        p.x += p.x+draft.radius+spacing+4 < Double(width) ? 4 : -4
        draft.points.append(p)
    }

    private func xyz(_ vector: Binding<SIMD3<Double>>) -> some View {
        HStack {
            TextField("X",value:vector.x,format:.number)
            TextField("Y",value:vector.y,format:.number)
            TextField("Z",value:vector.z,format:.number)
        }.textFieldStyle(.roundedBorder).monospacedDigit()
    }
}
