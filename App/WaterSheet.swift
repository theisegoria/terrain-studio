import SwiftUI
import StudioKit
import UniformTypeIdentifiers

struct GridOriginControls: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var reference = GridReference()
    @State private var rotation = 0.0
    @State private var zone = 0
    @State private var southern = false

    /// The optional transform is saved only when it differs from a north-up grid with no zone.
    private var edited: GridReference {
        var next = reference
        next.transform = rotation == 0 && zone == 0 ? nil
            : GridTransform(rotationDeg:rotation == 0 ? nil : rotation,utmZone:zone == 0 ? nil : zone,
                southern:zone == 0 ? nil : southern)
        return next
    }

    private func update(_ value:GridReference?) {
        var next = document.project
        next.gridReference = value
        document.change(next,undo:undo,name:NSLocalizedString("Grid origin",comment:"Project change"))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            Text("Fixed 1 m grid · centimetre heights").font(.headline)
            DisclosureGroup("Grid origin") {
                VStack(alignment:.leading,spacing:6) {
                    Text("Optional projected metres. These coordinates are included in exports.")
                        .font(.caption).foregroundStyle(.secondary)
                    Group {
                        TextField("Easting",value:$reference.eastingM,format:.number)
                        TextField("Northing",value:$reference.northingM,format:.number)
                        TextField("Elevation datum",value:$reference.datumM,format:.number)
                        TextField("Grid north bearing (degrees)",value:$rotation,format:.number)
                    }.textFieldStyle(.roundedBorder)
                    Stepper(value:$zone,in:0...60) {
                        if zone == 0 { Text("No UTM zone") } else { Text("UTM zone \(zone)") }
                    }
                    Toggle("Southern hemisphere",isOn:$southern).disabled(zone == 0)
                    Text("The bearing turns grid north clockwise from projected north. A WGS 84 UTM zone adds latitude and longitude. No datum shift or geoid model is applied.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    HStack {
                        Button("Apply") { update(edited) }
                            .disabled(abs(reference.eastingM)>1e9 || abs(reference.northingM)>1e9
                                || abs(reference.datumM)>1e6 || !(abs(rotation) < 360)
                                || document.project.gridReference == edited)
                        Button("Clear origin") { update(nil) }.disabled(document.project.gridReference == nil)
                    }
                }.padding(.top,6)
            }
        }.onChange(of:document.project.gridReference,initial:true) { _,value in
            reference = value ?? GridReference()
            reference.transform = nil
            rotation = value?.transform?.rotationDeg ?? 0
            zone = value?.transform?.utmZone ?? 0
            southern = value?.transform?.southern ?? false
        }
    }
}

private enum WaterAction: Sendable {
    case restart, select, cut(Int), advance, resume(URL), rates(WaterCellRates), clearRates, levelPools, settle
}

/// A snapshot keeps the exported terrain. Only a session file can resume the solver.
struct WaterSaveState {
    enum Exit { case close, open }
    private(set) var exit = Exit.close
    private(set) var unsaved = false
    private(set) var sessionSaved = false
    private(set) var snapshotSaved = false
    var asking = false

    mutating func changed(unsaved: Bool = true) {
        self.unsaved = unsaved
        sessionSaved = false
        snapshotSaved = false
    }

    mutating func exportedSnapshot() {
        snapshotSaved = true
    }

    mutating func savedSession() {
        sessionSaved = true
        unsaved = false
    }

    mutating func requestExit(_ request: Exit) {
        exit = request
        asking = unsaved
    }
}

