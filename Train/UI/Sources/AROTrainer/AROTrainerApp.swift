import SwiftUI
import AppKit

@main
struct AROTrainerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("ARO Training Center", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 700)
        }
        .defaultSize(width: 1480, height: 940)
        .commands { TrainerCommands(model: model) }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

/// `swift run` starts a bare executable: make it a regular, frontmost app.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Navigation

enum SidebarItem: Hashable {
    case overview, flow, datasets, models, playground, experiments, logs
    case stage(String)

    var title: String {
        switch self {
        case .overview: "Overview"
        case .flow: "Data Flow"
        case .datasets: "Datasets"
        case .models: "Models"
        case .playground: "Playground"
        case .experiments: "Experiments"
        case .logs: "Logs"
        case .stage(let id): id.stageShortName
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .flow: "point.3.filled.connected.trianglepath.dotted"
        case .datasets: "tablecells"
        case .models: "cube"
        case .playground: "text.bubble"
        case .experiments: "flask"
        case .logs: "text.alignleft"
        case .stage: "circle"
        }
    }
}

// MARK: - App model

@MainActor
@Observable
final class AppModel {
    // Settings
    var trainDirPath: String {
        didSet { UserDefaults.standard.set(trainDirPath, forKey: "trainDir"); reloadEverything() }
    }
    var aroOverride: String {
        didSet { UserDefaults.standard.set(aroOverride, forKey: "aroPath"); resolveTools() }
    }
    var pythonOverride: String {
        didSet { UserDefaults.standard.set(pythonOverride, forKey: "pythonPath"); resolveTools() }
    }
    var mode: TrainTree.Mode = .live {
        didSet { if oldValue != mode { reloadEverything() } }
    }

    // State
    private(set) var graph: PipelineGraph?
    private(set) var graphError: String?
    private(set) var records: [String: StageRecord] = [:]
    private(set) var models: [TrainedModel] = []
    private(set) var insights: Insights?
    private(set) var experiments: [ExperimentRun] = []
    private(set) var tools = Toolchain()
    private(set) var isRefreshingData = false
    private(set) var lastDataRefresh: Date?

    let runner = PipelineRunner()
    let logs = StageLogStore()
    let playground = PlaygroundSession()

    // Navigation
    var selection: SidebarItem? = .overview
    var dataFocus: URL?
    var flowFocus: String?
    var logFocus: String?
    var runOptions = PipelineRunner.Options()

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var wasRunning = false

    init() {
        let env = ProcessInfo.processInfo.environment["ARO_TRAIN_DIR"] ?? ""
        let saved = UserDefaults.standard.string(forKey: "trainDir") ?? ""
        trainDirPath = !env.isEmpty ? env
            : !saved.isEmpty ? saved
            : AppModel.guessTrainDir()
        aroOverride = UserDefaults.standard.string(forKey: "aroPath") ?? ""
        pythonOverride = UserDefaults.standard.string(forKey: "pythonPath") ?? ""
        // Launch straight into a section or tree (handy for scripted screenshots):
        // ARO_TRAINER_OPEN=flow|datasets|models|playground|experiments|logs, ARO_TRAINER_TREE=rehearsal
        let launch = ProcessInfo.processInfo.environment
        if launch["ARO_TRAINER_TREE"] == "rehearsal" { mode = .rehearsal }
        switch launch["ARO_TRAINER_OPEN"] ?? "" {
        case "flow": selection = .flow
        case "datasets": selection = .datasets
        case "models": selection = .models
        case "playground": selection = .playground
        case "experiments": selection = .experiments
        case "logs": selection = .logs
        case let s where s.hasPrefix("stage:"): selection = .stage(String(s.dropFirst(6)))
        default: break
        }
        flowFocus = launch["ARO_TRAINER_FOCUS"]
        resolveTools()
        reloadEverything()
        startPolling()
    }

