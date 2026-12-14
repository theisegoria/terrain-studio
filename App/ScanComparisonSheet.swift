import CompanionFormat
import StudioKit
import SwiftUI
import UniformTypeIdentifiers

private enum ScanSource: Equatable, Sendable {
    case linked(HistoryReference, URL)
    case file(URL)

    var label: String {
        switch self {
        case .file(let url): url.lastPathComponent
        case .linked(let link, _): link.path
        }
    }
}

private struct ScanOptions: Equatable, Sendable {
    var source: ScanSource?
    var crop = false
    var column = 0
    var row = 0
    var side = 65
    var puddles = false
    var wetMM = 5

    @concurrent func run(_ project: Project) async throws -> ScanComparison {
        let region = crop ? [column, row, side] : nil
        switch source {
        case .linked(let reference, let file):
            return try Engine.compareScan(reference, relativeTo: file, project: project, region: region,
                                          puddles: puddles, wetMM: wetMM)
        case .file(let url):
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return try Engine.compareScan(url, project: project, region: region, puddles: puddles, wetMM: wetMM)
        case nil:
            throw StudioError(String(localized: "Choose a scan first."))
        }
    }
}

struct ScanComparisonSheet: View {
    let document: StudioDocument
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var options = ScanOptions()
    @State private var request: ScanOptions?
    @State private var result: ScanComparison?
    @State private var failure: String?
    @State private var saved: URL?

