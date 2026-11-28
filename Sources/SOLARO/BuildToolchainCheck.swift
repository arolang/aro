// ============================================================
// BuildToolchainCheck.swift
// SOLARO — what a build for this target needs, before building (#763)
// ============================================================
//
// A build for a fully static Linux target needs things a Mac does not
// have by default: the Swift Static Linux SDK, musl builds of
// libARORuntime.a and libgit2.a, LLVM's llc and ld.lld. When one is
// missing, the build fails twenty seconds in with whatever the first
// tool to trip over it prints — at the end of a console scroll, in a
// linker's vocabulary.
//
// `aro build --check-toolchain` (GitLab #609) already knows the list,
// where each piece was found, and what to run for the missing ones.
// This runs it and turns its lines back into rows the build sheet can
// show next to the target picker, so "ld.lld: brew install lld" is read
// before Build is pressed rather than after.
//
// The CLI's report is plain text meant for a terminal, so it is parsed
// here rather than asked for as JSON: the format is three markers and a
// separator, it is stable, and an older `aro` that has never heard of
// the flag is detected by the parse finding nothing.

import Foundation

/// A parsed `aro build --check-toolchain` report.
struct ToolchainReport: Equatable, Sendable {

    struct Item: Equatable, Sendable, Identifiable {
        enum Status: Equatable, Sendable {
            /// `✓` — found; `detail` is where.
            case found
            /// `✗` — required and missing; the build would fail.
            case missing
            /// `!` — missing, but the build still succeeds with a
            /// weaker result (a host libgit2 instead of a linked one).
            case optionalMissing
        }

        var name: String
        var status: Status
        /// The path it was found at, or the CLI's fix for a missing one.
        var detail: String

        var id: String { name }
    }

    /// The target named in the header line, e.g. `x86_64-linux-musl`.
    var target: String?
    var items: [Item]

    /// True when nothing required is missing. Derived from the rows
    /// rather than from the closing "Ready." line, so a truncated
    /// report cannot claim readiness it did not show.
    var isReady: Bool { !items.contains { $0.status == .missing } }

    var missingCount: Int { items.filter { $0.status == .missing }.count }

    /// Parse the CLI's output. Lines look like:
    ///
    /// ```
    /// aro build toolchain for target 'x86_64-linux-musl':
    ///   ✓ llc: /opt/homebrew/opt/llvm@20/bin/llc
    ///   ✗ ld.lld: not found — brew install lld / apt-get install lld, or set ARO_LLD
    ///   ! libgit2.a (static): not found — Scripts/build-static-libgit2.sh; …
    /// Missing pieces above; a build for this target would fail.
    /// ```
    ///
    /// Returns nil when no row was recognised — an `aro` too old to
    /// know the flag prints usage to stderr and nothing here.
    static func parse(_ text: String) -> ToolchainReport? {
        var target: String?
        var items: [Item] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("aro build toolchain for target ") {
                target = quoted(in: line)
                continue
            }
            let status: Item.Status
            switch line.first {
            case "✓": status = .found
            case "✗": status = .missing
            case "!": status = .optionalMissing
            default: continue
            }
            // Item names never contain ": " ("Static Linux SDK
            // (x86_64-swift-linux-musl)", "clang (link driver)"), and a
            // found path or a fix may — so split on the first one only.
            let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
            guard let colon = body.range(of: ": ") else { continue }
            let name = String(body[..<colon.lowerBound])
            var detail = String(body[colon.upperBound...])
            if status != .found {
                // "not found — <fix>": the fix is the useful half.
                for prefix in ["not found — ", "not found - "] where detail.hasPrefix(prefix) {
                    detail = String(detail.dropFirst(prefix.count))
                }
            }
            items.append(Item(name: name, status: status, detail: detail))
        }
        guard !items.isEmpty else { return nil }
        return ToolchainReport(target: target, items: items)
    }

    /// The text between the first pair of single quotes, if any.
    private static func quoted(in line: String) -> String? {
        let parts = line.split(separator: "'", omittingEmptySubsequences: false)
        return parts.count >= 3 ? String(parts[1]) : nil
    }
}

/// Running the check, off the main actor.
enum ToolchainCheckRunner {

    enum Outcome: Equatable, Sendable {
        case report(ToolchainReport)
        /// The check could not be run or produced nothing parseable —
        /// typically an `aro` older than `--check-toolchain`. Carries
        /// what it said, so the sheet can show it rather than guess.
        case failed(String)
    }

    /// Run `aro build --check-toolchain` for `options.target`.
    ///
    /// Blocking (`Process` + reading the pipe to EOF), so callers reach
    /// it through `check(project:options:)`, which hops off the main
    /// actor. The pipe is drained before waiting for exit: the report is
    /// small, but a process blocked writing to a full pipe never exits,
    /// and that is not a bug worth having to remember.
    nonisolated static func runBlocking(aro: String, project: Project,
                                        options: BuildOptions) -> Outcome {
        let subArgs = options.checkToolchainArguments(projectPath: project.rootPath.path)
        let task = Process()
        if aro == "/usr/bin/env" {
            task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            task.arguments = ["aro"] + subArgs
        } else {
            task.executableURL = URL(fileURLWithPath: aro)
            task.arguments = subArgs
        }
        task.currentDirectoryURL = project.rootPath
        let out = Pipe()
        let err = Pipe()
        task.standardOutput = out
        task.standardError = err
        do {
            try task.run()
        } catch {
            return .failed(error.localizedDescription)
        }
        // stderr is read on another queue: reading the two pipes one
        // after the other deadlocks if the unread one fills first.
        let errData = LockedData()
        let errDone = DispatchGroup()
        errDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData.set(err.fileHandleForReading.readDataToEndOfFile())
            errDone.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        errDone.wait()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        if let report = ToolchainReport.parse(stdout) {
            // Exit 1 just means something required is missing, which the
            // report already says row by row.
            return .report(report)
        }
        let stderr = String(data: errData.value, encoding: .utf8) ?? ""
        let said = [stderr, stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return .failed(said.map {
            // Name the binary: the usual cause is an older `aro` on
            // PATH that predates the flag, and which one is the clue.
            "\(aro) could not check its toolchain (exit \(task.terminationStatus)): \($0)"
        } ?? "aro build --check-toolchain exited with status \(task.terminationStatus) and printed nothing.")
    }

    /// `runBlocking` on a background thread, with the `aro` binary
    /// resolved the same way the console resolves it — so the check
    /// interrogates the toolchain the build will actually use.
    static func check(project: Project, options: BuildOptions) async -> Outcome {
        await Task.detached(priority: .userInitiated) {
            let aro = ConsoleProcess.resolveAroBinary(near: project)
            return runBlocking(aro: aro, project: project, options: options)
        }.value
    }
}

/// One `Data` handed from a reader thread to the waiting one.
private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    func set(_ value: Data) { lock.withLock { data = value } }
    var value: Data { lock.withLock { data ?? Data() } }
}
