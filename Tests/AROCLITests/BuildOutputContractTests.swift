// ============================================================
// BuildOutputContractTests.swift
// ARO CLI — the binary `aro build` produces, inspected (GitLab #620)
// ============================================================
//
// Every other linking test asserts flag plumbing: which arguments a pure
// function returns. None of them would have caught the rpath leak (#602),
// the stale `--dynamic` bundle (#604) or the `dlsym` route dispatch (#607),
// because each of those was a property of the *output*. These build a real
// program with the real `aro` and look at what came out:
//
// - its dynamic dependencies are within the platform's contract
//   (ARO-0093: system libraries only on macOS; the glibc remainder on Linux;
//   nothing at all for the musl target);
// - it carries no absolute search path into the build machine;
// - it runs with a scrubbed environment.
//
// They need `aro`, the runtime archive and LLVM, and skip — rather than
// fail — on a machine without them, so `swift test` stays usable anywhere.

import Foundation
import Testing

@Suite("aro build output contract (GitLab #620)", .serialized)
struct BuildOutputContractTests {

    // MARK: - Harness

    private static func projectRoot() -> URL? {
        var root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path) {
            let parent = root.deletingLastPathComponent()
            if parent == root { return nil }
            root = parent
        }
        return root
    }

    private static func aroBinary() -> URL? {
        guard let root = projectRoot() else { return nil }
        for candidate in [".build/debug/aro", ".build/release/aro"] {
            let path = root.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: path.path) { return path }
        }
        return nil
    }

    @discardableResult
    private static func run(_ executable: String, _ arguments: [String],
                            environment: [String: String]? = nil,
                            cwd: URL? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let cwd { process.currentDirectoryURL = cwd }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Whether `aro build --check-toolchain` says a build for `target` can
    /// work here. The check is the same code the build uses, so a skip here
    /// is the build's own answer.
    private static func toolchainReady(_ aro: URL, target: String) -> Bool {
        guard let result = try? run(aro.path, ["build", "--check-toolchain", "--target", target, "."]) else {
            return false
        }
        return result.status == 0
    }

    private static func makeApplication() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-620-\(UUID().uuidString)")
            .appendingPathComponent("ContractApp")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
            (Application-Start: Contract App) {
                Log "contract ok" to the <console>.
                Return an <OK: status> for the <startup>.
            }
            """.write(to: dir.appendingPathComponent("main.aro"), atomically: true, encoding: .utf8)
        return dir
    }

    // MARK: - Native target

    @Test("The default build depends on nothing outside the platform contract and runs scrubbed")
    func nativeBuildKeepsTheContract() throws {
        guard let aro = Self.aroBinary(), Self.toolchainReady(aro, target: "native") else { return }
        let app = try Self.makeApplication()
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        let build = try Self.run(aro.path, ["build", app.path])
        #expect(build.status == 0, "aro build failed:\n\(build.output)")
        let binary = app.appendingPathComponent("ContractApp")
        guard FileManager.default.fileExists(atPath: binary.path) else { return }

        #if os(macOS)
        let deps = try Self.run("/usr/bin/otool", ["-L", binary.path]).output
            .split(separator: "\n").dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces).components(separatedBy: " (").first ?? "" }
        // `@rpath/libswift…` is the toolchain's back-deployment shims, resolved
        // through the one rpath the contract permits, `/usr/lib/swift` (checked
        // below) — an OS directory, so still a system dependency.
        let foreign = deps.filter {
            !$0.isEmpty && !$0.hasPrefix("/usr/lib/") && !$0.hasPrefix("/System/")
                && !$0.hasPrefix("@rpath/libswift")
        }
        let libgit2Static = Self.toolchainReadyLibgit2(aro)
        if libgit2Static {
            #expect(foreign.isEmpty, "non-system dependencies: \(foreign)")
        } else {
            #expect(foreign.allSatisfy { $0.contains("libgit2") }, "non-system dependencies: \(foreign)")
        }

        let loadCommands = try Self.run("/usr/bin/otool", ["-l", binary.path]).output
        let rpaths = loadCommands.components(separatedBy: "cmd LC_RPATH").dropFirst().compactMap { block -> String? in
            guard let line = block.split(separator: "\n").first(where: { $0.contains(" path ") }) else { return nil }
            return line.trimmingCharacters(in: .whitespaces).components(separatedBy: " ").dropFirst().first
        }
        #expect(rpaths.allSatisfy { $0 == "/usr/lib/swift" }, "absolute rpaths: \(rpaths)")
        #elseif os(Linux)
        let dynamic = try Self.run("/usr/bin/readelf", ["-d", binary.path]).output
        #expect(!dynamic.contains("RPATH") && !dynamic.contains("RUNPATH"),
                "a --static binary carries a search path:\n\(dynamic)")
        let needed = dynamic.split(separator: "\n").filter { $0.contains("(NEEDED)") }
        #expect(!needed.contains { $0.contains("libswift") || $0.contains("libFoundation") },
                "Swift or Foundation linked dynamically: \(needed)")
        #endif

        let result = try Self.run(binary.path, [], environment: ["PATH": "/usr/bin:/bin"], cwd: app)
        #expect(result.status == 0)
        #expect(result.output.contains("contract ok"))
    }

    private static func toolchainReadyLibgit2(_ aro: URL) -> Bool {
        guard let report = try? run(aro.path, ["build", "--check-toolchain", "."]).output else { return false }
        return report.contains("✓ libgit2.a")
    }

    // MARK: - musl target

    @Test("--target linux-musl produces a binary with no dynamic section at all")
    func muslBuildIsFullyStatic() throws {
        guard let aro = Self.aroBinary(), Self.toolchainReady(aro, target: "linux-musl") else { return }
        let app = try Self.makeApplication()
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        let build = try Self.run(aro.path, ["build", app.path, "--target", "linux-musl"])
        #expect(build.status == 0, "aro build --target linux-musl failed:\n\(build.output)")
        let binary = app.appendingPathComponent("ContractApp")
        guard FileManager.default.fileExists(atPath: binary.path) else { return }

        // ELF, statically linked: no PT_INTERP, no PT_DYNAMIC. Read from the
        // file itself so the check works on any host, including a macOS
        // cross build.
        let data = try Data(contentsOf: binary)
        #expect(data.prefix(4) == Data([0x7F, 0x45, 0x4C, 0x46]), "not an ELF file")
        #expect(Self.elfProgramHeaderTypes(data).allSatisfy { $0 != 2 && $0 != 3 },
                "the binary has a dynamic section or an interpreter")

        #if os(Linux)
        let result = try Self.run(binary.path, [], environment: [:], cwd: app)
        #expect(result.output.contains("contract ok"))
        #endif
    }

    /// `p_type` of every program header in a 64-bit little-endian ELF file
    /// (2 = PT_DYNAMIC, 3 = PT_INTERP).
    static func elfProgramHeaderTypes(_ data: Data) -> [UInt32] {
        func read<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
            data.subdata(in: offset..<(offset + MemoryLayout<T>.size))
                .withUnsafeBytes { $0.loadUnaligned(as: T.self) }
        }
        guard data.count > 64, data[4] == 2, data[5] == 1 else { return [] }
        let phoff = Int(read(0x20, UInt64.self))
        let phentsize = Int(read(0x36, UInt16.self))
        let phnum = Int(read(0x38, UInt16.self))
        return (0..<phnum).compactMap { index in
            let offset = phoff + index * phentsize
            guard offset + 4 <= data.count else { return nil }
            return read(offset, UInt32.self)
        }
    }
}
