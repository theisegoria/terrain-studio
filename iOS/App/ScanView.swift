import SwiftUI
import CompanionFormat

/// A grid image drawn with hard cell edges.
struct GridImage: View {
    let image: CGImage?

    var body: some View {
        if let image {
            Image(decorative: image, scale: 1).interpolation(.none).resizable().aspectRatio(1, contentMode: .fit)
        } else {
            Rectangle().fill(Color(white: 0.09)).aspectRatio(1, contentMode: .fit)
        }
    }
}

struct ScanView: View {
    let plan: ScanPlan
    let replayRate: Double
    @Environment(ScanStore.self) private var store
    @Environment(ScanSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var controller: ScanController?
    @State private var setupProblem: String?
    @State private var notes = ""
    @State private var confirmCancel = false

    private var inProgress: Bool {
        guard let phase = controller?.phase else { return false }
        return phase == .scanning || phase == .finishing || phase == .review
    }

    var body: some View {
        Group {
            if let controller {
                switch controller.phase {
                case .aiming, .scanning, .finishing: live(controller)
                case .review, .saved: FinishView(controller: controller, notes: $notes) { dismiss() }
                }
            } else if let setupProblem {
                ContentUnavailableView("Cannot start", systemImage: "exclamationmark.triangle", description: Text(setupProblem))
            } else {
                ProgressView()
            }
        }
        .navigationTitle(plan.mode == .field ? "Field scan" : "Patch scan")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard controller == nil else { return }
            do {
                let source: any ScanSource
                var options = settings.options
                if let name = plan.replay, let folder = ReplayScanSource.folder() {
                    let replay = try ReplayScanSource(name: name, folder: folder, framesPerSecond: replayRate)
                    options = replay.recording.options
                    source = replay
                } else {
                    source = ARKitScanSource()
                }
                let made = ScanController(plan: plan, source: source, options: options,
                                          recordColour: settings.recordColour, recordingsFolder: store.recordingsFolder)
                controller = made
                await made.run()
            } catch { setupProblem = error.localizedDescription }
        }
        // Leaving the screen ends the scan, so the tab bar is hidden and going
        // back during a scan asks first.
        .toolbar(.hidden, for: .tabBar)
        .navigationBarBackButtonHidden(inProgress)
        .toolbar {
            if inProgress {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { confirmCancel = true }.accessibilityIdentifier("cancelScan")
                }
            }
        }
        .confirmationDialog("Discard this scan? What has been scanned so far will be lost.",
                            isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Discard scan", role: .destructive) { dismiss() }
            Button("Keep scanning", role: .cancel) {}
        }
        .onDisappear { controller?.discard() }
    }

    @ViewBuilder
    private func live(_ controller: ScanController) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                ZStack {
                    Color.black
                    if let camera = controller.camera {
                        Image(decorative: camera, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    }
                    if let depth = controller.depthImage {
                        Image(decorative: depth, scale: 1).interpolation(.none).resizable().aspectRatio(contentMode: .fit)
                            .accessibilityLabel("Depth overlay")
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .topLeading) { trackingBadge(controller.tracking).padding(8) }

                GridImage(image: controller.map)
                    .overlay { GeometryReader { MapOverlay(controller: controller, size: $0.size) } }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Top-down coverage map")

                if controller.phase == .aiming { aiming(controller) } else { progress(controller) }
                if let problem = controller.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .padding()
        }
    }

    private func trackingBadge(_ tracking: TrackingQuality) -> some View {
        let text: String
        switch tracking {
        case .normal: text = "Tracking"
        case .limited(let reason): text = reason
        case .unavailable: text = "Waiting for tracking"
        }
        return Text(text).font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 4)
            .background(.thinMaterial, in: Capsule())
    }

    @ViewBuilder
    private func aiming(_ controller: ScanController) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if plan.mode == .field {
                Text("Put a marker on the ground at the south-west corner of the square. Stand on it, hold the phone in landscape aimed at the ground about three metres ahead, and face along the first pass.")
                Label("A field walk runs the phone warm and uses a lot of battery. Start well charged.",
                      systemImage: "battery.50")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Hold the phone about a metre above the middle of the patch, aimed down at it, then start and sweep slowly over the whole patch.")
            }
            Button {
                Task { await controller.setStartMarker() }
            } label: {
                Text(controller.plan.replay == nil ? "Set start marker" : "Start replay").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(!controller.hasFrame || controller.tracking != .normal)
            .accessibilityIdentifier("startMarker")
        }
    }

    @ViewBuilder
    private func progress(_ controller: ScanController) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                stat("Coverage", String(format: "%.0f%%", controller.coverage * 100)).accessibilityIdentifier("coverage")
                stat("Walked", String(format: "%.0f m", controller.distanceM))
                stat("Frames", "\(controller.frames)")
            }
            if let guide = controller.guide, let plan = controller.passPlan {
                let side = guide.offsetM >= 0 ? "east" : "west"
                Text("Pass \(guide.pass + 1) of \(plan.columns.count), heading \(guide.northbound ? "north" : "south"). "
                    + String(format: "%.1f m %@ of the line.", abs(guide.offsetM), side))
                    .font(.callout)
                ProgressView(value: guide.progress)
            }
            ForEach(controller.warnings, id: \.self) { Label($0, systemImage: "thermometer.high").foregroundStyle(.orange) }
            if controller.replayFinished {
                Label("Replay finished", systemImage: "checkmark.circle").accessibilityIdentifier("replayFinished")
            }
            if plan.mode == .field {
                if let loop = controller.loopClosure {
                    Label(String(format: "Back at start: %.2f m sideways, %.2f m in height", loop.horizontal, loop.vertical),
                          systemImage: loop.acceptable ? "checkmark.seal" : "exclamationmark.triangle")
                        .foregroundStyle(loop.acceptable ? Color.primary : Color.orange)
                        .accessibilityIdentifier("loopClosure")
                }
                Button("I am back on the start marker") { controller.markReturn() }
                    .buttonStyle(.bordered).accessibilityIdentifier("markReturn")
            }
            Button {
                Task { await controller.finish() }
            } label: {
                Text(controller.phase == .finishing ? "Building the height map…" : "Finish").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(controller.phase == .finishing || controller.frames == 0)
            .accessibilityIdentifier("finish")
        }
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Pass lines and the walker's position over the coverage map.
struct MapOverlay: View {
    let controller: ScanController
    let size: CGSize

