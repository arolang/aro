// ============================================================
// RegexCache.swift
// ARO Runtime - Compiled Swift Regex cache (Foundation-free)
// ============================================================
//
// Part of the static-linking effort (see Compat/README.md). Previously this
// cached `NSRegularExpression`, which lives in full `Foundation` and pulls in
// ICU — a blocker to statically linking `libARORuntime.a`. It now compiles and
// caches the standard library's `Regex`, which needs no Foundation and no ICU.

/// Regex compilation flags, mirroring the subset of `NSRegularExpression.Options`
/// the runtime actually used. Kept as an `OptionSet` so the existing
/// flag-string parsing (`"i"`/`"s"`/`"m"`) at the call sites is unchanged.
public struct ARORegexOptions: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Case-insensitive matching (ICU `i`).
    public static let caseInsensitive          = ARORegexOptions(rawValue: 1 << 0)
    /// `.` matches line separators (ICU `s` / dotall).
    public static let dotMatchesLineSeparators = ARORegexOptions(rawValue: 1 << 1)
    /// `^`/`$` match at line boundaries (ICU `m` / multiline).
    public static let anchorsMatchLines        = ARORegexOptions(rawValue: 1 << 2)
}

/// Thread-safe cache for compiled `Regex` instances, keyed by (pattern, options)
/// so identical compilations are reused.
public final class RegexCache: @unchecked Sendable {
    public static let shared = RegexCache()

    private let lock = AROLock()
    private var store: [String: Regex<AnyRegexOutput>] = [:]
    private let limit = 512

    public init() {}

    /// Return a cached compiled `Regex`, compiling and caching on first access.
    public func regex(
        _ pattern: String,
        options: ARORegexOptions = []
    ) throws -> Regex<AnyRegexOutput> {
        let key = "\(options.rawValue)\u{0}\(pattern)"
        lock.lock()
        if let hit = store[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        var compiled = try Regex(pattern)
        if options.contains(.caseInsensitive)          { compiled = compiled.ignoresCase() }
        if options.contains(.dotMatchesLineSeparators) { compiled = compiled.dotMatchesNewlines() }
        if options.contains(.anchorsMatchLines)        { compiled = compiled.anchorsMatchLineEndings() }

        lock.lock()
        // Coarse memory bound: clear wholesale when the cap is hit. Matches the
        // spirit of the old NSCache countLimit without per-entry LRU bookkeeping.
        if store.count >= limit { store.removeAll(keepingCapacity: true) }
        store[key] = compiled
        lock.unlock()
        return compiled
    }

    /// Convenience for the dominant call-site pattern: does `string` contain a
    /// match for `pattern`? Returns `false` on an invalid pattern (as the old
    /// `firstMatch(...) != nil` sites did in their `catch`).
    public func matches(
        _ pattern: String,
        in string: String,
        options: ARORegexOptions = []
    ) -> Bool {
        guard let re = try? regex(pattern, options: options) else { return false }
        return string.contains(re)
    }

    /// First matched range of `pattern` in `string`, or `nil`. Foundation-free
    /// equivalent of `String.range(of:options:.regularExpression)`.
    public func firstRange(
        of pattern: String,
        in string: String,
        options: ARORegexOptions = []
    ) -> Range<String.Index>? {
        guard let re = try? regex(pattern, options: options) else { return nil }
        return string.firstRange(of: re)
    }

    /// Replace every match of `pattern` with the literal `replacement`
    /// (no `$n` expansion). Foundation-free equivalent of
    /// `replacingOccurrences(of:with:options:.regularExpression)`.
    public func replacingAll(
        in string: String,
        pattern: String,
        with replacement: String,
        options: ARORegexOptions = []
    ) -> String {
        guard let re = try? regex(pattern, options: options) else { return string }
        return string.replacing(re, with: replacement)
    }

    /// Replace every non-overlapping match of `pattern` in `string` with
    /// `template`, expanding `$0…$9` backreferences to captured groups.
    /// Foundation-free equivalent of
    /// `NSRegularExpression.stringByReplacingMatches(withTemplate:)`.
    public func replacingMatches(
        in string: String,
        pattern: String,
        template: String,
        options: ARORegexOptions = []
    ) -> String {
        guard let re = try? regex(pattern, options: options) else { return string }
        var result = ""
        var cursor = string.startIndex
        for match in string.matches(of: re) {
            result += string[cursor..<match.range.lowerBound]
            result += Self.expand(template: template, match: match)
            cursor = match.range.upperBound
        }
        result += string[cursor...]
        return result
    }

    /// Expand a `$n` template against a match's captured groups.
    private static func expand(template: String, match: Regex<AnyRegexOutput>.Match) -> String {
        let output = match.output
        var out = ""
        var i = template.startIndex
        while i < template.endIndex {
            let c = template[i]
            let next = template.index(after: i)
            if c == "$", next < template.endIndex, let digit = template[next].wholeNumberValue {
                if digit < output.count, let sub = output[digit].substring {
                    out += String(sub)
                }
                i = template.index(after: next)
            } else {
                out.append(c)
                i = next
            }
        }
        return out
    }

    /// Escape regex metacharacters in `s` so it matches literally.
    /// Foundation-free equivalent of `NSRegularExpression.escapedPattern(for:)`.
    public static func escapedPattern(for s: String) -> String {
        let metacharacters: Set<Character> = ["\\", "^", "$", ".", "|", "?", "*", "+", "(", ")", "[", "]", "{", "}"]
        var out = ""
        out.reserveCapacity(s.count)
        for c in s {
            if metacharacters.contains(c) { out.append("\\") }
            out.append(c)
        }
        return out
    }
}

extension String {
    /// First range matching `pattern`, or `nil`. Foundation-free replacement for
    /// `range(of:options:.regularExpression)`, routed through `RegexCache`.
    func regexFirstRange(_ pattern: String, options: ARORegexOptions = []) -> Range<String.Index>? {
        RegexCache.shared.firstRange(of: pattern, in: self, options: options)
    }
}
