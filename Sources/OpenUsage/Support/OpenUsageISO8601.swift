import Foundation

/// Shared ISO-8601 date parsing/formatting used by multiple providers and the local API. Normalizes
/// the various timestamp shapes providers return (space-separated, " UTC" suffix, variable fractional
/// digits) before parsing.
enum OpenUsageISO8601 {
    static func string(from date: Date) -> String {
        formatter(fractionalSeconds: true).string(from: date)
    }

    static func date(from value: String) -> Date? {
        let normalized = normalizeTimestamp(value)
        return formatter(fractionalSeconds: true).date(from: normalized) ??
        formatter(fractionalSeconds: false).date(from: normalized)
    }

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

    /// Head, optional fraction, optional zone; a missing zone means UTC. Compiled once: log scans parse
    /// one timestamp per line.
    private static let timestampRegex = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})?$"#
    )

    // ISO8601DateFormatter is expensive to construct and is hit on every log line and local-API encode, so
    // the two fixed configurations are built once. Log scans parse on several threads at a time, off the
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
