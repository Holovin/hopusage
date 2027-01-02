import SwiftUI

/// Fork: the OpenCode card's API Usage setting in Customize, under its API key: how often the API
/// Balance row fetches its spend, which always covers the last 30 days.
struct OpenCodeAPIUsageSection: View {
    @AppStorage(DensitySetting.key) private var density = DensitySetting.regular
    @AppStorage private var refreshInterval: APIProviderRefreshSetting

    init(providerID: String) {
        _refreshInterval = AppStorage(wrappedValue: APIProviderRefreshSetting.fallback,
                                      APIProviderRefreshSetting.key(cardID: providerID))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: density.headerToCardSpacing) {
            Text("API Usage")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text("Refresh Every")
                    Spacer(minLength: 8)
                    Picker("", selection: $refreshInterval) {
                        ForEach(APIProviderRefreshSetting.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, density.controlRowPadding)
                Text("Spend over the last 30 days. OpenCode reports it daily, so it's fetched at most once per interval.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            .cardSurface()
        }
    }
}
