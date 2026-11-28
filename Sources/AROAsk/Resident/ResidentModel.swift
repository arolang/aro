// ============================================================
// ResidentModel.swift
// AROAsk - keep the model loaded across one-shot invocations (GitLab #936)
// ============================================================
//
// The REPL and SOLARO keep the model loaded, but every one-shot `aro ask "…"`
// loaded ~7 GB of weights, warmed the Metal kernels and prefilled the whole
// prompt again. Scripts, CI one-shots with `--yes` and editor integrations
// paid that on every call.
//
// `aro ask --serve` loads the model once and answers generation requests on a
// Unix socket in the model cache directory. A one-shot `aro ask` that finds
// the socket sends its requests there instead of loading the model; everything
// else — the tools, the approvals, `.context`, MCP — still runs in the
// invocation, in its own working directory. The server owns the backend and so
// its KV prefix cache (GitLab #934): a new one-shot starts with the system
// prompt and tools block already prefilled.
//
// Opt-in: nothing runs unless `aro ask --serve` was started. `--no-resident`
// (or `ARO_ASK_NO_RESIDENT=1`) makes a one-shot load in-process regardless.
// The server exits after an idle timeout, and drops its prompt cache on a
// memory-pressure warning and exits on a critical one.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The wire format: one JSON object per line.
enum ResidentWire {
    struct Request: Codable, Sendable {
        enum Op: String, Codable { case ping, chat, render }
        var op: Op
        var model: String
        var window: Int?
        var stream: Bool?
        var addGenerationPrompt: Bool?
        var messages: [LMChatRequest.Message]?
        var tools: [LMToolDefinition]?
        var temperature: Double?
        var maxTokens: Int?
        var topP: Double?
        var topK: Int?
        var forcedToolCall: String?
        /// Carried across the socket so a seeded one-shot replays on the
        /// server exactly as it would in-process (GitLab #953).
        var seed: UInt64?

        init(op: Op, model: String) {
            self.op = op
            self.model = model
        }

        init(chat request: LMChatRequest, window: Int?, stream: Bool) {
            op = .chat
            model = request.model
            self.window = window
            self.stream = stream
            messages = request.messages
            tools = request.tools
            temperature = request.temperature
            maxTokens = request.maxTokens
            topP = request.topP
            topK = request.topK
            forcedToolCall = request.forcedToolCall
            seed = request.seed
        }

        var chatRequest: LMChatRequest {
            var request = LMChatRequest(model: model, messages: messages ?? [], tools: tools,
                          temperature: temperature, stream: false, maxTokens: maxTokens,
                          topP: topP, topK: topK, forcedToolCall: forcedToolCall)
            request.seed = seed
            return request
        }
    }

    struct Done: Codable, Sendable {
        var message: LMChatResponse.Choice.Message
        var usage: LMUsage?
        var telemetry: LMRoundTelemetry?
    }

    /// One response line: exactly one field is set.
    struct Response: Codable, Sendable {
        var delta: String?
        var done: Done?
        var rendered: String?
        var pong: String?
        var error: String?
    }
}

public enum ResidentModel {

    /// Where the server for `model` listens: beside the model cache.
    public static func socketPath(for model: String,
                                  cacheDirectory: URL = ModelManager.defaultCacheDirectory()) -> String {
        let name = "serve-" + model.replacingOccurrences(of: "/", with: "--") + ".sock"
        let path = cacheDirectory.appendingPathComponent(name).path
        // sun_path holds ~104 bytes; a deep $HF_HOME would not fit.
        if path.utf8.count < 100 { return path }
        return URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aro-ask-\(getuid())-" + name).path
    }

    /// Whether one-shots should look for a server at all.
    static var disabledByEnvironment: Bool {
        ProcessInfo.processInfo.environment["ARO_ASK_NO_RESIDENT"] != nil
    }

