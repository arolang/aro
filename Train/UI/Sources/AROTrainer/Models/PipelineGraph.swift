import Foundation
import SwiftUI

// MARK: - Stage

/// One pipeline stage: its place in the meta pipeline's order and its I/O
/// from `lib/stage_graph.py`.
struct Stage: Identifiable, Hashable, Sendable {
    let id: String            // "18_finetune"
    let label: String         // "18", "14b"
    let title: String         // "Full fine-tune (SFT)"
    let order: Int
    let inputs: [String]
    let outputs: [String]
    let cacheable: Bool
    let uncacheableReason: String
    let isScript: Bool

    var phase: Phase { Phase.of(stageID: id) }
    var shortName: String { id.stageShortName }
    var pairTags: [String] {
        outputs.filter { $0.hasPrefix("pairs:") }.map { String($0.dropFirst(6)).trimmingCharacters(in: ["?"]) }
    }
}

// MARK: - Artifact nodes

enum ArtifactKind: String, Sendable, CaseIterable {
    case source, corpus, toolchain, work, pairs, model, release, history, env

    var title: String {
        switch self {
        case .source: "Source"
        case .corpus: "Curated data"
        case .toolchain: "Toolchain"
        case .work: "Work artefact"
        case .pairs: "Pair pool"
        case .model: "Model"
        case .release: "Release"
        case .history: "Git history"
        case .env: "Environment"
        }
    }

    var symbol: String {
        switch self {
        case .source: "doc.text"
        case .corpus: "tray.full"
        case .toolchain: "hammer"
        case .work: "shippingbox"
        case .pairs: "square.stack.3d.up.fill"
        case .model: "cube.transparent"
        case .release: "seal"
        case .history: "clock.arrow.circlepath"
        case .env: "terminal"
        }
    }

    var color: Color {
        switch self {
        case .source: .gray
        case .corpus: .brown
        case .toolchain: .secondary
        case .work: .cyan
        case .pairs: .teal
        case .model: .pink
        case .release: .green
        case .history: .gray
        case .env: .gray
        }
    }
}

struct Artifact: Identifiable, Hashable, Sendable {
    let id: String
    let kind: ArtifactKind
    let title: String
    let subtitle: String
    var specs: [String]
}

enum EdgeRole: String, Sendable {
    case data       // a real input or output
    case context    // `pairs:<` — the earlier rows a writer dedups against
    case toolchain  // the gate: `aro` and the runtime catalogs
}

struct FlowEdge: Identifiable, Hashable, Sendable {
    let from: String
    let to: String
    let role: EdgeRole
    let label: String?
    var id: String { "\(from)→\(to)" }
}

// MARK: - Graph

struct PipelineGraph: Sendable {
    let stages: [Stage]                 // run order
    let artifacts: [String: Artifact]
    let edges: [FlowEdge]

    static let poolID = "pairs:pool"

    var stageByID: [String: Stage] { Dictionary(uniqueKeysWithValues: stages.map { ($0.id, $0) }) }

    func producers(of artifactID: String) -> [String] {
        edges.filter { $0.to == artifactID && $0.role != .context }.map(\.from)
    }

    func consumers(of artifactID: String) -> [String] {
        edges.filter { $0.from == artifactID && $0.role != .context }.map(\.to)
    }

    /// Every node upstream of `node` (what flows into it), excluding context edges.
    func upstream(of node: String, includeToolchain: Bool = false) -> Set<String> {
        walk(from: node, forward: false, includeToolchain: includeToolchain)
    }

    func downstream(of node: String, includeToolchain: Bool = false) -> Set<String> {
        walk(from: node, forward: true, includeToolchain: includeToolchain)
    }

