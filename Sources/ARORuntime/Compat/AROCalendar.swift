//  AROCalendar.swift
//  ARORuntime — static-linking compatibility layer (#451)
//
//  Foundation-free proleptic-Gregorian calendar, replacing the `Calendar`
//  (+ `TimeZone`) machinery used by the DateTime module — neither is present in
//  `FoundationEssentials` on the static-linking toolchain, so they block
//  statically linking `libARORuntime.a`.
//
//  Built on the same public-domain Howard Hinnant day-count core as
//  `AROISO8601` (`daysFromCivil` / `civilFromDays`), plus integer arithmetic.
//
//  Time-zone scope: UTC with a **fixed offset** (seconds east of GMT). This
//  matches `Calendar(identifier: .gregorian)` with a fixed-offset `TimeZone`
//  exactly. Named IANA zones with **DST** are NOT modelled — reproducing DST
//  transitions Foundation-free would require embedding tzdata. Callers holding a
//  named zone should resolve it to an offset (its standard offset) before using
//  this type; the divergence from Foundation is confined to DST-transition
//  instants in such zones.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

public enum AROCalendar {

    /// Broken-down civil fields for an instant at a fixed UTC offset.
    /// `weekday` follows Foundation's convention: 1 = Sunday … 7 = Saturday.
    public struct Components: Sendable, Equatable {
        public var year: Int
        public var month: Int      // 1...12
        public var day: Int        // 1...31
        public var hour: Int       // 0...23
        public var minute: Int     // 0...59
        public var second: Int     // 0...59
        public var weekday: Int    // 1 = Sunday … 7 = Saturday
        public var dayOfYear: Int  // 1...366
    }

    // MARK: - Extraction

    /// Break `date` into civil components at `offsetSeconds` east of GMT.
    public static func components(from date: Date, offsetSeconds: Int = 0) -> Components {
        let t = Int((date.timeIntervalSince1970).rounded(.down)) + offsetSeconds
        var secOfDay = t % 86_400
        var days = t / 86_400
        if secOfDay < 0 { secOfDay += 86_400; days -= 1 }

        let (y, m, d) = AROISO8601.civilFromDays(days)
        let hh = secOfDay / 3600
        let mm = (secOfDay % 3600) / 60
        let ss = secOfDay % 60

        // 1970-01-01 was a Thursday (Foundation weekday 5). Positive-mod the
        // day-count so weekdays are correct for pre-epoch dates too.
        let weekday = ((days % 7) + 7 + 4) % 7 + 1
        let doy = days - AROISO8601.daysFromCivil(y, 1, 1) + 1

        return Components(year: y, month: m, day: d, hour: hh, minute: mm,
                          second: ss, weekday: weekday, dayOfYear: doy)
    }

    /// Extract a single component. Mirrors `Calendar.component(_:from:)` for the
    /// units the DateTime module uses.
    public enum Unit: Sendable { case year, month, day, hour, minute, second, weekday, dayOfYear, weekOfYear }

    public static func component(_ unit: Unit, from date: Date, offsetSeconds: Int = 0) -> Int {
        let c = components(from: date, offsetSeconds: offsetSeconds)
        switch unit {
        case .year: return c.year
        case .month: return c.month
        case .day: return c.day
        case .hour: return c.hour
        case .minute: return c.minute
        case .second: return c.second
        case .weekday: return c.weekday
        case .dayOfYear: return c.dayOfYear
        case .weekOfYear: return weekOfYear(c)
        }
    }

    /// ISO-8601-week-like number matching Foundation's default gregorian
    /// `weekOfYear` (weeks start Sunday; week 1 contains Jan 1).
    private static func weekOfYear(_ c: Components) -> Int {
        // Day-of-year of the Sunday that starts the current week, then /7.
        let jan1Weekday = component(.weekday, from: date(year: c.year, month: 1, day: 1))
        // Offset from the first Sunday on/before Jan 1.
        let adjusted = c.dayOfYear + (jan1Weekday - 1)
        return (adjusted + 6) / 7
    }

    // MARK: - Construction

    /// Build a `Date` from civil fields at `offsetSeconds` east of GMT.
    public static func date(year: Int, month: Int, day: Int,
                            hour: Int = 0, minute: Int = 0, second: Int = 0,
                            offsetSeconds: Int = 0) -> Date {
        let days = AROISO8601.daysFromCivil(year, month, day)
        let total = days * 86_400 + hour * 3600 + minute * 60 + second - offsetSeconds
        return Date(timeIntervalSince1970: Double(total))
    }

    // MARK: - Arithmetic

    public enum AddUnit: Sendable { case second, minute, hour, day, week, month, year }

    /// Add `value` of `unit` to `date`. Linear units (second…week) are pure
    /// offset arithmetic; month/year go through civil math with day-clamping to
    /// the target month's length — matching `Calendar.date(byAdding:value:to:)`
    /// for a fixed-offset zone.
    public static func date(byAdding unit: AddUnit, value: Int, to date: Date,
                            offsetSeconds: Int = 0) -> Date {
        switch unit {
        case .second: return date.addingTimeInterval(Double(value))
        case .minute: return date.addingTimeInterval(Double(value * 60))
        case .hour:   return date.addingTimeInterval(Double(value * 3600))
        case .day:    return date.addingTimeInterval(Double(value * 86_400))
        case .week:   return date.addingTimeInterval(Double(value * 7 * 86_400))
        case .month, .year:
            let c = components(from: date, offsetSeconds: offsetSeconds)
            var y = c.year
            var m = c.month
            if unit == .year {
                y += value
            } else {
                let total = (m - 1) + value
                y += Int((Double(total) / 12).rounded(.down))
                m = ((total % 12) + 12) % 12 + 1
            }
            let d = min(c.day, daysInMonth(year: y, month: m))
            return self.date(year: y, month: m, day: d,
                             hour: c.hour, minute: c.minute, second: c.second,
                             offsetSeconds: offsetSeconds)
        }
    }

    /// Number of days in `month` of `year` (proleptic Gregorian).
    public static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 30
        }
    }

    public static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    /// Midnight (00:00:00) of `date`'s civil day at `offsetSeconds`.
    public static func startOfDay(for date: Date, offsetSeconds: Int = 0) -> Date {
        let c = components(from: date, offsetSeconds: offsetSeconds)
        return self.date(year: c.year, month: c.month, day: c.day, offsetSeconds: offsetSeconds)
    }
}
