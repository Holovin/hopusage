import SwiftUI

/// Fork: "• Reset was 14:20" beside a card's name after its limits were reset early. Reports when it
/// leaves the screen after having been on it: the popover closed, the user went to another page, or the
/// card scrolled away.
struct ResetNoticeLabel: View {
    let notice: ResetNoticeStore.Notice
    let onSeen: (ResetNoticeStore.Notice) -> Void

    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    /// A closed popover keeps its views, so being laid out isn't enough to count as seen.
    @Environment(\.popoverIsVisible) private var popoverIsVisible
    @State private var isInViewport = false

    private var isOnScreen: Bool { popoverIsVisible && isInViewport }

    var body: some View {
        Text("• Reset was \(Formatters.pastTimeLabel(notice.at))")
            .font(.system(size: density.supportingPointSize))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .onGeometryChange(for: Bool.self) { proxy in
                guard let viewport = proxy.bounds(of: .scrollView(axis: .vertical)) else { return true }
                return viewport.contains(CGPoint(x: viewport.midX, y: proxy.size.height / 2))
            } action: { isInViewport = $0 }
            .onChange(of: isOnScreen) { wasOnScreen, _ in
                if wasOnScreen { onSeen(notice) }
            }
            // Captured on render: once the view is gone, its state reads as the initial value.
            .onDisappear { [isOnScreen] in
                if isOnScreen { onSeen(notice) }
            }
    }
}

/// Fork: the free space of a card's header, between the reset notice and the plan. The caret goes there
/// while a notice takes the header's middle.
struct HeaderFreeSpaceKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}
