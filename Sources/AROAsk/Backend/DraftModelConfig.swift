// ============================================================
// DraftModelConfig.swift
// AROAsk - opt-in speculative decoding with a small draft model (GitLab #939)
// ============================================================
//
// ARO output is unusually regular — a closed verb and preposition set,
// repeated `<…>` noun phrases, `Return an <OK: status> for the <…>.` on the
// last line of nearly every feature set — which is the case speculative
// decoding is built for: a small model proposes a few tokens, the real model
// verifies them in one forward pass, and the output is token-for-token what
// the real model alone would have produced. The speed-up depends on how
// often the draft is right; the quality cannot change.
//
// Off unless asked for. `aro ask --draft-model <path>` (or
// `ARO_ASK_DRAFT_MODEL`) names the draft: an MLX model directory for the
// native backend, a `.gguf` for llama-server. It must share the main model's
// tokenizer — the Train pipeline's draft is Qwen3-0.6B tuned on the same
// mixture as the 8B student (`Train/scripts/draft_model.py`).
// `ARO_ASK_NUM_DRAFT` sets how many tokens it proposes per round.

import Foundation

public struct DraftModelConfig: Sendable, Equatable {
    /// An MLX model directory, or a `.gguf` file.
    public let path: URL
    /// Tokens proposed per verification round.
    public let numDraftTokens: Int

    /// mlx-lm's own default. More is only better while the draft keeps being
    /// right; a rejected token costs the work of every token after it.
    public static let defaultNumDraftTokens = 3

    public init(path: URL, numDraftTokens: Int = DraftModelConfig.defaultNumDraftTokens) {
        self.path = path
        self.numDraftTokens = max(1, min(16, numDraftTokens))
    }

    /// The draft for a backend of `format`, from the environment, or nil.
    ///
    /// A draft in the other backend's format is refused with a warning
    /// rather than passed on: llama-server cannot load an MLX directory and
    /// MLX cannot load a GGUF, and a draft that fails to load must not stop
    /// the main model from answering.
    public static func fromEnvironment(
        format: ModelFormat,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        warn: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    ) -> DraftModelConfig? {
        guard let raw = environment["ARO_ASK_DRAFT_MODEL"], !raw.isEmpty else {
            return nil
        }
        var url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        let n = environment["ARO_ASK_NUM_DRAFT"].flatMap { Int($0) } ?? defaultNumDraftTokens
        let isGGUF = url.pathExtension.lowercased() == "gguf"
        switch format {
        case .gguf:
            guard isGGUF else {
                warn("  draft model ignored: llama-server needs a .gguf draft, got \(url.lastPathComponent)")
                return nil
            }
        case .mlx:
            guard !isGGUF else {
                warn("  draft model ignored: the MLX backend needs a model directory, got a .gguf")
                return nil
            }
            if url.lastPathComponent == "config.json" {
                url = url.deletingLastPathComponent()
            }
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            warn("  draft model ignored: \(url.path) does not exist")
            return nil
        }
        return DraftModelConfig(path: url, numDraftTokens: n)
    }
}
