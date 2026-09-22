// ============================================================
// MacOSDeploymentTarget.swift
// AROCompiler — the minimum macOS an `aro build` output runs on
// ARO-0093 §macOS, GitLab #601
// ============================================================
//
// A macOS binary's contract is "system-only dependencies, **minimum macOS N**"
// — Apple ships no static Swift runtime for macOS, so the Swift libraries come
// from `/usr/lib/swift`, which is part of the OS. That makes the minimum OS
// version the load-bearing half of the promise, and it was being stated in two
// places that disagreed:
//
//   * `LLVMCodeGenerator` hard-coded `macosx14.0.0` into the object's triple
//   * `Package.swift` declares `.macOS(.v15)` for `libARORuntime.a`
//
// An object claiming 14.0 linked against an archive built for 15.0 is a
// promise the binary cannot keep: it advertises that it runs on a system whose
// `/usr/lib/swift` may not have the symbols the archive needs.

import Foundation

/// The minimum macOS version `aro build` output declares.
public enum MacOSDeploymentTarget {

    /// Keep in step with `Package.swift`'s `.macOS(.vNN)` for the ARORuntime
    /// product. `MacOSDeploymentTargetTests` reads the manifest and fails if
    /// the two drift, so this constant cannot quietly go stale.
    public static let minimum = "15.0"

    /// The version as an LLVM triple writes it (`15.0.0`).
    public static var tripleVersion: String {
        minimum.split(separator: ".").count >= 3 ? minimum : "\(minimum).0"
    }

    /// `arm64-apple-macosx15.0.0`, and the x86_64 form.
    public static func triple(arch: String) -> String {
        "\(arch)-apple-macosx\(tripleVersion)"
    }

    /// The linker flag that puts the same number in `LC_BUILD_VERSION`, so
    /// `vtool -show-build` reports the contract rather than whatever the
    /// build machine happened to default to.
    public static var linkerFlag: String {
        "-mmacosx-version-min=\(minimum)"
    }
}
