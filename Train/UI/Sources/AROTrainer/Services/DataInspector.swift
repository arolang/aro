import Foundation

/// File facts and fast readers for the artefacts a run leaves behind.
/// Everything here is nonisolated and meant to run off the main thread:
/// a dataset file can be 250 MB.
enum DataInspector {
    struct Entry: Identifiable, Hashable, Sendable {
        let url: URL
        let isDirectory: Bool
        let size: Int64?
        let modified: Date?
        var id: URL { url }
        var name: String { url.lastPathComponent }
    }

    static func exists(_ url: URL) -> (exists: Bool, isDirectory: Bool) {
        var isDir: ObjCBool = false
        let e = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return (e, isDir.boolValue)
    }

    static func entry(_ url: URL) -> Entry? {
        let (e, dir) = exists(url)
        guard e else { return nil }
        let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return Entry(url: url, isDirectory: dir, size: dir ? nil : v?.fileSize.map(Int64.init), modified: v?.contentModificationDate)
    }

    static func list(_ dir: URL) -> [Entry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
        return urls.map { u in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return Entry(url: u, isDirectory: v?.isDirectory ?? false,
                         size: v?.fileSize.map(Int64.init), modified: v?.contentModificationDate)
        }
        .sorted { ($0.isDirectory ? 0 : 1, $0.name) < ($1.isDirectory ? 0 : 1, $1.name) }
    }

    /// Total bytes under a directory, capped at `limit` files so a 100k-file
    /// cache does not hang the UI.
    static func directorySize(_ dir: URL, limit: Int = 50_000) -> Int64 {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        var n = 0
        for case let u as URL in en {
            n += 1
            if n > limit { break }
            let v = try? u.resourceValues(forKeys: [.fileSizeKey])
            total += Int64(v?.fileSize ?? 0)
        }
        return total
    }

