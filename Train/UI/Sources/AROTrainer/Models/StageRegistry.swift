import Foundation
import SwiftUI

/// Discovers pipeline stages and their completion status
struct StageDiscovery {
    let trainDir: URL

    init(trainDir: URL) {
        self.trainDir = trainDir
    }

    /// All stages, in execution order (01 → 39, with lettered sub-stages)
    func allStages() -> [Stage] {
        var stages: [Stage] = []

        // Notebook stages
        let notebooksDir = trainDir.appendingPathComponent("notebooks")
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: notebooksDir,
            includingPropertiesForKeys: nil
        ) {
            for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard url.pathExtension == "ipynb" else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                guard name != "00_META_PIPELINE" else { continue }
                stages.append(Stage(
                    id: name,
                    name: name,
                    kind: .notebook,
                    logPath: trainDir.appendingPathComponent("logs/stages/\(name).log").path,
                    notebookPath: url.path
                ))
            }
        }

        // Script stages (28–39)
        let scriptsDir = trainDir.appendingPathComponent("scripts")
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: scriptsDir,
            includingPropertiesForKeys: nil
        ) {
            for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard url.pathExtension == "py" else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                guard name.first?.isNumber == true else { continue }
                stages.append(Stage(
                    id: name,
                    name: name,
                    kind: .script,
                    logPath: trainDir.appendingPathComponent("logs/stages/\(name).log").path,
                    notebookPath: nil
                ))
            }
        }

        return stages.sorted { $0.name < $1.name }
    }

    /// Determine the status of a stage based on state and log file presence
    func status(of stage: Stage) -> StageStatus {
        let stateFile = trainDir
            .appendingPathComponent("output/work/.stage_state")
            .appendingPathComponent("\(stage.id).json")
        let logFile = URL(fileURLWithPath: stage.logPath)

        let stateExists = FileManager.default.fileExists(atPath: stateFile.path)
        let logExists = FileManager.default.fileExists(atPath: logFile.path)

        if stateExists {
            return .completed
        } else {
            if logExists {
                return .failed
            } else {
                return .notStarted
            }
        }
    }

    /// Loading path for a stage's output (if needed)
    func outputDir(for stage: Stage) -> URL? {
        let status = self.status(of: stage)
        guard status != .notStarted else { return nil }

        // Try common output locations
        let possiblePaths = [
            trainDir.appendingPathComponent("output/work/\(stage.id)_output"),
            trainDir.appendingPathComponent("output/\(stage.id)"),
            trainDir.appendingPathComponent("output/work/\(stage.name)/output"),
            trainDir.appendingPathComponent("output/work/\(stage.name)"),
        ]

        for path in possiblePaths {
            if FileManager.default.fileExists(atPath: path.path) {
                return path
            }
        }

        // First empty candidate (will be created)
        let fallback = trainDir.appendingPathComponent("output/work/\(stage.id)_output")
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }
}

/// Tracks which stages have been run and their results
class StageRegistry: ObservableObject {
    @Published var stages: [Stage] = []

    let discovery: StageDiscovery

    init(trainDir: URL) {
        self.discovery = StageDiscovery(trainDir: trainDir)
        self.stages = discovery.allStages()
    }

    func refresh() {
        // Re-read stage status from disk
        // (The @Published annotation on stages triggers the UI update)
        objectWillChange.send()
        stages = discovery.allStages()
    }

    func status(for stage: Stage) -> StageStatus {
        discovery.status(of: stage)
    }

    func outputDir(for stage: Stage) -> URL? {
        discovery.outputDir(for: stage)
    }
}
