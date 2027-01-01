import Foundation
import os

/// Shared display formatters for live usage data: the mode-aware deadline/reset phrasing
/// (`deadlineLabel`, `resetRelativeLabel`, `resetAbsoluteLabel`), compact durations, and USD currency.
enum Formatters {
    private struct CurrencyKey: Hashable {
        let code: String
        let digits: Int
    }

    // Only the constructor mutates a formatter. Keep the table bounded for provider-supplied codes.
    private static let currencies = OSAllocatedUnfairLock(initialState: [CurrencyKey: NumberFormatter]())

    private static func currencyFormatter(code: String, digits: Int) -> NumberFormatter {
        let key = CurrencyKey(code: code, digits: digits)
        return currencies.withLock { cache in
            if let cached = cache[key] { return cached }
            let formatter = NumberFormatter()
            formatter.numberStyle = .currency
            formatter.currencyCode = code
            formatter.locale = Locale(identifier: "en_US")
            formatter.maximumFractionDigits = digits
            formatter.minimumFractionDigits = digits
            if cache.count >= 32 { cache.removeAll(keepingCapacity: true) }
            cache[key] = formatter
            return formatter
        }
    }

    static func currency(_ amount: Double, fractionDigits: Int = 2, currencyCode: String? = nil) -> String {
        let f = currencyFormatter(code: currencyCode ?? "USD", digits: fractionDigits)
        // The fallback must also respect the requested precision: a raw "$\(amount)" would leak the
        // double's full decimals (e.g. "$180.168"), which is exactly the rounding glitch we're fixing.
        return f.string(from: amount as NSNumber) ?? "$\(String(format: "%.\(fractionDigits)f", amount))"
    }

    /// The symbol a currency code prints with ("$" for USD, "€" for EUR). `nil` means USD.
    static func currencySymbol(_ currencyCode: String?) -> String {
        guard let currencyCode, currencyCode.uppercased() != "USD" else { return "$" }
        let code = currencyCode.uppercased()
        return currencyFormatter(code: code, digits: 2).currencySymbol ?? code
    }

    /// The app's compact day/month, e.g. "21 Jun" — no year. Fork: the day always comes first, whatever
    /// the locale's order (the US "Jun 21" read oddly); the month name stays localized. Shared so every
    /// short calendar date (reset deadlines, the Usage Trend axis) reads the same and changes in one place.
    static func monthDayLabel(_ date: Date, calendar: Calendar = .current) -> String {
        let month = date.formatted(Date.FormatStyle(timeZone: calendar.timeZone).month(.abbreviated))
        return "\(calendar.component(.day, from: date)) \(month)"
    }

