// ============================================================
// AskSession.swift
// AROAsk - the REPL/one-shot driver: backend + tools + context
// ============================================================

import Foundation
import Crypto

/// Configuration for a single `aro ask` invocation.
public struct AskSessionConfig: Sendable {
    public var workingDirectory: URL
    public var model: String
    public var autoApproveAll: Bool
    public var maxToolCallRounds: Int
    public var temperature: Double
    /// Nucleus mass and top-k cutoff (GitLab #877). Defaults tuned for
    /// generating a language with a closed vocabulary — see
    /// `SamplingDefaults.aroCoding`.
    public var topP: Double
    public var topK: Int
    public var skipMCP: Bool
    /// The model is not given the tools that write or execute (GitLab
    /// #875). A tool the approver would refuse is not a capability — it is
    /// a round the model spends discovering that.
    public var readOnly: Bool
    /// File the user currently has open (editor focus). Its fresh content
    /// is injected into every request as a transient context block — never
    /// persisted to `.context`. Change at runtime via `setFocusFile(_:)`.
    public var focusFile: URL?
    /// Suppress TerminalUI output. Set by embedders (SOLARO) that render
    /// progress through the event sink instead of stdout/stderr.
    public var quiet: Bool
    /// Inject a transient "OPEN PROJECT" block (the project's source-file
    /// list) into every request so the model knows the layout without a
    /// `list_dir` round-trip. Off by default — enabled by editor embedders
    /// (SOLARO); the plain CLI keeps its existing prompt shape.
    public var injectProjectContext: Bool
    /// Print the answer as it is generated (GitLab #935): the visible text
    /// of each answer and retry, without `<think>` or `<tool_call>` spans.
    /// The CLI turns it on for a terminal; embedders get the same text as
    /// `AskEvent.textDelta`.
    public var streamOutput: Bool = false
    /// Generate on a running `aro ask --serve` for this model when there is
    /// one (GitLab #936). The CLI sets it for one-shots unless
    /// `--no-resident`; the REPL and embedders load the model themselves.
    public var useResidentModel: Bool = false
    /// Append one JSON line per generation to this file (GitLab #942).
    /// `$ARO_ASK_TELEMETRY_LOG` does the same when this is nil.
    public var telemetryLog: URL?
    /// Ceiling on every generation of the turn, below the budget's own
    /// (`--max-tokens`). A machine driving hundreds of turns — the training
    /// loop's actor (GitLab #946) — needs a bounded run more than a complete
    /// answer; nil leaves the budget to decide.
    public var maxOutputTokens: Int?
    /// Sample every request from this seed instead of the clock (GitLab
    /// #953). `nil` — the default — samples as before. Each request carries
    /// it, so each is reproducible on its own; see `SamplingSeed`.
    public var seed: UInt64?

    public init(
        workingDirectory: URL,
        model: String = "ARO-Lang/aro-coder-6bit",
        autoApproveAll: Bool = false,
        maxToolCallRounds: Int = 25,
        temperature: Double = SamplingDefaults.aroCoding.temperature,
        topP: Double = SamplingDefaults.aroCoding.topP,
        topK: Int = SamplingDefaults.aroCoding.topK,
        skipMCP: Bool = false,
        readOnly: Bool = false,
        focusFile: URL? = nil,
        quiet: Bool = false,
        injectProjectContext: Bool = false,
        telemetryLog: URL? = nil,
        streamOutput: Bool = false,
        seed: UInt64? = nil
    ) {
        self.workingDirectory = workingDirectory
        self.model = model
        self.autoApproveAll = autoApproveAll
        self.maxToolCallRounds = maxToolCallRounds
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.skipMCP = skipMCP
        self.readOnly = readOnly
        self.focusFile = focusFile
        self.quiet = quiet
        self.injectProjectContext = injectProjectContext
        self.telemetryLog = telemetryLog
        self.streamOutput = streamOutput
        self.seed = seed
    }
}

/// Progress events emitted while `ask()` runs — status lines and tool
/// activity. Lets embedders (SOLARO's co-pilot) show what the model is
/// doing and react to file modifications without scraping stdout.
public enum AskEvent: Sendable {
    case status(String)
    case toolCallStarted(name: String, arguments: String)
    /// `modifiedPath` is the workspace-relative path a mutating tool
    /// (write_file, edit_file, write_openapi, generate_docs) touched,
    /// nil for read-only tools or failures.
    case toolCallFinished(name: String, output: String, failed: Bool, modifiedPath: String?)
    /// Visible answer text as it is generated, when the session streams
    /// (GitLab #935). The final answer `ask()` returns may differ: a retry or
    /// a repair can replace what was streamed.
    case textDelta(String)
}

/// Optional host hooks that let an embedder (SOLARO) route file writes for
/// the OPEN editor document into the live editor buffer — so the co-pilot's
/// edits land in the document the user is looking at (undoable, on the fly)
/// instead of a disk write + reload — and expose the editor's current text
/// so the model sees unsaved changes.
///
/// All closures take ABSOLUTE paths and may hop to the host's UI actor
/// internally. `applyEdit` / `applyWrite` return `true` when the host handled
/// the change (the file is the open editor buffer); `false` lets the file
/// tool fall back to a normal disk write.
public struct AskEditorHooks: Sendable {
    public var liveText: @Sendable (_ absolutePath: String) async -> String?
    public var applyEdit: @Sendable (_ absolutePath: String, _ oldString: String, _ newString: String) async -> Bool
    public var applyWrite: @Sendable (_ absolutePath: String, _ content: String) async -> Bool

    public init(
        liveText: @escaping @Sendable (String) async -> String?,
        applyEdit: @escaping @Sendable (String, String, String) async -> Bool,
        applyWrite: @escaping @Sendable (String, String) async -> Bool
    ) {
        self.liveText = liveText
        self.applyEdit = applyEdit
        self.applyWrite = applyWrite
    }
}

