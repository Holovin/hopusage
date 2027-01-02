import Foundation

/// Fork: how often the OpenCode card's API Balance row fetches its spend, set in Customize ▸ OpenCode.
/// The export changes slowly, so polling it on the regular 5-minute cadence only repeats the same answer;
/// the row keeps its last result between fetches (see `OpenCodeConsoleUsage`), and saving a new key
/// fetches right away.
enum APIProviderRefreshSetting: String, Hashable, Sendable, CaseIterable, UserDefaultsBacked {
    case fifteenMinutes = "15m"
    case thirtyMinutes = "30m"
    case oneHour = "1h"
    case twoHours = "2h"
    case fourHours = "4h"
    case eightHours = "8h"

    /// Prefix of the per-card keys (`<key>.<card id>`).
    static let key = "openusage.apiProviderRefresh"
    static var fallback: APIProviderRefreshSetting { .twoHours }

    static func key(cardID: String) -> String { "\(key).\(cardID)" }

    static func current(cardID: String, defaults: UserDefaults = .standard) -> APIProviderRefreshSetting {
        defaults.enumValue(forKey: key(cardID: cardID), default: fallback)
    }

    /// Clears every card's interval (Reset All Settings).
    static func removeAll(from defaults: UserDefaults = .standard) {
        for stored in defaults.dictionaryRepresentation().keys where stored.hasPrefix(key + ".") {
            defaults.removeObject(forKey: stored)
        }
    }

    var interval: TimeInterval {
        switch self {
        case .fifteenMinutes: return 15 * 60
        case .thirtyMinutes: return 30 * 60
        case .oneHour: return 60 * 60
        case .twoHours: return 2 * 60 * 60
        case .fourHours: return 4 * 60 * 60
        case .eightHours: return 8 * 60 * 60
        }
    }

    var label: String {
        switch self {
        case .fifteenMinutes: return "15 Minutes"
        case .thirtyMinutes: return "30 Minutes"
        case .oneHour: return "1 Hour"
        case .twoHours: return "2 Hours"
        case .fourHours: return "4 Hours"
        case .eightHours: return "8 Hours"
        }
    }
}

/// Carries a defaults domain into `@Sendable` setting readers. `UserDefaults` is documented as
/// thread-safe but is not annotated `Sendable` in this SDK.
struct SendableDefaults: @unchecked Sendable {
    let defaults: UserDefaults
}
