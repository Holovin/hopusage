import Foundation

extension WidgetDataStore {
    /// Rebuild the in-memory union immediately after a provider toggle. Local cached data remains
    /// available to direct API reads, but disabled providers stop receiving peer contributions.
    func providerEnablementDidChange() {
        rebuildRenderedSnapshots()
    }

    /// Replaces the downloaded peer set. A conflicted duplicate device file resolves to the newest
    /// valid document, and this Mac's own downloaded copy is excluded in favor of current memory.
    func setPeerHistoryDocuments(_ documents: [UsageHistoryDocument], ownDeviceID: String) {
        peerHistoryDocuments = UsageHistoryDocument.newestByDevice(documents)
            .filter { $0.deviceID != ownDeviceID }
        rebuildRenderedSnapshots()
    }

    func clearPeerHistoryDocuments() {
        guard !peerHistoryDocuments.isEmpty else { return }
        peerHistoryDocuments = []
        rebuildRenderedSnapshots()
    }

    func localHistoryDocument(deviceID: String, deviceName: String, updatedAt: Date = Date()) -> UsageHistoryDocument {
        var providers: [String: ProviderUsageHistory] = [:]
        var identities: [String: String] = [:]
        let hasMultipleClaudeCards = registry.providers.count {
            ProviderAccountID.family(of: $0.id) == "claude"
        } > 1
        for (providerID, descriptor) in registry.historyDescriptorsByProvider
        where descriptor.scope == .machineLocal && isProviderEnabled(providerID) {
            if let history = localSnapshots[providerID]?.usageHistory {
                if ProviderAccountID.family(of: providerID) == "claude" {
                    if let identity = providerIdentityKeys[providerID] {
                        identities[providerID] = identity.lowercased()
                    } else if hasMultipleClaudeCards || providerID != "claude" {
                        AppLog.warn(.config, "sync: omitting Claude history without account ownership")
                        continue
                    }
                }
                if ProviderAccountID.family(of: providerID) == "codex",
                   let identity = providerIdentityKeys[providerID], identity.contains("|") {
                    guard CodexAccountIdentity.isComplete(key: identity) else { continue }
                    identities[providerID] = identity.lowercased()
                }
                providers[providerID] = history
            }
        }
        let exportedClaudeIDs = providers.keys.filter {
            ProviderAccountID.family(of: $0) == "claude"
        }
        if let onlyClaudeID = exportedClaudeIDs.first,
           exportedClaudeIDs.count == 1, onlyClaudeID != "claude"
        {
            providers["claude"] = providers.removeValue(forKey: onlyClaudeID)
            identities["claude"] = identities.removeValue(forKey: onlyClaudeID)
        }
        let hasClaudeAccountCards = providers.keys.contains {
            ProviderAccountID.family(of: $0) == "claude" && $0 != "claude"
        }
        let usesAccountSchema = hasClaudeAccountCards || identities.keys.contains {
            ProviderAccountID.family(of: $0) == "codex"
        }
        // v2 requires ownership for every Claude entry, even a legacy bare card. One unresolved
        // login must not invalidate the document and block syncing every other provider.
        if usesAccountSchema, providers["claude"] != nil, identities["claude"] == nil {
            providers.removeValue(forKey: "claude")
            AppLog.warn(.config, "sync: omitting unresolved Claude history from account-aware export")
        }
        return UsageHistoryDocument(
            schema: usesAccountSchema ? UsageHistoryDocument.accountSchema : UsageHistoryDocument.currentSchema,
            deviceID: deviceID,
            deviceName: deviceName,
            updatedAt: updatedAt,
            providers: providers,
            identities: identities.isEmpty ? nil : identities
        )
    }

    func rebuildRenderedSnapshots() {
        guard !peerHistoryDocuments.isEmpty else {
            snapshots = localSnapshots
            return
        }
        let renderDate = now()
        let enabledDescriptors = registry.historyDescriptorsByProvider.reduce(
            into: [String: UsageHistoryDescriptor]()
        ) { result, entry in
            if isProviderEnabled(entry.key) { result[entry.key] = entry.value }
        }
        let merged = UsageHistoryAggregator.merged(
            localSnapshots: localSnapshots,
            peerDocuments: peerHistoryDocuments,
            descriptors: enabledDescriptors,
            providerIdentityKeys: providerIdentityKeys,
            now: renderDate
        )
        var rendered = localSnapshots
        for (providerID, history) in merged {
            guard let descriptor = registry.historyDescriptorsByProvider[providerID],
                  let provider = registry.provider(id: providerID)
            else { continue }
            let local = localSnapshots[providerID] ?? ProviderSnapshot(
                providerID: providerID,
                displayName: provider.displayName,
                lines: [],
                refreshedAt: peerHistoryDocuments.map(\.updatedAt).max() ?? renderDate
            )
            rendered[providerID] = UsageHistorySnapshotRenderer.render(
                local: local,
                history: history,
                descriptor: descriptor,
                now: renderDate
            )
        }
        snapshots = rendered
    }
}
