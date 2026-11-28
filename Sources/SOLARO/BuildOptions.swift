// ============================================================
// BuildOptions.swift
// SOLARO — what `aro build` is asked for (#763)
// ============================================================
//
// The CLI can turn a project into a native binary, and the IDE could
// not. Shipping a binary is the end of the workflow the book's own
// stories describe, and the Signing settings tab already collects a
// Team ID *for release builds* — a build surface existed in Settings
// with nothing to drive it.
//
// These are the choices `aro build` takes that a person wants to make
// per build: where the binary will run (the target), how it is linked,
// and how much of it is kept (optimise, size, strip, sign). The rest of
// its flags are either derived (the output path) or not yet worth a
// control.
//
// The target is the newest of them. `aro build --target *-linux-musl`
// produces a fully static Linux binary — from this Mac, for either CPU
// (GitLab #454, #614, #615) — and nothing in the IDE could ask for one.
// What each choice actually promises is ARO-0093's per-platform
// contract; the `detail` strings below are that contract, condensed.

import Foundation

/// Where the binary will run: `aro build --target`.
///
/// Spelled here rather than imported: SOLARO does not link AROCompiler,
/// whose `BuildTarget` is the authority. The raw values are the CLI's
/// own spellings, so they go on the command line unchanged — and a test
/// pins them, since a typo would be a refused `--target`, not a
/// silently native build (the failure #454 exists to close).
enum BuildTarget: String, CaseIterable, Identifiable, Sendable {
    /// The machine doing the build — this Mac. The CLI's default.
    case native
    /// Fully static Linux for the build machine's CPU.
    case linuxMusl = "linux-musl"
    /// Fully static Linux, x86_64 — a cross build from Apple silicon.
    case linuxMuslX86_64 = "x86_64-linux-musl"
    /// Fully static Linux, arm64 — a cross build from an Intel Mac.
    case linuxMuslAarch64 = "aarch64-linux-musl"

    var id: String { rawValue }

    /// Every non-native target links against the Swift Static Linux SDK
    /// (musl), which has exactly one link mode: static.
    var isMusl: Bool { self != .native }

    /// `["--target", raw]`, or nothing for native: the CLI defaults to
    /// native, and leaving the flag out keeps the echoed command what a
    /// person would have typed.
    var arguments: [String] {
        isMusl ? ["--target", rawValue] : []
    }

    var displayName: String {
        switch self {
        case .native:           return "Native (this Mac)"
        case .linuxMusl:        return "Linux, fully static — this Mac's CPU (\(Self.hostArchitecture))"
        case .linuxMuslX86_64:  return "Linux x86_64, fully static"
        case .linuxMuslAarch64: return "Linux arm64, fully static"
        }
    }

    /// What a binary built for this target depends on (ARO-0093).
    var detail: String {
        switch self {
        case .native:
            return "A macOS executable for this machine."
        case .linuxMusl, .linuxMuslX86_64, .linuxMuslAarch64:
            return "No dynamic dependencies at all — runs on any Linux with that CPU, down to a FROM scratch container. Needs the Swift Static Linux SDK, musl runtime archives and ld.lld; Check Toolchain lists what is missing."
        }
    }

    /// The CPU `linux-musl` resolves to, named the way Linux names it
    /// for arm64 users who read "aarch64" as a different thing.
    static var hostArchitecture: String {
        #if arch(x86_64)
        return "x86_64"
        #else
        return "arm64"
        #endif
    }
}

/// How a native build should be linked.
enum BuildLinkage: String, CaseIterable, Identifiable, Sendable {
    /// `--static`: the CLI's default, and the one that matches what
    /// people expect of "build me a binary" — one file to copy.
    case `static`
    /// `--dynamic`: smaller, with libraries shipped beside the binary.
    /// Not available for a musl target, which the CLI refuses.
    case dynamic

    var id: String { rawValue }

    var flag: String { "--\(rawValue)" }

    var displayName: String {
        switch self {
        case .static:  return "Static (single file)"
        case .dynamic: return "Dynamic (bundled libraries)"
        }
    }

    /// What this linkage means for a native (macOS) build.
    ///
    /// "Static" on macOS is standalone, not static: Apple ships no
    /// static Swift runtime and does not support linking libSystem
    /// statically, so the honest promise is "system libraries only"
    /// (ARO-0093 §macOS). The earlier text described Linux, where
    /// Foundation was still dynamic — which stopped being true too.
    var detail: String {
        switch self {
        case .static:
            return "One file to copy to any Mac. It depends only on what ships with macOS (/usr/lib, /System) — the Swift runtime is part of the OS — and libgit2 is linked in."
        case .dynamic:
            return "Smaller. libgit2 and its non-system dylibs are copied beside the binary and found through @executable_path, so ship the folder, not just the file."
        }
    }

    /// The description for `target` — under a musl target only static
    /// exists, and it means something stronger than it does on macOS.
    func detail(for target: BuildTarget) -> String {
        guard target.isMusl else { return detail }
        switch self {
        case .static:
            return "Fully static: musl libc, the Swift runtime and Foundation are all inside the binary. `ldd` reports \"not a dynamic executable\"."
        case .dynamic:
            return Self.muslRefusesDynamic
        }
    }

