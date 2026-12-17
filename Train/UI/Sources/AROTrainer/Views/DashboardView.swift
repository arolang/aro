import SwiftUI
import Charts

// MARK: - Logs Tab

struct LogsTab: View {
    @ObservedObject var store: StageLogStore

    @State private var selectedStage: String?
    @State private var autoScroll = true
    @State private var searchText = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            stageFilter
            Divider()
            logContent
        }
        .searchable(text: $searchText, prompt: "Filter logs...")
        .onAppear {
            if selectedStage == nil || !store.stageNames.contains(selectedStage!) {
                selectedStage = store.mostRecentStage
            }
        }
        .onChange(of: store.stageNames) { names in
            // If the selected stage's log disappeared (e.g. after a reset),
            // fall back to the most recent one.
            if let stage = selectedStage, !names.contains(stage) {
                selectedStage = store.mostRecentStage
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("Pipeline Log")
                .font(.system(size: 13, weight: .semibold))

            if let stage = selectedStage {
                Text(stage + ".log")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                store.reloadNow()
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Re-read log files from disk")

            Toggle("Auto-scroll", isOn: $autoScroll)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11))
        }
        .padding()
        .background(.ultraThinMaterial)
    }

    // MARK: Stage filter

    private var stageFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.stageNames, id: \.self) { stage in
                    StageChip(
                        title: stage,
                        status: store.status(for: stage),
                        isSelected: selectedStage == stage
                    ) {
                        selectedStage = stage
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: Log content

    private var logContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if displayedLines.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 40))
                                .foregroundStyle(.secondary)

                            Text(searchText.isEmpty ? "No log output yet" : "No matches")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)

                            if searchText.isEmpty {
                                Text("Run a stage or press Reload to read\nthe stage logs from disk.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 200)
                    } else {
                        ForEach(displayedLines) { line in
                            LogLineView(line: line)
                                .id(line.id)
                        }

                        // Invisible anchor for auto-scroll
                        Color.clear
                            .frame(height: 1)
                            .id("bottom")
                    }
                }
                .padding()
            }
            .onChange(of: displayedLines.count) { _ in
                if autoScroll {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .background(Color.black)
    }

    private var displayedLines: [LogLine] {
        let lines = selectedStage.map { store.lines(for: $0) } ?? []

        if searchText.isEmpty {
            return lines
        }
        return lines.filter { $0.text.localizedCaseInsensitiveContains(searchText) }
    }
}

// MARK: - Stage chip

struct StageChip: View {
    let title: String
    let status: StageStatus
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(fillColor)
                    .frame(width: 6, height: 6)

                Text(title)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))

                if status == .running {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.5)
                        .frame(width: 10, height: 10)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(isSelected ? Color.blue : Color.gray.opacity(0.2))
            )
            .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }

    private var fillColor: Color {
        switch status {
        case .completed: return .green
        case .failed: return .red
        case .running: return .blue
        case .notStarted: return .gray
        }
    }
}

// MARK: - Log line view

struct LogLineView: View {
    let line: LogLine

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 9))
                .foregroundStyle(color)
                .frame(width: 12)

            Text(line.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(color.opacity(0.08))
        )
    }

    private var color: Color {
        switch line.level {
        case .error: return .red
        case .warning: return .yellow
        case .success: return .green
        case .info: return .blue
        }
    }

    private var iconName: String {
        switch line.level {
        case .error: return "xmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "circle.fill"
        }
    }
}

// MARK: - Metrics Tab

struct MetricsTab: View {
    @ObservedObject var store: StageLogStore

