import SwiftUI

/// The dashboard display: one inset group per provider (System Settings style). A provider's icon + name
/// sits above a rounded container holding its metric rows, so heterogeneous metric sets read as belonging
/// to their provider. Rows are the shared `WidgetRowView`, fed by the same `WidgetDataStore` the menu bar
/// uses.
///
/// Reordering works here directly (no Customize needed): drag any metric row to reorder it within its
/// provider (switched off in the fork, see `dashboardRowsReorder`), or drag a provider's header line to
/// reorder whole providers. Customize stays the discoverable,
/// obvious place to do the same plus toggle metrics on/off. Both surfaces use the same local gesture/geometry
/// helper so they work inside the menu-bar popover without a system drag/drop session.
struct WidgetGroupedListView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(\.colorScheme) private var colorScheme
    /// Fork: passed in instead of the whole `AppContainer`, so a test can mount the list.
    let enablement: ProviderEnablementStore
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?

    @State private var frameStore = ReorderFrameStore()
    @State private var activeProviderID: String?
    @State private var activeMetricID: String?
    /// Fork: held as an object that only the carets read, so moving the pointer never rebuilds the list.
    /// Not private, so a test can set it.
    @State var hoveredCard = HoveredCard()
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    @Environment(\.resetClaims) private var resetClaims

    /// Fork: dragging a metric row on the dashboard is switched off, so a stray drag can't reshuffle a
    /// card. Rows are reordered in Customize; provider headers still drag here. Flip it to bring the
    /// original's row drag back, along with the row frames it needs.
    private static let dashboardRowsReorder = false

    var body: some View {
        // Provider-section spacing is noticeably wider than the in-card row rhythm (so groups
        // still read as groups); the exact step comes from the density setting.
        VStack(alignment: .leading, spacing: density.dashboardCardSpacing) {
            ForEach(layout.displayGroups) { group in
                section(group.hidingZeroRows(layout: layout, dataStore: dataStore))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onPreferenceChange(ReorderFramePreferenceKey.self) { frameStore.frames = $0 }
        .animation(Motion.spring, value: layout.displayGroups.map(\.provider.id))
    }

    private func section(_ group: ProviderGroup) -> some View {
        // Fork: the provider header sits inside the card, as its first line.
        container(group)
        .opacity(activeProviderID == group.provider.id ? 0 : 1)
        .reorderFrame(id: group.provider.id, in: .named(reorderSpaceName))
    }

    private func header(_ group: ProviderGroup, isExpanded: Bool) -> some View {
        let resetNotice = dataStore.resetNotices?.notice(for: group.provider.id)
        return ProviderSectionHeader(
            provider: group.provider,
            plan: dataStore.plan(for: group.provider.id),
            warning: dataStore.headerNotice(for: group.provider.id),
            refreshing: dataStore.refreshingProviderIDs.contains(group.provider.id),
            staleness: { dataStore.stalenessHint(for: group.provider.id) },
            resetNotice: resetNotice,
            onResetNoticeSeen: { dataStore.resetNotices?.markSeen($0, for: group.provider.id) },
            onCopyScreenshot: { shareCard(group) }
        )
        // Fork: inside the card, so the mark lines up with the rows' 14 pt text edge (the header adds 2).
        .padding(.horizontal, 12)
        // Fork: 4 pt more above the header; 4 pt more below it offsets the bar rows' 2 pt shorter top,
        // so the first bar sits 2 pt further down.
        .padding(.top, 4)
        .padding(.bottom, 4)
        .highPriorityGesture(providerDragGesture(for: group))
        // Fork: the expand caret sits in the middle of the header line instead of in its own row at
        // the bottom of the card, and shows only while the pointer is over the card. Added after the
        // drag gesture so a click reaches the button. A reset notice reaches the middle, so beside one
        // the caret moves to the free space before the plan.
        .overlayPreferenceValue(HeaderFreeSpaceKey.self) { freeSpace in
            if hasExpandedContent(group) {
                GeometryReader { proxy in
                    let middle = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    let beside = resetNotice == nil ? nil : freeSpace.map { proxy[$0].midX }
                    expandToggle(providerID: group.provider.id, isExpanded: isExpanded)
                        .modifier(ShownOnCardHover(hoveredCard: hoveredCard, providerID: group.provider.id))
                        .position(x: beside ?? middle.x, y: middle.y)
                }
            }
        }
        .contextMenu {
            // Hides the whole provider section (the Customize provider list brings it back). Mirrors
            // the per-metric "Hide" but one level up, so the verb order reads the same on a header as a row.
            Button("Hide \(group.provider.displayName)") {
                enablement.setEnabled(false, for: group.provider.id)
            }
            Divider()
            Button("Refresh \(group.provider.displayName)") {
                Task { await dataStore.refreshOnUserRequest(providerID: group.provider.id) }
            }
            Button("Customize…") {
                openCustomize(for: group.provider.id)
            }
            // Fork: the footer's Options items, the same block as the metric rows' menu (the Options
            // button is switched off). Its Share Screenshot submenu replaces the header's own item.
            Divider()
            OptionsMenuItems(includesCustomize: false)
        }
    }

    /// Renders the provider's branded share card and copies the PNG to the clipboard. The appearance is
    /// taken from the popover's own `colorScheme` — this view is hosted in the popover panel, whose
    /// appearance is `AppearanceSetting.current` (explicit for Light/Dark, the menu bar for System) — so
    /// the export matches the card on screen instead of guessing from `NSApp.effectiveAppearance`. The
    /// same render path backs the footer's "Share Screenshot" submenu, which reaches it without a
    /// right-click.
    private func shareCard(_ group: ProviderGroup) -> Bool {
        ShareCardRenderer.share(
            group: group,
            dataStore: dataStore,
            layout: layout,
            appearance: colorScheme
        )
    }

    /// A row's placed widget paired with its resolved descriptor + data, so each `dataStore.data(for:)`
    /// is computed once per render and reused by both the condensing rule and the row. Keyed off the
    /// `PlacedWidget` so `ForEach` identity stays exactly what it was before this was precomputed.
    private struct ResolvedRow: Identifiable {
        let widget: PlacedWidget
        let descriptor: WidgetDescriptor
        let data: WidgetData
        var id: PlacedWidget.ID { widget.id }
    }

    private enum DashboardMetricCardRow: Identifiable {
        case metric(ResolvedRow)
        case separator
        /// #596: the provider's quick-link buttons (Status / Console / Dashboard ...), pinned at the
        /// bottom of the collapsible expanded section. They collapse with the caret — part of the
        /// expander, not always-visible chrome.
        case links([ProviderLink])

        var id: String {
            switch self {
            case .metric(let row):
                "metric:\(row.descriptor.id)"
            case .separator:
                "expanded-separator"
            case .links:
                "provider-links"
            }
        }
    }

    private func container(_ group: ProviderGroup) -> some View {
        // Resolve each row's descriptor + data exactly once per render, then reuse it for both the
        // neighbor-aware condensing rule and the row itself — `dataStore.data(for:)` used to be
        // recomputed several times per row (twice per adjacent pair plus once in `row`).
        let providerID = group.provider.id
        let isExpanded = layout.isProviderExpanded(providerID)
        let alwaysRows = resolvedRows(group.alwaysShownWidgets)
        let expandedRows = resolvedRows(group.expandedWidgets)
        // Fork: text-row condensing runs over every visible row, across the Always Visible / On Demand
        // boundary, which takes no space. While collapsed, only the Always Visible rows are visible.
        let condensedIDs = condensedTextRowIDs(isExpanded ? alwaysRows + expandedRows : alwaysRows)
        let cardRows = metricCardRows(
            alwaysRows: alwaysRows,
            expandedRows: expandedRows,
            hasExpandedMetrics: group.hasExpandedMetrics,
            isExpanded: isExpanded,
            links: group.provider.cardLinks
        )
        // Same card builder the lifted preview uses, so the floating chip can't drift from the live card.
        return expandableCard(group, isExpanded: isExpanded) {
            DashboardMetricCard {
                header(group, isExpanded: isExpanded)
                // One stable list keeps the drag-owning metric row alive when it crosses the separator.
                // Separate always-shown/expanded loops can tear that source view down before `onEnded` fires,
                // leaving the lift overlay visible until another drag forces a reset.
                ForEach(cardRows) { cardRow in
                    switch cardRow {
                    case .metric(let entry):
                        row(entry.descriptor, data: entry.data, in: providerID,
                            condensedTop: condensedIDs.contains(entry.descriptor.id))
                    case .links(let links):
                        ProviderLinksView(links: links)
                    case .separator:
                        DashboardMetricCardSeparator()
                            .reorderFrame(
                                id: expandedDividerID(for: providerID),
                                in: .named(reorderSpaceName),
                                isEnabled: Self.dashboardRowsReorder
                            )
                    }
                }
            }
        }
    }

    private func hasExpandedContent(_ group: ProviderGroup) -> Bool {
        group.hasExpandedMetrics || !group.provider.cardLinks.isEmpty
    }

    /// Fork: a click on any empty spot of the card shows or hides its On Demand rows. Buttons and other
    /// controls inside the card keep their own clicks; the parent tap only gets what they don't take.
    private func expandableCard(
        _ group: ProviderGroup, isExpanded: Bool, @ViewBuilder card: () -> some View
    ) -> some View {
        let providerID = group.provider.id
        return card()
            .contentShape(Theme.cardShape)
            .onHover { inside in
                if inside {
                    hoveredCard.id = providerID
                } else if hoveredCard.id == providerID {
                    hoveredCard.id = nil
                }
            }
            .onTapGesture {
                guard hasExpandedContent(group) else { return }
                withAnimation(Motion.spring) {
                    _ = layout.setProviderExpanded(!isExpanded, for: providerID)
                }
            }
    }

    private func resolvedRows(_ widgets: [PlacedWidget]) -> [ResolvedRow] {
        widgets.compactMap { widget -> ResolvedRow? in
            guard let descriptor = layout.descriptor(for: widget) else { return nil }
            return ResolvedRow(widget: widget, descriptor: descriptor, data: dataStore.data(for: descriptor))
        }
    }

    private func metricCardRows(
        alwaysRows: [ResolvedRow],
        expandedRows: [ResolvedRow],
        hasExpandedMetrics: Bool,
        isExpanded: Bool,
        links: [ProviderLink]
    ) -> [DashboardMetricCardRow] {
        // #596: provider quick-link buttons live INSIDE the collapsible expanded section, pinned at its
        // bottom, so collapsing the caret hides them along with the expanded metrics — they're part of
        // the expander, not always-visible chrome. The caret shows for any provider with expanded
        // content (metrics OR links), so a links-only provider still gets a caret to reveal its buttons.
        let hasLinks = !links.isEmpty
        let hasExpandedContent = hasExpandedMetrics || hasLinks
        let always = alwaysRows.map(DashboardMetricCardRow.metric)
        guard hasExpandedContent else { return always }
        guard isExpanded else { return always }
        return always
            + [.separator]
            + expandedRows.map(DashboardMetricCardRow.metric)
            + (hasLinks ? [.links(links)] : [])
    }

    /// Fork: the caret in the middle of a provider card's header that reveals or hides its On Demand
    /// metrics and quick links.
    private func expandToggle(providerID: String, isExpanded: Bool) -> some View {
        DashboardMetricCardCaret(isExpanded: isExpanded) {
            withAnimation(Motion.spring) {
                _ = layout.setProviderExpanded(!isExpanded, for: providerID)
            }
        }
    }

    private func expandedDividerID(for providerID: String) -> String {
        "\(providerID)::dashboard-expanded-divider"
    }

    /// Neighbor-aware rule (shared with the share-card export via `WidgetData.condensedTextRowOffsets`):
    /// IDs of text-only rows sitting directly under another text-only row. Rows can't see their
    /// neighbors, so the list computes the pairs; Compact density pulls these rows up so a run of
    /// one-liners reads as one cluster.
    private func condensedTextRowIDs(_ rows: [ResolvedRow]) -> Set<String> {
        let offsets = WidgetData.condensedTextRowOffsets(in: rows.map(\.data))
        return Set(offsets.map { rows[$0].descriptor.id })
    }

    private func row(_ descriptor: WidgetDescriptor, data: WidgetData, in providerID: String,
                     condensedTop: Bool) -> some View {
        return WidgetRowView(
            data: data,
            onToggleResetDisplay: { dataStore.resetDisplayMode.toggle() },
            onToggleMeterStyle: { dataStore.meterStyle.toggle() },
            condensedTop: condensedTop
        )
            .environment(\.resetClaim, resetClaims[providerID])
            .contentShape(Rectangle())
            .opacity(activeMetricID == descriptor.id ? 0 : 1)
            .highPriorityGesture(
                metricDragGesture(for: descriptor, providerID: providerID),
                including: Self.dashboardRowsReorder ? .all : .subviews
            )
            .contextMenu { rowMenu(descriptor, providerID: providerID) }
            .reorderFrame(
                id: descriptor.id, in: .named(reorderSpaceName), isEnabled: Self.dashboardRowsReorder
            )
    }

    /// Desktop-native management for a single metric: hide it, pin/unpin it, refresh its provider, or jump
    /// into Customize — without a trip through Customize first. Hide leads (the most-reached-for verb), then
    /// star, then a divider before the two provider-/app-level actions.
    @ViewBuilder
    private func rowMenu(_ descriptor: WidgetDescriptor, providerID: String) -> some View {
        Button("Hide") {
            layout.setMetricEnabled(descriptor.id, false)
        }
        if descriptor.pinnable {
            Button(layout.isPinned(descriptor.id) ? "Unstar" : "Star for menu bar") {
                if layout.isPinned(descriptor.id) {
                    layout.setPinned(false, for: descriptor.id)
                } else if layout.canPin(descriptor.id) {
                    layout.setPinned(true, for: descriptor.id)
                } else {
                    layout.notePinDenied(descriptor.id)
                }
            }
        }
        Divider()
        if let provider = layout.provider(id: providerID) {
            Button("Refresh \(provider.displayName)") {
                Task { await dataStore.refreshOnUserRequest(providerID: providerID) }
            }
        }
        Button("Customize…") {
            openCustomize(for: providerID)
        }
        // Fork: the footer's Options items too, so everything is one right-click away.
        Divider()
        OptionsMenuItems(includesCustomize: false)
    }

    /// From the dashboard, jump straight into this provider's Customize metrics (L2), not the provider list.
    private func openCustomize(for providerID: String) {
        withAnimation(Motion.modeSwitch) {
            layout.customizeProviderID = providerID
            layout.isEditing = true
        }
    }

    private func providerDragGesture(for group: ProviderGroup) -> some Gesture {
        reorderDragGesture(
            id: group.provider.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeProviderID,
            lift: $reorderLift,
            makeLift: { makeProviderLift(for: group, value: $0) },
            orderedIDs: { layout.displayGroups.map(\.provider.id) },
            reorder: { layout.reorderProvider(dragged: group.provider.id, target: $0) }
        )
    }

    private func metricDragGesture(for descriptor: WidgetDescriptor, providerID: String) -> some Gesture {
        reorderDragGesture(
            id: descriptor.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeMetricID,
            lift: $reorderLift,
            makeLift: { makeMetricLift(for: descriptor, value: $0) },
            orderedIDs: { metricTargetIDs(for: providerID) },
            reorder: { target in
                let current = metricTargetIDs(for: providerID)
                if current.contains(expandedDividerID(for: providerID)) {
                    guard let next = LayoutStore.reordered(current, dragged: descriptor.id, target: target) else {
                        return false
                    }
                    return layout.applyMetricDividerOrder(
                        next,
                        dragged: descriptor.id,
                        dividerID: expandedDividerID(for: providerID),
                        in: providerID
                    )
                }
                return layout.reorderMetric(dragged: descriptor.id, target: target, in: providerID)
            }
        )
    }

    private func metricTargetIDs(for providerID: String) -> [String] {
        guard let group = layout.displayGroups.first(where: { $0.provider.id == providerID }) else {
            return []
        }
        let alwaysShown = group.alwaysShownWidgets.compactMap { layout.descriptor(for: $0)?.id }
        // The separator is a drop target whenever the expanded section is open — including a links-only
        // section (buttons but no expanded metrics), so a metric can be dragged across the boundary
        // even when only buttons are showing below it.
        let hasExpandedContent = group.hasExpandedMetrics || !group.provider.cardLinks.isEmpty
        guard hasExpandedContent, layout.isProviderExpanded(providerID) else { return alwaysShown }
        let expanded = group.expandedWidgets.compactMap { layout.descriptor(for: $0)?.id }
        return alwaysShown + [expandedDividerID(for: providerID)] + expanded
    }

    private func makeProviderLift(for group: ProviderGroup, value: DragGesture.Value) -> ReorderLift? {
        let isExpanded = layout.isProviderExpanded(group.provider.id)
        let alwaysRows = group.alwaysShownWidgets.compactMap { widget -> WidgetData? in
            guard let descriptor = layout.descriptor(for: widget) else { return nil }
            return dataStore.data(for: descriptor)
        }
        let expandedRows = isExpanded
            ? group.expandedWidgets.compactMap { widget -> WidgetData? in
                guard let descriptor = layout.descriptor(for: widget) else { return nil }
                return dataStore.data(for: descriptor)
            }
            : []
        let links = group.provider.cardLinks
        let hasExpandedContent = group.hasExpandedMetrics || !links.isEmpty
        return ReorderLift.make(
            id: group.provider.id,
            payload: .dashboardProvider(
                provider: group.provider,
                plan: dataStore.plan(for: group.provider.id),
                rows: alwaysRows + expandedRows,
                dividerIndex: isExpanded && hasExpandedContent ? alwaysRows.count : nil,
                links: links,
                showsCaret: hasExpandedContent,
                isExpanded: isExpanded
            ),
            value: value,
            frames: frameStore.frames
        )
    }

    private func makeMetricLift(for descriptor: WidgetDescriptor, value: DragGesture.Value) -> ReorderLift? {
        ReorderLift.make(
            id: descriptor.id,
            payload: .dashboardMetric(data: dataStore.data(for: descriptor)),
            value: value,
            frames: frameStore.frames
        )
    }
}

/// Fork: the dashboard card under the pointer.
@MainActor @Observable
final class HoveredCard {
    var id: String?
}

/// Fork: fades a card's expand caret in while the pointer is over the card. The only reader of
/// `HoveredCard`, so a hover re-evaluates this and nothing else.
private struct ShownOnCardHover: ViewModifier {
    let hoveredCard: HoveredCard
    let providerID: String

    func body(content: Content) -> some View {
        content
            .opacity(hoveredCard.id == providerID ? 1 : 0)
            .animation(.easeOut(duration: 0.12), value: hoveredCard.id)
    }
}