    private func walk(from node: String, forward: Bool, includeToolchain: Bool) -> Set<String> {
        var adjacency: [String: [String]] = [:]
        for e in edges where e.role == .data || (includeToolchain && e.role == .toolchain) {
            if forward { adjacency[e.from, default: []].append(e.to) }
            else { adjacency[e.to, default: []].append(e.from) }
        }
        var seen: Set<String> = [node]
        var stack = [node]
        while let n = stack.popLast() {
            for next in adjacency[n] ?? [] where !seen.contains(next) {
                // The pipeline runs in order: walking upstream through a
                // stage that is later than where we came from is a cycle
                // through a rewritten artefact (07 rewrites the KB), not data.
                seen.insert(next)
                stack.append(next)
            }
        }
        seen.remove(node)
        return seen
    }

    /// The artifact node a path-like spec belongs to.
    func artifactID(forSpec spec: String) -> String? {
        ArtifactGrouping.group(spec)?.id
    }

    /// The artifact a model directory under `models/` or `release/` belongs to.
    func artifactID(forModelPath path: URL, tree: TrainTree) -> String? {
        let p = path.standardizedFileURL.path
        for (prefix, root) in [("models", tree.modelsDir), ("release", tree.releaseDir), ("work", tree.workDir)] {
            let r = root.standardizedFileURL.path + "/"
            if p.hasPrefix(r) {
                let rel = String(p.dropFirst(r.count))
                if let g = ArtifactGrouping.group("\(prefix):\(rel)"), artifacts[g.id] != nil { return g.id }
            }
        }
        return nil
    }
}

// MARK: - Grouping specs into readable nodes

enum ArtifactGrouping {
    static let catalogs: Set<String> = [
        "train:lib/aro_action_catalog.json",
        "train:lib/aro_qualifier_catalog.json",
        "train:lib/aro_action_verbs.json",
    ]

    /// Collapse one spec into the node it is drawn as. Pairs specs are
    /// handled by the builder (they become edges to the pool).
    static func group(_ raw: String) -> Artifact? {
        let spec = raw.hasSuffix("?") ? String(raw.dropLast()) : raw
        if spec == "aro" {
            return Artifact(id: "tool:aro", kind: .toolchain, title: "aro binary", subtitle: "the gate every pair passes", specs: [spec])
        }
        if catalogs.contains(spec) {
            return Artifact(id: "tool:catalogs", kind: .toolchain, title: "Runtime catalogs", subtitle: "actions · verbs · qualifiers", specs: [spec])
        }
        if spec.hasPrefix("env:") {
            return Artifact(id: "env", kind: .env, title: "Release settings", subtitle: "ARO_GATE_SUITE, ARO_RELEASE_QUANT, …", specs: [spec])
        }
        if spec.hasPrefix("git:") {
            let root = spec.dropFirst(4).split(separator: ":").first.map(String.init) ?? "repo"
            return Artifact(id: "git:\(root)", kind: .history,
                            title: root == "app" ? "ARO-Application history" : "ARO-Lang history",
                            subtitle: String(spec.split(separator: ":").last ?? ""), specs: [spec])
        }
        if spec == "app:" || spec.hasPrefix("app:") {
            return Artifact(id: "app", kind: .source, title: "ARO-Application", subtitle: "example applications checkout", specs: [spec])
        }
        guard let colon = spec.firstIndex(of: ":") else { return nil }
        let prefix = String(spec[..<colon])
        let comps = spec[spec.index(after: colon)...].split(separator: "/").map(String.init)
        guard !comps.isEmpty else { return nil }

        switch prefix {
        case "repo":
            if comps.count == 1, comps[0].hasSuffix(".md") {
                return Artifact(id: "repo:docs", kind: .source, title: "Repository docs", subtitle: "README · CLAUDE · OVERVIEW", specs: [spec])
            }
            let key = comps[0] == "Sources" ? comps.prefix(2).joined(separator: "/") : comps[0]
            return Artifact(id: "repo:\(key)", kind: .source, title: key, subtitle: "ARO-Lang", specs: [spec])

        case "train":
            var c = comps
            if c.first == "data", c.count >= 2, c[1] == "served" { c = ["data", "served"] }
            else if c.count > 3 { c = Array(c.prefix(3)) }
            let key = c.joined(separator: "/")
            let isEval = c.count > 1 && c[1] == "eval"
            return Artifact(id: "train:\(key)", kind: .corpus,
                            title: c.dropFirst().joined(separator: "/"),
                            subtitle: isEval ? "held out — never mined" : "committed corpus", specs: [spec])

        case "work":
            let key = comps[0]
            let isModel = key == "adapters"
            let title = isModel ? comps.prefix(2).joined(separator: "/") : key
            let id = isModel ? "work:\(title)" : "work:\(key)"
            return Artifact(id: id, kind: isModel ? .model : .work, title: title,
                            subtitle: isModel ? "LoRA adapter" : "output/work", specs: [spec])

        case "models":
            var c = comps
            if let last = c.last, last.contains(".") { c.removeLast() }
            if c.last == "fused" { c.removeLast() }
            let key = c.joined(separator: "/")
            return Artifact(id: "models:\(key)", kind: .model, title: key, subtitle: "output/models", specs: [spec])

        case "release":
            let key = comps[0]
            let isModel = !key.contains(".") && key != "eval"
            return Artifact(id: "release:\(key)", kind: isModel ? .release : .work, title: key,
                            subtitle: "output/release", specs: [spec])

        default:
            return nil
        }
    }
}