    @State private var selectedMetric: MetricKind = .tokens
    @State private var selectedStage: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            stageFilter
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if visibleStages.isEmpty {
                        emptyState
                    } else {
                        summaryRow

                        if let stage = selectedStage {
                            chartFor(stage)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        }
        .onAppear {
            if selectedStage == nil || !store.stageNames.contains(selectedStage!) {
                selectedStage = store.mostRecentStage
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("Training Metrics")
                .font(.system(size: 13, weight: .semibold))

            Spacer()

            Button {
                store.reloadNow()
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Re-read stage logs from disk")

            Picker("Metric", selection: $selectedMetric) {
                ForEach(MetricKind.allCases) { kind in
                    Text(kind.label).tag(kind)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .padding()
        .background(.ultraThinMaterial)
    }

    // MARK: Stage filter

    private var stageFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(store.stageNames, id: \.self) { stage in
                    StageChip(
                        title: stage,
                        status: store.status(for: stage),
                        isSelected: selectedStage == stage
                    ) {
                        selectedStage = stage
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial)
    }

    // MARK: Content

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)

            Text("No metric data available")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)

            Text("Start a training stage or press Reload to re-read\nthe stage logs from disk.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    private var summaryRow: some View {
        HStack(spacing: 12) {
            ForEach(visibleStages, id: \.self) { stage in
                summaryCard(for: stage)
            }
        }
    }

    private func summaryCard(for stage: String) -> some View {
        let summary = store.summary(for: stage)

        return VStack(alignment: .leading, spacing: 6) {
            Text(stage)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            labelText("pairs", value: summary.pairs, symbol: "number")
            labelText("tokens", value: summary.tokens, symbol: "textformat")
            labelText("calls", value: summary.calls, symbol: "arrow.clockwise")
            labelText("reports", value: summary.reports, symbol: "doc.text")

            Text("\(summary.lines) lines · \(summary.reports) reports")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.12))
        )
    }

    private func labelText(_ name: String, value: Int, symbol: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)

            Text("\(value) \(name)")
                .font(.system(size: 11, weight: .medium))
        }
    }

    private func chartFor(_ stage: String) -> some View {
        let samples = store.samples(for: stage, kind: selectedMetric)

        return Group {
            if samples.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)

                    Text("No \(selectedMetric.label.lowercased()) data in \(stage).log")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(selectedMetric.axisLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Chart {
                        ForEach(samples) { sample in
                            LineMark(
                                x: .value("Update", sample.index),
                                y: .value(selectedMetric.label, sample.value)
                            )
                            .foregroundStyle(metricColor)
                            .interpolationMethod(.catmullRom)

                            AreaMark(
                                x: .value("Update", sample.index),
                                y: .value(selectedMetric.label, sample.value)
                            )
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [metricColor.opacity(0.3), metricColor.opacity(0.1)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .interpolationMethod(.catmullRom)
                        }
                    }
                    .frame(height: 300)
                }
            }
        }
    }

    private var metricColor: Color {
        switch selectedMetric {
        case .pairs: return .blue
        case .tokens: return .green
        case .calls: return .orange
        case .speed: return .purple
        case .loss: return .red
        }
    }

    /// stages with at least one parseable sample for the selected metric
    private var visibleStages: [String] {
        store.stageNames.filter { stage in
            !store.samples(for: stage, kind: selectedMetric).isEmpty
        }
    }
}

// MARK: - Evaluation Tab

struct EvaluationTab: View {
    let trainDir: URL

    @State private var selectedModel: String?
    @State private var evaluationResult: String?
    @State private var isEvaluating = false
    @StateObject private var evaluator: ModelEvaluator

    init(trainDir: URL) {
        self.trainDir = trainDir
        _evaluator = StateObject(wrappedValue: ModelEvaluator(trainDir: trainDir))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Model Evaluation")
                    .font(.system(size: 13, weight: .semibold))

                Spacer()
            }
            .padding()
            .background(.ultraThinMaterial)

            Divider()

            // Content
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Select a model to evaluate")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)

                    // Model selection
                    Picker("Model", selection: $selectedModel) {
                        Text("Select a model...").tag(nil as String?)
                        ForEach(evaluator.availableModels, id: \.self) { model in
                            Text(model).tag(Optional(model))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .padding(.horizontal)

                    // Evaluate button
                    Button(action: runEvaluation) {
                        HStack {
                            if isEvaluating {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "play.circle")
                            }

                            Text(isEvaluating ? "Evaluating..." : "Run Evaluation")
                                .fontWeight(.medium)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedModel == nil || isEvaluating)
                    .padding(.horizontal)

                    // Results
                    if let result = evaluationResult {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Evaluation Result")
                                .font(.system(size: 12, weight: .semibold))

                            Text(result)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                                .background(Color.black.opacity(0.3))
                                .cornerRadius(8)
                        }
                        .padding()
                    }

                    Spacer()
                }
                .padding()
            }
        }
        .onAppear {
            evaluator.refreshModels()
        }
    }

    private func runEvaluation() {
        guard let model = selectedModel else { return }

        isEvaluating = true
        evaluationResult = nil

        Task {
            let result = await evaluator.runEvaluation(model: model)

            await MainActor.run {
                evaluationResult = result.output
                isEvaluating = false
            }
        }
    }
}
