import SwiftUI

struct PlaygroundView: View {
    @Environment(AppModel.self) private var model
    @State private var presets: [String: [String]] = [:]
    @State private var showHistory = false

    var body: some View {
        let session = model.playground
        @Bindable var s = session
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    configCard(s)
                    promptCard(s)
                    results(session)
                }
                .padding(24)
            }
        }
        .background { HeroBackground(tint: .purple) }
        .navigationTitle("Playground")
        .navigationSubtitle(session.modelA?.name ?? "pick a model")
        .toolbar {
            ToolbarItem {
                Button { showHistory.toggle() } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                    .help("Earlier runs in this session")
                    .popover(isPresented: $showHistory) { history(session) }
            }
        }
        .task(id: model.mode) {
            presets = loadPresets()
            if session.modelA == nil || !model.models.contains(where: { $0.id == session.modelA?.id }) {
                session.modelA = model.models.first { $0.kind != .published } ?? model.models.first
            }
        }
    }

    // MARK: Config

    private func configCard(_ s: PlaygroundSession) -> some View {
        @Bindable var s = s
        return Card("Models", symbol: "cube") {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("Model").foregroundStyle(.secondary)
                    modelPicker(selection: $s.modelA, allowNone: false)
                }
                GridRow {
                    Text("Compare with").foregroundStyle(.secondary)
                    modelPicker(selection: $s.modelB, allowNone: true)
                }
                GridRow {
                    Text("Engine").foregroundStyle(.secondary)
                    HStack {
                        Picker("Engine", selection: $s.settings.engine) {
                            ForEach(Engine.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                        Text(s.settings.engine.help).font(.caption).foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    Text("Sampling").foregroundStyle(.secondary)
                    HStack(spacing: 18) {
                        HStack {
                            Text("Temperature")
                            Slider(value: $s.settings.temperature, in: 0...1.2, step: 0.05).frame(width: 140)
                            Text(String(format: "%.2f", s.settings.temperature)).monospacedDigit().frame(width: 36)
                        }
                        Stepper("Max tokens \(s.settings.maxTokens)", value: $s.settings.maxTokens, in: 64...16384, step: 256)
                        Toggle("No thinking", isOn: $s.settings.noThink)
                        Toggle("Fixed seed", isOn: Binding(get: { s.settings.seed != nil },
                                                           set: { s.settings.seed = $0 ? 7 : nil }))
                    }
                }
            }
        }
    }

    private func modelPicker(selection: Binding<TrainedModel?>, allowNone: Bool) -> some View {
        Picker("Model", selection: selection) {
            if allowNone { Text("None").tag(TrainedModel?.none) }
            ForEach(TrainedModel.Kind.allCases, id: \.self) { kind in
                let group = model.models.filter { $0.kind == kind }
                if !group.isEmpty {
                    Section(kind.title) {
                        ForEach(group) { m in
                            Text("\(m.name) · \(Fmt.bytes(m.size))").tag(TrainedModel?.some(m))
                        }
                    }
                }
            }
        }
        .labelsHidden()
        .frame(maxWidth: 520)
    }

    // MARK: Prompt

    private func promptCard(_ s: PlaygroundSession) -> some View {
        @Bindable var s = s
        return Card("Prompt", symbol: "text.cursor",
                    trailing: AnyView(presetMenu(s))) {
            TextEditor(text: $s.prompt)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 90, maxHeight: 180)
                .background(.background, in: .rect(cornerRadius: 10))
            HStack {
                Text("Code blocks in each answer are graded with `aro check`.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if s.isRunning {
                    Button(role: .cancel) { s.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(.glass)
                } else {
                    Button { s.run(tools: model.tools) } label: {
                        Label(s.modelB == nil ? "Run" : "Run Both", systemImage: "play.fill")
                    }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.return, modifiers: [.command, .option])
                    .disabled(s.modelA == nil || s.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Run the prompt (⌥⌘↩)")
                }
            }
        }
    }

    private func presetMenu(_ s: PlaygroundSession) -> some View {
        Menu {
            ForEach(presets.keys.sorted(), id: \.self) { cat in
                Menu(cat.replacingOccurrences(of: "_", with: " ").capitalized) {
                    ForEach(presets[cat] ?? [], id: \.self) { p in
                        Button(String(p.prefix(90))) { s.prompt = p }
                    }
                }
            }
        } label: {
            Label("Eval Prompts", systemImage: "list.star")
        }
        .fixedSize()
        .disabled(presets.isEmpty)
        .help("Prompts from data/eval/eval_prompts.json")
    }

    private func loadPresets() -> [String: [String]] {
        guard let arr = DataInspector.jsonObject(model.tree.evalPromptsFile) as? [[String: Any]] else { return [:] }
        var out: [String: [String]] = [:]
        for e in arr {
            if let p = e["prompt"] as? String { out[e["cat"] as? String ?? "other", default: []].append(p) }
        }
        return out
    }

    // MARK: Results

    @ViewBuilder
    private func results(_ s: PlaygroundSession) -> some View {
        if !s.slots.isEmpty {
            HStack(alignment: .top, spacing: 16) {
                ForEach(s.slots) { slot in
                    SlotView(slot: slot)
                }
            }
        }
    }

    private func history(_ s: PlaygroundSession) -> some View {
        VStack(alignment: .leading) {
            Text("History").font(.headline)
            if s.history.isEmpty {
                Text("No runs yet").foregroundStyle(.secondary)
            }
            ForEach(s.history) { h in
                Button {
                    s.restore(h)
                    showHistory = false
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(h.prompt).lineLimit(1)
                        Text("\(h.slots.map(\.model.name).joined(separator: " vs ")) · \(h.date.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                Divider()
            }
        }
        .padding()
        .frame(width: 420)
    }
}

struct SlotView: View {
    let slot: PlaygroundSession.Slot
    @State private var showRaw = false

    var body: some View {
        Card(slot.model.name, symbol: slot.model.kind.symbol,
             trailing: AnyView(Tag(text: slot.engine == .served ? "aro ask" : "mlx_lm", color: .purple))) {
            if slot.running {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(slot.engine == .served ? "Loading the model and answering…" : "Generating…").foregroundStyle(.secondary)
                }
                if !slot.live.isEmpty {
                    Text(String(slot.live.suffix(3000)))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let r = slot.result {
                stats(r)
                if let e = r.error {
                    Label(e, systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if !r.reply.isEmpty {
                    RichText(text: r.reply, codeChecks: r.checks)
                }
                if !r.toolCalls.isEmpty {
                    DisclosureGroup("\(r.toolCalls.count) tool calls") {
                        ForEach(r.toolCalls) { c in
                            VStack(alignment: .leading, spacing: 2) {
                                Label(c.name, systemImage: c.ok ? "checkmark.circle" : "xmark.circle")
                                    .foregroundStyle(c.ok ? Color.primary : Color.red)
                                Text(c.arguments).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4)
                            }
                        }
                    }
                }
                DisclosureGroup("Raw output", isExpanded: $showRaw) {
                    Text(r.raw.isEmpty ? "—" : String(r.raw.suffix(20000)))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func stats(_ r: RunResult) -> some View {
        let (passed, total) = r.checkSummary
        return HStack(spacing: 8) {
            if total > 0 {
                Tag(text: "aro check \(passed)/\(total)", color: passed == total ? .green : .red,
                    symbol: passed == total ? "checkmark.seal.fill" : "xmark.seal.fill")
            } else if r.error == nil {
                Tag(text: "no ARO code", symbol: "minus.circle")
            }
            Tag(text: Fmt.duration(r.elapsed), symbol: "timer")
            if let c = r.completionTokens { Tag(text: "\(c) tokens", symbol: "number") }
            if let t = r.tokensPerSecond { Tag(text: String(format: "%.1f tok/s", t), symbol: "speedometer") }
            if r.repairs > 0 { Tag(text: "\(r.repairs) self-repairs", color: .orange, symbol: "bandage") }
            if let b = r.backend { Tag(text: b) }
        }
    }
}
