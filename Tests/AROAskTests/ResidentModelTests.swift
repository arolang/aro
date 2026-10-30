// ============================================================
// ResidentModelTests.swift
// AROAsk — one-shots generating on a resident model server (GitLab #936)
// ============================================================

import Testing
import Foundation
@testable import AROAsk

@Suite("Resident model server (#936)")
struct ResidentModelTests {

    private func socketPath() -> String {
        // Short, so it fits sun_path.
        NSTemporaryDirectory() + "aro-rt-\(UUID().uuidString.prefix(8)).sock"
    }

    /// Run a server for `backend` on its own thread until it idles out.
    private func startServer(_ backend: any LMBackend, model: String, path: String) {
        let server = ResidentServer(backend: backend, model: model, idleTimeout: 3, path: path)
        Thread.detachNewThread {
            try? server.run { _ in }
        }
        // Wait for the socket to appear.
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: path) {
            usleep(20_000)
        }
    }

    /// Wait for the idled-out server to remove its socket.
    private func waitForExit(_ path: String) async {
        for _ in 0..<200 where FileManager.default.fileExists(atPath: path) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test("A chat request round-trips: the reply, the usage and the deltas")
    func chatRoundTrip() async throws {
        let path = socketPath()
        let backend = StreamingScriptedBackend(reply: "<think>x</think>Hello from the server.")
        startServer(backend, model: "test/stream", path: path)

        let client = ResidentBackend(modelIdentifier: "test/stream", socketPath: path)
        let collected = Collected()
        let request = LMChatRequest(
            model: "test/stream", messages: [.init(role: "user", content: "hi")],
            tools: [LMToolDefinition(function: .init(
                name: "aro_check", description: "Check.", parameters: .object([:])))],
            maxTokens: 64, forcedToolCall: "aro_check")
        let reply = try await client.chat(request: request, onText: { collected.append($0) })
        #expect(reply.content == "<think>x</think>Hello from the server.")
        #expect(collected.text == "<think>x</think>Hello from the server.")

        // And without asking for deltas.
        let plain = try await client.chat(request: request)
        #expect(plain.content == reply.content)
        await waitForExit(path)
        #expect(!FileManager.default.fileExists(atPath: path), "the socket is removed on exit")
    }

    @Test("A server for another model is not used")
    func wrongModelIsRefused() async throws {
        let path = socketPath()
        startServer(ScriptedBackend(["x"]), model: "test/scripted", path: path)
        let client = ResidentBackend(modelIdentifier: "test/other", socketPath: path)
        await #expect(throws: (any Error).self) {
            _ = try await client.chat(request: LMChatRequest(
                model: "test/other", messages: [.init(role: "user", content: "hi")]))
        }
        await waitForExit(path)
    }

    @Test("The wire carries the ceiling, the sampling and the forced call")
    func wireRoundTrip() throws {
        let request = LMChatRequest(
            model: "m", messages: [.init(role: "user", content: "hi")], tools: nil,
            temperature: 0.3, maxTokens: 77, topP: 0.9, topK: 20, forcedToolCall: "aro_check")
        let wire = ResidentWire.Request(chat: request, window: 8192, stream: true)
        let decoded = try JSONDecoder().decode(
            ResidentWire.Request.self, from: JSONEncoder().encode(wire)).chatRequest
        #expect(decoded.maxTokens == 77)
        #expect(decoded.temperature == 0.3 && decoded.topP == 0.9 && decoded.topK == 20)
        #expect(decoded.forcedToolCall == "aro_check")
        #expect(decoded.messages.first?.content == "hi")
    }

    @Test("No server, no client")
    func nothingListening() {
        #expect(UnixSocket.connect(path: socketPath()) == nil)
    }

    @Test("The socket path fits sun_path")
    func socketPathFits() {
        let deep = URL(fileURLWithPath: "/" + String(repeating: "very-long-directory/", count: 8))
        let path = ResidentModel.socketPath(for: "ARO-Lang/aro-coder-6bit", cacheDirectory: deep)
        #expect(path.utf8.count < 104)
        #expect(path.hasSuffix("serve-ARO-Lang--aro-coder-6bit.sock"))
    }

    @Test("ARO_ASK_NO_RESIDENT is read")
    func environmentOptOut() {
        // The suite does not set it; a set value would disable every lookup.
        #expect(ResidentModel.disabledByEnvironment
                == (ProcessInfo.processInfo.environment["ARO_ASK_NO_RESIDENT"] != nil))
    }
}