    /// A client for the server serving `model`, if one answers.
    public static func connect(model: String) -> ResidentBackend? {
        guard !disabledByEnvironment else { return nil }
        let path = socketPath(for: model)
        guard let fd = UnixSocket.connect(path: path) else { return nil }
        defer { close(fd) }
        // Only a server for this very model will do.
        guard (try? UnixSocket.writeJSON(fd, ResidentWire.Request(op: .ping, model: model))) != nil,
              let line = try? SocketLineReader(fd: fd).readLine(),
              let reply = try? JSONDecoder().decode(ResidentWire.Response.self, from: line),
              reply.pong == model
        else { return nil }
        return ResidentBackend(modelIdentifier: model, socketPath: path)
    }
}

/// An `LMBackend` that generates on a resident server.
public actor ResidentBackend: LMBackend {
    public nonisolated let name: String
    public nonisolated let modelIdentifier: String
    private let socketPath: String
    private var window: Int?
    private var lastUsage: LMUsage?
    private var lastTelemetry: LMRoundTelemetry?

    init(modelIdentifier: String, socketPath: String) {
        self.modelIdentifier = modelIdentifier
        self.socketPath = socketPath
        self.name = "resident"
    }

    public func start() async throws {}
    public func stop() async {}
    public func setContextWindow(_ tokens: Int) async { window = tokens }
    public func usageOfLastChat() async -> LMUsage? { lastUsage }
    public func telemetryOfLastChat() async -> LMRoundTelemetry? { lastTelemetry }

    public func chat(request: LMChatRequest) async throws -> LMChatResponse.Choice.Message {
        try await chat(request: request, onText: nil)
    }

    public func chat(request: LMChatRequest,
                     onText: (@Sendable (String) -> Void)?) async throws -> LMChatResponse.Choice.Message {
        let wire = ResidentWire.Request(chat: request, window: window, stream: onText != nil)
        let path = socketPath
        // Blocking socket IO, off the cooperative pool.
        let done: ResidentWire.Done = try await withCheckedThrowingContinuation { cont in
            Thread.detachNewThread {
                cont.resume(with: Result { try Self.exchange(path: path, wire, onText: onText) })
            }
        }
        lastUsage = done.usage
        lastTelemetry = done.telemetry.map { t in
            var t = t
            t.backend = "resident(\(t.backend))"
            return t
        }
        return done.message
    }

    public func renderedPrompt(for request: LMChatRequest, addGenerationPrompt: Bool) async -> String? {
        var wire = ResidentWire.Request(chat: request, window: window, stream: false)
        wire.op = .render
        wire.addGenerationPrompt = addGenerationPrompt
        // A `let` copy for the thread: capturing the `var` is a Swift 6
        // sendability error on Linux.
        let request = wire
        let path = socketPath
        return await withCheckedContinuation { cont in
            Thread.detachNewThread {
                guard let fd = UnixSocket.connect(path: path) else { return cont.resume(returning: nil) }
                defer { close(fd) }
                let reader = SocketLineReader(fd: fd)
                guard (try? UnixSocket.writeJSON(fd, request)) != nil,
                      let line = try? reader.readLine(),
                      let reply = try? JSONDecoder().decode(ResidentWire.Response.self, from: line)
                else { return cont.resume(returning: nil) }
                cont.resume(returning: reply.rendered)
            }
        }
    }

    private static func exchange(path: String, _ wire: ResidentWire.Request,
                                 onText: (@Sendable (String) -> Void)?) throws -> ResidentWire.Done {
        guard let fd = UnixSocket.connect(path: path) else {
            throw LMBackendError.invalidResponse("the resident model server at \(path) went away")
        }
        defer { close(fd) }
        try UnixSocket.writeJSON(fd, wire)
        let reader = SocketLineReader(fd: fd)
        let decoder = JSONDecoder()
        while let line = try reader.readLine() {
            let reply = try decoder.decode(ResidentWire.Response.self, from: line)
            if let delta = reply.delta { onText?(delta) }
            if let done = reply.done { return done }
            if let error = reply.error { throw LMBackendError.invalidResponse(error) }
        }
        throw LMBackendError.invalidResponse("the resident model server closed the connection")
    }
}

