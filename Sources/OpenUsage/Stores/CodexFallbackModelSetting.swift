import Foundation
import Observation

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

    /// Nothing has been recorded yet: the settings have just opened.
    var isFirst: Bool { previous == nil }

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

/// Fork: re-prices the Codex cards for the settings section. The work is never cancelled, so leaving the
/// screen can't strand a card on its old prices.
@MainActor @Observable
final class CodexFallbackRecalculation {
    private(set) var isApplying = false
    @ObservationIgnored private var state = CodexFallbackPricingRefreshState()
    @ObservationIgnored private var latestRound = 0

    /// Requests a new pass for every card at once when the choice or its availability changed. A change
    /// made meanwhile drops the earlier results; `isApplying` stays on until the last change is done.
    @discardableResult
    func update(
        model: String, options: [PricingFallbackOption], dataStore: WidgetDataStore, cardIDs: [String]
    ) -> Task<Void, Never>? {
        // Opening the settings re-prices a saved choice, but the choice is the same: a refresh already in
        // flight used it and may publish.
        let isOpening = state.isFirst
        guard state.update(model: model, options: options) else { return nil }
        let refreshes = cardIDs.map {
            dataStore.refreshAfterSettingsChange(providerID: $0, keepingInFlight: isOpening)
        }
        latestRound += 1
        isApplying = true
        return Task { [round = latestRound] in
            for refresh in refreshes { await refresh.value }
            if round == latestRound { isApplying = false }
        }
    }
}
