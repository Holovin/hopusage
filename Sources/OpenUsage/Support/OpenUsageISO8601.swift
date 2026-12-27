import Foundation

/// Shared ISO-8601 date parsing/formatting used by multiple providers and the local API. Normalizes
/// the various timestamp shapes providers return (space-separated, " UTC" suffix, variable fractional
/// digits) before parsing.
enum OpenUsageISO8601 {
    static func string(from date: Date) -> String {
        formatter(fractionalSeconds: true).string(from: date)
    }

    static func date(from value: String) -> Date? {
        if let date = canonicalDate(from: value) { return date }
        let normalized = normalizeTimestamp(value)
        return formatter(fractionalSeconds: true).date(from: normalized) ??
        formatter(fractionalSeconds: false).date(from: normalized)
    }

    /// Reads exactly `YYYY-MM-DDTHH:MM:SS.mmmZ`, the form usage logs write on every line, without the slow
    /// formatter. Returns nil unless every field is valid, so the general path decides every other input.
    static func canonicalDate(from value: String) -> Date? {
        guard value.utf8.count == canonicalShape.count else { return nil }
        var value = value
        return value.withUTF8 { bytes in
            let digits = UInt8(ascii: "0")...UInt8(ascii: "9")
            guard zip(bytes, canonicalShape).allSatisfy({ byte, shape in
                shape == digits.lowerBound ? digits.contains(byte) : byte == shape
            }) else { return nil }
            func number(_ range: Range<Int>) -> Int {
                bytes[range].reduce(0) { $0 * 10 + Int($1 - digits.lowerBound) }
            }

            let (year, month, day) = (number(0..<4), number(5..<7), number(8..<10))
            let (hour, minute, second) = (number(11..<13), number(14..<16), number(17..<19))
            guard year >= 1970, (1...12).contains(month), hour < 24, minute < 60, second < 60 else { return nil }
            let isLeapYear = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let leapDay = isLeapYear ? 1 : 0
            guard day >= 1, day <= monthLengths[month - 1] + (month == 2 ? leapDay : 0) else { return nil }

            // Leap days in the years 1970..<year, then the days of this year before `day`.
            let pastLeapDays = (year - 1969) / 4 - (year - 1901) / 100 + (year - 1601) / 400
            let days = (year - 1970) * 365 + pastLeapDays
                + monthLengths[..<(month - 1)].reduce(0, +) + (month > 2 ? leapDay : 0) + day - 1
            let seconds = ((days * 24 + hour) * 60 + minute) * 60 + second
            return Date(timeIntervalSince1970: Double(seconds) + Double(number(20..<23)) / 1000)
        }
    }

    /// `0` stands for any ASCII digit.
    private static let canonicalShape = Array("0000-00-00T00:00:00.000Z".utf8)
    private static let monthLengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

    /// Aligns with the JavaScript plugin `ctx.util.toIso` string normalization (Claude `resets_at`, etc.).
    private static func normalizeTimestamp(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }

        if s.contains(" "),
           let range = s.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}"#, options: .regularExpression) {
            s.replaceSubrange(range, with: s[range].replacingOccurrences(of: " ", with: "T"))
        }
        if s.hasSuffix(" UTC") {
            s = String(s.dropLast(4)) + "Z"
        }

        guard let match = timestampRegex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let head = Range(match.range(at: 1), in: s)
        else { return s }

        var frac = ""
        if let range = Range(match.range(at: 2), in: s) {
            var digits = s[range].dropFirst().prefix(3)
            while digits.count < 3 {
                digits.append("0")
            }
            frac = ".\(digits)"
        }
        let zone = Range(match.range(at: 3), in: s).map { String(s[$0]) } ?? "Z"
        return s[head] + frac + zone
    }

    /// Head, optional fraction, optional zone; a missing zone means UTC. Compiled once: a log whose
    /// timestamps `canonicalDate` does not read needs it on every line.
    private static let timestampRegex = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})?$"#
    )

    // ISO8601DateFormatter is expensive to construct and serves every timestamp `canonicalDate` does not
    // read and every formatted date, so the two fixed configurations are built once. Log scans parse on several threads at a time, off the
    // main actor: `ISO8601DateFormatter` is thread-safe for parsing/formatting, and `nonisolated(unsafe)`
    // shares the two instances, which are never changed after creation.
    private nonisolated(unsafe) static let fractionalFormatter = makeFormatter(fractionalSeconds: true)
    private nonisolated(unsafe) static let plainFormatter = makeFormatter(fractionalSeconds: false)

    private static func formatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        fractionalSeconds ? fractionalFormatter : plainFormatter
    }

    private static func makeFormatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter
    }
}
