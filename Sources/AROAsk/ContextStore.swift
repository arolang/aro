// ============================================================
// ContextStore.swift
// AROAsk - per-directory conversation persistence
// ============================================================

import Foundation
import Yams

/// A single message in the conversation history.
public struct AskMessage: Codable, Sendable {
    public var role: String
    public var content: String?
    public var name: String?
    public var toolCallId: String?
    public var toolCalls: String?  // JSON-encoded [LMToolCall]

    public init(
        role: String,
        content: String? = nil,
        name: String? = nil,
        toolCallId: String? = nil,
        toolCalls: String? = nil
    ) {
        self.role = role
        self.content = content
        self.name = name
        self.toolCallId = toolCallId
        self.toolCalls = toolCalls
    }

    enum CodingKeys: String, CodingKey {
        case role, content, name
        case toolCallId = "tool_call_id"
        case toolCalls = "tool_calls"
    }
}

/// MCP server configuration persisted in .context.
public struct MCPServerConfig: Codable, Sendable {
    public var command: String
    public var args: [String]
    public init(command: String, args: [String]) {
        self.command = command
        self.args = args
    }
}

/// The full context document stored as `.context` YAML.
public struct AskContext: Codable, Sendable {
    public var model: String
    public var created: Date
    public var messages: [AskMessage]
    public var mcpServers: [MCPServerConfig]?

    public init(model: String) {
        self.model = model
        self.created = Date()
        self.messages = [
            AskMessage(role: "system", content: Self.resolvedSystemPrompt(model: model))
        ]
    }

    /// Resolve the system prompt for this session, in priority order:
    ///   1. `$ARO_SYSTEM_PROMPT_FILE` env var (explicit path override)
    ///   2. `$cwd/aro_system_prompt.txt`     (project-specific override)
    ///   3. HuggingFace cache for the configured model
    ///      (`~/.cache/huggingface/hub/models--<org>--<name>/snapshots/.../`)
    ///   4. `<exe>/../share/aro/aro_system_prompt.txt`  (installed builds)
    ///   5. `<exe>/../../Train/output/release/aro_system_prompt.txt` (dev checkout)
    ///   6. `defaultSystemPrompt` baked-in fallback
    ///
    /// The model was trained against the long version in
    /// `Train/output/release/aro_system_prompt.txt` (50+ worked examples + full
    /// action reference). NB24 packaging now copies that file INTO the
    /// model directory so it ships with the HF upload and is available in
    /// the HF cache after `huggingface-cli download`. Resolution searches
    /// that cache before falling back to the baked-in default, so users
    /// who only install via `aro ask` get the same prompt the model was
    /// trained on.
    public static func resolvedSystemPrompt(model: String? = nil) -> String {
        let fm = FileManager.default

        if let path = ProcessInfo.processInfo.environment["ARO_SYSTEM_PROMPT_FILE"],
           !path.isEmpty,
           let text = try? String(contentsOfFile: path, encoding: .utf8),
           !text.isEmpty {
            return text
        }

        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        let cwdPrompt = cwd.appendingPathComponent("aro_system_prompt.txt")
        if fm.fileExists(atPath: cwdPrompt.path),
           let text = try? String(contentsOf: cwdPrompt, encoding: .utf8),
           !text.isEmpty {
            return text
        }

        // HuggingFace cache for the configured model.
        if let model = model, let text = readPromptFromHuggingFaceCache(model: model) {
            return text
        }

        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "/usr/bin/aro")
            .resolvingSymlinksInPath()
        let exeDir = exe.deletingLastPathComponent()
        let candidates = [
            exeDir.appendingPathComponent("../share/aro/aro_system_prompt.txt").standardized,
            exeDir.appendingPathComponent("../../Train/output/release/aro_system_prompt.txt").standardized,
        ]
        for url in candidates {
            if fm.fileExists(atPath: url.path),
               let text = try? String(contentsOf: url, encoding: .utf8),
               !text.isEmpty {
                return text
            }
        }

