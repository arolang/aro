//  AROISO8601.swift
//  ARORuntime — static-linking compatibility layer
//
//  Foundation-free ISO 8601 (UTC) formatting and parsing, replacing
//  `ISO8601DateFormatter`, which lives in full `Foundation` and pulls in ICU —
//  a blocker to statically linking `libARORuntime.a`. On this toolchain even
//  `ISO8601FormatStyle` / `TimeZone` / `Calendar` are absent from
//  `FoundationEssentials`, so instead of any Foundation date machinery this
//  works purely on `Date.timeIntervalSince1970` (an Essentials-safe primitive)
//  plus integer arithmetic — the proleptic-Gregorian day-count algorithms of
//  Howard Hinnant (public domain). UTC only, matching
//  `ISO8601DateFormatter`'s `.withInternetDateTime` default.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

public enum AROISO8601 {

    // MARK: - Formatting

    /// Format `date` as `YYYY-MM-DDThh:mm:ss[.fff]Z` in UTC.
    /// Mirrors `ISO8601DateFormatter` (`.withInternetDateTime`, optionally
    /// `.withFractionalSeconds`).
    public static func string(from date: Date, fractionalSeconds: Bool = false) -> String {
        let t = date.timeIntervalSince1970
        let whole = Int(t.rounded(.down))
        var secOfDay = whole % 86_400
        var days = whole / 86_400
        if secOfDay < 0 { secOfDay += 86_400; days -= 1 }

        let (y, m, d) = civilFromDays(days)
        let hh = secOfDay / 3600
        let mm = (secOfDay % 3600) / 60
        let ss = secOfDay % 60

        var out = "\(pad(y, 4))-\(pad(m, 2))-\(pad(d, 2))T\(pad(hh, 2)):\(pad(mm, 2)):\(pad(ss, 2))"
        if fractionalSeconds {
            var millis = Int(((t - Double(whole)) * 1000).rounded())
            if millis > 999 { millis = 999 }
            if millis < 0 { millis = 0 }
            out += ".\(pad(millis, 3))"
        }
        out += "Z"
        return out
    }

    // MARK: - Parsing

    /// Parse an ISO 8601 string into a `Date`. Accepts an optional fractional
    /// part and an optional `Z` or `±hh:mm` offset; a bare `YYYY-MM-DD` is read
    /// as midnight UTC. Returns `nil` if the shape is not recognised.
    public static func date(from string: String) -> Date? {
        let s = trimmed(string)
        guard !s.isEmpty else { return nil }

        // Split date / time on 'T' (or space).
        let dateStr: Substring
        var timeStr: Substring = ""
        if let tIdx = s.firstIndex(where: { $0 == "T" || $0 == "t" || $0 == " " }) {
            dateStr = s[s.startIndex..<tIdx]
            timeStr = s[s.index(after: tIdx)...]
        } else {
            dateStr = s[...]
        }

        let dateParts = dateStr.split(separator: "-", omittingEmptySubsequences: false)
        guard dateParts.count == 3,
              let y = Int(dateParts[0]), let mo = Int(dateParts[1]), let d = Int(dateParts[2]),
              mo >= 1, mo <= 12, d >= 1, d <= 31 else {
            return nil
        }

        var hh = 0, mm = 0, ss = 0
        var frac = 0.0
        var offsetSeconds = 0

        if !timeStr.isEmpty {
            var body = timeStr

            // Trailing timezone: Z, or ±hh:mm / ±hhmm.
            if let last = body.last, last == "Z" || last == "z" {
                body = body.dropLast()
            } else if let signIdx = body.lastIndex(where: { $0 == "+" || $0 == "-" }) {
                let sign: Int = body[signIdx] == "-" ? -1 : 1
                let off = body[body.index(after: signIdx)...].filter { $0 != ":" }
                if off.count >= 2, let oh = Int(off.prefix(2)) {
                    let om = off.count >= 4 ? (Int(off.suffix(2)) ?? 0) : 0
                    offsetSeconds = sign * (oh * 3600 + om * 60)
                }
                body = body[body.startIndex..<signIdx]
            }

            // Fractional seconds.
            if let dot = body.firstIndex(of: ".") {
                let fracStr = body[body.index(after: dot)...]
                if let f = Double("0." + fracStr) { frac = f }
                body = body[body.startIndex..<dot]
            }

            let timeParts = body.split(separator: ":", omittingEmptySubsequences: false)
            if timeParts.count >= 1 { hh = Int(timeParts[0]) ?? 0 }
            if timeParts.count >= 2 { mm = Int(timeParts[1]) ?? 0 }
            if timeParts.count >= 3 { ss = Int(timeParts[2]) ?? 0 }
        }

        let days = daysFromCivil(y, mo, d)
        let total = Double(days * 86_400 + hh * 3600 + mm * 60 + ss - offsetSeconds) + frac
        return Date(timeIntervalSince1970: total)
    }

    // MARK: - Civil <-> day-count (Howard Hinnant, public domain)

    /// Days since 1970-01-01 for a proleptic-Gregorian y/m/d.
    static func daysFromCivil(_ year: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// Proleptic-Gregorian (year, month, day) for a day-count since 1970-01-01.
    static func civilFromDays(_ z0: Int) -> (Int, Int, Int) {
        let z = z0 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        return (m <= 2 ? y + 1 : y, m, d)
    }

    // MARK: - Small helpers (no Foundation)

    private static func pad(_ value: Int, _ width: Int) -> String {
        let neg = value < 0
        var s = String(neg ? -value : value)
        while s.count < width { s = "0" + s }
        return neg ? "-" + s : s
    }

    private static func trimmed(_ s: String) -> String {
        func isWS(_ c: Character) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" }
        var chars = Substring(s)
        while let f = chars.first, isWS(f) { chars = chars.dropFirst() }
        while let l = chars.last, isWS(l) { chars = chars.dropLast() }
        return String(chars)
    }
}
