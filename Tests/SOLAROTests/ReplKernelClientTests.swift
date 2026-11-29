// ============================================================
// ReplKernelClientTests.swift
// SOLARO — live round-trip against `aro repl --json` (ARO-0091)
// ============================================================
//
// Spawns the checkout's own `aro` binary and drives one execute
// through the real protocol — the same path a notebook cell takes.
// Skipped when no built `aro` is available (the SOLARO test job
// may run before the CLI product is built).

import Testing
import Foundation
@testable import SOLARO

@Suite("ReplKernelClient", .serialized)
struct ReplKernelClientTests {

    /// The checkout root, found by walking up from this file.
    private static var repoRoot: URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("Package.swift").path) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return dir
    }

    private static var builtAro: URL? {
        for config in ["debug", "release"] {
            let candidate = repoRoot
                .appendingPathComponent(".build/\(config)/aro")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// A scratch project *inside* `.build/` so the client's binary
    /// resolution (which walks up looking for `.build/<cfg>/aro`)
    /// lands on the checkout's own build.
    private func makeScratchProject() throws -> Project {
        let root = Self.repoRoot
            .appendingPathComponent(".build/repl-kernel-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return Project(rootPath: root)
    }

    @Test("Executes a cell end-to-end: streams, display bundle, duration")
    @MainActor
    func executeRoundTrip() async throws {
        guard Self.builtAro != nil else { return }  // no CLI built — skip
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }

        let kernel = ReplKernelClient()
        await kernel.ensureStarted(project: project)
        #expect(kernel.state == .ready)

        var streamed = ""
        let outcome = await kernel.execute(
            code: """
            Log "from the test" to the <console>.
            Compute the <n: length> from "hello".
            """
        ) { _, text in streamed += text }

        #expect(outcome.status == "ok")
        #expect(outcome.plainText == "5")
        #expect(outcome.executionCount == 1)
        #expect(outcome.durationMs != nil)
        #expect(streamed.contains("from the test"))
        #expect(!outcome.kernelDied)

        kernel.shutdown()
    }

    @Test("An ARO error comes back split into evalue + traceback")
    @MainActor
    func errorRoundTrip() async throws {
        guard Self.builtAro != nil else { return }
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }

        let kernel = ReplKernelClient()
        await kernel.ensureStarted(project: project)

        let outcome = await kernel.execute(
            code: "Compute the <broken: not-a-real-qualifier> from \"x\"."
        ) { _, _ in }

        #expect(outcome.status == "error")
        #expect(outcome.errorValue?.isEmpty == false)
        #expect((outcome.traceback ?? []).isEmpty == false)
        #expect(!outcome.kernelDied)

        kernel.shutdown()
    }

    // MARK: - The notebook's folder as the session default (GitLab #918)

    @Test("The kernel is launched with ARO_BASE_DIR set to the notebook's folder")
    func kernelEnvironmentCarriesTheBaseDirectory() {
        let env = ReplKernelClient.kernelEnvironment(
            inheriting: ["PATH": "/usr/bin"], baseDirectory: "/repo/Learning")
        #expect(env["ARO_BASE_DIR"] == "/repo/Learning")
        #expect(env["ARO_METRICS_SOCKET"] == "1")
        #expect(env["PATH"] == "/usr/bin")

        // No folder known: nothing is invented, and an inherited value —
        // somebody launching SOLARO with one — is left as it was.
        let bare = ReplKernelClient.kernelEnvironment(
            inheriting: ["ARO_BASE_DIR": "/elsewhere"], baseDirectory: nil)
        #expect(bare["ARO_BASE_DIR"] == "/elsewhere")
    }

    @Test("A cell sent without baseDir still resolves relative paths in the notebook's folder")
    @MainActor
    func sessionDefaultIsTheNotebooksFolder() async throws {
        guard Self.builtAro != nil else { return }
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }
        let folder = project.rootPath.appendingPathComponent("Learning")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)

        // Output a handler writes after its cell finished has no `baseDir`
        // in force; this is the same situation, reached directly.
        let kernel = ReplKernelClient(baseDirectory: folder.path)
        await kernel.ensureStarted(project: project)
        let outcome = await kernel.execute(
            code: #"Write "x" to the <file: "written.txt">."#
        ) { _, _ in }
        kernel.shutdown()

        #expect(outcome.status == "ok", "\(outcome.errorValue ?? "")")
        #expect(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("written.txt").path))
        #expect(!FileManager.default.fileExists(
            atPath: project.rootPath.appendingPathComponent("written.txt").path))
    }

    // MARK: - Interactive input (GitLab #912)

    /// A kernel that, for every `execute`, asks one question — whether or
    /// not the request opted in, so the client's refusal path is exercised
    /// too — and reports what came back: `allowStdin=<flag> reply=<value or
    /// status>`.
    private func makeAskingFakeKernel(in project: Project) throws -> String {
        let path = project.rootPath.appendingPathComponent("asking-kernel.py")
        try """
        #!/usr/bin/env python3
        import json, sys
        print(json.dumps({"type": "ready", "version": "fake"}), flush=True)
        for line in sys.stdin:
            req = json.loads(line)
            if req.get("type") != "execute":
                continue
            rid = req["id"]
            print(json.dumps({"type": "input_request", "id": rid,
                              "prompt": "Name: ", "password": True}), flush=True)
            reply = json.loads(sys.stdin.readline())
            answer = reply.get("value", "status=" + str(reply.get("status")))
            text = "allowStdin=%s reply=%s\\n" % (req.get("allowStdin", False), answer)
            print(json.dumps({"type": "stream", "id": rid, "name": "stdout",
                              "text": text}), flush=True)
            print(json.dumps({"type": "result", "id": rid, "status": "ok"}), flush=True)
        """.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: path.path)
        return path.path
    }

    @Test("allowStdin is sent with a sink; the question arrives and the answer goes back")
    @MainActor
    func inputRequestRoundTrip() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }
        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = try makeAskingFakeKernel(in: project)
        await kernel.ensureStarted(project: project)
        defer { kernel.shutdown() }

        var asked: [ReplKernelClient.InputRequest] = []
        var streamed = ""
        let outcome = await kernel.execute(
            code: "Prompt the <name>.", allowStdin: true,
            onInput: { request in
                asked.append(request)
                #expect(kernel.openInputRequestID == request.requestID)
                kernel.answerInput("Ada")
            }
        ) { _, text in streamed += text }

        #expect(outcome.status == "ok")
        #expect(asked.count == 1)
        #expect(asked.first?.prompt == "Name: ")
        #expect(asked.first?.password == true)
        #expect(streamed == "allowStdin=True reply=Ada\n")
        #expect(kernel.openInputRequestID == nil)
    }

    @Test("Without the opt-in, a question is refused at once — no hang")
    @MainActor
    func inputRequestWithoutOptInIsRefused() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }
        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = try makeAskingFakeKernel(in: project)
        await kernel.ensureStarted(project: project)
        defer { kernel.shutdown() }

        var streamed = ""
        _ = await kernel.execute(code: "Prompt the <name>.") { _, text in
            streamed += text
        }
        #expect(streamed == "allowStdin=False reply=status=error\n")
    }

    @Test("declineInput answers status error")
    @MainActor
    func declineSendsError() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }
        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = try makeAskingFakeKernel(in: project)
        await kernel.ensureStarted(project: project)
        defer { kernel.shutdown() }

        var streamed = ""
        _ = await kernel.execute(
            code: "Prompt the <name>.", allowStdin: true,
            onInput: { _ in #expect(kernel.declineInput()) }
        ) { _, text in streamed += text }
        #expect(streamed == "allowStdin=True reply=status=error\n")
        #expect(kernel.declineInput() == false, "nothing is open any more")
    }

    @Test("A real Prompt in a notebook cell is answered through the protocol")
    @MainActor
    func realPromptIsAnswered() async throws {
        guard Self.builtAro != nil else { return }
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }
        let kernel = ReplKernelClient()
        await kernel.ensureStarted(project: project)
        defer { kernel.shutdown() }

        var prompts: [String] = []
        var streamed = ""
        let outcome = await kernel.execute(
            code: """
            Prompt the <name> with "Your name: ".
            Log "Hello, ${name}" to the <console>.
            """,
            allowStdin: true,
            onInput: { request in
                prompts.append(request.prompt)
                kernel.answerInput("Ada")
            }
        ) { _, text in streamed += text }

        #expect(outcome.status == "ok", "\(outcome.errorValue ?? "")")
        #expect(prompts.count == 1, "\(prompts)")
        #expect(streamed.contains("Hello, Ada"), "\(streamed)")
    }

    // MARK: - Background output (GitLab #917)

    @Test("A stream with no id and origin background reaches onBackgroundStream")
    @MainActor
    func backgroundStreamIsDelivered() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }
        let path = project.rootPath.appendingPathComponent("bg-kernel.sh")
        try """
        #!/bin/sh
        printf '{"type":"ready","version":"fake"}\\n'
        sleep 0.2
        printf '{"type":"stream","origin":"background","name":"stdout","text":"HANDLER saw a.txt\\\\n"}\\n'
        while :; do sleep 1; done
        """.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: path.path)

        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = path.path
        var received: [(String, String)] = []
        kernel.onBackgroundStream = { name, text in received.append((name, text)) }
        await kernel.ensureStarted(project: project)
        let pid = kernel.pid
        defer { reap(pid) }

        let deadline = ContinuousClock.now + .seconds(3)
        while received.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(received.count == 1)
        #expect(received.first?.0 == "stdout")
        #expect(received.first?.1 == "HANDLER saw a.txt\n")
        kernel.interrupt(reason: "test over")
    }

    @Test("A File Event Handler's Log, fired between cells, reaches the notebook")
    @MainActor
    func fileHandlerLogArrivesInTheBackground() async throws {
        guard Self.builtAro != nil else { return }
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }
        let watched = project.rootPath.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(
            at: watched, withIntermediateDirectories: true)

        let kernel = ReplKernelClient(baseDirectory: project.rootPath.path)
        var background = ""
        kernel.onBackgroundStream = { _, text in background += text }
        await kernel.ensureStarted(project: project)
        defer { kernel.shutdown() }

        let defined = await kernel.execute(code: """
            (Report Drop: File Event Handler) {
                Extract the <path> from the <event: path>.
                Log "HANDLER saw ${path}" to the <console>.
                Return an <OK: status> for the <event>.
            }
            """, cellID: "c1") { _, _ in }
        #expect(defined.status == "ok")
        let started = await kernel.execute(
            code: #"Start the <file-monitor> with "\#(watched.path)"."#,
            cellID: "c2") { _, _ in }
        #expect(started.status == "ok", "\(started.errorValue ?? "")")

        // Nothing is executing now: the drop is the outside world's.
        try await Task.sleep(for: .milliseconds(500))
        try "x".write(to: watched.appendingPathComponent("drop.txt"),
                      atomically: true, encoding: .utf8)
        let deadline = ContinuousClock.now + .seconds(8)
        while !background.contains("drop.txt"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(background.contains("HANDLER saw"), "background: \(background)")
    }

    // MARK: - Lifecycle against a scripted fake kernel
    //
    // These tests need no built `aro`: they drive the client with a
    // /bin/sh stand-in that speaks just enough of the protocol (the
    // `ready` line) and — crucially — ignores SIGTERM, simulating a
    // kernel wedged inside the runtime (GitLab #527/#528).

    /// Writes an executable fake kernel that prints `ready`, traps
    /// SIGTERM, and then blocks forever. Returns its path.
    private func makeWedgedFakeKernel(in project: Project) throws -> String {
        let path = project.rootPath.appendingPathComponent("fake-kernel.sh")
        let script = """
        #!/bin/sh
        trap '' TERM
        printf '{"type":"ready","version":"fake"}\\n'
        while :; do sleep 1; done
        """
        try script.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: path.path)
        return path.path
    }

    /// Best-effort SIGKILL for fake-kernel pids so a failed
    /// assertion can't leak a `while :; do sleep 1; done` loop.
    private func reap(_ pid: Int32?) {
        if let pid { kill(pid, SIGKILL) }
    }

    @Test("restart() escalates SIGTERM → SIGKILL instead of hanging on a wedged kernel")
    @MainActor
    func restartEscalatesToSigkill() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }

        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = try makeWedgedFakeKernel(in: project)
        await kernel.ensureStarted(project: project)
        #expect(kernel.state == .ready)
        let oldPid = kernel.pid
        #expect(oldPid != nil)
        defer { reap(kernel.pid); reap(oldPid) }

        // Before GitLab #527 this awaited forever: the fake ignores
        // SIGTERM and the poll loop had no deadline. Now the client
        // SIGKILLs after its grace period and comes back ready.
        let started = Date()
        await kernel.restart(project: project)
        #expect(kernel.state == .ready)
        #expect(kernel.pid != nil)
        #expect(kernel.pid != oldPid)
        // 2s grace + reap + fresh start — well under the old ∞.
        #expect(Date().timeIntervalSince(started) < 8)
    }

    @Test("interrupt() on a wedged kernel still kills it (SIGKILL escalation)")
    @MainActor
    func interruptEscalatesToSigkill() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }

        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = try makeWedgedFakeKernel(in: project)
        await kernel.ensureStarted(project: project)
        #expect(kernel.state == .ready)
        let pid = kernel.pid
        defer { reap(pid) }

        kernel.interrupt()
        // SIGTERM is trapped; only the escalation can get us to
        // `.dead`. Poll well past the grace period.
        let deadline = Date().addingTimeInterval(8)
        while kernel.state.isRunning, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if case .dead = kernel.state {
            // reached via handleTermination after the SIGKILL
        } else {
            Issue.record("kernel state is \(kernel.state), expected .dead")
        }
    }

    @Test("A request that can't reach the kernel fails fast instead of leaking its continuation")
    @MainActor
    func deadStdinFailsTheRequest() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }

        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = try makeWedgedFakeKernel(in: project)
        await kernel.ensureStarted(project: project)
        #expect(kernel.state == .ready)
        let pid = kernel.pid
        defer { reap(pid) }

        // Simulate the shutdown/stdin race from GitLab #528: stdin
        // is gone but state still says ready.
        kernel.dropStdinForTesting()

        // Run the execute on a child task and poll — before the fix
        // this await simply never returned (leaked continuation),
        // which would hang the whole suite.
        let holder = OutcomeHolder()
        Task { @MainActor in
            holder.outcome = await kernel.execute(code: "Log \"x\" to the <console>.") { _, _ in }
        }
        let deadline = Date().addingTimeInterval(5)
        while holder.outcome == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(holder.outcome?.kernelDied == true)
        #expect(holder.outcome?.errorName == "KernelDied")
        if case .dead = kernel.state {
            // the notebook UI sees a dead kernel, not a busy one
        } else {
            Issue.record("kernel state is \(kernel.state), expected .dead")
        }
    }

    @Test("shutdown() flips to .dead immediately so execute() can't race into the closed pipe")
    @MainActor
    func shutdownMarksKernelDead() async throws {
        let project = try makeScratchProject()
        defer { try? FileManager.default.removeItem(at: project.rootPath) }

        let kernel = ReplKernelClient()
        kernel.aroBinaryOverride = try makeWedgedFakeKernel(in: project)
        await kernel.ensureStarted(project: project)
        let pid = kernel.pid
        defer { reap(pid) }

        kernel.shutdown()
        if case .dead = kernel.state {
            // synchronous flip — no window for a racing execute()
        } else {
            Issue.record("kernel state is \(kernel.state), expected .dead")
        }

        let outcome = await kernel.execute(code: "Log \"x\" to the <console>.") { _, _ in }
        #expect(outcome.kernelDied)
    }
}

/// Mutable box for polling an unstructured task's result from the
/// main actor without racing it.
@MainActor
private final class OutcomeHolder {
    var outcome: ReplKernelClient.ExecOutcome?
}
