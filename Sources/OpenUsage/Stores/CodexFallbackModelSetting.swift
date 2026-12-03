import Foundation

enum CodexFallbackModelSetting {
    static let key = "openusage.codex.fallbackModel"
    static let none = ""

    static func current(defaults: UserDefaults = .standard) -> String? {
        let value = defaults.string(forKey: key) ?? none
        return value.isEmpty ? nil : value
    }

    /// Reset All Settings: back to None, and every Codex card re-prices its history without the
    /// fallback right away, so no total keeps an estimate the user no longer has selected.
    @MainActor @discardableResult
    static func reset(defaults: UserDefaults = .standard, dataStore: WidgetDataStore, cardIDs: [String]) -> [Task<Void, Never>] {
        defaults.removeObject(forKey: key)
        return cardIDs
            .filter { ProviderAccountID.family(of: $0) == "codex" }
            .map { dataStore.refreshAfterSettingsChange(providerID: $0) }
    }
}

/// Recalculate for a changed choice or availability, including a saved choice when settings open.
struct CodexFallbackPricingRefreshState {
    private var previous: Selection?

    mutating func update(model: String, options: [PricingFallbackOption]) -> Bool {
        let selection = Selection(model: model, available: options.contains { $0.id == model })
        defer { previous = selection }
        return previous != selection && (previous != nil || !model.isEmpty)
    }

    private struct Selection: Equatable {
        let model: String
        let available: Bool
    }
}
