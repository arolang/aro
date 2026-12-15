// ============================================================
// MacOSDylibBundlerTests.swift
// `--dynamic` on macOS: what is bundled and what is the OS's
// ============================================================

#if os(macOS)
import Foundation
import Testing
@testable import AROCompiler

@Suite("macOS --dynamic bundler: @rpath and weak references")
struct MacOSDylibBundlerTests {

    @Test("otool -L lines carry their weak flag")
    func parsesWeakDependencies() {
        let output = """
        /tmp/sf:
        \t/usr/lib/swift/libswiftCore.dylib (compatibility version 0.0.0, current version 0.0.0)
        \t/opt/homebrew/opt/libgit2/lib/libgit2.1.9.dylib (compatibility version 1.9.0, current version 1.9.7)
        \t@rpath/libswiftCompatibilitySpan.dylib (compatibility version 0.0.0, current version 0.0.0, weak)
        """
        let deps = MacOSDylibBundler.dependencies(fromOtoolOutput: output, of: "/tmp/sf")
        #expect(deps == [
            .init(installName: "/usr/lib/swift/libswiftCore.dylib", weak: false),
            .init(installName: "/opt/homebrew/opt/libgit2/lib/libgit2.1.9.dylib", weak: false),
            .init(installName: "@rpath/libswiftCompatibilitySpan.dylib", weak: true),
        ])
    }

    @Test("otool -l yields the LC_RPATH directories in order")
    func parsesRpaths() {
        let output = """
        Load command 20
                  cmd LC_LOAD_WEAK_DYLIB
              cmdsize 64
                 name @rpath/libswiftCompatibilitySpan.dylib (offset 24)
        Load command 21
                  cmd LC_RPATH
              cmdsize 32
                 path /usr/lib/swift (offset 12)
        Load command 22
                  cmd LC_RPATH
              cmdsize 32
                 path @executable_path (offset 12)
        """
        #expect(MacOSDylibBundler.rpaths(fromOtoolLoadCommands: output) == ["/usr/lib/swift", "@executable_path"])
    }

    // The reported failure: on macOS 26+ the shim is a symlink into the
    // dyld shared cache, so only an lstat-level check sees it.
    @Test("@rpath found through /usr/lib/swift is the OS's, not bundled")
    func systemThroughRpath() {
        let present: Set<String> = ["/usr/lib/swift/libswiftCompatibilitySpan.dylib"]
        #expect(MacOSDylibBundler.isSystemThroughRpath(
            "@rpath/libswiftCompatibilitySpan.dylib",
            rpaths: ["/usr/lib/swift"],
            exists: present.contains))
    }

    @Test("the first rpath that has the library decides, as in dyld")
    func firstRpathWins() {
        let present: Set<String> = ["/opt/homebrew/lib/libfoo.dylib", "/usr/lib/swift/libfoo.dylib"]
        #expect(!MacOSDylibBundler.isSystemThroughRpath(
            "@rpath/libfoo.dylib",
            rpaths: ["/opt/homebrew/lib", "/usr/lib/swift"],
            exists: present.contains))
    }

    @Test("an @rpath library no rpath provides is not called the OS's")
    func notFoundIsNotSystem() {
        #expect(!MacOSDylibBundler.isSystemThroughRpath(
            "@rpath/libmissing.dylib",
            rpaths: ["/usr/lib/swift", "@executable_path"],
            exists: { _ in false }))
    }

    @Test("the real /usr/lib/swift shim is seen on this Mac")
    func realSpanShimIsSystem() throws {
        // Present wherever a Swift 6.2+ toolchain's binaries run natively
        // (macOS 26+); on older systems there is nothing to assert.
        let shim = "/usr/lib/swift/libswiftCompatibilitySpan.dylib"
        guard MacOSDylibBundler.entryExists(shim) else { return }
        #expect(MacOSDylibBundler.isSystemThroughRpath(
            "@rpath/libswiftCompatibilitySpan.dylib", rpaths: ["/usr/lib/swift"]))
    }
}
#endif