/// All edits, reads and exports are serialized on the same owner of the C state.
private actor WaterWorker {
    private var session: WaterSession?

    func apply(_ action:WaterAction,project:Project,rain:Int,x:Int,z:Int) throws -> WaterFrame {
        if case .restart = action {
            let next = try WaterSession(project:project,rainMM:rain)
            try next.setCellRates(session?.cellRates ?? [])
            session = next
        }
        if case .resume(let url) = action {
            // A rejected file leaves the current session in place.
            session = try WaterSession(project:project,resuming:Data(contentsOf:url))
        }
        guard let session else { throw StudioError("Reset to start the water simulation.") }
        switch action {
        case .cut(let amount): try session.dig(x:x,z:z,centimetres:amount)
        case .advance: try session.step()
        case .levelPools: try session.levelStillPools()
        case .settle: try session.settleWater()
        case .rates(let cell):
            try session.setCellRates(session.cellRates.filter { $0.id != cell.id } + [cell])
        case .clearRates: try session.setCellRates([])
        case .restart,.select,.resume: break
        }
        return try session.frame(x:x,z:z)
    }

    func save(to url:URL) throws {
        guard let session else { throw StudioError("Reset to start the water simulation.") }
        try session.export(to:url,replacing:true)
    }

    func saveSession(to url:URL) throws {
        guard let session else { throw StudioError("Reset to start the water simulation.") }
        try session.saved().write(to:url,options:.atomic)
    }
}

struct WaterSheet: View {
    let project: Project
    @Environment(\.dismiss) private var dismiss
    @State private var worker = WaterWorker()
    @State private var frame: WaterFrame?
    @State private var preview: CGImage?
    @State private var x: Int
    @State private var z: Int
    @State private var rain: Int
    @State private var cut = 40
    @State private var running = false
    @State private var busy = false
    @State private var message: String?
    @State private var saves = WaterSaveState()
    @State private var editingRates: WaterCellRates?

