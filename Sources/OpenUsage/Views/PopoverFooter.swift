import SwiftUI

/// A screen's footer chrome: app identity, refresh status, dashboard actions, and copy confirmation.
/// It uses the screen it belongs to, so during a slide each mounted page draws its own footer.
struct PopoverFooter: View {
    let screen: PopoverScreen
    let layout: LayoutStore
    let dataStore: WidgetDataStore
    let horizontalPadding: CGFloat
    let onHeightChange: (PopoverScreen, CGFloat) -> Void

    @ViewBuilder
    var body: some View {
        Group {
            if screen == .customize {
                EmptyView()
            } else {
                // Fork: one line — refresh status on the left, the version on the right. The Options
                // button is switched off (`showsOptionsButton`); its items live in the metric rows'
                // right-click menu, and its shortcuts (⌘, ⏎ ⌘Q) still work.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    footerStatus
                    Spacer(minLength: 8)
                    Text("v\(AppInfo.version)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if Self.showsOptionsButton {
                        HeaderView(screen: screen)
                    }
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .barGlass()
        .overlay(alignment: .top) {
            // Fork: a line along the top in the panel's own background (the dark around the cards).
            if screen != .customize {
                Rectangle()
                    .fill(Theme.traySurface)
                    .frame(height: 1)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in proxy.size.height } action: { height in
            onHeightChange(screen, height)
        }
        .overlay(alignment: .top) {
            if screen == .dashboard, layout.shareConfirmation {
                shareCopiedPill
                    .offset(y: -34)
            }
        }
        .animation(Motion.spring, value: layout.shareConfirmation)
        .animation(Motion.spring, value: layout.shareConfirmationTrigger)
    }

    private var shareCopiedPill: some View {
        TransientPill(
            systemImage: "checkmark.circle.fill",
            text: "Copied to clipboard",
            tint: Theme.positive,
            trigger: layout.shareConfirmationTrigger
        )
    }

    /// Fork: the footer's Options menu button is switched off. Flip it to bring it back.
    private static let showsOptionsButton = false

    private var footerStatus: some View {
        Group {
            if let notice = layout.pinLimitNotice {
                Text(notice)
                    .foregroundStyle(Theme.notice)
                    .denyShake(trigger: layout.pinNoticeShakeTrigger, shakeOnAppear: true)
            } else {
                nextUpdateButton
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .animation(Motion.spring, value: layout.pinLimitNotice)
    }

    /// Fork: reads "Updated 3m ago"; the countdown to the next pass moved into its tooltip.
    private var nextUpdateButton: some View {
        FooterClock { now in
            Button {
                refreshNow()
            } label: {
                HStack(spacing: 5) {
                    Text(updateStatusText(now: now))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    if isUpdating {
                        MotionAwareProgressView(controlSize: .mini)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)
            .hoverTooltip("\(Self.nextUpdateText(dataStore: dataStore, now: now))\nRefresh now (⌘R)")
            .disabled(isUpdating)
        }
    }

    private var isUpdating: Bool {
        !dataStore.refreshingProviderIDs.isEmpty
    }

    private func refreshNow() {
        guard !isUpdating else { return }
        Task { await dataStore.refreshOnUserRequest() }
    }

    private func updateStatusText(now: Date) -> String {
        if isUpdating { return "Updating…" }
        return Self.lastUpdateText(lastRefreshAt: dataStore.lastRefreshAt, now: now)
    }

    /// Fork: how long ago the last refresh pass finished — "Updated just now" under a minute,
    /// then "3m ago" / "2h 5m ago".
    static func lastUpdateText(lastRefreshAt: Date?, now: Date) -> String {
        guard let lastRefreshAt else { return "Not updated yet" }
        let minutes = Int(max(0, now.timeIntervalSince(lastRefreshAt)) / 60)
        if minutes < 1 { return "Updated just now" }
        if minutes < 60 { return "Updated \(minutes)m ago" }
        return "Updated \(minutes / 60)h \(minutes % 60)m ago"
    }

    /// Counts down to the scheduler's next pass. Before the loop's first sleep (or without a loop, as
    /// in previews) it falls back to one interval after the last pass.
    static func nextUpdateText(dataStore: WidgetDataStore, now: Date) -> String {
        let next = dataStore.nextScheduledRefreshAt
            ?? (dataStore.lastRefreshAt ?? now).addingTimeInterval(RefreshSetting.interval)
        let remaining = max(0, next.timeIntervalSince(now))
        let totalSeconds = Int(remaining.rounded(.up))
        if totalSeconds >= 60 {
            let minutes = Int((Double(totalSeconds) / 60).rounded(.up))
            return "Next update in \(minutes)m"
        }
        return "Next update in \(totalSeconds)s"
    }
}

/// Fork: renders `content(now)` every second while the popover is on screen, and once otherwise. The view
/// tree survives a close, and a clock left mounted makes AppKit lay out the hidden panel every second.
/// The clock is mounted and unmounted rather than paused; see `\.popoverIsVisible` for why.
struct FooterClock<Content: View>: View {
    @Environment(\.popoverIsVisible) private var popoverIsVisible
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        if popoverIsVisible {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                content(context.date)
            }
        } else {
            content(Date())
        }
    }
}
