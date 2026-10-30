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
    private var process: Process?
    private var client: OpenAIClient?
    /// `--ctx-size`, from the model manifest (GitLab #941).
    private var contextWindow = 8192

    public func setContextWindow(_ tokens: Int) async {
        if tokens > 0 { contextWindow = tokens }
    }

    public init(
        modelIdentifier: String,
        modelPath: URL,
        runnerBinary: String? = nil,
        port: Int? = nil
    ) throws {
        self.modelIdentifier = modelIdentifier
        self.modelPath = modelPath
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
        p.arguments = [
            "--model", modelPath.path,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--ctx-size", String(contextWindow),
            // Reuse the KV cache across requests that share a prefix
            // (GitLab #934): every tool round re-sends the whole history.
            "--cache-reuse", "256",
            "--jinja",
        ]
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
        let started = Date()
        let (message, usage, timings) = try await client.chatWithTimings(request)
        lastUsage = usage
        lastTelemetry = .fromServer(
            backend: name, model: modelIdentifier,
            revision: modelRevision(in: modelPath.deletingLastPathComponent()),
            usage: usage, timings: timings, totalSeconds: Date().timeIntervalSince(started))
        return message
    }

    private var lastTelemetry: LMRoundTelemetry?

    public func usageOfLastChat() async -> LMUsage? { lastUsage }
    public func telemetryOfLastChat() async -> LMRoundTelemetry? { lastTelemetry }
}
