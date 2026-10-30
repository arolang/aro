// ============================================================
// LlamaServerProvisioner.swift
// AROAsk - auto-downloads llama-server for Linux
// ============================================================
//
// On Linux, `aro ask` needs llama-server (llama.cpp) to run LLM inference.
// This provisioner automatically downloads the correct pre-built binary
// from the llama.cpp GitHub releases on first use.
//
// Cached at ~/.cache/aro/bin/llama-server — subsequent runs are instant.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Downloads and caches `llama-server` from llama.cpp GitHub releases.
public enum LlamaServerProvisioner {

    /// Directory where the binary is cached.
    static var cacheDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache")
            .appendingPathComponent("aro")
            .appendingPathComponent("bin")
    }

    /// Path to the cached llama-server binary.
    static var cachedBinary: URL {
        cacheDir.appendingPathComponent("llama-server")
    }

    /// Return the cached binary path if it exists and is executable.
    public static func cachedBinaryIfExists() -> String? {
        FileManager.default.isExecutableFile(atPath: cachedBinary.path)
            ? cachedBinary.path
            : nil
    }

    /// Offer to download llama-server if not available.
    /// Returns the path to the binary, or nil.
    public static func findOrProvision(
        confirm: @Sendable () async -> Bool
    ) async -> String? {
        // 1. Already on PATH
        if let path = ProcessRunner.which("llama-server") {
            return path
        }

        // 2. In our cache
        if FileManager.default.isExecutableFile(atPath: cachedBinary.path) {
            return cachedBinary.path
        }

        // 3. Offer to download
        FileHandle.standardError.write(Data(
            "\n  llama-server not found. It's required for `aro ask` on Linux.\n".utf8
        ))

        guard await confirm() else {
            return nil
        }

        do {
            try await download()
            return cachedBinary.path
        } catch {
            FileHandle.standardError.write(Data(
                "  Failed to download llama-server: \(error)\n".utf8
            ))
            return nil
        }
    }

    // MARK: - Download

    /// Detect the platform and download the matching llama-server binary.
    private static func download() async throws {
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        // Determine which release asset to download
        let asset = try await resolveAsset()

        FileHandle.standardError.write(Data(
            "  Downloading \(asset.name) (\(formatSize(asset.size)))...\n".utf8
        ))

        // Stream the download to disk with a progress bar
        // instead of slurping ~100MB into memory before writing
        // (#367). On failure the partial file is removed so a
        // retry starts clean rather than reusing corrupt bytes.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-llama-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archivePath = tempDir.appendingPathComponent(asset.name)

        // Linux's swift-corelibs Foundation does not expose
        // `URLSession.bytes(from:)`; fall back to the whole-data
        // download there. On Darwin we stream so memory peaks
        // around 64KB instead of 100MB, with carriage-returned
        // percentage progress on stderr.
        #if canImport(FoundationNetworking)
        FileHandle.standardError.write(Data("  (streaming progress unavailable on this platform; downloading…)\n".utf8))
        let (data, response) = try await URLSession.shared.data(from: asset.url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LMBackendError.invalidResponse("Failed to download llama-server")
        }
        try data.write(to: archivePath)
        FileHandle.standardError.write(Data("  Downloaded \(formatSize(Int64(data.count)))\n".utf8))
        #else
        _ = FileManager.default.createFile(atPath: archivePath.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: archivePath)
        defer { try? outHandle.close() }

        let (bytes, response) = try await URLSession.shared.bytes(from: asset.url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LMBackendError.invalidResponse("Failed to download llama-server")
        }

        let total = response.expectedContentLength
        var downloaded: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var lastReported: Int = -1
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try outHandle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if total > 0 {
                    let pct = Int(Double(downloaded) / Double(total) * 100)
                    if pct != lastReported && pct % 5 == 0 {
                        FileHandle.standardError.write(Data(
                            "\r  \(pct)% (\(formatSize(downloaded)) / \(formatSize(total)))".utf8
                        ))
                        lastReported = pct
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try outHandle.write(contentsOf: buffer)
        }
        FileHandle.standardError.write(Data("\r  100% (\(formatSize(downloaded)))\n".utf8))
        #endif

        // Extract
        let binary: URL
        if asset.name.hasSuffix(".zip") {
            binary = try extractZip(archivePath, to: tempDir)
        } else {
            binary = try extractTarGz(archivePath, to: tempDir)
        }

        // Move to cache — the whole directory, not the binary alone: current
        // releases link llama-server against libllama/libggml* shipped beside
        // it (rpath $ORIGIN / @loader_path), so a lone copy cannot start.
        // `bin/llama-server` is a link into that directory (GitLab #940).
        let fm = FileManager.default
        let installDir = cacheDir.appendingPathComponent("llama.cpp")
        if fm.fileExists(atPath: installDir.path) {
            try fm.removeItem(at: installDir)
        }
        try fm.copyItem(at: binary.deletingLastPathComponent(), to: installDir)
        let installed = installDir.appendingPathComponent(binary.lastPathComponent)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installed.path)
        if (try? fm.destinationOfSymbolicLink(atPath: cachedBinary.path)) != nil
            || fm.fileExists(atPath: cachedBinary.path) {
            try fm.removeItem(at: cachedBinary)
        }
        try fm.createSymbolicLink(at: cachedBinary, withDestinationURL: installed)

        // Verify it runs
        let result = try? ProcessRunner.runAndCapture(
            executable: cachedBinary.path,
            arguments: ["--version"],
            timeout: 5
        )
        let version = result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
        FileHandle.standardError.write(Data(
            "  Installed llama-server (\(version)) at \(cachedBinary.path)\n\n".utf8
        ))
    }

    // MARK: - Release resolution

    struct ReleaseAsset: Equatable {
        let name: String
        let url: URL
        let size: Int64
    }

    /// Recent releases, newest first. Not `/releases/latest`: llama.cpp's
    /// "latest" is a source-only tag (v0.8.0, one asset) while the binaries
    /// ship on the `bNNNNN` builds, so "latest" never had a llama-server to
    /// offer (GitLab #940).
    private static func resolveAsset() async throws -> ReleaseAsset {
        let apiURL = URL(string: "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=15")!
        var request = URLRequest(url: apiURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let releases = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw LMBackendError.downloadFailed("Could not parse GitHub releases API")
        }
        let patterns = assetPatterns()
        guard let asset = selectAsset(releases: releases, patterns: patterns) else {
            throw LMBackendError.downloadFailed(
                "No llama-server release found matching \(patterns). "
                + "Install manually: https://github.com/ggml-org/llama.cpp/releases"
            )
        }
        return asset
    }

    /// The first asset, in release order, whose name carries the most
    /// preferred pattern any release offers. Runtime-only bundles
    /// (`cudart-…`) and the UI tarball are not llama-server.
    static func selectAsset(releases: [[String: Any]], patterns: [String]) -> ReleaseAsset? {
        for release in releases {
            let assets = release["assets"] as? [[String: Any]] ?? []
            for pattern in patterns {
                for asset in assets {
                    guard let name = asset["name"] as? String,
                          name.hasPrefix("llama-"),
                          name.contains("-bin-\(pattern)"),
                          name.hasSuffix(".tar.gz") || name.hasSuffix(".zip"),
                          let urlStr = asset["browser_download_url"] as? String,
                          let url = URL(string: urlStr) else { continue }
                    let size = (asset["size"] as? Int64)
                        ?? (asset["size"] as? Int).map(Int64.init) ?? 0
                    return ReleaseAsset(name: name, url: url, size: size)
                }
            }
        }
        return nil
    }

    /// Asset-name patterns for this platform, most preferred first. Linux
    /// builds are published as `ubuntu-*`; the CUDA ones carry the toolkit
    /// version (`ubuntu-cuda-12.8-x64`), so they are matched by prefix and
    /// architecture rather than by an exact name.
    static func assetPatterns(hasCUDA: Bool = ProcessRunner.which("nvidia-smi") != nil) -> [String] {
        #if os(macOS)
        #if arch(arm64)
        return ["macos-arm64"]
        #else
        return ["macos-x64"]
        #endif
        #else
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x64"
        #endif
        var out: [String] = []
        if hasCUDA {
            out += ["ubuntu-cuda-13.4-\(arch)", "ubuntu-cuda-12.8-\(arch)"]
        }
        out += ["ubuntu-\(arch)", "linux-\(arch)"]
        return out
        #endif
    }

    // MARK: - Archive extraction

    private static func extractZip(_ archive: URL, to dir: URL) throws -> URL {
        let result = try ProcessRunner.runAndCapture(
            executable: "/usr/bin/unzip",
            arguments: ["-o", archive.path, "-d", dir.path],
            timeout: 120
        )
        guard result.exitCode == 0 else {
            throw LMBackendError.downloadFailed("unzip failed: \(result.stderr)")
        }
        return try findBinary(in: dir)
    }

    private static func extractTarGz(_ archive: URL, to dir: URL) throws -> URL {
        let result = try ProcessRunner.runAndCapture(
            executable: "/usr/bin/tar",
            arguments: ["-xzf", archive.path, "-C", dir.path],
            timeout: 120
        )
        guard result.exitCode == 0 else {
            throw LMBackendError.downloadFailed("tar failed: \(result.stderr)")
        }
        return try findBinary(in: dir)
    }

    private static func findBinary(in dir: URL) throws -> URL {
        let fm = FileManager.default
        if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isExecutableKey]) {
            while let item = enumerator.nextObject() as? URL {
                if item.lastPathComponent == "llama-server" {
                    return item
                }
            }
        }
        throw LMBackendError.downloadFailed("llama-server binary not found in extracted archive")
    }

    // MARK: - Helpers

    private static func formatSize(_ bytes: Int64) -> String {
        if bytes > 1_000_000_000 {
            return String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
        }
        return String(format: "%.0f MB", Double(bytes) / 1_000_000)
    }
}

// Add downloadFailed case to ModelManagerError for reuse
extension LMBackendError {
    static func downloadFailed(_ msg: String) -> LMBackendError {
        .invalidResponse("Download failed: \(msg)")
    }
}