    var body: some View {
        Canvas { context, _ in
            guard let placement = controller.placement else { return }
            let scale = size.width / CGFloat(placement.side)
            func point(_ column: Double, _ row: Double) -> CGPoint {
                CGPoint(x: (column + 0.5) * scale, y: (row + 0.5) * scale)
            }
            if let plan = controller.passPlan {
                for (index, column) in plan.columns.enumerated() {
                    var line = Path()
                    line.move(to: point(column, 0))
                    line.addLine(to: point(column, Double(placement.side - 1)))
                    let current = controller.guide?.pass == index
                    context.stroke(line, with: .color(.white.opacity(current ? 0.9 : 0.25)), lineWidth: current ? 2 : 1)
                }
            }
            if let position = controller.position {
                let centre = point(position.x, position.y)
                // Heading 0 is grid north, which is up on the map.
                let nose = CGPoint(x: centre.x - sin(controller.heading) * 12, y: centre.y - cos(controller.heading) * 12)
                var arrow = Path()
                arrow.move(to: centre)
                arrow.addLine(to: nose)
                context.stroke(arrow, with: .color(.yellow), lineWidth: 3)
                context.fill(Path(ellipseIn: CGRect(x: centre.x - 4, y: centre.y - 4, width: 8, height: 8)),
                             with: .color(.yellow))
            }
        }
        .allowsHitTesting(false)
    }
}

