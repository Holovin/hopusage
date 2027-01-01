import CryptoKit
import Foundation

/// Which local history one Codex card counts.
enum CodexHistoryScope: Equatable, Sendable {
    /// The only Codex card counts every Codex home, pi, and OpenCode.
    case allHomes
    /// One of several account cards counts the homes its account is signed in to, pi when pi's
    /// `openai-codex` login is this account, and OpenCode when the default login is.
    case account(CodexAccountIdentity, CodexHistoryHomes, claimsPiUsage: Bool)

    var claimsPiUsage: Bool {
        guard case let .account(_, _, claimsPiUsage) = self else { return true }
        return claimsPiUsage
    }
}

/// The homes one account card owns in one scan.
struct CodexHistoryClaims: Equatable, Sendable {
    let logHomes: CodexLogHomes
    /// OpenCode history follows the default login.
    let ownsDefaultLogin: Bool
    /// Every home's owner was read and none is this account.
    var ownsNoHome = false
    var defaultLoginUnreadable = false
    var unresolvedHomes: [String] = []
}

/// The Codex homes account cards divide between them. Rollouts never record the paying account, so a
/// home's history belongs to whoever is signed in there now: a switch in a shared home moves that
/// home's whole history to the new login, which is the accepted trade-off.
struct CodexHistoryHomes: Hashable, Sendable {
    /// Every home any account card may own, standardized, including `defaultHome`.
    let homes: [String]
    /// The home whose login Codex may keep in the Keychain instead of `auth.json`.
    let defaultHome: String
    /// xswap account homes apart from its main home, keyed to the account xswap registered there.
    let registeredOwners: [String: CodexAccountIdentity]

    /// A time-limited owner lookup can finish after the quota deadline. Keep the current login,
    /// fallback selection and candidate homes in the snapshot even in that case.
    var unresolvedClaims: CodexHistoryClaims {
        CodexHistoryClaims(
            logHomes: CodexLogHomes(read: [], cache: homes.map { URL(fileURLWithPath: $0) }),
            ownsDefaultLogin: false, defaultLoginUnreadable: true, unresolvedHomes: homes
        )
    }

    struct Owners: Sendable {
        var byHome: [String: CodexAccountIdentity] = [:]
        var unreadable: [String] = []
    }

    func owners(authStore: CodexAuthStore, checking paths: [String]? = nil) -> Owners {
        var result = Owners()
        for home in paths ?? homes {
            do {
                result.byHome[home] = try owner(of: home, authStore: authStore)
            } catch {
                AppLog.warn(LogTag.plugin("codex"), "history owner unreadable for \(home); leaving its history unassigned")
                result.unreadable.append(home)
            }
        }
        return result
    }

    func claims(for identity: CodexAccountIdentity, authStore: CodexAuthStore) -> CodexHistoryClaims {
        claims(for: identity, owners: owners(authStore: authStore))
    }

    func currentClaims(for identity: CodexAccountIdentity, authStore: CodexAuthStore) async -> CodexHistoryClaims {
        let read = { @Sendable in await loadOffMainActor { owners(authStore: authStore) } }
        if let batch = ProviderRefreshContext.batch {
            let shared = await batch.codexOwners.value(for: self, read: read)
            return claims(for: identity, owners: shared)
        }
        return claims(for: identity, owners: await read())
    }

    /// A transfer during a scan must invalidate that estimate, even when the primary login is unchanged.
    /// Each card re-reads only its own homes. Other cards have already excluded these in this batch.
    func recheck(
        _ claims: CodexHistoryClaims, for identity: CodexAccountIdentity, authStore: CodexAuthStore
    ) -> CodexHistoryClaims {
        var fresh = owners(authStore: authStore, checking: claims.logHomes.read.map(\.path))
        fresh.unreadable.append(contentsOf: claims.unresolvedHomes)
        return self.claims(for: identity, owners: fresh)
    }

    private func claims(for identity: CodexAccountIdentity, owners: Owners) -> CodexHistoryClaims {
        var owned: [URL] = []
        var foreign: [URL] = []
        var ownsDefaultLogin = false
        let unresolvedHomes = owners.unreadable
        for home in homes {
            let isOwned = owners.byHome[home] == identity
            if home == defaultHome { ownsDefaultLogin = isOwned }
            if isOwned { owned.append(URL(fileURLWithPath: home)) } else { foreign.append(URL(fileURLWithPath: home)) }
        }
        return CodexHistoryClaims(
            logHomes: CodexLogHomes(read: owned, foreign: foreign, cache: homes.map { URL(fileURLWithPath: $0) }),
            ownsDefaultLogin: ownsDefaultLogin,
            ownsNoHome: unresolvedHomes.isEmpty && owned.isEmpty,
            defaultLoginUnreadable: unresolvedHomes.contains(defaultHome),
            unresolvedHomes: unresolvedHomes
        )
    }

    /// A login that can't name its account falls back to the registry or the Keychain: crediting the
    /// likely owner beats hiding the spend.
    private func owner(of home: String, authStore: CodexAuthStore) throws -> CodexAccountIdentity? {
        if let signedIn = try CodexHomeScanner.signedInIdentity(home: home, files: authStore.files) {
            return signedIn
        }
        if let registered = registeredOwners[home] { return registered }
        guard home == defaultHome else { return nil }
        return authStore.keychainIdentity(account: CodexAuthStore.keychainAccount(codexHome: home))
    }
}

/// Separate the exact in-memory scan key from the opaque cache stamp. File paths and account
/// identifiers are needed for scanning, but must never become part of the serialized context.
struct CodexHistoryKey: Equatable, Sendable {
    let login: String
    let fallbackModel: String?
    let claimsPiUsage: Bool
    var claims: CodexHistoryClaims
    var fallbackPricing: UsageHistoryContext.FallbackPricing?

    static func fingerprint(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    var context: UsageHistoryContext {
        var owned = Set(claims.logHomes.read.map { Self.fingerprint($0.path) })
        if claims.ownsDefaultLogin { owned.insert("opencode") }
        var unresolved = Set(claims.unresolvedHomes.map(Self.fingerprint))
        if claims.defaultLoginUnreadable { unresolved.insert("opencode") }
        return UsageHistoryContext(source: login + (claimsPiUsage ? "+pi" : ""), fallbackModel: fallbackModel,
                                   ownedHomes: owned, unresolvedHomes: unresolved, fallbackPricing: fallbackPricing)
    }
}