    /// Why the Dynamic choice is disabled for a Linux target. The CLI
    /// refuses `--dynamic` with a musl target (GitLab #454): the Static
    /// Linux SDK has no shared libraries to bundle.
    static let muslRefusesDynamic =
        "A fully static Linux target has no dynamic mode — the Static Linux SDK ships archives only, and `aro build` refuses --dynamic with it."
}

/// One invocation's worth of build settings.
struct BuildOptions: Equatable, Sendable {
    var optimize: Bool = false
    /// The linkage the user chose. Kept as chosen even while a musl
    /// target overrides it, so switching back to Native restores it —
    /// see `effectiveLinkage`.
    var linkage: BuildLinkage = .static
    var target: BuildTarget = .native
    /// `--strip`: drop the symbol table. With a release runtime this is
    /// most of the difference between a large binary and a small one.
    var strip: Bool = false
    /// `--size`: optimise for size rather than speed.
    var size: Bool = false
    /// Whether to sign with `signingIdentity`. Remembered as an
    /// intention; it only takes effect when an identity is configured
    /// and the target is macOS — see `willSign`.
    var sign: Bool = false
    /// The SHA-1 of the certificate picked in Settings → Signing
    /// (GitLab #268). `codesign --sign` accepts it, and it is
    /// unambiguous where two certificates share a common name. Not
    /// chosen in the build sheet: the Signing tab is where certificates
    /// are listed, checked for notarisability, and picked.
    var signingIdentity: String = ""

    /// The linkage that is actually passed: static under a musl target,
    /// whatever was chosen otherwise.
    var effectiveLinkage: BuildLinkage {
        target.isMusl ? .static : linkage
    }

    /// Whether Dynamic can be chosen at all for the current target.
    var allowsDynamic: Bool { !target.isMusl }

    /// Whether `--sign` goes on the command line. A Linux binary is not
    /// codesigned — the CLI skips the step for a musl target — so the
    /// flag would only make the echoed command claim something the
    /// build will not do.
    var willSign: Bool {
        sign && !signingIdentity.isEmpty && !target.isMusl
    }

    /// The flags after `aro build <path>`.
    var arguments: [String] {
        var out: [String] = [effectiveLinkage.flag]
        out += target.arguments
        if optimize { out.append("--optimize") }
        if size { out.append("--size") }
        if strip { out.append("--strip") }
        // --sign implies the hardened runtime in the CLI (GitLab #617),
        // so there is no separate flag to pass.
        if willSign { out += ["--sign", signingIdentity] }
        return out
    }

    /// What the console echoes, so the user can run the same thing in
    /// a terminal — which is the whole point of echoing it. Quoted the
    /// way a shell needs: a project folder called "My App" would
    /// otherwise paste as two arguments.
    func commandLine(projectName: String) -> String {
        "$ " + (["aro", "build", projectName] + arguments)
            .map(ShellQuoting.quote).joined(separator: " ")
    }

    /// `aro build --check-toolchain --target <T> <path>`: the tools and
    /// archives a build for the chosen target needs (GitLab #609). The
    /// target is always passed, native included, so the report's header
    /// names what was checked. The path is required by the CLI's
    /// argument parser even though the check does not read it.
    func checkToolchainArguments(projectPath: String) -> [String] {
        ["build", "--check-toolchain", "--target", target.rawValue, projectPath]
    }

    // MARK: - Persistence

    /// The remembered choice, or the defaults on a first build.
    static func remembered() -> BuildOptions {
        let defaults = UserDefaults.standard
        let linkage = defaults.string(forKey: SolaroPrefs.buildLinkage.rawValue)
            .flatMap(BuildLinkage.init(rawValue:)) ?? .static
        let target = defaults.string(forKey: SolaroPrefs.buildTarget.rawValue)
            .flatMap(BuildTarget.init(rawValue:)) ?? .native
        return BuildOptions(
            optimize: Preferences.buildOptimize,
            linkage: linkage,
            target: target,
            strip: Preferences.buildStrip,
            size: Preferences.buildSize,
            sign: Preferences.buildSign,
            signingIdentity: Preferences.signingIdentitySHA1
        )
    }

    /// Store the choices made in the sheet. The signing identity is not
    /// among them — it belongs to the Signing tab, and writing it back
    /// from here could only ever overwrite that tab's choice with a
    /// stale copy of itself.
    func remember() {
        let defaults = UserDefaults.standard
        defaults.set(optimize, forKey: SolaroPrefs.buildOptimize.rawValue)
        defaults.set(linkage.rawValue, forKey: SolaroPrefs.buildLinkage.rawValue)
        defaults.set(target.rawValue, forKey: SolaroPrefs.buildTarget.rawValue)
        defaults.set(strip, forKey: SolaroPrefs.buildStrip.rawValue)
        defaults.set(size, forKey: SolaroPrefs.buildSize.rawValue)
        defaults.set(sign, forKey: SolaroPrefs.buildSign.rawValue)
    }
}

/// POSIX shell quoting for an echoed command line.
enum ShellQuoting {
    /// Characters that never need quoting. Deliberately conservative:
    /// quoting something that did not need it costs two characters,
    /// and not quoting something that did breaks the paste.
    private static let safe = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=:@%+,"
    )

    static func quote(_ word: String) -> String {
        if word.isEmpty { return "''" }
        if word.unicodeScalars.allSatisfy(safe.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
