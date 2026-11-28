// ============================================================
// SamplingSeedTests.swift
// AROAsk — a run that can be sampled again (GitLab #953)
// ============================================================

import Testing
import Foundation
@testable import AROAsk
#if canImport(MLXLMCommon)
import MLX
import MLXLMCommon
#endif

@Suite("Sampling seed (#953)")
struct SamplingSeedTests {

    // MARK: - Flag and environment

    @Test("No flag and no environment variable is no seed")
    func unsetIsNil() throws {
        #expect(try SamplingSeed.resolve(flag: nil, environment: [:]) == nil)
    }

    @Test("The flag is the seed")
    func flagIsTheSeed() throws {
        #expect(try SamplingSeed.resolve(flag: 7, environment: [:]) == 7)
    }

    @Test("ARO_ASK_SEED is the seed when no flag is given")
    func environmentIsTheSeed() throws {
        #expect(try SamplingSeed.resolve(flag: nil, environment: ["ARO_ASK_SEED": "42"]) == 42)
        #expect(try SamplingSeed.resolve(flag: nil, environment: ["ARO_ASK_SEED": " 42 "]) == 42)
    }

    @Test("The flag wins over the environment")
    func flagWins() throws {
        #expect(try SamplingSeed.resolve(flag: 7, environment: ["ARO_ASK_SEED": "42"]) == 7)
        // Even over one that would not parse: the flag is what was asked for.
        #expect(try SamplingSeed.resolve(flag: 7, environment: ["ARO_ASK_SEED": "nope"]) == 7)
    }

    @Test("An empty ARO_ASK_SEED is unset")
    func emptyEnvironmentIsUnset() throws {
        #expect(try SamplingSeed.resolve(flag: nil, environment: ["ARO_ASK_SEED": ""]) == nil)
        #expect(try SamplingSeed.resolve(flag: nil, environment: ["ARO_ASK_SEED": "  "]) == nil)
    }

