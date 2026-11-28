// ============================================================
// LinkModeDecision.swift
// AROCompiler — what `--static` / `--dynamic` decide (GitLab #450)
// ============================================================
//
// `aro build` links statically by default: one file that runs on a
// machine with nothing installed is the whole point of the command,
// and a default that needs a runtime installed first is a default
// that fails on somebody else's box.
//
// `--dynamic` is the other trade, and it is a real one. The binary
// resolves the Swift runtime and libgit2 from the host at load time,
// which makes it much smaller and much faster to ship — worth having
// when the host already carries those libraries: a container built on
// the ARO runtime image, or a fleet where the toolchain is installed
// once and applications are deployed twenty times a day.
//
// The decision itself is three lines of boolean logic, and it used to
// live inline in the middle of `CompilationStrategy.execute()` where
// nothing could reach it. It is a pure function of two flags and a
// target; it belongs somewhere a test can call it, next to the
// `LinkMode` it produces.

import Foundation

/// A `--static` / `--dynamic` / `--target` combination that cannot be
/// honoured. Both cases are refusals rather than silent preferences:
/// picking one of two contradictory flags would produce a binary the
/// user did not ask for, and they would find out on the target machine.
public enum LinkModeConflict: Error, Equatable, CustomStringConvertible {
    /// Both link flags were passed.
    case bothStaticAndDynamic
    /// `--dynamic` was combined with a target that is static by
    /// definition.
    case dynamicWithStaticTarget(target: BuildTarget)

    public var description: String {
        switch self {
        case .bothStaticAndDynamic:
            return "--static and --dynamic are mutually exclusive."
        case let .dynamicWithStaticTarget(target):
            return "--target \(target.rawValue) produces a fully static binary; "
                + "it cannot be combined with --dynamic."
        }
    }
}

extension CCompiler.LinkMode {

    /// Resolve the link mode from the build flags.
    ///
    /// - `--dynamic` → `.dynamicLink`
    /// - anything else → `.staticLink`, including the no-flag default
    ///
    /// `--target linux-musl` is a fully static link by construction —
    /// the Static Linux SDK ships archives and no shared objects — so
    /// pairing it with `--dynamic` asks for two contradictory things
    /// and the SDK would quietly win (GitLab #454).
    public static func resolve(
        staticRequested: Bool,
        dynamicRequested: Bool,
        target: BuildTarget = .native
    ) throws -> CCompiler.LinkMode {
        if staticRequested && dynamicRequested {
            throw LinkModeConflict.bothStaticAndDynamic
        }
        if dynamicRequested && target.isMusl {
            throw LinkModeConflict.dynamicWithStaticTarget(target: target)
        }
        return dynamicRequested ? .dynamicLink : .staticLink
    }
}
