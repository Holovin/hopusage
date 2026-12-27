import XCTest
@testable import OpenUsage

/// The accumulator remembers the days it has seen; its key must equal the static `dayKey` for every date.
final class DailyUsageAccumulatorDayKeyTests: XCTestCase {
    private func calendar(_ zone: String, _ identifier: Calendar.Identifier = .gregorian) throws -> Calendar {
        var calendar = Calendar(identifier: identifier)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone), zone)
        return calendar
    }

    private func date(_ iso: String) throws -> Date {
        try XCTUnwrap(OpenUsageISO8601.date(from: iso), iso)
    }

    /// Every half hour for three days on each side of `center`, plus values just around each of those.
    private func dates(around center: Date) -> [Date] {
        stride(from: -72 * 3600.0, through: 72 * 3600, by: 1800).flatMap { offset -> [Date] in
            let base = center.timeIntervalSinceReferenceDate + offset
            return [
                base, base.nextUp, base.nextDown, base + 0.0005, base - 1e-7, base - 1e-6,
                base - 0.0005, base - 0.001, base - 0.0011, base - 0.5, base + 30, base - 30
            ].map(Date.init(timeIntervalSinceReferenceDate:))
        }
    }

    /// One accumulator for all dates, in time order and then shuffled, so every date is also looked up
    /// among days remembered from the others.
    private func assertMatches(_ dates: [Date], _ calendar: Calendar, line: UInt = #line) {
        var generator = SeededGenerator(state: 42)
        for ordered in [dates.sorted(), dates.sorted(by: >), dates.shuffled(using: &generator)] {
            var accumulator = DailyUsageAccumulator(calendar: calendar)
            for _ in 0..<2 {
                let wrong = ordered.first {
                    accumulator.dayKey(from: $0) != DailyUsageAccumulator.dayKey(from: $0, calendar: calendar)
                }
                XCTAssertNil(wrong, "\(calendar.timeZone.identifier) \(calendar.identifier)", line: line)
            }
        }
    }

    func testMatchesTheStaticKeyAroundUnusualDays() throws {
        let cases = [
            // 23 and 25 hours; half-hour offset and half-hour clock change.
            ("Europe/Berlin", "2026-03-29T01:00:00Z"), ("Europe/Berlin", "2026-10-25T01:00:00Z"),
            ("Asia/Kolkata", "2026-01-01T18:30:00Z"), ("Asia/Kathmandu", "2026-01-01T18:15:00Z"),
            ("Australia/Lord_Howe", "2026-04-04T15:00:00Z"), ("Australia/Lord_Howe", "2026-10-03T15:30:00Z"),
            // Midnight skipped or repeated.
            ("America/Sao_Paulo", "2018-11-04T03:00:00Z"), ("America/Sao_Paulo", "2018-02-18T02:00:00Z"),
            ("Asia/Beirut", "2024-03-30T22:00:00Z"), ("Asia/Beirut", "2024-10-26T21:00:00Z"),
            ("Africa/Cairo", "2024-04-25T22:00:00Z"), ("Africa/Cairo", "2024-10-31T21:00:00Z"),
            // A minute past midnight back to 23:01: the old day continues after the new one began.
            ("America/St_Johns", "2006-10-29T02:31:00Z"),
            // A whole day skipped.
            ("Pacific/Apia", "2011-12-30T10:00:00Z"),
            ("UTC", "2028-02-29T00:00:00Z")
        ]
        for (zone, instant) in cases {
            assertMatches(dates(around: try date(instant)), try calendar(zone))
        }
    }

    func testMatchesTheStaticKeyInOtherCalendars() throws {
        let identifiers: [Calendar.Identifier] = [
            .iso8601, .buddhist, .japanese, .republicOfChina, .hebrew, .islamicUmmAlQura, .persian, .chinese, .indian
        ]
        for identifier in identifiers {
            let sample = dates(around: try date("2026-03-29T01:00:00Z"))
            for zone in ["Europe/Berlin", "Asia/Kathmandu"] {
                assertMatches(sample, try calendar(zone, identifier))
            }
        }
    }

    /// The astronomical Islamic calendar starts this month in the middle of an ordinary 24-hour day.
    func testMatchesTheStaticKeyWhenTheMonthChangesDuringADay() throws {
        let sydney = try calendar("Australia/Sydney", .islamic)
        let morning = try date("2025-04-27T15:00:00Z")
        let afternoon = try date("2025-04-28T05:00:00Z")
        XCTAssertEqual(sydney.startOfDay(for: morning), sydney.startOfDay(for: afternoon))
        XCTAssertNotEqual(
            DailyUsageAccumulator.dayKey(from: morning, calendar: sydney),
            DailyUsageAccumulator.dayKey(from: afternoon, calendar: sydney)
        )
        assertMatches(dates(around: afternoon), sydney)
    }

    /// The last clock change before 2027 in every zone.
    func testMatchesTheStaticKeyInEveryZone() throws {
        let end = try date("2027-01-01T00:00:00Z")
        for zone in TimeZone.knownTimeZoneIdentifiers {
            let calendar = try calendar(zone)
            var change = try date("2005-01-01T00:00:00Z")
            while let next = calendar.timeZone.nextDaylightSavingTimeTransition(after: change), next < end {
                change = next
            }
            let sample = stride(from: -48.0, through: 48, by: 1).flatMap { hour in
                [-0.0005, 0, 1799].map { change.addingTimeInterval(hour * 3600 + $0) }
            }
            assertMatches(sample, calendar)
        }
    }

    func testEachAccumulatorUsesItsOwnCalendar() throws {
        let instant = try date("2024-03-07T23:30:00Z")
        var utc = DailyUsageAccumulator(calendar: try calendar("UTC"))
        var tokyo = DailyUsageAccumulator(calendar: try calendar("Asia/Tokyo"))
        XCTAssertEqual(utc.dayKey(from: instant), "2024-03-07")
        XCTAssertEqual(tokyo.dayKey(from: instant), "2024-03-08")
    }
}

/// Deterministic shuffles, so a failure repeats.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 33)
    }
}