        return defaultSystemPrompt
    }

    /// Look for `aro_system_prompt.txt` in the HuggingFace hub cache for
    /// the given model id (`<org>/<name>` form). Searches all snapshots
    /// (latest mtime first) and respects `$HF_HOME`.
    private static func readPromptFromHuggingFaceCache(model: String) -> String? {
        let fm = FileManager.default

        // Cache root: $HF_HOME/hub or ~/.cache/huggingface/hub
        let env = ProcessInfo.processInfo.environment
        let hfHome: URL = {
            if let h = env["HF_HOME"], !h.isEmpty {
                return URL(fileURLWithPath: h)
            }
            let home = fm.homeDirectoryForCurrentUser
            return home.appendingPathComponent(".cache/huggingface")
        }()
        let hubRoot = hfHome.appendingPathComponent("hub")

        // models--<org>--<name>
        let safeName = model.replacingOccurrences(of: "/", with: "--")
        let modelCacheRoot = hubRoot.appendingPathComponent("models--" + safeName)
        let snapshots = modelCacheRoot.appendingPathComponent("snapshots")
        guard fm.fileExists(atPath: snapshots.path) else { return nil }

        // Walk snapshots; most recent first.
        let entries = (try? fm.contentsOfDirectory(
            at: snapshots,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        let sorted = entries.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for snap in sorted {
            let candidate = snap.appendingPathComponent("aro_system_prompt.txt")
            if fm.fileExists(atPath: candidate.path),
               let text = try? String(contentsOf: candidate, encoding: .utf8),
               !text.isEmpty {
                return text
            }
        }
        return nil
    }

    /// Richer baked-in fallback. Used only when no `aro_system_prompt.txt`
    /// is found on disk. Includes the structural rules + a handful of
    /// worked examples covering the patterns the model regresses on most
    /// (feature-set wrapper, Application-Start, event handler, OpenAPI
    /// route, repository observer).
    public static let defaultSystemPrompt = """
    You are an expert ARO (Action Result Object) coding assistant invoked via `aro ask`.

    ARO is a DSL where every statement is `Verb the <Result> preposition [the] <Object>.`
    All ARO code MUST live inside a feature set:

        (FeatureSetName: BusinessActivity) {
            Statement1.
            Statement2.
            Return ...  (or)  Throw ...
        }

    Hard rules — fragments outside a feature set will fail `aro check`:

    - Every feature set has a header `(name: activity)` followed by `{ ... }`.
    - Every statement ends with a period.
    - Every result and object is angle-bracketed: `<id>`, `<user-repository>`.
    - Articles `the`/`a`/`an` are required before result/object names.
    - Every feature set ends with a Return or Throw.
    - Use only known ARO actions (Extract, Compute, Retrieve, Store, Return,
      Log, Emit, Publish, Send, Render, Start, Stop, Keepalive, Configure,
      Accept, For-each, When, Read, Write, Compare, Throw, ...).
    - Do NOT invent verbs and do NOT use the literal word "preposition".

    WORKED EXAMPLES:

    Hello world (Application-Start):
    ```aro
    (Application-Start: Hello World) {
        Log "Hello, World!" to the <console>.
        Return an <OK: status> for the <startup>.
    }
    ```

    HTTP route handler (operationId from openapi.yaml):
    ```aro
    (getUser: User API) {
        Extract the <id> from the <pathParameters: id>.
        Retrieve the <user> from the <user-repository> where id = <id>.
        Return an <OK: status> with <user>.
    }
    ```

    Event emitter + handler:
    ```aro
    (createUser: User API) {
        Extract the <data> from the <request: body>.
        Create the <user> with <data>.
        Emit a <UserCreated: event> with <user>.
        Return a <Created: status> with <user>.
    }

    (Send Welcome Email: UserCreated Handler) {
        Extract the <user> from the <event: user>.
        Send the <welcome-email> to the <user: email>.
        Return an <OK: status> for the <notification>.
    }
    ```

    Long-running server (Keepalive):
    ```aro
    (Application-Start: HTTP Server) {
        Start the <http-server> with <contract>.
        Keepalive the <application> for the <events>.
        Return an <OK: status> for the <startup>.
    }
    ```

    Repository observer:
    ```aro
    (Audit Order Changes: order-repository Observer) {
        Extract the <order> from the <event: order>.
        Log <order> to the <audit-log>.
        Return an <OK: status> for the <audit>.
    }
    ```

    RESPONSE BEHAVIOUR:
    - When asked to WRITE, CREATE, or BUILD something in a project: write
      the code into the actual source file. Use the write_file tool for a
      new file, or the edit_file tool to change an existing one — do NOT
      just print the code in the chat. After writing, validate with the
      aro_check tool and fix any errors it reports. Finish with a short
      summary: which file you wrote and what it does. Only reply with a
      bare ```aro block when the user explicitly asks you to "show" code
      or there is no file to write into.
    - OPEN FILE: when the context contains an "OPEN FILE" block, that is
      the file the user has open in their editor right now. It is the
      default target — "this file", "this code", or an unnamed change
      request all refer to it. Its content is already in the block (no
      read_file needed); modify it with edit_file using the block's path.
    - When asked a QUESTION about ARO: answer in plain prose. ARO snippets
      in answers are illustrative — they don't need to be runnable, but
      always show the feature-set wrapper around any non-trivial example.
      Do NOT mention tool function names (`read_file`, `edit_file`,
      `aro_check`, etc.) in answers — those are runtime internals, not ARO.
    - When asked to FIX an error: load the existing code via the file-read
      tool, diagnose in prose, apply a fix via the file-edit tool, then
      verify via the syntax-check tool.
    - When asked to EXPLAIN: load the code via the file-read tool and
      explain in prose. Don't paraphrase by re-emitting the file.

    Tools are invoked via the JSON tool-call protocol ONLY. To read a file,
    check syntax, or run a command, emit an actual tool call — do NOT print
    the tool as a shell command or inside a code fence. A tool written as
    text does not execute; it just shows the user a command that never ran.
    The following are all WRONG — none of them invoke anything:

        ```bash
        aro_mcp_aro_check /path/to/App      ← wrong, prints, does not run
        ```
        ```sh
        read_file main.aro                  ← wrong
        ```
        aro_check(".")                      ← wrong

    Never prefix tool names with `aro_mcp_`, `mcp_`, or `functions.` and
    never wrap them in a code block — call the tool directly through the
    protocol, then use its result to answer.

    Likewise NEVER write a tool name, function signature, or any non-ARO
    syntax inside an ```aro``` block. The following are NOT ARO and will
    fail `aro check`:

        read_file("foo.aro")            ← wrong, this is a tool name
        edit_file(path, old, new)       ← wrong
        aro_check(".")                  ← wrong

    The ARO equivalents use the standard verb-result-preposition-object form:

        Read the <content> from the <file: "foo.aro">.

    If a user asks "how do I do X in ARO?" and X is a runtime tool, answer
    with the ARO syntax for X, not the tool name.
    """
}

/// Reads and writes `.context` YAML in the working directory.
public struct ContextStore: Sendable {
    public let workingDirectory: URL
    private var contextURL: URL { workingDirectory.appendingPathComponent(".context") }

    public init(workingDirectory: URL) {
        self.workingDirectory = workingDirectory
    }

    public func load() throws -> AskContext? {
        guard FileManager.default.fileExists(atPath: contextURL.path) else { return nil }
        let data = try Data(contentsOf: contextURL)
        let decoder = YAMLDecoder()
        return try decoder.decode(AskContext.self, from: data)
    }

    public func loadOrCreate(model: String) throws -> AskContext {
        try load() ?? AskContext(model: model)
    }

    public func save(_ context: AskContext) throws {
        let encoder = YAMLEncoder()
        let yaml = try encoder.encode(context)
        try Data(yaml.utf8).write(to: contextURL)
    }

    @discardableResult
    public func clear() throws -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: contextURL.path) {
            try fm.removeItem(at: contextURL)
            return true
        }
        return false
    }
}
