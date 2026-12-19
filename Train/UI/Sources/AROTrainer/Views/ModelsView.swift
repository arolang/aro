import SwiftUI
import Charts

struct ModelsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: TrainedModel.ID?

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(TrainedModel.Kind.allCases, id: \.self) { kind in
                    let group = model.models.filter { $0.kind == kind }
                    if !group.isEmpty {
                        Section(kind.title) {
                            ForEach(group) { m in
                                ModelRow(model: m).tag(m.id)
                            }
                        }
                    }
                }
            }
            .frame(minWidth: 260, idealWidth: 320, maxWidth: 420)
            .overlay {
                if model.models.isEmpty {
                    EmptyHint(title: "No models yet", symbol: "cube",
                              message: model.isRefreshingData ? "Looking…" : "Training stages (07, 18–25) write models here.")
                }
            }

            Group {
                if let m = model.models.first(where: { $0.id == selection }) {
                    ModelDetail(trained: m).id(m.id)
                } else {
                    EmptyHint(title: "Select a model", symbol: "cube.transparent",
                              message: "See how it was trained, what data went into it and how it scores — then test it in the Playground.")
                }
            }
            .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Models")
        .navigationSubtitle("\(model.models.count) found · \(model.mode.title)")
        .toolbar {
            ToolbarItem {
                Button { model.refreshData() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .help("Look for models again")
            }
        }
        .onAppear { if selection == nil { selection = model.models.first?.id } }
    }
}

struct ModelRow: View {
    let model: TrainedModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: model.kind.symbol)
                .font(.title3)
                .foregroundStyle(.pink.gradient)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(Fmt.bytes(model.size))
                    if let q = model.quantization { Text("· \(q)") }
                    Text("· \(Fmt.relative(model.modified))")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct ModelDetail: View {
    @Environment(AppModel.self) private var model
    let trained: TrainedModel

    var body: some View {
        let summary = ModelCatalog.metaSummary(trained.metaURL)
        let flags = ModelCatalog.metaFlags(trained.metaURL)
        let rows = ModelCatalog.rowsByTask(trained.metaURL)
        let nodeID = model.graph?.artifactID(forModelPath: trained.url, tree: model.tree)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(nodeID)
                if !flags.isEmpty {
                    ForEach(flags, id: \.self) { f in
                        Label(f, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.orange.opacity(0.1), in: .rect(cornerRadius: 10))
                    }
                }
                if !summary.isEmpty {
                    Card("Training run", symbol: "brain") { KeyValueGrid(rows: summary) }
                }
                if !rows.isEmpty {
                    Card("Training rows by task", symbol: "chart.bar.doc.horizontal") {
                        HorizontalBars(items: rows, color: .purple)
                    }
                }
                evaluation
                if let nodeID { lineage(nodeID) }
            }
            .padding(24)
        }
        .background { HeroBackground(tint: .pink) }
    }

    private func header(_ nodeID: String?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: trained.kind.symbol)
                    .font(.system(size: 30))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .background(Color.pink.gradient, in: .rect(cornerRadius: 16, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(trained.name).font(.system(.title2, design: .rounded).weight(.bold)).textSelection(.enabled)
                    HStack(spacing: 8) {
                        Tag(text: trained.kind.title, color: .pink)
                        if let q = trained.quantization { Tag(text: q) }
                        Tag(text: Fmt.bytes(trained.size), symbol: "internaldrive")
                        if let b = trained.base { Tag(text: "from \(b)", symbol: "arrow.turn.down.right") }
                    }
                }
            }
            HStack(spacing: 10) {
                Button { model.test(trained) } label: { Label("Test in Playground", systemImage: "text.bubble.fill") }
                    .buttonStyle(.glassProminent)
                if let nodeID {
                    Button { model.showInFlow(nodeID) } label: { Label("Show Lineage", systemImage: "point.3.connected.trianglepath.dotted") }
                        .buttonStyle(.glass)
                }
                Button { model.reveal(trained.url) } label: { Label("Reveal", systemImage: "folder") }
                    .buttonStyle(.glass)
                Button { model.showData(trained.url) } label: { Label("Browse Files", systemImage: "doc.text.magnifyingglass") }
                    .buttonStyle(.glass)
            }
            if !trained.canServe {
                Text("An adapter is tested through mlx_lm on its base model; aro ask serves fused weights only.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var evaluation: some View {
        let tree = model.tree
        if trained.kind == .release || trained.url.path.hasPrefix(tree.releaseDir.path) {
            let gate = model.insights?.gate ?? Insights.gate(releaseDir: tree.releaseDir)
            Card("Promotion gate", symbol: "checkmark.seal") {
                HStack(spacing: 16) {
                    StatTile(title: "Syntax pass", value: Fmt.percent(gate.syntaxPassRate), symbol: "checkmark.seal.fill", tint: .green)
                    StatTile(title: "Functional", value: Fmt.percent(gate.functionalPassRate),
                             caption: gate.functionalLow.map { "CI \(Fmt.percent($0))–\(Fmt.percent(gate.functionalHigh))" },
                             symbol: "bolt.fill", tint: .orange)
                    StatTile(title: "Reply rate", value: Fmt.percent(gate.replyRate), symbol: "text.bubble.fill", tint: .blue)
                    StatTile(title: "Tool leaks", value: Fmt.percent(gate.toolLeakRate), symbol: "drop.triangle", tint: .red)
                }
                if !gate.stages.isEmpty {
                    WrapLayout(spacing: 6) {
                        ForEach(gate.stages, id: \.name) { s in
                            Tag(text: "\(s.name): \(s.status)", color: s.status == "passed" ? .green : s.status == "failed" ? .red : .secondary)
                        }
                    }
                }
            }
        } else if trained.name.contains("distill"), let scores = model.insights?.distillScores, !scores.isEmpty {
            Card("Distillation eval", symbol: "person.2.wave.2") {
                DistillChart(scores: scores)
            }
        }
    }

    private func lineage(_ nodeID: String) -> some View {
        let g = model.graph
        let up = g?.upstream(of: nodeID) ?? []
        let stages = (g?.stages ?? []).filter { up.contains($0.id) }
        let sources = up.compactMap { g?.artifacts[$0] }.filter { [.source, .corpus, .history].contains($0.kind) }
        return Card("What went into it", symbol: "arrow.triangle.merge") {
            Text("\(stages.count) stages and \(sources.count) sources feed this model.")
                .foregroundStyle(.secondary)
            ForEach(Phase.allCases) { phase in
                let ps = stages.filter { $0.phase == phase }
                if !ps.isEmpty {
                    HStack(alignment: .firstTextBaseline) {
                        Label(phase.title, systemImage: phase.symbol)
                            .foregroundStyle(phase.color)
                            .frame(width: 150, alignment: .leading)
                        WrapLayout(spacing: 5) {
                            ForEach(ps) { s in
                                Button { model.selection = .stage(s.id) } label: {
                                    HStack(spacing: 4) {
                                        StatusGlyph(status: model.status(of: s.id)).scaleEffect(0.8)
                                        Text("\(s.label) \(s.shortName)")
                                    }
                                    .font(.caption)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(phase.color.opacity(0.1), in: .capsule)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            if !sources.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Label("Sources", systemImage: "doc.on.doc").frame(width: 150, alignment: .leading)
                    FlowTags(tags: sources.map(\.title).sorted())
                }
            }
        }
    }
}
