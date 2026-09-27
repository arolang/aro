// ============================================================
// AROStandardError.swift
// ARORuntime/Compat — a warning on stderr, without Foundation
// ============================================================
//
// CLAUDE.md makes `FileHandle.standardError.write(Data("…".utf8))` the house
// idiom for a warning, and `FileHandle` is not in `FoundationEssentials` —
// it is in the "Hard" bucket this layer's README lists. So every file this
// branch flips to `FoundationEssentials` loses the ability to warn, and
// `main` keeps adding warnings to files that are already flipped.
//
// That is not a hypothetical: `ActionRunner.swift` was flipped when it was
// Essentials-clean, `main` later added a fire-and-forget failure warning to
// it, and the merge compiled on macOS — where `FoundationEssentials` does
// not exist and the `#else` branch imports full Foundation — while failing
// on Linux with `cannot find 'FileHandle' in scope`. The macOS fallback is
// what makes this class of break invisible until CI.
//
// `fputs` to `stderr` needs only libc, works identically under glibc, musl
// and Darwin, and is what `FileHandle.standardError.write` ultimately does.
// Flipped files use this; unflipped ones can keep the Foundation idiom until
// they are flipped.

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#elseif canImport(WinSDK)
import WinSDK
#endif

/// Write to standard error without Foundation.
public enum AROStandardError {

    /// Write `text` to stderr, verbatim. Supply your own newline, as the
    /// `FileHandle` idiom does.
    ///
    /// Flushed immediately: stderr is unbuffered on most platforms but not
    /// guaranteed to be, and a warning that arrives after the crash it was
    /// warning about is not a warning.
    public static func write(_ text: String) {
        fputs(text, stderr)
        fflush(stderr)
    }
}