    static func size(of url: URL) -> Int64? {
        let (e, dir) = exists(url)
        guard e else { return nil }
        if dir { return directorySize(url) }
        return (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }

    // MARK: Text

    static func readText(_ url: URL, limit: Int = 2_000_000) -> (text: String, truncated: Bool) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return ("", false) }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: limit + 1)) ?? Data()
        let truncated = data.count > limit
        return (String(decoding: data.prefix(limit), as: UTF8.self), truncated)
    }

    static func prettyJSON(_ url: URL, limit: Int = 4_000_000) -> String {
        let (text, truncated) = readText(url, limit: limit)
        guard !truncated, let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return text }
        return String(decoding: pretty, as: UTF8.self)
    }

    static func jsonObject(_ url: URL) -> Any? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    // MARK: JSONL

    /// Byte offsets of every line in a JSONL file.
    struct LineIndex: Sendable {
        let url: URL
        let offsets: [UInt64]   // start of each non-empty line
        let ends: [UInt64]
        var count: Int { offsets.count }
    }

    static func indexLines(_ url: URL) -> LineIndex {
        var offsets: [UInt64] = []
        var ends: [UInt64] = []
        guard let h = try? FileHandle(forReadingFrom: url) else { return LineIndex(url: url, offsets: [], ends: []) }
        defer { try? h.close() }
        var pos: UInt64 = 0
        var lineStart: UInt64 = 0
        var lineHasContent = false
        while let chunk = try? h.read(upToCount: 8 << 20), !chunk.isEmpty {
            chunk.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                let bytes = buf.bindMemory(to: UInt8.self)
                for i in 0..<bytes.count {
                    if bytes[i] == 0x0A {
                        let end = pos + UInt64(i)
                        if lineHasContent { offsets.append(lineStart); ends.append(end) }
                        lineStart = end + 1
                        lineHasContent = false
                    } else if !lineHasContent, bytes[i] != 0x20, bytes[i] != 0x0D {
                        lineHasContent = true
                    }
                }
            }
            pos += UInt64(chunk.count)
        }
        if lineHasContent { offsets.append(lineStart); ends.append(pos) }
        return LineIndex(url: url, offsets: offsets, ends: ends)
    }

    static func readLines(_ index: LineIndex, rows: [Int]) -> [(Int, String)] {
        guard let h = try? FileHandle(forReadingFrom: index.url) else { return [] }
        defer { try? h.close() }
        var out: [(Int, String)] = []
        for r in rows where r >= 0 && r < index.count {
            try? h.seek(toOffset: index.offsets[r])
            let len = Int(index.ends[r] - index.offsets[r])
            if let d = try? h.read(upToCount: len) { out.append((r, String(decoding: d, as: UTF8.self))) }
        }
        return out
    }

    /// Rows whose raw text contains `query` (case-insensitive), at most `limit`.
    static func search(_ index: LineIndex, query: String, limit: Int = 2000) -> [Int] {
        guard let h = try? FileHandle(forReadingFrom: index.url), !query.isEmpty else { return [] }
        defer { try? h.close() }
        var hits: [Int] = []
        let needle = query.lowercased()
        var row = 0
        var carry = Data()
        var lineNo = 0
        while let chunk = try? h.read(upToCount: 8 << 20), !chunk.isEmpty {
            var data = carry + chunk
            guard let lastNL = data.lastIndex(of: 0x0A) else { carry = data; continue }
            carry = data.suffix(from: lastNL + 1)
            data = data.prefix(upTo: lastNL)
            for line in data.split(separator: 0x0A, omittingEmptySubsequences: false) {
                defer { lineNo += 1 }
                guard line.contains(where: { $0 != 0x20 && $0 != 0x0D }) else { continue }
                if String(decoding: line, as: UTF8.self).lowercased().contains(needle) {
                    hits.append(row)
                    if hits.count >= limit { return hits }
                }
                row += 1
            }
            if Task.isCancelled { return hits }
        }
        if !carry.isEmpty, String(decoding: carry, as: UTF8.self).lowercased().contains(needle) { hits.append(row) }
        return hits
    }

    /// Counts of a top-level field's values across every row.
    static func facet(_ index: LineIndex, key: String, maxRows: Int = 400_000) -> [(String, Int)] {
        var counts: [String: Int] = [:]
        let step = 2000
        var start = 0
        while start < min(index.count, maxRows) {
            let rows = Array(start..<min(start + step, index.count))
            for (_, line) in readLines(index, rows: rows) {
                guard let d = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                counts[describe(obj[key]), default: 0] += 1
            }
            start += step
            if Task.isCancelled { break }
        }
        return counts.sorted { $0.value > $1.value }
    }

    /// Top-level keys of the first rows that hold short scalar values — the
    /// fields worth grouping by.
    static func facetKeys(_ index: LineIndex) -> [String] {
        var keys: [String: Int] = [:]
        for (_, line) in readLines(index, rows: Array(0..<min(index.count, 50))) {
            guard let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            for (k, v) in obj {
                if v is String, (v as? String).map({ $0.count < 80 }) == true { keys[k, default: 0] += 1 }
                else if v is NSNumber { keys[k, default: 0] += 1 }
            }
        }
        let preferred = ["task_type", "notebook", "kind", "origin", "reason_class", "thinking_mode", "cat", "category", "source"]
        return keys.keys.sorted { a, b in
            let ia = preferred.firstIndex(of: a) ?? 99, ib = preferred.firstIndex(of: b) ?? 99
            return ia == ib ? a < b : ia < ib
        }
    }

    static func describe(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull: return "∅"
        case let s as String: return s.isEmpty ? "\"\"" : s
        case let n as NSNumber: return n.stringValue
        default: return "…"
        }
    }

    // MARK: safetensors

    struct TensorSummary: Sendable {
        let tensors: Int
        let parameters: Int64
        let dtypes: [String: Int]
        let metadata: [String: String]
    }

    /// The JSON header of a .safetensors file: names, dtypes and shapes —
    /// read without touching the weights.
    static func safetensorsHeader(_ url: URL) -> TensorSummary? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let lenData = try? h.read(upToCount: 8), lenData.count == 8 else { return nil }
        let len = lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        guard len < 100_000_000, let header = try? h.read(upToCount: Int(len)),
              let obj = try? JSONSerialization.jsonObject(with: header) as? [String: Any] else { return nil }
        var params: Int64 = 0
        var dtypes: [String: Int] = [:]
        var meta: [String: String] = [:]
        var n = 0
        for (k, v) in obj {
            if k == "__metadata__" {
                for (mk, mv) in (v as? [String: Any]) ?? [:] { meta[mk] = "\(mv)" }
                continue
            }
            guard let t = v as? [String: Any] else { continue }
            n += 1
            dtypes[t["dtype"] as? String ?? "?", default: 0] += 1
            let shape = (t["shape"] as? [NSNumber])?.map(\.int64Value) ?? []
            params += shape.reduce(1, *)
        }
        return TensorSummary(tensors: n, parameters: params, dtypes: dtypes, metadata: meta)
    }
}
