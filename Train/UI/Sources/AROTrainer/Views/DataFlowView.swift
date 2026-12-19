import SwiftUI

enum Lineage: String, CaseIterable, Identifiable {
    case both, upstream, downstream
    var id: String { rawValue }
    var title: String {
        switch self {
        case .both: "Lineage"
        case .upstream: "Upstream"
        case .downstream: "Downstream"
        }
    }
    var symbol: String {
        switch self {
        case .both: "arrow.left.arrow.right"
        case .upstream: "arrow.left"
        case .downstream: "arrow.right"
        }
    }
}

struct ArtifactFacts: Sendable {
    var exists: Bool
    var size: Int64?
    var modified: Date?
}

struct DataFlowView: View {
    @Environment(AppModel.self) private var model
    @State private var options = GraphOptions()
    @State private var layout: GraphLayout?
    @State private var zoom: CGFloat = 0.8
    @State private var pinchBase: CGFloat?
    @State private var selected: String?
    @State private var lineage: Lineage = .both
    @State private var showInspector = true
    @State private var facts: [String: ArtifactFacts] = [:]
    @State private var search = ""

    var body: some View {
        Group {
            if let graph = model.graph, let layout {
                canvas(graph, layout)
            } else if let error = model.graphError {
                EmptyHint(title: "Stage graph unavailable", symbol: "exclamationmark.triangle", message: error)
            } else {
                ProgressView("Reading lib/stage_graph.py…")
            }
        }
        .navigationTitle("Data Flow")
        .navigationSubtitle(subtitle)
        .searchable(text: $search, placement: .toolbar, prompt: "Find a stage or artefact")
        .onSubmit(of: .search) { jumpToSearch() }
        .toolbar { toolbar }
        .inspector(isPresented: $showInspector) {
            FlowInspector(selected: $selected, facts: facts)
                .inspectorColumnWidth(min: 300, ideal: 360, max: 480)
        }
        .task(id: model.graph?.stages.count) { relayout(); await loadFacts() }
        .onChange(of: options) { relayout() }
        .onChange(of: model.mode) { Task { await loadFacts() } }
        .onAppear {
            if let focus = model.flowFocus { selected = focus; model.flowFocus = nil }
        }
        .onChange(of: model.flowFocus) { _, new in
            if let new { selected = new; model.flowFocus = nil }
        }
    }

    private var subtitle: String {
        guard let g = model.graph else { return "" }
        return "\(g.stages.count) stages · \(g.artifacts.count) artefacts"
    }

    private func relayout() {
        guard let g = model.graph else { return }
        layout = GraphLayout.make(g, options: options)
    }

    private func loadFacts() async {
        guard let g = model.graph else { return }
        let tree = model.tree
        let artifacts = Array(g.artifacts.values)
        facts = await Task.detached(priority: .utility) {
            var out: [String: ArtifactFacts] = [:]
            for a in artifacts {
                let urls = a.specs.compactMap { tree.resolve($0) }
                guard !urls.isEmpty else { continue }
                var exists = false, total: Int64 = 0, newest: Date?
                for u in urls {
                    guard let e = DataInspector.entry(u) else { continue }
                    exists = true
                    total += e.isDirectory ? DataInspector.directorySize(u, limit: 5_000) : (e.size ?? 0)
                    if let m = e.modified, m > (newest ?? .distantPast) { newest = m }
                }
                out[a.id] = ArtifactFacts(exists: exists, size: exists ? total : nil, modified: newest)
            }
            return out
        }.value
    }

    private func jumpToSearch() {
        guard let g = model.graph, !search.isEmpty else { return }
        let q = search.lowercased()
        if let s = g.stages.first(where: { $0.id.lowercased().contains(q) || $0.title.lowercased().contains(q) }) {
            selected = s.id
        } else if let a = g.artifacts.values.first(where: { $0.title.lowercased().contains(q) || $0.id.lowercased().contains(q) }) {
            selected = a.id
        }
    }

    // MARK: Highlight

