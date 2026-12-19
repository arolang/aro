import SwiftUI
import Charts
import PDFKit
import AppKit

struct DatasetsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: String?
    @State private var stack: [URL] = []
    @State private var rootOverride: URL?

    private struct Item: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let kind: ArtifactKind
        let urls: [URL]
    }

    private var items: [Item] {
        guard let g = model.graph else { return [] }
        var out = g.artifacts.values.compactMap { a -> Item? in
            let urls = a.specs.compactMap { model.tree.resolve($0) }
            guard !urls.isEmpty else { return nil }
            return Item(id: a.id, title: a.title, subtitle: a.subtitle, kind: a.kind, urls: Array(Set(urls)).sorted { $0.path < $1.path })
        }
        out.append(Item(id: "root:output", title: "output/", subtitle: model.tree.outputDir.path, kind: .work, urls: [model.tree.outputDir]))
        out.append(Item(id: "root:logs", title: "logs/", subtitle: "stage logs, charts, reports", kind: .work, urls: [model.tree.logsDir]))
        out.append(Item(id: "root:data", title: "data/", subtitle: "committed corpus and eval", kind: .corpus, urls: [model.tree.trainDir.appending(path: "data")]))
        return out.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach([ArtifactKind.pairs, .work, .model, .release, .corpus, .source, .toolchain], id: \.self) { kind in
                    let group = items.filter { $0.kind == kind }
                    if !group.isEmpty {
                        Section(kind.title) {
                            ForEach(group) { item in
                                HStack(spacing: 8) {
                                    Image(systemName: kind.symbol).foregroundStyle(kind.color).frame(width: 18)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title).lineLimit(1).truncationMode(.middle)
                                        Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .opacity(item.urls.contains { DataInspector.exists($0).exists } ? 1 : 0.45)
                                .tag(item.id)
                            }
                        }
                    }
                }
            }
            .frame(minWidth: 230, idealWidth: 280, maxWidth: 360)

            browser
                .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Datasets")
        .navigationSubtitle(currentURL?.lastPathComponent ?? model.mode.title)
        .onAppear(perform: consumeFocus)
        .onChange(of: model.dataFocus) { consumeFocus() }
        .onChange(of: selection) { _, new in
            if new != "focus" { rootOverride = nil }
            stack = []
        }
        .toolbar {
            ToolbarItemGroup {
                if let url = currentURL {
                    Button { model.reveal(url) } label: { Label("Reveal in Finder", systemImage: "folder") }
                        .help("Reveal in Finder")
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.path, forType: .string)
                    } label: { Label("Copy Path", systemImage: "doc.on.clipboard") }
                        .help("Copy path")
                }
            }
        }
    }

    private func consumeFocus() {
        guard let url = model.dataFocus else { return }
        model.dataFocus = nil
        rootOverride = url
        selection = "focus"
        stack = []
    }

    private var roots: [URL] {
        if let rootOverride { return [rootOverride] }
        return items.first { $0.id == selection }?.urls ?? []
    }

    private var currentURL: URL? { stack.last ?? (roots.count == 1 ? roots.first : nil) }

    @ViewBuilder
    private var browser: some View {
        if roots.isEmpty {
            EmptyHint(title: "Pick a dataset", symbol: "tablecells",
                      message: "Every input and output of the pipeline is listed by kind. Pair pools and datasets open as records you can read, search and group.")
        } else {
            VStack(spacing: 0) {
                breadcrumbs
                Divider()
                if let url = currentURL {
                    if DataInspector.exists(url).isDirectory {
                        DirectoryList(url: url) { stack.append($0) }
                    } else if DataInspector.exists(url).exists {
                        FilePreview(url: url).id(url)
                    } else {
                        EmptyHint(title: "Not produced yet", symbol: "clock", message: url.path)
                    }
                } else {
                    List(roots, id: \.self) { u in
                        Button { stack = [u] } label: {
                            HStack {
                                Image(systemName: DataInspector.exists(u).isDirectory ? "folder.fill" : "doc")
                                Text(u.lastPathComponent)
                                Spacer()
                                Text(DataInspector.exists(u).exists ? "" : "missing").foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var breadcrumbs: some View {
        HStack(spacing: 4) {
            Button { stack.removeLast() } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless)
                .disabled(stack.isEmpty || (roots.count == 1 && stack.count <= 1 && rootOverride == nil && stack.first == roots.first))
            if let url = currentURL {
                Text(url.path.replacingOccurrences(of: model.tree.trainDir.path + "/", with: ""))
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
            }
            Spacer()
            if let url = currentURL, let e = DataInspector.entry(url), !e.isDirectory {
                Text("\(Fmt.bytes(e.size)) · \(Fmt.relative(e.modified))").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

// MARK: - Directory

struct DirectoryList: View {
    let url: URL
    let open: (URL) -> Void
    @State private var entries: [DataInspector.Entry] = []
    @State private var selection: URL?

    var body: some View {
        Table(entries, selection: $selection) {
            TableColumn("Name") { e in
                Label(e.name, systemImage: icon(e))
                    .foregroundStyle(e.isDirectory ? Color.accentColor : .primary)
            }
            TableColumn("Size") { e in Text(e.isDirectory ? "—" : Fmt.bytes(e.size)).monospacedDigit().foregroundStyle(.secondary) }
                .width(90)
            TableColumn("Modified") { e in Text(Fmt.relative(e.modified)).foregroundStyle(.secondary) }
                .width(140)
        }
        .contextMenu(forSelectionType: URL.self) { _ in } primaryAction: { urls in
            if let u = urls.first { open(u) }
        }
        .task(id: url) {
            let u = url
            entries = await Task.detached { DataInspector.list(u) }.value
        }
        .overlay {
            if entries.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
        }
    }

    private func icon(_ e: DataInspector.Entry) -> String {
        if e.isDirectory { return "folder.fill" }
        switch e.url.pathExtension {
        case "jsonl": return "list.bullet.rectangle"
        case "json": return "curlybraces"
        case "png", "jpg": return "photo"
        case "pdf": return "doc.richtext"
        case "safetensors", "gguf": return "cube"
        case "log", "txt", "md": return "doc.text"
        default: return "doc"
        }
    }
}

// MARK: - File preview

struct FilePreview: View {
    let url: URL

    var body: some View {
        switch url.pathExtension.lowercased() {
        case "jsonl": JSONLBrowser(url: url)
        case "png", "jpg", "jpeg", "gif":
            ScrollView {
                if let img = NSImage(contentsOf: url) { Image(nsImage: img).resizable().scaledToFit().padding() }
            }
        case "pdf": PDFViewer(url: url)
        case "safetensors": TensorPreview(url: url)
        default: TextPreview(url: url)
        }
    }
}

struct TextPreview: View {
    let url: URL
    @State private var text = ""
    @State private var truncated = false

    var body: some View {
        VStack(spacing: 0) {
            if truncated {
                Label("Showing the first 2 MB", systemImage: "scissors").font(.caption).foregroundStyle(.secondary).padding(6)
            }
            PlainTextView(text: text)
        }
        .task(id: url) {
            let u = url
            let isJSON = u.pathExtension == "json"
            let (t, tr) = await Task.detached {
                isJSON ? (DataInspector.prettyJSON(u), false) : DataInspector.readText(u)
            }.value
            text = t
            truncated = tr
        }
    }
}

/// A read-only NSTextView: fast for megabytes of text, selectable, searchable with ⌘F.
struct PlainTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let tv = scroll.documentView as! NSTextView
        tv.isEditable = false
        tv.isSelectable = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.textContainerInset = NSSize(width: 12, height: 12)
        tv.drawsBackground = false
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView, tv.string != text else { return }
        tv.string = text
        tv.textColor = .labelColor
    }
}

struct PDFViewer: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.document = PDFDocument(url: url)
        return v
    }
    func updateNSView(_ v: PDFView, context: Context) {
        if v.document?.documentURL != url { v.document = PDFDocument(url: url) }
    }
}

struct TensorPreview: View {
    let url: URL
    @State private var summary: DataInspector.TensorSummary?

    var body: some View {
        ScrollView {
            if let s = summary {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 16) {
                        StatTile(title: "Tensors", value: s.tensors.formatted(), symbol: "square.grid.3x3", tint: .pink)
                        StatTile(title: "Parameters", value: Fmt.count(Int(s.parameters)), symbol: "number", tint: .purple)
                    }
                    Card("Data types", symbol: "memorychip") {
                        KeyValueGrid(rows: s.dtypes.sorted { $0.key < $1.key }.map { ($0.key, "\($0.value) tensors") })
                    }
                    if !s.metadata.isEmpty {
                        Card("Metadata", symbol: "info.circle") {
                            KeyValueGrid(rows: s.metadata.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
                        }
                    }
                }
                .padding()
            } else {
                ProgressView().padding()
            }
        }
        .task(id: url) {
            let u = url
            summary = await Task.detached { DataInspector.safetensorsHeader(u) }.value
        }
    }
}

// MARK: - JSONL

struct JSONLBrowser: View {
    let url: URL
    @State private var index: DataInspector.LineIndex?
    @State private var page = 0
    @State private var rows: [(Int, String)] = []
    @State private var selected: Int?
    @State private var query = ""
    @State private var matches: [Int]?
    @State private var searching = false
    @State private var facetKeys: [String] = []
    @State private var facetKey: String?
    @State private var facets: [Insights.Count] = []
    @State private var facetLoading = false
    private let pageSize = 100

    private var source: [Int] {
        if let matches { return matches }
        return Array(0..<(index?.count ?? 0))
    }
    private var pageCount: Int { max(1, (source.count + pageSize - 1) / pageSize) }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let facetKey, !facets.isEmpty || facetLoading {
                facetChart(facetKey)
                Divider()
            }
            if index == nil {
                ProgressView("Indexing rows…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    List(selection: $selected) {
                        ForEach(rows, id: \.0) { row, line in
                            RowPreview(row: row, line: line).tag(row)
                        }
                    }
                    .frame(minWidth: 260, idealWidth: 340, maxWidth: 460)
                    Group {
                        if let selected, let line = rows.first(where: { $0.0 == selected })?.1 {
                            RecordView(line: line, row: selected).id(selected)
                        } else {
                            EmptyHint(title: "Select a row", symbol: "text.line.first.and.arrowtriangle.forward")
                        }
                    }
                    .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: url) {
            let u = url
            let idx = await Task.detached(priority: .userInitiated) { DataInspector.indexLines(u) }.value
            index = idx
            facetKeys = await Task.detached { DataInspector.facetKeys(idx) }.value
            loadPage()
        }
        .onChange(of: page) { loadPage() }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            if let index {
                Text("\(index.count.formatted()) rows").font(.callout.weight(.medium))
            }
            if let matches {
                Tag(text: "\(matches.count.formatted()) matches", color: .accentColor)
            }
            TextField("Search rows", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
                .onSubmit(runSearch)
            if searching { ProgressView().controlSize(.small) }
            if matches != nil {
                Button("Clear") { query = ""; matches = nil; page = 0; loadPage() }
                    .buttonStyle(.borderless)
            }
            Menu {
                Button("None") { facetKey = nil; facets = [] }
                Divider()
                ForEach(facetKeys, id: \.self) { k in Button(k) { runFacet(k) } }
            } label: {
                Label(facetKey.map { "Group: \($0)" } ?? "Group by", systemImage: "chart.bar.xaxis")
            }
            .fixedSize()
            .disabled(facetKeys.isEmpty)
            Spacer()
            Button { page = max(0, page - 1) } label: { Image(systemName: "chevron.left") }
                .disabled(page == 0)
            Text("\(page + 1) / \(pageCount)").font(.callout.monospacedDigit())
            Button { page = min(pageCount - 1, page + 1) } label: { Image(systemName: "chevron.right") }
                .disabled(page >= pageCount - 1)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func facetChart(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Rows by \(key)").font(.headline)
                if facetLoading { ProgressView().controlSize(.small) }
                Spacer()
                Text("\(facets.count) values").font(.caption).foregroundStyle(.secondary)
            }
            if !facets.isEmpty {
                ScrollView {
                    HorizontalBars(items: Array(facets.prefix(40)), color: .teal)
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
    }

    private func loadPage() {
        guard let index else { return }
        let ids = Array(source.dropFirst(page * pageSize).prefix(pageSize))
        Task {
            let r = await Task.detached { DataInspector.readLines(index, rows: ids) }.value
            rows = r
            if selected == nil || !r.contains(where: { $0.0 == selected }) { selected = r.first?.0 }
        }
    }

    private func runSearch() {
        guard let index else { return }
        guard !query.isEmpty else { matches = nil; page = 0; loadPage(); return }
        searching = true
        let q = query
        Task {
            let m = await Task.detached { DataInspector.search(index, query: q) }.value
            matches = m
            searching = false
            page = 0
            loadPage()
        }
    }

    private func runFacet(_ key: String) {
        guard let index else { return }
        facetKey = key
        facets = []
        facetLoading = true
        Task {
            let f = await Task.detached { DataInspector.facet(index, key: key) }.value
            facets = f.map { Insights.Count(name: $0.0, value: $0.1) }
            facetLoading = false
        }
    }
}

struct RowPreview: View {
    let row: Int
    let line: String

    var body: some View {
        let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("#\(row)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let t = (obj?["task_type"] ?? obj?["kind"] ?? obj?["cat"]) as? String { Tag(text: t, color: .indigo) }
                if let n = (obj?["notebook"] ?? obj?["origin"]) as? String { Tag(text: n, color: .teal) }
            }
            Text(summary(obj) ?? String(line.prefix(140)))
                .font(.callout)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }

    private func summary(_ obj: [String: Any]?) -> String? {
        guard let obj else { return nil }
        if let msgs = obj["messages"] as? [[String: Any]],
           let user = msgs.first(where: { $0["role"] as? String == "user" })?["content"] as? String {
            return user
        }
        for k in ["prompt", "question", "instruction", "text", "content", "title"] {
            if let s = obj[k] as? String { return s }
        }
        if obj["_metadata"] != nil { return "metadata" }
        return nil
    }
}

// MARK: - One record

struct RecordView: View {
    let line: String
    let row: Int
    @State private var showRaw = false

    var body: some View {
        let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Row \(row)").font(.title3.weight(.semibold))
                    Spacer()
                    Toggle("Raw JSON", isOn: $showRaw).toggleStyle(.switch).controlSize(.small)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(line, forType: .string)
                    } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .buttonStyle(.borderless)
                }
                if showRaw || obj == nil {
                    CodeBlock(code: pretty(obj) ?? line, language: "json")
                } else if let obj {
                    scalars(obj)
                    if let msgs = obj["messages"] as? [[String: Any]] {
                        ChatTranscript(messages: msgs)
                    }
                    if obj["chosen"] != nil || obj["rejected"] != nil {
                        preference(obj)
                    }
                    nested(obj)
                }
            }
            .padding()
        }
    }

    private func pretty(_ obj: Any?) -> String? {
        guard let obj, let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    private func scalars(_ obj: [String: Any]) -> some View {
        let pairs = obj.compactMap { k, v -> (String, String)? in
            if let s = v as? String, s.count <= 120, !["prompt", "chosen", "rejected"].contains(k) { return (k, s) }
            if let n = v as? NSNumber { return (k, n.stringValue) }
            return nil
        }.sorted { $0.0 < $1.0 }
        return Group {
            if !pairs.isEmpty {
                Card { KeyValueGrid(rows: pairs) }
            }
        }
    }

    @ViewBuilder
    private func preference(_ obj: [String: Any]) -> some View {
        if let p = obj["prompt"] { block("Prompt", value: p, color: .secondary) }
        HStack(alignment: .top, spacing: 12) {
            if let c = obj["chosen"] { block("Chosen", value: c, color: .green) }
            if let r = obj["rejected"] { block("Rejected", value: r, color: .red) }
        }
        if let reason = obj["reason"] as? String {
            Label(reason, systemImage: "lightbulb").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func block(_ title: String, value: Any, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: title == "Chosen" ? "hand.thumbsup.fill" : title == "Rejected" ? "hand.thumbsdown.fill" : "text.bubble")
                .font(.headline).foregroundStyle(color)
            if let s = value as? String {
                RichText(text: s)
            } else if let msgs = value as? [[String: Any]] {
                ChatTranscript(messages: msgs)
            } else {
                CodeBlock(code: pretty(value) ?? "\(value)", language: "json")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.06), in: .rect(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func nested(_ obj: [String: Any]) -> some View {
        let skip: Set<String> = ["messages", "chosen", "rejected", "prompt"]
        let complex = obj.filter { k, v in !skip.contains(k) && (v is [Any] || v is [String: Any] || ((v as? String)?.count ?? 0) > 120) }
            .sorted { $0.key < $1.key }
        ForEach(complex, id: \.key) { k, v in
            DisclosureGroup {
                if let s = v as? String { RichText(text: s) } else { CodeBlock(code: pretty(v) ?? "", language: "json") }
            } label: {
                Text(k).font(.headline)
            }
        }
    }
}

struct ChatTranscript: View {
    let messages: [[String: Any]]
    @State private var showSystem = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(messages.enumerated()), id: \.offset) { _, m in
                let role = m["role"] as? String ?? "?"
                let content = text(m["content"])
                if role == "system" {
                    DisclosureGroup(isExpanded: $showSystem) {
                        Text(content).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    } label: {
                        Label("System prompt · \(content.count) chars", systemImage: "gearshape").font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    bubble(role: role, content: content, toolCalls: m["tool_calls"])
                }
            }
        }
    }

    private func text(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let parts = v as? [[String: Any]] { return parts.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        return v.map { "\($0)" } ?? ""
    }

    private func bubble(role: String, content: String, toolCalls: Any?) -> some View {
        let isUser = role == "user"
        let color: Color = isUser ? .accentColor : role == "tool" ? .orange : .purple
        return VStack(alignment: .leading, spacing: 6) {
            Label(role.capitalized, systemImage: isUser ? "person.fill" : role == "tool" ? "wrench.and.screwdriver.fill" : "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
            RichText(text: content)
            if let toolCalls, let d = try? JSONSerialization.data(withJSONObject: toolCalls, options: [.prettyPrinted]) {
                CodeBlock(code: String(decoding: d, as: UTF8.self), language: "tool_calls")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(isUser ? 0.08 : 0.05), in: .rect(cornerRadius: 14, style: .continuous))
    }
}
