import Foundation
import Testing
@testable import OpenUsage

struct OpenUsageISO8601Tests {
    @Test func parsesZuluISO() {
        let date = OpenUsageISO8601.date(from: "2099-01-01T00:00:00.000Z")
        #expect(date != nil)
    }

    @Test func normalizesMicrosecondsWithoutTimezoneLikeClaudeAPI() {
        let date = OpenUsageISO8601.date(from: "2099-01-01T00:00:00.123456")
        #expect(date != nil)
        #expect(OpenUsageISO8601.string(from: date!) == "2099-01-01T00:00:00.123Z")
    }

    @Test func normalizesSpaceSeparatedUTC() {
        let date = OpenUsageISO8601.date(from: "2099-01-01 00:00:00 UTC")
        #expect(date != nil)
    }

    /// Exact results, including the odd inputs `ISO8601DateFormatter` accepts, rolls over, or rejects.
    @Test func parsesEveryTimestampShapeToTheSameInstant() {
        let newYear2026 = 1_767_225_600.0
        let cases: [(String, Double?)] = [
            // Fractional digits: padded or cut to three, never rounded.
            ("2026-01-01T00:00:00Z", newYear2026),
            ("2026-01-01T00:00:00.1Z", 1_767_225_600.1),
            ("2026-01-01T00:00:00.12Z", 1_767_225_600.12),
            ("2026-01-01T00:00:00.123Z", 1_767_225_600.123),
            ("2026-01-01T00:00:00.123456Z", 1_767_225_600.123),
            ("2026-01-01T00:00:00.123456789Z", 1_767_225_600.123),
            ("2026-01-01T00:00:00.9999Z", 1_767_225_600.999),
            // No zone means UTC.
            ("2026-01-01T00:00:00", newYear2026),
            ("2026-01-01T00:00:00.5", 1_767_225_600.5),
            ("2026-01-01T00:00:00.123456", 1_767_225_600.123),
            // Offsets.
            ("2026-01-01T00:00:00+05:30", 1_767_205_800),
            ("2026-01-01T00:00:00-08:00", 1_767_254_400),
            ("2026-01-01T00:00:00.5+05:30", 1_767_205_800.5),
            ("2026-01-01T00:00:00+0530", 1_767_205_800),
            ("2026-01-01T00:00:00.123+0530", 1_767_205_800.123),
            // Space separator and the " UTC" suffix.
            ("2026-01-01 00:00:00", newYear2026),
            ("2026-11-16 13:02:26.520", 1_794_834_146.52),
            ("2026-01-01 00:00:00 UTC", newYear2026),
            ("2026-01-01 00:00:00.123456 UTC", 1_767_225_600.123),
            ("2026-01-01T00:00:00 UTC", newYear2026),
            ("2026-01-01 00:00:00+00:00", newYear2026),
            ("2026-01-01 00:00:00 +00:00", newYear2026),
            // Surrounding whitespace.
            ("  2026-01-01T00:00:00.123Z \n", 1_767_225_600.123),
            ("\u{A0}2026-01-01T00:00:00Z\r\n", newYear2026),
            // Non-ASCII digits; the last two are also 24 UTF-8 bytes long.
            ("２０２６-01-01T00:00:00.123Z", 1_767_225_600.123),
            ("2026-01-01T00:00:0٠.123Z", 1_767_225_600.123),
            ("2026-01-01T00:00:00.１Z", 1_767_225_600.1),
            ("2026-01-01T00:00:00.1٢Z", 1_767_225_600.12),
            // Calendar edges.
            ("2024-02-29T00:00:00.000Z", 1_709_164_800),
            ("1969-12-31T23:59:59.999Z", -0.001),
            ("1582-10-10T00:00:00.000Z", -12_218_860_800),
            ("0001-01-01T00:00:00.000Z", -62_135_769_600),
            ("10000-01-01T00:00:00Z", 253_402_300_800),
            // Out-of-range fields: some roll over, some fail.
            ("2026-02-29T00:00:00.000Z", 1_772_323_200),
            ("2026-02-30T00:00:00.000Z", 1_772_409_600),
            ("2026-04-31T00:00:00.000Z", 1_777_593_600),
            ("2100-02-29T00:00:00.000Z", 4_107_542_400),
            ("2026-01-01T24:00:00.000Z", 1_767_312_000),
            ("2026-01-01T23:60:00.000Z", nil),
            ("2026-01-01T23:59:60.000Z", nil),
            ("2026-01-00T00:00:00.000Z", nil),
            ("2026-01-32T00:00:00.000Z", nil),
            ("2026-00-01T00:00:00.000Z", nil),
            ("2026-13-01T00:00:00.000Z", nil),
            ("2026-13-01T00:00:00Z", nil),
            // Loose shapes the formatter still reads.
            ("2026-01-01T00:00:00.123z", 1_767_225_600.123),
            ("2026-01-01T00:00:00Z trailing", newYear2026),
            ("2026-01-01T00:00:00Z\njunk", newYear2026),
            ("2026-1-1T00:00:00Z", newYear2026),
            // Unreadable.
            ("", nil),
            ("   ", nil),
            ("garbage", nil),
            ("2026-01-01", nil),
            ("2026-01-01T00:00Z", nil),
            ("2026-01-01t00:00:00Z", nil),
            ("2026-01-01T00:00:00.Z", nil),
            ("2026-01-01T00:00:00,123Z", nil),
            ("junk\n2026-01-01T00:00:00Z", nil),
        ]
        for (value, seconds) in cases {
            let expected = seconds.map { Date(timeIntervalSince1970: $0) }
            #expect(OpenUsageISO8601.date(from: value) == expected, "\(value.debugDescription)")
        }
    }