    init(project: Project) {
        self.project = project
        let middle = 1 << (Int(project["power"])-1)
        _x = State(initialValue:middle)
        _z = State(initialValue:middle)
        _rain = State(initialValue:Int(project["waterRain"]))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("Dig and flow").font(.title2.bold())
            Text("Start from the drainage solve. Digs affect this session only. Export a snapshot to keep the result, or save the session to continue it later.")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if let frame {
                HStack(alignment:.top,spacing:22) {
                    map(frame)
                    ScrollView {
                        controls(frame).frame(maxWidth:.infinity,alignment:.leading).padding(4)
                    }.frame(height:465)
                }
                Divider()
                HStack {
                    Button("Reset") { Task { await apply(.restart) } }.disabled(busy || running)
                    if busy && !running { ProgressView().controlSize(.small) }
                    Button("Open session…") { leave(.open) }.disabled(busy || running)
                    Button("Save session…") { saveSession() }.disabled(busy || running)
                    if saves.snapshotSaved { Text("Snapshot saved").foregroundStyle(.secondary) }
                    if saves.sessionSaved { Text("Session saved").foregroundStyle(.secondary) }
                    Spacer()
                    Button("Export snapshot…",action:export).disabled(busy || running)
                    Button("Done") { leave(.close) }.keyboardShortcut(.cancelAction).disabled(busy)
                }
            } else if busy {
                ProgressView().frame(maxWidth:.infinity,minHeight:180)
            } else {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let message { Text(message).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true) }
        }
        .padding(24).frame(width:724)
        .interactiveDismissDisabled(busy || saves.unsaved)
        .confirmationDialog("Save this session first?",isPresented:$saves.asking) {
            Button("Save…") { saveSession { finish() } }
            Button("Discard",role:.destructive) { finish() }
            Button("Cancel",role:.cancel) {}
        } message: {
            if saves.snapshotSaved {
                Text("The snapshot is saved. Save the session to resume the simulation later.")
            } else {
                Text("Your digs, water and local rates will be lost if you don’t save them.")
            }
        }
        .task { await apply(.restart) }
        .task(id:running) {
            while running && !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(50)) } catch { return }
                if running && !busy { await apply(.advance) }
            }
        }
    }

    private func map(_ frame:WaterFrame) -> some View {
        let edge = CGFloat(frame.width-1)
        let side: CGFloat = 320
        return VStack(alignment:.leading,spacing:8) {
            ZStack(alignment:.topLeading) {
                if let preview {
                    Image(decorative:preview,scale:1).resizable().interpolation(.none)
                }
                Canvas { context, _ in
                    for site in frame.ledger.cellRates ?? [] {
                        let point = CGPoint(x: CGFloat(site.x)/edge*side, y: CGFloat(site.z)/edge*side)
                        let dot = Path(ellipseIn: CGRect(x: point.x-4, y: point.y-4, width: 8, height: 8))
                        context.fill(dot, with: .color(.purple))
                        context.stroke(dot, with: .color(.white), lineWidth: 1)
                    }
                }.allowsHitTesting(false)
                Circle().stroke(.white,lineWidth:2).shadow(radius:2)
                    .frame(width:13,height:13)
                    .position(x:CGFloat(x)/edge*side,y:CGFloat(z)/edge*side)
            }
            .frame(width:side,height:side).contentShape(Rectangle())
            .onTapGesture { point in
                guard !busy && !running else { return }
                func cell(_ v:CGFloat) -> Int { min(frame.width-1,max(0,Int((v*edge/side).rounded()))) }
                select(cell(point.x),cell(point.y))
            }
            .accessibilityLabel("Water and protected areas")
            .help("Each pixel shows the deepest water outside exclusions. The readout is for the selected cell.")
            Text("Blue water · amber exclusion · green support · red cut")
                .font(.caption).foregroundStyle(.secondary)
            sourceControls(frame)
            if let p = frame.coordinate {
                Text(verbatim:String(format:"E %.2f   N %.2f   Y %.2f m",p.x,p.z,p.y))
                    .font(.caption.monospacedDigit()).textSelection(.enabled)
            }
            if let place = frame.place {
                Text(verbatim:String(format:"%.6f°, %.6f°",place.latitudeDeg,place.longitudeDeg))
                    .font(.caption.monospacedDigit()).textSelection(.enabled)
                    .accessibilityLabel("Latitude and longitude")
            }
        }.frame(width:side,alignment:.leading)
    }

    @ViewBuilder private func sourceControls(_ frame: WaterFrame) -> some View {
        let cells = frame.ledger.cellRates ?? []
        let selected = cells.first { $0.x == x && $0.z == z }
        let editable = frame.ledger.ticks == 0 && frame.ledger.rainMM == rain
        HStack {
            Button("Cell rates…") {
                editingRates = selected ?? WaterCellRates(x: x, z: z)
            }
            .disabled(!editable)
            .popover(item: $editingRates) { site in
                WaterRateEditor(site: site, width: frame.width, rain: rain) { changed in
                    editingRates = nil
                    Task { await apply(.rates(changed)) }
                }
            }
            if !cells.isEmpty {
                Menu {
                    ForEach(cells) { cell in
                        Button("X \(cell.x) · Z \(cell.z)") { select(cell.x, cell.z) }
                    }
                    Divider()
                    Button("Clear cell rates", role: .destructive) { Task { await apply(.clearRates) } }
                        .disabled(!editable)
                } label: {
                    Label("Local rates (\(cells.count))", systemImage: "circle.fill")
                        .foregroundStyle(.purple)
                }
            }
        }.disabled(busy || running)
        if let selected {
            Text("Rain \(selected.rainMM ?? frame.ledger.rainMM) · spring \(selected.springMM) · inflow \(selected.inflowMM) · evaporation \(selected.evaporationMM) mm/tick")
                .font(.caption).fixedSize(horizontal: false, vertical: true)
        }
        if !editable {
            Text("Reset keeps local rates and unlocks editing.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func controls(_ frame:WaterFrame) -> some View {
        let ledger = frame.ledger
        return VStack(alignment:.leading,spacing:8) {
            LabeledContent("Tick",value:"\(ledger.ticks) / 120  ·  \(ledger.ticks*50) ms")
            HStack {
                Button { running.toggle() } label: {
                    if running { Text("Pause") } else { Text("Run") }
                }.disabled(ledger.ticks >= 120 || (busy && !running))
                Button("Step") { Task { await apply(.advance) } }
                    .disabled(running || busy || ledger.ticks >= 120)
            }
            HStack {
                Button("Level still pools") { Task { await apply(.levelPools) } }
                    .help("Level settled water without changing the shoreline. Requires zero rain and no local rates.")
                Button("Settle water") { Task { await apply(.settle) } }
                    .help("Let water reach dry cells without advancing the clock. Requires zero rain and no local rates.")
            }.disabled(running || busy || rain != 0 || ledger.rainMM != 0 || ledger.cellRates != nil)
            Text("Settling may move the shoreline.").font(.caption).foregroundStyle(.secondary)
            if let report = frame.leveling {
                VStack(alignment:.leading,spacing:3) {
                    LabeledContent("Pools leveled",value:"\(report.leveled) · \(report.movedLitres) L")
                    if report.leveled > 0 {
                        LabeledContent("Peak spread",value:"\(report.spreadBeforeMM) → \(report.spreadAfterMM) mm")
                    }
                    LabeledContent("Already level",value:String(report.alreadyLevel))
                    LabeledContent("Still moving",value:String(report.moving))
                    LabeledContent("Shoreline or depth limit",value:String(report.constrained))
                }.font(.caption)
            } else if let report = frame.settling {
                VStack(alignment:.leading,spacing:3) {
                    if report.quiet {
                        Label("No further transfers",systemImage:"checkmark.circle")
                    } else {
                        Label("Cycle limit reached",systemImage:"clock").foregroundStyle(.orange)
                    }
                    LabeledContent("Cycles",value:"\(report.cycles) / \(report.cycleLimit)")
                    LabeledContent("Leveling",value:"\(report.leveledLitres) L")
                    LabeledContent("Edge transfers",value:"\(report.edgeLitres) L")
                    LabeledContent("Plateau transfers",value:"\(report.relayLitres) L")
                    if report.blockedEdges > 0 {
                        LabeledContent("Blocked by full cells",value:String(report.blockedEdges))
                            .foregroundStyle(.orange)
                    }
                }.font(.caption)
            }
            Stepper(value:$rain,in:0...10) { LabeledContent("Rain per tick",value:"\(rain) mm") }
                .disabled(busy || running)
            if ledger.rainMM != rain {
                Text("Reset to apply the new rain rate.").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Group {
                HStack {
                    Stepper("X \(x)",value:Binding(get:{ x },set:{ select($0,z) }),in:0...(frame.width-1))
                    Stepper("Z \(z)",value:Binding(get:{ z },set:{ select(x,$0) }),in:0...(frame.width-1))
                }
                LabeledContent("Ground",value:"\(frame.elevationCM) cm")
                LabeledContent("Water depth",value:"\(frame.depthMM) mm")
                Stepper(value:$cut,in:1...1000,step:1) { LabeledContent("Cut",value:"\(cut) cm") }
                Button("Dig here") { Task { await apply(.cut(cut)) } }
                    .disabled(frame.blocked || frame.elevationCM == 0 || ledger.digs >= 512)
                if frame.blocked {
                    Text("Protected ground or cave footprint").font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(busy || running)
            Divider()
            LabeledContent("Water",value:"\(ledger.waterL) L")
            LabeledContent("Supplied",value:"\(ledger.suppliedWaterL) L")
            LabeledContent("Evaporated",value:"\(ledger.evaporatedWaterL) L")
            LabeledContent("Drained",value:"\(ledger.drainedWaterL) L")
            LabeledContent("Excavated",value:"\(ledger.excavatedL) L")
            LabeledContent("Displaced",value:"\(ledger.displacedInstances) / \(ledger.initialInstances)")
        }.monospacedDigit()
    }

    private func select(_ column:Int,_ row:Int) {
        Task { await apply(.select,column:column,row:row) }
    }

    private func apply(_ action:WaterAction,column:Int? = nil,row:Int? = nil) async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let next = try await worker.apply(action,project:project,rain:rain,x:column ?? x,z:row ?? z)
            frame = next
            if let column, let row { x = column; z = row }
            switch action {
            case .select: break
            case .resume:
                rain = next.ledger.rainMM
                saves.changed(unsaved: false)
            // Reset keeps local rates, so rates that were never saved still count.
            case .restart: saves.changed(unsaved: saves.unsaved && next.ledger.cellRates != nil)
            default: saves.changed()
            }
            if next.ledger.ticks >= 120 { running = false }
            // Selection and rate markers are drawn above the image. Moving
            // them does not require packing the same pixels again.
            if preview != nil {
                switch action {
                case .select, .rates, .clearRates: return
                default: break
                }
            }
            var bytes = [UInt8]()
            bytes.reserveCapacity(next.colors.count*4)
            for c in next.colors {
                bytes.append(UInt8(clamping:Int(c.x*255)))
                bytes.append(UInt8(clamping:Int(c.y*255)))
                bytes.append(UInt8(clamping:Int(c.z*255)))
                bytes.append(255)
            }
            if let provider = CGDataProvider(data:Data(bytes) as CFData) {
                preview = CGImage(width:next.displayWidth,height:next.displayWidth,bitsPerComponent:8,
                    bitsPerPixel:32,bytesPerRow:4*next.displayWidth,space:CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent)
            }
        } catch is CancellationError {
            running = false
        } catch {
            message = error.localizedDescription
            running = false
        }
    }

    private func leave(_ request:WaterSaveState.Exit) {
        running = false
        saves.requestExit(request)
        if !saves.asking { finish() }
    }

    private func finish() {
        switch saves.exit {
        case .close: dismiss()
        case .open: openSession()
        }
    }

    private func openSession() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension:WaterSession.sessionExtension) ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await apply(.resume(url)) }
    }

    private func saveSession(then next: @escaping () -> Void = {}) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = project.name + "." + WaterSession.sessionExtension
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                try await worker.saveSession(to:url)
                saves.savedSession()
                next()
            } catch { message = error.localizedDescription }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = project.name + "-snapshot." + Engine.outputExtension
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                try await worker.save(to:url)
                saves.exportedSnapshot()
            } catch { message = error.localizedDescription }
        }
    }
}

