import SwiftUI

@main
struct AROTrainerApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 900, minHeight: 600)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1200, height: 800)
    }
}

struct ContentView: View {
    @StateObject private var manager: PipelineManager
    @StateObject private var registry: StageRegistry
    @StateObject private var logStore: StageLogStore

    private let trainDir: URL
    @State private var showResetConfirmation = false

    init() {
        // Allow overriding the pipeline location (e.g. for a second checkout
        // or a rehearsal tree); default to the canonical checkout in ~/Projects.
        let override = ProcessInfo.processInfo.environment["ARO_TRAIN_DIR"]
        let trainDir: URL
        if let override = override, !override.isEmpty {
            trainDir = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            trainDir = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Projects/ARO/ARO-Lang/Train")
        }
        _manager = StateObject(wrappedValue: PipelineManager(trainDir: trainDir))
        _registry = StateObject(wrappedValue: StageRegistry(trainDir: trainDir))
        _logStore = StateObject(wrappedValue: StageLogStore(trainDir: trainDir))
        self.trainDir = trainDir
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } detail: {
            mainView
                .navigationSplitViewStyle(.balanced)
        }
        .navigationTitle("ARO Trainer")
        .toolbar {
            toolbarContent
        }
        .confirmationDialog(
            "Reset pipeline state?",
            isPresented: $showResetConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset", role: .destructive) {
                resetPipeline()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes logs, artifacts, and cached stage state. Training resources remain registered.")
        }
        .onChange(of: manager.isRunning) { _ in
            registry.refresh()
        }
        .onChange(of: manager.runningStages) { _ in
            registry.refresh()
        }
        .onChange(of: manager.finished) { finished in
            if finished {
                registry.refresh()
            }
        }
        // Watch the logs/ and state directories for new or changed files
        // (e.g. a run started from the terminal) and refresh the UI.
        .onReceive(
            Timer.publish(every: 2, on: .main, in: .common).autoconnect()
        ) { _ in
            registry.refresh()
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List {
            Section {
                Button(action: startAll) {
                    Label("Start All", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(manager.isRunning)

                Button(action: stopAll) {
                    Label("Stop", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!manager.isRunning)

                Button(role: .destructive, action: { showResetConfirmation = true }) {
                    Label("Reset...", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(manager.isRunning)
            } header: {
                Text("Pipeline")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            Section {
                ForEach(registry.stages) { stage in
                    StageRow(
                        stage: stage,
                        status: registry.status(for: stage),
                        isRunning: manager.runningStages.contains(stage.id)
                    ) {
                        selectStage(stage)
                    }
                }
            } header: {
                Text("Stages")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(.ultraThinMaterial)
    }

    // MARK: - Main View

    private var mainView: some View {
        TabView {
            LogsTab(store: logStore)
                .tabItem {
                    Label("Logs", systemImage: "doc.text")
                }

            MetricsTab(store: logStore)
                .tabItem {
                    Label("Metrics", systemImage: "chart.xyaxis.line")
                }

            EvaluationTab(trainDir: trainDir)
                .tabItem {
                    Label("Evaluate", systemImage: "checkmark.circle")
                }
        }
        .tabViewStyle(.automatic)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            if manager.isRunning {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(manager.currentStage ?? "Running...")
                        .font(.system(size: 12, weight: .medium))
                }
            }
        }

        ToolbarItem(placement: .automatic) {
            if manager.finished {
                if manager.failed {
                    Label("Failed", systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                } else {
                    Label("Finished", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
        }
    }

    // MARK: - Actions

    private func startAll() {
        manager.start()
    }

    private func stopAll() {
        manager.stop()
    }

    private func selectStage(_ stage: Stage) {
        let stages = registry.stages
        guard let stageIndex = stages.firstIndex(where: { $0.id == stage.id }) else { return }

        // Run this stage plus any preceding stages that haven't run yet —
        // never anything after it.
        var toRun: [String] = []
        for prior in stages[0..<stageIndex] where !hasCompleted(prior) {
            toRun.append(prior.name)
        }
        toRun.append(stage.name)

        manager.run(stages: toRun)
    }

    /// A stage counts as completed when the pipeline recorded a success state
    /// for it (output/work/.stage_state/<id>.json).
    private func hasCompleted(_ stage: Stage) -> Bool {
        let stateFile = trainDir
            .appendingPathComponent("output/work/.stage_state")
            .appendingPathComponent("\(stage.id).json")
        return FileManager.default.fileExists(atPath: stateFile.path)
    }

    private func resetPipeline() {
        let fileManager = FileManager.default

        // Stop any running pipeline first
        manager.reset()

        // Remove logs/ and output/ in one pass
        for directory in ["logs", "output"] {
            let url = trainDir.appendingPathComponent(directory)
            try? fileManager.removeItem(at: url)
        }

        // Create fresh, empty storage structures
        try? fileManager.createDirectory(
            at: trainDir.appendingPathComponent("logs/stages"),
            withIntermediateDirectories: true
        )
        try? fileManager.createDirectory(
            at: trainDir.appendingPathComponent("output/work"),
            withIntermediateDirectories: true
        )

        // Clear any states that should stay (empty .stage_state dir)
        try? fileManager.createDirectory(
            at: trainDir.appendingPathComponent("output/work/.stage_state"),
            withIntermediateDirectories: true
        )

        // Refresh memory
        registry.refresh()
    }
}

// MARK: - Stage Row

struct StageRow: View {
    let stage: Stage
    let status: StageStatus
    let isRunning: Bool
    let onRun: () -> Void
    @State private var isHovered = false

    /// While the manager reports the stage as running, that trumps whatever
    /// the on-disk state says (a running stage has a log but no state file yet).
    private var effectiveStatus: StageStatus {
        isRunning ? .running : status
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: statusIcon)
                .font(.system(size: 12))
                .foregroundStyle(statusColor)
                .frame(width: 16)

            Text(stage.displayName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)

            Spacer()

            if isRunning {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            } else if isHovered {
                Button(action: onRun) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.blue)
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isRunning
                      ? Color.blue.opacity(0.12)
                      : (effectiveStatus == .completed ? Color.green.opacity(0.1) : Color.clear))
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            Button("Run this stage") {
                onRun()
            }
        }
    }

    private var statusIcon: String {
        switch effectiveStatus {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .running: return "play.circle.fill"
        case .notStarted: return "circle"
        }
    }

    private var statusColor: Color {
        switch effectiveStatus {
        case .completed: return .green
        case .failed: return .red
        case .running: return .blue
        case .notStarted: return .secondary
        }
    }
}
