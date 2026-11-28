// ============================================================
// AROCalendarTests.swift
// Issue #451 — Foundation-free proleptic-Gregorian calendar.
// ============================================================
//
// Validates AROCalendar (UTC / fixed-offset) byte-for-byte against Foundation's
// gregorian Calendar in UTC — the same "verify vs Foundation" approach phase 3a
// used for AROISO8601. Foundation is available in the test target (macOS), so it
// serves as the oracle; AROCalendar must match it for the units and arithmetic
// the DateTime module relies on.

import XCTest
@testable import ARORuntime
import Foundation

final class AROCalendarTests: XCTestCase {

    private var utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    /// A spread of instants: epoch, pre-1970, a leap day, year boundaries,
    /// far future, and fractional seconds.
    private let samples: [TimeInterval] = [
        0,                    // 1970-01-01T00:00:00Z (Thursday)
        1,                    // just after epoch
        -1,                   // 1969-12-31T23:59:59Z
        -86_400,              // 1969-12-31
        951_782_400,          // 2000-02-29 (leap day)
        1_582_934_400,        // 2020-02-29 (leap day)
        1_609_459_199,        // 2020-12-31T23:59:59Z
        1_700_000_000.75,     // fractional
        4_102_444_800,        // 2100-01-01 (non-leap century)
        -2_208_988_800,       // 1900-01-01
        253_402_300_799,      // 9999-12-31T23:59:59Z
    ]

    func testComponentsMatchFoundation() {
        for ts in samples {
            let d = Date(timeIntervalSince1970: ts)
            let c = AROCalendar.components(from: d)
            XCTAssertEqual(c.year,    utc.component(.year, from: d),    "year @\(ts)")
            XCTAssertEqual(c.month,   utc.component(.month, from: d),   "month @\(ts)")
            XCTAssertEqual(c.day,     utc.component(.day, from: d),     "day @\(ts)")
            XCTAssertEqual(c.hour,    utc.component(.hour, from: d),    "hour @\(ts)")
            XCTAssertEqual(c.minute,  utc.component(.minute, from: d),  "minute @\(ts)")
            XCTAssertEqual(c.second,  utc.component(.second, from: d),  "second @\(ts)")
            XCTAssertEqual(c.weekday, utc.component(.weekday, from: d), "weekday @\(ts)")
            XCTAssertEqual(c.dayOfYear, utc.ordinality(of: .day, in: .year, for: d), "dayOfYear @\(ts)")
        }
    }

    func testDateFromComponentsMatchesFoundation() {
        let cases: [(Int, Int, Int, Int, Int, Int)] = [
            (1970, 1, 1, 0, 0, 0),
            (2000, 2, 29, 12, 30, 15),
            (2024, 12, 31, 23, 59, 59),
            (1899, 6, 15, 8, 0, 0),
            (2100, 3, 1, 0, 0, 1),
        ]
        for (y, m, dd, h, mi, s) in cases {
            let mine = AROCalendar.date(year: y, month: m, day: dd, hour: h, minute: mi, second: s)
            var comp = DateComponents()
            comp.year = y; comp.month = m; comp.day = dd; comp.hour = h; comp.minute = mi; comp.second = s
            let ref = utc.date(from: comp)!
            XCTAssertEqual(mine, ref, "date(\(y)-\(m)-\(dd) \(h):\(mi):\(s))")
        }
    }

    func testAddingUnitsMatchesFoundation() {
        let base = Date(timeIntervalSince1970: 1_582_934_400) // 2020-02-29
        let checks: [(AROCalendar.AddUnit, Calendar.Component, Int)] = [
            (.second, .second, 90), (.minute, .minute, -75), (.hour, .hour, 50),
            (.day, .day, 400), (.week, .weekOfYear, 3),
            (.month, .month, 1),   // 2020-02-29 + 1 month → clamps to 2020-03-29
            (.month, .month, 12),  // → 2021-02-28 (clamp)
            (.year, .year, 1),     // 2020-02-29 + 1y → 2021-02-28 (clamp)
            (.year, .year, 4),     // → 2024-02-29
        ]
        for (mine, fnd, v) in checks {
            let a = AROCalendar.date(byAdding: mine, value: v, to: base)
            let b = utc.date(byAdding: fnd, value: v, to: base)!
            XCTAssertEqual(a, b, "adding \(v) \(fnd)")
        }
    }

    func testFixedOffsetMatchesFoundation() {
        // A fixed +05:30 zone must break down identically in both.
        let offset = 5 * 3600 + 30 * 60
        var offCal = Calendar(identifier: .gregorian)
        offCal.timeZone = TimeZone(secondsFromGMT: offset)!
        for ts in samples where ts >= 0 && ts < 253_402_300_799 {
            let d = Date(timeIntervalSince1970: ts)
            let c = AROCalendar.components(from: d, offsetSeconds: offset)
            XCTAssertEqual(c.year,  offCal.component(.year, from: d),  "off year @\(ts)")
            XCTAssertEqual(c.month, offCal.component(.month, from: d), "off month @\(ts)")
            XCTAssertEqual(c.day,   offCal.component(.day, from: d),   "off day @\(ts)")
            XCTAssertEqual(c.hour,  offCal.component(.hour, from: d),  "off hour @\(ts)")
            XCTAssertEqual(c.minute, offCal.component(.minute, from: d), "off minute @\(ts)")
        }
    }

    func testLeapYearAndMonthLengths() {
        XCTAssertTrue(AROCalendar.isLeapYear(2000))
        XCTAssertFalse(AROCalendar.isLeapYear(1900))
        XCTAssertTrue(AROCalendar.isLeapYear(2024))
        XCTAssertEqual(AROCalendar.daysInMonth(year: 2024, month: 2), 29)
        XCTAssertEqual(AROCalendar.daysInMonth(year: 2023, month: 2), 28)
        XCTAssertEqual(AROCalendar.daysInMonth(year: 2024, month: 4), 30)
    }
}