    /// A run the user asked to be reproducible that quietly is not is the
    /// bug — so a value that cannot be a seed is an error, not the clock.
    @Test("A value that is not a seed is refused", arguments: ["seven", "-1", "1.5", "0x10", "4294967295", "18446744073709551616"])
    func invalidEnvironmentIsRefused(raw: String) {
        #expect(throws: SamplingSeed.InvalidSeed.self) {
            try SamplingSeed.resolve(flag: nil, environment: ["ARO_ASK_SEED": raw])
        }
    }

    /// llama.cpp's seed is a uint32 whose top value means "use the clock",
    /// so one seed range for every backend stops at UInt32.max - 1.
    @Test("The range is what every backend can honour")
    func rangeStopsBelowTheLlamaRandomSentinel() throws {
        #expect(try SamplingSeed.resolve(flag: 0, environment: [:]) == 0)
        #expect(try SamplingSeed.resolve(flag: 4_294_967_294, environment: [:]) == 4_294_967_294)
        #expect(throws: SamplingSeed.InvalidSeed.self) {
            try SamplingSeed.resolve(flag: 4_294_967_295, environment: [:])
        }
    }

    @Test("The command parses --seed")
    func commandParsesSeed() throws {
        let command = try AskCommand.parse(["--seed", "7", "hello"])
        #expect(command.seed == 7)
        #expect(command.prompt == ["hello"])
        let unseeded = try AskCommand.parse(["hello"])
        #expect(unseeded.seed == nil)
    }

    @Test("The command refuses a negative --seed")
    func commandRefusesNegativeSeed() {
        #expect(throws: (any Error).self) {
            _ = try AskCommand.parse(["--seed", "-3", "hello"])
        }
    }

    @Test("The command refuses a --seed out of range at validation")
    func commandRefusesOutOfRangeSeed() {
        #expect(throws: (any Error).self) {
            _ = try AskCommand.parse(["--seed", "4294967295", "hello"])
        }
    }

    // MARK: - Request plumbing

    @Test("The session config carries no seed unless given one")
    func sessionConfigSeed() {
        let cwd = URL(fileURLWithPath: "/tmp")
        #expect(AskSessionConfig(workingDirectory: cwd).seed == nil)
        #expect(AskSessionConfig(workingDirectory: cwd, seed: 9).seed == 9)
    }

    @Test("A seeded request sends `seed` on the wire")
    func requestEncodesSeed() throws {
        var request = LMChatRequest(model: "m", messages: [])
        request.seed = 7
        let object = try Self.encoded(request)
        #expect(object["seed"] as? Int == 7)
    }

    /// Without a seed nothing changes: the body is the one every backend
    /// already received.
    @Test("An unseeded request sends no `seed`")
    func unseededRequestOmitsSeed() throws {
        let object = try Self.encoded(LMChatRequest(model: "m", messages: []))
        #expect(object["seed"] == nil)
    }

    @Test("apply fills in a missing seed and keeps an explicit one")
    func applyStampsOnlyMissingSeeds() {
        let bare = LMChatRequest(model: "m", messages: [])
        #expect(SamplingSeed.apply(7, to: bare).seed == 7)
        #expect(SamplingSeed.apply(nil, to: bare).seed == nil)
        var pinned = bare
        pinned.seed = 3
        #expect(SamplingSeed.apply(7, to: pinned).seed == 3)
    }

    /// Every request the session sends — first round, retries, compaction —
    /// goes through the backend, and the decorator stamps each one the same,
    /// so no request depends on how many ran before it.
    @Test("SeededBackend stamps the seed on every request, the same each time")
    func seededBackendStampsEveryRequest() async throws {
        let recorder = RecordingBackend()
        let backend = SeededBackend(base: recorder, seed: 11)
        for temperature in [0.2, 0.5, 0.1] {
            _ = try await backend.chat(request: LMChatRequest(
                model: "m", messages: [], temperature: temperature))
        }
        let seeds = await recorder.requests.map(\.seed)
        #expect(seeds == [11, 11, 11])
        #expect(backend.name == recorder.name)
        #expect(backend.modelIdentifier == recorder.modelIdentifier)
    }

    // MARK: - MLX sampler

    #if canImport(MLXLMCommon)
    /// The seeded path reseeds the library's own sampler by finding its
    /// `RandomState` with `Mirror` (see `SeededMLXSampler`), and the point is
    /// that the same seed then draws the same tokens.
    ///
    /// Building a sampler allocates an `MLXArray`, which initialises the
    /// Metal device and *aborts the test process* when MLX finds no metallib
    /// beside the binary — the case for a plain `swift test`. So this runs
    /// only where one is colocated with the test bundle's executable, the
    /// first place MLX looks (`tools/build-metallib.sh debug`, then copy
    /// `default.metallib` there as `mlx.metallib`). Elsewhere the run-time
    /// guard stands in: a seeded run whose sampler cannot be reseeded throws
    /// `SeededMLXSampler.Unseedable` rather than sampling from the clock
    /// (tested below without Metal).
    @Test("The same seed draws the same tokens from the library's samplers",
          .enabled(if: MetalLibrary.isColocated, "needs mlx.metallib beside the test binary"))
    func seededSamplersRepeat() throws {
        let defaults = SamplingDefaults.aroCoding
        let parameterSets = [
            // The settings aro ask decodes with → TopPSampler.
            GenerateParameters(temperature: 1.0, topP: Float(defaults.topP)),
            // No truncation → CategoricalSampler.
            GenerateParameters(temperature: 1.0, topP: 1.0),
        ]
        // A flat distribution, so every draw is a real choice.
        let logits = MLXArray.zeros([1, 64])
        func draws(_ parameters: GenerateParameters, seed: UInt64) throws -> [Int32] {
            let sampler = try SeededMLXSampler.make(parameters: parameters, seed: seed)
            return (0..<32).map { _ in sampler.sample(logits: logits).asType(.int32).item(Int32.self) }
        }
        for parameters in parameterSets {
            #expect(SeededMLXSampler.reseed(parameters.sampler(), seed: 1) == 1)
            let first = try draws(parameters, seed: 7)
            #expect(try draws(parameters, seed: 7) == first)
            #expect(try draws(parameters, seed: 8) != first)
        }
    }

    /// Greedy decoding draws nothing at random, so there is nothing to seed
    /// and nothing to refuse. (`ArgMaxSampler` holds no array, so this one
    /// can be built without Metal.)
    @Test("Temperature 0 needs no seed")
    func argMaxIsLeftAlone() throws {
        let sampler = try SeededMLXSampler.make(
            parameters: GenerateParameters(temperature: 0), seed: 7)
        #expect(sampler is ArgMaxSampler)
    }

    /// A sampler with nothing to reseed is an error, not an unseeded run.
    @Test("A sampler with no RandomState is refused, not sampled from the clock")
    func unseedableSamplerThrows() {
        struct Opaque: LogitSampler {
            func sample(logits: MLXArray) -> MLXArray { logits }
        }
        #expect(SeededMLXSampler.reseed(Opaque(), seed: 7) == 0)
        #expect(throws: SeededMLXSampler.Unseedable.self) {
            _ = try SeededMLXSampler.seeded(Opaque(), seed: 7)
        }
    }
    #endif

    // MARK: - Helpers

    #if canImport(MLXLMCommon)
    /// Whether MLX will find a metallib beside the test binary.
    enum MetalLibrary {
        private final class Probe {}
        static var isColocated: Bool {
            guard let dir = Bundle(for: Probe.self).executableURL?.deletingLastPathComponent()
            else { return false }
            return ["mlx.metallib", "Resources/mlx.metallib", "Resources/default.metallib"]
                .contains { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
        }
    }
    #endif

    private static func encoded(_ request: LMChatRequest) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

/// Records what reaches the backend and answers with nothing.
private actor RecordingBackend: LMBackend {
    nonisolated let name = "recording"
    nonisolated let modelIdentifier = "test/model"
    private(set) var requests: [LMChatRequest] = []

    func start() async throws {}
    func stop() async {}
    func chat(request: LMChatRequest) async throws -> LMChatResponse.Choice.Message {
        requests.append(request)
        return LMChatResponse.Choice.Message(role: "assistant", content: "ok", toolCalls: nil)
    }
}
