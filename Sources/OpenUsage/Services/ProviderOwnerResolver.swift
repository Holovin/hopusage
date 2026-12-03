import Foundation

/// Answers "which account is this card signed in as right now?" for `WidgetDataStore`, which asks
/// before and after every fetch so a snapshot is stamped with the account that actually produced it.
///
/// Only the plain `claude` and `codex` cards follow whatever login sits at the default home, so only
/// they are re-read; account cards are pinned to one identity by their auth store, and every other
/// provider has no account identity. A family whose identity was not resolved at launch stays
/// unresolved here too, exactly as the launch read treated it.
enum ProviderOwnerResolver {
    static func live(
        identityKeysByCard: [String: String],
        observer: DefaultAccountObserver = DefaultAccountObserver(
            environment: ProcessEnvironmentReader(blocksOnShellCapture: false)
        )
    ) -> @MainActor (String) async -> String? {
        { providerID in
            guard let launchKey = identityKeysByCard[providerID] else { return nil }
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
