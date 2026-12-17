import Foundation

/// Runs model evaluation through the served path (aro ask)
class ModelEvaluator: ObservableObject {
    @Published var availableModels: [String] = []
    @Published var evaluationResult: String?

    private let trainDir: URL
    private let evalScript: URL

    init(trainDir: URL) {
        self.trainDir = trainDir
        self.evalScript = trainDir.appendingPathComponent("scripts/eval_model.py")
    }

    /// Discover available models from HF cache or local models
    func refreshModels() {
        var models: [String] = []

        // Check HF cache for downloaded models
        let hfCache = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub")

        if let contents = try? FileManager.default.contentsOfDirectory(at: hfCache, includingPropertiesForKeys: nil) {
            for dir in contents {
                if dir.lastPathComponent.hasPrefix("models--") {
                    // Convert -- to / in model names (HF cache format)
                    let slashed = dir.lastPathComponent.replacingOccurrences(of: "--", with: "/")
                    let modelID = slashed.replacingOccurrences(of: "models--", with: "")
                    // Only show if there's at least one snapshot available
                    let snapshots = dir.appendingPathComponent("snapshots")
                    if (try? FileManager.default.contentsOfDirectory(atPath: snapshots.path))?.isEmpty == false {
                        models.append(modelID)
                    }
                }
            }
        }

        // Also add any local models in .aro/models/ or similar
        let localModels = trainDir
            .appendingPathComponent("output/models")
            .appendingPathComponent("adapters")

        if let localContents = try? FileManager.default.contentsOfDirectory(atPath: localModels.path) {
            for name in localContents where name.hasPrefix("aro-") {
                models.append(name) // Local models show as just the name
            }
        }

        self.availableModels = models.sorted()
    }

    /// Run an evaluation on a selected model locally.
    /// The child process is waited on a background thread so the UI never blocks.
    func runEvaluation(model: String) async -> EvaluationResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<EvaluationResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.runEvaluationSync(model: model)
                continuation.resume(returning: result)
            }
        }
    }

    private static func runEvaluationSync(model: String) -> EvaluationResult {
        // Build CLI command
        let modelID = model.replacingOccurrences(of: "/", with: "--")
        let localPath = ".cache/huggingface/hub/models--\(modelID)"

        let cliArgs = ["--model", modelID, "--path", localPath, "--max-tokens", "32", "--temp", "0.6"]

        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["aro"] + cliArgs
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()
            process.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""

            if process.terminationStatus == 0 {
                return EvaluationResult(success: true, output: output)
            } else {
                let errorLine = output.components(separatedBy: .newlines).first ?? "Unknown error"
                return EvaluationResult(success: false, output: output, errorMessage: errorLine)
            }
        } catch {
            return EvaluationResult(success: false, output: "", errorMessage: "Failed to run: \(error)")
        }
    }
}

struct EvaluationResult {
    let success: Bool
    let output: String
    let errorMessage: String?

    init(success: Bool, output: String, errorMessage: String? = nil) {
        self.success = success
        self.output = output
        self.errorMessage = errorMessage
    }
}
