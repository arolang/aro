// ============================================================
// AskCommand.swift
// AROAsk - `aro ask` ArgumentParser entry point
// ============================================================

import ArgumentParser
import Foundation
import LineNoise

public struct AskCommand: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "ask",
        abstract: "ARO coding assistant powered by a local language model",
        discussion: """
            `aro ask` is an interactive coding assistant that can read, write,
            and test ARO code in your project using a local language model
            (default: ARO-Lang/aro-coder-6bit).

            It can generate ARO code, answer questions about the language,
            fix errors, create plugins, generate OpenAPI contracts, and
            write documentation — all with tool calling and context awareness.

            EXAMPLES:
              aro ask "write a feature set that greets a user"
              aro ask "what actions are available in ARO?"
              aro ask /fix ./MyApp/main.aro
              aro ask /plugin my-analytics
              aro ask /docs ./MyApp
              aro ask                                            # interactive REPL

            CONTRIBUTING REPAIRS (opt-in):
              aro ask --export-training path/to/Train/data/corpus/seeds/ask_feedback

            When `aro ask` has to fix its own answer, the broken version, the
            diagnostic and the fix are appended to .context.repairs.jsonl here.
            That is a preference pair with its reason attached, and the export
            is how one reaches the training pipeline: it re-validates the pair
            against this build, strips paths and usernames, and labels it with
            the diagnostic it repaired. Nothing leaves this directory unless
            you run it.

            BACKEND SELECTION (automatic):
              1. $ARO_ASK_ENDPOINT  (OpenAI-compatible URL)
              2. native MLX         (Apple Silicon, in-process, safetensors)
              3. llama-server       (GGUF via llama.cpp; Linux, or ARO_ASK_FORMAT=gguf;
                                     downloaded on first use if not on PATH)
              4. mlx_lm.server      (macOS, Python mlx-lm)
            The weights follow the backend: MLX safetensors from the model's
            repo, or its GGUF build (ARO-Lang/aro-coder-gguf) for llama-server.

            SPECULATIVE DECODING (opt-in):
              aro ask --draft-model ~/models/aro-draft-4bit "…"
            A small model with the same tokenizer proposes tokens and the
            main model verifies them; the answer is unchanged, only faster.
            An MLX directory for the native backend, a .gguf for llama-server.

            The conversation is persisted to .context (YAML) in the current
            working directory. Use /clean to start fresh.
            """
    )

    public init() {}

    @Argument(parsing: .remaining, help: "Prompt or slash command. Omit to enter the REPL.")
    public var prompt: [String] = []

    @Option(name: .long, help: "Model identifier (default: ARO-Lang/aro-coder-6bit)")
    public var model: String = "ARO-Lang/aro-coder-6bit"

    @Flag(name: .long, help: "Approve all tool calls without prompting")
    public var yes: Bool = false

    @Flag(name: .long, help: "Do not connect to any MCP servers")
    public var noMcp: Bool = false

    @Flag(name: .long, help: "Read-only: the model is not given the tools that write files or run commands, so it explains the change instead of making it.")
    public var readOnly: Bool = false

    @Flag(name: .long, help: "After the answer, print what the run cost — rounds, prompt and cached tokens, prefill, time to first token, decode tok/s — and what the harness had to correct.")
    public var stats: Bool = false

    @Flag(name: .long, help: "One-shot, for machines: print the turn as one JSON object — reply, first answer, messages, tool calls, self-repair attempts, rendered trajectory, per-round telemetry — instead of text. Implies --no-stream; status lines go into the object.")
    public var json: Bool = false

    @Flag(name: .long, help: "Keep the model loaded and answer one-shot `aro ask` invocations from it over a local socket, until idle for --idle-timeout seconds.")
    public var serve: Bool = false

    @Option(name: .long, help: "With --serve: seconds without a request before the server unloads the model and exits (default 900).")
    public var idleTimeout: Double = 900

    @Flag(name: .long, help: "Load the model in this process even when an `aro ask --serve` for it is running.")
    public var noResident: Bool = false

    @Flag(name: .long, help: "With --json: read one request per line from stdin — {\"prompt\": …, \"cwd\": …, \"fresh\": true, \"id\": …} — and print one record per line, loading the model once.")
    public var batch: Bool = false

    @Flag(name: .long, help: "Do not stream the answer as it is generated; print it when it is finished.")
    public var noStream: Bool = false

    @Option(name: .long, help: "Append one JSON line per generation (tokens, prefill, TTFT, decode tok/s, backend, model revision) to this file. $ARO_ASK_TELEMETRY_LOG does the same.")
    public var telemetryLog: String?

    @Option(name: .long, help: "Sampling temperature (default 0.2)")
    public var temperature: Double = 0.2

    @Option(name: .long, help: "Cap every generation of the turn at this many tokens (default: what the context budget allows, up to 16384). For scripts that need a bounded run; an answer may be cut short.")
    public var maxTokens: Int?

    @Option(name: .long, help: "At most this many tool-call rounds per turn (default 25).")
    public var maxRounds: Int?
    @Option(name: .long, help: "Sample from this seed instead of the clock, so the same prompt, model and settings sample the same tokens. Every request carries it. 0-4294967294; $ARO_ASK_SEED does the same, and the flag wins.")
    public var seed: UInt64?

    @Flag(name: [.short, .long], help: "Print backend chatter (model loading, runner stdout/stderr) and the raw model output including <think> blocks. Sets ARO_ASK_VERBOSE.")
    public var verbose: Bool = false

    @Flag(name: .long, help: "Disable Qwen3 thinking mode for this turn (prepends /no_think). Useful when a simple prompt exhausts the token budget thinking.")
    public var noThink: Bool = false

    @Option(name: .long, help: "File to focus on: its current content is injected into every request so the model treats it as \"the open file\". In the REPL, change it with /file <path>.")
    public var file: String?

    @Option(name: .long, help: "Opt-in speculative decoding: a small draft model sharing the main model's tokenizer (an MLX directory, or a .gguf for llama-server). Same answers, faster decoding. Sets ARO_ASK_DRAFT_MODEL.")
    public var draftModel: String?

    @Option(name: .long, help: "Export this session's repair log as training seeds into DIR, then exit. Re-validates every repair against this build, strips paths and usernames, and labels each one with the diagnostic it fixed.")
    public var exportTraining: String?

    @Option(name: .long, help: "Where to look for .context.repairs.jsonl when exporting (default: the current directory, plus one level of subdirectories).")
    public var exportFrom: String?

    @Flag(name: .long, help: "Print the first request this prompt would send — messages and tool schemas, as JSON — and exit without loading a model.")
    public var dumpRequest: Bool = false

    public func validate() throws {
        // Refused at parse time, before a model loads: a run asked to be
        // reproducible that silently is not is worse than no run (GitLab #953).
        do {
            _ = try SamplingSeed.resolve(flag: seed, environment: ProcessInfo.processInfo.environment)
        } catch let error as SamplingSeed.InvalidSeed {
            throw ValidationError(error.description)
        }
    }

    /// The seed this invocation samples with — `--seed`, else `$ARO_ASK_SEED`.
    private var effectiveSeed: UInt64? {
        // `try?` is safe here: `validate()` ran the same resolution before
        // `run()` and turned an invalid value into a usage error, so a throw
        // cannot reach this point.
        try? SamplingSeed.resolve(flag: seed, environment: ProcessInfo.processInfo.environment)
    }

    public func run() async throws {
        // Backends read ARO_ASK_VERBOSE from the environment to decide
        // whether to surface model-load and runner output. The flag is
        // just sugar for setting it.
        if verbose { setenv("ARO_ASK_VERBOSE", "1", 1) }
        // The backends read the draft from the environment, like the
        // verbose switch, so every provider sees one setting (GitLab #939).
        if let draftModel { setenv("ARO_ASK_DRAFT_MODEL", draftModel, 1) }

        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

        // Offline, and before anything touches a model: an export reads files
        // and writes files, and loading 6 GB of weights to do it would be
        // absurd (GitLab #800).
        if let destination = exportTraining {
            try runExportTraining(destination: destination, cwd: cwd)
            return
        }

        if dumpRequest {
            try await runDumpRequest(cwd: cwd)
            return
        }

        if serve {
            try await runServe()
            return
        }

        let firstWord = prompt.first ?? ""

        // Slash commands that run offline
        if firstWord.hasPrefix("/") {
            try await runSlashCommand(cwd: cwd)
            return
        }

        // A machine interface is never the REPL, even with no prompt
        // argument: `--json --batch` reads its prompts from stdin.
        if json {
            guard batch || !prompt.isEmpty else {
                FileHandle.standardError.write(Data(
                    "aro ask --json needs a prompt, or --batch to read requests from stdin\n".utf8))
                throw ExitCode.failure
            }
            try await runJSON(cwd: cwd)
            return
        }

        // Interactive REPL
        if prompt.isEmpty {
            try await runREPL(cwd: cwd)
            return
        }

        // One-shot prompt — from a resident model when one is up (GitLab #936).
        var oneShot = sessionConfig(cwd: cwd)
        oneShot.useResidentModel = !noResident
        let session = AskSession(config: oneShot)
        let manager = try ModelManager()
        try await ensureModel(manager: manager)
        try await session.prepare(modelManager: manager)
        defer { Task { await session.shutdown() } }
        let promptText = prompt.joined(separator: " ")
        let answer = try await session.ask(noThink ? "/no_think \(promptText)" : promptText)
        // Already on screen when it streamed (GitLab #935); printed whole when
        // it did not, or when a retry or repair changed it afterwards.
        if !(await session.answerWasStreamed(answer)) { print(answer) }
        if stats {
            // To stderr: the answer is the output, and a pipeline reading it
            // should not have to strip a bill off the end (GitLab #878).
            FileHandle.standardError.write(
                Data("\n\(await session.statisticsSummary())\n".utf8))
        }
    }

    // MARK: - Machine interface (GitLab #946)

    /// One turn as one JSON object on stdout. Nothing else is written to
    /// stdout; a failure is the object's `error` and a non-zero exit.
    private func runJSON(cwd: URL) async throws {
        var config = sessionConfig(cwd: cwd)
        config.quiet = true
        config.streamOutput = false
        config.useResidentModel = !noResident
        let session = AskSession(config: config)
        let events = EventCollector()
        await session.setEventSink { event in
            if case .status(let line) = event { events.append(line) }
        }
        let manager = try ModelManager()
        // No prompt for an update or a download: a machine cannot answer it.
        guard await manager.isInstalled(model) else {
            FileHandle.standardError.write(Data(
                "aro ask --json: model \(model) is not installed; run `aro ask` once to download it\n".utf8))
            throw ExitCode.failure
        }
        try await session.prepare(modelManager: manager)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        if batch {
            try await runBatch(first: session, config: config, encoder: encoder)
            return
        }

        let text = prompt.joined(separator: " ")
        var record = await session.askRecorded(noThink ? "/no_think \(text)" : text)
        record.events = events.lines
        await session.shutdown()
        print(String(decoding: try encoder.encode(record), as: UTF8.self))
        if record.error != nil { throw ExitCode.failure }
    }

    /// One request per stdin line, one record per stdout line, one loaded
    /// model for all of them (GitLab #946). Each request gets a session of
    /// its own in its own `cwd` — tools, `.context` and approvals as a
    /// one-shot would have them — and `fresh: true` starts its conversation
    /// over (it deletes that directory's `.context`). A line that is not a
    /// request is answered with a record carrying only `error`.
    private func runBatch(first: AskSession, config base: AskSessionConfig,
                          encoder: JSONEncoder) async throws {
        struct Line: Decodable {
            var prompt: String
            var cwd: String?
            var fresh: Bool?
            var id: JSONValue?
            /// This line's own sampling seed (GitLab #953); the batch's
            /// `--seed` / `$ARO_ASK_SEED` when absent.
            var seed: JSONValue?
        }
        guard let loaded = await first.currentBackend() else { throw LMBackendError.notStarted }
        defer { Task { await first.shutdown() } }
        while let raw = readLine(strippingNewline: true) {
            guard !raw.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let line = try? JSONDecoder().decode(Line.self, from: Data(raw.utf8)) else {
                print(#"{"error":"not a request: expected {\"prompt\": …}","schema":1}"#)
                // `fflush(nil)` flushes every output stream; naming the libc
                // `stdout` global is a Swift 6 concurrency error on Linux.
                fflush(nil)
                continue
            }
            var config = base
            do {
                if let own = try SamplingSeed.resolve(line: line.seed) { config.seed = own }
            } catch {
                // Refused rather than sampled from the clock: the line asked
                // to be reproducible (GitLab #953).
                print(String(decoding: try encoder.encode(
                    BatchLineError(error: "\(error)", id: line.id)), as: UTF8.self))
                fflush(nil)
                continue
            }
            if let cwd = line.cwd {
                config.workingDirectory = URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL
            }
            let session = AskSession(config: config)
            let events = EventCollector()
            await session.setEventSink { event in
                if case .status(let text) = event { events.append(text) }
            }
            if line.fresh == true { _ = try? await session.clear() }
            try await session.prepareRegistryOnly()
            // The batch's one loaded model, seeded with this line's seed.
            await session.installBackend(
                SamplingSeed.backend(loaded.backend, seededWith: config.seed),
                contextLength: loaded.contextLength)
            var record = await session.askRecorded(noThink ? "/no_think \(line.prompt)" : line.prompt)
            record.events = events.lines
            record.id = BatchLineError.render(id: line.id)
            // Only the tools and MCP bridges are this session's; the model is
            // the batch's.
            await session.shutdownTools()
            print(String(decoding: try encoder.encode(record), as: UTF8.self))
            fflush(nil)
        }
    }

    // MARK: - Resident model (GitLab #936)

    /// `aro ask --serve`: load the model once and answer generation requests
    /// from one-shot invocations until idle.
    private func runServe() async throws {
        let manager = try ModelManager()
        try await ensureModel(manager: manager)
        let entry = try await manager.entry(for: model)
        // The file for this platform's format (GitLab #940).
        let backend = try await BackendFactory.detect(
            modelIdentifier: model, modelPath: await manager.primaryFileURL(for: model))
        await backend.setContextWindow(entry.contextLength ?? 8192)
        try await backend.start()
        let server = ResidentServer(backend: backend, model: model, idleTimeout: idleTimeout)
        // The server blocks on its socket; give it a thread of its own rather
        // than one of the concurrency pool's.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            Thread.detachNewThread {
                cont.resume(with: Result {
                    try server.run { line in
                        FileHandle.standardError.write(Data("[aro ask --serve] \(line)\n".utf8))
                    }
                })
            }
        }
        await backend.stop()
    }

    // MARK: - Request dump (#920, #937)

    /// The exact first request, for comparing the served prompt with the
    /// trained one and for counting the first-turn prefix. Registers the
    /// tools (and the MCP bridges, unless `--no-mcp`) but loads no model.
    private func runDumpRequest(cwd: URL) async throws {
        let session = AskSession(config: sessionConfig(cwd: cwd))
        try await session.prepareRegistryOnly()
        let text = prompt.joined(separator: " ")
        let request = try await session.firstRequest(
            for: noThink ? "/no_think \(text)" : text)
        await session.shutdown()
        let encoder = OpenAIClient.encoder()
        encoder.outputFormatting.insert(.prettyPrinted)
        print(String(decoding: try encoder.encode(request), as: UTF8.self))
    }

    // MARK: - Training export (#800)

    /// Collect `.context.repairs.jsonl` into training seeds.
    ///
    /// Opt-in, and loud about what it took: a repair log is a transcript of
    /// somebody's project, so the command prints what it collected and where
    /// it put it rather than copying quietly.
    private func runExportTraining(destination: String, cwd: URL) throws {
        let searchRoot = exportFrom.map { URL(fileURLWithPath: $0) } ?? cwd
        let logs = RepairLogExport.findLogs(under: searchRoot)

        guard !logs.isEmpty else {
            print("No \(RepairLogExport.logFileName) under \(searchRoot.path).")
            print("A repair log is written when `aro ask` fixes its own answer —")
            print("ask it to write some ARO that does not check the first time.")
            return
        }

        print("Reading \(logs.count) repair log\(logs.count == 1 ? "" : "s"):")
        for log in logs { print("  \(log.path)") }

        var summary = RepairExportSummary()
        let seeds = RepairLogExport.collect(from: logs, summary: &summary)

        guard !seeds.isEmpty else {
            print("\nRead \(summary.read) repair\(summary.read == 1 ? "" : "s"), exported none.")
            printDropCounts(summary)
            return
        }

        let target = try RepairLogExport.write(
            seeds, to: URL(fileURLWithPath: destination))

        print("\nRead \(summary.read), exported \(summary.exported) → \(target.path)")
        printDropCounts(summary)
        print("\nBy diagnostic:")
        for (name, count) in summary.byDiagnostic.sorted(by: { $0.value > $1.value }) {
            print("  \(name.padding(toLength: 24, withPad: " ", startingAt: 0)) \(count)")
        }
        print("""

            Paths, home directories and usernames were stripped. Read the file \
            before committing it — it came from your own sessions, and only you \
            can say whether what is left is shareable.
            """)
    }

    private func printDropCounts(_ summary: RepairExportSummary) {
        if summary.droppedFixStillFails > 0 {
            print("  \(summary.droppedFixStillFails) dropped: the recorded fix does not check clean in this build")
        }
        if summary.droppedBrokenAlreadyPassed > 0 {
            print("  \(summary.droppedBrokenAlreadyPassed) dropped: the 'broken' side checks clean now")
        }
        if summary.droppedEmpty > 0 {
            print("  \(summary.droppedEmpty) dropped: empty, unchanged, or no ARO in the answer")
        }
    }

    // MARK: - Slash dispatch

    private func runSlashCommand(cwd: URL) async throws {
        let cmd = prompt[0]
        let args = Array(prompt.dropFirst())

        switch cmd {
        case "/help":
            TerminalUI.printHelp()

        case "/clean":
            let store = ContextStore(workingDirectory: cwd)
            if try store.clear() {
                print("Deleted .context")
            } else {
                print("No .context to delete")
            }

        case "/show":
            let store = ContextStore(workingDirectory: cwd)
            guard let context = try store.load() else {
                print("No .context in \(cwd.path)")
                return
            }
            print("\(Style.bold)model:\(Style.reset) \(context.model)")
            print("\(Style.bold)messages:\(Style.reset) \(context.messages.count)")
            for (i, m) in context.messages.enumerated() {
                let preview = (m.content ?? "").prefix(200)
                let color = m.role == "assistant" ? Style.cyan : (m.role == "user" ? Style.green : Style.dim)
                print("  \(color)[\(i)] \(m.role):\(Style.reset) \(preview)")
            }

        case "/tools":
            let session = AskSession(config: sessionConfig(cwd: cwd))
            try await session.prepareRegistryOnly()
            let names = await session.toolNames()
            for name in names {
                print("  \(Style.cyan)\(name)\(Style.reset)")
            }
            await session.shutdown()

        case "/model":
            let manager = try ModelManager()
            let entry = try await manager.entry(for: model)
            let file = await manager.primaryFileURL(for: model)
            let installed = await manager.isInstalled(model)
            print("\(Style.bold)model:\(Style.reset)     \(model)")
            print("\(Style.bold)format:\(Style.reset)    \(manager.format.rawValue)")
            print("\(Style.bold)path:\(Style.reset)      \(file.path)")
            print("\(Style.bold)backend:\(Style.reset)   \(entry.backend)")
            print("\(Style.bold)context:\(Style.reset)   \(entry.contextLength ?? 0)")
            print("\(Style.bold)installed:\(Style.reset) \(installed ? Style.green + "yes" : Style.red + "no")\(Style.reset)")

            // Check for updates
            let status = await manager.checkForUpdate(model)
            switch status {
            case .upToDate:
                print("\(Style.bold)status:\(Style.reset)    \(Style.green)up to date\(Style.reset)")
            case .updateAvailable(let local, let remote):
                print("\(Style.bold)status:\(Style.reset)    \(Style.yellow)update available\(Style.reset)")
                print("  local:  \(local.prefix(12))")
                print("  remote: \(remote.prefix(12))")
            case .notInstalled:
                print("\(Style.bold)status:\(Style.reset)    \(Style.red)not installed\(Style.reset)")
            case .checkFailed:
                print("\(Style.bold)status:\(Style.reset)    \(Style.dim)offline (cannot check)\(Style.reset)")
            }

        case "/mcp":
            let session = AskSession(config: sessionConfig(cwd: cwd))
            try await session.prepareRegistryOnly()
            let labels = await session.mcpServerLabels()
            if labels.isEmpty {
                print("No MCP servers bridged")
            } else {
                for l in labels { print("  \(Style.cyan)\(l)\(Style.reset)") }
            }
            await session.shutdown()

        case "/index":
            let session = AskSession(config: sessionConfig(cwd: cwd))
            try await session.prepareRegistryOnly()
            TerminalUI.printStatus("Indexing project...")
            let count = try await session.rebuildIndex()
            print("Indexed \(count) chunks")
            await session.shutdown()

        case "/search":
            let query = args.joined(separator: " ")
            guard !query.isEmpty else {
                print("Usage: aro ask /search <query>")
                return
            }
            let session = AskSession(config: sessionConfig(cwd: cwd))
            try await session.prepareRegistryOnly()
            let results = try await session.search(query: query, k: 5)
            if results.isEmpty {
                print("No results — run \(Style.cyan)aro ask /index\(Style.reset) first")
            } else {
                for r in results {
                    let score = String(format: "%.3f", r.score)
                    print("  \(Style.cyan)\(r.chunk.path)\(Style.reset):\(r.chunk.startLine)-\(r.chunk.endLine)  (\(score))")
                }
            }
            await session.shutdown()

        case "/fix":
            guard !args.isEmpty else {
                print("Usage: aro ask /fix <path>")
                print("  Runs aro check, diagnoses errors, fixes the code, and writes back.")
                return
            }
            let session = AskSession(config: sessionConfig(cwd: cwd))
            let manager = try ModelManager()
            try await ensureModel(manager: manager)
            try await session.prepare(modelManager: manager)
            defer { Task { await session.shutdown() } }
            let path = args.joined(separator: " ")
            let result = try await session.fix(path: path)
            print(result)

        case "/explain":
            guard !args.isEmpty else {
                print("Usage: aro ask /explain <path>")
                return
            }
            let session = AskSession(config: sessionConfig(cwd: cwd))
            let manager = try ModelManager()
            try await ensureModel(manager: manager)
            try await session.prepare(modelManager: manager)
            defer { Task { await session.shutdown() } }
            let path = args.joined(separator: " ")
            let answer = try await session.ask("Use the read_file tool to read \(path), then explain what each feature set does, what events trigger them, and how data flows through the application.")
            print(answer)

        case "/docs":
            guard !args.isEmpty else {
                print("Usage: aro ask /docs <path>")
                return
            }
            let session = AskSession(config: sessionConfig(cwd: cwd))
            let manager = try ModelManager()
            try await ensureModel(manager: manager)
            try await session.prepare(modelManager: manager)
            defer { Task { await session.shutdown() } }
            let path = args.joined(separator: " ")
            let answer = try await session.ask("Read all .aro files in \(path), then use generate_docs to create a comprehensive README.md. Also read the openapi.yaml if present and document the API endpoints.")
            print(answer)

        case "/plugin":
            guard !args.isEmpty else {
                print("Usage: aro ask /plugin <name>")
                return
            }
            let session = AskSession(config: sessionConfig(cwd: cwd))
            let manager = try ModelManager()
            try await ensureModel(manager: manager)
            try await session.prepare(modelManager: manager)
            defer { Task { await session.shutdown() } }
            let name = args[0]
            let desc = args.count > 1 ? args.dropFirst().joined(separator: " ") : ""
            let answer = try await session.ask("Create a new ARO plugin named '\(name)'\(desc.isEmpty ? "" : " that \(desc)"). Use the create_plugin tool with an appropriate language and handle. Then explain how to use the plugin in ARO code.")
            print(answer)

        case "/openapi":
            let session = AskSession(config: sessionConfig(cwd: cwd))
            let manager = try ModelManager()
            try await ensureModel(manager: manager)
            try await session.prepare(modelManager: manager)
            defer { Task { await session.shutdown() } }
            let desc = args.joined(separator: " ")
            let answer: String
            if desc.isEmpty {
                answer = try await session.ask("Look at the .aro files in this directory and generate an openapi.yaml that matches the feature sets. Use write_openapi to create the file.")
            } else {
                answer = try await session.ask("Generate an openapi.yaml for: \(desc). Use write_openapi to create the file.")
            }
            print(answer)

        case "/quit", "/exit":
            return

        default:
            TerminalUI.printError("Unknown command: \(cmd)")
            print("Type \(Style.cyan)/help\(Style.reset) for available commands")
            throw ExitCode.failure
        }
    }

    // MARK: - REPL

    private func runREPL(cwd: URL) async throws {
        let session = AskSession(config: sessionConfig(cwd: cwd))
        let manager = try ModelManager()
        try await ensureModel(manager: manager)
        try await session.prepare(modelManager: manager)
        defer { Task { await session.shutdown() } }

        let isTTY = isatty(STDIN_FILENO) != 0
        let ln: LineNoise? = isTTY ? LineNoise() : nil

        TerminalUI.printBanner()

        let info = await session.backendInfo()
        TerminalUI.printStatus("backend: \(info.name) · model: \(info.model)")
        print("Type \(Style.cyan)/help\(Style.reset) for commands, \(Style.cyan)/quit\(Style.reset) to exit\n")

        while true {
            let line: String?
            if let ln = ln {
                do {
                    // Plain prompt: LineNoise counts every byte of ANSI
                    // escapes as visible width and miscalculates the cursor
                    // column, so the cursor jumps after the first keystroke.
                    let raw = try ln.getLine(prompt: "ask> ")
                    print()
                    if !raw.trimmingCharacters(in: .whitespaces).isEmpty {
                        ln.addHistory(raw)
                    }
                    line = raw
                } catch LinenoiseError.CTRL_C {
                    line = ""
                } catch LinenoiseError.EOF {
                    return
                } catch {
                    return
                }
            } else {
                print("\(Style.green)ask>\(Style.reset) ", terminator: "")
                fflush(nil)
                line = readLine()
            }

            guard let text = line else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            // Handle inline slash commands
            if trimmed == "/quit" || trimmed == "/exit" { return }
            if trimmed == "/help" { TerminalUI.printHelp(); continue }
            if trimmed == "/clean" {
                _ = try await session.clear()
                print("Deleted .context")
                continue
            }
            if trimmed == "/tools" {
                for name in await session.toolNames() {
                    print("  \(Style.cyan)\(name)\(Style.reset)")
                }
                continue
            }
            if trimmed == "/model" {
                let info = await session.backendInfo()
                print("\(Style.bold)backend:\(Style.reset) \(info.name) · \(Style.bold)model:\(Style.reset) \(info.model)")
                continue
            }
            if trimmed == "/mcp" {
                let labels = await session.mcpServerLabels()
                print(labels.isEmpty ? "No MCP servers" : labels.joined(separator: "\n"))
                continue
            }
            if trimmed == "/index" {
                TerminalUI.printStatus("Indexing project...")
                let count = try await session.rebuildIndex()
                print("Indexed \(count) chunks")
                continue
            }
            if trimmed.hasPrefix("/search ") {
                let query = String(trimmed.dropFirst("/search ".count))
                let results = try await session.search(query: query, k: 5)
                if results.isEmpty {
                    print("No results")
                } else {
                    for r in results {
                        let score = String(format: "%.3f", r.score)
                        print("  \(Style.cyan)\(r.chunk.path)\(Style.reset):\(r.chunk.startLine)-\(r.chunk.endLine)  (\(score))")
                    }
                }
                continue
            }
            if trimmed == "/file" {
                if let path = await session.focusFilePath() {
                    print("focus file: \(Style.cyan)\(path)\(Style.reset)  (\(Style.dim)/file off\(Style.reset) to clear)")
                } else {
                    print("No focus file. Set one with \(Style.cyan)/file <path>\(Style.reset)")
                }
                continue
            }
            if trimmed.hasPrefix("/file ") {
                let arg = String(trimmed.dropFirst("/file ".count))
                    .trimmingCharacters(in: .whitespaces)
                if arg == "off" || arg == "none" || arg == "clear" {
                    await session.setFocusFile(nil)
                    print("Focus file cleared")
                } else {
                    let url = URL(fileURLWithPath: arg, relativeTo: cwd).standardizedFileURL
                    if FileManager.default.fileExists(atPath: url.path) {
                        await session.setFocusFile(url)
                        print("Focus file: \(Style.cyan)\(arg)\(Style.reset) — injected into every request")
                    } else {
                        TerminalUI.printError("No such file: \(arg)")
                    }
                }
                continue
            }
            if trimmed == "/show" {
                if let context = try await session.currentContext() {
                    print("\(Style.bold)messages:\(Style.reset) \(context.messages.count)")
                    for (i, m) in context.messages.enumerated() {
                        let color = m.role == "assistant" ? Style.cyan : (m.role == "user" ? Style.green : Style.dim)
                        print("  \(color)[\(i)] \(m.role):\(Style.reset) \((m.content ?? "").prefix(120))")
                    }
                }
                continue
            }
            // Inline /fix, /explain, /docs, /plugin
            if trimmed.hasPrefix("/fix ") {
                let path = String(trimmed.dropFirst("/fix ".count))
                let result = try await session.fix(path: path)
                print(result)
                continue
            }
            if trimmed.hasPrefix("/explain ") {
                let path = String(trimmed.dropFirst("/explain ".count))
                let answer = try await session.ask("Use the read_file tool to read \(path), then explain what each feature set does.")
                print(answer)
                continue
            }
            if trimmed.hasPrefix("/docs ") {
                let path = String(trimmed.dropFirst("/docs ".count))
                let answer = try await session.ask("Read all .aro files in \(path), then use generate_docs to create a README.md.")
                print(answer)
                continue
            }
            if trimmed.hasPrefix("/plugin ") {
                let name = String(trimmed.dropFirst("/plugin ".count))
                let answer = try await session.ask("Create a new ARO plugin named '\(name)' using create_plugin. Pick an appropriate language. Then explain how to use it.")
                print(answer)
                continue
            }
            if trimmed.hasPrefix("/openapi") {
                let desc = trimmed.hasPrefix("/openapi ") ? String(trimmed.dropFirst("/openapi ".count)) : ""
                let answer: String
                if desc.isEmpty {
                    answer = try await session.ask("Look at the .aro files in this directory and generate an openapi.yaml using write_openapi.")
                } else {
                    answer = try await session.ask("Generate an openapi.yaml for: \(desc). Use write_openapi.")
                }
                print(answer)
                continue
            }

            // Regular prompt
            do {
                let answer = try await session.ask(trimmed)
                if !(await session.answerWasStreamed(answer)) { print("\n\(answer)") }
            } catch {
                TerminalUI.printError("\(error)")
            }
        }
    }

    // MARK: - Helpers

    private func sessionConfig(cwd: URL) -> AskSessionConfig {
        var config = AskSessionConfig(
            workingDirectory: cwd,
            model: model,
            autoApproveAll: yes,
            temperature: temperature,
            skipMCP: noMcp,
            readOnly: readOnly,
            focusFile: file.map {
                URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL
            },
            telemetryLog: telemetryLog.map {
                URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL
            },
            // Streamed to a terminal; a pipe gets the final answer only, as
            // before, so a script reading stdout sees one answer.
            streamOutput: isatty(STDOUT_FILENO) != 0 && !noStream && !json,
            seed: effectiveSeed
        )
        // Bounds for a machine driving many turns (GitLab #946); a value
        // below one would make every request unanswerable, so it is ignored.
        if let maxTokens, maxTokens > 0 { config.maxOutputTokens = maxTokens }
        if let maxRounds, maxRounds > 0 { config.maxToolCallRounds = maxRounds }
        return config
    }

    private func ensureModel(manager: ModelManager) async throws {
        let capturedModel = model

        // First check for updates if already installed
        let status = await manager.checkForUpdate(capturedModel)
        switch status {
        case .updateAvailable(let local, let remote):
            TerminalUI.printStatus("Update available for \(capturedModel)")
            TerminalUI.printStatus("  local:  \(local.prefix(12))")
            TerminalUI.printStatus("  remote: \(remote.prefix(12))")
            let msg = "Download update? [y/N] "
            FileHandle.standardError.write(Data(msg.utf8))
            if let line = readLine(), line.lowercased().hasPrefix("y") {
                TerminalUI.printStatus("Updating \(capturedModel) (removing old files)...")
                _ = try await manager.update(
                    capturedModel,
                    progress: { TerminalUI.printDownloadProgress($0) }
                )
            }
        case .notInstalled:
            _ = try await manager.ensureInstalled(
                capturedModel,
                confirm: { sizeGb in
                    let sizeStr = sizeGb > 0 ? "~\(String(format: "%.1f", sizeGb)) GB" : "unknown size"
                    let msg = "\(Style.bold)Model '\(capturedModel)'\(Style.reset) (\(sizeStr)) is not installed.\nDownload from Hugging Face? [y/N] "
                    FileHandle.standardError.write(Data(msg.utf8))
                    guard let line = readLine() else { return false }
                    return line.lowercased().hasPrefix("y")
                },
                progress: { TerminalUI.printDownloadProgress($0) }
            )
        default:
            break
        }
    }
}

/// Status lines collected for `--json`.
final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [String] = []
    func append(_ line: String) { lock.lock(); collected.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return collected }
}

/// The record a `--batch` line gets when it is a request that cannot be run as
/// asked — today, one whose `"seed"` is not a seed (GitLab #953). Like a line
/// that is not a request at all, it carries `error`, plus the line's `id`.
struct BatchLineError: Encodable {
    var schema = 1
    var error: String
    var id: String?

    init(error: String, id: JSONValue?) {
        self.error = error
        self.id = Self.render(id: id)
    }

    /// A request line's `id`, as the record echoes it: a string as itself, an
    /// integral number without a fraction, anything else as canonical JSON.
    static func render(id: JSONValue?) -> String? {
        switch id {
        case .string(let s): return s
        case .number(let n): return n.rounded() == n ? String(Int(n)) : String(n)
        case .some(let other): return CanonicalJSON.render(other)
        case .none: return nil
        }
    }
}