/// Edit a single cell without changing the live simulation until Apply.
private struct WaterRateEditor: View {
    let site: WaterCellRates
    let width, rain: Int
    let commit: (WaterCellRates) -> Void
    @State private var spring: String
    @State private var evaporation: String
    @State private var inflow: String
    @State private var localRain: String
    @State private var overrideRain: Bool
    @Environment(\.dismiss) private var dismiss

    init(site: WaterCellRates, width: Int, rain: Int, commit: @escaping (WaterCellRates) -> Void) {
        self.site = site
        self.width = width
        self.rain = rain
        self.commit = commit
        _spring = State(initialValue: String(site.springMM))
        _evaporation = State(initialValue: String(site.evaporationMM))
        _inflow = State(initialValue: String(site.inflowMM))
        _localRain = State(initialValue: String(site.rainMM ?? rain))
        _overrideRain = State(initialValue: site.rainMM != nil)
    }

    private var draft: WaterCellRates? {
        guard let s = UInt16(spring), let e = UInt16(evaporation), let i = UInt16(inflow),
              let r = overrideRain ? UInt16(localRain) : UInt16(rain), r <= 10 else { return nil }
        var rates = WaterCellRates(x: site.x, z: site.z)
        rates.springMM = Int(s)
        rates.evaporationMM = Int(e)
        rates.inflowMM = Int(i)
        rates.rainMM = overrideRain ? Int(r) : nil
        return rates
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cell rates at X \(site.x), Z \(site.z)").font(.headline)
            Text("Use whole millimetres per tick. One millimetre here is one litre every 50 ms.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Spring", text: $spring)
                TextField("Evaporation limit", text: $evaporation)
                if site.isEdge(width: width) {
                    TextField("River inflow", text: $inflow)
                } else {
                    Text("Select an edge for river inflow.").foregroundStyle(.secondary)
                }
                Toggle("Override rain", isOn: $overrideRain)
                if overrideRain { TextField("Rain at this cell", text: $localRain) }
            }
            if draft == nil {
                Text("Use 0–10 for rain and 0–65535 for other rates.").foregroundStyle(.red)
            }
            HStack {
                Button("Clear") { commit(WaterCellRates(x: site.x, z: site.z)) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") { if let draft { commit(draft) } }
                    .keyboardShortcut(.defaultAction).disabled(draft == nil)
            }
        }.padding(18).frame(width: 334)
    }
}