/// `aro ask --serve`: one backend, one client at a time.
public final class ResidentServer: @unchecked Sendable {
    private let backend: any LMBackend
    private let model: String
    private let idleTimeout: TimeInterval
    private let path: String
    #if canImport(Darwin)
    private var pressure: DispatchSourceMemoryPressure?
    #endif
    private var shouldExit = false

    public init(backend: any LMBackend, model: String, idleTimeout: TimeInterval,
                path: String? = nil) {
        self.backend = backend
        self.model = model
        self.idleTimeout = idleTimeout
        self.path = path ?? ResidentModel.socketPath(for: model)
    }

    /// Serve until idle for `idleTimeout` seconds, or until memory pressure
    /// turns critical. Blocks the calling thread.
    public func run(log: @escaping @Sendable (String) -> Void) throws {
        let listener = try UnixSocket.listen(path: path)
        defer { close(listener); unlink(path) }
        watchMemoryPressure(log: log)
        log("serving \(model) on \(path) — idle timeout \(Int(idleTimeout))s")

        var lastActivity = Date()
        while !shouldExit {
            let remaining = idleTimeout - Date().timeIntervalSince(lastActivity)
            if remaining <= 0 {
                log("idle for \(Int(idleTimeout))s — unloading")
                break
            }
            guard let client = try UnixSocket.accept(listener, timeout: min(remaining, 5)) else { continue }
            handle(client, log: log)
            close(client)
            lastActivity = Date()
        }
    }

    private func watchMemoryPressure(log: @escaping @Sendable (String) -> Void) {
        #if canImport(Darwin)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            let backend = self.backend
            Task { await backend.dropCaches() }
            if event.contains(.critical) {
                log("memory pressure is critical — unloading")
                self.shouldExit = true
            } else {
                log("memory pressure — dropped the prompt cache")
            }
        }
        source.resume()
        pressure = source
        #endif
        // Elsewhere there is no memory-pressure source to watch; the idle
        // timeout is the only eviction.
    }

    private func handle(_ fd: Int32, log: (String) -> Void) {
        let reader = SocketLineReader(fd: fd)
        guard let line = try? reader.readLine(),
              let request = try? JSONDecoder().decode(ResidentWire.Request.self, from: line)
        else { return }
        func reply(_ r: ResidentWire.Response) { _ = try? UnixSocket.writeJSON(fd, r) }

        guard request.model == model else {
            reply(.init(error: "this server serves \(model), not \(request.model)"))
            return
        }
        switch request.op {
        case .ping:
            reply(.init(pong: model))
        case .render:
            let rendered = blocking { [backend] in
                await backend.renderedPrompt(
                    for: request.chatRequest, addGenerationPrompt: request.addGenerationPrompt ?? false)
            }
            reply(.init(rendered: rendered))
        case .chat:
            var onText: (@Sendable (String) -> Void)?
            if request.stream ?? false {
                onText = { @Sendable delta in
                    _ = try? UnixSocket.writeJSON(fd, ResidentWire.Response(delta: delta))
                }
            }
            let result: Result<ResidentWire.Done, Error> = blocking { [backend, onText] in
                do {
                    if let window = request.window { await backend.setContextWindow(window) }
                    let message = try await backend.chat(
                        request: request.chatRequest, onText: onText)
                    return .success(ResidentWire.Done(
                        message: message,
                        usage: await backend.usageOfLastChat(),
                        telemetry: await backend.telemetryOfLastChat()))
                } catch {
                    return .failure(error)
                }
            }
            switch result {
            case .success(let done): reply(.init(done: done))
            case .failure(let error):
                log("request failed: \(error)")
                reply(.init(error: "\(error)"))
            }
        }
    }

    /// Run async work from this (non-cooperative) thread and wait for it.
    private func blocking<T: Sendable>(_ work: @escaping @Sendable () async -> T) -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        Task {
            box.value = await work()
            done.signal()
        }
        done.wait()
        return box.value!
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}
