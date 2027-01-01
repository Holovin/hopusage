import AppKit
import Combine
import SwiftUI
import UserNotifications

struct NotificationSettingsSection: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    let density: DensitySetting

    /// macOS notification authorization for OpenUsage, surfaced in the Notifications section so a
    /// warning glyph and action button can appear when alerts can't be delivered. Refreshed on appear,
    /// when a trigger turns on, and when the app becomes active again (e.g. the user returns from
    /// System Settings after re-enabling).
    private enum NotificationsAuthState { case authorized, denied, notDetermined }
    @State private var notificationsAuth: NotificationsAuthState = .authorized
    /// Fork: reveals the "Send Test Alert" button in the Notifications header.
    @State private var isNotificationsHeaderHovered = false

    /// Quota pace notifications: three per-trigger toggles (no master switch — turn all three off to
    /// silence), each with an (i) tooltip. A warning glyph on the section header and an action row under
    /// the toggles appear when macOS permission isn't authorized and at least one trigger is on. Defaults
    /// are all off; the app requests authorization the first time a trigger is turned on.
    var body: some View {
        @Bindable var notifications = container.notificationSettings
        let needsAttention = notificationsAuth != .authorized && anyToggleOn
        return VStack(alignment: .leading, spacing: density.headerToCardSpacing) {
            HStack(spacing: 6) {
                Text("Notifications")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if needsAttention {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .hoverTooltip(notificationsAuth == .denied
                            ? "Notifications are turned off for HopUsage. Enable them in System Settings."
                            : "HopUsage needs permission to send alerts.")
                }
                Spacer(minLength: 8)
                // Fork: a hover-revealed button that posts one test alert, to check macOS shows them.
                Button("Send Test Alert") { sendTestAlert() }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .opacity(isNotificationsHeaderHovered ? 1 : 0)
                    .allowsHitTesting(isNotificationsHeaderHovered)
                    .animation(.easeOut(duration: 0.12), value: isNotificationsHeaderHovered)
            }
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
            .onHover { isNotificationsHeaderHovered = $0 }
            VStack(spacing: 0) {
                notifToggleRow(.underTenPercent, isOn: $notifications.underTenPercent)
                notifToggleRow(.healthyToClose, isOn: $notifications.healthyToClose)
                notifToggleRow(.closeToRunningOut, isOn: $notifications.closeToRunningOut)
                notifToggleRow(.serverReset, isOn: $notifications.serverReset)
                if needsAttention {
                    notificationsActionRow
                }
            }
            .cardSurface()
        }
        .task(id: layout.screen) {
            if layout.screen == .settings { await refreshNotificationsAuth() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard layout.screen == .settings else { return }
            Task { await refreshNotificationsAuth() }
        }
        .onChange(of: anyToggleOn) { _, on in
            if on {
                // The first time a trigger is turned on, ask macOS for permission (memoized — it only
                // prompts while authorization is still not determined). Then refresh so the
                // warning/action row reflects the new status.
                AppNotifications.shared.requestAuthorization()
                Task { await refreshNotificationsAuth() }
            }
        }
    }

    /// Fork: posts one test alert (asking for permission first if it's still undecided), then refreshes
    /// the permission notice.
    private func sendTestAlert() {
        Task {
            _ = await AppNotifications.shared.post(
                idPrefix: "test",
                title: "Test Alert",
                subtitle: "HopUsage",
                body: "Notifications are working."
            )
            await refreshNotificationsAuth()
        }
    }

    /// One trigger row: the setting label, an (i) info icon with a one-sentence tooltip, and the toggle.
    private func notifToggleRow(_ milestone: PaceMilestone, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 6) {
            Text(milestone.settingLabel)
            Image(systemName: "info.circle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .hoverTooltip(milestone.tooltip)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .settingsSwitchStyle()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, density.controlRowPadding)
    }

    /// The conditional action under the toggles: a full-width "Open System Settings" button when macOS
    /// denied permission, or "Allow Notifications" when still undecided. The reason lives in the header
    /// triangle's tooltip. Shown only when a trigger is on.
    private var notificationsActionRow: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                if notificationsAuth == .denied {
                    AppNotifications.shared.openSystemNotificationsSettings()
                } else {
                    AppNotifications.shared.requestAuthorization()
                    Task { await refreshNotificationsAuth() }
                }
            } label: {
                Text(notificationsAuth == .denied ? "Open System Settings" : "Allow Notifications")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 12)
            .padding(.vertical, density.controlRowPadding)
        }
    }

    /// True when at least one trigger is on — the gate for the permission warning + action row.
    /// Delegates to the store's `anyEnabled` so the disjunction lives in one place.
    private var anyToggleOn: Bool {
        container.notificationSettings.anyEnabled
    }

    /// Read the live macOS authorization status into `notificationsAuth`, but only when at least one
    /// trigger is on so no warning shows while all alerts are off.
    private func refreshNotificationsAuth() async {
        guard anyToggleOn else {
            notificationsAuth = .authorized
            return
        }
        let status = await AppNotifications.shared.authorizationStatus()
        switch status {
        case .denied: notificationsAuth = .denied
        case .notDetermined: notificationsAuth = .notDetermined
        default: notificationsAuth = .authorized
        }
    }
}
