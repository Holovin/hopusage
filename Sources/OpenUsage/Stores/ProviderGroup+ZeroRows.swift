import Foundation

/// Fork: a row with nothing left (Rate Limit Resets, Codex's Extra Usage) takes no space on the card.
/// The metric stays enabled, so it keeps being fetched and the row comes back with the first reset or
/// credit granted. An unknown value ("No data") is not zero and keeps its row.
extension ProviderGroup {
    @MainActor
    func hidingZeroRows(layout: LayoutStore, dataStore: WidgetDataStore) -> ProviderGroup {
        func isShown(_ widget: PlacedWidget) -> Bool {
            // Only the metrics that can hide are resolved here; the card resolves every row itself.
            guard let descriptor = layout.descriptor(for: widget), descriptor.sample.hidesRowAtZero
            else { return true }
            return !dataStore.data(for: descriptor).isRowHiddenAtZero
        }
        let always = alwaysShownWidgets.filter(isShown)
        let expanded = expandedWidgets.filter(isShown)
        // Same rule as `LayoutStore.displayGroups`: On Demand rows left on their own are promoted, so a
        // collapsed card is never empty while it has something to show.
        return always.isEmpty
            ? ProviderGroup(provider: provider, alwaysShownWidgets: expanded, expandedWidgets: [])
            : ProviderGroup(provider: provider, alwaysShownWidgets: always, expandedWidgets: expanded)
    }
}
