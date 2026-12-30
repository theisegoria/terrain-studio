import SwiftUI
import StudioKit

private enum TraversalLayer: String, CaseIterable, Sendable {
    case overview = "Overview", access = "Passability", ford = "Fords"
    case choke = "Chokepoints", relief = "Local relief"

    var legend: [TraversalInk] {
        switch self {
        case .overview: [.open, .steep, .deep, .ford, .choke]
        case .access: [.open, .steep, .deep]
        case .ford: [.ford, .water, .ground]
        case .choke: [.choke, .open, .ground]
        case .relief: [.high, .level, .low]
        }
    }
}

private enum TraversalInk: UInt32 {
    case open = 0x68B993, steep = 0x674B43, deep = 0x2866AD, ford = 0x65E8FF, choke = 0xFFCA50
    case ground = 0x393C45, water = 0x294867, high = 0xF2BF67, level = 0x626574, low = 0x468BCB

    var title: LocalizedStringKey {
        switch self {
        case .open: "Passable"
        case .steep: "Too steep"
        case .deep: "Too deep"
        case .ford: "Ford"
        case .choke: "Chokepoint"
        case .ground: "Other terrain"
        case .water: "Other water"
        case .high: "Above average"
        case .level: "Level"
        case .low: "Below average"
        }
    }
}

private struct TraversalRequest: Equatable, Sendable {
    let project: Project
    let grade, depth: Int
    let layer: TraversalLayer
}

private struct TraversalFrame: Sendable {
    let request: TraversalRequest
    let maps: GameplayMaps
    let image: CGImage
}