    private struct Lit {
        let nodes: Set<String>
        let edges: Set<String>
    }

    /// The selected node's lineage: nodes and the edges along it, walked once.
    private func lit(_ g: PipelineGraph, _ layout: GraphLayout) -> Lit? {
        guard let sel = selected else { return nil }
        let up = lineage != .downstream ? g.upstream(of: sel, includeToolchain: options.showToolchain).union([sel]) : [sel]
        let down = lineage != .upstream ? g.downstream(of: sel, includeToolchain: options.showToolchain).union([sel]) : [sel]
        let edges = layout.edges.filter { e in
            (up.contains(e.from) && up.contains(e.to)) || (down.contains(e.from) && down.contains(e.to))
        }
        return Lit(nodes: up.union(down), edges: Set(edges.map(\.id)))
    }

    // MARK: Canvas

    private func canvas(_ g: PipelineGraph, _ layout: GraphLayout) -> some View {
        let l = lit(g, layout)
        let lit = l?.nodes
        let litEdges = l?.edges ?? []
        let stages = g.stageByID
        return ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .contentShape(.rect)
                        .onTapGesture { selected = nil }

                    Canvas { ctx, _ in
                        for e in layout.edges {
                            guard let a = layout.frames[e.from], let b = layout.frames[e.to] else { continue }
                            let on = lit == nil || litEdges.contains(e.id)
                            var path = Path()
                            let start = CGPoint(x: a.maxX, y: a.midY)
                            let end = CGPoint(x: b.minX, y: b.midY)
                            if end.x > start.x {
                                let dx = max(50, (end.x - start.x) * 0.5)
                                path.move(to: start)
                                path.addCurve(to: end, control1: CGPoint(x: start.x + dx, y: start.y),
                                              control2: CGPoint(x: end.x - dx, y: end.y))
                            } else {
                                // A rewrite drawn backwards: loop out and back in.
                                let lift = max(a.maxY, b.maxY) + 40
                                path.move(to: start)
                                path.addCurve(to: end, control1: CGPoint(x: start.x + 160, y: lift),
                                              control2: CGPoint(x: end.x - 160, y: lift))
                            }
                            let color = color(for: e.from, g, stages)
                            let style = StrokeStyle(lineWidth: on && lit != nil ? 2.4 : 1.2, lineCap: .round,
                                                    dash: e.role == .context ? [4, 5] : (end.x <= start.x ? [8, 4] : []))
                            ctx.stroke(path, with: .color(color.opacity(on ? (lit == nil ? 0.45 : 0.9) : 0.06)), style: style)
                            if on {
                                // Arrow head.
                                var head = Path()
                                head.move(to: end)
                                head.addLine(to: CGPoint(x: end.x - 7, y: end.y - 4))
                                head.addLine(to: CGPoint(x: end.x - 7, y: end.y + 4))
                                head.closeSubpath()
                                ctx.fill(head, with: .color(color.opacity(lit == nil ? 0.5 : 0.9)))
                            }
                        }
                    }
                    .frame(width: layout.size.width, height: layout.size.height)
                    .allowsHitTesting(false)

                    ForEach(Array(layout.frames.keys), id: \.self) { id in
                        if let f = layout.frames[id] {
                            node(id, g, stages)
                                .frame(width: f.width, height: f.height)
                                .opacity(lit == nil || lit!.contains(id) ? 1 : 0.22)
                                .position(x: f.midX, y: f.midY)
                                .id(id)
                                .onTapGesture { selected = (selected == id ? nil : id) }
                        }
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height)
                .scaleEffect(zoom, anchor: .topLeading)
                .frame(width: layout.size.width * zoom, height: layout.size.height * zoom, alignment: .topLeading)
                .animation(.smooth(duration: 0.25), value: selected)
            }
            .background(.background)
            .gesture(
                MagnifyGesture()
                    .onChanged { v in
                        let base = pinchBase ?? zoom
                        pinchBase = base
                        zoom = min(2, max(0.25, base * v.magnification))
                    }
                    .onEnded { _ in pinchBase = nil }
            )
            .overlay(alignment: .bottomLeading) { legend.padding(16) }
            .overlay(alignment: .bottomTrailing) { zoomControls.padding(16) }
            .onChange(of: selected) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    private func color(for id: String, _ g: PipelineGraph, _ stages: [String: Stage]) -> Color {
        if let s = stages[id] { return s.phase.color }
        return g.artifacts[id]?.kind.color ?? .gray
    }

