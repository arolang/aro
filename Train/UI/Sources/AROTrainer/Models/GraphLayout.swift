import Foundation
import CoreGraphics

struct GraphOptions: Equatable, Sendable {
    var showToolchain = false
    var showContext = false
    var showHistory = true
    var showEnv = true
}

/// A left-to-right layered layout of the stage graph: sources on the left,
/// the release on the right, each stage one column after what it reads.
struct GraphLayout: Sendable {
    static let stageSize = CGSize(width: 232, height: 64)
    static let artifactSize = CGSize(width: 212, height: 46)
    static let column: CGFloat = 310
    static let gap: CGFloat = 16
    static let padding: CGFloat = 60

    let frames: [String: CGRect]
    let edges: [FlowEdge]
    let size: CGSize
    let layers: [String: Int]

    static func make(_ g: PipelineGraph, options o: GraphOptions) -> GraphLayout {
        func visible(_ a: Artifact) -> Bool {
            switch a.kind {
            case .toolchain: o.showToolchain
            case .history: o.showHistory
            case .env: o.showEnv
            default: true
            }
        }
        let stageIDs = Set(g.stages.map(\.id))
        let artifactIDs = Set(g.artifacts.values.filter(visible).map(\.id))
        let nodes = stageIDs.union(artifactIDs)
        let edges = g.edges.filter { e in
            nodes.contains(e.from) && nodes.contains(e.to)
                && (e.role != .context || o.showContext)
                && (e.role != .toolchain || o.showToolchain)
        }
        let structural = edges.filter { $0.role != .context }
        let incoming = Dictionary(grouping: structural, by: \.to)
        let outgoing = Dictionary(grouping: structural, by: \.from)
        let produced = Set(structural.filter { stageIDs.contains($0.from) }.map(\.to))

        // Layers, walking the stages in run order (a valid topological order).
        var layer: [String: Int] = [:]
        var consumed: Set<String> = []
        for s in g.stages {
            var l = 1
            for e in incoming[s.id] ?? [] where produced.contains(e.from) {
                if let la = layer[e.from] { l = max(l, la + 1) }
            }
            layer[s.id] = l
            for e in incoming[s.id] ?? [] { consumed.insert(e.from) }
            for e in outgoing[s.id] ?? [] where artifactIDs.contains(e.to) {
                // Once something has read an artefact, a later rewrite does
                // not move it (07 rewrites the KB that 06 already read).
                if consumed.contains(e.to), layer[e.to] != nil { continue }
                layer[e.to] = max(layer[e.to] ?? 0, l + 1)
            }
        }
        // Sources sit just before their first reader.
        for a in artifactIDs where layer[a] == nil {
            let readers = (outgoing[a] ?? []).compactMap { layer[$0.to] }
            layer[a] = max(0, (readers.min() ?? 1) - 1)
        }

        // Order within each layer: run order first, then barycentre sweeps.
        let order = Dictionary(uniqueKeysWithValues: g.stages.map { ($0.id, $0.order) })
        func seed(_ n: String) -> Double {
            if let o = order[n] { return Double(o) }
            let related = (incoming[n] ?? []).map(\.from) + (outgoing[n] ?? []).map(\.to)
            return Double(related.compactMap { order[$0] }.min() ?? 999) - 0.5
        }
        let maxLayer = layer.values.max() ?? 0
        var columns: [[String]] = Array(repeating: [], count: maxLayer + 1)
        for n in nodes { columns[layer[n] ?? 0].append(n) }
        for i in columns.indices { columns[i].sort { (seed($0), $0) < (seed($1), $1) } }

        var neighbours: [String: [String]] = [:]
        for e in structural {
            neighbours[e.from, default: []].append(e.to)
            neighbours[e.to, default: []].append(e.from)
        }
        func position() -> [String: Double] {
            var p: [String: Double] = [:]
            for col in columns { for (i, n) in col.enumerated() { p[n] = Double(i) / Double(max(col.count, 1)) } }
            return p
        }
        for sweep in 0..<6 {
            let pos = position()
            let range: [Int] = sweep % 2 == 0 ? Array(1..<max(1, columns.count)) : Array((0..<max(0, columns.count - 1)).reversed())
            for i in range where i < columns.count {
                let side: (Int) -> Bool = sweep % 2 == 0 ? { $0 < i } : { $0 > i }
                let bary: [String: Double] = Dictionary(uniqueKeysWithValues: columns[i].map { n in
                    let ps = (neighbours[n] ?? []).filter { side(layer[$0] ?? 0) }.compactMap { pos[$0] }
                    return (n, ps.isEmpty ? (pos[n] ?? 0) : ps.reduce(0, +) / Double(ps.count))
                })
                columns[i].sort { (bary[$0] ?? 0, seed($0)) < (bary[$1] ?? 0, seed($1)) }
            }
        }

        // Frames.
        func size(_ n: String) -> CGSize { stageIDs.contains(n) ? stageSize : artifactSize }
        let heights = columns.map { col in col.reduce(0) { $0 + size($1).height + gap } - gap }
        let tallest = heights.max() ?? 0
        var frames: [String: CGRect] = [:]
        for (i, col) in columns.enumerated() {
            var y = padding + (tallest - heights[i]) / 2
            let x = padding + CGFloat(i) * column
            for n in col {
                let s = size(n)
                frames[n] = CGRect(x: x + (stageSize.width - s.width) / 2, y: y, width: s.width, height: s.height)
                y += s.height + gap
            }
        }
        let width = padding * 2 + CGFloat(max(columns.count - 1, 0)) * column + stageSize.width
        return GraphLayout(frames: frames, edges: edges,
                           size: CGSize(width: width, height: tallest + padding * 2),
                           layers: layer)
    }
}
