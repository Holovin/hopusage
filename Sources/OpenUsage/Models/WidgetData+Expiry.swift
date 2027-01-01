import Foundation

extension WidgetData {
    /// Color bands for reset-credit expiries: blue normally, amber under a week, red under 48 hours.
    /// A past-due expiry remains critical until the next refresh drops it from the available list.
    static let expiryWarningWindow: TimeInterval = 7 * 24 * 60 * 60
    static let expiryCriticalWindow: TimeInterval = 48 * 60 * 60

    /// Severity band for a single expiry `timeRemaining` seconds out: red under 48h, amber under a
    /// week, blue beyond. Shared by the row's status dot (soonest expiry) and the resets popover's
    /// per-credit dots, so one credit can never read a different color in the two places.
    static func expirySeverity(secondsRemaining: TimeInterval) -> MeterSeverity {
        if secondsRemaining <= expiryCriticalWindow { return .critical }
        if secondsRemaining <= expiryWarningWindow { return .warning }
        return .normal
    }

    /// Visual status for rows carrying reset-credit expiries. Recomputes on the popover's 30s tick because
    /// the row keeps ticking while it carries expiries.
    func expirySeverity(now: Date = Date()) -> MeterSeverity? {
        guard hasData, let soonest = expiriesAt.min() else { return nil }
        return Self.expirySeverity(secondsRemaining: soonest.timeIntervalSince(now))
    }

    /// Fork: time left until the soonest reset credit expires ("2d 21h"), shown after the status dot
    /// once it turns yellow or red, so the row reads "● 2d 21h · 1 available". `nil` while it's blue.
    func expiryCountdown(now: Date = Date()) -> String? {
        guard let severity = expirySeverity(now: now), severity != .normal,
              let soonest = expiriesAt.min() else { return nil }
        return Formatters.whenLabel(at: soonest, mode: .relative, now: now)
    }

    /// The available reset-credit count backing a `showsResetExpiries` row (its "N available" figure).
    /// Lets the popover tell "no credits" (empty state) from "credits whose per-credit expiries we
    /// couldn't fetch" — the usage-body fallback carries the count but no expiry list, so `expiriesAt`
    /// is empty while the row still reads e.g. "3 available".
    var resetCreditCount: Int {
        Int((selectedValues.first?.number ?? 0).rounded(.down))
    }

    /// Fork: a `hidesRowAtZero` row known to read zero; cards leave it out. False while the value is unknown.
    var isRowHiddenAtZero: Bool {
        hidesRowAtZero && isZeroUsage
    }

    /// Hover tooltip for a row carrying expiry instants (the Codex reset-credit row, "2 available"):
    /// when each credit's reset will expire, following the global relative/absolute mode. One credit →
    /// "Reset expires in 12d 18h" (relative) / "Reset expires Feb 15 at 3:45 PM" (absolute); several →
    /// a numbered list under a "Resets expire in:" / "Resets expire:" header. `nil` when the row carries
    /// no expiries, so non-reset rows fall through to their figures tooltip.
    var expiryTooltip: String? {
        guard hasData, !expiriesAt.isEmpty else { return nil }
        let now = Date()
        let sorted = expiriesAt.sorted()
        if sorted.count == 1 {
            return Formatters.deadlineLabel("Reset expires", at: sorted[0], mode: resetDisplayMode, now: now)
        }
        let entries = sorted.enumerated().compactMap { index, date -> String? in
            Formatters.whenLabel(at: date, mode: resetDisplayMode, now: now).map { "\(index + 1). \($0)" }
        }
        guard !entries.isEmpty else { return nil }
        // The header carries the verb; "in" only fits the relative durations beneath it (absolute
        // entries already read "Feb 15 at 3:45 PM").
        let header = resetDisplayMode == .relative ? "Resets expire in:" : "Resets expire:"
        return ([header] + entries).joined(separator: "\n")
    }
}
