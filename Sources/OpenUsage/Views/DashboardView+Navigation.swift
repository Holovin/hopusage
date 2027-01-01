import SwiftUI

extension DashboardView {
    /// Follow the Settings pager slot during its slide, or park safely beyond a Dashboard ↔ Customize
    /// transition when Settings isn't one of the visible pages.
    static func settingsOverlayOffset(
        pages: [PopoverScreen],
        slideOffset: CGFloat,
        pageWidth: CGFloat
    ) -> CGFloat {
        if let index = pages.firstIndex(of: .settings) {
            return CGFloat(index) * pageWidth + slideOffset
        }
        return pageWidth * 2
    }

    /// Parked Settings must not keep a second footer, keyboard shortcuts, or alert presenter alive.
    /// Restore its chrome whenever Settings is the current page or participates in a transition.
    static func settingsChromeIsVisible(pages: [PopoverScreen]) -> Bool {
        pages.contains(.settings)
    }

    /// Reduced motion never mounts the outgoing + incoming pager together: destination chrome and
    /// content must replace the old screen atomically instead of exposing the pager's setup frame.
    static func screenTransitionIsActive(
        reduceAnimations: Bool,
        screenSlideID: Int,
        animatedSlideID: Int,
        slideProgress: CGFloat
    ) -> Bool {
        !reduceAnimations
            && screenSlideID != 0
            && (screenSlideID != animatedSlideID || slideProgress < 1)
    }
}
