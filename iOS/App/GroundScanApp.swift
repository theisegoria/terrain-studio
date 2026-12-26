import SwiftUI
import Observation
import CompanionFormat
import CompanionLink

/// Capture options the Settings screen edits. Stored in UserDefaults.
@MainActor
@Observable
final class ScanSettings {
    private let defaults: UserDefaults?

    var percentile: Double { didSet { defaults?.set(percentile, forKey: "percentile") } }
    var maximumDistanceM: Double { didSet { defaults?.set(maximumDistanceM, forKey: "maximumDistanceM") } }
    var includeMediumConfidence: Bool { didSet { defaults?.set(includeMediumConfidence, forKey: "includeMedium") } }
    var recordColour: Bool { didSet { defaults?.set(recordColour, forKey: "recordColour") } }
    var fieldSide: Int { didSet { defaults?.set(fieldSide, forKey: "fieldSide") } }
    var patchSide: Int { didSet { defaults?.set(patchSide, forKey: "patchSide") } }

    static let patchCellM = 0.02
    static let patchSides = [65, 129, 257]

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        let saved = defaults?.double(forKey: "percentile") ?? 0
        percentile = (0.05...0.5).contains(saved) ? saved : 0.20
        let distance = defaults?.double(forKey: "maximumDistanceM") ?? 0
        maximumDistanceM = (1...5).contains(distance) ? distance : 4
        includeMediumConfidence = defaults?.bool(forKey: "includeMedium") ?? false
        recordColour = defaults?.object(forKey: "recordColour") as? Bool ?? true
        let field = defaults?.integer(forKey: "fieldSide") ?? 0
        fieldSide = GroundScan.fieldSides.contains(field) ? field : 65
        let patch = defaults?.integer(forKey: "patchSide") ?? 0
        patchSide = Self.patchSides.contains(patch) ? patch : 129
    }

    var options: ScanGrid.Options {
        var options = ScanGrid.Options()
        options.percentile = percentile
        options.maximumDistanceM = Float(maximumDistanceM)
        options.minimumConfidence = includeMediumConfidence ? 1 : 2
        return options
    }
}

/// Launch switches used by the UI tests and for demonstrations:
/// `-skipFirstRun`, `-resetFirstRun`, `-resetStore`, `-replayRate <frames per second>`.
struct LaunchOptions {
    var skipFirstRun = false
    var resetStore = false
    var resetFirstRun = false
    var replayRate = 60.0

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        skipFirstRun = arguments.contains("-skipFirstRun")
        resetStore = arguments.contains("-resetStore")
        resetFirstRun = arguments.contains("-resetFirstRun")
        if let index = arguments.firstIndex(of: "-replayRate"), index + 1 < arguments.count,
           let rate = Double(arguments[index + 1]), rate > 0 {
            replayRate = rate
        }
    }

    /// Only explicit tests get a fresh root. Normal sessions always keep
    /// the same library across launches and app updates.
    func libraryRoot(documents: URL) -> URL {
        guard resetStore else { return documents }
        return FileManager.default.temporaryDirectory.appendingPathComponent("GroundTest-" + UUID().uuidString, isDirectory: true)
    }

    @MainActor func settings(defaults: UserDefaults = .standard) -> ScanSettings {
        ScanSettings(defaults: resetStore ? nil : defaults)
    }
}

@main
struct GroundScanApp: App {
    @State private var link: PhoneLink
    @State private var store: ScanStore
    @State private var settings: ScanSettings
    @State private var finishedTestIntro = false
    @AppStorage("firstRunDone") private var firstRunDone = false
    private let launch: LaunchOptions

    init() {
        let process = ProcessInfo.processInfo
        let testing = process.environment["XCTestConfigurationFilePath"] != nil || process.environment["XCTestBundlePath"] != nil
        let options = LaunchOptions(arguments: process.arguments + (testing ? ["-resetStore"] : []))
        launch = options
        _store = State(initialValue: ScanStore(root: options.libraryRoot(documents: ScanStore.documents)))
        _settings = State(initialValue: options.settings())
        _link = State(initialValue: options.resetStore ? PhoneLink(store: MemorySecretStore()) : PhoneLink())
    }

