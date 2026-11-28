// ============================================================
// ContextStore.swift
// AROAsk - per-directory conversation persistence
// ============================================================

import Foundation
import Crypto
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

    /// The system prompt for a session, in priority order (GitLab #920):
    ///
    ///   1. `$ARO_SYSTEM_PROMPT_FILE` — an explicit override;
    ///   2. `$cwd/aro_system_prompt.txt` — a project's own override;
    ///   3. the prompt bundled with the model, in the directory
    ///      `ModelManager` downloaded it to, when the model's
    ///      `model_manifest.json` vouches for it;
    ///   4. the same, in a HuggingFace hub snapshot of the model;
    ///   5. `TrainedSystemPrompt.text` — the training prompt, generated into
    ///      the sources from `Train/lib/config.py`.
    ///
    /// There is one prompt. The model is trained on
    /// `config.build_system_prompt()`; a release bundles that string with the
    /// weights and records its hash in the manifest; and the CLI compiles in
    /// the same string for when no verified bundle is present. A bundled file
    /// whose hash the manifest does not confirm is not used: it is a prompt
    /// of unknown provenance, which is how a pre-#808 prompt reached users
    /// alongside weights trained on a different one.
    public static func resolvedSystemPrompt(model: String? = nil) -> String {
        resolveSystemPrompt(model: model).text
    }

    /// The prompt and where it came from, for `--verbose` and `--json`.
    public static func resolveSystemPrompt(model: String? = nil,
                                           cacheDirectory: URL = ModelManager.defaultCacheDirectory(),
                                           workingDirectory: URL? = nil)
        -> (text: String, source: String) {
        let fm = FileManager.default

        if let path = ProcessInfo.processInfo.environment["ARO_SYSTEM_PROMPT_FILE"],
           !path.isEmpty,
           let text = try? String(contentsOfFile: path, encoding: .utf8),
           !text.isEmpty {
            return (text, "ARO_SYSTEM_PROMPT_FILE=\(path)")
        }

        let cwd = workingDirectory ?? URL(fileURLWithPath: fm.currentDirectoryPath)
        let cwdPrompt = cwd.appendingPathComponent(promptFileName)
        if fm.fileExists(atPath: cwdPrompt.path),
           let text = try? String(contentsOf: cwdPrompt, encoding: .utf8),
           !text.isEmpty {
            return (text, cwdPrompt.path)
        }

        if let model {
            let dir = ModelManager.modelDirectory(for: model, in: cacheDirectory)
            if let text = verifiedBundledPrompt(in: dir) {
                return (text, dir.appendingPathComponent(promptFileName).path)
            }
            for snapshot in huggingFaceSnapshots(model: model) {
                if let text = verifiedBundledPrompt(in: snapshot) {
                    return (text, snapshot.appendingPathComponent(promptFileName).path)
                }
            }
        }

        return (TrainedSystemPrompt.text, "built-in (\(TrainedSystemPrompt.hash))")
    }

    static let promptFileName = "aro_system_prompt.txt"
    static let manifestFileName = "model_manifest.json"

    /// A model directory's bundled prompt, if its manifest confirms it.
    ///
    /// `system_prompt_hash` is the first 16 hex digits of the prompt's
    /// SHA-256, written by the release notebook from the very string the
    /// model was trained on (`release_metadata.system_prompt_hash`).
    static func verifiedBundledPrompt(in dir: URL) -> String? {
        let promptURL = dir.appendingPathComponent(promptFileName)
        let manifestURL = dir.appendingPathComponent(manifestFileName)
        // Either file absent or unreadable means there is no verified bundle;
        // the built-in prompt is the right answer then, not an error.
        guard let data = try? Data(contentsOf: promptURL), !data.isEmpty,
              let text = String(data: data, encoding: .utf8),
              let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              let expected = manifest["system_prompt_hash"] as? String
        else { return nil }
        return promptHash(text) == expected ? text : nil
    }

    /// `release_metadata.system_prompt_hash`, in Swift.
    public static func promptHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// HuggingFace hub snapshots of a model, most recent first, for users who
    /// fetched it with `huggingface-cli download` instead of `aro ask`.
    private static func huggingFaceSnapshots(model: String) -> [URL] {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let hfHome: URL = {
            if let h = env["HF_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
            return fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface")
        }()
        let snapshots = hfHome.appendingPathComponent("hub")
            .appendingPathComponent("models--" + model.replacingOccurrences(of: "/", with: "--"))
            .appendingPathComponent("snapshots")
        // No snapshot directory (the common case) is simply no candidates.
        let entries = (try? fm.contentsOfDirectory(
            at: snapshots, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func modified(_ url: URL) -> Date {
            // An unreadable date sorts last; it only affects which of several
            // snapshots is tried first.
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
        }
        return entries.sorted { modified($0) > modified($1) }
    }

    /// The prompt compiled into the CLI. Kept under its old name for
    /// embedders; it is the training prompt, not a separate fallback.
    public static var defaultSystemPrompt: String { TrainedSystemPrompt.text }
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
