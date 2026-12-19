import SwiftUI
import Charts

struct OverviewView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                hero
                pipelineMap
                tiles
                chartsRow
                HStack(alignment: .top, spacing: 20) {
                    activity
                    console
                }
            }
            .padding(24)
        }
        .background { HeroBackground(tint: .accentColor) }
        .navigationTitle("Overview")
        .navigationSubtitle(model.mode.title)
        .toolbar {
            ToolbarItem {
                Button { model.refreshData() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Re-read datasets, models and metrics (⌘R)")
                .disabled(model.isRefreshingData)
            }
        }
    }

    // MARK: Hero

    private var hero: some View {
        let total = max(model.stages.count, 1)
        let done = model.completedCount
        return HStack(alignment: .center, spacing: 28) {
            Gauge(value: Double(done), in: 0...Double(total)) {
                Text("Stages")
            } currentValueLabel: {
                Text("\(done)/\(model.stages.count)")
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .tint(Gradient(colors: [.teal, .blue, .purple]))
            .scaleEffect(1.6)
            .frame(width: 96, height: 96)

            VStack(alignment: .leading, spacing: 6) {
                Text(headline)
                    .font(.system(.largeTitle, design: .rounded).weight(.bold))
                Text(subline)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Tag(text: model.mode.title, color: .accentColor, symbol: model.mode.symbol)
                    if let last = lastFinished {
                        Tag(text: "last stage \(Fmt.relative(last))", symbol: "clock")
                    }
                    Tag(text: "compute \(Fmt.duration(totalDuration))", symbol: "timer")
                    if let aro = model.tools.aro {
                        Tag(text: URL(fileURLWithPath: aro).deletingLastPathComponent().path, symbol: "hammer")
                            .help("aro used for checks and the served path")
                    }
                }
            }
            Spacer()
            if let next = nextStage, !model.runner.isRunning {
                VStack(alignment: .trailing, spacing: 8) {
                    Text("Next up").font(.caption).foregroundStyle(.secondary)
                    Text("\(next.label) · \(next.shortName)").font(.headline)
                    Button { model.run(stage: next.id) } label: { Label("Run Next Stage", systemImage: "play.fill") }
                        .buttonStyle(.glassProminent)
                }
            }
        }
        .padding(.vertical, 8)
    }

    private var headline: String {
        if let s = model.activeStage { return "Running \(s.stageShortName)" }
        if model.completedCount == model.stages.count, !model.stages.isEmpty { return "Pipeline complete" }
        if model.completedCount == 0 { return "Ready to train" }
        return "\(Int(Double(model.completedCount) / Double(max(model.stages.count, 1)) * 100))% through the pipeline"
    }

    private var subline: String {
        guard let g = model.graph else { return model.graphError ?? "Reading the stage graph…" }
        let phases = Phase.allCases.filter { p in g.stages.contains { $0.phase == p } }
        let complete = phases.filter { p in g.stages.filter { $0.phase == p }.allSatisfy { model.records[$0.id] != nil } }
        return "\(complete.count) of \(phases.count) phases complete · \(g.artifacts.count) artefacts tracked"
    }

    private var lastFinished: Date? { model.records.values.compactMap(\.finishedAt).max() }
    private var totalDuration: Double { model.records.values.compactMap(\.duration).reduce(0, +) }
    private var nextStage: Stage? { model.stages.first { model.records[$0.id] == nil } }

    // MARK: Pipeline map

    private var pipelineMap: some View {
        Card("Pipeline", symbol: "point.topleft.down.to.point.bottomright.curvepath",
             trailing: AnyView(Button("Open Data Flow") { model.selection = .flow }.buttonStyle(.link))) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(Phase.allCases) { phase in
                    let stages = model.stages.filter { $0.phase == phase }
                    if !stages.isEmpty {
                        PhaseColumn(phase: phase, stages: stages)
                    }
                }
            }
        }
    }

    // MARK: Tiles

    private var tiles: some View {
        let i = model.insights
        let splits = i?.datasetSplits ?? []
        let train = splits.first { $0.name == "train" }?.value
        let fused = model.models.filter { $0.kind != .published }
        let gate = i?.gate
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 16)], spacing: 16) {
            StatTile(title: "Training pairs", value: Fmt.count(i?.poolRows),
                     caption: "\(i?.poolTags.count ?? 0) source tags in the pool",
                     symbol: "square.stack.3d.up.fill", tint: .teal)
            StatTile(title: "Dataset rows", value: Fmt.count(train),
                     caption: splits.isEmpty ? "not assembled yet" : splits.map { "\($0.name) \(Fmt.count($0.value))" }.joined(separator: " · "),
                     symbol: "tablecells.fill", tint: .indigo)
            StatTile(title: "Models", value: "\(fused.count)",
                     caption: fused.first.map { "newest: \($0.name)" }
                        ?? (model.models.isEmpty ? "none trained yet" : "\(model.models.count) installed for aro ask"),
                     symbol: "cube.fill", tint: .pink)
            StatTile(title: "Syntax pass", value: Fmt.percent(gate?.syntaxPassRate),
                     caption: gate?.total.map { "release gate over \($0) prompts" } ?? "release gate not run",
                     symbol: "checkmark.seal.fill", tint: .green)
            StatTile(title: "Functional pass", value: Fmt.percent(gate?.functionalPassRate),
                     caption: gate?.functionalLow.map { "95% CI \(Fmt.percent($0))–\(Fmt.percent(gate?.functionalHigh))" } ?? "functional benchmark",
                     symbol: "bolt.fill", tint: .orange)
        }
    }

    // MARK: Charts

    private var chartsRow: some View {
        let i = model.insights
        return VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                Card("Pairs by source", symbol: "square.stack.3d.up") {
                    if let tags = i?.poolTags, !tags.isEmpty {
                        HorizontalBars(items: Array(tags.prefix(14)), color: .teal)
                    } else {
                        placeholder(model.isRefreshingData ? "Counting pairs…" : "No pairs yet")
                    }
                }
                Card("Dataset task mix", symbol: "chart.bar.doc.horizontal") {
                    if let mix = i?.taskMix, !mix.isEmpty {
                        HorizontalBars(items: Array(mix.prefix(14)), color: .indigo)
                    } else {
                        placeholder("Run 17 · dataset assembly")
                    }
                }
            }
            HStack(alignment: .top, spacing: 16) {
                Card("Student vs. teacher", symbol: "person.2.wave.2") {
                    if let scores = i?.distillScores, !scores.isEmpty {
                        DistillChart(scores: scores)
                        if let s = i?.studentModel, let t = i?.teacherModel {
                            Text("Student \(s) · teacher \(t)").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        placeholder("Run 22 · distillation")
                    }
                }
                Card("Stage durations", symbol: "timer") {
                    let rows = model.stages.compactMap { s in model.records[s.id]?.duration.map { (s, $0) } }
                    if rows.isEmpty {
                        placeholder("No completed stages")
                    } else {
                        Chart(rows, id: \.0.id) { s, d in
                            BarMark(x: .value("Stage", s.label), y: .value("Minutes", d / 60))
                                .foregroundStyle(s.phase.color.gradient)
                                .accessibilityLabel(s.shortName)
                                .accessibilityValue(Fmt.duration(d))
                        }
                        .chartYAxisLabel("minutes")
                        .frame(height: 220)
                    }
                }
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 160)
    }

    // MARK: Activity

    private var activity: some View {
        Card("Recent activity", symbol: "clock.arrow.circlepath") {
            let recent = model.records.values.filter { $0.finishedAt != nil }
                .sorted { $0.finishedAt! > $1.finishedAt! }.prefix(8)
            if recent.isEmpty {
                placeholder("Nothing has finished yet")
            } else {
                ForEach(Array(recent), id: \.stage) { r in
                    Button { model.selection = .stage(r.stage) } label: {
                        HStack {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            Text(r.stage.stageShortName).lineLimit(1)
                            Spacer()
                            Text(Fmt.duration(r.duration)).foregroundStyle(.secondary).monospacedDigit()
                            Text(Fmt.relative(r.finishedAt)).foregroundStyle(.secondary).frame(width: 110, alignment: .trailing)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .font(.callout)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var console: some View {
        Card("Run console", symbol: "terminal",
             trailing: AnyView(Button("Open Logs") { model.selection = .logs }.buttonStyle(.link))) {
            let lines = model.runner.console.suffix(10)
            if lines.isEmpty {
                placeholder("Runs started here stream their output")
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines)) { l in
                        Text(l.text).font(.caption.monospaced()).foregroundStyle(l.level.color).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Pieces

struct PhaseColumn: View {
    @Environment(AppModel.self) private var model
    let phase: Phase
    let stages: [Stage]

    var body: some View {
        let done = stages.filter { model.records[$0.id] != nil }.count
        VStack(alignment: .leading, spacing: 8) {
            Label(phase.title, systemImage: phase.symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(phase.color)
            ProgressView(value: Double(done), total: Double(stages.count))
                .tint(phase.color)
            Text("\(done) of \(stages.count) · \(phase.blurb)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            WrapLayout(spacing: 5) {
                ForEach(stages) { s in
                    let status = model.status(of: s.id)
                    Button { model.selection = .stage(s.id) } label: {
                        Text(s.label)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .frame(minWidth: 26, minHeight: 20)
                            .padding(.horizontal, 2)
                            .foregroundStyle(status == .completed ? .white : .primary)
                            .background(fill(status), in: .rect(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("\(s.label) \(s.title) — \(status.title)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fill(_ s: StageStatus) -> some ShapeStyle {
        switch s {
        case .completed: AnyShapeStyle(phase.color.gradient)
        case .running: AnyShapeStyle(Color.blue.opacity(0.35))
        case .failed: AnyShapeStyle(Color.orange.opacity(0.3))
        case .queued: AnyShapeStyle(Color.purple.opacity(0.25))
        case .notStarted: AnyShapeStyle(Color.gray.opacity(0.15))
        }
    }
}

struct HorizontalBars: View {
    let items: [Insights.Count]
    var color: Color = .accentColor

    var body: some View {
        Chart(items) { item in
            BarMark(x: .value("Rows", item.value), y: .value("Name", item.name))
                .foregroundStyle(color.gradient)
                .annotation(position: .trailing, alignment: .leading) {
                    Text(Fmt.count(item.value)).font(.caption2).foregroundStyle(.secondary)
                }
        }
        .chartXAxis(.hidden)
        .chartYAxis { AxisMarks { AxisValueLabel().font(.caption) } }
        .frame(height: max(140, CGFloat(items.count) * 30))
    }
}

struct DistillChart: View {
    let scores: [Insights.CategoryScore]

    var body: some View {
        Chart(scores) { s in
            BarMark(x: .value("Pass rate", s.rate), y: .value("Category", s.category))
                .foregroundStyle(by: .value("Model", s.model))
                .position(by: .value("Model", s.model))
                .accessibilityValue("\(s.pass) of \(s.total)")
        }
        .chartXScale(domain: 0...1)
        .chartXAxis { AxisMarks(values: [0, 0.25, 0.5, 0.75, 1]) { v in
            AxisGridLine()
            AxisValueLabel { if let d = v.as(Double.self) { Text(Fmt.percent(d)) } }
        } }
        .chartForegroundStyleScale(["Student": Color.purple, "Teacher": Color.gray.opacity(0.6)])
        .chartLegend(position: .top, alignment: .leading)
        .frame(height: max(180, CGFloat(Set(scores.map(\.category)).count) * 26))
    }
}
