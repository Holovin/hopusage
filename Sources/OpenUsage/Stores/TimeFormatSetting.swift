import Foundation

/// How wall-clock times read (the absolute reset labels): the system's 12/24-hour convention, or
/// an explicit override — matching the original app's Auto/12h/24h setting.
enum TimeFormatSetting: String, Hashable, Sendable, CaseIterable, UserDefaultsBacked {
    case auto
    case twelveHour = "12h"
    case twentyFourHour = "24h"

    static let key = "timeFormat"
    // Fork default: 24-hour (the original follows the system).
    static var fallback: TimeFormatSetting { .twentyFourHour }

    // `current` (the user's current choice, read live) comes from `UserDefaultsBacked`.

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .twelveHour: return "12-hour"
        case .twentyFourHour: return "24-hour"
        }
    }

    /// Short time string ("5:30 PM" / "17:30") honoring the override, via the locale's hour cycle.
    /// Fork: a 24-hour time always has a two-digit hour ("07:00", not "7:00").
    func shortTime(_ date: Date, base: Locale = .current) -> String {
        var components = Locale.Components(locale: base)
        switch self {
        case .auto:
            break
        case .twelveHour:
            components.hourCycle = .oneToTwelve
        case .twentyFourHour:
            components.hourCycle = .zeroToTwentyThree
        }
        let locale = Locale(components: components)
        if [.zeroToTwentyThree, .oneToTwentyFour].contains(locale.hourCycle) {
            return date.formatted(
                Date.FormatStyle(locale: locale).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
            )
        }
        return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
    }
}
