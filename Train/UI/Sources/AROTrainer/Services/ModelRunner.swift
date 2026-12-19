import Foundation
import Observation

// MARK: - Trained models

/// A model a run produced (or one `aro ask` has installed), testable in the
/// Playground.
struct TrainedModel: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case fused, adapter, release, published

        var title: String {
            switch self {
            case .fused: "Fused model"
            case .adapter: "LoRA adapter"
            case .release: "Release build"
            case .published: "Installed for aro ask"
            }
        }

        var symbol: String {
            switch self {
            case .fused: "cube.fill"
            case .adapter: "square.3.layers.3d.top.filled"
            case .release: "seal.fill"
            case .published: "arrow.down.circle.fill"
            }
        }
    }

    let url: URL
    let kind: Kind
    let name: String          // relative to output/ (or the HF id)
    let base: String?         // adapter base model / .source_model
    let size: Int64?
    let modified: Date?
    let metaURL: URL?
    let quantization: String?

    var id: String { url.path }
    /// Fused weights can be served by `aro ask`; an adapter needs mlx_lm.
    var canServe: Bool { kind != .adapter }
    var publishedID: String? {
        kind == .published ? url.lastPathComponent.replacingOccurrences(of: "--", with: "/") : nil
    }
}

enum ModelCatalog {
    static func discover(tree: TrainTree) -> [TrainedModel] {
        var out: [TrainedModel] = []
        let roots: [(URL, Bool)] = [(tree.modelsDir, false), (tree.workDir.appending(path: "adapters"), false), (tree.releaseDir, true)]
        for (root, isRelease) in roots { scan(root, depth: 0, isRelease: isRelease, tree: tree, into: &out) }

        // What `aro ask` has installed: ~/.cache/aro/ask, or $HF_HOME.
        let env = ProcessInfo.processInfo.environment
        let cache = env["HF_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/aro/ask")
        for e in DataInspector.list(cache) where e.isDirectory {
            let config = e.url.appending(path: "config.json")
            guard DataInspector.exists(config).exists else { continue }
            out.append(TrainedModel(url: e.url, kind: .published,
                                    name: e.name.replacingOccurrences(of: "--", with: "/"),
                                    base: nil, size: weightsSize(e.url), modified: e.modified,
                                    metaURL: nil, quantization: quantization(e.url)))
        }
        return out.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    private static func scan(_ dir: URL, depth: Int, isRelease: Bool, tree: TrainTree, into out: inout [TrainedModel]) {
        guard depth <= 4 else { return }
        let entries = DataInspector.list(dir)
        let names = Set(entries.map(\.name))
        let rel = dir.path.replacingOccurrences(of: tree.outputDir.path + "/", with: "")
        let modified = DataInspector.entry(dir)?.modified
        if names.contains("adapter_config.json") {
            let cfg = DataInspector.jsonObject(dir.appending(path: "adapter_config.json")) as? [String: Any]
            out.append(TrainedModel(url: dir, kind: .adapter, name: rel, base: cfg?["model"] as? String,
                                    size: weightsSize(dir), modified: modified,
                                    metaURL: meta(near: dir), quantization: nil))
            return
        }
        if names.contains("config.json"), names.contains(where: { $0.hasSuffix(".safetensors") }) {
            let source = (try? String(contentsOf: dir.appending(path: ".source_model"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(TrainedModel(url: dir, kind: isRelease ? .release : .fused, name: rel, base: source,
                                    size: weightsSize(dir), modified: modified,
                                    metaURL: meta(near: dir), quantization: quantization(dir)))
            return
        }
        for e in entries where e.isDirectory && !e.name.hasPrefix(".") && e.name != "eval" {
            scan(e.url, depth: depth + 1, isRelease: isRelease, tree: tree, into: &out)
        }
    }

    private static func meta(near dir: URL) -> URL? {
        for d in [dir, dir.deletingLastPathComponent()] {
            let m = d.appending(path: "meta.json")
            if DataInspector.exists(m).exists { return m }
        }
        return nil
    }

    private static func weightsSize(_ dir: URL) -> Int64 {
        DataInspector.list(dir).filter { $0.name.hasSuffix(".safetensors") || $0.name.hasSuffix(".gguf") }
            .reduce(0) { $0 + ($1.size ?? 0) }
    }

    private static func quantization(_ dir: URL) -> String? {
        guard let cfg = DataInspector.jsonObject(dir.appending(path: "config.json")) as? [String: Any] else { return nil }
        if let q = (cfg["quantization"] ?? cfg["quantization_config"]) as? [String: Any], let bits = q["bits"] {
            return "\(bits)-bit"
        }
        return cfg["torch_dtype"] as? String ?? (cfg["dtype"] as? String)
    }

    /// The training summary a stage leaves beside its model.
    static func metaSummary(_ url: URL?) -> [(String, String)] {
        guard let url, let m = DataInspector.jsonObject(url) as? [String: Any] else { return [] }
        let keys: [(String, String)] = [
            ("base_model", "Base model"), ("train_samples", "Train samples"), ("iters", "Iterations"),
            ("effective_batch", "Effective batch"), ("lora_rank", "LoRA rank"), ("learning_rate", "Learning rate"),
            ("max_seq_len", "Max sequence"), ("best_val_loss", "Best val loss"), ("best_val_iter", "Best val iter"),
            ("final_train_loss", "Final train loss"),
        ]
        return keys.compactMap { k, label in m[k].map { (label, "\($0)") } }
    }

    static func metaFlags(_ url: URL?) -> [String] {
        guard let url, let m = DataInspector.jsonObject(url) as? [String: Any] else { return [] }
        var flags: [String] = []
        if m["training_failed"] as? Bool == true { flags.append("Training failed") }
        if m["loss_nan"] as? Bool == true { flags.append("Loss became NaN") }
        if m["val_never_improved"] as? Bool == true { flags.append("Validation loss never improved") }
        if m["stopped_early"] as? Bool == true { flags.append("Stopped early") }
        return flags
    }

    static func rowsByTask(_ url: URL?) -> [Insights.Count] {
        guard let url, let m = DataInspector.jsonObject(url) as? [String: Any],
              let rows = (m["length"] as? [String: Any])?["rows_by_task"] as? [String: Int] else { return [] }
        return rows.map { Insights.Count(name: $0.key, value: $0.value) }.sorted { $0.value > $1.value }
    }
}

// MARK: - Running a prompt

enum Engine: String, CaseIterable, Identifiable, Sendable {
    case served, mlx
    var id: String { rawValue }
    var title: String { self == .served ? "Served (aro ask)" : "Raw (mlx_lm)" }
    var help: String {
        self == .served
            ? "The path users run: aro ask with its system prompt, tools and self-repair."
            : "The bare weights through mlx_lm generate — works for adapters too."
    }
}

struct RunSettings: Sendable, Equatable {
    var engine: Engine = .served
    var temperature: Double = 0.2
    var maxTokens: Int = 1024
    var noThink = true
    var seed: Int? = 7
}

struct CodeCheck: Identifiable, Sendable, Hashable {
    let id: Int
    let code: String
    let passed: Bool
    let diagnostics: String
}

struct ToolCallSummary: Identifiable, Sendable, Hashable {
    let id: Int
    let name: String
    let ok: Bool
    let arguments: String
}

struct RunResult: Sendable {
    var reply = ""
    var raw = ""
    var elapsed: Double = 0
    var promptTokens: Int?
    var completionTokens: Int?
    var tokensPerSecond: Double?
    var backend: String?
    var toolCalls: [ToolCallSummary] = []
    var repairs = 0
    var error: String?
    var checks: [CodeCheck] = []

    var checkSummary: (passed: Int, total: Int) {
        (checks.filter(\.passed).count, checks.count)
    }
}

enum ModelRunner {
    static func command(model: TrainedModel, prompt: String, settings: RunSettings,
                        tools: Toolchain, workDir: URL) throws -> (exe: String, args: [String], env: [String: String], cwd: URL) {
        let sandbox = workDir.appending(path: "sandbox")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let engine: Engine = model.canServe ? settings.engine : .mlx
        switch engine {
        case .served:
            guard let aro = tools.aro else { throw RunnerError("aro binary not found — set it in Settings.") }
            var args = ["ask", "--yes", "--no-mcp", "--no-resident", "--json",
                        "--temperature", String(settings.temperature),
                        "--max-tokens", String(settings.maxTokens)]
            if settings.noThink { args.append("--no-think") }
            if let s = settings.seed { args += ["--seed", String(s)] }
            var env: [String: String] = [:]
            if let id = model.publishedID {
                args += ["--model", id]
            } else {
                // Install the candidate where ModelManager looks for the
                // default id, as per-file links (lib/served_eval.py does the
                // same): nothing is copied, and the served path stays exact.
                let home = workDir.appending(path: "hf")
                try linkModel(model.url, into: home.appending(path: "ARO-Lang--aro-coder-6bit"))
                env["HF_HOME"] = home.path
                args += ["--model", "ARO-Lang/aro-coder-6bit"]
            }
            args.append(prompt)
            return (aro, args, env, sandbox)

        case .mlx:
            guard let python = tools.python else { throw RunnerError("Python not found — set it in Settings.") }
            var args = ["-m", "mlx_lm", "generate", "--max-tokens", String(settings.maxTokens),
                        "--temp", String(settings.temperature), "--prompt", settings.noThink ? "/no_think " + prompt : prompt]
            if let s = settings.seed { args += ["--seed", String(s)] }
            if model.kind == .adapter {
                guard let base = model.base else { throw RunnerError("The adapter does not name its base model.") }
                args += ["--model", base, "--adapter-path", model.url.path]
            } else {
                args += ["--model", model.url.path]
            }
            return (python, args, ["PYTHONUNBUFFERED": "1"], sandbox)
        }
    }

    struct RunnerError: LocalizedError {
        let message: String
        init(_ m: String) { message = m }
        var errorDescription: String? { message }
    }

    static func linkModel(_ source: URL, into target: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        guard let en = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let file as URL in en {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  file.lastPathComponent != ".commit_sha" else { continue }
            let rel = file.path.replacingOccurrences(of: source.path + "/", with: "")
            let dst = target.appending(path: rel)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: dst, withDestinationURL: file.resolvingSymlinksInPath())
        }
    }

    /// Turn the process output into a result.
    static func parse(output: String, engine: Engine, elapsed: Double, status: Int32) -> RunResult {
        var r = RunResult(raw: output, elapsed: elapsed)
        switch engine {
        case .served:
            if let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"),
               let data = String(output[start...end]).data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                r.reply = obj["reply"] as? String ?? ""
                r.error = obj["error"] as? String
                r.backend = obj["backend"] as? String
                if let t = obj["telemetry"] as? [String: Any] {
                    r.promptTokens = t["prompt_tokens"] as? Int
                    r.completionTokens = t["completion_tokens"] as? Int
                    if let s = t["seconds"] as? Double, s > 0, let c = r.completionTokens { r.tokensPerSecond = Double(c) / s }
                }
                let calls = obj["tool_calls"] as? [[String: Any]] ?? []
                r.toolCalls = calls.enumerated().map { i, c in
                    ToolCallSummary(id: i, name: c["name"] as? String ?? "?", ok: !(c["failed"] as? Bool ?? false),
                                    arguments: c["arguments"] as? String ?? "")
                }
                r.repairs = (obj["repairs"] as? [Any])?.count ?? 0
            } else {
                r.error = status == 0 ? "No JSON in aro ask output." : "aro ask exited with status \(status)."
                r.reply = ""
            }
        case .mlx:
            let parts = output.components(separatedBy: "==========")
            if parts.count >= 3 {
                r.reply = parts[1]
                    .replacingOccurrences(of: #"<think>\s*</think>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let stats = parts[2]
                for line in stats.split(separator: "\n") {
                    let nums = line.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
                    if line.hasPrefix("Prompt:"), let n = nums.first { r.promptTokens = Int(n) }
                    if line.hasPrefix("Generation:"), nums.count >= 2 {
                        r.completionTokens = Int(nums[0]); r.tokensPerSecond = nums[1]
                    }
                }
                r.backend = "mlx_lm"
            } else if status != 0 {
                r.error = "mlx_lm exited with status \(status)."
            } else {
                r.reply = output
            }
        }
        return r
    }

    /// ARO blocks from a reply.
    static func codeBlocks(in reply: String) -> [String] {
        var blocks: [String] = []
        let parts = reply.components(separatedBy: "```")
        guard parts.count >= 3 else { return [] }
        for i in stride(from: 1, to: parts.count, by: 2) {
            var body = parts[i]
            let firstLine = body.prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces).lowercased()
            if !firstLine.isEmpty, !firstLine.contains(" "), !firstLine.contains("(") {
                guard firstLine == "aro" else { continue }
                body = String(body.drop { $0 != "\n" })
            }
            let code = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if code.contains("<"), code.contains(">") { blocks.append(code) }
        }
        return blocks
    }

    /// Run `aro check` on each block.
    static func check(_ blocks: [String], aro: String?, workDir: URL) async -> [CodeCheck] {
        guard let aro else { return [] }
        var out: [CodeCheck] = []
        for (i, code) in blocks.enumerated() {
            let dir = workDir.appending(path: "check-\(i)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appending(path: "snippet.aro")
            // A one-liner is a statement, not a program: check it inside a
            // feature set so the verdict is about the statement.
            let isProgram = code.range(of: #"^\s*\([^)]*:[^)]*\)\s*\{"#, options: [.regularExpression, .anchored]) != nil
                || code.contains(") {")
            let source = isProgram ? code : "(Playground Snippet: Check) {\n\(code)\n}\n"
            try? source.write(to: file, atomically: true, encoding: .utf8)
            let r = await Shell.run(aro, ["check", file.path], cwd: dir, timeout: 60)
            let diag = (r.stdout + r.stderr).replacingOccurrences(of: dir.path + "/", with: "")
            out.append(CodeCheck(id: i, code: code, passed: r.status == 0, diagnostics: diag.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return out
    }
}

/// Where the tools live.
struct Toolchain: Sendable, Equatable {
    var aro: String?
    var python: String?

    static func resolve(trainDir: URL, aroOverride: String, pythonOverride: String) -> Toolchain {
        let repo = trainDir.deletingLastPathComponent()
        let aro = Shell.locate("aro", candidates: [aroOverride, "/opt/homebrew/bin/aro", "/usr/local/bin/aro",
                                                   repo.appending(path: ".build/release/aro").path])
        let python = Shell.locate("python3", candidates: [pythonOverride, trainDir.appending(path: ".venv/bin/python").path,
                                                          "/opt/homebrew/bin/python3", "/usr/bin/python3"])
        return Toolchain(aro: aro, python: python)
    }
}

// MARK: - Playground session

@MainActor
@Observable
final class PlaygroundSession {
    struct Slot: Identifiable {
        let id = UUID()
        var model: TrainedModel
        var live = ""
        var running = false
        var result: RunResult?
        var engine: Engine = .served
    }

    struct HistoryItem: Identifiable {
        let id = UUID()
        let date = Date()
        let prompt: String
        let slots: [Slot]
    }

    var prompt = "Write an ARO feature set that retrieves a user by id from the user-repository and returns it."
    var settings = RunSettings()
    var modelA: TrainedModel?
    var modelB: TrainedModel?
    private(set) var slots: [Slot] = []
    private(set) var history: [HistoryItem] = []
    private(set) var isRunning = false
    @ObservationIgnored private var current: StreamingProcess?
    @ObservationIgnored private var cancelled = false

    func run(tools: Toolchain) {
        guard !isRunning, let a = modelA else { return }
        let models = [a] + (modelB.map { [$0] } ?? [])
        slots = models.map { Slot(model: $0, engine: $0.canServe ? settings.engine : .mlx) }
        isRunning = true
        cancelled = false
        let prompt = self.prompt
        let settings = self.settings
        Task {
            for i in slots.indices {
                if cancelled { break }
                await runSlot(i, prompt: prompt, settings: settings, tools: tools)
            }
            isRunning = false
            history.insert(HistoryItem(prompt: prompt, slots: slots), at: 0)
            if history.count > 30 { history.removeLast() }
        }
    }

    func stop() {
        cancelled = true
        current?.terminate()
    }

    func restore(_ item: HistoryItem) {
        guard !isRunning else { return }
        prompt = item.prompt
        slots = item.slots
    }

    private func runSlot(_ i: Int, prompt: String, settings: RunSettings, tools: Toolchain) async {
        let model = slots[i].model
        let engine = slots[i].engine
        slots[i].running = true
        let work = FileManager.default.temporaryDirectory.appending(path: "aro-trainer/run-\(UUID().uuidString)")
        let start = Date()
        do {
            let cmd = try ModelRunner.command(model: model, prompt: prompt, settings: settings, tools: tools, workDir: work)
            let proc = StreamingProcess(executable: cmd.exe, args: cmd.args, cwd: cmd.cwd, env: cmd.env)
            current = proc
            let status: Int32 = await withCheckedContinuation { cont in
                do {
                    try proc.start(
                        onChunk: { [weak self] text in
                            Task { @MainActor in
                                guard let self, i < self.slots.count else { return }
                                self.slots[i].live += text
                                if self.slots[i].live.count > 200_000 {
                                    self.slots[i].live = String(self.slots[i].live.suffix(150_000))
                                }
                            }
                        },
                        onExit: { status in cont.resume(returning: status) })
                } catch {
                    cont.resume(returning: -1)
                }
            }
            current = nil
            // Let queued chunk tasks land before parsing.
            try? await Task.sleep(for: .milliseconds(120))
            var result = ModelRunner.parse(output: slots[i].live, engine: engine,
                                           elapsed: Date().timeIntervalSince(start), status: status)
            if cancelled { result.error = "Stopped." }
            let blocks = ModelRunner.codeBlocks(in: result.reply)
            result.checks = await ModelRunner.check(blocks, aro: tools.aro, workDir: work)
            slots[i].result = result
        } catch {
            var r = RunResult()
            r.error = error.localizedDescription
            slots[i].result = r
        }
        slots[i].running = false
        try? FileManager.default.removeItem(at: work)
    }
}