struct FinishView: View {
    let controller: ScanController
    @Binding var notes: String
    let close: () -> Void
    @Environment(ScanStore.self) private var store
    @State private var sharing: StoredScan?
    @State private var confirmPhotoRemoval = false
    @State private var photoEncodingFailed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GridImage(image: controller.shaded).clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Shaded height map. Blue cells were filled from their neighbours.")
                if let outcome = controller.outcome, let raster = controller.reviewRaster {
                    LabeledContent("Coverage", value: String(format: "%.1f%% measured", raster.coverageFraction * 100))
                        .accessibilityIdentifier("finalCoverage")
                    LabeledContent("Filled holes", value: "\(raster.filledCells) of \(raster.coverage.count) cells")
                    LabeledContent("Height range", value: String(format: "%.2f m",
                                                                 (raster.height.max() ?? 0) - (raster.height.min() ?? 0)))
                    LabeledContent("Depth points", value: "\(outcome.pointCount)")
                    if let fill = outcome.slopeFill, controller.phase == .review {
                        Toggle("Follow local slopes in gaps", isOn: Binding(
                            get: { controller.followsSlopes }, set: { controller.followSlopes($0) }))
                            .disabled(controller.correcting)
                            .accessibilityIdentifier("slopeFill")
                        Text("Use the surrounding slope for \(fill.cells) of \(raster.filledCells) filled cells. The largest change is \((fill.largestChangeM * 100).formatted(.number.precision(.fractionLength(1)))) cm. Blue cells remain estimates.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if let fill = outcome.slopeFill, controller.followsSlopes {
                        LabeledContent("Filled along slopes", value: "\(fill.cells) cells")
                    }
                }
                loop
                correction
                if controller.phase == .review {
                    TextField("Notes (optional)", text: $notes, axis: .vertical)
                        .lineLimit(1...5)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("scanNotes")
                    Button {
                        photoEncodingFailed = controller.save(notes: notes, to: store) == .photoUnavailable
                    } label: { Text("Save to library").frame(maxWidth: .infinity) }
                        .disabled(controller.correcting)
                        .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("save")
                        .confirmationDialog("The photo could not be encoded.", isPresented: $photoEncodingFailed,
                                            titleVisibility: .visible) {
                            Button("Save without photo", role: .destructive) {
                                controller.save(notes: notes, to: store, omitPhoto: true)
                            }
                            Button("Keep reviewing", role: .cancel) {}
                        } message: {
                            Text("Keep reviewing to try again, or save the map and notes without the photo.")
                        }
                    Button("Discard and scan again", role: .destructive, action: close)
                        .frame(maxWidth: .infinity).accessibilityIdentifier("discard")
                } else if let url = controller.savedURL {
                    Label("Saved as \(url.deletingPathExtension().lastPathComponent)", systemImage: "checkmark.circle.fill")
                        .accessibilityIdentifier("saved")
                    if let saved = controller.savedScan {
                        Button { sharing = saved } label: {
                            Label("Send to the Mac", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .accessibilityIdentifier("shareSaved")
                        Text("AirDrop it or save it to Files, then run terrain-studio import-scan on the Mac.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Reopen the saved scan in the Library to share it.")
                    }
                    Button("Done", action: close).frame(maxWidth: .infinity).accessibilityIdentifier("done")
                }
                if let problem = controller.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .padding()
        }
        .sheet(item: $sharing) { ScanShareSheet(scan: $0) }
    }

    @ViewBuilder
    private var correction: some View {
        if controller.incompleteWalk {
            Label("The depth recording is incomplete. The full map is available, but this walk cannot be replayed or stitched.",
                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                .accessibilityIdentifier("incompleteWalk")
        }
        if controller.driftCorrected {
            Label("Drift corrected: the loop-closure error was spread back along the walk.",
                  systemImage: "arrow.triangle.2.circlepath").accessibilityIdentifier("driftCorrected")
            if controller.phase == .review {
                if controller.correctionOmittedPhoto {
                    Text("This corrected map will save without a photo. Undo to restore the original map and photo.")
                        .font(.footnote)
                }
                Button("Undo drift correction") { controller.undoDriftCorrection() }
                    .accessibilityIdentifier("undoDriftCorrection")
            }
        } else if controller.canCorrectDrift {
            Button {
                if controller.correctionRemovesPhoto {
                    confirmPhotoRemoval = true
                } else {
                    Task { await controller.correctDrift() }
                }
            } label: {
                Label(controller.correcting ? "Rebuilding the map…" : "Correct drift",
                      systemImage: "arrow.triangle.2.circlepath").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large).disabled(controller.correcting)
            .accessibilityIdentifier("correctDrift")
            .confirmationDialog("Correct drift without the photo?", isPresented: $confirmPhotoRemoval,
                                titleVisibility: .visible) {
                Button("Correct without photo", role: .destructive) {
                    Task { await controller.correctDrift(allowPhotoOmission: true) }
                }
                Button("Keep original", role: .cancel) {}
            } message: {
                Text("Moving the terrain sideways would misalign the photo. You can undo the correction until you save.")
            }
        }
    }

    @ViewBuilder
    private var loop: some View {
        if controller.plan.mode == .field {
            if let loop = controller.loopClosure {
                LabeledContent("Loop closure", value: String(format: "%.2f m sideways, %.2f m in height",
                                                             loop.horizontal, loop.vertical))
                    .accessibilityIdentifier("finalLoopClosure")
                if !loop.acceptable {
                    Label("The height changed by more than 0.3 m between leaving and returning. Tracking drifted, so the map is bent by about that much. Walk it again, or save it knowing that.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            } else {
                Label("No return to the start marker was recorded, so drift over this walk is unknown.",
                      systemImage: "questionmark.circle")
                    .foregroundStyle(.secondary).accessibilityIdentifier("noLoopClosure")
            }
        }
    }
}
