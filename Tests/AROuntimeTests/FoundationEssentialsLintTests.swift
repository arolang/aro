// ============================================================
// FoundationEssentialsLintTests.swift
// ARORuntimeTests — a flipped file may not use Foundation-only APIs
// ============================================================
//
// A file that imports `FoundationEssentials` on Linux and full `Foundation`
// everywhere else compiles on macOS either way, because
// `canImport(FoundationEssentials)` is false there and the `#else` branch
// takes over. So a Foundation-only API added to a flipped file is invisible
// to every developer on a Mac and breaks the Linux job — which is exactly
// how `ActionRunner.swift` came to fail: it was flipped when it was
// Essentials-clean, and `main` later added
// `FileHandle.standardError.write(…)`, the idiom CLAUDE.md prescribes.
//
// This asserts the rule locally so the answer arrives in `swift test` rather
// than twenty minutes later in CI on another platform. The remedy for stderr
// is `AROStandardError.write(_:)`; for the rest, the file should not be
// flipped yet — see `Sources/ARORuntime/Compat/README.md`.

import XCTest

final class FoundationEssentialsLintTests: XCTestCase {

    /// Repo root, derived from this source file's location.
    private static func repoRoot(file: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()   // AROuntimeTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
    }

    /// APIs `FoundationEssentials` does not provide, with what to use instead.
    ///
    /// Deliberately short: it lists what has actually bitten, not everything
    /// missing. A list nobody maintains is worse than a list that grows when
    /// something breaks.
    private static let forbidden: [(api: String, remedy: String)] = [
        ("FileHandle", "AROStandardError.write(_:) for stderr; otherwise do not flip this file"),
        ("NSRegularExpression", "RegexCache"),
        ("ISO8601DateFormatter", "AROISO8601"),
        ("NSLock", "AROLock"),
        ("NSRecursiveLock", "ARORecursiveLock"),
    ]

    func testFlippedFilesAvoidFoundationOnlyAPIs() throws {
        let sources = Self.repoRoot().appendingPathComponent("Sources")
        guard let walker = FileManager.default.enumerator(
            at: sources, includingPropertiesForKeys: nil
        ) else {
            XCTFail("Could not walk \(sources.path)")
            return
        }

        var violations: [String] = []

        for case let url as URL in walker where url.pathExtension == "swift" {
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  text.contains("canImport(FoundationEssentials)") else { continue }

            // Skip the comment lines that name these APIs on purpose — this
            // file and the Compat layer both discuss them.
            let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")

            for (api, remedy) in Self.forbidden where code.contains(api) {
                let path = url.path.replacingOccurrences(
                    of: Self.repoRoot().path + "/", with: "")
                violations.append("\(path): uses \(api) — use \(remedy)")
            }
        }

        XCTAssertTrue(
            violations.isEmpty,
            """
            \(violations.count) file(s) import FoundationEssentials and use an \
            API it does not provide. These compile on macOS, where \
            FoundationEssentials is absent and the #else branch imports full \
            Foundation, and fail the Linux build:

            \(violations.joined(separator: "\n"))
            """
        )
    }
}
