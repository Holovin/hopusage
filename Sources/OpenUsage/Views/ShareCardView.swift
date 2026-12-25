import SwiftUI

/// An off-screen, branded PNG of one provider's usage, rendered for the right-click "Share Screenshot"
/// action. It is a static snapshot — no drag grips, spinners, staleness tags, or refresh warnings — that
/// mirrors what the provider's card currently shows in the popover (respecting whether the caret is
/// expanded), drawn at the popover's own scale and rasterized at ×4 for a crisp, large share image.
///
/// The layout is intentionally not a fixed canvas: the card height grows with its rows, so a collapsed
/// provider exports a short card and an expanded one a tall one, with little wasted whitespace. The view
/// takes already-resolved `[WidgetData]` (not a store), so it has no environment dependency and renders
/// the same way in the app and in tests. It paints an opaque `Theme.traySurface` background (an
/// `ImageRenderer` has no window backdrop) and forces the appearance via `.environment(\.colorScheme, …)`
/// so a Light-mode user gets a light card even when the OS is in dark mode.
struct ShareCardView: View {
    let provider: Provider
    var plan: String?
    let rows: [WidgetData]
    let appearance: ColorScheme
    /// Authored card width in points. The renderer multiplies this by `ShareCardRenderer.scale` for the
    /// PNG's pixel width; the height is whatever the rows add up to (flexible).
    static let width: CGFloat = 360

    var body: some View {
        ShareCardChrome(appearance: appearance) {
            ShareProviderCard(provider: provider, plan: plan, rows: rows)
        }
    }

    /// Flat indices of text-only rows that condense under another text-only row — the neighbor-aware rule
    /// the live dashboard applies (shared via `WidgetData.condensedTextRowOffsets`), so a run of one-liners
    /// (Today / Yesterday / Last 30 Days) clusters in the export the same way it does in the popover.
    /// Fork: the card scans all its rows at once; `boundary` splits the scan into two segments whose
    /// segment-local offsets map back to flat `rows` indices.
    static func condensedTextRowIndices(_ rows: [WidgetData], boundary: Int? = nil) -> Set<Int> {
        let edges = boundary.map { [0, $0, rows.count] } ?? [0, rows.count]
        var indices = Set<Int>()
        for (lower, upper) in zip(edges, edges.dropFirst()) {
            let offsets = WidgetData.condensedTextRowOffsets(in: Array(rows[lower..<upper]))
            indices.formUnion(offsets.map { lower + $0 })
        }
        return indices
    }
}

/// Fork: every provider card on the dashboard in one image, in dashboard order and at the dashboard's
/// spacing — the Share Screenshot menu's **All**.
struct ShareAllCardsView: View {
    let cards: [ShareProviderCard]
    let appearance: ColorScheme

    var body: some View {
        ShareCardChrome(appearance: appearance) {
            VStack(alignment: .leading, spacing: DensitySetting.regular.dashboardCardSpacing) {
                ForEach(cards, id: \.provider.id) { $0 }
            }
        }
    }
}

/// One provider's static card: the header line and its rows, without the image's surrounding tray.
struct ShareProviderCard: View {
    let provider: Provider
    var plan: String?
    let rows: [WidgetData]

    var body: some View { metricsCard }

    // MARK: - Header

    /// Fork: the dashboard's own header — name, then plan and mark at the trailing edge — as the first
    /// line inside the card, at the same insets, so the export can't drift from the popover. Static: no
    /// copy button, spinner, staleness tag, or warning triangle.
    var headerRow: some View {
        ProviderSectionHeader(provider: provider, plan: plan?.isEmpty == false ? plan : nil)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
    }

    // MARK: - Body

    /// The provider's visible metric rows in the shared card surface, reusing `WidgetRowView` so the
    /// exported card matches the live dashboard exactly (fork: bar rows hide their title for the same
    /// providers). Toggles are nil (static render). An empty provider falls back to a quiet placeholder
    /// so the card never renders blank.
    private var metricsCard: some View {
        DashboardMetricCard {
            headerRow
            if rows.isEmpty {
                Text("No metrics to show")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            } else {
                let condensed = ShareCardView.condensedTextRowIndices(rows)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, data in
                    WidgetRowView(
                        data: data,
                        condensedTop: condensed.contains(index)
                    )
                }
            }
        }
    }
}
