// ============================================================
// WindowsCRTTests.swift
// AROCompiler — static vs DLL CRT on Windows (GitLab #461)
// ============================================================
//
// `aro build --static` promises one self-contained file, and on
// Windows it linked the DLL C runtime regardless — so the `.exe`
// needed the Visual C++ redistributable on the target, a
// dependency that is invisible until the first machine without it.
//
// The rule that matters most here is that the two CRT forms are
// alternatives, never a union. Linking `msvcrt` and `libcmt`
// together is the classic MSVC failure: duplicate symbols if you
// are lucky, and a heap allocated by one runtime and freed by the
// other if you are not.
//
// These run on every platform; the code is a pure function of the
// link mode, which is the reason it was pulled out of the
// `#if os(Windows)` branch where nothing could reach it.

import Testing
@testable import AROCompiler

@Suite("Windows CRT selection (#461)")
struct WindowsCRTTests {

    @Test("--static keeps the DLL CRT while the Swift runtime is DLL-only (#613)")
    func staticModeKeepsDLLCRTWhileRuntimeIsDLL() {
        // `/MT` in an .exe that loads `/MD` Swift DLLs is two CRTs and two
        // heaps at run time. The static CRT is only correct once the Swift
        // runtime itself links statically.
        let libs = WindowsCRT.libraries(linkMode: .staticLink)
        if WindowsCRT.requiresSwiftRuntimeDLLs {
            #expect(libs == WindowsCRT.dynamicCRT)
            #expect(WindowsCRT.staticUnsupportedReason != nil)
        } else {
            #expect(libs == WindowsCRT.staticCRT)
        }
    }

    @Test("The static CRT list is the /MT set, for the day it applies")
    func staticCRTListShape() {
        #expect(WindowsCRT.staticCRT.contains("-llibcmt"))
        #expect(WindowsCRT.staticCRT.contains("-llibucrt"))
        #expect(WindowsCRT.staticCRT.contains("-llibvcruntime"))
    }

    @Test("--dynamic links the DLL CRT")
    func dynamicModeUsesDynamicCRT() {
        let libs = WindowsCRT.libraries(linkMode: .dynamicLink)
        #expect(libs.contains("-lmsvcrt"))
        #expect(libs.contains("-lucrt"))
        #expect(libs.contains("-lvcruntime"))
    }

    @Test("The two CRT forms are never mixed", arguments: [
        CCompiler.LinkMode.staticLink, .dynamicLink,
    ])
    func crtFormsAreNeverMixed(mode: CCompiler.LinkMode) {
        // Duplicate symbols at best; a cross-runtime malloc/free at
        // worst. This is the invariant, not a style preference.
        let libs = WindowsCRT.libraries(linkMode: mode)
        let dynamicOnly = ["-lmsvcrt", "-lucrt", "-lvcruntime"]
        let staticOnly = ["-llibcmt", "-llibucrt", "-llibvcruntime"]
        let hasDynamic = dynamicOnly.contains { libs.contains($0) }
        let hasStatic = staticOnly.contains { libs.contains($0) }
        #expect(hasDynamic != hasStatic)
    }

    @Test("Both modes keep the name-mapping shims", arguments: [
        CCompiler.LinkMode.staticLink, .dynamicLink,
    ])
    func nameMappingShimsAlwaysLinked(mode: CCompiler.LinkMode) {
        // `oldnames` maps strdup → _strdup and friends;
        // `legacy_stdio_definitions` supplies the stdio symbols that
        // moved out of the CRT proper. Neither is CRT-form specific,
        // and dropping either breaks the link in a way that looks
        // like a missing standard function.
        let libs = WindowsCRT.libraries(linkMode: mode)
        #expect(libs.contains("-loldnames"))
        #expect(libs.contains("-llegacy_stdio_definitions"))
    }

    @Test("A Windows .exe still needs the Swift runtime DLLs")
    func swiftRuntimeStillDynamic() {
        // The honest half of #461. The Swift toolchain on Windows
        // ships its runtime as DLLs with no `swift_static` equivalent,
        // so `--static` there does not mean what it means on Linux.
        // ARO-0093 says so; this keeps the claim and the code
        // together, and gives the eventual fix one place to land.
        #expect(WindowsCRT.requiresSwiftRuntimeDLLs)
    }
}