/// One worker per editor. Selecting a different overlay only recolours the
/// raster. A limit change uses the cached snapshot and a project edit replaces it.
private actor TraversalWorker {
    private var source: Project?
    private var snapshot: TraversalSnapshot?
    private var analysis: GameplayMaps?

    func render(_ input: TraversalRequest) throws -> TraversalFrame {
        try Task.checkCancellation()
        if input.project != source {
            analysis = nil
            snapshot = nil
            source = nil
            snapshot = try TraversalSnapshot(project:input.project)
            source = input.project
        }
        guard let snapshot else { throw CancellationError() }
        if analysis?.grade != input.grade || analysis?.depth != input.depth {
            analysis = try GameplayMaps(snapshot:snapshot,grade:input.grade,depth:input.depth)
        }
        guard let analysis else { throw CancellationError() }
        let image = try raster(analysis,input.layer)
        return TraversalFrame(request:input,maps:analysis,image:image)
    }

    private func raster(_ maps: GameplayMaps, _ layer: TraversalLayer) throws -> CGImage {
        let values = maps.snapshot, n = values.size
        let height = values.heightCM, depth = values.depthMM, relief = values.advantageCM
        let pass = maps.passability, ford = maps.fords, choke = maps.chokepoints
        var bytes = [UInt8](repeating:255,count:pass.count*4)
        for i in pass.indices {
            if i & 8191 == 0 { try Task.checkCancellation() }
            let base: TraversalInk
            switch layer {
            case .overview where choke[i] != 0: base = .choke
            case .overview where ford[i] != 0: base = .ford
            case .overview, .access:
                base = pass[i] != 0 ? .open : values.waterDepthMM(at: i) > maps.depth ? .deep : .steep
            case .ford: base = ford[i] != 0 ? .ford : depth[i] > 0 ? .water : .ground
            case .choke: base = choke[i] != 0 ? .choke : pass[i] != 0 ? .open : .ground
            case .relief: base = relief[i] > 0 ? .high : relief[i] < 0 ? .low : .level
            }
            // Signed local relief uses a continuous ramp through neutral grey.
            // Relief shading on the other maps keeps ridges and banks legible.
            let ramp = layer == .relief ? min(abs(Int(relief[i])),200) : 200
            let slope = (i % n > 0 ? Int(height[i-1]) - Int(height[i]) : 0)
                + (i >= n ? Int(height[i-n]) - Int(height[i]) : 0)
            let highlight = layer == .relief || base == .choke || base == .ford
                ? 0 : max(-28,min(32,slope/5))
            for channel in 0..<3 {
                let shift = (2-channel)*8
                let value = Int((base.rawValue >> shift) & 255)
                let middle = Int((TraversalInk.level.rawValue >> shift) & 255)
                bytes[4*i+channel] = UInt8(clamping:middle + (value-middle)*ramp/200 + highlight)
            }
        }
        guard let provider = CGDataProvider(data:Data(bytes) as CFData),
              let image = CGImage(width:n,height:n,bitsPerComponent:8,bitsPerPixel:32,
                bytesPerRow:4*n,space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
                provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
        else { throw StudioError("Could not draw the traversal map.") }
        return image
    }
}

struct TraversalWorkspace<Tools: View>: View {
    let project: Project
    @Binding var inspector: Bool
    /// The editor's other toolbar buttons, which follow the main action.
    @ViewBuilder let tools: Tools
    @SceneStorage("traversalGrade") private var grade = 35
    @SceneStorage("traversalDepth") private var depth = 450
    @State private var layer = TraversalLayer.overview
    @State private var worker = TraversalWorker()
    @State private var frame: TraversalFrame?
    @State private var selected: Int?
    @State private var failure: String?
    @State private var exporting = false
    @State private var output: URL?

    private var request: TraversalRequest {
        TraversalRequest(project:project,grade:grade,depth:depth,layer:layer)
    }

    var body: some View {
        let input = request
        let current = frame?.request == input ? frame : nil
        VStack(spacing:10) {
            Picker("Traversal map",selection:$layer) {
                ForEach(TraversalLayer.allCases,id: \.self) { item in
                    Text(LocalizedStringKey(item.rawValue)).tag(item)
                }
            }
            .labelsHidden().pickerStyle(.segmented)
            .accessibilityLabel("Traversal map")
            ZStack {
                if let failure {
                    ContentUnavailableView("Traversal unavailable",systemImage:"exclamationmark.triangle",
                                           description:Text(failure))
                } else {
                    if let frame {
                        TraversalMap(frame:frame,selected:$selected)
                            .opacity(current == nil ? 0.45 : 1)
                            .allowsHitTesting(current != nil)
                    }
                    if current == nil {
                        ProgressView("Calculating traversal…").padding()
                            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:10))
                    }
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
            if let current {
                HStack {
                    let n = current.maps.snapshot.size
                    Text("\(n) × \(n) · 1 m")
                    Spacer()
                    if let ticks = current.maps.snapshot.waterTicks { Text("Water tick \(ticks)") }
                    else { Text("Initial drainage") }
                    if exporting { ProgressView().controlSize(.small) }
                    if let output {
                        Button("Show export") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .inspector(isPresented:$inspector) {
            TraversalInspector(frame:current,layer:layer,grade:$grade,depth:$depth,selected:$selected)
                .inspectorColumnWidth(min:224,ideal:252,max:340)
        }
        .toolbar {
            ToolbarItemGroup(placement:.primaryAction) {
                Button("Export maps…",systemImage:"square.and.arrow.up") {
                    if let current { save(current) }
                }
                .labelStyle(.titleAndIcon)
                .primaryStudioAction().keyboardShortcut(.studioExport)
                .disabled(current == nil || exporting)
                tools
            }
        }
        .onChange(of:project) { selected = nil }
        .task(id:input) {
            failure = nil
            output = nil
            do {
                if frame?.request.layer == input.layer { try await Task.sleep(for:.milliseconds(90)) }
                let next = try await worker.render(input)
                try Task.checkCancellation()
                frame = next
            } catch {
                guard !Task.isCancelled else { return }
                frame = nil
                failure = error.localizedDescription
            }
        }
    }

    private func save(_ result: TraversalFrame) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = project.name + "-traversal"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                try await Task.detached(priority:.userInitiated) { try result.maps.export(to:url,replacing:true) }.value
                if result.request == request { output = url }
            } catch { NSAlert(error:error).runModal() }
        }
    }
}

private extension TraversalFrame {
    func index(_ selection: Int?) -> Int {
        if let selection, maps.passability.indices.contains(selection) { return selection }
        return maps.passability.count/2
    }
}

private struct TraversalMap: View {
    let frame: TraversalFrame
    @Binding var selected: Int?

    var body: some View {
        let n = frame.maps.snapshot.size, i = frame.index(selected)
        GeometryReader { bounds in
            let side = max(1,min(bounds.size.width,bounds.size.height))
            let unit = side / CGFloat(n)
            Image(decorative:frame.image,scale:1)
                .resizable().interpolation(.none)
                .frame(width:side,height:side)
                .overlay(alignment:.topLeading) {
                    Circle().stroke(.white,lineWidth:2)
                        .background(Circle().stroke(.black,lineWidth:4))
                        .frame(width:16,height:16)
                        .position(x:(CGFloat(i % n)+0.5)*unit,y:(CGFloat(i / n)+0.5)*unit)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance:0).onChanged { input in
                    let x = max(0,min(n-1,Int(input.location.x / unit)))
                    let z = max(0,min(n-1,Int(input.location.y / unit)))
                    selected = z*n + x
                })
                .accessibilityElement(children:.ignore)
                .accessibilityLabel(Text(LocalizedStringKey(frame.request.layer.rawValue)))
                .accessibilityValue(Text("X \(i % n), Z \(i / n)"))
                .accessibilityHint("Choose a cell with the X and Z controls in the inspector.")
                .frame(maxWidth:.infinity,maxHeight:.infinity)
        }
        .background(Theme.viewportPanel,in:RoundedRectangle(cornerRadius:Theme.Radius.viewportPanel))
    }
}

private struct TraversalInspector: View {
    let frame: TraversalFrame?
    let layer: TraversalLayer
    @Binding var grade: Int
    @Binding var depth: Int
    @Binding var selected: Int?

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    Text("Travel limits").font(.headline)
                    Spacer()
                    Button("Reset") { grade = 35; depth = 450 }
                        .disabled(grade == 35 && depth == 450)
                }
                TraversalLimit(title:"Max grade",unit:"%",maximum:1000,value:$grade)
                TraversalLimit(title:"Max depth",unit:"mm",maximum:65535,value:$depth)
                Divider()
                if let frame {
                    summary(frame.maps)
                    Divider()
                    cell(frame)
                    Divider()
                }
                Text("Map key").font(.headline)
                ForEach(layer.legend,id: \.self) { ink in
                    Label {
                        Text(ink.title)
                    } icon: {
                        RoundedRectangle(cornerRadius:3).fill(Theme.color(ink.rawValue))
                            .frame(width:14,height:12)
                    }
                }
                Text(guidance).fixedSize(horizontal:false,vertical:true)
                Text("Uses ground and water only. Caves, vegetation, character size and current speed are excluded.")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            .controlSize(.small).font(.callout).monospacedDigit()
            .padding(Theme.Spacing.inspector)
        }
    }

    private var guidance: LocalizedStringKey {
        switch layer {
        case .overview: "Chokepoints take priority over fords. Select a cell to see both."
        case .access: "Checks the steepest step to a neighbouring cell and the water depth. Deep water takes priority on the map."
        case .ford: "Shallow water between two passable dry banks in a straight line."
        case .choke: "Removing a chokepoint splits a passable area. Movement uses four directions."
        case .relief: "Height above or below the surrounding 17 × 17 window. Colours saturate at ±2 m."
        }
    }

    private func summary(_ maps: GameplayMaps) -> some View {
        VStack(alignment:.leading,spacing:6) {
            LabeledContent("Passable") {
                Text(Double(maps.passableCount)/Double(maps.passability.count),
                     format:.percent.precision(.fractionLength(1))).font(.headline)
            }
            ProgressView(value:Double(maps.passableCount),total:Double(maps.passability.count))
                .accessibilityLabel("Passable")
            jump("Ford cells",maps.fordCount,mask:maps.fords,action:"Find next ford")
            jump("Chokepoint cells",maps.chokepointCount,mask:maps.chokepoints,action:"Find next chokepoint")
        }
    }

    private func jump(_ title: LocalizedStringKey, _ count: Int, mask: [UInt8],
                      action: LocalizedStringKey) -> some View {
        HStack {
            LabeledContent(title,value:count,format:.number)
            Button(action,systemImage:"scope") {
                let start = min(mask.count,max(0,(selected ?? -1)+1))
                selected = mask[start...].firstIndex(of:255) ?? mask.firstIndex(of:255)
            }
            .labelStyle(.iconOnly).disabled(count == 0).help(Text(action))
        }
    }

    private func cell(_ frame: TraversalFrame) -> some View {
        let maps = frame.maps, input = maps.snapshot
        let i = frame.index(selected), n = input.size
        let x = i % n, z = i / n
        return VStack(alignment:.leading,spacing:6) {
            HStack(spacing:12) {
                coordinate("X",value:x,size:n) { selected = z*n + $0 }
                coordinate("Z",value:z,size:n) { selected = $0*n + x }
            }
            if maps.passability[i] != 0 {
                Label("Passable",systemImage:"checkmark.circle.fill")
                if maps.fords[i] != 0 { Label("Ford",systemImage:"water.waves") }
                if maps.chokepoints[i] != 0 { Label("Chokepoint",systemImage:"arrow.left.and.right") }
            } else {
                if input.gradePercent[i] > maps.grade { Label("Too steep",systemImage:"mountain.2") }
                if input.waterDepthMM(at:i) > maps.depth { Label("Too deep",systemImage:"water.waves") }
            }
            LabeledContent("Grade",value:"\(input.gradePercent[i])%")
            LabeledContent("Water depth",value:"\(input.waterDepthMM(at:i)) mm")
            LabeledContent("Ground",value:"\(input.heightCM[i]) cm")
            LabeledContent("Local relief",value:"\(input.advantageCM[i]) cm")
        }
    }

    private func coordinate(_ label: LocalizedStringKey, value: Int, size: Int,
                            edit: @escaping (Int) -> Void) -> some View {
        let binding = Binding(get:{ value },set:{ edit(max(0,min(size-1,$0))) })
        return HStack(spacing:4) {
            Text(label)
            TextField(label,value:binding,format:.number.grouping(.never))
                .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.trailing)
            Stepper(label,value:binding,in:0...(size-1)).labelsHidden()
        }
    }
}

private struct TraversalLimit: View {
    let title: LocalizedStringKey
    let unit: String
    let maximum: Int
    @Binding var value: Int

    var body: some View {
        let bounded = Binding<Int>(get:{ value },set:{ value = min(maximum,max(0,$0)) })
        VStack(spacing:3) {
            HStack {
                Text(title)
                Spacer()
                TextField(title,value:bounded,format:.number.grouping(.never))
                    .labelsHidden().multilineTextAlignment(.trailing)
                    .frame(width:58).textFieldStyle(.roundedBorder)
                Text(verbatim:unit)
                Stepper(title,value:bounded,in:0...maximum).labelsHidden()
            }
            // A cubic scale gives shallow fords fine control while preserving
            // the complete integer range of the exported depth field.
            Slider(value:Binding(
                get:{ pow(Double(value)/Double(maximum),1.0/3.0) },
                set:{ bounded.wrappedValue = Int(($0*$0*$0*Double(maximum)).rounded()) }
            ),in:0...1) { Text(title) }
            .labelsHidden().accessibilityValue(Text(verbatim:"\(value) \(unit)"))
        }
    }
}
