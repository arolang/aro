// ============================================================
// SwiftRuntimeVersionGuard.swift
// AROCompiler — the shipped archive and the host toolchain must agree
// GitLab #624
// ============================================================
//
// `aro build` links the `libARORuntime.a` that shipped with the release
// against whatever `swift_static/linux` `findSwiftLibPath` discovers on the
// user's machine. Those are two different toolchains whenever the user has
// installed their own Swift.
//
// macOS gets away with it: its Swift runtime is ABI-stable, which is why the
// Xcode fallback can print "may have ABI mismatch with Swift 6.3!" and work
// anyway. **Linux is not ABI-stable across toolchain versions.** A 6.3.2
// archive linked against a 6.4 static SDK produces undefined symbols at best,
// and a binary that links and then misbehaves at worst — the failure arrives
// far from its cause, in someone else's program.
//
// So the version the archive was built with is recorded at release time and
// compared here. A local build records `"unknown"` and the check stands down:
// building and linking on one machine cannot mismatch, and a check that fires
// on every developer is a check people learn to bypass.

import Foundation
import AROVersion

public enum SwiftRuntimeVersionGuard {

    /// A human-readable refusal when the host toolchain cannot safely link
    /// the shipped archive, or nil when it can — or when we cannot tell.
    ///
    /// Compared on `major.minor` only. A patch bump within a release series
    /// does not break the Swift ABI, and refusing one would make the error
    /// noise rather than signal.
    public static func mismatch(hostToolchainVersion host: String?) -> String? {
        let built = AROVersion.swiftVersion
        guard built != "unknown" else { return nil }
        guard let host, host != "unknown" else { return nil }
        guard let builtSeries = series(of: built), let hostSeries = series(of: host) else {
            return nil
        }
        guard builtSeries != hostSeries else { return nil }

        return """
            This aro ships libARORuntime.a built with Swift \(built), and the \
            toolchain found here is Swift \(host).

            Swift is not ABI-stable across toolchain versions on Linux, so \
            linking them produces undefined symbols — or a binary that links \
            and then misbehaves, which is worse because the failure surfaces \
            far from here.

            Install Swift \(builtSeries).x, or point SWIFT_LIB_PATH at a \
            toolchain of that series.
            """
    }

    /// `"6.3.2"` and `"swift-6.3.2-RELEASE"` both reduce to `"6.3"`.
    static func series(of version: String) -> String? {
        var digitsAndDots = ""
        var seenDigit = false
        for character in version {
            if character.isNumber { seenDigit = true; digitsAndDots.append(character) }
            else if character == ".", seenDigit { digitsAndDots.append(character) }
            else if seenDigit { break }
        }
        let parts = digitsAndDots.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        return "\(parts[0]).\(parts[1])"
    }

    /// Ask a toolchain directory's `swift` what version it is.
    ///
    /// Best effort by design: a toolchain we cannot interrogate is not a
    /// toolchain we should refuse to use.
    public static func hostToolchainVersion() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["swift", "--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        // "Swift version 6.3.2 (swift-6.3.2-RELEASE)" / "... Apple Swift version 6.2"
        guard let range = text.range(of: "Swift version ") else { return nil }
        let rest = text[range.upperBound...]
        let token = rest.prefix { !$0.isWhitespace }
        return token.isEmpty ? nil : String(token)
    }
}
