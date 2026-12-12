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
    @State private var mode = 0
    @State private var preview: StudioKit.Preview?
    @State private var revision = 0
    @State private var time = 0.25
    @State private var playing = false
    @State private var camera = Camera()
    @State private var dragStart: Camera?
    @State private var painting = false
    @State private var brush = BrushKind.raise
    @State private var radius = 0.055
    @State private var strength = 0.45
    @State private var inspector = true
    @State private var importing = false
    @State private var failure: String?
    @State private var rendererFailure: String?
    @State private var output: URL?
    @State private var exporting = false
    @State private var busy = false
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true

    private var request: Request { Request(project: document.project, mode: mode, time: time) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: Studio.symbol).foregroundStyle(Color.studio).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(document.project.name).font(.headline).lineLimit(1)
                    Text(document.project.inputName ?? Workspace.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Picker("Display", selection: $mode) {
                    ForEach(Engine.modes, id: \.self) { title in
                        Text(title).tag(Engine.modes.firstIndex(of: title) ?? 0)
                    }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            if painting, let preview {
                TerrainPad(document:document, colors:preview.mapColors, brush:brush, radius:radius, strength:strength)
            } else { stage }
            if let preview, !preview.curves.isEmpty {
                Signals(data: preview.curves, labels: preview.labels, time: $time)
                    .frame(height: 106).padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
            }
            statusBar
        }
        .inspector(isPresented: $inspector) {
            Controls(document: document, painting:$painting, brush:$brush, radius:$radius, strength:$strength)
                .inspectorColumnWidth(min: 245, ideal: 285, max: 380)
        }
        .toolbar {
            if !Engine.inputExtensions.isEmpty {
                Button("Import", systemImage: "square.and.arrow.down") { importing = true }
                    .help("Import " + Engine.inputExtensions.joined(separator: ", "))
                    .keyboardShortcut("i", modifiers: [.command, .shift])
            }
            Button(painting ? "View in 3D" : "Brushes", systemImage: painting ? "cube" : "paintbrush") {
                painting.toggle()
                if painting { inspector = true }
            }.keyboardShortcut("b", modifiers: [.command, .shift])
            Button("Reset Camera", systemImage: "viewfinder") { camera = Camera() }
                .keyboardShortcut("0", modifiers: .command)
            Button("Export", systemImage: "square.and.arrow.up", action: save)
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(exporting || failure != nil || preview == nil)
            Button("Inspector", systemImage: "sidebar.right") { inspector.toggle() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Engine.inputExtensions.map { UTType(filenameExtension: $0) ?? .data }) { result in
            do {
                let url = try result.get()
                Task { await load(url) }
            } catch { failure = error.localizedDescription }
        }
        .task(id: request) { await refresh(request) }
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                if !busy { time = (time + 0.01).truncatingRemainder(dividingBy: 1) }
            }
        }
        .tint(Color.studio)
    }

    private var stage: some View {
        ZStack {
            Color(white: 0.10)
            if let preview {
                Viewport(mesh: preview.mesh, revision: revision, camera: camera) { rendererFailure = $0 }
                    .accessibilityLabel("\(document.project.name), \(Engine.modes[mode])")
                    .gesture(DragGesture().onChanged { value in
                        let start = dragStart ?? camera
                        dragStart = start
                        camera.yaw = start.yaw + value.translation.width * 0.008
                        camera.pitch = max(-1.55, min(1.55, start.pitch + value.translation.height * 0.008))
                    }.onEnded { _ in dragStart = nil })
                    .onTapGesture(count: 2) { camera = Camera() }
            }
            if let issue = rendererFailure ?? failure {
                ContentUnavailableView("Preview unavailable", systemImage: "exclamationmark.triangle", description: Text(issue))
                    .preferredColorScheme(.dark)
            } else if preview == nil { ProgressView().controlSize(.large) }
        }
        .overlay(alignment: .topLeading) {
            if showMetrics, let preview, failure == nil {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(preview.metrics, id: \.0) { pair in
                        HStack(spacing: 12) {
                            Text(pair.0).foregroundStyle(.white.opacity(0.68))
                            Text(pair.1).monospacedDigit().foregroundStyle(.white)
                        }
                    }
                }
                .font(.caption).padding(12)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10)).padding(14).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if hints, preview != nil, failure == nil {
                Text("Drag to orbit  ·  Double-click to reset").font(.caption)
                    .foregroundStyle(.white.opacity(0.65)).padding(14).allowsHitTesting(false)
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if Workspace.animated {
                Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") { playing.toggle() }
                    .labelStyle(.iconOnly).keyboardShortcut(.space, modifiers: [])
                Slider(value: $time, in: 0...1) { Text("Playback") }.frame(maxWidth: 220)
                Text(time, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }
            if busy || exporting { ProgressView().controlSize(.small) }
            if exporting { Text("Exporting…") }
            else if let output {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
            }
            Spacer()
            if painting {
                Text("Drag on the map to add a layer").foregroundStyle(.secondary)
            } else {
            Image(systemName: "magnifyingglass")
            Slider(value: $camera.zoom, in: 0.35...3) { Text("Zoom") }.frame(width: 110)
            Text(camera.zoom, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(width: 42)
            }
        }.font(.callout).controlSize(.small).padding(.horizontal, 16).frame(height: 42)
    }

    private func refresh(_ input: Request) async {
        busy = true
        do {
            if !playing { try await Task.sleep(for: .milliseconds(65)) }
            let job = Task.detached(priority: .userInitiated) { try Engine.preview(input.project, mode: input.mode, time: input.time) }
            let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            preview = result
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
            let data = try await Task.detached {
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            }.value
            var next = document.project
            next.input = data
            next.inputName = url.lastPathComponent
            next.name = url.deletingPathExtension().lastPathComponent
            document.change(next, undo: undo, name: "Import")
        } catch { NSAlert(error: error).runModal() }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.project.name + "." + Engine.outputExtension
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let source = document.project
        exporting = true
        Task {
            defer { exporting = false }
            do {
                try await Task.detached(priority: .userInitiated) { try Engine.export(source, to: url) }.value
                output = url
            } catch { NSAlert(error: error).runModal() }
        }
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
            .accessibilityLabel("Terrain map, \(brush.rawValue) tool")
            .accessibilityAction(named:"Apply brush at centre") { add([SIMD2(0.5,0.5)]) }
            .frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private func add(_ points: [SIMD2<Double>]) {
        var project = document.project
        var layers = project.brushes ?? []
        guard layers.count < 256 else { return }
        layers.append(BrushLayer(kind:brush,path:points,radius:radius,strength:strength))
        project.brushes = layers
        document.change(project,undo:undo,name:brush.rawValue)
    }
}
