import SwiftUI
import UIKit
import CompanionFormat

struct LibraryView: View {
    @Environment(ScanStore.self) private var store
    @State private var sharing: StoredScan?

    var body: some View {
        List {
            if let problem = store.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            ForEach(store.scans) { scan in
                NavigationLink(value: scan) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(scan.name).font(.headline)
                        Text(summary(scan)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("scanRow")
                .swipeActions(edge: .leading) {
                    Button("Send", systemImage: "square.and.arrow.up") { sharing = scan }.tint(.accentColor)
                }
                .swipeActions(edge: .trailing) {
                    Button("Delete", role: .destructive) { Task { await store.delete(scan) } }
                        .disabled(store.deleting)
                }
            }
        }
        .overlay {
            if store.scans.isEmpty && store.problem == nil {
                ContentUnavailableView("No scans yet", systemImage: "square.stack",
                                       description: Text("Scans you save appear here, newest first."))
            }
        }
        .navigationTitle("Library")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink("Macs") { MacsScreen() }.accessibilityIdentifier("macs")
            }
        }
        .navigationDestination(for: StoredScan.self) { ScanDetailView(scan: $0) }
        .sheet(item: $sharing) { ScanShareSheet(scan: $0) }
        .onAppear { store.reload() }
    }

    private func summary(_ scan: StoredScan) -> String {
        var parts = [scan.mode == .field ? "Field \(scan.side - 1) m" : String(format: "Patch %.2f m", Double(scan.side - 1) * scan.cellM)]
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(scan.bytes), countStyle: .file))
        if let duration = scan.durationS {
            parts.append(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
        }
        parts.append(String(format: "%.0f%% measured", scan.coverage * 100))
        return parts.joined(separator: " · ")
    }
}

/// Prepare a protected snapshot off the main actor. The sheet owns it until
/// the activity completes or the user cancels, including a swipe to dismiss.
struct ScanShareSheet: View {
    let scan: StoredScan
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: SharedScan?
    @State private var problem: String?

