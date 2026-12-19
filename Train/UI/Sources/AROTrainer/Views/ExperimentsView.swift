import SwiftUI
import Charts

struct ExperimentsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: ExperimentRun.ID?
    @State private var filter = ""
    @State private var sortOrder = [KeyPathComparator(\ExperimentRun.id, order: .reverse)]

    private var runs: [ExperimentRun] {
        let base = filter.isEmpty ? model.experiments
            : model.experiments.filter { $0.notebook.localizedCaseInsensitiveContains(filter) || $0.runName.localizedCaseInsensitiveContains(filter) }
        return base.sorted(using: sortOrder)
    }

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                if !model.experiments.isEmpty { retentionChart.padding(16) }
                Table(runs, selection: $selection, sortOrder: $sortOrder) {
                    TableColumn("When", value: \.timestamp) { r in Text(r.timestamp).monospacedDigit() }
                        .width(min: 140, ideal: 160)
                    TableColumn("Writer", value: \.notebook) { r in Text(r.notebook).font(.body.monospaced()) }
                        .width(min: 90, ideal: 150)
                    TableColumn("Rows in") { r in Text(Fmt.exact(r.rowsIn)).monospacedDigit() }
                        .width(70)
                    TableColumn("Rows out") { r in Text(Fmt.exact(r.rowsOut)).monospacedDigit() }
                        .width(70)
                    TableColumn("Retention") { r in
                        HStack {
                            ProgressView(value: r.retention ?? 0).tint(tint(r.retention)).frame(width: 60)
                            Text(Fmt.percent(r.retention)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .width(130)
                    TableColumn("aro", value: \.aroVersion).width(min: 50, ideal: 70)
                    TableColumn("Session", value: \.session) { r in Text(r.session).foregroundStyle(.secondary).lineLimit(1) }
                }
                .overlay {
                    if model.experiments.isEmpty {
                        EmptyHint(title: "No experiments recorded", symbol: "flask",
                                  message: "Every pair writer logs its rows in, rows out and config to \(model.tree.experimentsDB.lastPathComponent).")
                    }
                }
            }
            .frame(minHeight: 280)

            detail
                .frame(minHeight: 160, idealHeight: 260)
        }
        .navigationTitle("Experiments")
        .navigationSubtitle("\(model.experiments.count) runs")
        .searchable(text: $filter, placement: .toolbar, prompt: "Filter by writer")
    }

    private func tint(_ r: Double?) -> Color {
        guard let r else { return .gray }
        return r > 0.8 ? .green : r > 0.4 ? .orange : .red
    }

    private var retentionChart: some View {
        let byWriter = Dictionary(grouping: model.experiments.filter { $0.rowsIn != nil }, by: \.notebook)
            .compactMap { k, v -> (String, Int, Int)? in
                guard let latest = v.max(by: { $0.id < $1.id }) else { return nil }
                return (k, latest.rowsIn ?? 0, latest.rowsOut ?? 0)
            }
            .sorted { $0.0 < $1.0 }
        return Chart {
            ForEach(byWriter, id: \.0) { name, rowsIn, rowsOut in
                BarMark(x: .value("Writer", name), y: .value("Rows", rowsIn))
                    .foregroundStyle(by: .value("Kind", "Candidates"))
                    .position(by: .value("Kind", "Candidates"))
                BarMark(x: .value("Writer", name), y: .value("Rows", rowsOut))
                    .foregroundStyle(by: .value("Kind", "Kept"))
                    .position(by: .value("Kind", "Kept"))
            }
        }
        .chartForegroundStyleScale(["Candidates": Color.gray.opacity(0.4), "Kept": Color.teal])
        .chartLegend(position: .top, alignment: .leading)
        .frame(height: 170)
    }

    @ViewBuilder
    private var detail: some View {
        if let r = model.experiments.first(where: { $0.id == selection }) {
            ScrollView {
                HStack(alignment: .top, spacing: 12) {
                    jsonBlock("Metrics", r.metrics)
                    jsonBlock("Config", r.config)
                    jsonBlock("Artifacts", r.artifacts)
                    if !r.dropReasons.isEmpty { jsonBlock("Drop reasons", r.dropReasons) }
                }
                .padding()
            }
        } else {
            EmptyHint(title: "Select a run", symbol: "flask")
        }
    }

    private func jsonBlock(_ title: String, _ json: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            CodeBlock(code: ExperimentsStore.pretty(json), language: "json")
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
