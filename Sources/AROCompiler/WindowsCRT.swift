// ============================================================
// WindowsCRT.swift
// AROCompiler — static vs DLL C runtime on Windows (GitLab #461)
// ============================================================
//
// MSVC ships the C runtime twice: as import libraries against
// DLLs (`/MD`, the default) and as static archives (`/MT`). The
// DLL form makes the produced `.exe` depend on the Visual C++
// redistributable being installed on the target — a dependency
// that is invisible until the first machine that lacks it.
//
// `aro build --static` already promises "one self-contained file",
// so it should pick the static CRT. It did not; every Windows
// build used the DLL form regardless of the flag.
//
// ## What this does not fix
//
// It does not make Windows binaries fully static, and #461 should
// not be closed as if it did. The Swift runtime on Windows is
// distributed as DLLs — the toolchain has no `swift_static`
// equivalent the way Linux does — so the `.exe` still needs
// swiftCore.dll and its siblings on PATH whichever CRT is linked.
// That half is a toolchain limitation, not a flag we have failed
// to pass, and ARO-0093 says so rather than implying `--static`
// means on Windows what it means on Linux.
//
// The CRT half is still worth taking: it removes one real class of
// deployment failure for a flag already being accepted, and it is
// the part that stays correct when the runtime side becomes
// possible.

import Foundation

/// Which C runtime a Windows link uses.
public enum WindowsCRT {

    /// CRT import libraries for the DLL runtime (`/MD`).
    ///
    /// `oldnames` maps POSIX spellings (`strdup` → `_strdup`) and
    /// `legacy_stdio_definitions` supplies the stdio symbols that
    /// moved out of the CRT proper; both are needed either way.
    public static let dynamicCRT = [
        "-lucrt",                       // Universal CRT
        "-lvcruntime",                  // VC runtime (exceptions, RTTI)
        "-lmsvcrt",                     // startup + CRT entry points
        "-llegacy_stdio_definitions",
        "-loldnames",
    ]

    /// Static CRT archives (`/MT`).
    ///
    /// The names are the same libraries with a `lib` prefix, which is
    /// MSVC's convention for the static variant — `libucrt.lib` rather
    /// than `ucrt.lib`. `libcmt` is the static counterpart of `msvcrt`.
    ///
    /// Mixing the two forms in one link is the classic MSVC error
    /// (duplicate symbols, or a heap allocated by one and freed by the
    /// other), so these are alternatives, never a union.
    public static let staticCRT = [
        "-llibucrt",
        "-llibvcruntime",
        "-llibcmt",
        "-llegacy_stdio_definitions",
        "-loldnames",
    ]

    /// The CRT libraries for a link mode.
    ///
    /// The DLL CRT in **both** modes while the Swift runtime is DLL-only
    /// (GitLab #613). `swiftCore.dll` and its siblings are built `/MD`; an
    /// `.exe` linked `/MT` that loads them carries two CRTs, two heaps and
    /// two sets of stdio state — exactly the mixing the `staticCRT` comment
    /// warns about, moved from link time to run time where it is harder to
    /// see. The static CRT becomes the answer for `--static` on the day the
    /// toolchain ships static Swift archives for Windows, which is when
    /// `requiresSwiftRuntimeDLLs` turns false.
    public static func libraries(linkMode: CCompiler.LinkMode) -> [String] {
        switch linkMode {
        case .staticLink:  return requiresSwiftRuntimeDLLs ? dynamicCRT : staticCRT
        case .dynamicLink: return dynamicCRT
        }
    }

    /// Why `--static` cannot produce a self-contained `.exe`, or nil once
    /// it can. The CLI reports it rather than linking something that
    /// still needs the Swift runtime DLLs and calling it static.
    public static var staticUnsupportedReason: String? {
        guard requiresSwiftRuntimeDLLs else { return nil }
        return "--static is not supported on Windows: the Swift toolchain ships its "
            + "runtime only as DLLs (swiftCore.dll, …), so no .exe can be self-contained. "
            + "Use --dynamic, which copies them beside the .exe."
    }

    /// Whether a `.exe` still needs the Swift runtime DLLs on PATH.
    ///
    /// Always true today, on both link modes. Stated as a function
    /// rather than a comment so ARO-0093's claim and the code agree,
    /// and so the day the toolchain ships static Swift archives for
    /// Windows there is one place to change.
    public static var requiresSwiftRuntimeDLLs: Bool { true }
}
