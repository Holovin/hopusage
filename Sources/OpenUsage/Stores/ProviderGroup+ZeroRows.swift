/// One presentation of a provider. The card, drag preview and screenshot share the same rows.
extension ProviderGroup {
    struct Row {
        let descriptor: WidgetDescriptor
        let data: WidgetData
    }

    struct Resolved {
        let provider: Provider
        let isExpanded: Bool
        let always: [Row]
        let onDemand: [Row]
        let hasExpandedMetrics: Bool

        var hasExpandedContent: Bool { hasExpandedMetrics || !provider.cardLinks.isEmpty }
        var visibleData: [WidgetData] { always.map(\.data) + onDemand.map(\.data) }
    }

    @MainActor
    func resolved(layout: LayoutStore, dataStore: WidgetDataStore) -> Resolved {
        resolved(
            expanded: layout.isProviderExpanded(provider.id), descriptor: layout.descriptor(for:),
            data: dataStore.data(for:), primaryData: dataStore.primaryData(for:)
        )
    }

    /// Keep unknown values visible. Hiding a known zero affects this presentation only, so the
    /// metric stays enabled and returns with the first reset or credit granted.
    func resolved(
        expanded: Bool, descriptor: (PlacedWidget) -> WidgetDescriptor?,
        data: (WidgetDescriptor) -> WidgetData, primaryData: (WidgetDescriptor) -> WidgetData
    ) -> Resolved {
        func row(_ widget: PlacedWidget) -> Row? {
            guard let metric = descriptor(widget) else { return nil }
            let value = data(metric)
            return value.isRowHiddenAtZero ? nil : Row(descriptor: metric, data: value)
        }

        let always = alwaysShownWidgets.compactMap(row)
        if always.isEmpty {
            // Promote the remaining On Demand rows so the collapsed card still shows its metrics.
            return Resolved(
                provider: provider, isExpanded: expanded, always: expandedWidgets.compactMap(row),
                onDemand: [], hasExpandedMetrics: false
            )
        }
        func hasOnDemandRows() -> Bool {
            // Any unconditional row guarantees the caret. Only inspect values if every row can
            // disappear, stop at the first positive or unknown value, and skip companions.
            var conditional: [WidgetDescriptor] = []
            for widget in expandedWidgets {
                guard let metric = descriptor(widget) else { continue }
                if !metric.sample.hidesRowAtZero { return true }
                conditional.append(metric)
            }
            return conditional.contains { !primaryData($0).isRowHiddenAtZero }
        }

        let onDemand = expanded ? expandedWidgets.compactMap(row) : []
        let hasExpandedMetrics = expanded ? !onDemand.isEmpty : hasOnDemandRows()
        return Resolved(
            provider: provider, isExpanded: expanded, always: always,
            onDemand: onDemand, hasExpandedMetrics: hasExpandedMetrics
        )
    }
}