    private var temporaryIntro: Bool { launch.resetFirstRun || launch.resetStore }

    var body: some Scene {
        WindowGroup {
            Group {
                if launch.skipFirstRun || (temporaryIntro ? finishedTestIntro : firstRunDone) {
                    TabView {
                        Tab("Scan", systemImage: "viewfinder") {
                            NavigationStack { ModeView(replayRate: launch.replayRate) }
                        }
                        Tab("Library", systemImage: "square.stack") {
                            NavigationStack { LibraryView() }
                        }
                        Tab("Settings", systemImage: "gearshape") {
                            NavigationStack { SettingsView() }
                        }
                    }
                } else {
                    FirstRunView {
                        if temporaryIntro { finishedTestIntro = true }
                        else { firstRunDone = true }
                    }
                }
            }
            .environment(link)
            .environment(store)
            .environment(settings)
        }
    }
}

struct FirstRunView: View {
    let done: () -> Void
    private let capabilities = Capabilities.current

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Ground Scan").font(.largeTitle.bold())
                Text("Measure real ground with this iPhone's LiDAR scanner and open it in Terrain Studio on your Mac.")
                    .font(.title3)
                section("What it records",
                        "Depth from the LiDAR scanner, the phone's position as you move, and, if you leave colour on, the colour of the ground. It builds a height map from these. Photos and video are not saved.")
                section("Where it goes",
                        "Scans stay in this app's Documents folder on this phone, locked while the phone is locked. You can share a scan through AirDrop or Files, or send one to a Mac you pair.")
                section("Privacy",
                        "Ground Scan uses local Wi-Fi to connect to a Mac you pair. Sharing sends only the selected scan’s manifest and listed files. Your recorded walks stay on this phone. There are no accounts, analytics or GPS tracking. The direction you faced at the start sets grid north.")
                VStack(alignment: .leading, spacing: 8) {
                    Text("This iPhone").font(.headline)
                    capability("LiDAR scanner", capabilities.lidar)
                    capability("Mesh classification", capabilities.meshClassification)
                    if !capabilities.lidar {
                        Text("Scanning needs the LiDAR scanner on an iPhone Pro (12 Pro or later). On this phone you can still replay the built-in sample scans and browse the library.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Button(action: done) { Text("Continue").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier("firstRunContinue")
            }
            .padding(24)
        }
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(text)
        }
    }

    private func capability(_ name: String, _ present: Bool) -> some View {
        Label("\(name): \(present ? "yes" : "no")", systemImage: present ? "checkmark.circle.fill" : "xmark.circle")
            .foregroundStyle(present ? Color.accentColor : Color.secondary)
            .accessibilityIdentifier("capability-\(name)")
    }
}

struct ModeView: View {
    let replayRate: Double
    @Environment(ScanSettings.self) private var settings
    private let capabilities = Capabilities.current

