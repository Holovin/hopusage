import AppKit
import SwiftUI

/// The footer's Options menu items, shared with the dashboard metric rows' right-click menu (fork) so
/// both offer the same actions: Customize / Settings / Share Screenshot / Check for Updates / Report an
/// Issue / About / Quit.
struct OptionsMenuItems: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(UpdaterController.self) private var updater
    @Environment(\.colorScheme) private var colorScheme

    /// The row menu already has a provider-specific "Customize…", so it leaves the general one out.
    var includesCustomize = true

    /// Fork: the Report an Issue item is switched off, this is a personal build. Flip it to bring the
    /// original's item back.
    private static let showsReportIssue = false

    /// The menu's items, mirroring their in-popover entry points. Customize leads, then Settings.
    /// `autoenablesItems` has no SwiftUI equivalent, so the Check for Updates item disables itself when
    /// Sparkle can't currently check — e.g. dev builds with no feed, or while a check is already in
    /// flight. Customize and Settings carry their key equivalents so the menu shows the shortcuts: when
    /// the menu is open the items handle them; when it's closed the `PopoverKeyReader` monitor
    /// handles (and consumes) them first, so the equivalents can't double-fire. Same split as the Quit
    /// ⌘Q item below.
    @ViewBuilder
    var body: some View {
        if includesCustomize {
            Button { toggle(.customize) } label: {
                Label("Customize", systemImage: "slider.horizontal.3")
            }
            .keyboardShortcut(.return, modifiers: [])
        }

        Button { toggle(.settings) } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .keyboardShortcut(",")

        Divider()

        shareScreenshotMenu

        // Fork: the updater is switched off (`UpdaterController.isEnabled`), so the item is hidden
        // instead of sitting there greyed out. It comes back with the updater.
        if updater.isActive {
            Button { updater.checkForUpdates() } label: {
                Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!updater.canCheckForUpdates)
        }

        Divider()

        if Self.showsReportIssue {
            Link(destination: URL(string: "https://github.com/Holovin/hopusage/issues/new/choose")!) {
                Label("Report an Issue…", systemImage: "ladybug")
            }
        }

        Button { AboutPanel.present() } label: {
            Label("About HopUsage", systemImage: "info.circle")
        }
        Button(role: .destructive) { NSApplication.shared.terminate(nil) } label: {
            Label("Quit HopUsage", systemImage: "power")
        }
        .keyboardShortcut("q") // ⌘Q — unowned elsewhere, so safe to register on the item.
    }

    /// The footer's "Share Screenshot" submenu: one entry per provider currently showing on the
    /// dashboard (`displayGroups` — enabled providers with at least one visible metric), so a screenshot
    /// is reachable without right-clicking a card. Each entry runs the same render path as the per-provider
    /// right-click "Share Screenshot": a branded PNG of that provider's card copied to the clipboard. The
    /// menu renders in its own `NSMenu`-backed window, so firing an item doesn't close the popover the way
    /// a navigation toggle would — the share card reads the same live stores the dashboard does.
    @ViewBuilder
    private var shareScreenshotMenu: some View {
        let groups = layout.displayGroups
        Menu {
            if groups.isEmpty {
                // No provider is showing anything to screenshot — grey the item out instead of offering
                // an empty submenu.
                Button("No Enabled Providers") {}
                    .disabled(true)
            } else {
                // Fork: every card in one image, each open or collapsed as it is on the dashboard.
                Button("All") {
                    ShareCardRenderer.shareAll(dataStore: dataStore, layout: layout, appearance: colorScheme)
                }
                Divider()
                ForEach(groups) { group in
                    Button(group.provider.displayName) { shareCard(group) }
                }
            }
        } label: {
            Label("Share Screenshot", systemImage: "square.and.arrow.up")
        }
    }

    /// Renders the provider's branded share card and copies the PNG to the clipboard — the same action as
    /// the dashboard's per-provider right-click "Share Screenshot". The appearance comes from the
    /// popover's own `colorScheme`: the footer lives in the popover panel, whose appearance is
    /// `AppearanceSetting.current` (explicit for Light/Dark, the menu bar for System), so the export
    /// matches the card on screen instead of guessing from `NSApp.effectiveAppearance`.
    private func shareCard(_ group: ProviderGroup) {
        ShareCardRenderer.share(
            group: group.resolved(layout: layout, dataStore: dataStore),
            dataStore: dataStore,
            layout: layout,
            appearance: colorScheme
        )
    }

    private func toggle(_ screen: PopoverScreen) {
        withAnimation(Motion.modeSwitch) {
            layout.screen = layout.screen == screen ? .dashboard : screen
        }
    }
}