    var body: some View {
        Group {
            if let snapshot {
                Activities(snapshot: snapshot)
            } else if let problem {
                ContentUnavailableView {
                    Label("Cannot share this scan", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Close") { dismiss() }
                }
            } else {
                VStack {
                    ProgressView("Checking capture files…")
                    Button("Cancel", role: .cancel) { dismiss() }
                }
            }
        }
        .task {
            do { snapshot = try await scan.prepareShare() }
            catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
    }

    private struct Activities: UIViewControllerRepresentable {
        let snapshot: SharedScan
        @Environment(\.dismiss) private var dismiss

        func makeUIViewController(context: Context) -> UIActivityViewController {
            let controller = UIActivityViewController(activityItems: [snapshot.url], applicationActivities: nil)
            controller.completionWithItemsHandler = { _, _, _, _ in dismiss() }
            return controller
        }

        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
}

struct ScanDetailView: View {
    let scan: StoredScan
    @Environment(ScanStore.self) private var store
    @State private var capture: GroundScan.Capture?
    @State private var reviewed: StoredScan?
    @State private var image: CGImage?
    @State private var problem: String?
    @State private var stitching = false
    @State private var stitched: String?
    @State private var sharing: StoredScan?

    private func stitch(_ selected: StoredScan, with partner: StoredScan) {
        stitching = true
        Task {
            do {
                stitched = try await store.stitch(selected, with: partner).deletingPathExtension().lastPathComponent
                problem = nil
            } catch { problem = error.localizedDescription }
            stitching = false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GridImage(image: image).clipShape(RoundedRectangle(cornerRadius: 12))
                if let capture, let scan = reviewed {
                    let studio = capture.manifest.studio
                    LabeledContent("Grid", value: "\(studio.side) × \(studio.side) at \(String(format: "%g", studio.cellM)) m")
                    LabeledContent("Coverage", value: String(format: "%.1f%% measured, %d filled",
                                                             capture.raster.coverageFraction * 100, studio.filledCells))
                    if let loop = studio.loopClosureM {
                        LabeledContent("Loop closure", value: String(format: "%.2f m sideways, %.2f m in height",
                                                                     loop.horizontal, loop.vertical))
                    }
                    if let notes = capture.manifest.notes { LabeledContent("Notes", value: notes) }
                    NavigationLink {
                        MacsScreen(capture: scan)
                    } label: {
                        Label("Send to Mac", systemImage: "paperplane").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("local-send")
                    Button { sharing = scan } label: {
                        Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered).controlSize(.large).accessibilityIdentifier("send")
                    if studio.mode == .field {
                        NavigationLink {
                            PuddlesView(scan: scan, capture: capture)
                        } label: {
                            Label(capture.puddles == nil ? "Mark puddles after rain" : "Edit puddle outlines",
                                  systemImage: "drop").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered).controlSize(.large).accessibilityIdentifier("puddles")
                    }
                }
                let partners = reviewed.map { store.stitchPartners(for: $0) } ?? []
                if let scan = reviewed, !partners.isEmpty {
                    Menu {
                        ForEach(partners) { partner in
                            Button(partner.name) { stitch(scan, with: partner) }
                        }
                    } label: {
                        Label(stitching ? "Stitching…" : "Stitch with another walk", systemImage: "square.split.2x1")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered).controlSize(.large).disabled(stitching).accessibilityIdentifier("stitch")
                    Text("For two walks of the same square that started on the same marker facing the same way and share a strip. The result is saved as a new scan.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let stitched {
                    Label("Saved as \(stitched)", systemImage: "checkmark.circle.fill").accessibilityIdentifier("stitched")
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .padding()
        }
        .navigationTitle(scan.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $sharing) { ScanShareSheet(scan: $0) }
        .task(id: store.scans) { load() }
    }

    private func load() {
        // Opening a scan checks every file against the hashes in its manifest.
        do {
            guard let current = store.scans.first(where: { $0.url == scan.url && $0.captureId == scan.captureId }) else {
                throw CaptureError("This scan changed. Reopen it in the Library.")
            }
            let capture = try current.read()
            reviewed = current
            self.capture = capture
            image = MapImage.image(width: capture.raster.side, height: capture.raster.side,
                                   rgba: MapImage.shaded(capture.raster))
            problem = nil
        } catch {
            reviewed = nil
            capture = nil
            image = nil
            problem = error.localizedDescription
        }
    }
}

/// Tap around each wet area on the map to outline it. The outlines are saved
/// in the scan, and the Mac compares them with the studio's settled water.
struct PuddlesView: View {
    let scan: StoredScan
    let capture: GroundScan.Capture
    @Environment(ScanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var outlines: [[SIMD2<Double>]] = []
    @State private var current: [SIMD2<Double>] = []
    @State private var background: CGImage?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                let side = min(geometry.size.width, geometry.size.height)
                let scale = side / CGFloat(capture.raster.side)
                ZStack(alignment: .topLeading) {
                    GridImage(image: background)
                    Canvas { context, _ in
                        func point(_ p: SIMD2<Double>) -> CGPoint { CGPoint(x: (p.x + 0.5) * scale, y: (p.y + 0.5) * scale) }
                        for ring in outlines {
                            var path = Path()
                            path.addLines(ring.map(point))
                            path.closeSubpath()
                            context.fill(path, with: .color(.blue.opacity(0.35)))
                            context.stroke(path, with: .color(.blue), lineWidth: 2)
                        }
                        var open = Path()
                        open.addLines(current.map(point))
                        context.stroke(open, with: .color(.yellow), lineWidth: 2)
                        for p in current {
                            let c = point(p)
                            context.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(.yellow))
                        }
                    }
                    .allowsHitTesting(false)
                }
                .frame(width: side, height: side)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    let limit = Double(capture.raster.side) - 0.5
                    current.append(SIMD2(min(limit, max(-0.5, location.x / scale - 0.5)),
                                         min(limit, max(-0.5, location.y / scale - 0.5))))
                }
                .accessibilityIdentifier("puddleMap")
                .accessibilityLabel("Map. Tap around a wet area to outline it.")
            }
            .aspectRatio(1, contentMode: .fit)
            Text("\(outlines.count) outlined, \(wetCells) wet cells. Tap around a puddle, then close the outline.")
                .font(.callout).accessibilityIdentifier("puddleCount")
            HStack {
                Button("Close outline") {
                    outlines.append(current)
                    current = []
                }
                .disabled(current.count < 3).accessibilityIdentifier("closeOutline")
                Button("Undo") {
                    if current.isEmpty { _ = outlines.popLast() } else { current.removeLast() }
                }
                .disabled(current.isEmpty && outlines.isEmpty)
                Button("Clear", role: .destructive) {
                    outlines = []
                    current = []
                }
            }
            .buttonStyle(.bordered)
            Button {
                do {
                    try store.setPuddles(PuddleOutlines(outlines: outlines), for: scan)
                    dismiss()
                } catch { problem = error.localizedDescription }
            } label: { Text("Save outlines").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!current.isEmpty).accessibilityIdentifier("savePuddles")
            if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
        }
        .padding()
        .navigationTitle("Puddles")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            outlines = capture.puddles?.outlines ?? []
            // The orthophoto shows the ground as it looked; without one, use the shaded heights.
            if let file = capture.manifest.file(role: GroundScan.Role.image),
               let data = try? Data(contentsOf: scan.url.appendingPathComponent(file.path)),
               CaptureBundle.sha256(data) == file.sha256,
               let photo = MapImage.decode(data) {
                background = photo
            } else {
                background = MapImage.image(width: capture.raster.side, height: capture.raster.side,
                                            rgba: MapImage.shaded(capture.raster))
            }
        }
    }

    private var wetCells: Int {
        PuddleOutlines(outlines: outlines).mask(side: capture.raster.side).count { $0 }
    }
}