    private var width: Int { (1 << Int(document.project["power"])) + 1 }
    private var linked: ScanSource? {
        guard let file = document.configuration?.fileURL, let reference = document.history?.references.first(where: {
            $0.kind == Engine.scanReferenceKind && $0.role == Engine.scanReferenceRole
        }) else { return nil }
        return .linked(reference, file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Compare Ground Scan").font(.title2.bold())
            Text("Compare a field or patch against the current terrain, including unsaved edits. The project and scan stay unchanged.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            settings.disabled(request != nil)
            Divider()
            if let result {
                ScrollView {
                    ScanResults(result: result)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }.frame(height: 246)
            } else if request != nil {
                ProgressView("Comparing terrain…").frame(maxWidth: .infinity, minHeight: 72)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if let result {
                    Button("Save Report…") { save(result) }
                    if let saved {
                        Button(saved.lastPathComponent) { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                            .lineLimit(1).truncationMode(.middle).buttonStyle(.link)
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                if request != nil {
                    Button("Cancel Comparison") { request = nil }
                } else {
                    Button("Compare") {
                        clear()
                        request = options
                    }.keyboardShortcut(.defaultAction).disabled(options.source == nil ||
                        (options.puddles && document.project["waterTicks"] == 0))
                }
            }
        }
        .padding(22).frame(width: 640)
        .onAppear { options.source = linked }
        .onChange(of: options) { clear() }
        .onChange(of: document.project) { request = nil; clear() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [
            UTType(filenameExtension: GroundScan.fileExtension) ?? .folder, .folder
        ]) { selection in
            do { options.source = .file(try selection.get()) }
            catch where (error as NSError).code == NSUserCancelledError {}
            catch { failure = error.localizedDescription }
        }
        .fileDialogDefaultDirectory(PhoneInbox.inbox)
        .task(id: request) {
            guard let request else { return }
            do {
                let report = try await request.run(document.project)
                try Task.checkCancellation()
                result = report
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            self.request = nil
        }
    }

    @ViewBuilder private var settings: some View {
        HStack {
            Button("Choose Scan…", systemImage: "folder") { choosing = true }
            if let linked {
                Button("Project Scan") { options.source = linked }.disabled(options.source == linked)
            }
            if let source = options.source {
                Text(verbatim: source.label).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
        }
        Toggle("Compare a square region of the project", isOn: $options.crop)
            .disabled(options.puddles)
        if options.crop {
            HStack(spacing: 18) {
                Stepper("Side \(options.side)", value: $options.side, in: 3...width)
                    .onChange(of: options.side) {
                        options.column = min(options.column, width - options.side)
                        options.row = min(options.row, width - options.side)
                    }
                Stepper("X \(options.column)", value: $options.column, in: 0...max(0, width - options.side))
                Stepper("Z \(options.row)", value: $options.row, in: 0...max(0, width - options.side))
            }.monospacedDigit()
        }
        HStack {
            Toggle("Compare puddles across the full field", isOn: $options.puddles).disabled(options.crop)
            if options.puddles {
                Stepper("Wet depth \(options.wetMM) mm", value: $options.wetMM, in: 1...1000)
            }
        }
        if options.puddles {
            if document.project["waterTicks"] == 0 {
                Text("Enable transient water and set at least one tick before comparing puddles.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Use outlines from a field scan matching the original grid. The solver uses this project’s rain and tick settings.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func clear() {
        result = nil
        failure = nil
        saved = nil
    }

    private func save(_ report: ScanComparison) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Scan comparison.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try report.reportJSON().write(to: url, options: .atomic)
            saved = url
            failure = nil
        } catch { failure = error.localizedDescription }
    }
}

private struct ScanResults: View {
    let result: ScanComparison
    private func number(_ value: Double?) -> String {
        value?.formatted(.number.precision(.significantDigits(1...4))) ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let water = result.puddles {
                LabeledContent("Puddle overlap", value: water.intersectionOverUnion.formatted(.percent.precision(.fractionLength(1))))
                    .font(.headline)
                Text("\(water.outlinedCells) outlined cells · \(water.settledWetCells) simulated wet cells · \(water.ticks) ticks")
            }
            Grid(alignment: .trailing, horizontalSpacing: 28, verticalSpacing: 6) {
                GridRow {
                    Text("Measure").gridColumnAlignment(.leading)
                    Text("Scan")
                    Text("Project")
                }.font(.headline)
                GridRow {
                    Text("Grid")
                    Text("\(result.scan.side) × \(result.scan.side)")
                    Text("\(result.project.side) × \(result.project.side)")
                }
                GridRow {
                    Text("Cell size (m)")
                    Text(number(result.scan.cellM))
                    Text(number(result.project.cellM))
                }
                GridRow {
                    Text("Depression storage (mm)")
                    Text(number(result.scan.depressionMMPerM2))
                    Text(number(result.project.depressionMMPerM2))
                }
                GridRow {
                    Text("Roughness exponent")
                    Text(number(result.scan.roughnessExponent))
                    Text(number(result.project.roughnessExponent))
                }
                ForEach(result.scan.roughness, id: \.windowM) { band in
                    GridRow {
                        Text("RMS at \(number(band.windowM)) m (mm)")
                        Text(number(1000 * band.rmsM))
                        let other = result.project.roughness.first { abs(band.windowM - $0.windowM) <= 1e-9 * band.windowM }
                        Text(number(other.map { 1000 * $0.rmsM }))
                    }
                }
                GridRow {
                    Text("Slope range").font(.headline)
                    Text("Area share").font(.caption)
                    Text("Area share").font(.caption)
                }
                ForEach(slopes) { bin in
                    GridRow {
                        Text(verbatim: bin.id)
                        Text(bin.scan.formatted(.percent.precision(.fractionLength(1))))
                        Text(bin.project.formatted(.percent.precision(.fractionLength(1))))
                    }
                }
            }
            if result.difference.roughness.isEmpty, let projected = result.difference.projectedRmsAtScanWindowM {
                Text("No shared scales. The project’s estimated RMS at the scan’s smallest window is \(number(projected * 1000)) mm. This is an extrapolation.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
    }

    private struct Slope: Identifiable {
        let id: String
        let scan, project: Double
    }

    private var slopes: [Slope] {
        let labels = ["0–2°", "2–5°", "5–10°", "10–20°", "20–30°", "30–45°", "≥45°"]
        return zip(labels, zip(result.scan.slopeShares, result.project.slopeShares)).map {
            Slope(id: $0.0, scan: $0.1.0, project: $0.1.1)
        }
    }
}
