// ============================================================
// MacOSDylibBundler.swift
// AROCompiler — what `--dynamic` means on macOS (GitLab #603)
// ============================================================
//
// On Linux `--dynamic` copies the shared libraries the binary needs next
// to it and links with `rpath=$ORIGIN`, so the directory is the deployment
// unit. On macOS it used to change only which libgit2 was linked: the
// output named `/opt/homebrew/opt/libgit2/lib/libgit2.1.9.dylib` by
// absolute path, so it ran only on a Mac that had Homebrew and that exact
// formula installed.
//
// This gives macOS the same contract. Every dependency outside `/usr/lib`
// and `/System` — libgit2, and whatever libgit2 itself depends on
// (libssh2, OpenSSL, llhttp in Homebrew's build) — is copied beside the
// binary, given an `@executable_path/<name>` install name, and every
// reference to it is rewritten to match. Then the binary and the copies
// are re-signed ad hoc, because `install_name_tool` invalidates the
// linker's signature and arm64 macOS refuses to run an unsigned or
// invalidly signed Mach-O. A `--sign` identity re-signs afterwards, as
// the last step (GitLab #617).
//
// An `@rpath/…` reference is resolved the way dyld resolves it: through
// the `LC_RPATH` entries of the file that references it and of the
// executable. Every binary `aro build` writes carries `/usr/lib/swift`
// there (ARO-0093 §macOS) because the toolchain references its
// back-deployment shims — `libswiftCompatibilitySpan.dylib` — as
// `@rpath/…`. Found through that entry, the shim is the OS's and stays
// where it is. It cannot be found by looking at the disk: on macOS 26
// `/usr/lib/swift/libswiftCompatibilitySpan.dylib` is a symlink to
// `libswiftCore.dylib`, which lives only in the dyld shared cache, so
// `fileExists` follows the link to nothing. That is what made every
// `--dynamic` build on such a Mac fail with "cannot find
// @rpath/libswiftCompatibilitySpan.dylib".

#if os(macOS)
import Foundation
import MachO   // _dyld_shared_cache_contains_path

public enum MacOSDylibBundler {

    /// Whether `path` is part of the OS and therefore needs no bundling.
    public static func isSystemLibrary(_ path: String) -> Bool {
        path.hasPrefix("/usr/lib/") || path.hasPrefix("/System/")
    }

    /// One load command naming a dylib.
    struct Dependency: Equatable {
        let installName: String
        /// `LC_LOAD_WEAK_DYLIB`: dyld launches the binary without it.
        let weak: Bool
    }

    /// `otool -L` output → the dependency install names, without the
    /// file's own id line.
    static func dependencies(fromOtoolOutput output: String, of file: String) -> [Dependency] {
        var result: [Dependency] = []
        for (index, raw) in output.split(separator: "\n").enumerated() {
            if index == 0 { continue }                      // "<file>:"
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let paren = line.range(of: " (compatibility") ?? line.range(of: " (") else { continue }
            let name = String(line[..<paren.lowerBound])
            if !name.isEmpty {
                result.append(Dependency(installName: name, weak: line.hasSuffix(", weak)")))
            }
        }
        return result
    }

