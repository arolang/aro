// ============================================================
// AROStandardErrorTests.swift
// ARORuntimeTests — the Foundation-free stderr shim (GitLab #600)
// ============================================================
//
// What actually broke was a *compile* error, and only on Linux: the first
// version wrote `fputs(text, stderr)`, which builds clean on Darwin and
// fails the Linux job with "reference to var 'stderr' is not
// concurrency-safe because it involves shared mutable state" — `stderr` is a
// `var` in Glibc's overlay and a `let` in Darwin's. So the guard that earns
// its keep is a source check, which CI enforces on both platforms.
//
// An earlier version of this file captured file descriptor 2 with
// `dup2` and read the pipe back. It deadlocked the whole test bundle — a
// hung `swiftpm-testing-helper` that had to be killed — because redirecting
// the stderr every other test and the testing library itself write to, and
// draining it only after the closure returns, is a pipe waiting to fill.
// Not worth it to assert that `write(2)` writes.

import Testing
import Foundation
@testable import ARORuntime

@Suite("AROStandardError (GitLab #600)")
struct AROStandardErrorTests {

    @Test("Writing does not trap, and takes the text as given")
    func writeIsCallable() {
        // Goes to the real stderr, which is where a warning belongs. The
        // assertion is that this returns at all: the loop around `write(2)`
        // advances on a partial write, and getting that wrong hangs rather
        // than fails.
        AROStandardError.write("")
        AROStandardError.write("[ARO] test warning — non-ASCII: … —\n")
        AROStandardError.write(String(repeating: "x", count: 8192) + "\n")
    }

    @Test("The shim does not touch the `stderr` global")
    func avoidsTheStderrGlobal() throws {
        // `stderr` is a `var` in Glibc's overlay, so any reference to it
        // from concurrency-checked code is a Linux-only compile error that
        // a Darwin build cannot see. Checking the source is how that stays
        // true without waiting twenty minutes for the Linux job.
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AROuntimeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Sources/ARORuntime/Compat/AROStandardError.swift")

        let text = try String(contentsOf: source, encoding: .utf8)
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")

        #expect(!code.contains("stderr"),
                "AROStandardError must write to fd 2, not through the `stderr` global")
        #expect(!code.contains("FileHandle"),
                "AROStandardError exists so flipped files need no Foundation")
    }
}
