import Foundation

/// Answers "which account is this card signed in as right now?" for `WidgetDataStore`, which asks
/// before and after every fetch so a snapshot is stamped with the account that actually produced it.
///
/// Only the cards the assembly lists in `followsDefaultHome` (the plain `claude` and `codex` cards
/// when no account cards exist) follow whatever login sits at the default home, so only they are
/// re-read. Account cards are pinned to one identity by their auth store — the first one also carries
/// the bare family id, so the id alone can't tell them apart — and every other provider has no
/// account identity. A family whose identity was not resolved at launch stays
/// unresolved here too, exactly as the launch read treated it.
enum ProviderOwnerResolver {
    static func live(
        identityKeysByCard: [String: String],
        followsDefaultHome: Set<String> = [],
        observer: DefaultAccountObserver = DefaultAccountObserver(
            environment: ProcessEnvironmentReader(blocksOnShellCapture: false)
        )
    ) -> @MainActor (String) async -> String? {
        { providerID in
            guard let launchKey = identityKeysByCard[providerID] else { return nil }
            guard followsDefaultHome.contains(providerID) else { return launchKey }
            let outcome: DefaultAccountObserver.Outcome
            switch providerID {
            case "claude": outcome = await loadOffMainActor { observer.observeClaude() }
            case "codex": outcome = await loadOffMainActor { observer.observeCodex() }
            default: return launchKey
            }
            guard case .resolved(let identityKey, _, _) = outcome else { return nil }
            return identityKey
        }
    }
}
