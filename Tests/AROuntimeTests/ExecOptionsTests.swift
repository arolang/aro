// ============================================================
// ExecOptionsTests.swift
// ARO Runtime — Execute's argv form takes options; stderr stays apart
// GitLab #949
// ============================================================
//
// The argv form (`<command: "x"> with [...]`) had a fixed 30 s timeout and no
// working directory or environment, so anything long-running or anything with
// a space in an argument had to go through the shell-string object form and
// be quoted by hand. And stderr was either appended to `output` — breaking a
// JSON parse of stdout — or discarded, never shown.

import Foundation
import Testing
@testable import ARORuntime
@testable import AROParser

@Suite("Execute options (#949)", .serialized)
struct ExecOptionsTests {

    // MARK: - One options reader for both forms

    @Test("args make the argv form shell-free and carry timeout, directory and environment")
    func argvFormTakesOptions() throws {
        let config = try ExecuteAction.config(
            executable: "python3 -u",
            options: [
                "args": ["train.py", "two words"] as [any Sendable],
                "timeout": 0,
                "workingDirectory": "/tmp",
                "environment": ["JOBS": 4, "MODE": "fast"] as [String: any Sendable],
            ],
            allowsCommandKey: false
        )
        #expect(config.argv == ["python3", "-u", "train.py", "two words"])
        #expect(config.timeout == 0)
        #expect(config.workingDirectory == "/tmp")
        #expect(config.environment == ["JOBS": "4", "MODE": "fast"])
    }

    @Test("Without args the command stays a shell command line")
    func noArgsKeepsShell() throws {
        let config = try ExecuteAction.config(
            executable: "ps aux | head -3", options: ["timeout": 5000], allowsCommandKey: false
        )
        #expect(config.argv == nil)
        #expect(config.command == "ps aux | head -3")
        #expect(config.timeout == 5000)
    }

    @Test("The object form gains args too")
    func objectFormTakesArgs() throws {
        let config = try ExecuteAction.config(
            executable: "git", options: ["command": "git", "args": ["log", "-1"] as [any Sendable]],
            allowsCommandKey: true
        )
        #expect(config.argv == ["git", "log", "-1"])
    }

    @Test("A misspelled option is an error that names the right key")
    func unknownOptionIsAnError() {
        #expect {
            _ = try ExecuteAction.config(executable: "ls", options: ["cwd": "/tmp"], allowsCommandKey: false)
        } throws: { error in
            "\(error)".contains("'cwd'") && "\(error)".contains("workingDirectory")
        }
        #expect(throws: (any Error).self) {
            _ = try ExecuteAction.config(executable: "ls", options: ["timout": 0], allowsCommandKey: true)
        }
    }

    @Test("The argv form takes no command key — the qualifier is the command")
    func argvFormRejectsCommandKey() {
        #expect(throws: (any Error).self) {
            _ = try ExecuteAction.config(
                executable: "ls", options: ["command": "rm"], allowsCommandKey: false
            )
        }
    }

    @Test("stdout and stderr accept capture or terminal, nothing else")
    func streamModes() throws {
        let config = try ExecuteAction.config(
            executable: "make", options: ["stdout": "terminal", "stderr": "Terminal"], allowsCommandKey: false
        )
        #expect(config.stdoutMode == .terminal)
        #expect(config.stderrMode == .terminal)
        #expect(throws: (any Error).self) {
            _ = try ExecuteAction.config(executable: "make", options: ["stderr": "inherit"], allowsCommandKey: false)
        }
    }

    // MARK: - Streams kept apart

    private func run(_ config: ExecConfig) async -> ExecResult {
        await offThePool { ExecuteAction.runCommandSyncForTesting(config) }
    }

    @Test("stdout and stderr are separate fields; output is composed as before")
    func streamsStayApart() async {
        let result = await run(ExecConfig.direct(argv: ["sh", "-c", #"echo '{"ok":1}'; echo warn >&2"#]))
        #expect(result.stdout == #"{"ok":1}"#)
        #expect(result.stderr == "warn")
        // Unchanged for existing programs: stdout, then stderr.
        #expect(result.output == "{\"ok\":1}\nwarn")
        let dict = result.toDictionary()
        #expect(dict["stdout"] as? String == #"{"ok":1}"#)
        #expect(dict["stderr"] as? String == "warn")
    }

    @Test("A failing command keeps stdout readable alongside stderr")
    func failureKeepsStdout() async {
        let result = await run(ExecConfig.direct(argv: ["sh", "-c", "echo partial; echo broke >&2; exit 3"]))
        #expect(result.exitCode == 3)
        #expect(result.output == "broke")      // as before: stderr on failure
        #expect(result.stdout == "partial")
        #expect(result.stderr == "broke")
    }

    @Test("terminal mode still captures what it shows")
    func terminalModeStillCaptures() async {
        let lines = LineCollector()
        let config = ExecConfig.direct(
            argv: ["sh", "-c", "echo one; echo two; printf three"],
            stdoutMode: .terminal,
            consoleSink: { line in lines.add(line) }
        )
        let result = await run(config)
        #expect(result.stdout == "one\ntwo\nthree")
        #expect(lines.all == ["one", "two", "three"])
    }

    @Test("workingDirectory and environment reach an argv-form child")
    func argvChildSeesDirectoryAndEnvironment() async throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let config = try ExecuteAction.config(
            executable: "sh",
            options: [
                "args": ["-c", "pwd -P; echo \"$ARO_949\""] as [any Sendable],
                "workingDirectory": dir,
                "environment": ["ARO_949": "two words"] as [String: any Sendable],
            ],
            allowsCommandKey: false
        )
        let result = await run(config)
        let lines = result.stdout.split(separator: "\n").map(String.init)
        #expect(lines.first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == dir)
        #expect(lines.last == "two words")
    }

    // MARK: - Through the language

    private func runProgram(_ source: String) async throws -> Response {
        let result = Compiler().compile(source)
        #expect(result.diagnostics.allSatisfy { $0.severity != .error },
                "unexpected errors: \(result.diagnostics.map(\.message))")
        return try await ExecutionEngine().execute(result.analyzedProgram)
    }

    @Test("The argv form with an options object runs, end to end")
    func argvOptionsEndToEnd() async throws {
        let response = try await runProgram("""
        (Application-Start: Exec) {
            Execute the <r> for the <command: "printf"> with {
                args: ["%s|", "two words", "x"],
                timeout: 0
            }.
            Extract the <value> from the <r: stdout>.
            Return an <OK: status> with <value>.
        }
        """)
        let value: String? = response.data["value"]?.get()
        #expect(value == "two words|x|")
    }

    @Test("The object form runs rather than binding its options (expression fast path)")
    func objectFormRuns() async throws {
        let response = try await runProgram("""
        (Application-Start: Exec) {
            Execute the <r> with { command: "echo $N", environment: { N: 7 } }.
            Extract the <value> from the <r: stdout>.
            Return an <OK: status> with <value>.
        }
        """)
        let value: String? = response.data["value"]?.get()
        #expect(value == "7")
    }
}

private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