    /// The short weekday, e.g. "Wed" — localized.
    static func weekdayLabel(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated))
    }

    /// The one mode-aware deadline phrase, shared by every "<verb> + when" label (reset countdowns,
    /// run-out projections): `.relative` → "<prefix> in 2d 6h", `.absolute` → "<prefix> today
    /// 5:30 PM" / "<prefix> tomorrow 9:00 AM" / "<prefix> Wed 9:00 PM" (under 7 days out) /
    /// "<prefix> 15 Feb 3:45 PM" (ported from the original's `formatResetAbsoluteLabel`; time uses the locale's 12/24-hour convention). An
    /// imminent deadline (≤5 min out relative, past-due absolute) collapses to "<prefix> soon".
    static func deadlineLabel(
        _ prefix: String,
        at date: Date,
        mode: ResetDisplayMode,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard let when = whenLabel(at: date, mode: mode, now: now, calendar: calendar) else { return nil }
        if when == imminent { return "\(prefix) \(when)" }
        switch mode {
        case .relative: return "\(prefix) in \(when)"
        case .absolute: return "\(prefix) \(when)"
        }
    }

    /// The verb-less "when" phrase shared by `deadlineLabel` (which prefixes a verb) and the
    /// reset-credit tooltip (which lists bare entries): `.relative` → "2d 6h" / `imminent`;
    /// `.absolute` → "today 5:30 PM" / "tomorrow 9:00 AM" / "Wed 9:00 PM" (under 7 days out) /
    /// "15 Feb 3:45 PM" / `imminent` (past-due). `nil` only when the duration is non-finite.
    static func whenLabel(
        at date: Date,
        mode: ResetDisplayMode,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        switch mode {
        case .relative:
            let seconds = date.timeIntervalSince(now)
            if seconds <= 5 * 60 { return imminent }
            return countdown(to: date, now: now, calendar: calendar)
        case .absolute:
            guard date.timeIntervalSince(now) > 0 else { return imminent }
            let dayDiff = calendar.dateComponents(
                [.day],
                from: calendar.startOfDay(for: now),
                to: calendar.startOfDay(for: date)
            ).day ?? 0
            // The wall-clock part honors the user's Auto/12h/24h time-format setting.
            let time = TimeFormatSetting.current.shortTime(date)
            if dayDiff <= 0 { return "today \(time)" }
            if dayDiff == 1 { return "tomorrow \(time)" }
            // Under 7 days the weekday is unambiguous: today's own name can only mean a week from now,
            // because a deadline later today reads "today".
            if let weekOut = calendar.date(byAdding: .day, value: 7, to: now), date < weekOut {
                return "\(weekdayLabel(date)) \(time)"
            }
            return "\(monthDayLabel(date, calendar: calendar)) \(time)"
        }
    }

    /// Fork: a past moment — "15:50" today, "Wed 15:50" in the last week, "15 Feb 15:50" before that.
    static func pastTimeLabel(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = TimeFormatSetting.current.shortTime(date)
        let daysAgo = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
        ).day ?? 0
        if daysAgo <= 0 { return time }
        return daysAgo < 7 ? "\(weekdayLabel(date)) \(time)" : "\(monthDayLabel(date, calendar: calendar)) \(time)"
    }

    /// The time left until `date`: calendar months and days once it is a month or more away, like
    /// "3m 12d", and `compactDuration` below that.
    static func countdown(to date: Date, now: Date = Date(), calendar: Calendar = .current) -> String? {
        let left = calendar.dateComponents([.month, .day], from: now, to: date)
        if let months = left.month, months >= 1 { return "\(months)m \(left.day ?? 0)d" }
        return compactDuration(date.timeIntervalSince(now))
    }

    /// The collapsed phrase for a deadline that's past-due or within ~5 minutes — too close to print a
    /// useful countdown. Shared so `deadlineLabel` and any bare-`whenLabel` caller agree on the wording.
    static let imminent = "soon"

    /// Fork: a reset label carries no "Resets" verb — "in 4d 17h", "soon".
    static func resetRelativeLabel(until resetsAt: Date, now: Date = Date()) -> String? {
        bareResetLabel(at: resetsAt, mode: .relative, now: now)
    }

    /// Fork: a reset label carries no "Resets" verb and no "at" — "today 15:50", "Wed 21:00", "soon".
    static func resetAbsoluteLabel(at resetsAt: Date, now: Date = Date(), calendar: Calendar = .current) -> String? {
        bareResetLabel(at: resetsAt, mode: .absolute, now: now, calendar: calendar)
    }

    /// The reset phrase without a verb. Fork: an exact time reads as written ("today 15:50",
    /// "Wed 11:11", "soon"), a countdown too, lowercase ("in 4d 17h").
    private static func bareResetLabel(
        at date: Date,
        mode: ResetDisplayMode,
        now: Date,
        calendar: Calendar = .current
    ) -> String? {
        guard let when = whenLabel(at: date, mode: mode, now: now, calendar: calendar) else { return nil }
        guard mode == .relative else { return when }
        return when == imminent ? when : "in \(when)"
    }

    /// Compact "Xd Yh" / "Xh Ym" / "Xm" duration. At the day scale it always shows two units — the
    /// hours ride along even when zero ("4d 0h") — so a span 4 days + 52 min out never reads as a flat
    /// "4d" that hides the sub-day remainder. Minutes are dropped at the day scale.
    static func compactDuration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        let totalMinutes = max(1, ProviderParse.int((seconds / 60).rounded(.up)) ?? .max)
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}
