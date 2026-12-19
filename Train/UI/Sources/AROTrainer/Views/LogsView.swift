import SwiftUI

struct LogsView: View {
    @Environment(AppModel.self) private var model
    @State private var source: String = LogsView.console
    @State private var search = ""
    @State private var level: LevelFilter = .all
    @State private var follow = true

    static let console = "__console__"

    enum LevelFilter: String, CaseIterable, Identifiable {
        case all, problems, errors
        var id: String { rawValue }
        var title: String { self == .all ? "All" : self == .problems ? "Warnings" : "Errors" }
        func allows(_ l: LogLine.Level) -> Bool {
            switch self {
            case .all: true
            case .problems: l == .warning || l == .error
            case .errors: l == .error
            }
        }
    }

    private var lines: [LogLine] {
        let all: [LogLine] = source == Self.console
            ? model.runner.console
            : model.logs.log(source, dir: model.tree.stageLogsDir)?.lines ?? []
        return all.filter { level.allows($0.level) && (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search)) }
    }

    var body: some View {
        let shown = lines
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(shown) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(line.id + 1)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(width: 48, alignment: .trailing)
                            Text(line.text)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(line.level.color)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 1)
                        .background(line.level == .error ? Color.red.opacity(0.07) : line.level == .warning ? Color.orange.opacity(0.05) : .clear)
                        .id(line.id)
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 8)
                .padding(.trailing, 12)
            }
            .overlay {
                if shown.isEmpty {
                    EmptyHint(title: search.isEmpty ? "No output" : "No matches",
                              symbol: "text.alignleft",
                              message: source == Self.console ? "Runs started from the app stream here." : nil)
                }
            }
            .onChange(of: shown.last?.id) { _, id in
                if follow, let id { proxy.scrollTo(id, anchor: .bottom) }
            }
            .onAppear { if let id = shown.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
        }
        .background(.background)
        .navigationTitle("Logs")
        .navigationSubtitle(source == Self.console ? "Run console" : "\(source).log")
        .searchable(text: $search, placement: .toolbar, prompt: "Filter lines")
        .toolbar {
            ToolbarItemGroup {
                Picker("Source", selection: $source) {
                    Text("Run Console").tag(Self.console)
                    Divider()
                    ForEach(model.logs.stageNames, id: \.self) { s in
                        Label(s, systemImage: model.status(of: s).symbol).tag(s)
                    }
                }
                .frame(width: 240)
                Picker("Level", selection: $level) {
                    ForEach(LevelFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Toggle(isOn: $follow) { Label("Follow", systemImage: "arrow.down.to.line") }
                    .help("Keep the newest line in view")
            }
            ToolbarItem {
                if source == Self.console {
                    Button { model.runner.clearConsole() } label: { Label("Clear", systemImage: "trash") }
                        .help("Clear the console")
                } else {
                    Button { model.reveal(model.tree.stageLogsDir.appending(path: "\(source).log")) } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .help("Reveal the log in Finder")
                }
            }
        }
        .onAppear(perform: consumeFocus)
        .onChange(of: model.logFocus) { consumeFocus() }
    }

    private func consumeFocus() {
        if let f = model.logFocus, model.selection == .logs {
            source = model.runner.isRunning && model.runner.currentStage == nil ? Self.console : f
            model.logFocus = nil
        } else if source == Self.console, model.runner.console.isEmpty, let recent = model.logs.mostRecent {
            source = recent
        }
    }
}