    /// The Train/ directory this binary was built from, else the canonical checkout.
    private static func guessTrainDir() -> String {
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: dir.appending(path: "training.sh").path) { return dir.path }
            dir = dir.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Projects/ARO/ARO-Lang/Train").path
    }

    var tree: TrainTree { TrainTree(trainDir: URL(fileURLWithPath: trainDirPath), mode: mode) }
    var stages: [Stage] { graph?.stages ?? [] }

    // MARK: Loading

    func resolveTools() {
        tools = Toolchain.resolve(trainDir: URL(fileURLWithPath: trainDirPath), aroOverride: aroOverride, pythonOverride: pythonOverride)
    }

    func reloadEverything() {
        logs.reset()
        records = [:]
        insights = nil
        models = []
        experiments = []
        loadGraph()
        pollOnce()
        refreshData()
    }

    func loadGraph() {
        let dir = URL(fileURLWithPath: trainDirPath)
        guard let python = tools.python else {
            graphError = "No Python interpreter found to read lib/stage_graph.py."
            return
        }
        Task {
            do {
                graph = try await GraphLoader.load(trainDir: dir, python: python)
                graphError = nil
            } catch {
                graphError = error.localizedDescription
            }
        }
    }

    /// Cheap state that changes while a run is going: records and log stamps.
    func pollOnce() {
        let tree = self.tree
        logs.scan(tree.stageLogsDir)
        Task {
            let recs = await Task.detached(priority: .utility) { StageRecord.loadAll(from: tree.stateDir) }.value
            if recs != records { records = recs }
        }
        if wasRunning && !runner.isRunning { refreshData() }
        wasRunning = runner.isRunning
    }

    /// Heavier summaries: models, insights, experiments.
    func refreshData() {
        guard !isRefreshingData else { return }
        isRefreshingData = true
        let tree = self.tree
        Task {
            async let m = Task.detached(priority: .utility) { ModelCatalog.discover(tree: tree) }.value
            async let e = Task.detached(priority: .utility) { ExperimentsStore.load(tree.experimentsDB) }.value
            async let i = Task.detached(priority: .utility) { Insights.gather(tree: tree) }.value
            let (models, experiments, insights) = await (m, e, i)
            guard tree == self.tree else { isRefreshingData = false; return }
            self.models = models
            self.experiments = experiments
            self.insights = insights
            isRefreshingData = false
            lastDataRefresh = Date()
        }
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.pollOnce()
            }
        }
    }

    // MARK: Status

    func status(of stageID: String) -> StageStatus {
        if runner.currentStage == stageID { return .running }
        if runner.queue.contains(stageID) { return .queued }
        let stamp = logs.stamps[stageID]
        let record = records[stageID]
        if let stamp, Date().timeIntervalSince(stamp) < 20,
           (record?.finishedAt ?? .distantPast) < stamp.addingTimeInterval(-5) {
            return .running   // written to right now — a run from a terminal counts too
        }
        if record != nil { return .completed }
        if stamp != nil { return .failed }
        return .notStarted
    }

    var completedCount: Int { stages.filter { records[$0.id] != nil }.count }

    var activeStage: String? {
        runner.currentStage ?? stages.first { status(of: $0.id) == .running }?.id
    }

    // MARK: Actions

    /// The stage plus whichever of its upstream stages have never completed,
    /// in run order — never anything downstream of it.
    func plan(for stageID: String) -> [String] {
        guard let graph else { return [stageID] }
        let upstream = graph.upstream(of: stageID)
        let missing = graph.stages.filter { upstream.contains($0.id) && records[$0.id] == nil }.map(\.id)
        return missing + [stageID]
    }

    func run(stage stageID: String, withPrerequisites: Bool = true) {
        let stages = withPrerequisites ? plan(for: stageID) : [stageID]
        runner.run(stages: stages, tree: tree, options: runOptions)
        logFocus = stageID
    }

    func runPipeline(from stage: String? = nil) {
        runner.runPipeline(tree: tree, from: stage, options: runOptions)
    }

    func stop() { runner.stop() }

    /// Moves what a run regenerates to the Trash — never the committed
    /// logs/runs records or the experiment database.
    func resetTree() {
        let t = tree
        let targets: [URL] = t.mode == .rehearsal
            ? [t.outputDir]
            : [t.workDir, t.modelsDir, t.releaseDir, t.stageLogsDir]
        for url in targets where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        try? FileManager.default.createDirectory(at: t.stageLogsDir, withIntermediateDirectories: true)
        reloadEverything()
    }

    func open(_ url: URL) { NSWorkspace.shared.open(url) }
    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func showData(_ url: URL) {
        dataFocus = url
        selection = .datasets
    }

    func showInFlow(_ nodeID: String) {
        flowFocus = nodeID
        selection = .flow
    }

    func showLog(_ stageID: String) {
        logFocus = stageID
        selection = .logs
    }

    func test(_ model: TrainedModel) {
        playground.modelA = model
        selection = .playground
    }
}

