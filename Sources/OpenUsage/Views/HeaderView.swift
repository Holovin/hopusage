import AppKit
import SwiftUI

/// The dashboard footer's trailing control: a single **Options ⌄** menu button in Liquid Glass. The
/// earlier split button ("Customize" + separate chevron) confused people — two tap targets in one
/// capsule read as one — so everything now lives in one obvious menu: Customize / Settings / Share
/// Screenshot / Check for Updates / Report an Issue / About / Quit. Customize leads because it's the
/// screen users reach for most; Settings stays one click away (and always via ⌘,).
///
/// The capsule is a `.buttonStyle(.plain)` `Menu` with one `interactiveGlass(in: Capsule())` treatment
/// behind it — the system `.buttonStyle(.glass)` renders flat on a `Menu` (its own button chrome wins),
/// so the treatment goes on the container. Increase Transparency adds an adaptive frosted base beneath
/// the glass for contrast; macOS 15 uses that frosted capsule as its fallback. The menu renders in its
/// own `NSMenu`-backed window, which the panel's outside-click policy keeps the popover open for.
///
/// Only the dashboard shows this; the Customize and Settings screens carry their own top-leading back
/// button (`PopoverTopBar`) to return home — the macOS-native place for it — so the footer control
/// simply drops away there.
///
/// Shortcuts survive: ⌘, (Settings), ⏎ (Customize) and Esc are handled by the always-on
/// `PopoverKeyReader` monitor, so they fire from every screen (including Settings, whose footer shows
/// only the identity line — no actions). The menu items only carry their ⌘ key-equivalents as labels
/// and fire while the menu is open, so the monitor and the items never double-fire. ⌘Q (Quit) is
/// unowned elsewhere, so it rides its menu item directly.
struct HeaderView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(PopoverTransparencyStore.self) private var transparency
    /// The screen this footer belongs to — each page carries its own — so the control shows on the
    /// dashboard and slides away with it.
    let screen: PopoverScreen

    /// Control height, so the capsule matches the footer's other chrome.
    private static let controlHeight: CGFloat = 28

    var body: some View {
        leadingControl
    }

    /// On the dashboard, the Options menu button on one glass capsule.
    @ViewBuilder
    private var leadingControl: some View {
        if screen == .dashboard {
            optionsButton
                .fixedSize()
                .interactiveGlass(
                    in: Capsule(),
                    reinforced: transparency.effectiveStyle.needsChromeLegibilityBacking
                )
        }
    }

    /// The Options pull-down: label plus its own chevron glyph. `.menuStyle(.button)` +
    /// `.buttonStyle(.plain)` strip the menu chrome so `interactiveGlass` owns the surface;
    /// `.menuIndicator(.hidden)` drops the built-in arrow in favor of our styled chevron.
    private var optionsButton: some View {
        Menu {
            OptionsMenuItems()
        } label: {
            HStack(spacing: 5) {
                Text("Options")
                    .font(.system(size: 13, weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
            }
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(height: Self.controlHeight)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}