    @ViewBuilder
    private func node(_ id: String, _ g: PipelineGraph, _ stages: [String: Stage]) -> some View {
        if let s = stages[id] {
            StageNode(stage: s, status: model.status(of: s.id), selected: selected == id)
        } else if let a = g.artifacts[id] {
            ArtifactNode(artifact: a, facts: facts[id], selected: selected == id,
                         tagCount: a.id == PipelineGraph.poolID ? model.insights?.poolRows : nil)
        }
    }

    // MARK: Floating controls (glass: functional layer over content)

    private var legend: some View {
        GlassEffectContainer {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    ForEach(Phase.allCases) { p in
                        HStack(spacing: 5) {
                            Circle().fill(p.color).frame(width: 8, height: 8)
                            Text(p.title).fixedSize()
                        }
                    }
                }
                HStack(spacing: 12) {
                    ForEach([ArtifactKind.source, .corpus, .work, .pairs, .model, .release], id: \.self) { k in
                        HStack(spacing: 4) {
                            Image(systemName: k.symbol).foregroundStyle(k.color)
                            Text(k.title).fixedSize()
                        }
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "line.diagonal").foregroundStyle(.secondary)
                        Text("dashed: rewritten or not produced").fixedSize()
                    }
                }
            }
            .font(.caption)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
        }
    }

    private var zoomControls: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 0) {
                Button { zoom = max(0.25, zoom - 0.15) } label: { Image(systemName: "minus").frame(width: 30, height: 26) }
                    .help("Zoom out")
                Text("\(Int(zoom * 100))%")
                    .font(.caption.monospacedDigit())
                    .frame(width: 44)
                Button { zoom = min(2, zoom + 0.15) } label: { Image(systemName: "plus").frame(width: 30, height: 26) }
                    .help("Zoom in")
                Button { zoom = 0.55 } label: { Image(systemName: "arrow.down.right.and.arrow.up.left").frame(width: 30, height: 26) }
                    .help("Zoom to overview")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Menu {
                Picker("Highlight", selection: $lineage) {
                    ForEach(Lineage.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(lineage.title, systemImage: lineage.symbol)
            }
            .help("Which way to follow the selected node")

            Menu {
                Toggle("Toolchain Gate (aro + catalogs)", isOn: $options.showToolchain)
                Toggle("Dedup Context (earlier pairs)", isOn: $options.showContext)
                Toggle("Git History", isOn: $options.showHistory)
                Toggle("Release Settings", isOn: $options.showEnv)
            } label: {
                Label("Show", systemImage: "line.3.horizontal.decrease.circle")
            }
            .help("Choose which inputs to draw")
        }
        ToolbarItem(placement: .automatic) {
            Button { showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
                .help("Show or hide the inspector")
        }
    }
}

// MARK: - Nodes

struct StageNode: View {
    let stage: Stage
    let status: StageStatus
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text(stage.label)
                .font(.system(.callout, design: .rounded).weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(stage.phase.color.gradient, in: .rect(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(stage.shortName)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(stage.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            StatusGlyph(status: status)
        }
        .padding(.horizontal, 10)
        .background(.background, in: .rect(cornerRadius: 14, style: .continuous))
        .background(stage.phase.color.opacity(0.08), in: .rect(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? stage.phase.color : stage.phase.color.opacity(0.35), lineWidth: selected ? 2.5 : 1)
        }
        .shadow(color: .black.opacity(selected ? 0.18 : 0.06), radius: selected ? 10 : 3, y: 2)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Stage \(stage.label), \(stage.title), \(status.title)")
    }
}

struct ArtifactNode: View {
    let artifact: Artifact
    let facts: ArtifactFacts?
    let selected: Bool
    var tagCount: Int?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: artifact.kind.symbol)
                .foregroundStyle(artifact.kind.color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(artifact.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .background(artifact.kind.color.opacity(0.10), in: .capsule)
        .background(.background, in: .capsule)
        .overlay {
            Capsule().strokeBorder(selected ? artifact.kind.color : artifact.kind.color.opacity(0.3),
                                   style: StrokeStyle(lineWidth: selected ? 2.5 : 1, dash: missing ? [3, 3] : []))
        }
        .opacity(missing ? 0.7 : 1)
        .contentShape(.capsule)
        .accessibilityElement(children: .combine)
    }

    private var missing: Bool { facts.map { !$0.exists } ?? false }

    private var detail: String {
        if let tagCount { return "\(tagCount.formatted()) pairs" }
        if let f = facts {
            if !f.exists { return "not produced yet" }
            if let s = f.size { return Fmt.bytes(s) + (f.modified.map { " · " + Fmt.relative($0) } ?? "") }
        }
        return artifact.subtitle
    }
}

// MARK: - Inspector

struct FlowInspector: View {
    @Environment(AppModel.self) private var model
    @Binding var selected: String?
    let facts: [String: ArtifactFacts]

    var body: some View {
        ScrollView {
            if let g = model.graph, let id = selected {
                if let s = g.stageByID[id] {
                    stage(s, g)
                } else if let a = g.artifacts[id] {
                    artifact(a, g)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Select a node").font(.title3.weight(.semibold))
                    Text("Click a stage or an artefact to follow its data. Upstream is everything that flows into it — for a model, every source and stage that shaped its training data.")
                        .foregroundStyle(.secondary)
                    if let g = model.graph {
                        Divider()
                        Text("Models").font(.headline)
                        ForEach(g.artifacts.values.filter { $0.kind == .model || $0.kind == .release }.sorted { $0.title < $1.title }) { a in
                            Button { selected = a.id } label: {
                                Label(a.title, systemImage: a.kind.symbol)
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Stage

    private func stage(_ s: Stage, _ g: PipelineGraph) -> some View {
        let status = model.status(of: s.id)
        let record = model.records[s.id]
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Tag(text: s.phase.title, color: s.phase.color, symbol: s.phase.symbol)
                Tag(text: s.isScript ? "script" : "notebook")
                if !s.cacheable { Tag(text: "never cached", color: .orange) }
            }
            Text("\(s.label) · \(s.shortName)").font(.title3.weight(.semibold))
            Text(s.title).foregroundStyle(.secondary)
            StatusPill(status: status)
            if let record {
                KeyValueGrid(rows: [
                    ("Finished", record.finishedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—"),
                    ("Duration", Fmt.duration(record.duration)),
                    ("Fingerprint", String(record.fingerprint.prefix(12))),
                ])
            }
            HStack {
                Button { model.run(stage: s.id) } label: { Label("Run", systemImage: "play.fill") }
                    .buttonStyle(.glassProminent)
                    .disabled(model.runner.isRunning)
                Button("Open Stage") { model.selection = .stage(s.id) }
                    .buttonStyle(.glass)
            }
            if !s.uncacheableReason.isEmpty {
                Text(s.uncacheableReason).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            nodeList("Reads", ids: g.edges.filter { $0.to == s.id }.map(\.from), g)
            nodeList("Writes", ids: g.edges.filter { $0.from == s.id }.map(\.to), g)
            if !s.pairTags.isEmpty {
                Text("Pair tags").font(.headline)
                FlowTags(tags: s.pairTags.map { tag in
                    let n = model.insights?.poolTags.first { $0.name == tag }?.value
                    return n.map { "\(tag) · \($0)" } ?? tag
                })
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Artifact

    private func artifact(_ a: Artifact, _ g: PipelineGraph) -> some View {
        let up = g.upstream(of: a.id)
        let upStages = g.stages.filter { up.contains($0.id) }
        let sources = up.compactMap { g.artifacts[$0] }.filter { [.source, .corpus, .history].contains($0.kind) }
        let f = facts[a.id]
        let urls = a.specs.compactMap { model.tree.resolve($0) }
        let trained = model.models.first { m in urls.contains { m.url.path.hasPrefix($0.path) || $0.path.hasPrefix(m.url.path) } }
        return VStack(alignment: .leading, spacing: 14) {
            Tag(text: a.kind.title, color: a.kind.color, symbol: a.kind.symbol)
            Text(a.title).font(.title3.weight(.semibold)).textSelection(.enabled)
            Text(a.subtitle).foregroundStyle(.secondary)
            if let f {
                KeyValueGrid(rows: [
                    ("On disk", f.exists ? "yes" : "not yet"),
                    ("Size", Fmt.bytes(f.size)),
                    ("Modified", f.modified.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—"),
                ])
            }
            if a.id == PipelineGraph.poolID, let tags = model.insights?.poolTags, !tags.isEmpty {
                Text("Rows by tag").font(.headline)
                ForEach(tags.prefix(30)) { t in
                    HStack {
                        Text(t.name).font(.caption.monospaced())
                        Spacer()
                        Text(t.value.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                if let url = urls.first(where: { DataInspector.exists($0).exists }) {
                    Button { model.showData(url) } label: { Label("Inspect Data", systemImage: "tablecells") }
                        .buttonStyle(.glass)
                }
                if let trained {
                    Button { model.test(trained) } label: { Label("Test Model", systemImage: "text.bubble") }
                        .buttonStyle(.glassProminent)
                }
            }
            if !a.specs.isEmpty {
                Text("Specs").font(.headline)
                ForEach(a.specs, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
            }
            Divider()
            nodeList("Produced by", ids: g.producers(of: a.id), g)
            nodeList("Read by", ids: g.consumers(of: a.id), g)
            if !upStages.isEmpty {
                Divider()
                Text("What flows into it").font(.headline)
                Text("\(upStages.count) stages and \(sources.count) sources upstream.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(Phase.allCases) { phase in
                    let ps = upStages.filter { $0.phase == phase }
                    if !ps.isEmpty {
                        Text(phase.title).font(.subheadline.weight(.semibold)).foregroundStyle(phase.color)
                        FlowTags(tags: ps.map { "\($0.label) \($0.shortName)" })
                    }
                }
                if !sources.isEmpty {
                    Text("Sources").font(.subheadline.weight(.semibold))
                    FlowTags(tags: sources.map(\.title).sorted())
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func nodeList(_ title: String, ids: [String], _ g: PipelineGraph) -> some View {
        let unique = Array(Set(ids)).sorted { order($0, g) < order($1, g) }
        if !unique.isEmpty {
            Text(title).font(.headline)
            ForEach(unique, id: \.self) { id in
                Button { selected = id } label: {
                    if let s = g.stageByID[id] {
                        Label("\(s.label) \(s.shortName)", systemImage: "circle.fill")
                            .foregroundStyle(s.phase.color)
                    } else if let a = g.artifacts[id] {
                        Label(a.title, systemImage: a.kind.symbol)
                            .foregroundStyle(a.kind.color)
                    }
                }
                .buttonStyle(.plain)
                .font(.callout)
            }
        }
    }

    private func order(_ id: String, _ g: PipelineGraph) -> String {
        if let s = g.stageByID[id] { return String(format: "1-%03d", s.order) }
        return "0-" + (g.artifacts[id]?.title ?? id)
    }
}

/// Wrapping tag cloud.
struct FlowTags: View {
    let tags: [String]

    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(tags, id: \.self) { Tag(text: $0) }
        }
    }
}

struct WrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 300
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
        }
        return CGSize(width: width, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}
