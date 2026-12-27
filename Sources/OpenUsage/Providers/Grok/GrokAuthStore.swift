import Foundation

struct GrokAuthEntry: Codable, Hashable, Sendable {
    var key: String?
    var refreshToken: String?
    var refresh: String?
    var idToken: String?
    var expiresAt: String?
    var expires: String?
    var oidcClientID: String?

    enum CodingKeys: String, CodingKey {
        case key
        case refreshToken = "refresh_token"
        case refresh
        case idToken = "id_token"
        case expiresAt = "expires_at"
        case expires
        case oidcClientID = "oidc_client_id"
    }
}

struct GrokAuthState: Hashable, Sendable {
    var entryKey: String
    var entry: GrokAuthEntry
    var token: String
}

enum GrokAuthError: Error, LocalizedError, Equatable {
    case notLoggedIn
    case invalidAuth
    case expired
    case credentialsChanged

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Grok not logged in. Run `grok login`."
        case .invalidAuth:
            return "Grok auth invalid. Run `grok login` again."
        case .expired:
            return "Grok auth expired. Run `grok login` again."
        case .credentialsChanged:
            return "Grok login changed during refresh. Refresh again."
        }
    }
}

/// Only ever logged: the refresh under way still uses the new token (see `GrokProvider`).
struct GrokAuthFileUnstable: LocalizedError {
    var errorDescription: String? { "auth.json kept changing while it was being saved." }
}

struct GrokAuthStore: Sendable {
    static let authPath = "~/.grok/auth.json"
    static let defaultClientID = "b1a00492-073a-47ea-816f-4c329264a828"
    static let refreshBuffer: TimeInterval = 5 * 60

    var files: TextFileAccessing
    var now: @Sendable () -> Date

    init(
        files: TextFileAccessing = LocalTextFileAccessor(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.files = files
        self.now = now
    }

    func loadAuthCandidates() throws -> [GrokAuthState] {
        guard files.exists(Self.authPath),
              let text = try? files.readText(Self.authPath),
              let auth = Self.parseAuth(text)
        else {
            throw GrokAuthError.notLoggedIn
        }

        let candidates = auth.compactMap { entryKey, entry -> GrokAuthState? in
            guard let token = trimmed(entry.key) else { return nil }
            return GrokAuthState(entryKey: entryKey, entry: entry, token: token)
        }

        guard !candidates.isEmpty else {
            throw GrokAuthError.invalidAuth
        }
        return candidates
    }

    /// Persist a token rotation into the entry it was minted for, re-reading auth.json first.
    /// Returns `false` without writing when that login is gone (file deleted by `grok logout`, entry
    /// removed) or replaced (its access or refresh token no longer matches `original`), so a late
    /// refresh answer never revives a signed-out file or overwrites another account's login.
    /// A present-but-unreadable file still throws: rebuilding it would drop other accounts' entries.
    func save(_ state: GrokAuthState, replacing original: GrokAuthEntry, attempts: Int = 5) throws -> Bool {
        guard files.exists(Self.authPath) else { return false }
        guard let existingText = try? files.readText(Self.authPath),
              var authObject = Self.parseJSONObject(existingText)
        else {
            throw GrokAuthError.invalidAuth
        }
        guard let currentEntry = Self.parseAuth(existingText)?[state.entryKey],
              trimmed(currentEntry.key) == trimmed(original.key),
              refreshToken(for: currentEntry) == refreshToken(for: original)
        else {
            return false
        }
        var entryObject = authObject[state.entryKey] as? [String: Any] ?? [:]
        entryObject["key"] = state.entry.key
        if let refreshToken = state.entry.refreshToken {
            entryObject["refresh_token"] = refreshToken
        }
        if let idToken = state.entry.idToken {
            entryObject["id_token"] = idToken
        }
        if let expiresAt = state.entry.expiresAt {
            entryObject["expires_at"] = expiresAt
        }
        authObject[state.entryKey] = entryObject

        guard JSONSerialization.isValidJSONObject(authObject) else {
            throw GrokAuthError.invalidAuth
        }
        let data = try JSONSerialization.data(withJSONObject: authObject, options: [.prettyPrinted, .sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw GrokAuthError.invalidAuth
        }
        // The whole file is rewritten from the read above. Re-reading right before the write narrows the
        // window in which another entry's newer login could be put back to its old one. Start over on the
        // changed file rather than give up: the old refresh token is already spent.
        guard try files.readTextIfPresent(Self.authPath) == existingText else {
            guard attempts > 1 else { throw GrokAuthFileUnstable() }
            return try save(state, replacing: original, attempts: attempts - 1)
        }
        try files.writeText(Self.authPath, text)
        return true
    }

    func needsRefresh(entry: GrokAuthEntry, token: String) -> Bool {
        let entryNeedsRefresh = entryExpiresAt(entry).map(needsRefresh(expiresAt:)) ?? false
        let tokenNeedsRefresh = tokenExpiresAt(token).map(needsRefresh(expiresAt:)) ?? false
        return entryNeedsRefresh || tokenNeedsRefresh
    }

    func isExpired(entry: GrokAuthEntry, token: String) -> Bool {
        guard let expiresAt = tokenExpiresAt(token) ?? entryExpiresAt(entry) else {
            return false
        }
        return now() >= expiresAt
    }

    func refreshToken(for entry: GrokAuthEntry) -> String? {
        trimmed(entry.refreshToken) ?? trimmed(entry.refresh)
    }

    func clientID(entryKey: String, entry: GrokAuthEntry) -> String {
        if let oidcClientID = trimmed(entry.oidcClientID) {
            return oidcClientID
        }
        let parts = entryKey.split(separator: "::", omittingEmptySubsequences: false)
        if let last = parts.last {
            let value = String(last).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        return Self.defaultClientID
    }

    func tokenExpiresAt(_ token: String) -> Date? {
        guard let exp = ProviderParse.jwtPayload(token)?["exp"].flatMap(ProviderParse.number) else {
            return nil
        }
        return Date(timeIntervalSince1970: exp)
    }

    static func parseAuth(_ text: String) -> [String: GrokAuthEntry]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String: GrokAuthEntry].self, from: data)
    }

    static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func entryExpiresAt(_ entry: GrokAuthEntry) -> Date? {
        if let expiresAt = trimmed(entry.expiresAt), let date = OpenUsageISO8601.date(from: expiresAt) {
            return date
        }
        if let expires = trimmed(entry.expires), let date = OpenUsageISO8601.date(from: expires) {
            return date
        }
        return nil
    }

    private func needsRefresh(expiresAt: Date) -> Bool {
        expiresAt.timeIntervalSince(now()) <= Self.refreshBuffer
    }

    private func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}
