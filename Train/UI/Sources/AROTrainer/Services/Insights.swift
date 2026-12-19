import Foundation
import SQLite3

/// The numbers the overview shows, gathered from the files a run writes.
struct Insights: Sendable {
    struct Count: Identifiable, Hashable, Sendable {
        let name: String
        let value: Int
        var id: String { name }
    }

    struct CategoryScore: Identifiable, Hashable, Sendable {
        let category: String
        let model: String      // "Student" / "Teacher"
        let pass: Int
        let total: Int
        var rate: Double { total > 0 ? Double(pass) / Double(total) : 0 }
        var id: String { "\(model):\(category)" }
    }

    struct Gate: Sendable {
        var syntaxPassRate: Double?
        var functionalPassRate: Double?
        var functionalLow: Double?
        var functionalHigh: Double?
        var replyRate: Double?
        var toolLeakRate: Double?
        var total: Int?
        var smokeStatus: String?
        var smokePassed: Int?
        var smokeTotal: Int?
        var stages: [(name: String, status: String)] = []
    }

    var poolRows: Int?
    var poolTags: [Count] = []
    var datasetSplits: [Count] = []
    var taskMix: [Count] = []
    var avgUserLen: Int?
    var avgAssistantLen: Int?
    var distillScores: [CategoryScore] = []
    var studentModel: String?
    var teacherModel: String?
    var gate = Gate()

    static func gather(tree: TrainTree) -> Insights {
        var out = Insights()

        // Pair pool: rows per tag (the `notebook` field).
        let pool = tree.pairsFile
        if DataInspector.exists(pool).exists {
            let idx = DataInspector.indexLines(pool)
            out.poolRows = max(0, idx.count - 1)  // first row is _metadata
            out.poolTags = DataInspector.facet(idx, key: "notebook")
                .filter { $0.0 != "∅" }
                .map { Count(name: $0.0, value: $0.1) }
        }

        // Assembled dataset.
        if let stats = DataInspector.jsonObject(tree.workDir.appending(path: "05_dataset/stats.json")) as? [String: Any] {
            out.datasetSplits = ["train", "valid", "test"].compactMap { k in
                (stats[k] as? Int).map { Count(name: k, value: $0) }
            }
            out.taskMix = ((stats["task_counts"] as? [String: Int]) ?? [:])
                .map { Count(name: $0.key, value: $0.value) }
                .sorted { $0.value > $1.value }
            out.avgUserLen = stats["avg_user_len"] as? Int
            out.avgAssistantLen = stats["avg_assistant_len"] as? Int
        }

        // Distilled student vs. teacher, per category.
        if let m = DataInspector.jsonObject(tree.workDir.appending(path: "06_distill/metrics.json")) as? [String: Any] {
            out.studentModel = m["student_model"] as? String
            out.teacherModel = m["teacher_model"] as? String
            for (key, label) in [("student_metrics", "Student"), ("teacher_metrics", "Teacher")] {
                let cats = ((m[key] as? [String: Any])?["by_category"] as? [String: [String: Int]]) ?? [:]
                for (cat, v) in cats {
                    out.distillScores.append(CategoryScore(category: cat, model: label, pass: v["pass"] ?? 0, total: v["total"] ?? 0))
                }
            }
            out.distillScores.sort { $0.category < $1.category }
        }

        // Release gate.
        out.gate = gate(releaseDir: tree.releaseDir)
        return out
    }

    static func gate(releaseDir: URL) -> Gate {
        var g = Gate()
        if let pg = DataInspector.jsonObject(releaseDir.appending(path: "aro-coder-6bit/promotion_gate.json")) as? [String: Any] {
            g.syntaxPassRate = pg["syntax_pass_rate"] as? Double
            g.replyRate = pg["reply_rate"] as? Double
            g.toolLeakRate = pg["tool_leak_rate"] as? Double
            g.total = pg["total"] as? Int
            if let pr = (pg["functional"] as? [String: Any])?["pass_rate"] as? [String: Any] {
                g.functionalPassRate = pr["rate"] as? Double
                g.functionalLow = pr["low"] as? Double
                g.functionalHigh = pr["high"] as? Double
            }
        }
        if let rs = DataInspector.jsonObject(releaseDir.appending(path: "release_state.json")) as? [String: Any],
           let stages = rs["stages"] as? [String: [String: Any]] {
            g.stages = stages.map { ($0.key, $0.value["status"] as? String ?? "?") }.sorted { $0.name < $1.name }
            if let smoke = stages["smoke_test"] {
                g.smokeStatus = smoke["status"] as? String
                g.smokePassed = smoke["passed"] as? Int
                g.smokeTotal = smoke["total"] as? Int
            }
        }
        return g
    }
}

// MARK: - Experiments (logs/experiments.db)

struct ExperimentRun: Identifiable, Hashable, Sendable {
    let id: Int
    let timestamp: String
    let notebook: String
    let runName: String
    let config: String
    let metrics: String
    let artifacts: String
    let session: String
    let aroVersion: String
    let rowsIn: Int?
    let rowsOut: Int?
    let dropReasons: String

    var retention: Double? {
        guard let i = rowsIn, let o = rowsOut, i > 0 else { return nil }
        return Double(o) / Double(i)
    }

    var date: Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: String(timestamp.prefix(19)))
    }
}

enum ExperimentsStore {
    static func load(_ db: URL) -> [ExperimentRun] {
        guard DataInspector.exists(db).exists else { return [] }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_close(handle) }
        let sql = """
            SELECT id, timestamp, notebook, COALESCE(run_name,''), config, metrics, artifacts,
                   COALESCE(session_id,''), COALESCE(aro_version,''), rows_in, rows_out, COALESCE(drop_reasons,'')
            FROM runs ORDER BY id DESC LIMIT 5000
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        func int(_ i: Int32) -> Int? { sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, i)) }
        var out: [ExperimentRun] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ExperimentRun(id: Int(sqlite3_column_int64(stmt, 0)), timestamp: text(1), notebook: text(2),
                                     runName: text(3), config: text(4), metrics: text(5), artifacts: text(6),
                                     session: text(7), aroVersion: text(8), rowsIn: int(9), rowsOut: int(10),
                                     dropReasons: text(11)))
        }
        return out
    }

    static func pretty(_ json: String) -> String {
        guard let d = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]),
              let p = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return json }
        return String(decoding: p, as: UTF8.self)
    }
}