// MARK: - Root view

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        @Bindable var model = model
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 340)
        } detail: {
            detail
                .toolbar { GlobalToolbar() }
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.selection ?? .overview {
        case .overview: OverviewView()
        case .flow: DataFlowView()
        case .datasets: DatasetsView()
        case .models: ModelsView()
        case .playground: PlaygroundView()
        case .experiments: ExperimentsView()
        case .logs: LogsView()
        case .stage(let id): StageDetailView(stageID: id).id(id)
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var expanded: Set<Phase> = Set(Phase.allCases)

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            Section("Training Center") {
                row(.overview)
                row(.flow)
            }
            Section("Inspect") {
                row(.datasets)
                row(.models).badge(model.models.count)
                row(.playground)
                row(.experiments).badge(model.experiments.count)
                row(.logs)
            }
            Section("Pipeline") {
                if let error = model.graphError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                ForEach(Phase.allCases) { phase in
                    let stages = model.stages.filter { $0.phase == phase }
                    if !stages.isEmpty {
                        DisclosureGroup(isExpanded: binding(for: phase)) {
                            ForEach(stages) { stage in
                                StageSidebarRow(stage: stage, status: model.status(of: stage.id))
                                    .tag(SidebarItem.stage(stage.id))
                                    .contextMenu { stageMenu(stage) }
                            }
                        } label: {
                            Label(phase.title, systemImage: phase.symbol)
                                .badge(Text("\(stages.filter { model.records[$0.id] != nil }.count)/\(stages.count)"))
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ item: SidebarItem) -> some View {
        Label(item.title, systemImage: item.symbol).tag(item)
    }

    private func binding(for phase: Phase) -> Binding<Bool> {
        Binding(get: { expanded.contains(phase) },
                set: { if $0 { expanded.insert(phase) } else { expanded.remove(phase) } })
    }

    @ViewBuilder
    private func stageMenu(_ stage: Stage) -> some View {
        Button("Run with Missing Prerequisites") { model.run(stage: stage.id) }
            .disabled(model.runner.isRunning)
        Button("Run Only This Stage") { model.run(stage: stage.id, withPrerequisites: false) }
            .disabled(model.runner.isRunning)
        Button("Run Pipeline From Here") { model.runPipeline(from: stage.id) }
            .disabled(model.runner.isRunning)
        Divider()
        Button("Show in Data Flow") { model.showInFlow(stage.id) }
        Button("Show Log") { model.showLog(stage.id) }
    }
}

struct StageSidebarRow: View {
    let stage: Stage
    let status: StageStatus

    var body: some View {
        HStack(spacing: 8) {
            StatusGlyph(status: status)
            Text(stage.label)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)
            Text(stage.shortName)
                .lineLimit(1)
        }
        .help(stage.title)
    }
}

// MARK: - Toolbar

struct GlobalToolbar: ToolbarContent {
    @Environment(AppModel.self) private var model

    var body: some ToolbarContent {
        @Bindable var model = model
        ToolbarItem(placement: .automatic) {
            Picker("Tree", selection: $model.mode) {
                ForEach(TrainTree.Mode.allCases) { m in
                    Text(m.title).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .help("Live run or the rehearsal under output/rehearsal")
            .disabled(model.runner.isRunning)
        }

        ToolbarSpacer(.fixed)

        ToolbarItem(placement: .automatic) {
            RunStatusView()
        }

        ToolbarItem(placement: .primaryAction) {
            if model.runner.isRunning {
                Button {
                    model.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .help("Stop the running pipeline (⌘.)")
            } else {
                Menu {
                    Button("Run Full Pipeline") { model.runPipeline() }
                    Divider()
                    Toggle("Force Re-run", isOn: $model.runOptions.force)
                    Toggle("Ignore Generation Cache", isOn: $model.runOptions.noCache)
                    Toggle("Keep Going Past Failures", isOn: $model.runOptions.keepGoing)
                } label: {
                    Label("Run Pipeline", systemImage: "play.fill")
                } primaryAction: {
                    model.runPipeline()
                }
                .buttonStyle(.glassProminent)
                .help("Run the meta pipeline; cached stages are skipped")
            }
        }
    }
}

struct RunStatusView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            if let stage = model.activeStage {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 0) {
                    Text(stage.stageShortName).font(.callout.weight(.medium)).lineLimit(1)
                    if let started = model.runner.startedAt, model.runner.isRunning {
                        Text(started, style: .timer).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("running outside the app").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else if let outcome = model.runner.lastOutcome {
                switch outcome {
                case .succeeded: Label("Finished", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed(let s): Label("Failed (\(s))", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                case .stopped: Label("Stopped", systemImage: "stop.circle").foregroundStyle(.secondary)
                }
            } else {
                Label("\(model.completedCount)/\(model.stages.count) stages", systemImage: "checklist")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 6)
        .onTapGesture { if let s = model.activeStage { model.showLog(s) } }
    }
}

// MARK: - Commands

struct TrainerCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Pipeline") {
            Button("Run Full Pipeline") { model.runPipeline() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(model.runner.isRunning)
            Button("Run Selected Stage") {
                if case .stage(let id) = model.selection { model.run(stage: id) }
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(model.runner.isRunning || !isStageSelected)
            Button("Stop") { model.stop() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!model.runner.isRunning)
            Divider()
            Button("Refresh Data") { model.refreshData(); model.pollOnce() }
                .keyboardShortcut("r", modifiers: .command)
            Button("Reload Stage Graph") { model.loadGraph() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Picker("Tree", selection: Binding(get: { model.mode }, set: { model.mode = $0 })) {
                ForEach(TrainTree.Mode.allCases) { Text($0.title).tag($0) }
            }
        }
        CommandGroup(after: .sidebar) {
            Divider()
            ForEach(Array([SidebarItem.overview, .flow, .datasets, .models, .playground, .experiments, .logs].enumerated()), id: \.offset) { i, item in
                Button(item.title) { model.selection = item }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
        }
    }

    private var isStageSelected: Bool {
        if case .stage = model.selection { return true }
        return false
    }
}

// MARK: - Settings

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmReset = false

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Pipeline") {
                LabeledContent("Train directory") {
                    HStack {
                        TextField("", text: $model.trainDirPath).labelsHidden()
                        Button("Choose…") { choose { model.trainDirPath = $0 } }
                    }
                }
                Text("The ARO-Lang Train/ folder holding training.sh. $ARO_TRAIN_DIR overrides it at launch.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Tools") {
                LabeledContent("aro binary") {
                    TextField("auto: \(model.tools.aro ?? "not found")", text: $model.aroOverride).labelsHidden()
                }
                LabeledContent("Python") {
                    TextField("auto: \(model.tools.python ?? "not found")", text: $model.pythonOverride).labelsHidden()
                }
            }
            Section("Danger Zone") {
                LabeledContent("Reset \(model.mode.title.lowercased()) tree") {
                    Button("Move Outputs to Trash…", role: .destructive) { confirmReset = true }
                        .disabled(model.runner.isRunning)
                }
                Text("Moves output/work, models, release and stage logs to the Trash. Committed run records and the experiment database stay.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .confirmationDialog("Move the \(model.mode.title.lowercased()) outputs to the Trash?", isPresented: $confirmReset) {
            Button("Move to Trash", role: .destructive) { model.resetTree() }
        } message: {
            Text("Every stage will run again on the next pipeline run.")
        }
    }

    private func choose(_ done: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url { done(url.path) }
    }
}
