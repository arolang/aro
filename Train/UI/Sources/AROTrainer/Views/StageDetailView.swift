import SwiftUI
import Charts

struct StageDetailView: View {
    @Environment(AppModel.self) private var model
    let stageID: String
    @State private var metric: MetricKind = .loss
    @State private var ioFacts: [String: DataInspector.Entry?] = [:]

    private var stage: Stage? { model.graph?.stageByID[stageID] }

    var body: some View {
        Group {
            if let stage {
                content(stage)
            } else {
                EmptyHint(title: "Unknown stage", symbol: "questionmark.circle", message: stageID)
            }
        }
        .navigationTitle(stage.map { "\($0.label) \($0.shortName)" } ?? stageID)
        .navigationSubtitle(stage?.phase.title ?? "")
        .task(id: stageID) { await loadFacts() }
    }

    private func loadFacts() async {
        guard let stage else { return }
        let tree = model.tree
        let specs = stage.inputs + stage.outputs
        ioFacts = await Task.detached(priority: .utility) {
            var out: [String: DataInspector.Entry?] = [:]
            for s in specs { if let u = tree.resolve(s) { out[s] = DataInspector.entry(u) } }
            return out
        }.value
    }

    private func content(_ stage: Stage) -> some View {
        let status = model.status(of: stage.id)
        let log = model.logs.log(stage.id, dir: model.tree.stageLogsDir)
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header(stage, status)
                HStack(alignment: .top, spacing: 16) {
                    ioCard("Reads", specs: stage.inputs, symbol: "arrow.down.to.line")
                    ioCard("Writes", specs: stage.outputs, symbol: "arrow.up.to.line")
                }
                if let log { metricsCard(log) }
                chartImage(stage)
                experimentsCard(stage)
                logTail(stage, log)
            }
            .padding(24)
        }
        .background { HeroBackground(tint: stage.phase.color) }
    }

    // MARK: Header

    private func header(_ stage: Stage, _ status: StageStatus) -> some View {
        let record = model.records[stage.id]
        let plan = model.plan(for: stage.id)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                Text(stage.label)
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 72)
                    .background(stage.phase.color.gradient, in: .rect(cornerRadius: 18, style: .continuous))
                VStack(alignment: .leading, spacing: 6) {
                    Text(stage.title).font(.system(.title, design: .rounded).weight(.bold))
                    HStack(spacing: 8) {
                        StatusPill(status: status)
                        Tag(text: stage.phase.title, color: stage.phase.color, symbol: stage.phase.symbol)
                        Tag(text: stage.isScript ? "scripts/\(stage.id).py" : "notebooks/\(stage.id).ipynb", symbol: "doc")
                        if !stage.cacheable { Tag(text: "never cached", color: .orange, symbol: "arrow.triangle.2.circlepath") }
                    }
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Button { model.run(stage: stage.id) } label: {
                    Label(plan.count > 1 ? "Run with \(plan.count - 1) Prerequisites" : "Run Stage", systemImage: "play.fill")
                }
                .buttonStyle(.glassProminent)
                .disabled(model.runner.isRunning)
                .help(plan.count > 1 ? "Runs \(plan.joined(separator: ", "))" : "training.sh --exact \(stage.label)")

                Menu {
                    Button("Run Only This Stage") { model.run(stage: stage.id, withPrerequisites: false) }
                    Button("Run Pipeline From Here") { model.runPipeline(from: stage.id) }
                    Divider()
                    Button("Force Re-run") {
                        model.runOptions.force = true
                        model.run(stage: stage.id, withPrerequisites: false)
                        model.runOptions.force = false
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .menuStyle(.button)
                .buttonStyle(.glass)
                .fixedSize()
                .disabled(model.runner.isRunning)

                Button { model.showInFlow(stage.id) } label: { Label("Show in Data Flow", systemImage: "point.3.connected.trianglepath.dotted") }
                    .buttonStyle(.glass)
                Button { model.open(sourceURL(stage)) } label: { Label("Open Source", systemImage: "arrow.up.forward.app") }
                    .buttonStyle(.glass)
                Spacer()
            }
            if let record {
                HStack(spacing: 24) {
                    metric("Finished", record.finishedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—")
                    metric("Duration", Fmt.duration(record.duration))
                    metric("Inputs digested", "\(record.inputs.count)")
                    metric("Outputs recorded", "\(record.outputs.count)")
                    metric("Fingerprint", String(record.fingerprint.prefix(10)))
                }
            } else if !stage.uncacheableReason.isEmpty {
                Text(stage.uncacheableReason).foregroundStyle(.secondary)
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.medium).monospacedDigit()).textSelection(.enabled)
        }
    }

    private func sourceURL(_ stage: Stage) -> URL {
        stage.isScript ? model.tree.trainDir.appending(path: "scripts/\(stage.id).py")
                       : model.tree.trainDir.appending(path: "notebooks/\(stage.id).ipynb")
    }

    // MARK: I/O

    private func ioCard(_ title: String, specs: [String], symbol: String) -> some View {
        Card(title, symbol: symbol) {
            if specs.isEmpty {
                Text("Nothing declared").foregroundStyle(.secondary)
            }
            ForEach(specs, id: \.self) { spec in
                ioRow(spec)
            }
        }
    }

    private func ioRow(_ spec: String) -> some View {
        let group = ArtifactGrouping.group(spec)
        let url = model.tree.resolve(spec)
        let entry = ioFacts[spec] ?? nil
        let optional = spec.hasSuffix("?")
        return HStack(spacing: 8) {
            Image(systemName: spec.hasPrefix("pairs:") ? ArtifactKind.pairs.symbol : group?.kind.symbol ?? "questionmark")
                .foregroundStyle(spec.hasPrefix("pairs:") ? ArtifactKind.pairs.color : group?.kind.color ?? .gray)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(spec).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(describe(spec, url: url, entry: entry, optional: optional))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let url, entry != nil {
                Button { model.showData(url) } label: { Image(systemName: "eye") }
                    .buttonStyle(.borderless)
                    .help("Inspect")
            }
            if let id = spec.hasPrefix("pairs:") ? PipelineGraph.poolID : group?.id {
                Button { model.showInFlow(id) } label: { Image(systemName: "point.3.connected.trianglepath.dotted") }
                    .buttonStyle(.borderless)
                    .help("Show in Data Flow")
            }
        }
        .padding(.vertical, 2)
    }

    private func describe(_ spec: String, url: URL?, entry: DataInspector.Entry?, optional: Bool) -> String {
        if spec == "pairs:<" { return "every row earlier stages wrote (dedup context)" }
        if spec == "pairs:*" { return "every row in the pool (\(Fmt.exact(model.insights?.poolRows)) pairs)" }
        if spec.hasPrefix("pairs:") {
            let tag = String(spec.dropFirst(6)).trimmingCharacters(in: ["?"])
            let n = model.insights?.poolTags.first { $0.name == tag }?.value
            return "pool rows tagged \(tag)" + (n.map { " · \($0.formatted()) rows" } ?? "")
        }
        if spec == "aro" { return model.tools.aro ?? "aro binary" }
        if spec.hasPrefix("env:") { return "$\(spec.dropFirst(4)) = \(ProcessInfo.processInfo.environment[String(spec.dropFirst(4))] ?? "unset")" }
        if spec.hasPrefix("git:") { return "commits touching these paths" }
        guard url != nil else { return "" }
        guard let entry else { return optional ? "optional — not produced" : "missing" }
        if entry.isDirectory { return "directory · " + Fmt.relative(entry.modified) }
        return Fmt.bytes(entry.size) + " · " + Fmt.relative(entry.modified)
    }

    // MARK: Metrics

    @ViewBuilder
    private func metricsCard(_ log: ParsedLog) -> some View {
        let available = MetricKind.allCases.filter { !(log.samples[$0] ?? []).isEmpty }
        if !available.isEmpty {
            let kind = available.contains(metric) ? metric : available[0]
            let samples = log.samples[kind] ?? []
            Card("Metrics", symbol: "chart.xyaxis.line",
                 trailing: AnyView(Picker("Metric", selection: $metric) {
                     ForEach(available) { Text($0.label).tag($0) }
                 }.pickerStyle(.segmented).fixedSize())) {
                Chart(samples) { s in
                    LineMark(x: .value("Update", s.index), y: .value(kind.label, s.value))
                        .foregroundStyle(kind.color)
                        .interpolationMethod(.monotone)
                    AreaMark(x: .value("Update", s.index), y: .value(kind.label, s.value))
                        .foregroundStyle(LinearGradient(colors: [kind.color.opacity(0.25), .clear], startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                }
                .chartYScale(domain: .automatic(includesZero: kind == .progress))
                .frame(height: 220)
                HStack(spacing: 24) {
                    metric("Samples", "\(samples.count)")
                    metric("Latest", Fmt.number(samples.last?.value))
                    metric("Min", Fmt.number(samples.map(\.value).min()))
                    metric("Max", Fmt.number(samples.map(\.value).max()))
                }
            }
        }
    }

    // MARK: Chart image written by the stage

    @ViewBuilder
    private func chartImage(_ stage: Stage) -> some View {
        if let url = latestChart(stage), let image = NSImage(contentsOf: url) {
            Card("Stage chart", symbol: "photo",
                 trailing: AnyView(Text(url.deletingLastPathComponent().lastPathComponent).font(.caption).foregroundStyle(.secondary))) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 420)
                    .clipShape(.rect(cornerRadius: 10))
                    .onTapGesture(count: 2) { model.open(url) }
            }
        }
    }

    private func latestChart(_ stage: Stage) -> URL? {
        let days = DataInspector.list(model.tree.chartsDir).filter(\.isDirectory).map(\.url).sorted { $0.path > $1.path }
        for d in days {
            let png = d.appending(path: "\(stage.id).png")
            if DataInspector.exists(png).exists { return png }
        }
        return nil
    }

    // MARK: Experiments

    @ViewBuilder
    private func experimentsCard(_ stage: Stage) -> some View {
        let tags = Set(stage.pairTags)
        let runs = model.experiments.filter { tags.contains($0.notebook) }
        if !runs.isEmpty {
            Card("Pair-writer runs", symbol: "flask",
                 trailing: AnyView(Button("All Experiments") { model.selection = .experiments }.buttonStyle(.link))) {
                Chart(runs.prefix(40)) { r in
                    BarMark(x: .value("Run", r.timestamp), y: .value("Rows in", r.rowsIn ?? 0))
                        .foregroundStyle(.gray.opacity(0.35))
                    BarMark(x: .value("Run", r.timestamp), y: .value("Rows out", r.rowsOut ?? 0))
                        .foregroundStyle(stage.phase.color.gradient)
                }
                .chartXAxis(.hidden)
                .frame(height: 140)
                ForEach(runs.prefix(6)) { r in
                    HStack {
                        Text(r.notebook).font(.callout.monospaced())
                        Text(r.timestamp).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Fmt.exact(r.rowsIn)) → \(Fmt.exact(r.rowsOut))").monospacedDigit()
                        Text(Fmt.percent(r.retention)).foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                    }
                    .font(.callout)
                }
            }
        }
    }

    // MARK: Log

    private func logTail(_ stage: Stage, _ log: ParsedLog?) -> some View {
        Card("Log", symbol: "text.alignleft",
             trailing: AnyView(HStack {
                 if let log { Text("\(log.lines.count) lines · \(Fmt.bytes(log.size))").font(.caption).foregroundStyle(.secondary) }
                 Button("Open Full Log") { model.showLog(stage.id) }.buttonStyle(.link)
             })) {
            if let log, !log.lines.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(log.lines.suffix(40)) { l in
                        Text(l.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(l.level.color)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No log yet — this stage has not run in the \(model.mode.title.lowercased()) tree.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
