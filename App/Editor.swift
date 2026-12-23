import SwiftUI
import StudioKit
import UniformTypeIdentifiers

private struct Request: Equatable {
    var project: Project
    var mode: Int
    var time: Double
}

struct Editor: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var full = false
    @State private var learned = false
    @State private var numeric = false
    @State private var selected: TerrainSection? = .hydraulic
    @State private var overlays = OverlayOptions()
    @State private var showVolume = true
    private var hasVolume: Bool { document.project.volume?.active.isEmpty == false }
    private var mode: Int {
        if selected == .volume && !painting { return showVolume && hasVolume ? 6 : 5 }
        return full ? 5 : (learned && Engine.supportsNeuralPreview(document.project) ? 4 : 0)
    }
    @State private var preview: StudioKit.Preview?
    @State private var displayed: Request?
    @State private var previewCache = TerrainPreviewCache()
    @State private var revision = 0
    @State private var time = 0.25
    @State private var playing = false
    @State private var camera = Camera()
    @State private var dragStart: Camera?
    @State private var painting = false
    @SceneStorage("terrain.paintOnSurface") private var paintOnSurface = true
    private var atStrokeLimit: Bool { (document.project.brushes?.count ?? 0) >= 256 }
    @State private var brush = BrushKind.raise
    @State private var radius = 0.055
    @State private var strength = 0.45
    @SceneStorage("showInspector") private var inspector = true
    @State private var importing = false
    @State private var choosingLandform = false
    @State private var failure: String?
    @State private var rendererFailure: String?
    @State private var output: URL?
    @State private var exporting = false
    @State private var exportChoice = ExportChoice()
    @State private var busy = false
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true

    private var request: Request {
        var project = document.project
        project.values["overlay.flow"] = overlays.flow ? 1 : 0
        project.values["overlay.wet"] = overlays.wet ? 1 : 0
        project.values["overlay.strata"] = overlays.strata ? 1 : 0
        project.values["overlay.protection"] = overlays.protection ? 1 : 0
        project.values["overlay.relief"] = overlays.relief && selected != .volume ? 1 : 0
        return Request(project:project,mode:mode,time:time)
    }
    private var grid: Int { (1 << Int(document.project["power"])) + 1 }
    private var depthInspection: Bool {
        overlays.inspectDepth && !painting && !busy && failure == nil && rendererFailure == nil &&
        preview?.mesh.relief != nil && displayed == request
    }
    private var title: String {
        if mode == 6 { return "Volume surface" }
        if selected == .volume { return "Ground only" }
        return full ? "Full simulation" : mode == 4 ? "Preview · learned" : "Preview · 65 × 65"
    }
    var body: some View {
        NavigationSplitView {
            TerrainLayers(document:document,selected:$selected,brush:$brush,painting:$painting)
                .navigationSplitViewColumnWidth(min:165,ideal:190,max:260)
        } detail: {
            if selected == .traversal {
                TraversalWorkspace(project:document.project,inspector:$inspector)
            } else {
                terrainWorkspace
            }
        }
        .navigationTitle(Studio.name)
        .focusedSceneValue(\.inspector,$inspector)
        .navigationSubtitle(Landform.allCases.contains(where:{ $0.title == document.project.name }) && document.project.input == nil ? NSLocalizedString(document.project.name,comment:"Landform name") : document.project.name)
        .onChange(of:selected) { _,value in
            painting = value == .strokes
            if value == .volume { showVolume = true }
            if value != nil { inspector = true }
        }
        .onAppear {
            // New has a configuration without a file. Open Demo and Open Example have no configuration.
            choosingLandform = document.configuration != nil && document.configuration?.fileURL == nil && document.restoreGeneration == 0
        }
        .onChange(of:document.restoreGeneration) { choosingLandform = false }
        .onChange(of:document.restoreGeneration,initial:true) {
            if hasVolume { selected = .volume; showVolume = true; inspector = true }
        }
        .onChange(of:hasVolume) { if hasVolume { showVolume = true } }
        .toolbar {
            GameLinkButton(document:document)
            StudioHistoryButton(document:document)
            if document.project.input == nil && selected != .traversal {
                Button("Landforms…",systemImage:"mountain.2") { choosingLandform = true }
                    .keyboardShortcut("g",modifiers:[.option,.command])
            }
            Button("Import",systemImage:"square.and.arrow.down") { importing = true }
                .keyboardShortcut("i",modifiers:[.command,.shift])
            if selected != .traversal {
                Button("Reset camera",systemImage:"viewfinder") { camera = Camera() }
                    .keyboardShortcut("0",modifiers:.command)
            }
            Button("Apply at coordinates…",systemImage:"scope") { numeric = true }
                .keyboardShortcut("p",modifiers:[.command,.option])
            Button("Inspector",systemImage:"sidebar.right") { inspector.toggle() }
            if selected != .traversal {
                Button("Export",systemImage:"square.and.arrow.up",action:save)
                    .primaryStudioAction().keyboardShortcut(.studioExport)
                    .disabled(exporting || failure != nil || preview == nil)
            }
        }
        .sheet(isPresented:$choosingLandform) {
            LandformGallery(project:document.project) { result in
                document.change(result,undo:undo,name:String(localized:"Change landform"))
                selected = .base
                inspector = true
                painting = false
            }
        }
        .sheet(isPresented:$numeric) {
            CoordinateBrush(document:document,brush:$brush,radius:radius,strength:strength)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Engine.inputExtensions.map { UTType(filenameExtension: $0) ?? .data }) { result in
            switch result {
            case .success(let url): Task { await load(url) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { NSAlert(error:error).runModal() }
            }
        }
        .onChange(of:document.project) { output = nil }
        .tint(Theme.accent)
    }

    private var terrainWorkspace: some View {
        VStack(spacing:0) {
            toolbarRow
            if painting, !paintOnSurface, let preview {
                TerrainPad(document:document, colors:preview.mapColors, brush:brush, radius:radius, strength:strength)
                    .disabled(atStrokeLimit)
            } else {
                stage.clipShape(RoundedRectangle(cornerRadius:Theme.Radius.viewportPanel)).padding(Theme.Spacing.content)
            }
            statusBar
        }
        .inspector(isPresented:$inspector) {
            Controls(document:document,selected:selected ?? .hydraulic,painting:$painting,brush:$brush,
                     radius:$radius,strength:$strength,overlays:$overlays,learned:$learned,numeric:$numeric,
                     placement:preview == nil || busy || mode == 6 ? nil : PlacementSummary(previewCache.scatter))
                .inspectorColumnWidth(min:210,ideal:230,max:340)
        }
        .task(id: request) { await refresh(request) }
    }

    private var toolbarRow: some View {
        HStack(spacing:8) {
            Button(LocalizedStringKey(painting ? "Orbit camera" : "Brushes"),systemImage:painting ? "rotate.3d" : "paintbrush") {
                painting.toggle()
                selected = painting ? .strokes : .hydraulic
            }.labelStyle(.iconOnly).keyboardShortcut("b",modifiers:[.command,.shift])
                .help(LocalizedStringKey(painting ? "Orbit camera" : "Brushes"))
            if selected == .volume {
                Label("Caves and overhangs",systemImage:"cube.transparent")
                Spacer()
                Picker("Surface",selection:$showVolume) {
                    Text("Ground only").tag(false)
                    Text("Volume surface").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(!hasVolume)
            } else {
                if painting {
                    Picker("Paint on",selection:$paintOnSurface) {
                        Text("3D").tag(true)
                        Text("Map").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                ViewThatFits(in:.horizontal) {
                    brushPicker.pickerStyle(.segmented).fixedSize()
                    brushPicker.pickerStyle(.menu)
                }
                Spacer(minLength:0)
                Picker("Simulation",selection:$full) {
                    Text("Preview").tag(false)
                    Text("Full").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }.padding(.horizontal,10).padding(.vertical,6).controlSize(.small)
    }

    private var brushPicker: some View {
        Picker("Brush",selection:Binding(get:{brush},set:{kind in
            brush = kind; painting = true; selected = .strokes; inspector = true
        })) {
            ForEach(BrushKind.allCases,id:\.self) { kind in Text(LocalizedStringKey(kind.rawValue)).tag(kind) }
        }.labelsHidden()
    }

    private var stage: some View {
        ZStack {
            Theme.viewportBackground
            if painting, paintOnSurface, let preview, let surface = preview.surface {
                SurfacePad(document:document,preview:preview,grid:surface,revision:revision,
                           ready:!busy && !atStrokeLimit && rendererFailure == nil && displayed == request,
                           camera:$camera,brush:brush,radius:radius,strength:strength) { rendererFailure = $0 }
            } else if let preview {
                Viewport(mesh: preview.mesh, revision: revision, camera: camera) { rendererFailure = $0 }
                    .accessibilityLabel(document.project.name + ", " + NSLocalizedString(mode == 6 ? title : Engine.modes[mode],comment:"Display mode"))
                    .accessibilityValue(preview.metrics.map { NSLocalizedString($0.0,comment:"Terrain metric") + " " + $0.1 }.joined(separator:", ") + ", " + NSLocalizedString(title,comment:"Simulation mode"))
                    .gesture(DragGesture().onChanged { value in
                        let start = dragStart ?? camera
                        dragStart = start
                        camera.yaw = start.yaw + value.translation.width * 0.008
                        camera.pitch = max(-1.55, min(1.55, start.pitch + value.translation.height * 0.008))
                    }.onEnded { _ in dragStart = nil })
                    .onTapGesture(count: 2) { camera = Camera() }
                    .modifier(WaterProbe(relief:depthInspection ? preview.mesh.relief : nil,
                                         grid:preview.surface,camera:camera))
            }
            if let issue = rendererFailure ?? failure {
                ContentUnavailableView("Preview unavailable", systemImage: "exclamationmark.triangle", description: Text(LocalizedStringKey(issue)))
                    .preferredColorScheme(.dark)
            } else if preview == nil { ProgressView().controlSize(.large) }
        }
        .overlay(alignment:.topLeading) {
            if showMetrics && failure == nil {
                HStack {
                    Text(LocalizedStringKey(title)).font(.caption.bold()).foregroundStyle(.white).padding(.horizontal,10).padding(.vertical,5)
                        .background(Theme.accentDark,in:Capsule())
                    if busy { StudioHUD(text: String(localized:"Computing…")) }
                    if mode != 6 && (document.project["plateau"] > 0 || document.project.brushes?.contains(where:{$0.enabled && $0.kind == .protect}) == true) && overlays.protection {
                        StudioHUD(text:String(localized:"Protected region"))
                    }
                }.padding(12).allowsHitTesting(false)
            }
        }
        .overlay(alignment:.bottomLeading) {
            if showMetrics, mode != 6, preview != nil, !depthInspection {
                StudioHUD(text:String(format:NSLocalizedString("%ld × %ld · 1 m spacing",comment:"Terrain dimensions"),grid,grid)).padding(12).allowsHitTesting(false)
            }
        }
        .overlay(alignment:.bottomTrailing) {
            if showMetrics, mode != 6, preview != nil {
                VStack(alignment:.leading,spacing:5) {
                    if overlays.flow { key("River (D8)",0x19B0F2) }
                    if !document.project.activeScatter.isEmpty {
                        key("Plants",0x12663D)
                        key("Rocks",0xC2A387)
                    }
                    if preview?.mesh.relief != nil {
                        key("Shallow water",0x2E8E87)
                        key("Deep water",0x274765)
                    } else if displayed?.project["waterEnabled"] == 1 {
                        key("Transient water",0x2789B8)
                    } else {
                        key("Lake (filled)",0x2789B8)
                    }
                    key("Steep rock",0x9D9285)
                    key("Soil",0x7EA551)
                }.font(.caption).foregroundStyle(Theme.hudText).padding(10)
                    .background(Theme.hudFill.opacity(0.9),in:RoundedRectangle(cornerRadius:10))
                    .padding(12).allowsHitTesting(false)
            }
        }
    }
    private func key(_ text:String,_ color:UInt32) -> some View {
        HStack { Circle().fill(Theme.color(color)).frame(width:8,height:8); Text(LocalizedStringKey(text)) }
    }
    private var statusBar: some View {
        HStack(spacing:8) {
            if busy || exporting { ProgressView().controlSize(.small) }
            if busy && mode == 6 {
                Text("Building volume surface…")
                Button("Cancel") { showVolume = false }.keyboardShortcut(.cancelAction)
            } else if busy && full {
                Text("Full simulation…")
                Button("Cancel") { full = false }.keyboardShortcut(.cancelAction)
            } else if busy && mode == 4 { Text("Preparing U-Net preview…") }
            else if exporting { Text("Exporting…") }
            else if let output {
                Button("Validated · Show export") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
            } else if mode == 6, let preview {
                ViewThatFits(in:.horizontal) {
                    volumeStats(preview,limit:5)
                    volumeStats(preview,limit:3)
                    volumeStats(preview,limit:1)
                }
            } else if painting && atStrokeLimit {
                Text("256 strokes. Remove a stroke to paint again.")
            } else if painting && paintOnSurface {
                ViewThatFits(in:.horizontal) {
                    Text("Drag to paint · Option-drag to orbit · Esc to cancel")
                    Text("Drag to paint · Option-drag to orbit")
                    Text("Drag to add a stroke")
                }.foregroundStyle(.secondary)
            } else if let preview, preview.metrics.count >= 4 {
                ForEach(Array(preview.metrics.dropFirst(4)),id:\.0) { item in
                    HStack(spacing: 4) { Text(LocalizedStringKey(item.0)); Text(verbatim: item.1) }
                }
                Text(String(format:NSLocalizedString("Peak %@  ·  %@ river reaches",comment:"Elevation and river count"),preview.metrics[2].1,preview.metrics[3].1))
            }
            Spacer()
            if painting && !paintOnSurface {
                if !atStrokeLimit { Text("Drag to add a stroke").foregroundStyle(.secondary) }
            } else {
                Image(systemName:"magnifyingglass")
                Slider(value:$camera.zoom,in:0.35...3) { Text("Zoom") }.frame(width:100)
                Text(camera.zoom,format:.percent.precision(.fractionLength(0))).monospacedDigit()
            }
        }.font(.caption).controlSize(.small).padding(.horizontal,14).frame(height:34)
    }

    private func volumeStats(_ preview: StudioKit.Preview, limit: Int) -> some View {
        HStack(spacing:10) {
            ForEach(Array(preview.metrics.dropFirst(4).prefix(limit)),id:\.0) { item in
                HStack(spacing:4) { Text(LocalizedStringKey(item.0)); Text(verbatim:item.1).monospacedDigit() }
            }
        }.fixedSize()
    }

    private func refresh(_ input: Request) async {
        busy = true
        do {
            if !playing { try await Task.sleep(for: .milliseconds(65)) }
            let previous = previewCache
            let job = Task.detached(priority: .userInitiated) {
                var next = previous
                let frame = input.mode == 6
                    ? try Engine.volumePreview(input.project, cache: &next)
                    : try Engine.preview(input.project, mode: input.mode, time: input.time, cache: &next)
                return (frame, next)
            }
            let (result, next) = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            previewCache = next
            preview = result
            displayed = input
            revision += 1
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            preview = nil
            playing = false
        }
        busy = false
    }

    private func load(_ url: URL) async {
        do {
            let source = document.project
            let next = try await Task.detached {
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                return try Engine.importing(Data(contentsOf:url),named:url.lastPathComponent,into:source)
            }.value
            guard document.project == source else { throw StudioError("The project changed during import. Try again.") }
            document.change(next, undo: undo, name: String(localized:"Import"))
        } catch { NSAlert(error: error).runModal() }
    }

    private func save() {
        let panel = NSSavePanel()
        exportChoice.configure(panel,for:document.project)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let source = document.project, kind = exportChoice.kind, mesh = exportChoice.mesh
        exporting = true
        Task {
            defer { exporting = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    switch kind {
                    case .folder: try Engine.export(source, to: url, mesh: mesh, replacing: true)
                    case .maps: try EngineExport.export(source, to: url, replacing: true)
                    }
                }.value
                if source == document.project { output = url }
            } catch { NSAlert(error: error).runModal() }
        }
    }
}

/// A local readout on the existing viewport. Moving the pointer never changes
/// the document, submits a simulation request or reads a texture from Metal.
private struct WaterProbe: ViewModifier {
    let relief: TerrainRelief?
    let grid: TerrainPickingGrid?
    let camera: TerrainCamera
    @State private var pointer: CGPoint?

    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                if relief != nil, case .active(let p) = phase { pointer = p }
                else { pointer = nil }
            }
            .overlay {
                if let relief, let grid {
                    GeometryReader { proxy in
                        let size = proxy.size
                        let p = pointer ?? CGPoint(x:size.width/2,y:size.height/2)
                        if size.width > 0, size.height > 0,
                           let hit = grid.hit(at:SIMD2(p.x/size.width,p.y/size.height),
                                              aspect:size.width/size.height,camera:camera),
                           let reading = relief.reading(at:hit) {
                            if pointer == nil {
                                Image(systemName:"scope").foregroundStyle(Theme.hudText)
                                    .shadow(color:.black,radius:1).position(p).accessibilityHidden(true)
                            }
                            WaterDepthHUD(reading:reading,side:relief.side,centre:pointer == nil)
                                .padding(12)
                                .frame(width:size.width,height:size.height,alignment:.bottomLeading)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .onChange(of:relief == nil) { pointer = nil }
    }
}

struct WaterDepthHUD: View {
    let reading: TerrainRelief.Reading
    let side: Int
    let centre: Bool

    var body: some View {
        let nearest = reading.nearestVertex
        let estimate = reading.depthMM > 0 && reading.depthMM < 0.1 ? "<0.1" :
            "≈ " + reading.depthMM.formatted(.number.precision(.fractionLength(0...1)))
        VStack(alignment:.leading,spacing:4) {
            LabeledContent(centre ? LocalizedStringKey("Centre depth") : LocalizedStringKey("Pointer depth"),
                           value:"\(estimate) mm").bold()
            LabeledContent("Nearest sample",value:"\(reading.nearestDepthMM) mm")
            LabeledContent("Visible grid",value:"[\(nearest.x), \(nearest.y)] · \(side) × \(side)")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(Theme.hudText)
        .fixedSize()
        .padding(10)
        .background(Theme.hudFill.opacity(0.94),in:RoundedRectangle(cornerRadius:10))
        .accessibilityElement(children:.combine)
    }
}

private struct TerrainPad: View {
    let document: StudioDocument
    let colors: [SIMD3<Float>]
    let brush: BrushKind
    let radius: Double
    let strength: Double
    @Environment(\.undoManager) private var undo
    @State private var path = [SIMD2<Double>]()
    @State private var cursor: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let side = max(1,min(geometry.size.width,geometry.size.height) - 24)
            let n = Int(sqrt(Double(colors.count)))
            ZStack {
                Canvas { context,size in
                    let step = size.width / Double(max(1,n))
                    for (i,rgb) in colors.enumerated() {
                        let bounds = CGRect(x:Double(i % n)*step, y:Double(i / n)*step, width:step+0.5, height:step+0.5)
                        let color = Color(red:Double(rgb.x),green:Double(rgb.y),blue:Double(rgb.z))
                        context.fill(Path(bounds),with:.color(color))
                    }
                }
                Canvas { context,size in
                    let r = radius * size.width
                    if let first = path.first {
                        var trace = Path()
                        trace.move(to:CGPoint(x:first.x*size.width,y:first.y*size.width))
                        for v in path { trace.addLine(to:CGPoint(x:v.x*size.width,y:v.y*size.width)) }
                        context.stroke(trace,with:.color(.white.opacity(0.3)),
                                       style:StrokeStyle(lineWidth:2*r,lineCap:.round,lineJoin:.round))
                    }
                    if let cursor {
                        let rect = CGRect(x:cursor.x-r,y:cursor.y-r,width:r*2,height:r*2)
                        context.stroke(Path(ellipseIn:rect),with:.color(.white),lineWidth:1.5)
                    }
                }
            }
            .frame(width:side,height:side)
            .clipped()
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): cursor = location
                case .ended: cursor = nil
                }
            }
            .gesture(DragGesture(minimumDistance:0).onChanged { event in
                let next = SIMD2<Double>(min(1,max(0,event.location.x/side)),min(1,max(0,event.location.y/side)))
                if let previous = path.last, hypot(previous.x-next.x,previous.y-next.y) < 0.006 { return }
                if path.count < 256 { path.append(next) }
            }.onEnded { _ in
                defer { path.removeAll(keepingCapacity:true) }
                guard !path.isEmpty else { return }
                add(path)
            })
            .accessibilityLabel(String(format:NSLocalizedString("Terrain map, %@ tool",comment:"Active brush"),NSLocalizedString(brush.rawValue,comment:"Brush")))
            .accessibilityAction(named:"Apply brush at centre") { add([SIMD2(0.5,0.5)]) }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private func add(_ points: [SIMD2<Double>]) {
        document.addBrush(BrushLayer(kind:brush,path:points,radius:radius,strength:strength),undo:undo)
    }
}

private struct CoordinateBrush: View {
    let document: StudioDocument
    @Binding var brush: BrushKind
    @State var radius: Double
    @State var strength: Double
    @State private var x = 0.5
    @State private var z = 0.5
    @State private var endX = 0.75
    @State private var endZ = 0.75
    @Environment(\.dismiss) private var dismiss
    @Environment(\.undoManager) private var undo
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text("Apply brush at coordinates").font(.headline)
            Text("Use a fraction of the map width. The upper-left corner is (0, 0).").foregroundStyle(.secondary)
            Form {
                Picker("Tool",selection:$brush) {
                    ForEach(BrushKind.allCases,id:\.self) { kind in Text(LocalizedStringKey(kind.rawValue)).tag(kind) }
                }
                TextField("X",value:$x,format:.number)
                TextField("Z",value:$z,format:.number)
                if brush == .ramp {
                    TextField("End X",value:$endX,format:.number)
                    TextField("End Z",value:$endZ,format:.number)
                }
                TextField("Radius (0.01–0.2)",value:$radius,format:.number)
                TextField("Strength (0.05–1)",value:$strength,format:.number)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    var points = [SIMD2(x,z)]
                    if brush == .ramp { points.append(SIMD2(endX,endZ)) }
                    let layer = BrushLayer(kind:brush,path:points,radius:radius,strength:strength)
                    document.addBrush(layer,undo:undo)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(![x,z,endX,endZ].allSatisfy { (0...1).contains($0) } ||
                          !(0.01...0.2).contains(radius) || !(0.05...1).contains(strength) ||
                          (document.project.brushes?.count ?? 0) >= 256)
            }
        }.padding(20).frame(width:370)
    }
}