    @Test func canonicalDateMatchesTheFormatterBitForBit() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var stamps: [String] = []
        // 4000 even steps over 1970...9999. The step is coprime with 1000, so every millisecond value comes up.
        for index in 0..<4000 {
            let milliseconds = index * 63_350_575_199
            stamps.append(formatter.string(from: Date(timeIntervalSince1970: Double(milliseconds) / 1000)))
        }
        for millisecond in 0..<1000 {
            stamps.append("2026-12-27T18:25:59." + String(format: "%03d", millisecond) + "Z")
        }
        // First and last moments of every month, around leap, common, and century years.
        let monthLengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        let leapYears: Set = [1972, 2000, 2024, 2400, 9996]
        for year in leapYears.union([1970, 1971, 1999, 2001, 2026, 2100, 2200, 2300, 9999]) {
            for month in 1...12 {
                let lastDay = monthLengths[month - 1] + (month == 2 && leapYears.contains(year) ? 1 : 0)
                let prefix = String(format: "%04d-%02d-", year, month)
                stamps.append(prefix + "01T00:00:00.000Z")
                stamps.append(prefix + "\(lastDay)T23:59:59.999Z")
            }
        }

        let mismatches = stamps.filter { stamp in
            let expected = formatter.date(from: stamp)?.timeIntervalSinceReferenceDate.bitPattern
            let actual = OpenUsageISO8601.canonicalDate(from: stamp)?.timeIntervalSinceReferenceDate.bitPattern
            return expected == nil || actual != expected
        }
        #expect(mismatches == [])
    }

    @Test func canonicalDateLeavesEveryOtherShapeToTheFormatter() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let stamps = [
            "2026-02-29T00:00:00.000Z", "2026-02-30T00:00:00.000Z", "2024-02-30T00:00:00.000Z",
            "2100-02-29T00:00:00.000Z", "2026-04-31T00:00:00.000Z", "2026-01-32T00:00:00.000Z",
            "2026-01-00T00:00:00.000Z", "2026-00-01T00:00:00.000Z", "2026-13-01T00:00:00.000Z",
            "2026-01-01T24:00:00.000Z", "2026-01-01T23:60:00.000Z", "2026-01-01T23:59:60.000Z",
            "1969-12-31T23:59:59.999Z", "0000-01-01T00:00:00.000Z",
            "2026-01-01t00:00:00.000Z", "2026-01-01T00:00:00.000z", "2026/01/01T00:00:00.000Z",
            "2026-01-01T00:00:00,000Z", "2026-01-01T00-00-00.000Z",
            "+026-01-01T00:00:00.000Z", "2026-01-01T00:00:00.-01Z", "2026-01-01T00:00:0/.000Z",
            "2026-01-01T00:00:0:.000Z",
        ]
        for stamp in stamps {
            #expect(OpenUsageISO8601.canonicalDate(from: stamp) == nil, "\(stamp)")
            #expect(OpenUsageISO8601.date(from: stamp) == formatter.date(from: stamp), "\(stamp)")
        }
        // 24 UTF-8 bytes, but not 24 ASCII characters; the table above pins their instants.
        for stamp in ["2026-01-01T00:00:00.１Z", "2026-01-01T00:00:00.1٢Z"] {
            #expect(stamp.utf8.count == 24)
            #expect(OpenUsageISO8601.canonicalDate(from: stamp) == nil, "\(stamp)")
        }
    }
}
