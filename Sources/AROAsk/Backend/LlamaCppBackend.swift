// ============================================================
// LlamaCppBackend.swift
// AROAsk - spawns llama-server and speaks its OpenAI-compatible API
// ============================================================

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public actor LlamaCppBackend: LMBackend {
    public nonisolated let name: String = "llama.cpp"
    public nonisolated let modelIdentifier: String
    private let modelPath: URL
    private let runnerBinary: String
    private let port: Int
    private let draft: DraftModelConfig?
    private var process: Process?
    private var client: OpenAIClient?

    public init(
        modelIdentifier: String,
        modelPath: URL,
        runnerBinary: String? = nil,
        port: Int? = nil,
        draft: DraftModelConfig? = nil
    ) throws {
        guard ModelFileKind.isGGUF(modelPath) else {
            throw LMBackendError.invalidResponse(
                "llama-server loads a .gguf file, not \(modelPath.lastPathComponent). "
                + "Use the model's GGUF build (ARO_ASK_FORMAT=gguf) or the MLX backend.")
        }
        self.modelIdentifier = modelIdentifier
        self.modelPath = modelPath
        self.draft = draft
        if let r = runnerBinary {
            self.runnerBinary = r
        } else if let found = ProcessRunner.which("llama-server") {
            self.runnerBinary = found
        } else {
            throw LMBackendError.runnerNotFound("llama-server")
        }
        self.port = port ?? ProcessRunner.randomPort()
    }

    public func start() async throws {
        if process != nil { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: runnerBinary)
        p.arguments = Self.arguments(model: modelPath, port: port, draft: draft)
        if ProcessInfo.processInfo.environment["ARO_ASK_VERBOSE"] == nil {
            p.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
            p.standardError = FileHandle(forWritingAtPath: "/dev/null")
        }
        try p.run()
        self.process = p
        let endpoint = URL(string: "http://127.0.0.1:\(port)")!
        self.client = OpenAIClient(endpoint: endpoint)
        try await waitForReady()
    }

    /// The llama-server command line (GitLab #940).
    ///
    /// `-ngl 99` offloads every layer to the GPU when there is one and is
    /// harmless when there is not; `--cache-reuse 256` lets a request reuse
    /// the cached prefix it shares with the previous one, which for `aro ask`
    /// is the ~5k-token system prompt and tool schemas sent on every turn.
    /// Flash attention is left to llama.cpp's own default (`auto` in current
    /// builds): the flag changed from a switch to `on|off|auto`, and either
    /// spelling breaks the other generation of llama-server.
    /// A draft model (GitLab #939, opt-in) adds `--model-draft` and offloads
    /// it too. The draft length is llama.cpp's own: the flag that sets it was
    /// `--draft-max` and is now `--spec-draft-n-max`, and current builds
    /// refuse the old spelling, so `ARO_ASK_NUM_DRAFT` applies to MLX only.
    static func arguments(model: URL, port: Int, draft: DraftModelConfig?) -> [String] {
        var args = [
            "--model", model.path,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--ctx-size", "8192",
            "--jinja",
            "-ngl", "99",
            "--cache-reuse", "256",
        ]
        if let draft {
            args += ["--model-draft", draft.path.path, "-ngld", "99"]
        }
        return args
    }

    private func waitForReady() async throws {
        let url = URL(string: "http://127.0.0.1:\(port)/health")!
        for _ in 0..<60 {
            var req = URLRequest(url: url)
            req.timeoutInterval = 1
            if let (_, response) = try? await URLSession.shared.data(for: req),
               let http = response as? HTTPURLResponse,
               http.statusCode == 200 {
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        throw LMBackendError.invalidResponse("llama-server did not become ready within 30s")
    }

    public func stop() async {
        process?.terminate()
        process = nil
        client = nil
    }

    private var lastUsage: LMUsage?

    public func chat(request: LMChatRequest) async throws -> LMChatResponse.Choice.Message {
        guard let client = client else { throw LMBackendError.notStarted }
        let (message, usage) = try await client.chatWithUsage(request)
        lastUsage = usage
        return message
    }

    public func usageOfLastChat() async -> LMUsage? { lastUsage }
}
