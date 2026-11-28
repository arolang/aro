// ============================================================
// ToolchainReportTests.swift
// SOLARO — reading `aro build --check-toolchain` (GitLab #609, #763)
// ============================================================
//
// The build sheet shows the CLI's toolchain report as rows, so a user
// sees that ld.lld or the Static Linux SDK is missing — and the command
// that fixes it — before pressing Build. The fixtures below are the
// CLI's output verbatim (Sources/AROCLI/ToolchainCheck.swift).

import Testing
import Foundation
@testable import SOLARO

@Suite("Toolchain report")
struct ToolchainReportTests {

    private let muslMissing = """
        aro build toolchain for target 'x86_64-linux-musl':
          ✓ llc: /opt/homebrew/opt/llvm@20/bin/llc
          ✓ clang (link driver): /usr/bin/clang
          ✗ ld.lld: not found — brew install lld / apt-get install lld, or set ARO_LLD
          ✗ Static Linux SDK (x86_64-swift-linux-musl): not found — swift sdk install https://download.swift.org/x.artifactbundle.tar.gz --checksum abc
          ✓ libARORuntime.a (musl): /opt/homebrew/lib/swift_static/x86_64/libARORuntime.a
          ! libgit2.a (musl): not found — Scripts/build-static-libgit2.sh --musl --arch x86_64, or set ARO_LIBGIT2_STATIC_MUSL
        Missing pieces above; a build for this target would fail.
        """

    private let nativeReady = """
        aro build toolchain for target 'native':
          ✓ clang (object emission and link): /usr/bin/clang
          ✓ libARORuntime.a: /opt/homebrew/lib/libARORuntime.a
          ✓ Swift runtime libraries: /usr/lib/swift
          ✓ libgit2.a (static): /opt/homebrew/lib/libgit2.a
        Ready.
        """

    @Test func readsTheTargetFromTheHeader() throws {
        let report = try #require(ToolchainReport.parse(muslMissing))
        #expect(report.target == "x86_64-linux-musl")
    }

    @Test func everyMarkedLineBecomesARow() throws {
        let report = try #require(ToolchainReport.parse(muslMissing))
        #expect(report.items.map(\.name) == [
            "llc",
            "clang (link driver)",
            "ld.lld",
            "Static Linux SDK (x86_64-swift-linux-musl)",
            "libARORuntime.a (musl)",
            "libgit2.a (musl)",
        ])
        #expect(report.items.map(\.status) == [
            .found, .found, .missing, .missing, .found, .optionalMissing,
        ])
    }

    @Test func afoundRowCarriesItsPath() throws {
        let report = try #require(ToolchainReport.parse(muslMissing))
        #expect(report.items[0].detail == "/opt/homebrew/opt/llvm@20/bin/llc")
    }

    @Test func amissingRowCarriesTheFixNotTheBoilerplate() throws {
        // "not found —" is what the icon already says; the fix is the
        // part a user pastes into a terminal.
        let report = try #require(ToolchainReport.parse(muslMissing))
        let lld = try #require(report.items.first { $0.name == "ld.lld" })
        #expect(lld.detail == "brew install lld / apt-get install lld, or set ARO_LLD")
        // A fix that itself contains ": " (a URL) survives the split.
        let sdk = try #require(report.items.first { $0.name.hasPrefix("Static Linux SDK") })
        #expect(sdk.detail.hasPrefix("swift sdk install https://"))
    }

    @Test func onlyARequiredMissingPieceBlocksTheBuild() throws {
        let missing = try #require(ToolchainReport.parse(muslMissing))
        #expect(!missing.isReady)
        #expect(missing.missingCount == 2)

        // A missing optional piece (`!`) weakens the result but does not
        // make the build fail, which is what the CLI's exit code says too.
        let optionalOnly = try #require(ToolchainReport.parse("""
            aro build toolchain for target 'native':
              ✓ clang (object emission and link): /usr/bin/clang
              ! libgit2.a (static): not found — Scripts/build-static-libgit2.sh
            Ready.
            """))
        #expect(optionalOnly.isReady)
        #expect(optionalOnly.missingCount == 0)
    }

    @Test func areadyNativeToolchain() throws {
        let report = try #require(ToolchainReport.parse(nativeReady))
        #expect(report.target == "native")
        #expect(report.items.count == 4)
        #expect(report.isReady)
    }

    @Test func anOlderAroThatDoesNotKnowTheFlagParsesAsNothing() {
        // It prints usage and an error, none of it in the report's shape;
        // the sheet then shows what it said instead of an empty list.
        #expect(ToolchainReport.parse("""
            Error: Unknown option '--check-toolchain'
            Usage: aro build <path> [--output <output>] [--optimize]
            """) == nil)
        #expect(ToolchainReport.parse("") == nil)
    }

    @Test func runningAMissingBinaryReportsAFailureRatherThanHanging() throws {
        let project = Project(rootPath: FileManager.default.temporaryDirectory)
        let outcome = ToolchainCheckRunner.runBlocking(
            aro: "/nonexistent/aro", project: project, options: BuildOptions())
        guard case .failed = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
    }

    @Test func aprogramThatPrintsSomethingElseIsReportedWithWhatItSaid() throws {
        // /bin/echo stands in for an `aro` that answers but not with a
        // report: its output must reach the sheet.
        let project = Project(rootPath: FileManager.default.temporaryDirectory)
        let outcome = ToolchainCheckRunner.runBlocking(
            aro: "/bin/echo", project: project, options: BuildOptions())
        guard case .failed(let message) = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
        #expect(message.contains("--check-toolchain"))
    }
}
