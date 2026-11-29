// ============================================================
// ModelArtifactTests.swift
// AROAsk — each backend is handed a file it can load (GitLab #940, #939)
// ============================================================
//
// llama-server used to be launched as `--model <dir>/config.json`, the MLX
// entry point, so on Linux — where llama-server is the only local runner —
// `aro ask` could not start a model at all. These tests pin the resolution:
// MLX gets the safetensors repo's config.json, llama-server gets a `.gguf`
// from the GGUF repo, and neither runner is ever offered the other's file.

import Testing
import Foundation
@testable import AROAsk

// Serialized: two tests point HF_HOME at their own temp cache.
@Suite("Model artefact per backend (#940)", .serialized)
struct ModelArtifactTests {

    private let coder = ModelEntry(
        modelId: "ARO-Lang/aro-coder-6bit", primaryFile: "config.json",
        backend: "auto", contextLength: 8192,
        gguf: GGUFArtifact(modelId: "ARO-Lang/aro-coder-gguf", file: "aro-coder-Q6_K.gguf"))

    @Test("MLX resolves to the safetensors repo and its config.json")
    func mlxUsesTheSafetensorsRepo() {
        let a = ModelArtifact.resolve(entry: coder, format: .mlx, environment: [:])
        #expect(a.repo == "ARO-Lang/aro-coder-6bit")
        #expect(a.file == "config.json")
        #expect(a.downloadOnly == nil)
    }

    @Test("GGUF resolves to the GGUF repo, one quantization plus the prompt")
    func ggufUsesTheGGUFRepo() {
        let a = ModelArtifact.resolve(entry: coder, format: .gguf, environment: [:])
        #expect(a.repo == "ARO-Lang/aro-coder-gguf")
        #expect(a.file == "aro-coder-Q6_K.gguf")
        #expect(a.downloadOnly == ["aro-coder-Q6_K.gguf", "aro_system_prompt.txt",
                                   "model_manifest.json"])
    }

    @Test("ARO_ASK_GGUF_FILE picks another quantization")
    func ggufFileOverride() {
        let a = ModelArtifact.resolve(entry: coder, format: .gguf,
                                      environment: ["ARO_ASK_GGUF_FILE": "aro-coder-Q4_K_M.gguf"])
        #expect(a.file == "aro-coder-Q4_K_M.gguf")
        #expect(a.downloadOnly?.contains("aro-coder-Q6_K.gguf") == false)
    }

    @Test("An unknown id in GGUF format leaves the file to be found on disk")
    func unknownModelInGGUF() {
        let e = ModelEntry(modelId: "someone/model-gguf", primaryFile: "config.json",
                           backend: "auto", contextLength: 4096)
        let a = ModelArtifact.resolve(entry: e, format: .gguf, environment: [:])
        #expect(a.repo == "someone/model-gguf")
        #expect(a.file == nil)
    }

    @Test("The embedded manifest names a GGUF for the shipped coder")
    func embeddedManifestHasGGUF() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-model-artifact-\(UUID().uuidString)")
        // The cache directory is passed, not arranged with `setenv("HF_HOME")`,
        // which races other suites' reads of `environ` on Linux (GitLab #916).
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = try ModelManager(format: .gguf, cacheDirectory: home)
        let file = await manager.primaryFileURL(for: "ARO-Lang/aro-coder-6bit")
        #expect(file.lastPathComponent.hasSuffix(".gguf"))
        #expect(file.deletingLastPathComponent().lastPathComponent == "ARO-Lang--aro-coder-gguf")
        let mlx = try ModelManager(format: .mlx, cacheDirectory: home)
        let cfg = await mlx.primaryFileURL(for: "ARO-Lang/aro-coder-6bit")
        #expect(cfg.lastPathComponent == "config.json")
    }

    @Test("An unnamed GGUF is the one on disk")
    func findsTheGGUFOnDisk() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-model-artifact-\(UUID().uuidString)")
        let dir = home.appendingPathComponent("local--candidate")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent("candidate-Q6_K.gguf"))
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = try ModelManager(format: .gguf, cacheDirectory: home)
        let file = await manager.primaryFileURL(for: "local/candidate")
        #expect(file.lastPathComponent == "candidate-Q6_K.gguf")
        #expect(await manager.isInstalled("local/candidate"))
    }

    @Test("HF_HOME moves the model cache; unset or empty keeps the default")
    func hfHomeMovesTheCache() {
        #expect(ModelManager.defaultCacheDirectory(environment: ["HF_HOME": "/tmp/hf"]).path == "/tmp/hf")
        #expect(ModelManager.defaultCacheDirectory(environment: [:]).path.hasSuffix(".cache/aro/ask"))
        #expect(ModelManager.defaultCacheDirectory(environment: ["HF_HOME": ""]).path.hasSuffix(".cache/aro/ask"))
    }

    @Test("ARO_ASK_FORMAT overrides the platform's format")
    func formatOverride() {
        #expect(ModelFormat.preferred(environment: ["ARO_ASK_FORMAT": "gguf"]) == .gguf)
        #expect(ModelFormat.preferred(environment: ["ARO_ASK_FORMAT": "MLX"]) == .mlx)
    }

    @Test("llama-server refuses a config.json instead of failing to start")
    func llamaRefusesConfigJSON() {
        #expect(throws: LMBackendError.self) {
            _ = try LlamaCppBackend(modelIdentifier: "x",
                                    modelPath: URL(fileURLWithPath: "/tmp/m/config.json"),
                                    runnerBinary: "/usr/bin/true")
        }
    }

    @Test("llama-server command line: GPU offload, prefix reuse, optional draft")
    func llamaArguments() {
        let model = URL(fileURLWithPath: "/m/aro-coder-Q6_K.gguf")
        let plain = LlamaCppBackend.arguments(model: model, port: 9000, draft: nil)
        #expect(plain.starts(with: ["--model", "/m/aro-coder-Q6_K.gguf"]))
        #expect(plain.contains("-ngl"))
        #expect(plain.contains("--cache-reuse"))
        #expect(!plain.contains("--model-draft"))
        let draft = DraftModelConfig(path: URL(fileURLWithPath: "/m/draft.gguf"), numDraftTokens: 4)
        let spec = LlamaCppBackend.arguments(model: model, port: 9000, draft: draft)
        let i = spec.firstIndex(of: "--model-draft")
        #expect(i != nil && spec[i! + 1] == "/m/draft.gguf")
        // Removed from current llama-server; passing it would stop the launch.
        #expect(!spec.contains("--draft-max"))
    }
}

