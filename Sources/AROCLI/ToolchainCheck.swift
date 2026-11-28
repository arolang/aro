// ============================================================
// ToolchainCheck.swift
// ARO CLI — `aro build --check-toolchain` (GitLab #609)
// ============================================================
//
// `aro build` shells out to LLVM and a linker, and links archives that
// have to exist for the target being built. When one is missing the
// failure arrives as whatever the first tool to trip over it prints. This
// lists everything a build for the chosen target needs, where each piece
// was found, and what to do about the ones that were not — before a build
// is attempted.

#if !os(Windows)
import Foundation
import AROToolchain
import AROCompiler

enum ToolchainCheck {

    struct Item {
        let name: String
        let found: String?
        let fix: String
        /// A missing item that still lets the build succeed, with a
        /// weaker result (a dynamic libgit2, say).
        var optional = false
    }

    /// Print the report for `target`; true when nothing required is missing.
    static func run(target: BuildTarget) -> Bool {
        let items = target.isMusl ? muslItems(target) : nativeItems()
        print("aro build toolchain for target '\(target.rawValue)':")
        var ok = true
        for item in items {
            if let found = item.found {
                print("  ✓ \(item.name): \(found)")
            } else {
                print("  \(item.optional ? "!" : "✗") \(item.name): not found — \(item.fix)")
                if !item.optional { ok = false }
            }
        }
        print(ok ? "Ready." : "Missing pieces above; a build for this target would fail.")
        return ok
    }

    private static func nativeItems() -> [Item] {
        let runtime = CompilationStrategy.findARORuntimeLibrary()
        var items: [Item] = []
        #if os(macOS)
        items.append(Item(name: "clang (object emission and link)",
                          found: FileManager.default.isExecutableFile(atPath: "/usr/bin/clang") ? "/usr/bin/clang" : nil,
                          fix: "xcode-select --install"))
        #else
        items.append(Item(name: "llc", found: Toolchain.find("llc"), fix: "apt-get install llvm-20"))
        items.append(Item(name: "clang (link)", found: Toolchain.find("clang"), fix: "apt-get install clang-20"))
        #endif
        items.append(Item(name: "libARORuntime.a", found: runtime,
                          fix: "swift build --product ARORuntime, or set ARO_LIB_PATH"))
        let swiftLib = runtime.flatMap { CCompiler(runtimeLibraryPath: $0).getSwiftLibPath() }
        items.append(Item(name: "Swift runtime libraries", found: swiftLib,
                          fix: "install a Swift toolchain, or set SWIFT_LIB_PATH"))
        let libgit2: String?
        switch Libgit2Locator.resolve(
            linkMode: .staticLink,
            searchRoots: Libgit2Locator.toolchainRoots(runtimeLibraryPath: runtime)) {
        case let .staticArchive(_, archive, _, _): libgit2 = archive
        case .dynamicLibrary: libgit2 = nil
        }
        items.append(Item(name: "libgit2.a (static)", found: libgit2,
                          fix: "Scripts/build-static-libgit2.sh; without it the binary depends on the host's libgit2",
                          optional: true))
        return items
    }

    private static func muslItems(_ target: BuildTarget) -> [Item] {
        let triple = target.triple ?? ""
        let arch = target.architecture ?? ""
        let runtime = CompilationStrategy.findMuslRuntimeLibrary(triple: triple)
        let sdk = StaticLinuxSDK.locate(triple: triple, executablePath: CommandLine.arguments.first)
        let linker = try? CCompiler.muslLinker()
        let libgit2: String?
        if case let .staticArchive(_, archive, _, _)? = Libgit2Locator.resolveMusl(
            architecture: arch,
            searchRoots: Libgit2Locator.toolchainRoots(runtimeLibraryPath: runtime)
                + [FileManager.default.currentDirectoryPath]) {
            libgit2 = archive
        } else {
            libgit2 = nil
        }
        return [
            Item(name: "llc", found: Toolchain.find("llc"),
                 fix: "install LLVM 20 (brew install llvm@20 / apt-get install llvm-20)"),
            Item(name: "clang (link driver)", found: CCompiler.muslClang(),
                 fix: "install clang, or set ARO_MUSL_CC"),
            Item(name: "ld.lld", found: linker.map { $0.ldPath ?? "beside \($0.clang)" },
                 fix: "brew install lld / apt-get install lld, or set ARO_LLD"),
            Item(name: "Static Linux SDK (\(triple))", found: sdk?.sysroot,
                 fix: StaticLinuxSDK.installCommand(swiftVersion: StaticLinuxSDK.suggestedSwiftVersion(
                    host: SwiftRuntimeVersionGuard.hostToolchainVersion()))),
            Item(name: "libARORuntime.a (musl)", found: runtime,
                 fix: "swift build -c release --swift-sdk \(triple) --product ARORuntime, or set ARO_MUSL_LIB_PATH"),
            Item(name: "libgit2.a (musl)", found: libgit2,
                 fix: "Scripts/build-static-libgit2.sh --musl --arch \(arch), or set \(Libgit2Locator.muslOverrideEnvVar)"),
        ]
    }
}
#endif
