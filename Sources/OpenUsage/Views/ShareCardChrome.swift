import SwiftUI

/// Shared chrome for the branded, off-screen share-card PNGs (`ShareCardView`, `TotalSpendShareCardView`):
/// the authored width, opaque tray background (an `ImageRenderer` has no window backdrop), forced
/// appearance, and tooltip suppression (the tooltips' AppKit anchors rasterize as yellow boxes otherwise).
/// Callers supply just their header + body; wrapping them here keeps every exported card one family and
/// these settings in one place. Fork: no watermark footer.
struct ShareCardChrome<Content: View>: View {
    let appearance: ColorScheme
    @ViewBuilder var content: Content

    var body: some View {
        // Fork: the dashboard's insets — 10 pt around the card.
        content
            .padding(10)
            .frame(width: ShareCardView.width, alignment: .topLeading)
            .background(Theme.traySurface)
            .environment(\.colorScheme, appearance)
            .environment(\.hoverTooltipsDisabled, true)
    }
}