    /// `otool -l` output → the `LC_RPATH` directories, in load-command
    /// order, which is the order dyld searches them in.
    static func rpaths(fromOtoolLoadCommands output: String) -> [String] {
        var result: [String] = []
        var inRpath = false
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("cmd ") {
                inRpath = (line == "cmd LC_RPATH")
            } else if inRpath, line.hasPrefix("path ") {
                var path = String(line.dropFirst("path ".count))
                if let offset = path.range(of: " (offset ", options: .backwards) {
                    path = String(path[..<offset.lowerBound])
                }
                result.append(path)
                inRpath = false
            }
        }
        return result
    }

    /// Whether `installName`, an `@rpath/…` reference, is found through a
    /// system `LC_RPATH` entry ahead of any other — the OS's copy, which
    /// dyld loads and the bundle must not replace.
    ///
    /// `exists` is asked about each candidate; it must not follow
    /// symlinks, since the system copy is typically a link into the dyld
    /// shared cache (see the header).
    static func isSystemThroughRpath(
        _ installName: String,
        rpaths: [String],
        exists: (String) -> Bool = MacOSDylibBundler.entryExists
    ) -> Bool {
        guard installName.hasPrefix("@rpath/") else { return false }
        let rest = String(installName.dropFirst("@rpath/".count))
        for dir in rpaths where !dir.hasPrefix("@") {
            let candidate = "\(dir)/\(rest)"
            if exists(candidate) {
                return isSystemLibrary(candidate)
            }
        }
        return false
    }

    /// The directory entry exists — a file, or a symlink whether or not
    /// its target is on disk — or dyld's shared cache holds the path.
    static func entryExists(_ path: String) -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        return _dyld_shared_cache_contains_path(path)
    }

    /// Bundle every non-system dependency of `binary` into `directory`.
    /// Returns the file names copied.
    @discardableResult
    public static func bundle(binary: String, into directory: String, verbose: Bool = false) throws -> [String] {
        var copied: [String: String] = [:]   // original path → bundled file name
        var queue: [String] = [binary]
        var processed = Set<String>()
        // dyld searches the referencing image's rpaths, then the
        // executable's.
        let binaryRpaths = rpaths(fromOtoolLoadCommands: try run("/usr/bin/otool", ["-l", binary]))

        while let file = queue.first {
            queue.removeFirst()
            guard processed.insert(file).inserted else { continue }
            let deps = dependencies(fromOtoolOutput: try run("/usr/bin/otool", ["-L", file]), of: file)
            let searchPaths = file == binary
                ? binaryRpaths
                : rpaths(fromOtoolLoadCommands: try run("/usr/bin/otool", ["-l", file])) + binaryRpaths
            var changes: [String] = []
            for entry in deps {
                let dep = entry.installName
                if isSystemLibrary(dep) || dep.hasPrefix("@executable_path/") { continue }
                if isSystemThroughRpath(dep, rpaths: searchPaths) {
                    if verbose {
                        FileHandle.standardError.write(Data("  system \(dep) (through LC_RPATH)\n".utf8))
                    }
                    continue
                }
                guard let source = resolve(dep, loader: file) else {
                    // A weak reference dyld may leave unloaded: the binary
                    // runs without it, so there is nothing to ship.
                    if entry.weak {
                        if verbose {
                            FileHandle.standardError.write(Data("  skipped weak \(dep) (not found)\n".utf8))
                        }
                        continue
                    }
                    throw BundleError.unresolved(dep, file)
                }
                let name = URL(fileURLWithPath: source).lastPathComponent
                if copied[source] == nil {
                    let target = "\(directory)/\(name)"
                    if FileManager.default.fileExists(atPath: target) {
                        try FileManager.default.removeItem(atPath: target)
                    }
                    try FileManager.default.copyItem(atPath: source, toPath: target)
                    // Homebrew installs dylibs read-only; install_name_tool
                    // needs to write the copy.
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target)
                    _ = try run("/usr/bin/install_name_tool", ["-id", "@executable_path/\(name)", target])
                    copied[source] = name
                    queue.append(target)
                    if verbose {
                        FileHandle.standardError.write(Data("  bundled \(name) (from \(source))\n".utf8))
                    }
                }
                changes += ["-change", dep, "@executable_path/\(copied[source]!)"]
            }
            if !changes.isEmpty {
                _ = try run("/usr/bin/install_name_tool", changes + [file])
            }
        }

        // install_name_tool invalidated every signature it touched.
        for name in copied.values {
            _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", "\(directory)/\(name)"])
        }
        if !copied.isEmpty {
            _ = try run("/usr/bin/codesign", ["--force", "--sign", "-", binary])
        }
        return copied.values.sorted()
    }

    /// The file an install name refers to, from the loader's point of view.
    static func resolve(_ installName: String, loader: String) -> String? {
        let fm = FileManager.default
        if installName.hasPrefix("/") {
            return fm.fileExists(atPath: installName)
                ? URL(fileURLWithPath: installName).resolvingSymlinksInPath().path : nil
        }
        let loaderDir = URL(fileURLWithPath: loader).deletingLastPathComponent().path
        for prefix in ["@loader_path/", "@rpath/"] where installName.hasPrefix(prefix) {
            let rest = String(installName.dropFirst(prefix.count))
            // @rpath: the directories Homebrew dylibs use, then the loader's own.
            for dir in [loaderDir, "/opt/homebrew/lib", "/usr/local/lib"] {
                let candidate = "\(dir)/\(rest)"
                if fm.fileExists(atPath: candidate) {
                    return URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
                }
            }
        }
        return nil
    }

    public enum BundleError: Error, CustomStringConvertible {
        case unresolved(String, String)
        case toolFailed(String, Int32, String)

        public var description: String {
            switch self {
            case let .unresolved(dep, file):
                return "--dynamic: cannot find \(dep), which \(file) depends on"
            case let .toolFailed(tool, status, output):
                return "--dynamic: \(tool) failed (\(status)): \(output)"
            }
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw BundleError.toolFailed(URL(fileURLWithPath: tool).lastPathComponent,
                                         process.terminationStatus, output)
        }
        return output
    }
}
#endif
