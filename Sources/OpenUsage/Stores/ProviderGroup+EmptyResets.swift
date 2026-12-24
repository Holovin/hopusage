import Foundation

/// Fork: a Rate Limit Resets row with no resets left takes no space on the card. The metric stays
/// enabled, so its count keeps being fetched and the row comes back with the first reset granted.
/// An unknown count ("No data") is not zero and keeps its row.
extension ProviderGroup {
    @MainActor
    func hidingEmptyResets(layout: LayoutStore, dataStore: WidgetDataStore) -> ProviderGroup {
        func isShown(_ widget: PlacedWidget) -> Bool {
            // Only the resets metric is resolved here; the card resolves every row itself.
            guard let descriptor = layout.descriptor(for: widget), descriptor.sample.showsResetExpiries
            else { return true }
            return !dataStore.data(for: descriptor).hasNoResetsLeft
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