    var body: some View {
        List {
            Section {
                modeCard("Field scan", "A 1 m height map Terrain Studio imports as it is.",
                         needs: "A clear square \(settings.fieldSide - 1) m on each side and about \(fieldMinutes) minutes. You walk it in passes 4 m apart, start and finish on the same marker, and the phone runs warm and uses a lot of battery.",
                         plan: ScanPlan(mode: .field, side: settings.fieldSide, cellM: 1), id: "startField")
                modeCard("Patch scan", "A few metres at 2 cm cells: micro-relief, roughness and puddle shapes.",
                         needs: "A patch about \(String(format: "%.1f", Double(settings.patchSide - 1) * ScanSettings.patchCellM)) m across, scanned from about a metre above. Terrain Studio reads it as a reference to compare with, not as terrain.",
                         plan: ScanPlan(mode: .patch, side: settings.patchSide, cellM: ScanSettings.patchCellM),
                         id: "startPatch")
            } header: {
                Text("New scan")
            } footer: {
                if !capabilities.lidar {
                    Text("This iPhone has no LiDAR scanner, so it cannot measure the ground. iPhone 12 Pro and later Pro models can. The sample replays below still work.")
                }
            }
            Section {
                ForEach(ReplayScanSource.names, id: \.self) { name in
                    if let folder = ReplayScanSource.folder(),
                       let recording = try? ReplayScanSource.recording(named: name, in: folder) {
                        NavigationLink(value: ScanPlan(mode: recording.mode, side: recording.placement.side,
                                                       cellM: recording.placement.cellM, replay: name)) {
                            VStack(alignment: .leading) {
                                Text(recording.mode == .field ? "Replay the sample field walk" : "Replay the sample patch")
                                Text("\(recording.frames) synthetic depth frames through the same pipeline as a live scan.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("replay-\(name)")
                    }
                }
            } header: {
                Text("Sample replays")
            }
        }
        .navigationTitle("Ground Scan")
        .navigationDestination(for: ScanPlan.self) { ScanView(plan: $0, replayRate: replayRate) }
    }

    private var fieldMinutes: String {
        // About 1.2 m/s over sixteen passes per 64 m, and as much again for turns and care.
        let passes = Double(settings.fieldSide - 1) / 4, metres = passes * Double(settings.fieldSide - 1)
        let low = Int((metres / 1.2 / 60).rounded()), high = Int((metres / 0.9 / 60).rounded())
        return "\(low) to \(high)"
    }

    private func modeCard(_ title: String, _ produces: String, needs: String, plan: ScanPlan, id: String) -> some View {
        NavigationLink(value: plan) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(produces)
                Text(needs).font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(!capabilities.lidar)
        .accessibilityIdentifier(id)
    }
}

struct SettingsView: View {
    @Environment(ScanSettings.self) private var settings
    @Environment(ScanStore.self) private var store
    @State private var confirmDelete = false
    @State private var selection = [StoredScan]()
    @State private var bytesUsed = 0

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("Ground height") {
                VStack(alignment: .leading) {
                    Text("Ground percentile: \(Int((settings.percentile * 100).rounded()))%")
                    Slider(value: $settings.percentile, in: 0.05...0.5, step: 0.05)
                    Text("The share of hits in a cell below the reported ground. Lower ignores more grass; too low follows noise.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading) {
                    Text("Use depth up to \(String(format: "%.1f", settings.maximumDistanceM)) m")
                    Slider(value: $settings.maximumDistanceM, in: 1...5, step: 0.5)
                }
                Toggle("Also use medium-confidence depth", isOn: $settings.includeMediumConfidence)
                Toggle("Record ground colour", isOn: $settings.recordColour)
            }
            Section("Grid size") {
                Picker("Field scan", selection: $settings.fieldSide) {
                    ForEach(GroundScan.fieldSides, id: \.self) { Text("\($0 - 1) m square").tag($0) }
                }
                Picker("Patch scan", selection: $settings.patchSide) {
                    ForEach(ScanSettings.patchSides, id: \.self) {
                        Text(String(format: "%.2f m square", Double($0 - 1) * ScanSettings.patchCellM)).tag($0)
                    }
                }
            }
            Section("Transfer") {
                NavigationLink("Macs") { MacsScreen() }
            }
            Section("Storage") {
                LabeledContent("Used on this phone", value: ByteCountFormatter.string(fromByteCount: Int64(bytesUsed), countStyle: .file))
                Button("Delete all scans", role: .destructive) {
                    store.reload()
                    selection = store.scans
                    confirmDelete = !selection.isEmpty
                }
                .accessibilityIdentifier("deleteAll")
                .disabled(store.scans.isEmpty || store.deleting)
                if store.deleting { ProgressView("Checking saved scans…") }
                if let problem = store.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Settings")
        .onAppear { store.reload(); bytesUsed = store.bytesUsed }
        .confirmationDialog("Delete all listed scans and their recordings? This cannot be undone.",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) {
                Task { [selection] in
                    await store.deleteAll(selection)
                    bytesUsed = store.bytesUsed
                }
            }
        } message: {
            Text("You selected \(selection.count) scans. Unfinished walks and unrelated files will be kept.")
        }
    }
}