// MARK: - Loading

enum GraphLoader {
    struct Raw: Decodable {
        struct Entry: Decodable { let label: String; let id: String; let title: String }
        struct IO: Decodable {
            let inputs: [String]
            let outputs: [String]
            let cacheable: Bool
            let reason: String
        }
        let order: [Entry]
        let stages: [String: IO]
    }

    /// Asks Python for `lib/stage_graph.STAGES` and the meta pipeline's
    /// NOTEBOOKS list, so the app draws exactly the graph the runner uses.
    static let script = #"""
import sys, json, re, pathlib
train = pathlib.Path(sys.argv[1])
sys.path.insert(0, str(train / 'lib'))
import stage_graph as g
order = []
try:
    nb = json.loads((train / 'notebooks' / '00_META_PIPELINE.ipynb').read_text())
    src = '\n'.join(''.join(c.get('source', [])) for c in nb['cells'])
    start = src.find('NOTEBOOKS = [')
    end = src.find('\n]', start)
    for m in re.finditer(r"\(\s*'([0-9]+[a-z]?)'\s*,\s*'([^']+)'\s*,\s*'((?:[^'\\]|\\.)*)'\s*\)", src[start:end]):
        order.append({'label': m.group(1), 'id': m.group(2), 'title': m.group(3)})
except Exception:
    order = []
stages = {k: {'inputs': list(v.inputs), 'outputs': list(v.outputs),
              'cacheable': v.cacheable, 'reason': v.uncacheable_reason}
          for k, v in g.STAGES.items()}
print(json.dumps({'order': order, 'stages': stages}))
"""#

    static func load(trainDir: URL, python: String) async throws -> PipelineGraph {
        let result = await Shell.run(python, ["-c", script, trainDir.path], cwd: trainDir)
        guard result.status == 0, let data = result.stdout.data(using: .utf8) else {
            throw LoadError(message: "Could not read lib/stage_graph.py with \(python):\n\(result.stderr.suffix(800))")
        }
        let raw = try JSONDecoder().decode(Raw.self, from: data)
        let scriptsDir = trainDir.appending(path: "scripts")
        return build(raw, scriptsDir: scriptsDir)
    }

    struct LoadError: LocalizedError { let message: String; var errorDescription: String? { message } }

    static func build(_ raw: Raw, scriptsDir: URL) -> PipelineGraph {
        var entries = raw.order
        // Stages the graph knows but the meta list doesn't name go last.
        for id in raw.stages.keys.sorted() where !entries.contains(where: { $0.id == id }) {
            entries.append(.init(label: String(id.prefix(2)), id: id, title: id.stageShortName))
        }
        var stages: [Stage] = []
        for (i, e) in entries.enumerated() {
            let io = raw.stages[e.id]
            let isScript = FileManager.default.fileExists(atPath: scriptsDir.appending(path: "\(e.id).py").path)
            stages.append(Stage(id: e.id, label: e.label, title: e.title, order: i,
                                inputs: io?.inputs ?? [], outputs: io?.outputs ?? [],
                                cacheable: io?.cacheable ?? true, uncacheableReason: io?.reason ?? "",
                                isScript: isScript))
        }

        var artifacts: [String: Artifact] = [:]
        var edges: [String: FlowEdge] = [:]
        func add(_ a: Artifact, spec: String) {
            if var existing = artifacts[a.id] {
                if !existing.specs.contains(spec) { existing.specs.append(spec) }
                artifacts[a.id] = existing
            } else {
                artifacts[a.id] = a
            }
        }
        let pool = Artifact(id: PipelineGraph.poolID, kind: .pairs, title: "knowledge_pairs.jsonl",
                            subtitle: "every validated pair, by tag", specs: ["work:02_knowledge/knowledge_pairs.jsonl"])
        artifacts[pool.id] = pool

        for s in stages {
            for spec in s.inputs {
                if spec == "pairs:<" {
                    edges["\(pool.id)→\(s.id)"] = FlowEdge(from: pool.id, to: s.id, role: .context, label: "dedup context")
                    continue
                }
                if spec.hasPrefix("pairs:") {
                    edges["\(pool.id)→\(s.id)"] = FlowEdge(from: pool.id, to: s.id, role: .data, label: "all pairs")
                    continue
                }
                guard let a = ArtifactGrouping.group(spec) else { continue }
                add(a, spec: spec)
                let role: EdgeRole = a.kind == .toolchain ? .toolchain : .data
                if edges["\(a.id)→\(s.id)"] == nil {
                    edges["\(a.id)→\(s.id)"] = FlowEdge(from: a.id, to: s.id, role: role, label: nil)
                }
            }
            var tags: [String] = []
            for spec in s.outputs {
                if spec.hasPrefix("pairs:") {
                    tags.append(String(spec.dropFirst(6)).trimmingCharacters(in: ["?"]))
                    continue
                }
                guard let a = ArtifactGrouping.group(spec) else { continue }
                add(a, spec: spec)
                let role: EdgeRole = a.kind == .toolchain ? .toolchain : .data
                edges["\(s.id)→\(a.id)"] = FlowEdge(from: s.id, to: a.id, role: role, label: nil)
            }
            if !tags.isEmpty {
                edges["\(s.id)→\(pool.id)"] = FlowEdge(from: s.id, to: pool.id, role: .data, label: tags.joined(separator: ", "))
            }
        }
        // A stage that reads and rewrites the same artefact (07 and the KB)
        // keeps both edges; the layout freezes an artefact once it is read,
        // so the rewrite is drawn as a loop back rather than reordering.
        let filtered = Array(edges.values)
        return PipelineGraph(stages: stages, artifacts: artifacts,
                             edges: filtered.sorted { $0.id < $1.id })
    }
}

// MARK: - Completion records (output/work/.stage_state/<stage>.json)

struct StageRecord: Sendable, Hashable {
    let stage: String
    let finishedAt: Date?
    let duration: Double?
    let fingerprint: String
    let outputs: [String]
    let inputs: [String]

    static func loadAll(from dir: URL) -> [String: StageRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [:] }
        var out: [String: StageRecord] = [:]
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        for url in files where url.pathExtension == "json" && url.lastPathComponent != "digests.json" {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let name = json["stage"] as? String ?? url.deletingPathExtension().lastPathComponent
            let finished = (json["finished_at"] as? String).flatMap { parser.date(from: String($0.prefix(19))) }
            let components = json["components"] as? [String: Any] ?? [:]
            out[name] = StageRecord(
                stage: name,
                finishedAt: finished,
                duration: json["duration"] as? Double,
                fingerprint: json["fingerprint"] as? String ?? "",
                outputs: (json["outputs"] as? [String: Any])?.keys.sorted() ?? [],
                inputs: components.keys.filter { $0.hasPrefix("in:") }.map { String($0.dropFirst(3)) }.sorted()
            )
        }
        return out
    }
}
