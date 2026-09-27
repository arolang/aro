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

    /// Write `text` to standard error, verbatim. Supply your own newline, as
    /// the `FileHandle` idiom does.
    ///
    /// Writes to **file descriptor 2** rather than through `stderr`. The
    /// `FILE *stderr` global is a `var` in Glibc's Swift overlay, so Swift 6
    /// rejects touching it from anywhere concurrency-checked — "reference to
    /// var 'stderr' is not concurrency-safe because it involves shared
    /// mutable state" — and that is a Linux-only error, invisible on Darwin
    /// where it is a `let`.
    ///
    /// `write(2)` also needs no flush: it is a syscall, not a buffered
    /// stream, so a warning cannot be sitting in a buffer when the process
    /// dies — which is precisely when a warning matters.
    ///
    /// Partial writes are looped over. A short `write` on a small buffer is
    /// unlikely, and dropping the tail of a diagnostic because it was
    /// unlikely is the kind of thing that wastes an afternoon later.
    public static func write(_ text: String) {
        var bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { buffer in
                #if canImport(Glibc) || canImport(Musl) || canImport(Darwin)
                return unistd_write(2, buffer.baseAddress, buffer.count)
                #else
                return -1
                #endif
            }
            if written <= 0 { break }
            offset += written
        }
    }

    /// `write(2)`, named so the call above is not shadowed by
    /// `AROStandardError.write(_:)` itself.
    private static func unistd_write(
        _ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int
    ) -> Int {
        #if canImport(Darwin)
        return Darwin.write(fd, buffer, count)
        #elseif canImport(Glibc)
        return Glibc.write(fd, buffer, count)
        #elseif canImport(Musl)
        return Musl.write(fd, buffer, count)
        #else
        return -1
        #endif
    }
}