@Suite("llama-server provisioning finds a binary release (#940)")
struct LlamaServerProvisionerTests {

    private func asset(_ name: String) -> [String: Any] {
        ["name": name, "browser_download_url": "https://example.invalid/\(name)", "size": 1]
    }

    @Test("A source-only release is skipped; ubuntu builds match on Linux patterns")
    func skipsSourceOnlyReleases() {
        let releases: [[String: Any]] = [
            ["tag_name": "v0.8.0", "assets": [asset("llama.cpp-v0.8.0.tar.gz")]],
            ["tag_name": "b12017", "assets": [
                asset("cudart-llama-b12017-bin-ubuntu-cuda-12.8-x64.tar.gz"),
                asset("llama-b12017-bin-ubuntu-cuda-12.8-x64.tar.gz"),
                asset("llama-b12017-bin-ubuntu-x64.tar.gz"),
                asset("llama-b12017-bin-macos-arm64.tar.gz"),
            ]],
        ]
        let cpu = LlamaServerProvisioner.selectAsset(releases: releases,
                                                     patterns: ["ubuntu-x64", "linux-x64"])
        #expect(cpu?.name == "llama-b12017-bin-ubuntu-x64.tar.gz")
        let cuda = LlamaServerProvisioner.selectAsset(
            releases: releases, patterns: ["ubuntu-cuda-12.8-x64", "ubuntu-x64"])
        #expect(cuda?.name == "llama-b12017-bin-ubuntu-cuda-12.8-x64.tar.gz")
        let mac = LlamaServerProvisioner.selectAsset(releases: releases, patterns: ["macos-arm64"])
        #expect(mac?.name == "llama-b12017-bin-macos-arm64.tar.gz")
        #expect(LlamaServerProvisioner.selectAsset(releases: releases, patterns: ["win-x64"]) == nil)
    }
}

@Suite("Draft model is opt-in and format-checked (#939)")
struct DraftModelConfigTests {

    @Test("No environment, no draft")
    func offByDefault() {
        #expect(DraftModelConfig.fromEnvironment(format: .mlx, environment: [:], warn: { _ in }) == nil)
        #expect(DraftModelConfig.fromEnvironment(format: .gguf, environment: [:], warn: { _ in }) == nil)
    }

    @Test("A draft in the other backend's format is ignored with a warning")
    func formatMismatch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aro-draft-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let gguf = dir.appendingPathComponent("draft.gguf")
        try Data().write(to: gguf)

        var warnings: [String] = []
        #expect(DraftModelConfig.fromEnvironment(
            format: .mlx, environment: ["ARO_ASK_DRAFT_MODEL": gguf.path],
            warn: { warnings.append($0) }) == nil)
        #expect(DraftModelConfig.fromEnvironment(
            format: .gguf, environment: ["ARO_ASK_DRAFT_MODEL": dir.path],
            warn: { warnings.append($0) }) == nil)
        #expect(warnings.count == 2)

        let ok = DraftModelConfig.fromEnvironment(
            format: .gguf,
            environment: ["ARO_ASK_DRAFT_MODEL": gguf.path, "ARO_ASK_NUM_DRAFT": "5"],
            warn: { _ in })
        #expect(ok?.numDraftTokens == 5)
        let mlx = DraftModelConfig.fromEnvironment(
            format: .mlx,
            environment: ["ARO_ASK_DRAFT_MODEL": dir.appendingPathComponent("config.json").path],
            warn: { _ in })
        // config.json names the directory; the directory exists. Compared as
        // paths: corelibs Foundation gives a directory URL a trailing slash
        // where Darwin does not, so URL equality failed on Linux only.
        func normalized(_ url: URL?) -> String? {
            url.map { String($0.standardizedFileURL.path.reversed().drop { $0 == "/" }.reversed()) }
        }
        #expect(normalized(mlx?.path) == normalized(dir))
    }

    @Test("Draft length is clamped")
    func clamped() {
        #expect(DraftModelConfig(path: URL(fileURLWithPath: "/x"), numDraftTokens: 0).numDraftTokens == 1)
        #expect(DraftModelConfig(path: URL(fileURLWithPath: "/x"), numDraftTokens: 99).numDraftTokens == 16)
    }
}
