// ============================================================
// StreamFilter.swift
// AROAsk - the part of a generation a reader should see, as it arrives (GitLab #935)
// ============================================================
//
// At ~13 tok/s a 600-token answer is 45 s of nothing on screen, minutes with
// thinking. Streaming fixes that, but not every token is for the reader: a
// `<think>` span is the model's scratchpad and a `<tool_call>` span is a
// request to the harness. Both still have to arrive whole — the call is parsed
// and the thinking stripped from the full text afterwards — so the filter only
// decides what to *show*, and holds back the few characters that might be the
// start of a tag until it knows.

import Foundation

/// Splits a stream of text deltas into what is shown and what is not.
public struct VisibleTextFilter: Sendable {

    /// Spans that are never shown, by their opening and closing tags.
    static let hiddenSpans: [(open: String, close: String)] = [
        ("<think>", "</think>"),
        ("<tool_call>", "</tool_call>"),
    ]

    private var pending = ""
    private var insideClose: String?
    /// Everything shown so far.
    public private(set) var shown = ""

    public init() {}

    /// Feed a delta; returns the newly visible text (possibly empty).
    public mutating func feed(_ delta: String) -> String {
        pending += delta
        var out = ""
        while !pending.isEmpty {
            if let close = insideClose {
                guard let r = pending.range(of: close) else {
                    // Keep only what could still be the start of the close tag.
                    pending = String(pending.suffix(close.count - 1))
                    break
                }
                pending = String(pending[r.upperBound...])
                insideClose = nil
                continue
            }
            // The earliest opening tag in what is pending.
            let next = Self.hiddenSpans
                .compactMap { span in pending.range(of: span.open).map { ($0, span.close) } }
                .min { $0.0.lowerBound < $1.0.lowerBound }
            if let (r, close) = next {
                out += pending[..<r.lowerBound]
                pending = String(pending[r.upperBound...])
                insideClose = close
                continue
            }
            // No complete tag: show all but a suffix that may begin one.
            let hold = Self.partialTagSuffixLength(pending)
            out += pending.dropLast(hold)
            pending = String(pending.suffix(hold))
            break
        }
        shown += out
        return out
    }

    /// End of stream: whatever is pending outside a hidden span is shown.
    public mutating func finish() -> String {
        defer { pending = "" }
        guard insideClose == nil else { return "" }
        shown += pending
        return pending
    }

    /// The length of the longest suffix of `text` that is a proper prefix of
    /// an opening tag.
    static func partialTagSuffixLength(_ text: String) -> Int {
        var best = 0
        for span in hiddenSpans {
            let tag = span.open
            for n in stride(from: min(tag.count - 1, text.count), through: 1, by: -1)
            where text.hasSuffix(tag.prefix(n)) {
                best = max(best, n)
                break
            }
        }
        return best
    }
}

/// Prints the visible part of a streamed generation and notes when the first
/// visible character arrived.
final class StreamPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var filter = VisibleTextFilter()
    private let started: Date
    private let sink: @Sendable (String) -> Void
    private(set) var firstVisible: Date?

    init(started: Date, sink: @escaping @Sendable (String) -> Void) {
        self.started = started
        self.sink = sink
    }

    func feed(_ delta: String) {
        lock.lock()
        let visible = filter.feed(delta)
        if !visible.isEmpty, firstVisible == nil,
           !visible.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            firstVisible = Date()
        }
        lock.unlock()
        if !visible.isEmpty { sink(visible) }
    }

    /// Flush, and return everything that was shown.
    func finish() -> String {
        lock.lock()
        let rest = filter.finish()
        let shown = filter.shown
        lock.unlock()
        if !rest.isEmpty { sink(rest) }
        return shown
    }

    var secondsToFirstVisible: Double? {
        lock.lock(); defer { lock.unlock() }
        return firstVisible.map { $0.timeIntervalSince(started) }
    }
}