/// Coordinates a single `aro ask` session: backend, tool registry, context
/// store, MCP bridges and the tool-call loop.
public actor AskSession {
    public let config: AskSessionConfig
    public let contextStore: ContextStore
    public let registry: ToolRegistry
    public let vectorStore: VectorStore
    public let embedder: any Embedder
    public let pathGuard: PathGuard
    public let approver: ToolApprover

    private var backend: (any LMBackend)?
    private var mcpBridges: [MCPClientBridge] = []
    private var contextLength: Int = 8192
    /// What the conversation costs and what still fits (GitLab #869, #870).
    /// Created once `contextLength` is known.
    private var budget = TokenBudget(window: 8192)
    /// What this session has already handed the model, so a second search
    /// returns other things (GitLab #874).
    private let retrievalMemory = RetrievalMemory()
    /// What this session cost, and what the harness had to correct in it
    /// (GitLab #878).
    private let tally = SessionTally()
    private var focusFile: URL?
    /// The system prompt this session sends, resolved once (GitLab #920).
    public let systemPrompt: String
    /// Where it came from: an override file, a verified model bundle, or the
    /// built-in training prompt.
    public let systemPromptSource: String
    private var eventSink: (@Sendable (AskEvent) -> Void)?
    private var editorHooks: AskEditorHooks?

    /// - Parameter approver: custom approval policy. Embedders (SOLARO)
    ///   pass one to route approvals through their own UI instead of the
    ///   terminal; nil falls back to `autoApproveAll` / interactive.
    public init(config: AskSessionConfig, approver: (any ToolApprover)? = nil) {
        self.config = config
        self.focusFile = config.focusFile
        let resolved = AskContext.resolveSystemPrompt(
            model: config.model, workingDirectory: config.workingDirectory)
        self.systemPrompt = resolved.text
        self.systemPromptSource = resolved.source
        self.contextStore = ContextStore(workingDirectory: config.workingDirectory)
        self.registry = ToolRegistry()
        let indexURL = config.workingDirectory
            .appendingPathComponent(".context.index")
            .appendingPathComponent("vectors.json")
        self.vectorStore = VectorStore(storeURL: indexURL)
        self.embedder = HashingEmbedder()
        self.pathGuard = PathGuard(root: config.workingDirectory)
        self.approver = approver
            ?? (config.autoApproveAll ? AutoApproveAll() : InteractiveApprover())
    }

    // MARK: - Lifecycle

    /// Prepare the session: register tools, load vector store, start MCP, select backend.
    public func prepare(modelManager: ModelManager) async throws {
        // 1. Built-in tools
        await registry.register(FileTools.all(guard: pathGuard, hooks: editorHooks))
        await registry.register(ShellTool.tool(guard: pathGuard))
        await registry.register(AROTools.all(guard: pathGuard))
        await registry.register(ProposalTools.all(cwd: config.workingDirectory))
        await registry.register([KnowledgeTool.aroKnowledge()])
        await registry.register(ProjectTools.all(guard: pathGuard))
        await registry.register(SearchTool.searchProject(
            store: vectorStore, embedder: embedder, memory: retrievalMemory))

        // 2. Vector store, MCP bridges, and model resolution run
        // in parallel — they're independent and each is multi-
        // second cold-start work (#368). The user previously
        // waited for all three sequentially.
        async let vectorReady: Void = vectorStore.load()
        async let mcpReady: Void = (config.skipMCP ? () : startMCPBridges())
        async let resolvedEntry = modelManager.entry(for: config.model)
        // The file for THIS platform's format: config.json for MLX, the .gguf
        // for llama-server, which cannot open a config.json (GitLab #940).
        async let resolvedFile = modelManager.primaryFileURL(for: config.model)

        try await vectorReady
        await mcpReady
        let entry = try await resolvedEntry
        let modelFile = await resolvedFile
        // A resident server already holds this model (GitLab #936): generate
        // there instead of loading it again. Everything else stays here.
        let selected: any LMBackend
        if config.useResidentModel, let resident = ResidentModel.connect(model: config.model) {
            selected = resident
            if !config.quiet { TerminalUI.printStatus("using the resident model server") }
        } else {
            selected = try await BackendFactory.detect(
                modelIdentifier: config.model,
                modelPath: modelFile
            )
        }
        self.contextLength = entry.contextLength ?? 8192
        await selected.setContextWindow(contextLength)
        try await selected.start()
        // The seed rides on every request from here on (GitLab #953).
        self.backend = SamplingSeed.backend(selected, seededWith: config.seed)
        await budget.setWindow(contextLength)
    }

    /// Register tools + MCP but skip backend startup (for slash commands).
    public func prepareRegistryOnly() async throws {
        await registry.register(FileTools.all(guard: pathGuard, hooks: editorHooks))
        await registry.register(ShellTool.tool(guard: pathGuard))
        await registry.register(AROTools.all(guard: pathGuard))
        await registry.register(ProposalTools.all(cwd: config.workingDirectory))
        await registry.register([KnowledgeTool.aroKnowledge()])
        await registry.register(ProjectTools.all(guard: pathGuard))
        await registry.register(SearchTool.searchProject(
            store: vectorStore, embedder: embedder, memory: retrievalMemory))
        try await vectorStore.load()
        if !config.skipMCP {
            await startMCPBridges()
        }
    }

    private func startMCPBridges() async {
        var servers: [MCPServerConfig] = []
        // No persisted context yet (first run) or an unreadable/corrupt store
        // → start from an empty list; the built-in `aro mcp` bridge is appended
        // below regardless, so a load failure just means no user-configured
        // extra servers this session.
        if let existing = try? contextStore.load(), let configured = existing.mcpServers {
            servers = configured
        }
        let hasAroMcp = servers.contains { $0.command.hasSuffix("aro") && $0.args.contains("mcp") }
        if !hasAroMcp {
            servers.append(MCPServerConfig(command: AROBinary.resolve(), args: ["mcp"]))
        }
        for server in servers {
            let bridge = MCPClientBridge(command: server.command, args: server.args)
            do {
                try await bridge.start()
                // An `aro mcp` tool that does what a built-in already does is
                // a second schema for one capability, under a prefix the
                // trained prompt tells the model never to use (GitLab #937).
                let builtIns = Set(await registry.list().map(\.name))
                let tools = MCPClientBridge.withoutDuplicates(
                    try await bridge.listTools(), of: builtIns)
                await registry.register(tools)
                mcpBridges.append(bridge)
            } catch {
                FileHandle.standardError.write(Data("warning: MCP bridge '\(server.command)' failed: \(error)\n".utf8))
            }
        }
    }

    public func shutdown() async {
        if let b = backend { await b.stop() }
        await shutdownTools()
    }

    /// Stop the MCP bridges and leave the backend running — for a backend
    /// that outlives this session (`--json --batch`, GitLab #946).
    public func shutdownTools() async {
        for bridge in mcpBridges { await bridge.stop() }
        mcpBridges = []
    }

    /// Run against a backend that is already started, instead of resolving
    /// one from the model manager. Used by tests, which drive the session
    /// with a scripted backend, and by callers that own the backend's
    /// lifetime themselves.
    public func installBackend(_ backend: any LMBackend, contextLength: Int = 8192) async {
        self.backend = backend
        self.contextLength = contextLength
        await backend.setContextWindow(contextLength)
        await budget.setWindow(contextLength)
    }

    /// How a finished answer's ARO is validated. `aro check` in a subprocess
    /// unless replaced — tests replace it with the in-process compiler so a
    /// repair can be exercised without an `aro` binary on the PATH.
    private var codeChecker: (@Sendable (String) -> (Bool, String))?

    func setCodeChecker(_ checker: (@Sendable (String) -> (Bool, String))?) {
        codeChecker = checker
    }

    // MARK: - Embedder hooks (focus file + progress events)

    /// Point the session at the file the user currently has open. Its
    /// fresh content is injected into every subsequent request; pass nil
    /// to stop injecting.
    public func setFocusFile(_ url: URL?) {
        focusFile = url
    }

    /// Workspace-relative display path of the current focus file, or nil.
    public func focusFilePath() -> String? {
        focusFile.map { displayPath(for: $0) }
    }

    /// What this session cost, and what the harness had to correct in it
    /// (GitLab #878). `aro ask --stats` prints it; the training pipeline is
    /// the real consumer.
    public func statistics() async -> SessionTally.Snapshot {
        await tally.current()
    }

    /// The tally as one line, and the latency totals as another (GitLab #942).
    public func statisticsSummary() async -> String {
        await tally.summary() + "\n" + TelemetryTotals(rounds).summary
    }

    /// The backend this session generates on, once prepared — so a batch
    /// can hand one loaded model to the next session (GitLab #946).
    public func currentBackend() -> (backend: any LMBackend, contextLength: Int)? {
        backend.map { ($0, contextLength) }
    }

    /// Every generation this session made, in order (GitLab #942).
    public func telemetry() -> [LMRoundTelemetry] { rounds }

    // MARK: - Measured generations (GitLab #942)

    private var rounds: [LMRoundTelemetry] = []

    // MARK: - The turn as data (GitLab #946)

    private var turnMessages: [AskMessage] = []
    /// The whole conversation at the snapshot, for rendering.
    private var turnHistory: [AskMessage] = []
    private var turnToolCalls: [AskToolCallRecord] = []
    private var turnRepair: AskRepairRecord?

    /// Record the turn's messages: from its user request to the end.
    private func snapshotTurn(_ messages: [AskMessage], prompt: String) {
        let start = messages.lastIndex { $0.role == "user" && $0.content == prompt } ?? 0
        turnMessages = Array(messages[start...])
        turnHistory = messages
    }

    /// Run one turn and return it as data, failure included — the machine
    /// interface `aro ask --json` prints (GitLab #946).
    public func askRecorded(_ prompt: String, events: [String] = []) async -> AskRunRecord {
        let roundsBefore = rounds.count
        var reply: String?
        var failure: String?
        do {
            reply = try await ask(prompt)
        } catch {
            failure = "\(error)"
        }
        let telemetry = Array(rounds[roundsBefore...])
        var rendered: String?
        if let backend {
            let tools = await toolScope(for: prompt).attached.map(\.toolDefinition)
            let request = LMChatRequest(
                model: config.model, messages: await requestMessages(from: turnHistory),
                tools: tools.isEmpty ? nil : tools)
            rendered = await backend.renderedPrompt(for: request, addGenerationPrompt: false)
        }
        let firstAnswer = turnRepair?.original
            ?? turnMessages.last(where: { $0.role == "assistant" })?.content
        let digest = SHA256.hash(data: Data(systemPrompt.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let backendName = backend?.name ?? "none"
        return AskRunRecord(
            prompt: prompt, model: config.model, backend: backendName,
            seed: config.seed,
            systemPrompt: AskPromptIdentity(source: systemPromptSource, sha256: digest,
                                            hash: String(digest.prefix(16))),
            reply: reply, firstAnswer: firstAnswer,
            messages: turnMessages, toolCalls: turnToolCalls,
            trajectory: turnToolCalls.map(AskTrajectoryStep.init),
            selfRepair: turnRepair,
            repairs: (turnRepair?.attempts ?? []).enumerated().map {
                AskRepairStep(attempt: $0.offset + 1, diagnostic: $0.element.error,
                              reply: $0.element.reply)
            },
            renderedTrajectory: rendered, events: events,
            telemetry: AskRunTelemetry(backend: backendName, rounds: telemetry),
            tally: await tally.current(), error: failure)
    }
    /// What the latest streamed generation showed (GitLab #935).
    private var lastStreamed = ""

    /// Whether `answer` is what the reader already watched stream in, so the
    /// CLI need not print it again. A retry or a repair that changed it —
    /// even by the whitespace normalisation — means it is printed whole.
    public func answerWasStreamed(_ answer: String) -> Bool {
        let shown = lastStreamed.trimmingCharacters(in: .whitespacesAndNewlines)
        return !shown.isEmpty && shown == answer.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var currentRound = 0
    private lazy var telemetryLog = TelemetryLog.fromEnvironment(override: config.telemetryLog)

    /// `backend.chat`, with what it cost recorded.
    ///
    /// The backend's own measurement where it has one (MLX times prefill and
    /// decode itself; llama-server reports its timings), wall time and the
    /// usage counts otherwise.
    private func measuredChat(_ backend: any LMBackend, _ request: LMChatRequest,
                              kind: String) async throws -> LMChatResponse.Choice.Message {
        let started = Date()
        // Answers and retries stream; repairs, summaries and /fix do not —
        // their output is shown as a preview, or not at all (GitLab #935).
        let streams = config.streamOutput && (kind == "answer" || kind.hasPrefix("retry"))
        var printer: StreamPrinter?
        if streams {
            let quiet = config.quiet
            let sink = eventSink
            printer = StreamPrinter(started: started) { visible in
                if !quiet { TerminalUI.printStreamed(visible) }
                sink?(.textDelta(visible))
            }
        }
        var onText: (@Sendable (String) -> Void)?
        if let printer { onText = { @Sendable delta in printer.feed(delta) } }
        let reply = try await backend.chat(request: request, onText: onText)
        if let printer {
            lastStreamed = printer.finish()
            if !lastStreamed.isEmpty, !config.quiet { TerminalUI.printStreamed("\n") }
        } else if kind == "answer" {
            lastStreamed = ""
        }
        let wall = Date().timeIntervalSince(started)
        var row: LMRoundTelemetry
        if let measured = await backend.telemetryOfLastChat() {
            row = measured
        } else {
            let usage = await backend.usageOfLastChat()
            row = LMRoundTelemetry(backend: backend.name, model: backend.modelIdentifier,
                                   promptTokens: usage?.promptTokens,
                                   generatedTokens: usage?.completionTokens,
                                   totalSeconds: wall)
        }
        row.kind = kind
        row.round = kind.hasPrefix("fix") || kind == "summary" ? nil : currentRound
        if let seen = printer?.secondsToFirstVisible { row.timeToFirstVisibleTokenSeconds = seen }
        row.totalSeconds = wall
        rounds.append(row)
        telemetryLog?.append(row)
        return reply
    }

    /// Receive status + tool-activity events while `ask()` runs. Used by
    /// SOLARO to show progress and reload files the model modified.
    public func setEventSink(_ sink: (@Sendable (AskEvent) -> Void)?) {
        eventSink = sink
    }

    /// Install host editor hooks (SOLARO). Set BEFORE `prepare()` /
    /// `prepareRegistryOnly()` so the file tools capture them at
    /// registration; passing nil restores plain disk writes.
    public func setEditorHooks(_ hooks: AskEditorHooks?) {
        editorHooks = hooks
    }

    private func emitStatus(_ message: String) {
        if !config.quiet { TerminalUI.printStatus(message) }
        eventSink?(.status(message))
    }

    private func emitToolCall(name: String, arguments: String) {
        if !config.quiet { TerminalUI.printToolCall(name: name, args: arguments) }
        eventSink?(.toolCallStarted(name: name, arguments: arguments))
    }

    private func emitToolResult(name: String, arguments: String, output: String, failed: Bool) {
        // The provenance trailer (GitLab #879) is for the harness, not for a
        // reader or an embedder: strip it from everything that leaves here.
        let shown = ToolResultEnvelope.visible(output)
        if !config.quiet { TerminalUI.printToolResult(name: name, output: shown) }
        let modified = failed ? nil : Self.modifiedPath(tool: name, argumentsJSON: arguments)
        eventSink?(.toolCallFinished(name: name, output: shown, failed: failed, modifiedPath: modified))
    }

    /// Tools that mutate the workspace, mapped to the argument key that
    /// carries the destination path. Lets event consumers know which file
    /// to reload without parsing tool output strings.
    private static let mutatingToolPathKeys: [String: [String]] = [
        "write_file": ["path"],
        "edit_file": ["path"],
        "write_openapi": ["output_path"],
        "generate_docs": ["output"],
    ]

    static func modifiedPath(tool: String, argumentsJSON: String) -> String? {
        guard let keys = mutatingToolPathKeys[tool] else { return nil }
        // `argumentsJSON` is model-generated and may be malformed mid-stream;
        // an unparseable blob (`try?` → nil) just means "no path detected here",
        // which the caller already handles as nil.
        guard let data = argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        for key in keys {
            if let value = obj[key] as? String, !value.isEmpty { return value }
        }
        // write_openapi defaults to openapi.yaml when output_path is omitted
        return tool == "write_openapi" ? "openapi.yaml" : nil
    }

    /// Path shown to the model / user: workspace-relative when inside the
    /// working directory, absolute otherwise.
    private func displayPath(for url: URL) -> String {
        let root = config.workingDirectory.standardizedFileURL.path
        let abs = url.standardizedFileURL.path
        if abs.hasPrefix(root + "/") {
            return String(abs.dropFirst(root.count + 1))
        }
        return abs
    }

    /// Cap for the injected focus-file block (~1.5k tokens of the 8k
    /// window) so a huge open file can't crowd out the conversation.
    private static let focusFileMaxChars = 6000

    /// Transient "OPEN FILE" context block: re-read on every request so
    /// the model always sees the file as it is on disk right now. Never
    /// persisted to `.context` — persisting would snapshot stale content
    /// and double it on every turn.
    private func focusFileMessage() async -> LMChatRequest.Message? {
        guard let url = focusFile else { return nil }
        // Prefer the host's LIVE editor buffer (unsaved edits included) over
        // disk, so "write a function here" sees exactly what the user is
        // looking at. Falls back to disk when no editor host is attached.
        let live = await editorHooks?.liveText(url.path)
        // The focus file is optional context. If there's no live buffer and the
        // disk read fails (`try?` → nil) — deleted, unreadable, non-UTF-8 — we
        // simply inject no OPEN FILE block rather than aborting the request.
        guard let content = live ?? (try? String(contentsOf: url, encoding: .utf8))
        else { return nil }
        let display = displayPath(for: url)
        var body = content
        var note = ""
        if body.count > Self.focusFileMaxChars {
            body = String(body.prefix(Self.focusFileMaxChars))
            note = "\n(file truncated here — use the read_file tool with an offset to see the rest)"
        }
        return LMChatRequest.Message(role: "system", content: """
        OPEN FILE: \(display)
        This is the file the user has open in the editor right now. It is \
        the default target: when the user says "this file", "this code", or \
        asks for a change without naming a file, they mean this one. Its \
        current content is below — you do not need read_file for it. Apply \
        modifications with edit_file or write_file using the path "\(display)".
        ```
        \(body)
        ```\(note)
        """)
    }

    /// Cap on the number of project files listed in the OPEN PROJECT block —
    /// enough to orient the model without crowding the context window.
    private static let projectContextMaxFiles = 80

    /// Transient "OPEN PROJECT" context block: the list of ARO source files
    /// (plus openapi/plugin/store manifests) in the working directory, so the
    /// model knows the project layout without a `list_dir` round-trip and
    /// prefers editing existing files. Re-scanned each request; never
    /// persisted to `.context`.
    private func projectContextMessage() -> LMChatRequest.Message? {
        let root = config.workingDirectory
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }

        var files: [String] = []
        for case let item as URL in enumerator {
            let name = item.lastPathComponent
            let ext = item.pathExtension.lowercased()
            let keep = ext == "aro" || ext == "store"
                || name == "openapi.yaml" || name == "openapi.yml"
                || name == "plugin.yaml"
            guard keep else { continue }
            let rel = displayPath(for: item)
            // Skip anything under a hidden/build/index/.context directory.
            if rel.hasPrefix(".") || rel.contains("/.") { continue }
            files.append(rel)
            if files.count >= Self.projectContextMaxFiles { break }
        }
        guard !files.isEmpty else { return nil }

        let list = files.sorted().map { "- \($0)" }.joined(separator: "\n")
        return LMChatRequest.Message(role: "system", content: """
        OPEN PROJECT: \(root.lastPathComponent)
        The user is working in this ARO project; its source files are listed \
        below (\(files.count) shown). Prefer editing existing files over \
        creating new ones, and use read_file / grep / search_project to \
        inspect any of them before changing them.
        \(list)
        """)
    }

    /// Convert stored messages to request messages, inserting the transient
    /// OPEN PROJECT and OPEN FILE context blocks before the latest user turn.
    private func requestMessages(from messages: [AskMessage]) async -> [LMChatRequest.Message] {
        var out = messages.map { $0.toRequestMessage() }
        // The session's prompt, sent as it is (GitLab #920). Not the one
        // frozen into `.context` when the conversation began — an old
        // conversation would otherwise be served whatever prompt was current
        // then — and nothing is appended to it: the model is trained on this
        // exact string, and the template's own tools block is the true list
        // of what is attached (#867's guarantee, without a second list in
        // the system prompt).
        if let first = out.first, first.role == "system" {
            let scope = ToolScope.apply(
                to: await registry.list(),
                situation: ToolScope.Situation(readOnly: config.readOnly))
            // A prompt in the older layout, with an AVAILABLE TOOLS section,
            // still has that section rewritten to the tools attached.
            out[0].content = ToolPromptCatalogue.hasSection(systemPrompt)
                ? ToolPromptCatalogue.substituted(into: systemPrompt, tools: scope.attached)
                : systemPrompt
            // A model that finds no way to write should know it is a policy,
            // so it answers with what to change rather than hunting for a
            // tool that is not there (#875). A message of its own, so the
            // trained prompt above stays byte-identical.
            if let notice = ToolScope.withheldNotice(scope.withheld) {
                out.insert(LMChatRequest.Message(role: "system", content: notice), at: 1)
            }
        }
        var context: [LMChatRequest.Message] = []
        if config.injectProjectContext, let project = projectContextMessage() {
            context.append(project)
        }
        if let focus = await focusFileMessage() { context.append(focus) }
        // After the stable history, not at its head (GitLab #934): a prompt
        // cache reuses the longest unchanged prefix, so a block that changes
        // whenever the user edits a file belongs as late as it can go. Just
        // before the latest user turn, it stays put across that turn's tool
        // rounds; at index 1 it invalidated the whole history on every edit.
        if !context.isEmpty {
            let at = out.lastIndex(where: { $0.role == "user" }) ?? out.count
            out.insert(contentsOf: context, at: max(at, out.isEmpty ? 0 : 1))
        }
        return out
    }

    /// The tools a request for `prompt` is given, and the names withheld.
    /// One function so `ask` and `firstRequest` cannot disagree.
    ///
    /// Two filters: the session's policy (`--read-only`, which the model is
    /// told about), then relevance to what this conversation has asked for
    /// (GitLab #937), which it is not — a tool nobody asked for is simply not
    /// in this request's schema.
    private func toolScope(for prompt: String) async -> (attached: [AskToolDescriptor], withheld: [String]) {
        let policy = ToolScope.apply(
            to: await registry.list(),
            situation: ToolScope.Situation(readOnly: config.readOnly))
        // Every user turn so far (a missing or unreadable `.context` is a
        // conversation that starts here), plus this one.
        let earlier = ((try? contextStore.load())?.messages ?? [])
            .filter { $0.role == "user" }.compactMap(\.content)
        let attached = ToolScope.relevant(policy.attached, to: earlier + [prompt])
        return (attached, policy.withheld)
    }

    /// The first request `ask(prompt)` would send, built the same way and
    /// sent nowhere. Nothing is persisted.
    ///
    /// `aro ask --dump-request` prints it, which is how the prompt the model
    /// is actually served can be compared with the one it was trained on
    /// (GitLab #920) and how the first-turn prefix is measured (GitLab #937)
    /// without loading a model.
    public func firstRequest(for prompt: String) async throws -> LMChatRequest {
        var context = try contextStore.load() ?? AskContext(model: config.model)
        context.messages.append(AskMessage(role: "user", content: prompt))
        let tools = await toolScope(for: prompt).attached.map(\.toolDefinition)
        let request = LMChatRequest(
            model: config.model,
            messages: await requestMessages(from: context.messages),
            tools: tools.isEmpty ? nil : tools,
            temperature: config.temperature,
            stream: false,
            topP: config.topP,
            topK: config.topK
        )
        // The seed `SeededBackend` would stamp on it (GitLab #953), so the
        // dump is the request a seeded run actually sends.
        return SamplingSeed.apply(config.seed, to: request)
    }

    // MARK: - Chat loop (post-inference tool-calling middleware)

    /// Send a user prompt, run the tool-call loop, and return the final
    /// assistant text. The `.context` file is updated as messages are appended.
    public func ask(_ prompt: String) async throws -> String {
        guard let backend = backend else { throw LMBackendError.notStarted }

        var context = try contextStore.loadOrCreate(model: config.model)
        await tally.record(turn: true)
        context.messages.append(AskMessage(role: "user", content: prompt))
        try contextStore.save(context)

        // What this turn did, for `--json` (GitLab #946).
        turnMessages = []
        turnHistory = []
        turnToolCalls = []
        turnRepair = nil
        var snapshotTaken = false
        defer {
            if !snapshotTaken { snapshotTurn(context.messages, prompt: prompt) }
        }

        // Auto-compact: summarize old turns when context grows too large
        try await compactIfNeeded(&context)

        // Which of the registered tools this request is given (#875).
        let scope = await toolScope(for: prompt)
        let tools = scope.attached.map(\.toolDefinition)
        if let notice = ToolScope.withheldNotice(scope.withheld) {
            emitStatus(notice)
        }
        // The schemas ride along in every request; the budget prices them
        // in from round one (GitLab #941).
        await budget.setOverhead(characters: TokenBudget.toolCharacters(tools))

        // Per-tool failure tracking + session-wide failure ceiling.
        // A flaky or broken tool would otherwise drive the model into
        // a tight retry storm — same call, same error, every round
        // — burning context and API quota. We stop dispatching a
        // single tool once it has failed `perToolFailureLimit` times
        // in a row, and surface a "tool persistently failing" message
        // to the model so it can pick a different approach (#369).
        var toolConsecutiveFailures: [String: Int] = [:]
        var totalToolFailures = 0
        /// Every tool this run dispatched, for the structural bail-out
        /// checks (GitLab #871).
        var toolCallsMade: [String] = []
        var bailoutsFired: Set<BailoutGuard.Finding> = []
        /// Whether this run wrote ARO to a file, which is the confirmed
        /// signal that `aro_check` is owed (GitLab #873).
        var wroteAROFile = false
        var groundingChecked = false
        let grounding = GroundingCheck(
            root: config.workingDirectory,
            proposalNumbers: GroundingCheck.proposalNumbers(in: config.workingDirectory))
        /// Requirements already compelled, so a model that ignores a forced
        /// call is not forced again for ever.
        var forcedAlready: Set<String> = []
        let perToolFailureLimit = 3
        let sessionFailureLimit = 20

        for round in 0..<config.maxToolCallRounds {
            currentRound = round
            // Keep the conversation inside the window on EVERY round, not
            // once before the loop (GitLab #869). `compactIfNeeded` above
            // runs when the conversation is smallest; everything that
            // follows — up to 25 rounds of file contents — used to go in
            // unmeasured, so a run that opened three large files mid-loop
            // could pass the check comfortably and still overflow.
            //
            // Tool results are shrunk first (#868): deterministic, free, and
            // it keeps the provenance a later turn needs. Summarising is the
            // fallback, because it costs a generation and loses paths.
            if round > 0, await budget.exceeds(fraction: 0.7, messages: context.messages) {
                // `fits` is called synchronously inside the compactor, so the
                // ratio is read once here rather than awaited per step. It
                // cannot change mid-compaction anyway.
                let ratio = await budget.charsPerToken
                let ceiling = Int(Double(contextLength) * 0.7)
                let report = ToolResultCompactor.compactUntilFits(
                    &context.messages,
                    fits: { msgs in
                        TokenBudget.tokens(in: msgs, charsPerToken: ratio) < ceiling
                    })
                if report.didAnything {
                    await tally.record(compacted: report.compacted)
                    emitStatus("context is filling up — elided \(report.compacted) earlier "
                             + "tool result(s), keeping their paths")
                }
                // Still over after the cheap step: fall back to summarising.
                if await budget.exceeds(fraction: 0.85, messages: context.messages) {
                    try await compactIfNeeded(&context)
                }
            }

            // A lookup this turn owes and has not made (GitLab #873). Named
            // in `tool_choice`, which takes the third option away: the model
            // may not answer instead of calling it. Only a *confirmed*
            // requirement is compelled — one read off what the turn produced,
            // never one guessed from the words of the request — and only
            // once, because a model that ignores a forced call will ignore
            // the next one too.
            let attachedNames = Set(tools.map { $0.function.name })
            let forced = ToolRequirement.outstanding(
                answer: "",
                toolCallsMade: toolCallsMade,
                wroteAROFile: wroteAROFile,
                attached: attachedNames)
                .first { $0.isCompellable && !forcedAlready.contains($0.preferred) }
            if let forced {
                forcedAlready.insert(forced.preferred)
                await tally.record(forcedCall: true)
                emitStatus("requiring \(forced.preferred) — \(forced.reason)")
            }

            var request = LMChatRequest(
                model: config.model,
                messages: await requestMessages(from: context.messages),
                tools: tools.isEmpty ? nil : tools,
                temperature: config.temperature,
                stream: false,
                topP: config.topP,
                topK: config.topK,
                forcedToolCall: forced?.preferred
            )
            // What is left for the answer after the prompt, counted on the
            // request as it will be sent, tool schemas included (GitLab
            // #869, #941). When not even the floor is left, the conversation
            // is shrunk — tool results first, then a summary — and when that
            // is not enough the request is refused with a reason. It is never
            // sent without a ceiling.
            request = try await fitToWindow(request, context: &context)
            var reply = try await measuredChat(backend, request, kind: "answer")

            // What that request actually cost, from whoever counted it
            // (GitLab #870). The MLX backend counts exactly; an
            // OpenAI-compatible server reports `usage.prompt_tokens`; a
            // backend that does neither returns nil and the estimate stands.
            await budget.observe(
                usage: await backend.usageOfLastChat(),
                promptCharacters: TokenBudget.characters(in: request))

            // Verbose mode: dump the raw model output (including `<think>`)
            // to stderr so the user can see what the model was reasoning
            // about. Useful when the truncation warning fires and you want
            // to know what was actually going on.
            if Self.isVerbose, let raw = reply.content, !raw.isEmpty {
                FileHandle.standardError.write(Data(
                    "\n=== model raw output ===\n\(raw)\n=== end raw ===\n\n".utf8
                ))
            }

            // Strip thinking BEFORE persisting — anything saved to .context
            // is replayed verbatim on the next turn, so leaking raw `<think>`
            // (especially an unclosed one from a truncation) poisons future
            // conversations and the model goes off the rails. The MLX
            // backend also strips internally; this is the choke point for
            // non-MLX backends (llama-server, remote, OpenAI).
            var stripped = stripThinking(reply.content ?? "")

            // Auto-retry: when the model stalls in `<think>` with no body
            // (it emitted just the opening tag and nothing after), retry
            // once with /no_think prepended to bypass reasoning entirely.
            // The model usually produces a direct answer the second time.
            // Skip the retry if the user already asked for /no_think.
            // A stall is a message with no answer in it. A `<think>` block
            // followed by four good paragraphs is an answer with a preamble,
            // and regenerating it costs the reader the wait and gains
            // nothing (GitLab #872).
            // The corrective retries below. A retry the window cannot take
            // leaves the block with `break retries` (GitLab #941).
            retries: do {
            if stripped.truncatedDuringThinking
                && stripped.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (reply.toolCalls ?? []).isEmpty
                && Self.thinkingTail(reply.content ?? "") == nil
                && !prompt.hasPrefix("/no_think") {
                emitStatus("model stalled while thinking — retrying with /no_think…")
                await tally.recordRetry("no-think")
                var retryMessages = context.messages
                if let lastUser = retryMessages.lastIndex(where: { $0.role == "user" }) {
                    let orig = retryMessages[lastUser].content ?? ""
                    if !orig.hasPrefix("/no_think") {
                        retryMessages[lastUser] = AskMessage(
                            role: "user",
                            content: "/no_think " + orig
                        )
                    }
                }
                let retryRequestUnsized = LMChatRequest(
                    model: config.model,
                    messages: await requestMessages(from: retryMessages),
                    tools: tools.isEmpty ? nil : tools,
                    temperature: config.temperature,
                    stream: false,
                    topP: config.topP,
                    topK: config.topK
                )
                // A retry the window cannot take is skipped, not sent
                // uncapped (GitLab #941); the reply in hand stands.
                guard let retryRequest = await sized(retryRequestUnsized) else {
                    emitStatus("context window is full — not retrying")
                    break retries
                }
                let retryReply = try await measuredChat(backend, retryRequest, kind: "retry:no-think")
                if Self.isVerbose, let raw = retryReply.content, !raw.isEmpty {
                    FileHandle.standardError.write(Data(
                        "\n=== model raw output (retry) ===\n\(raw)\n=== end raw ===\n\n".utf8
                    ))
                }
                let retryStripped = stripThinking(retryReply.content ?? "")
                // Keep the better of the two, not the later one (GitLab
                // #872). A retry that comes back level leaves the answer the
                // user already watched arrive.
                if ReplyQuality.shouldReplace(
                    current: ReplyQuality(text: stripped.text,
                                          toolCalls: reply.toolCalls,
                                          truncated: stripped.truncatedDuringThinking),
                    with: ReplyQuality(text: retryStripped.text,
                                       toolCalls: retryReply.toolCalls,
                                       truncated: retryStripped.truncatedDuringThinking)) {
                    reply = retryReply
                    stripped = retryStripped
                }
            }

            // Second-stage retry: when the /no_think pass above still
            // returns empty content (the dominant round-2 failure: model
            // emits `<think></think>` then EOS), re-issue the request
            // with a "/no_think Output only ARO code, no commentary."
            // prefix. The combination bypasses both the thinking pathway
            // and the empty-collapse: in the 100-prompt eval this nudge
            // alone lifts reply rate from 15% to 59%. Skip if the prompt
            // already carries the directive.
            let directivePrefix = "Output only ARO code, no commentary. "
            if stripped.text.isEmpty
                && (reply.toolCalls ?? []).isEmpty
                && !prompt.contains(directivePrefix) {
                emitStatus("model returned no content — retrying with code-only directive…")
                await tally.recordRetry("code-only")
                var directiveMessages = context.messages
                if let lastUser = directiveMessages.lastIndex(where: { $0.role == "user" }) {
                    let orig = directiveMessages[lastUser].content ?? ""
                    let base = orig.hasPrefix("/no_think ")
                        ? String(orig.dropFirst("/no_think ".count))
                        : orig
                    directiveMessages[lastUser] = AskMessage(
                        role: "user",
                        content: "/no_think " + directivePrefix + base
                    )
                }
                let directiveRequestUnsized = LMChatRequest(
                    model: config.model,
                    messages: await requestMessages(from: directiveMessages),
                    tools: tools.isEmpty ? nil : tools,
                    temperature: config.temperature,
                    stream: false,
                    topP: config.topP,
                    topK: config.topK
                )
                // A retry the window cannot take is skipped, not sent
                // uncapped (GitLab #941); the reply in hand stands.
                guard let directiveRequest = await sized(directiveRequestUnsized) else {
                    emitStatus("context window is full — not retrying")
                    break retries
                }
                let directiveReply = try await measuredChat(backend, directiveRequest, kind: "retry:code-only")
                if Self.isVerbose, let raw = directiveReply.content, !raw.isEmpty {
                    FileHandle.standardError.write(Data(
                        "\n=== model raw output (directive retry) ===\n\(raw)\n=== end raw ===\n\n".utf8
                    ))
                }
                let directiveStripped = stripThinking(directiveReply.content ?? "")
                if ReplyQuality.shouldReplace(
                    current: ReplyQuality(text: stripped.text,
                                          toolCalls: reply.toolCalls,
                                          truncated: stripped.truncatedDuringThinking),
                    with: ReplyQuality(text: directiveStripped.text,
                                       toolCalls: directiveReply.toolCalls,
                                       truncated: directiveStripped.truncatedDuringThinking)) {
                    reply = directiveReply
                    stripped = directiveStripped
                }
            }

            // Disguised-tool retry: the model sometimes "calls" a tool by
            // printing it as a shell command in a ```bash block (e.g.
            // `aro_mcp_aro_check /path`) instead of using the tool-call
            // protocol, so nothing runs and the user gets a fake command.
            // Nudge it once to re-issue as a real tool call. Operate on a
            // copy so the corrective turn never lands in saved context.
            if (reply.toolCalls ?? []).isEmpty
                && looksLikeDisguisedToolCall(stripped.text, toolNames: tools.map { $0.function.name }) {
                emitStatus(
                    "model wrote a tool call as a code block instead of invoking it — " +
                    "retrying via the tool-call protocol…"
                )
                await tally.recordRetry("disguised-tool-call")
                var nudgeMessages = context.messages
                nudgeMessages.append(AskMessage(
                    role: "assistant",
                    content: stripped.text.isEmpty ? nil : stripped.text,
                    toolCalls: nil
                ))
                nudgeMessages.append(AskMessage(
                    role: "user",
                    content: """
                    That tool call was written as a code block, so it did not run. \
                    Never print a tool name (such as read_file or aro_check) as a shell \
                    command or inside a code fence. Invoke the tool through the tool-call \
                    protocol so it actually executes, then use its result to answer.
                    """
                ))
                let nudgeRequestUnsized = LMChatRequest(
                    model: config.model,
                    messages: await requestMessages(from: nudgeMessages),
                    tools: tools.isEmpty ? nil : tools,
                    temperature: config.temperature,
                    stream: false,
                    topP: config.topP,
                    topK: config.topK
                )
                // A retry the window cannot take is skipped, not sent
                // uncapped (GitLab #941); the reply in hand stands.
                guard let nudgeRequest = await sized(nudgeRequestUnsized) else {
                    emitStatus("context window is full — not retrying")
                    break retries
                }
                let nudgeReply = try await measuredChat(backend, nudgeRequest, kind: "retry:tool-call-nudge")
                if Self.isVerbose, let raw = nudgeReply.content, !raw.isEmpty {
                    FileHandle.standardError.write(Data(
                        "\n=== model raw output (tool-call nudge) ===\n\(raw)\n=== end raw ===\n\n".utf8
                    ))
                }
                let nudgeStripped = stripThinking(nudgeReply.content ?? "")
                if ReplyQuality.shouldReplace(
                    current: ReplyQuality(text: stripped.text,
                                          toolCalls: reply.toolCalls,
                                          truncated: stripped.truncatedDuringThinking),
                    with: ReplyQuality(text: nudgeStripped.text,
                                       toolCalls: nudgeReply.toolCalls,
                                       truncated: nudgeStripped.truncatedDuringThinking)) {
                    reply = nudgeReply
                    stripped = nudgeStripped
                }
            }

            }

            if stripped.truncatedDuringThinking {
                // Retry didn't help (or wasn't run). Surface the tail of
                // the reasoning block as a best-effort explanation —
                // partial reasoning is almost always more informative than
                // a bare "I ran out of tokens" warning.
                let fallback = Self.thinkingTail(reply.content ?? "")
                if let fallback, !fallback.isEmpty {
                    emitStatus(
                        "model didn't finalise an answer — showing its reasoning instead. " +
                        "Use `aro ask --no-think \"<prompt>\"` for a direct reply."
                    )
                    stripped = StrippedReply(text: fallback, truncatedDuringThinking: false)
                } else {
                    emitStatus(
                        "model spent its token budget thinking and produced no answer — " +
                        "try `aro ask --no-think \"<prompt>\"` to skip the reasoning step, " +
                        "or `aro ask -v` to see what it was thinking about"
                    )
                }
            }

            // Normalise the missing-space-before-`<` bug the base model bakes
            // into ARO output, for every backend (see normalizeAROWhitespace).
            // Done before persist so the saved turn, the self-repair `aro
            // check`, and the returned text all see the corrected code.
            if !stripped.text.isEmpty {
                let beforeNormalisation = stripped.text
                stripped = StrippedReply(
                    text: normalizeAROWhitespace(stripped.text),
                    truncatedDuringThinking: stripped.truncatedDuringThinking
                )
                // A repair is a defect the prompt was supposed to prevent.
                // Counting it keeps the prompt failure visible instead of
                // quietly papered over (GitLab #878).
                if stripped.text != beforeNormalisation {
                    await tally.recordRepair("aro-whitespace")
                }
            }

            // Persist assistant turn (stripped)
            let encodedToolCalls = try encodeToolCalls(reply.toolCalls)
            context.messages.append(AskMessage(
                role: "assistant",
                content: stripped.text.isEmpty ? nil : stripped.text,
                toolCalls: encodedToolCalls
            ))
            try contextStore.save(context)

            // If no tool calls, we have a final text reply — validate any ARO code
            guard let toolCalls = reply.toolCalls, !toolCalls.isEmpty else {
                // The turn is about to end. Two failures are visible only
                // now, and only structurally: an answer that handed the
                // reader a tool name, and ARO code that was never checked
                // (GitLab #871). Each nudge fires once — a model that
                // ignores the first will ignore the second, and each one
                // costs the reader a regeneration of an answer they already
                // watched arrive.
                if let finding = BailoutGuard.inspect(
                    answer: stripped.text,
                    toolNames: tools.map { $0.function.name },
                    toolCallsMade: toolCallsMade,
                    alreadyFired: bailoutsFired) {
                    bailoutsFired.insert(finding)
                    await tally.recordRetry("bail-out")
                    emitStatus(Self.bailoutStatus(for: finding))
                    context.messages.append(AskMessage(
                        role: "assistant",
                        content: stripped.text.isEmpty ? nil : stripped.text))
                    context.messages.append(AskMessage(role: "user", content: finding.nudge))
                    try contextStore.save(context)
                    continue
                }

                // Claims this project contradicts — a path that is not here,
                // a proposal that does not exist, a qualifier ARO does not
                // have (GitLab #876). Deterministic: everything checked is
                // checked against the repo, so the verdict cannot itself be
                // a hallucination. Fires once, like the bail-outs.
                if !groundingChecked {
                    groundingChecked = true
                    let findings = grounding.inspect(answer: stripped.text)
                    if !findings.isEmpty {
                        await tally.recordRetry("ungrounded-claim")
                        emitStatus("answer makes \(findings.count) claim(s) this project "
                                 + "contradicts — asking for it again…")
                        context.messages.append(AskMessage(
                            role: "assistant",
                            content: stripped.text.isEmpty ? nil : stripped.text))
                        context.messages.append(AskMessage(
                            role: "user",
                            content: GroundingCheck.correction(for: findings)))
                        try contextStore.save(context)
                        continue
                    }
                }

                let finalText = stripped.text
                // The trajectory up to the first final answer; repair turns
                // are recorded apart from it.
                snapshotTurn(context.messages, prompt: prompt)
                snapshotTaken = true
                let validated = try await selfRepairIfNeeded(
                    text: finalText,
                    originalUserRequest: prompt,
                    context: &context,
                    tools: tools
                )
                // Make sure the cursor and ANSI state are clean before
                // returning to the user. The model's stream can leave the
                // terminal in a dimmed/hidden-cursor state.
                if !config.quiet { TerminalUI.resetTerminal() }
                return validated
            }

            // Execute each tool call
            for call in toolCalls {
                let name = call.function.name
                emitToolCall(name: name, arguments: call.function.arguments)

                // Short-circuit if this specific tool keeps failing
                // — feed the model a clear "stop trying me" message
                // instead of dispatching again. The model usually
                // pivots to an alternative approach (#369).
                if let consec = toolConsecutiveFailures[name],
                   consec >= perToolFailureLimit {
                    let msg = "Tool '\(name)' is persistently failing (skipped after \(consec) consecutive failures). Try a different approach."
                    emitToolResult(name: name, arguments: call.function.arguments, output: msg, failed: true)
                    context.messages.append(AskMessage(
                        role: "tool",
                        content: msg,
                        toolCallId: call.id
                    ))
                    try contextStore.save(context)
                    continue
                }

                let output: String
                var failed = false
                do {
                    // Exponential backoff before retrying a tool that
                    // has already failed this session. 0 → 200ms →
                    // 400ms → 800ms keeps the loop responsive on
                    // first failure but bounds the retry storm.
                    if let consec = toolConsecutiveFailures[name], consec > 0 {
                        let delayMs = min(2000, 200 * (1 << min(consec - 1, 4)))
                        // Task.sleep only throws on cancellation; a cancelled
                        // backoff should just fall through to the attempt (the
                        // dispatch below will observe cancellation itself).
                        try? await Task.sleep(for: .milliseconds(delayMs))
                    }
                    output = try await registry.dispatch(
                        name: name,
                        argumentsJSON: call.function.arguments,
                        approver: approver
                    )
                } catch let e as AskToolError where e.description.contains("User denied") {
                    output = "Tool call denied by user."
                } catch {
                    output = "error: \(error)"
                    failed = true
                }

                if failed {
                    toolConsecutiveFailures[name, default: 0] += 1
                    totalToolFailures += 1
                } else {
                    toolConsecutiveFailures[name] = 0
                }
                toolCallsMade.append(name)
                turnToolCalls.append(AskToolCallRecord(
                    round: round, id: call.id, name: name,
                    arguments: call.function.arguments,
                    output: ToolResultEnvelope.visible(output), failed: failed))
                await tally.record(toolCall: true, toolFailure: failed)
                if ToolRequirement.wroteARO(tool: name, argumentsJSON: call.function.arguments) {
                    wroteAROFile = true
                }

                emitToolResult(name: name, arguments: call.function.arguments, output: output, failed: failed)

                context.messages.append(AskMessage(
                    role: "tool",
                    content: output,
                    toolCallId: call.id
                ))
                try contextStore.save(context)

                if totalToolFailures >= sessionFailureLimit {
                    let msg = "Aborting session: \(sessionFailureLimit) tool failures across this conversation. Re-issue your request after fixing the failing tools."
                    emitStatus(msg)
                    return msg
                }
            }

            if round == config.maxToolCallRounds - 1 {
                return "[aro ask] stopped after \(config.maxToolCallRounds) tool-call rounds"
            }
        }
        return ""
    }

    /// True when `ARO_ASK_VERBOSE` is set (by `-v`/`--verbose` or directly
    /// in the environment). Gates `=== model raw output ===` dumps so the
    /// user can see what the model was thinking about.
    static var isVerbose: Bool {
        ProcessInfo.processInfo.environment["ARO_ASK_VERBOSE"] != nil
    }

    /// Pull the contents of a `<think>...</think>` block (or the trailing
    /// open-but-unclosed `<think>` block from a truncated generation) out
    /// of a raw model reply. Used as a fallback "explanation" when the
    /// model spent its whole budget reasoning and never produced a clean
    /// answer — surfacing the reasoning is almost always more useful than
    /// a bare "I ran out of tokens" warning.
    ///
    /// Returns the last ~600 chars (prefixed with `…` if truncated) so the
    /// user gets the most recent line of reasoning rather than the opening
    /// preamble. Returns nil if there's no `<think>` content to show.
    static func thinkingTail(_ raw: String, maxChars: Int = 600) -> String? {
        guard let openRange = raw.range(of: "<think>") else { return nil }
        let after = raw[openRange.upperBound...]
        let endIndex = after.range(of: "</think>")?.lowerBound ?? after.endIndex
        let body = String(after[..<endIndex])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        if body.count > maxChars {
            let tail = body.suffix(maxChars)
            return "…" + String(tail)
        }
        return body
    }

    // MARK: - Post-inference self-repair

    /// Wall-clock budget for the repair loop. Once exceeded the loop bails
    /// out with whatever the latest reply is, instead of burning ~60 s per
    /// attempt times five attempts (= 5 minutes wasted) on hopeless cases.
    private static let repairWallClockBudget: TimeInterval = 90

    /// Per-attempt temperature schedule. Same temperature reproduces the
    /// same wrong output, so the schedule widens monotonically. Capped at
    /// 1.5 in the loop body so a high `config.temperature` baseline doesn't
    /// run away.
    private static let repairTempOffsets: [Double] = [0.0, 0.3, 0.6, 0.9]

    /// Extract ```aro code blocks from text.
    private func extractAroBlocks(_ text: String) -> [String] {
        let pattern = #"```aro\n([\s\S]*?)```"#
        // Compile-time-constant pattern: `try?` can only yield nil if this
        // literal is edited into something invalid, which a test would catch.
        // At runtime it always compiles, so "no blocks" is the honest result.
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: text) else { return nil }
            let block = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            return block.isEmpty ? nil : block
        }
    }

    /// True when the raw reply contains a ```aro fenced block whose body
    /// includes a feature-set header `(name: activity) {`. Q&A replies
    /// often include short illustrative snippets that are valid ARO syntax
    /// in context but not a runnable program; running `aro check` on those
    /// produces a misleading FAIL, so we gate the repair loop on this
    /// heuristic. Anchored on the ```aro\n fence so unfenced ARO-like
    /// prose never triggers the loop.
    private func containsCompleteProgram(in text: String) -> Bool {
        let pattern = #"```aro\n[\s\S]*?\(\s*[\w\- ]+\s*:\s*[^)]+\)\s*\{"#
        // Compile-time-constant pattern (see extractAroBlocks): only nil if the
        // literal itself is broken. Runtime failure → "no complete program",
        // which just skips the repair loop — a safe degradation.
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let r = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: r) != nil
    }

    /// Detect when the model has inlined a tool call as text inside an
    /// ```aro``` block (e.g. `read_file("foo.aro")`). This is not ARO
    /// syntax — it's a sign the model failed to use the tool-call protocol.
    /// Returning true tells the caller to skip aro check + emit a one-time
    /// hint instead of running the repair loop.
    private func looksLikeInlinedToolCall(_ block: String) -> Bool {
        let toolNames = [
            "read_file", "write_file", "edit_file", "list_dir", "grep",
            "search_project", "aro_check", "aro_run", "aro_build", "aro_test",
            "create_plugin", "generate_docs", "list_actions", "list_proposals",
            "read_proposal", "parse_aro", "run_shell", "write_openapi",
        ]
        let pattern = #"\b(\#(toolNames.joined(separator: "|")))\s*\("#
        // Pattern is built from the fixed `toolNames` list (plain identifiers),
        // so it always compiles; `try?` → nil is unreachable at runtime and the
        // `false` fallback would merely skip the inlined-tool-call hint.
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let r = NSRange(block.startIndex..., in: block)
        return regex.firstMatch(in: block, range: r) != nil
    }

    /// True when the reply carries no structured tool call but a fenced code
    /// block is really a disguised tool invocation — the model wrote the tool
    /// as a shell command (```bash\naro_mcp_aro_check /path\n```) or a
    /// function call in a non-ARO block instead of using the JSON tool-call
    /// protocol, so nothing actually ran. Matches the underscore /
    /// `aro_mcp_`-prefixed TOOL names, never the space-separated `aro check`
    /// CLI form, so legitimate CLI examples in answers are left untouched.
    /// The status line for a bail-out, phrased so the reader knows why the
    /// answer they just watched is being redone.
    static func bailoutStatus(for finding: BailoutGuard.Finding) -> String {
        switch finding {
        case .handedOverAToolName(let name):
            return "model told you to run '\(name)' instead of running it — asking it to call the tool…"
        case .wroteCodeWithoutChecking:
            return "model wrote ARO without checking it — asking it to run aro_check…"
        }
    }

    private func looksLikeDisguisedToolCall(_ text: String, toolNames: [String]) -> Bool {
        guard !toolNames.isEmpty else { return false }
        // Candidate command tokens: each tool name plus the wrapper prefixes
        // the model invents when it can't reach the real protocol.
        var tokens = Set<String>()
        for name in toolNames {
            tokens.insert(name)
            tokens.insert("aro_mcp_" + name)
            tokens.insert("mcp_" + name)
            tokens.insert("functions." + name)
        }
        // Scan fenced code blocks only — prose that merely names a tool is
        // fine; a runnable-looking block is the failure signal.
        // Compile-time-constant fence pattern: only nil if this literal is
        // broken (a test would catch it); at runtime it always compiles.
        guard let fence = try? NSRegularExpression(
            pattern: #"```[^\n]*\n(.*?)```"#, options: [.dotMatchesLineSeparators]
        ) else { return false }
        let full = NSRange(text.startIndex..., in: text)
        for m in fence.matches(in: text, range: full) {
            guard let br = Range(m.range(at: 1), in: text) else { continue }
            for rawLine in text[br].split(separator: "\n") {
                var line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("$ ") { line = String(line.dropFirst(2)) }
                // First token, up to whitespace or an opening paren.
                let head = line.prefix { $0 != " " && $0 != "\t" && $0 != "(" }
                if tokens.contains(String(head)) { return true }
            }
        }
        return false
    }

    /// Insert the missing space before `<` that the base model bakes into
    /// ARO output (`Return an<OK: status>.` → `Return an <OK: status>.`,
    /// `... to the<console>.` → `... to the <console>.`). The name after `<`
    /// may be lowercase (system objects, qualifiers, variables) or uppercase
    /// (status literals like OK/Created and PascalCase event names), so the
    /// class spans both. Canonical ARO always has whitespace before `<`, so
    /// the rewrite is safe; the space-separated `aro check` CLI form and
    /// spaced comparisons (`count < 3`) are left untouched. Applied here
    /// rather than in a single backend so every backend — MLX, llama-server,
    /// remote, OpenAI — gets the same correction. Mirrors
    /// `Train/lib/config.py::_normalize_aro_whitespace`.
    private static let missingSpaceBeforeAngle: NSRegularExpression = {
        // Force-try is fine — the pattern is a compile-time literal.
        try! NSRegularExpression(pattern: #"(\w)<([A-Za-z])"#)
    }()

    private func normalizeAROWhitespace(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return Self.missingSpaceBeforeAngle.stringByReplacingMatches(
            in: text, range: range, withTemplate: "$1 <$2"
        )
    }

    /// Render a short preview of a proposed fix for printing between
    /// repair attempts. Keeps the first 3 + last 2 lines, dimmed.
    private func previewCode(_ code: String) -> String {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 6 else {
            return lines.map { "  \($0)" }.joined(separator: "\n")
        }
        let head = lines.prefix(3).map { "  \($0)" }.joined(separator: "\n")
        let tail = lines.suffix(2).map { "  \($0)" }.joined(separator: "\n")
        return "\(head)\n  ... (\(lines.count - 5) more lines)\n\(tail)"
    }

    /// Run `aro check` on code. Returns (passed, errorMessage).
    private func runAroCheck(_ code: String) -> (Bool, String) {
        if let codeChecker { return codeChecker(code) }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            try code.write(to: tmp.appendingPathComponent("main.aro"), atomically: true, encoding: .utf8)
            let aroBin = AROBinary.resolve()
            let result = try ProcessRunner.runAndCapture(
                executable: aroBin,
                arguments: ["check", tmp.path],
                timeout: 10
            )
            // Best-effort temp cleanup; a leftover dir under the system temp
            // directory is harmless and reclaimed by the OS.
            try? fm.removeItem(at: tmp)
            if result.exitCode == 0 {
                return (true, "")
            }
            let error = (result.stderr.isEmpty ? result.stdout : result.stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, String(error.prefix(500)))
        } catch {
            // Best-effort cleanup on the error path too; the check already
            // failed, so a leftover temp dir is the least of our concerns.
            try? fm.removeItem(at: tmp)
            return (false, "aro check failed: \(error)")
        }
    }

    /// If the model's reply contains a complete ARO program, validate it
    /// with aro check. On failure feed the error back and ask the model to
    /// fix it, up to `repairTempOffsets.count` times, varying temperature
    /// across attempts. The repair loop is printed to console (with a
    /// preview of each proposed fix) but collapsed to a single assistant
    /// message in the saved context.
    ///
    /// Skips entirely when:
    ///  - the reply has no ```aro``` blocks
    ///  - the only blocks are illustrative fragments (no feature-set header)
    ///  - the only blocks contain inlined tool-call syntax
    /// Times out after `repairWallClockBudget` seconds regardless of
    /// remaining attempts.
    private func selfRepairIfNeeded(
        text: String,
        originalUserRequest: String,
        context: inout AskContext,
        tools: [LMToolDefinition]
    ) async throws -> String {
        guard let backend = backend else { return text }

        // Anchor on the ```aro\n fence + feature-set header. Q&A snippets
        // without a feature-set wrapper never enter the repair loop —
        // running aro check on a fragment FAILs misleadingly and burns
        // retries on hopeless cases.
        guard containsCompleteProgram(in: text) else { return text }

        let blocks = extractAroBlocks(text)
        guard !blocks.isEmpty else { return text }

        // Skip + hint if the model inlined a tool name as ARO text.
        if blocks.contains(where: { looksLikeInlinedToolCall($0) }) {
            emitStatus(
                "ignored ```aro``` block containing inlined tool-call syntax — " +
                "use the JSON tool-call protocol, not function-call text in code blocks"
            )
            return text
        }

        let combined = blocks.joined(separator: "\n\n")
        let (passed, originalError) = runAroCheck(combined)
        if passed { return text }

        // The answer that failed, captured before anything is appended
        // (GitLab #930). The repair turns below are appended after the
        // original assistant message, so reading the "broken" side off the
        // slice that starts here took the first *repair attempt* for the
        // answer that failed, and a repair that worked first time — one
        // assistant message, broken == fixed — was never logged at all.
        let original = text
        var repairedAfter: Int?
        turnRepair = AskRepairRecord(original: original, originalError: originalError,
                                     attempts: [], succeeded: false)
        defer { turnRepair?.succeeded = repairedAfter != nil }

        let preRepairCount = context.messages.count
        let totalAttempts = Self.repairTempOffsets.count
        let deadline = Date().addingTimeInterval(Self.repairWallClockBudget)

        var currentText = text
        for attempt in 1...totalAttempts {
            let aroCode = extractAroBlocks(currentText).joined(separator: "\n\n")
            // Empty code can vacuously "pass" aro check — guard against
            // claiming success when the model produced nothing.
            guard !aroCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                emitStatus("repair loop saw no ARO code to validate — returning prior text")
                break
            }
            let (ok, error) = runAroCheck(aroCode)

            if ok {
                emitStatus("aro check passed (after \(attempt - 1) repair\(attempt == 2 ? "" : "s"))")
                if attempt > 1 { repairedAfter = attempt - 1 }
                break
            }

            emitStatus("aro check failed (attempt \(attempt)/\(totalAttempts)): \(error.prefix(160))")
            // Show the model's actual proposed code so the user can see
            // what's being retried — previously this was silent and the
            // user had no insight into why repair was failing.
            if !aroCode.isEmpty {
                emitStatus("proposed fix:\n\(previewCode(aroCode))")
            }

            if Date() >= deadline {
                emitStatus(
                    "repair budget of \(Int(Self.repairWallClockBudget))s exceeded — returning last output"
                )
                break
            }

            if attempt == totalAttempts {
                emitStatus("giving up after \(totalAttempts) repair attempts — returning last output")
                break
            }

            let repairPrompt = """
            The user's original request was:

            \(originalUserRequest)

            `aro check` found errors in the ARO code you produced:

            ```
            \(error)
            ```

            Fix the syntax errors WITHOUT changing what the code does.
            Every action the user asked for must remain in the program —
            do not delete a Compute, Extract, Log, Emit or Return just to
            make `aro check` pass. If "add two numbers" was the request,
            the addition step must still be there. If the existing approach
            cannot be made syntactically valid while doing what the user
            asked, rewrite using a different action that achieves the same
            behaviour — but do not silently drop the behaviour itself.

            Output the corrected code as a complete ARO feature set wrapped
            in `(name: activity) { ... }` inside ```aro fences. Do not write
            tool-call syntax inside the code block.
            """

            context.messages.append(AskMessage(role: "user", content: repairPrompt))
            try contextStore.save(context)

            // Vary temperature across attempts. Same temperature reproduces
            // the same wrong output, which is what the original loop did.
            let temp = min(1.5, config.temperature + Self.repairTempOffsets[attempt - 1])
            await tally.recordRepair("aro-check")

            let unsized = LMChatRequest(
                model: config.model,
                messages: await requestMessages(from: context.messages),
                tools: tools.isEmpty ? nil : tools,
                temperature: temp,
                stream: false,
                topP: SamplingDefaults.aroCoding.topP,
                topK: SamplingDefaults.aroCoding.topK
            )
            guard let request = await sized(unsized) else {
                emitStatus("context window is full — returning the last output unrepaired")
                break
            }
            let reply = try await measuredChat(backend, request, kind: "repair")
            let repairStripped = stripThinking(reply.content ?? "").text
            turnRepair?.attempts.append(.init(error: error, reply: repairStripped))
            // Never overwrite currentText with empty content — if the
            // repair model goes into think-stall (`<think></think>` and
            // EOS), we still want to surface the prior best attempt
            // instead of returning an empty string to the user.
            if !repairStripped.isEmpty {
                currentText = repairStripped
            } else {
                emitStatus("repair attempt \(attempt) produced empty content — keeping prior text")
            }

            let encodedToolCalls = try encodeToolCalls(reply.toolCalls)
            context.messages.append(AskMessage(
                role: "assistant",
                content: currentText,
                toolCalls: encodedToolCalls
            ))
            try contextStore.save(context)
        }

        // Every repair that ended in code `aro check` accepts is a
        // preference pair: the answer that failed, the diagnostic, the
        // answer that passed (GitLab #930). A repair that gave up is not —
        // its "fixed" side still fails, and the export would drop it.
        if let attempts = repairedAfter,
           let entry = Self.repairLogEntry(original: original, error: originalError,
                                           fixed: currentText, attempts: attempts) {
            saveRepairLog(entry)
        }

        let repairMessages = Array(context.messages[preRepairCount...])

        // Collapse repair loop: remove intermediate repair turns from context,
        // keep only the final (corrected) assistant message.
        if repairMessages.count > 1, let lastAssistant = repairMessages.last(where: { $0.role == "assistant" }) {
            context.messages.removeSubrange(preRepairCount...)
            context.messages.append(lastAssistant)
            try contextStore.save(context)
        }

        return currentText
    }

    /// The log line for one successful repair, or nil when there is no pair
    /// to record — the two sides are the same answer, or one is empty.
    ///
    /// `original` is the answer the user was given first and `aro check`
    /// rejected; `fixed` is the one that passed. `error` is the diagnostic
    /// that rejected the original, which is what the export classifies by.
    static func repairLogEntry(original: String, error: String,
                               fixed: String, attempts: Int) -> RepairLogEntry? {
        let broken = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let repaired = fixed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !broken.isEmpty, !repaired.isEmpty, broken != repaired else { return nil }
        return RepairLogEntry(
            brokenOutput: original,
            errorPrompt: error,
            fixedOutput: fixed,
            attempts: attempts,
            timestamp: ISO8601DateFormatter().string(from: Date()))
    }

    /// Append one repair to `.context.repairs.jsonl`, the file
    /// `aro ask --export-training` reads (GitLab #800).
    private func saveRepairLog(_ entry: RepairLogEntry) {
        let logURL = config.workingDirectory.appendingPathComponent(RepairLogExport.logFileName)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            let line = String(decoding: try encoder.encode(entry), as: UTF8.self) + "\n"
            if FileManager.default.fileExists(atPath: logURL.path) {
                let handle = try FileHandle(forWritingTo: logURL)
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                handle.closeFile()
            } else {
                try Data(line.utf8).write(to: logURL)
            }
        } catch {
            // A repair log is training data the user may export later; failing
            // to write it must not interrupt the session that produced it.
            FileHandle.standardError.write(Data(
                "[aro ask] Warning: could not append to \(logURL.path): \(error)\n".utf8))
        }
    }

    // MARK: - Fitting a request into the window (GitLab #941)

    /// The request with its output ceiling set, or nil when the window
    /// cannot take even the floor.
    private func sized(_ request: LMChatRequest,
                       requested: Int = AskSession.requestedOutputTokens) async -> LMChatRequest? {
        let ceiling = config.maxOutputTokens.map { min($0, requested) } ?? requested
        guard case .fits(let maxTokens) = await budget.allowance(
            for: request, requested: request.maxTokens.map { min($0, ceiling) } ?? ceiling)
        else { return nil }
        var out = request
        out.maxTokens = maxTokens
        return out
    }

    /// The main request, made to fit: sized as it is, or after shrinking the
    /// conversation, or refused with the numbers.
    private func fitToWindow(_ request: LMChatRequest,
                             context: inout AskContext) async throws -> LMChatRequest {
        if let fitted = await sized(request) { return fitted }

        // Cheap and lossless first: elide old tool results down to their
        // provenance (#868) until the floor fits again.
        let ratio = await budget.charsPerToken
        let overhead = await budget.overheadCharacters
        let target = contextLength - TokenBudget.safetyMargin - 512
        let report = ToolResultCompactor.compactUntilFits(&context.messages, fits: { msgs in
            TokenBudget.tokens(in: msgs, charsPerToken: ratio)
                + Int(Double(overhead) / ratio) < target
        })
        if report.didAnything {
            await tally.record(compacted: report.compacted)
            emitStatus("context window is full — elided \(report.compacted) earlier tool result(s)")
        }
        var retry = request
        retry.messages = await requestMessages(from: context.messages)
        if let fitted = await sized(retry) { return fitted }

        // Then the lossy step: summarise older turns.
        try await compactIfNeeded(&context, force: true)
        retry.messages = await requestMessages(from: context.messages)
        if let fitted = await sized(retry) { return fitted }

        throw AskSessionError.contextFull(
            promptTokens: await budget.promptTokens(forCharacters: TokenBudget.characters(in: retry)),
            window: contextLength)
    }

    // MARK: - Auto context compaction

    /// Rough token estimate: ~4 characters per token, which is conservative
    /// enough to trigger compaction before the backend truncates.
    /// What the conversation costs, from the budget rather than from a
    /// constant (GitLab #870). Kept as a method because several call sites
    /// read it; the arithmetic lives in `TokenBudget`.
    /// What an answer is allowed to cost before the budget trims it.
    ///
    /// Matches the MLX backend's own ceiling, so on a conversation that fits
    /// comfortably nothing changes: the reservation only binds once the
    /// prompt has grown enough to make it bind.
    static let requestedOutputTokens = 16384

    private func estimateTokens(_ messages: [AskMessage]) async -> Int {
        await budget.tokens(in: messages)
    }

    /// When the conversation exceeds 70% of the context window, summarize
    /// older turns into a single message so the model stays sharp.
    /// Keeps: system prompt (index 0), summary, and the most recent turns.
    private func compactIfNeeded(_ context: inout AskContext, force: Bool = false) async throws {
        guard let backend = backend else { return }
        let tokens = await estimateTokens(context.messages)
        let threshold = contextLength * 70 / 100
        guard force || tokens > threshold else { return }

        // Keep the system prompt and the last few messages (recent context).
        // Everything in between gets summarized.
        let keepRecent = min(6, context.messages.count - 1)
        let summarizeEnd = context.messages.count - keepRecent
        guard summarizeEnd > 1 else { return }  // nothing to summarize beyond system prompt

        let toSummarize = Array(context.messages[1..<summarizeEnd])
        let recentMessages = Array(context.messages[summarizeEnd...])

        // Build a one-shot summarization request
        var summaryText = ""
        for msg in toSummarize {
            let content = msg.content ?? "(tool call)"
            let prefix = msg.role == "user" ? "User" :
                         msg.role == "assistant" ? "Assistant" :
                         msg.role == "tool" ? "Tool[\(msg.name ?? "")]" : msg.role
            summaryText += "\(prefix): \(content.prefix(500))\n"
        }

        let summaryRequest = LMChatRequest(
            model: config.model,
            messages: [
                LMChatRequest.Message(role: "system", content:
                    "Summarize the following conversation concisely. Focus on: " +
                    "what the user asked for, what files were read or modified, " +
                    "what code was written, and any decisions made. " +
                    "Keep it under 200 words."),
                LMChatRequest.Message(role: "user", content: summaryText),
            ],
            tools: nil,
            temperature: 0.1,
            stream: false,
            topP: SamplingDefaults.aroCoding.topP,
            topK: SamplingDefaults.aroCoding.topK
        )

        guard let sizedSummary = await sized(summaryRequest, requested: 1024) else { return }
        let summaryReply = try await measuredChat(backend, sizedSummary, kind: "summary")
        let summary = summaryReply.content ?? "(summary unavailable)"

        emitStatus("Context compacted: \(toSummarize.count) messages → summary")

        // Rebuild messages: system + summary + recent
        context.messages = [context.messages[0]]  // system prompt
        context.messages.append(AskMessage(
            role: "assistant",
            content: "[Conversation summary] \(summary)"
        ))
        context.messages.append(contentsOf: recentMessages)

        try contextStore.save(context)
    }

    private func encodeToolCalls(_ calls: [LMToolCall]?) throws -> String? {
        guard let calls = calls, !calls.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try encoder.encode(calls), as: UTF8.self)
    }

    // MARK: - Slash commands

    public func clear() throws -> Bool {
        try contextStore.clear()
    }

    public func toolNames() async -> [String] {
        await registry.list().map { $0.name }
    }

    public func backendInfo() -> (name: String, model: String) {
        (backend?.name ?? "none", config.model)
    }

    public func currentContext() throws -> AskContext? {
        try contextStore.load()
    }

    public func rebuildIndex() async throws -> Int {
        let indexer = ProjectIndexer(root: config.workingDirectory, embedder: embedder)
        let chunks = try await indexer.buildIndex()
        await vectorStore.replaceAll(chunks)
        try await vectorStore.save()
        return chunks.count
    }

    public func search(query: String, k: Int) async throws -> [SearchResult] {
        let vec = try await embedder.embed(query)
        return await vectorStore.search(query: vec, k: k)
    }

    public func mcpServerLabels() async -> [String] {
        var labels: [String] = []
        for bridge in mcpBridges {
            labels.append(await bridge.label)
        }
        return labels
    }

    // MARK: - Deterministic fix command

    /// Deterministic fix: runs aro check, reads source, asks the model to fix,
    /// validates the fix, and writes back. No tool calling — direct orchestration.
    /// Returns a human-readable summary of what was fixed.
    public func fix(path: String) async throws -> String {
        guard let backend = backend else { throw LMBackendError.notStarted }

        let fm = FileManager.default
        let url = URL(fileURLWithPath: path, relativeTo: config.workingDirectory)
        let resolvedPath = url.standardized.path

        // Determine if path is a file or directory
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedPath, isDirectory: &isDir) else {
            return "Error: \(resolvedPath) does not exist"
        }

        let appDir: URL
        var aroFiles: [String: String] = [:]  // relative path → content

        if isDir.boolValue {
            appDir = url.standardized
            // Read all .aro files in the directory
            if let enumerator = fm.enumerator(at: appDir, includingPropertiesForKeys: nil) {
                while let fileURL = enumerator.nextObject() as? URL {
                    if fileURL.pathExtension == "aro" {
                        let rel = fileURL.path.replacingOccurrences(of: appDir.path + "/", with: "")
                        aroFiles[rel] = try String(contentsOf: fileURL, encoding: .utf8)
                    }
                }
            }
        } else {
            appDir = url.standardized.deletingLastPathComponent()
            let rel = url.standardized.lastPathComponent
            aroFiles[rel] = try String(contentsOf: url.standardized, encoding: .utf8)
        }

        guard !aroFiles.isEmpty else {
            return "No .aro files found at \(resolvedPath)"
        }

        // Step 1: Run aro check
        let aroBin = AROBinary.resolve()
        var initial = try Self.runCheck(aroBin: aroBin, path: appDir.path)

        if initial.isClean {
            return "aro check passed — nothing to fix"
        }

        // Step 1b: take the repairs that need no model. Validated exactly
        // like a model's answer — proposed into a sandbox, kept only if the
        // whole application comes back better and still parses.
        var deterministic: [String] = []
        let deletions = Self.removingUnusedVariables(from: aroFiles, report: initial.report)
        if !deletions.isEmpty {
            var candidate = aroFiles
            for (name, code) in deletions { candidate[name] = code }

            if let after = try? Self.checkInSandbox(candidate, sidecarsFrom: appDir, aroBin: aroBin),
               !after.hasErrors, after.warningCount < initial.warningCount {
                for (name, code) in deletions {
                    try code.write(to: appDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
                    aroFiles[name] = code
                }
                deterministic = deletions.keys.sorted()
                emitStatus("Removed \(initial.warningCount - after.warningCount) unused variable(s) in \(deterministic.joined(separator: ", "))")
                initial = after

                if initial.isClean {
                    return "Fixed \(deterministic.joined(separator: ", ")) — aro check clean"
                }
            }
        }

        // Step 1c: unhandled events. The repair is a feature set that does
        // not exist yet, so the model writes only that — five lines instead
        // of the file it would otherwise have to reproduce — and the append
        // is done here. Existing lines are never rewritten, so they cannot
        // be damaged, which is what defeated the whole-file rewrite.
        //
        // One event at a time, each validated on its own: a handler the
        // model gets wrong costs that event, not the ones it got right.
        for event in Self.unhandledEvents(in: initial.report) {
            guard let existing = aroFiles[event.file] else { continue }

            // Believe the application over the report. A handler elsewhere
            // means the warning is wrong, and appending a second one turns a
            // false alarm into real damage.
            if Self.declaresHandler(for: event.event, in: aroFiles) {
                emitStatus("  \(event.event) already has a handler elsewhere — not adding another")
                continue
            }

            let sourceLines = existing.components(separatedBy: "\n")
            let emitIndex = event.line - 1
            let emitStatement = sourceLines.indices.contains(emitIndex)
                ? sourceLines[emitIndex].trimmingCharacters(in: .whitespaces)
                : ""

            let handlerPrompt = """
            This ARO statement emits an event that nothing handles:

            ```aro
            \(emitStatement)
            ```

            Write ONE feature set that handles it. Its business activity must
            be exactly `\(event.event) Handler`, like:

            ```aro
            (Handle \(event.event): \(event.event) Handler) {
                Extract the <value> from the <event: field>.
                Return an <OK: status> for the <handled>.
            }
            ```

            Extract the fields the Emit above actually passes, do something
            sensible with them, and end with a Return. Output ONLY that one
            feature set in a single ```aro block. Do not repeat the Emit and
            do not output any other code.
            """

            let request = LMChatRequest(
                model: config.model,
                messages: [
                    LMChatRequest.Message(role: "system", content: systemPrompt),
                    LMChatRequest.Message(role: "user", content: handlerPrompt),
                ],
                tools: nil,
                temperature: 0.2,
                stream: false,
                topP: SamplingDefaults.aroCoding.topP,
                topK: SamplingDefaults.aroCoding.topK
            )

            guard let fitted = await sized(request),
                  let reply = try? await measuredChat(backend, fitted, kind: "fix:handler"),
                  let handler = extractAroBlocks(reply.content ?? "").first?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !handler.isEmpty
            else { continue }

            var candidate = aroFiles
            candidate[event.file] = existing + "\n\n" + handler + "\n"

            guard let after = try? Self.checkInSandbox(candidate, sidecarsFrom: appDir, aroBin: aroBin),
                  !after.hasErrors, after.warningCount < initial.warningCount
            else {
                emitStatus("  handler for \(event.event) did not check out — left alone")
                continue
            }

            try candidate[event.file]!.write(
                to: appDir.appendingPathComponent(event.file), atomically: true, encoding: .utf8)
            aroFiles[event.file] = candidate[event.file]
            if !deterministic.contains(event.file) { deterministic.append(event.file) }
            emitStatus("Added \(event.event) Handler to \(event.file)")
            initial = after

            if initial.isClean {
                return "Fixed \(deterministic.sorted().joined(separator: ", ")) — aro check clean"
            }
        }

        let error = initial.report
        emitStatus("aro check found \(initial.summary):\n\(String(error.prefix(300)))")

        // Step 2: Build the fix prompt.
        //
        // Only the files `aro check` complained about go in. Sending the whole
        // application meant the model retyped files that were already correct,
        // and every retyped line is a chance to break one: on a real project it
        // rewrote a file to fix two unhandled-event warnings and mangled an
        // untouched line — `<depth>< <max-depth>` came back malformed — turning
        // 4 warnings into 7 errors, five attempts running.
        let focusFiles = initial.filesWithDiagnostics.filter { aroFiles[$0] != nil }
        let sources = focusFiles.isEmpty ? Array(aroFiles.keys) : focusFiles

        func render(_ files: [String], from contents: [String: String]) -> String {
            files.sorted().reduce(into: "") { block, name in
                guard let code = contents[name] else { return }
                block += "## \(name)\n```aro\n\(code)\n```\n\n"
            }
        }

        let maxAttempts = 5
        /// The "before" side of a repair pair — the code as the user has it.
        let originalSource = render(sources, from: aroFiles)
        var currentSource = originalSource
        // The report is what the model is asked to act on; truncating it at
        // 500 characters cut diagnostics in half ("warning: Variable
        // 'link-list' is defi") and hid later ones entirely.
        var lastError = String(error.prefix(4000))

        // The idiom for each diagnostic class in the report, in the prompt
        // rather than in the model's memory — the local model knows ARO's
        // shape but not its repair conventions, and that gap is where it
        // invented fixes.
        let knowledge = AROKnowledgeBase.forCheckReport(initial.report)
        let knowledgeBlock = knowledge.isEmpty ? "" : """

        HOW ARO FIXES THESE (knowledge base):
        \(knowledge.map { "- \($0.answer)" }.joined(separator: "\n"))

        """

        for attempt in 1...maxAttempts {
            emitStatus("Fix attempt \(attempt)/\(maxAttempts)...")

            let fixPrompt = """
            The following ARO code has problems:

            \(currentSource)
            Report from `aro check`:
            ```
            \(lastError)
            ```
            \(knowledgeBlock)

            Fix ALL of them. Output the corrected code for each file using:
            ## filename.aro
            ```aro
            <fixed code>
            ```

            RULES:
            - Copy every line you are not fixing EXACTLY as given, byte for
              byte. Do not reformat, re-indent, or "tidy" anything. Spacing
              inside statements is significant: `the<name>` and `<a>< <b>`
              are correct ARO as written and must be reproduced unchanged.
            - Output a file only if you changed something in it. Omit the rest.
            - To fix "Event 'X' is emitted but no handler exists", ADD a new
              feature set `(Handle X: X Handler) { … }`; do not touch the
              Emit statement.
            - To fix "Variable 'v' is defined but never used", delete the one
              statement that binds it.

            Output ONLY the fixed code. No explanations.
            """

            let request = LMChatRequest(
                model: config.model,
                messages: [
                    LMChatRequest.Message(role: "system", content: systemPrompt),
                    LMChatRequest.Message(role: "user", content: fixPrompt),
                ],
                tools: nil,
                // Rising, not falling. It used to drop 0.25 → 0.05, so a
                // failing attempt was re-rolled at ever lower entropy and came
                // back near-identical — five attempts produced the same broken
                // line five times. Retrying is only worth the tokens if the
                // next sample can differ.
                temperature: min(0.7, 0.2 + Double(attempt - 1) * 0.15),
                stream: false,
                topP: SamplingDefaults.aroCoding.topP,
                topK: SamplingDefaults.aroCoding.topK
            )

            guard let fitted = await sized(request) else {
                throw AskSessionError.contextFull(
                    promptTokens: await budget.promptTokens(
                        forCharacters: TokenBudget.characters(in: request)),
                    window: contextLength)
            }
            let reply = try await measuredChat(backend, fitted, kind: "fix")
            let output = reply.content ?? ""

            // Parse fixed files from output
            let blocks = extractAroBlocks(output)
            guard !blocks.isEmpty else {
                emitStatus("  No ```aro``` blocks in response — retrying")
                continue
            }

            // Parse multi-file output (## filename.aro headers)
            var fixedFiles: [String: String] = [:]
            let filePattern = #"##\s+(\S+\.aro)\s*\n```aro\n([\s\S]*?)```"#
            // Compile-time-constant pattern; nil is unreachable at runtime. If
            // it ever failed, `fixedFiles` stays empty and the fallback below
            // uses the first block as main.aro.
            if let regex = try? NSRegularExpression(pattern: filePattern) {
                let range = NSRange(output.startIndex..., in: output)
                for match in regex.matches(in: output, range: range) {
                    if let nameRange = Range(match.range(at: 1), in: output),
                       let codeRange = Range(match.range(at: 2), in: output) {
                        let name = String(output[nameRange])
                        let code = String(output[codeRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                        fixedFiles[name] = code
                    }
                }
            }

            // Fallback: if no headers, use first block as main.aro
            if fixedFiles.isEmpty {
                fixedFiles["main.aro"] = blocks[0]
            }

            // Step 3: Validate the fix — the model's rewrites laid over the
            // whole application, so nothing it left alone drops out of the
            // count along with its diagnostics.
            var candidate = aroFiles
            for (name, code) in fixedFiles { candidate[name] = code }
            let verify = try Self.checkInSandbox(candidate, sidecarsFrom: appDir, aroBin: aroBin)

            // What counts as fixed depends on what we set out to fix. With
            // errors on the table, clearing them is the win it always was —
            // a leftover warning must not send a good repair round the loop
            // again. Chasing warnings alone, the bar is that one actually
            // went away: otherwise an unchanged rewrite would report success.
            let progressed = initial.hasErrors
                ? !verify.hasErrors
                : !verify.hasErrors && verify.warningCount < initial.warningCount

            if progressed {
                // Step 4: Write fixed files back
                for (name, code) in fixedFiles {
                    let dest = appDir.appendingPathComponent(name)
                    try code.write(to: dest, atomically: true, encoding: .utf8)
                }

                // Save the repair pair for training
                if let entry = Self.repairLogEntry(
                    original: originalSource,
                    error: "aro check \(initial.summary): \(String(error.prefix(4000)))",
                    fixed: output, attempts: attempt) {
                    saveRepairLog(entry)
                }

                let fixed = fixedFiles.keys.sorted().joined(separator: ", ")
                let remaining = verify.isClean
                    ? "aro check clean"
                    : "\(verify.summary) left"
                emitStatus("\(remaining) after \(attempt) attempt(s)")
                return "Fixed \(fixed) in \(attempt) attempt(s) — \(remaining)"
            }

            // Update the report for the next attempt.
            lastError = String(verify.report.prefix(4000))

            // Introducing errors into code that had none is a different
            // mistake from failing to fix a warning, and worth saying so:
            // the model damaged a line it was told to copy. Left implicit,
            // the next attempt reads its own broken output as just more work
            // to do and breaks it again the same way.
            if verify.hasErrors && !initial.hasErrors {
                lastError = """
                Your previous answer INTRODUCED these syntax errors — the \
                original code had none. You changed a line you were asked to \
                copy unchanged. Start again from the ORIGINAL code below and \
                touch only what the warnings name.

                \(lastError)
                """
                // Re-anchor on the originals rather than compounding the
                // damage: a broken candidate is not a better starting point
                // than the file that at least parsed.
                currentSource = render(sources, from: aroFiles)
            } else {
                // Otherwise carry the model's work forward, over the originals
                // so nothing it left alone disappears from view.
                var nextSource = aroFiles
                for (name, code) in fixedFiles { nextSource[name] = code }
                currentSource = render(Array(nextSource.keys), from: nextSource)
            }

            emitStatus("  Still has \(verify.summary): \(String(verify.report.prefix(100)))")
        }

        return "Could not fix after \(maxAttempts) attempts. Last report:\n\(lastError)"
    }

    /// What one `aro check` run found.
    ///
    /// The exit code alone is not enough to answer "is there anything to
    /// fix?". `aro check` exits 0 when it printed only warnings, so gating
    /// on it made `/fix` announce "aro check passed" over a report the user
    /// could plainly see was not clean — `aro check .` listed four warnings
    /// and `/fix .` in the same directory called it done.
    struct CheckOutcome {
        /// Combined stdout+stderr, trimmed. Diagnostics go to stdout, but
        /// reading only one stream would drop whichever carried the failure.
        let report: String
        let hasErrors: Bool
        let warningCount: Int
        /// Files `aro check` actually had something to say about, in report
        /// order. Used to put only those in front of the model: retyping a
        /// clean file is pure transcription risk with nothing to gain.
        let filesWithDiagnostics: [String]

        var isClean: Bool { !hasErrors && warningCount == 0 }

        /// "2 errors, 4 warnings" — for messages that used to say "errors"
        /// whether or not any error was involved.
        var summary: String {
            var parts: [String] = []
            if hasErrors { parts.append("error(s)") }
            if warningCount > 0 { parts.append("\(warningCount) warning(s)") }
            return parts.isEmpty ? "no issues" : parts.joined(separator: ", ")
        }

        /// Classify a finished `aro check` run.
        ///
        /// Errors come from the exit code, which is authoritative. Warnings
        /// are counted from the diagnostic lines rather than the summary
        /// banner, so the count does not depend on how that banner is
        /// worded — and `hint:` continuation lines, which carry no
        /// `: warning:` marker, are not miscounted as extra warnings.
        static func classify(exitCode: Int32, stdout: String, stderr: String) -> CheckOutcome {
            let report = (stdout + "\n" + stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let lines = report.split(separator: "\n", omittingEmptySubsequences: false)

            let warnings = lines.filter { $0.contains(": warning:") }.count

            // `aro check` heads each file's diagnostics with an unindented
            // "name.aro:" line; the per-file tally below it ("Found 2
            // warning(s) in x.aro") is indented, so it is not mistaken for
            // a header.
            var files: [String] = []
            for line in lines {
                guard !line.hasPrefix(" "), line.hasSuffix(":") else { continue }
                let name = String(line.dropLast())
                guard name.hasSuffix(".aro"), !files.contains(name) else { continue }
                files.append(name)
            }

            return CheckOutcome(
                report: report,
                hasErrors: exitCode != 0,
                warningCount: warnings,
                filesWithDiagnostics: files
            )
        }
    }

    /// Check a proposed set of files as a complete application.
    ///
    /// The whole map is written, not just what changed: a file left out of
    /// the sandbox takes its diagnostics with it, which once let a rewrite
    /// that fixed nothing score "4 warnings → 2" and bank the result.
    /// Sidecars (`openapi.yaml`, `.store`) are copied so routes and
    /// repositories still resolve.
    static func checkInSandbox(
        _ files: [String: String],
        sidecarsFrom appDir: URL,
        aroBin: String
    ) throws -> CheckOutcome {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        // Best-effort cleanup of the validation sandbox; harmless if it
        // lingers under the system temp directory.
        defer { try? fm.removeItem(at: tmpDir) }

        for (name, code) in files {
            let dest = tmpDir.appendingPathComponent(name)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try code.write(to: dest, atomically: true, encoding: .utf8)
        }

        if let enumerator = fm.enumerator(at: appDir, includingPropertiesForKeys: nil) {
            while let fileURL = enumerator.nextObject() as? URL {
                guard fileURL.pathExtension != "aro", !fileURL.hasDirectoryPath else { continue }
                let rel = fileURL.path.replacingOccurrences(of: appDir.path + "/", with: "")
                let dest = tmpDir.appendingPathComponent(rel)
                // Best-effort copy of sidecars into the validation sandbox. A
                // failed copy only makes `aro check` slightly less complete for
                // that one file; it never corrupts anything, so we skip it
                // silently rather than abort validating the fix.
                try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: fileURL, to: dest)
            }
        }

        return try runCheck(aroBin: aroBin, path: tmpDir.path)
    }

    /// Whether any file already declares a handler for `event`.
    ///
    /// A second opinion before appending one. `aro check` used to analyse a
    /// file at a time, so a handler in a sibling file was invisible to it and
    /// every cross-file event was reported unhandled — on the Crawler, three
    /// of them, whose handlers sat in `links.aro` and `storage.aro`. Acting
    /// on that appended duplicates and left the real handler no longer alone.
    ///
    /// The checker is fixed, but a repair that only ever ADDS code should not
    /// take "it is missing" on trust when the application it was handed can
    /// answer the question directly.
    static func declaresHandler(for event: String, in files: [String: String]) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: event)
        // Matches the business activity half of `(Some Name: <event> Handler)`.
        let pattern = ":\\s*\(escaped)\\s+Handler\\s*\\)"
        return files.values.contains {
            $0.range(of: pattern, options: .regularExpression) != nil
        }
    }

    /// Events emitted with nothing to handle them, in report order.
    ///
    /// The repair for these is *new* code — a feature set that did not exist
    /// — so it can be appended rather than woven into a rewrite of the file.
    /// That keeps the model's output to the handler itself and leaves every
    /// existing line untouched, which is the part it gets wrong.
    static func unhandledEvents(in report: String) -> [(file: String, line: Int, event: String)] {
        var found: [(file: String, line: Int, event: String)] = []
        var currentFile: String?

        for raw in report.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if !line.hasPrefix(" "), line.hasSuffix(":"), line.dropLast().hasSuffix(".aro") {
                currentFile = String(line.dropLast())
                continue
            }
            guard let file = currentFile,
                  let match = line.range(
                    of: #"^\s*(\d+):\d+: warning: Event '([^']+)' is emitted but no handler exists"#,
                    options: .regularExpression)
            else { continue }

            let head = String(line[match])
            let lineNumber = Int(head.drop(while: { $0 == " " }).prefix(while: \.isNumber)) ?? 0
            guard lineNumber > 0,
                  let quoted = head.range(of: #"'[^']+'"#, options: .regularExpression)
            else { continue }

            let event = String(head[quoted]).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            guard !found.contains(where: { $0.file == file && $0.event == event }) else { continue }
            found.append((file, lineNumber, event))
        }
        return found
    }

    /// Repairs that need no model.
    ///
    /// `aro check` reports an unused variable with the exact line that binds
    /// it, and the fix is to delete that statement. Routing this through the
    /// model meant retyping a whole file to remove one line — and it lost the
    /// trivial case: a five-line file with one unused variable, five attempts,
    /// no fix, on the same run that failed to fix anything on a real project.
    /// A deletion the checker has already located is not a language task.
    ///
    /// Only lines that actually mention the variable are touched, so a
    /// mis-parsed report deletes nothing. The caller still validates the
    /// result with `aro check` before it reaches disk — this is a proposal,
    /// not a licence.
    ///
    /// - Returns: the changed files only, keyed the same way as the input.
    static func removingUnusedVariables(
        from files: [String: String],
        report: String
    ) -> [String: String] {
        // "  81:13: warning: Variable 'max-iters' is defined but never used"
        var perFile: [String: [(line: Int, name: String)]] = [:]
        var currentFile: String?

        for raw in report.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if !line.hasPrefix(" "), line.hasSuffix(":"), line.dropLast().hasSuffix(".aro") {
                currentFile = String(line.dropLast())
                continue
            }
            guard let file = currentFile,
                  let range = line.range(of: #"^\s*(\d+):\d+: warning: Variable '([^']+)' is defined but never used"#,
                                         options: .regularExpression)
            else { continue }

            let head = line[range]
            let digits = head.prefix(while: { $0 == " " }).count
            let lineNumber = Int(head.dropFirst(digits).prefix(while: \.isNumber)) ?? 0
            guard lineNumber > 0,
                  let quoted = head.range(of: #"'[^']+'"#, options: .regularExpression)
            else { continue }

            perFile[file, default: []].append(
                (lineNumber, String(head[quoted]).trimmingCharacters(in: CharacterSet(charactersIn: "'")))
            )
        }

        var changed: [String: String] = [:]
        for (file, hits) in perFile {
            guard var lines = files[file]?.components(separatedBy: "\n") else { continue }
            var touched = false
            // Descending, so each deletion cannot shift the next one's index.
            for hit in hits.sorted(by: { $0.line > $1.line }) {
                let index = hit.line - 1
                guard lines.indices.contains(index),
                      lines[index].contains("<\(hit.name)>") else { continue }
                lines.remove(at: index)
                touched = true
            }
            if touched { changed[file] = lines.joined(separator: "\n") }
        }
        return changed
    }

    /// Run `aro check` on a path and classify what it found.
    static func runCheck(aroBin: String, path: String) throws -> CheckOutcome {
        let result = try ProcessRunner.runAndCapture(
            executable: aroBin,
            arguments: ["check", path],
            timeout: 10
        )
        return CheckOutcome.classify(
            exitCode: result.exitCode,
            stdout: result.stdout,
            stderr: result.stderr
        )
    }
}

// MARK: - Message conversion

extension AskMessage {
    func toRequestMessage() -> LMChatRequest.Message {
        var toolCallsValue: [LMToolCall]? = nil
        if let raw = toolCalls, let data = raw.data(using: .utf8) {
            // Persisted tool-call JSON we wrote ourselves; a decode failure
            // (schema drift across an upgrade, truncated history) degrades this
            // message to plain text rather than crashing history rendering.
            toolCallsValue = try? JSONDecoder().decode([LMToolCall].self, from: data)
        }
        return LMChatRequest.Message(
            role: role,
            content: content,
            name: name,
            toolCallId: toolCallId,
            toolCalls: toolCallsValue
        )
    }
}

/// Failures of the session itself, as opposed to a backend's or a tool's.
public enum AskSessionError: Error, CustomStringConvertible {
    /// The prompt leaves no room for an answer, even after compaction
    /// (GitLab #941).
    case contextFull(promptTokens: Int, window: Int)

    public var description: String {
        switch self {
        case .contextFull(let prompt, let window):
            return "The conversation no longer fits the model's \(window)-token context window "
                 + "(about \(prompt) tokens before the answer, even after compaction). "
                 + "Start a new conversation with /clean, or ask with fewer files open."
        }
    }
}
