// ============================================================
// RuntimeEnvironment.swift
// ARO Runtime — process environment, read once
// GitLab #705, GitLab #916
// ============================================================
//
// `ProcessInfo.processInfo.environment` is not a lookup. It builds a fresh
// `[String: String]` from `environ` on every access, on both Darwin and Linux,
// so a subscript in a hot path copies the whole environment to answer one
// question. The runtime was doing that per statement (the deferral policy) and
// per event (the debug logging), which is tens of microseconds of pure copying
// at execution rate.
//
// These are switches set before the process starts. Nothing in ARO changes
// them at run time, and a program that could would have bigger problems than
// this cache — so they are read once, lazily, on first use.
//
// The variables a *program* reads — `Require … from the <environment>`,
// `<env: NAME>`, the `env` system object — go through `programValue` and
// `programVariables` instead. They still read the live process environment
// (whether that should become a start-up snapshot is a language decision,
// ARO-0001, and GitLab #916 option 2), but they consult an in-process overlay
// first. The overlay exists so tests can give a program an environment
// without calling `setenv`: glibc's `environ` has no lock, `setenv` reallocates
// it, and a parallel test suite reading it from another thread segfaulted the
// whole test process on Linux (GitLab #916). The overlay is guarded by its own
// lock and is empty in every real run.

import Foundation

public enum RuntimeEnvironment {

    /// `ARO_DEBUG` — extra diagnostic logging on the event paths.
    public static let isDebug: Bool =
        ProcessInfo.processInfo.environment["ARO_DEBUG"] != nil

    /// Read a variable that genuinely may change, or that is read once anyway.
    ///
    /// Here so a caller does not have to decide between this type and
    /// `ProcessInfo` — and so `grep ProcessInfo.*environment` keeps finding
    /// only the cold paths.
    public static func value(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name]
    }

    // MARK: - What a program sees

    private static let overlayLock = NSLock()
    nonisolated(unsafe) private static var overlay: [String: String] = [:]

    /// One environment variable as an ARO program sees it: the overlay's value
    /// if it has one, otherwise the live process environment's.
    public static func programValue(_ name: String) -> String? {
        overlayLock.lock()
        let overridden = overlay[name]
        overlayLock.unlock()
        if let overridden { return overridden }
        return ProcessInfo.processInfo.environment[name]
    }

    /// The whole environment as an ARO program sees it (`Read … from the <env>`).
    public static func programVariables() -> [String: String] {
        overlayLock.lock()
        let current = overlay
        overlayLock.unlock()
        return ProcessInfo.processInfo.environment.merging(current) { _, overlaid in overlaid }
    }

    /// Run `body` with `variables` visible to programs as environment
    /// variables, without touching the process environment.
    ///
    /// The overlay is process-wide — the readers run on GCD threads and in
    /// compiled-mode C entry points, where a task-local would not reach — so
    /// callers running in parallel must use names of their own. Each name is
    /// restored to whatever the overlay held before, on every exit path.
    static func withProgramVariables<T>(
        _ variables: [String: String],
        _ body: () async throws -> T
    ) async rethrows -> T {
        let previous = install(variables)
        defer { restore(previous) }
        return try await body()
    }

    /// Synchronous form of `withProgramVariables(_:_:)`.
    static func withProgramVariables<T>(
        _ variables: [String: String],
        _ body: () throws -> T
    ) rethrows -> T {
        let previous = install(variables)
        defer { restore(previous) }
        return try body()
    }

    private static func install(_ variables: [String: String]) -> [String: String?] {
        overlayLock.lock()
        defer { overlayLock.unlock() }
        var previous: [String: String?] = [:]
        for (name, value) in variables {
            previous[name] = overlay[name]
            overlay[name] = value
        }
        return previous
    }

    private static func restore(_ previous: [String: String?]) {
        overlayLock.lock()
        defer { overlayLock.unlock() }
        for (name, value) in previous {
            overlay[name] = value
        }
    }
}
