// ============================================================
// MacOSDeploymentTargetTests.swift
// AROCompiler — the minimum macOS an aro build output declares
// ARO-0093 §macOS, GitLab #601
// ============================================================
//
// `LLVMCodeGenerator` hard-coded `macosx14.0.0` into every object's triple
// while `Package.swift` declared `.macOS(.v15)` for the runtime archive those
// objects link against. An object claiming 14.0 against a 15.0 archive
// advertises that it runs on a system whose `/usr/lib/swift` may not have the
// symbols it needs — and on macOS the Swift runtime *is* the OS, because Apple
// ships no static one.

import Foundation
import Testing
@testable import AROCompiler

@Suite("macOS deployment target (GitLab #601)")
struct MacOSDeploymentTargetTests {

    /// `Package.swift`, found by walking up from this file.
    private func packageManifest() throws -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("Package.swift")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return try String(contentsOf: candidate, encoding: .utf8)
            }
            dir = dir.deletingLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    @Test("The constant matches Package.swift's .macOS(.vNN)")
    func matchesTheManifest() throws {
        // This is the whole point of the test: the number lives in two places
        // that must agree, and nothing else would notice them drifting.
        let manifest = try packageManifest()
        let pattern = try NSRegularExpression(pattern: #"\.macOS\(\.v(\d+)\)"#)
        let range = NSRange(manifest.startIndex..., in: manifest)
        let match = try #require(pattern.firstMatch(in: manifest, range: range))
        let versionRange = try #require(Range(match.range(at: 1), in: manifest))
        let declared = String(manifest[versionRange])

        #expect(MacOSDeploymentTarget.minimum.hasPrefix(declared),
                "Package.swift declares macOS \(declared); MacOSDeploymentTarget says \(MacOSDeploymentTarget.minimum)")
    }

    @Test("The triple carries the same version")
    func tripleUsesTheMinimum() {
        #expect(MacOSDeploymentTarget.triple(arch: "arm64")
                == "arm64-apple-macosx\(MacOSDeploymentTarget.tripleVersion)")
        #expect(MacOSDeploymentTarget.triple(arch: "x86_64")
                .hasPrefix("x86_64-apple-macosx"))
    }

    @Test("A two-part version becomes a three-part triple version")
    func tripleVersionIsThreeParts() {
        // LLVM triples want `15.0.0`; the manifest and the linker flag want
        // `15.0`. One constant, two spellings, rather than two constants.
        #expect(MacOSDeploymentTarget.tripleVersion.split(separator: ".").count == 3)
    }

    @Test("The linker flag names the same minimum")
    func linkerFlagMatches() {
        #expect(MacOSDeploymentTarget.linkerFlag
                == "-mmacosx-version-min=\(MacOSDeploymentTarget.minimum)")
    }
}
