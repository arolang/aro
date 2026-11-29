// ============================================================
// ReplBaseDirEnvironmentTests.swift
// ARO CLI — a session's base directory from ARO_BASE_DIR (GitLab #918)
// ============================================================
//
// A notebook kernel is launched in the project root, and a notebook lives
// in a folder of its own. `baseDir` on each `execute` (GitLab #915) covers
// a cell while it runs; `ARO_BASE_DIR` makes the folder the session's
// default for the whole process, so output a handler produces after its
// cell finished, and a client that never sends `baseDir`, resolve
// relative paths — `<git: "..">` included — against the notebook.
//
// Asserted against the real binary: the point is what a kernel process
// does with its environment, which no in-process test can show.

import Foundation
import Testing

@Suite("aro repl --json honours ARO_BASE_DIR (GitLab #918)", .serialized)
struct ReplBaseDirEnvironmentTests {

    private static var projectRoot: URL? {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("Package.swift").path) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    private static var aroBinary: URL? {
        guard let root = projectRoot else { return nil }
        for candidate in [".build/debug/aro", ".build/release/aro"] {
            let path = root.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: path.path) { return path }
        }
        return nil
    }

    /// Whether the checkout is a Git work tree — a source tarball is not,
    /// and the Git half of the test has nothing to read there.
    private static var checkoutIsARepository: Bool {
        guard let root = projectRoot else { return false }
        return FileManager.default.fileExists(
            atPath: root.appendingPathComponent(".git").path)
    }

    /// Run `requests` through `aro repl --json` launched in `cwd` with
    /// `environment` added, and return every protocol line it wrote.
    private func session(_ requests: [[String: Any]],
                         cwd: URL,
                         environment: [String: String]) async throws -> [[String: Any]] {
        guard let binary = Self.aroBinary else { return [] }
        let input = try requests.map { request -> String in
            let data = try JSONSerialization.data(withJSONObject: request)
            return String(decoding: data, as: UTF8.self)
        }.joined(separator: "\n") + "\n"

        let output: String = try await offThePool {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["repl", "--json"]
            process.currentDirectoryURL = cwd
            var env = ProcessInfo.processInfo.environment
            for (key, value) in environment { env[key] = value }
            process.environment = env

            let stdin = Pipe()
            let stdout = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            stdin.fileHandleForWriting.write(Data(input.utf8))
            try stdin.fileHandleForWriting.close()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        return output.split(separator: "\n").compactMap { line in
            try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        }
    }

    private func result(_ id: Int, in lines: [[String: Any]]) -> [String: Any]? {
        lines.first { $0["type"] as? String == "result" && $0["id"] as? Int == id }
    }

    private func streamed(_ id: Int, in lines: [[String: Any]]) -> String {
        lines.filter { $0["type"] as? String == "stream" && $0["id"] as? Int == id }
            .compactMap { $0["text"] as? String }
            .joined()
    }

    private func scratch() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aro-918-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("A relative write lands in ARO_BASE_DIR, not the working directory")
    func relativeWriteUsesTheEnvironmentBase() async throws {
        guard Self.aroBinary != nil else { return }  // CLI not built — skip
        let cwd = try scratch()
        let notebookFolder = try scratch()
        defer {
            try? FileManager.default.removeItem(at: cwd)
            try? FileManager.default.removeItem(at: notebookFolder)
        }

        let lines = try await session([
            ["id": 1, "type": "execute",
             "code": #"Write "from the cell" to the <file: "out.txt">."#],
            ["id": 2, "type": "shutdown"],
        ], cwd: cwd, environment: ["ARO_BASE_DIR": notebookFolder.path])

        #expect(result(1, in: lines)?["status"] as? String == "ok", "\(lines)")
        #expect(FileManager.default.fileExists(
            atPath: notebookFolder.appendingPathComponent("out.txt").path))
        #expect(!FileManager.default.fileExists(
            atPath: cwd.appendingPathComponent("out.txt").path))
    }

    @Test("<git: \"..\"> resolves against ARO_BASE_DIR, and Retrieve reads a variable qualifier")
    func gitResolvesAgainstTheEnvironmentBase() async throws {
        guard Self.aroBinary != nil, Self.checkoutIsARepository,
              let root = Self.projectRoot else { return }
        // The kernel stands somewhere that is not a repository at all; the
        // notebook folder is one level below the checkout — the shape of
        // `Learning/22-git-and-devops.repl`.
        let cwd = try scratch()
        defer { try? FileManager.default.removeItem(at: cwd) }
        let learning = root.appendingPathComponent("Learning").path

        let lines = try await session([
            ["id": 1, "type": "execute", "code": """
                Retrieve the <status> from the <git: "..">.
                Extract the <clean> from the <status: clean>.
                Log "literal ok" to the <console>.
                """],
            // The repository named by a variable, read from the environment
            // with a default — what the course notebook does.
            ["id": 2, "type": "execute", "code": """
                Extract the <menu-repo> from the <env: ARO_918_UNSET_REPO> default "..".
                Retrieve the <menu-status> from the <git: menu-repo>.
                Extract the <menu-clean> from the <menu-status: clean>.
                Log "variable ok" to the <console>.
                """],
            ["id": 3, "type": "shutdown"],
        ], cwd: cwd, environment: ["ARO_BASE_DIR": learning])

        #expect(result(1, in: lines)?["status"] as? String == "ok", "\(lines)")
        #expect(streamed(1, in: lines).contains("literal ok"))
        #expect(result(2, in: lines)?["status"] as? String == "ok", "\(lines)")
        #expect(streamed(2, in: lines).contains("variable ok"))
    }
}
