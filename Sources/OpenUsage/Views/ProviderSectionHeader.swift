import SwiftUI

/// Shared provider section header used by the dashboard and its lifted provider-reorder preview.
/// The provider mark and name lead, followed by the optional plan badge. Dashboard callers supply a
/// screenshot-copy action, revealed at the trailing edge while the header is hovered. Callers can also
/// supply an optional `warning` — the latest refresh error, rendered as a small amber
/// triangle beside the name whose hover tooltip carries the message (e.g. "Not logged in. Run `codex`
/// to authenticate."). The
/// optional `staleness` is the dashboard-only hint that the values shown are an aged snapshot still
/// revalidating: a short "Outdated" tag whose hover tooltip carries the precise age ("Last updated 3h
/// 12m ago"), so fossilized plan/limits never pass for current data.
struct ProviderSectionHeader: View {
    let provider: Provider
    var plan: String?
    var warning: String?
    /// Whether this provider's refresh is currently in flight — drives the small spinner beside the name
    /// so the section shows live feedback while values are being fetched (instead of silently sitting on
    /// the previous, possibly stale, numbers).
    var refreshing: Bool = false
    /// A muted "Outdated" hint shown only when the displayed snapshot has aged past its freshness window
    /// (dashboard only; `nil` in the reorder preview, which never surfaces staleness). Its tooltip carries
    /// the precise age.
    /// Fork: a closure, so the header works out the age each time it redraws, which hovering it does. The
    /// list around it doesn't redraw on hover.
    var staleness: () -> StalenessHint?
    /// Fork: an early server reset to announce beside the name (dashboard only), and what to do once the
    /// user has seen it.
    var resetNotice: ResetNoticeStore.Notice?
    var onResetNoticeSeen: (ResetNoticeStore.Notice) -> Void = { _ in }
    /// Dashboard-only screenshot action. The reorder preview omits it, while Customize uses its own
    /// row type and is unaffected by this header.
    var onCopyScreenshot: (() -> Bool)?

    /// Header type and icon track the density setting like the rows do, so Compact shrinks the
    /// whole section anatomy — not just the rows under it.
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    /// Party easter egg: pulse the provider mark. Off by default everywhere else.
    @Environment(\.popoverPartyMode) private var partyMode
    @State private var isHovered = false

    init(
        provider: Provider,
        plan: String? = nil,
        warning: String? = nil,
        refreshing: Bool = false,
        staleness: @escaping () -> StalenessHint? = { nil },
        resetNotice: ResetNoticeStore.Notice? = nil,
        onResetNoticeSeen: @escaping (ResetNoticeStore.Notice) -> Void = { _ in },
        onCopyScreenshot: (() -> Bool)? = nil
    ) {
        self.provider = provider
        self.plan = plan
        self.warning = warning
        self.refreshing = refreshing
        self.staleness = staleness
        self.resetNotice = resetNotice
        self.onResetNoticeSeen = onResetNoticeSeen
        self.onCopyScreenshot = onCopyScreenshot
    }

    var body: some View {
        // Fork: the name leads; the plan and the provider mark sit at the trailing edge
        // ("Claude ········· Pro [mark]"). Hovering the header swaps the mark for the copy-screenshot
        // button in the same slot.
        HStack(spacing: 5) {
            Text(provider.displayName)
                .font(.system(size: density.labelPointSize, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            if let resetNotice {
                ResetNoticeLabel(notice: resetNotice, onSeen: onResetNoticeSeen)
                    .layoutPriority(3)
            }
            // Tertiary: outdated content, not something the user acts on. Short by design ("Outdated");
            // the precise age rides in the hover tooltip. Hidden while a refresh is in flight: the
            // spinner already says "working on it".
            if !refreshing, let staleness = staleness() {
                Text(staleness.label)
                    .font(.system(size: density.supportingPointSize))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .hoverTooltip(staleness.tooltip)
            }
            if refreshing {
                MotionAwareProgressView(controlSize: .mini)
                    .accessibilityLabel("Refreshing")
            } else if let warning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.notice)
                    .hoverTooltip(warning)
                    .accessibilityLabel(warning)
            }
            Spacer(minLength: 8)
                .anchorPreference(key: HeaderFreeSpaceKey.self, value: .bounds) { $0 }
            if let plan {
                // Fork: when a reset notice leaves too little room, the plan shortens first, then the name.
                ProviderPlanBadge(plan: plan)
                    .layoutPriority(resetNotice == nil ? 2 : 0)
            }
            markSlot
        }
        // Fork: 2 pt each side, so inside the card (12 pt) the name and the mark meet the rows' 14 pt edges.
        .padding(.horizontal, 2)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    /// The provider mark, presentational (reordering belongs to the whole header at the caller). With a
    /// copy action it trades places with the copy button while the header is hovered.
    private var markSlot: some View {
        let showsCopy = onCopyScreenshot != nil && isHovered
        return ZStack {
            ProviderIcon(source: provider.icon, inset: 0.04)
                .frame(width: density.headerIconSize, height: density.headerIconSize)
                .partyPulse(partyMode)
                .opacity(showsCopy ? 0 : 1)
                .animation(.easeOut(duration: 0.12), value: showsCopy)
            if let onCopyScreenshot {
                CopyFeedbackButton(
                    accessibilityLabel: "Copy \(provider.displayName) Screenshot",
                    isRevealed: isHovered,
                    action: onCopyScreenshot
                )
            }
        }
    }
}

struct ProviderPlanBadge: View {
    let plan: String

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular

    var body: some View {
        // Plain text — no pill/capsule — for a cleaner header. Secondary (not tertiary): the plan
        // name is information the user reads, and tertiary on glass is reserved for inactive
        // content. The smaller point size alone keeps it subordinate to metric values.
        // Fork: the plan takes the rows' supporting size ("12% used", the reset time).
        Text(plan)
            .font(.system(size: density.supportingPointSize))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

struct ReorderGrip: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 16, height: 22)
            .contentShape(Rectangle())
    }
}
