import CryptoKit
import Darwin
import Foundation

struct CodexTokens: Codable, Hashable, Sendable {
    var accessToken: String?
    var refreshToken: String?
    var idToken: String?
    var accountID: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case idToken = "id_token"
        case accountID = "account_id"
    }
}

struct CodexAuth: Codable, Hashable, Sendable {
    var tokens: CodexTokens?
    var lastRefresh: String?
    var apiKey: String?

    enum CodingKeys: String, CodingKey {
        case tokens
        case lastRefresh = "last_refresh"
        case apiKey = "OPENAI_API_KEY"
    }
}

struct CodexPiCredentialSource: Hashable, Sendable {
    let path: String
    let providerID: String
}

struct CodexAuthState: Hashable, Sendable {
    enum Source: Hashable, Sendable {
        case file(path: String)
        case keychain(account: String)
        case pi(CodexPiCredentialSource)
    }

    var auth: CodexAuth
    var source: Source
    var readOnly: Bool = false

    /// Whether this candidate carries a non-empty OAuth access token — the same bar `refresh()`'s
    /// probe requires before fetching usage (an API-key-only auth.json can't serve the usage API).
    /// `hasLocalCredentials()`'s first-run detection checks this, so the two can never drift.
    var hasUsableAccessToken: Bool {
        auth.tokens?.accessToken?.isEmpty == false
    }
}

enum CodexAuthError: Error, LocalizedError, Equatable {
    case notLoggedIn
    case sessionExpired
    case tokenConflict
    case tokenRevoked
    case tokenExpired
    case usageAPIKey
    case invalidAuthPayload

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Not logged in. Run `codex` to authenticate."
        case .sessionExpired:
            return "Session expired. Run `codex` to log in again."
        case .tokenConflict:
            return "Token conflict. Run `codex` to log in again."
        case .tokenRevoked:
            return "Token revoked. Run `codex` to log in again."
        case .tokenExpired:
            return "Token expired. Run `codex` to log in again."
        case .usageAPIKey:
            return "Usage not available for API key."
        case .invalidAuthPayload:
            return "Codex auth data is invalid."
        }
    }

    var allowsAuthFallback: Bool {
        switch self {
        case .sessionExpired, .tokenConflict, .tokenRevoked, .tokenExpired:
            return true
        case .notLoggedIn, .usageAPIKey, .invalidAuthPayload:
            return false
        }
    }
}

struct CodexAuthStore: Sendable {
    static let keychainService = "Codex Auth"
    /// Refresh once the access token is within this window of its JWT `exp` — the same 5-minute slack
    /// the `codex` CLI itself uses, so OpenUsage rotates on the same schedule rather than guessing.
    static let accessTokenRefreshWindow: TimeInterval = 5 * 60
    private static let authFile = "auth.json"

    var environment: EnvironmentReading
    var files: TextFileAccessing
    var keychain: KeychainAccessing
    var now: @Sendable () -> Date
    var expectedIdentity: CodexAccountIdentity?
    var additionalAuthHomes: [String]
    /// Canonical homes (see `CodexHomeScanner.canonicalHome`) whose tokens this store may rotate and
    /// write back. Empty for the plain card, which writes wherever it reads.
    var writableAuthHomes: Set<String>
    var piCredentialSources: [CodexPiCredentialSource]

    init(
        environment: EnvironmentReading = ProcessEnvironmentReader(),
        files: TextFileAccessing = LocalTextFileAccessor(),
        keychain: KeychainAccessing = SecurityKeychainAccessor(),
        now: @escaping @Sendable () -> Date = Date.init,
        expectedIdentity: CodexAccountIdentity? = nil,
        additionalAuthHomes: [String] = [],
        writableAuthHomes: Set<String> = [],
        piCredentialSources: [CodexPiCredentialSource] = []
    ) {
        self.environment = environment
        self.files = files
        self.keychain = keychain
        self.now = now
        self.expectedIdentity = expectedIdentity
        self.additionalAuthHomes = additionalAuthHomes
        self.writableAuthHomes = writableAuthHomes
        self.piCredentialSources = piCredentialSources
    }

    func loadAuthCandidates() -> [CodexAuthState] {
        authPaths().compactMap { loadAuth(at: $0) }
            + piCredentialSources.compactMap(loadPiAuth)
    }

    func loadPiAuth(_ source: CodexPiCredentialSource) -> CodexAuthState? {
        guard let auth = PiCodexLoginScanner.loadAuth(
            files: files, path: source.path, providerID: source.providerID
        ) else { return nil }
        return scoped(CodexAuthState(auth: auth, source: .pi(source), readOnly: true))
    }

    /// Reads the credential from a single on-disk auth file — the targeted counterpart to
    /// `loadKeychainAuth()`, used when reloading the exact source we already loaded from so we don't
    /// re-scan every candidate path. Returns `nil` when the file is missing, unreadable, or doesn't
    /// carry token-like auth.
    func loadAuth(at path: String) -> CodexAuthState? {
        guard files.exists(path),
              let text = try? files.readText(path),
              let auth = Self.parseAuth(text),
              Self.hasTokenLikeAuth(auth)
        else {
            return nil
        }
        return scoped(CodexAuthState(auth: auth, source: .file(path: path)))
    }

    func loadKeychainAuth() -> CodexAuthState? {
        loadKeychainAuth(account: Self.keychainAccount(codexHome: codexHome() ?? "~/.codex"))
    }

    /// Reload the same item even if the configured home or its symlink target has since changed.
    func loadKeychainAuth(account: String) -> CodexAuthState? {
        guard let auth = keychainAuth(account: account) else { return nil }
        return scoped(CodexAuthState(auth: auth, source: .keychain(account: account)))
    }

    /// The batch shares the identity only. A credential still has to pass the requesting card's scope.
    func keychainIdentity(account: String) -> CodexAccountIdentity? {
        keychainAuth(account: account).flatMap { CodexAccountIdentity(auth: $0) }
    }

    private func keychainAuth(account: String) -> CodexAuth? {
        guard let value = try? keychain.readGenericPassword(service: Self.keychainService, account: account),
              let auth = Self.parseAuth(value),
              Self.hasTokenLikeAuth(auth)
        else { return nil }
        return auth
    }

    /// Writes a token rotation back to `state`'s source. Only the rotation fields (`tokens.access_token`,
    /// `tokens.refresh_token`, `tokens.id_token`, `last_refresh`) change: the stored document is re-read
    /// and every other field — including ones this app's model does not know, at the top level or inside
    /// `tokens` — is kept. With `replacing`, the write happens only while the source still holds exactly
    /// that credential, so a login Codex rotated or replaced moments earlier is never overwritten; a
    /// document that became unreadable is left untouched as well.
    func save(_ state: CodexAuthState, replacing onDisk: CodexAuthState? = nil) throws {
        guard !state.readOnly else { throw CodexAuthError.tokenConflict }

        // One read is both checked and rewritten: checking one read and editing another would let a
        // switch between them put this login's tokens into the next login's document.
        let current = try readStoredText(state.source)
        if let onDisk {
            // Judged exactly as `loadAuth(at:)` / `loadKeychainAuth(account:)` judge a source, so a
            // read-only or scoped view compares like for like.
            guard let current, let parsed = Self.parseAuth(current), Self.hasTokenLikeAuth(parsed),
                  scoped(CodexAuthState(auth: parsed, source: state.source)) == onDisk
            else {
                throw CodexAuthError.tokenConflict
            }
        }

        var document: [String: Any]
        if let current {
            guard let parsed = ProviderParse.decodeJSONWithHexFallback(current, decode: ProviderParse.jsonObject) else {
                throw CodexAuthError.invalidAuthPayload
            }
            document = parsed
        } else {
            guard onDisk == nil else { throw CodexAuthError.tokenConflict }
            document = [:]
        }
        var tokens = document["tokens"] as? [String: Any] ?? [:]
        if let accessToken = state.auth.tokens?.accessToken { tokens["access_token"] = accessToken }
        if let refreshToken = state.auth.tokens?.refreshToken { tokens["refresh_token"] = refreshToken }
        if let idToken = state.auth.tokens?.idToken { tokens["id_token"] = idToken }
        document["tokens"] = tokens
        if let lastRefresh = state.auth.lastRefresh { document["last_refresh"] = lastRefresh }

        guard JSONSerialization.isValidJSONObject(document) else { throw CodexAuthError.invalidAuthPayload }
        let options: JSONSerialization.WritingOptions = state.source.isFile
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.withoutEscapingSlashes]
        let data = try JSONSerialization.data(withJSONObject: document, options: options)
        guard let text = String(data: data, encoding: .utf8) else { throw CodexAuthError.invalidAuthPayload }

        // Neither a file nor a Keychain item offers compare-and-swap. Re-reading right before the
        // write narrows the window to the write itself: a change since the check is never overwritten.
        guard try readStoredText(state.source) == current else { throw CodexAuthError.tokenConflict }
        switch state.source {
        case .file(let path):
            try files.writeText(path, text)
        case .keychain(let account):
            try keychain.writeGenericPassword(service: Self.keychainService, account: account, value: text)
        case .pi:
            throw CodexAuthError.tokenConflict
        }
    }

    private func readStoredText(_ source: CodexAuthState.Source) throws -> String? {
        switch source {
        case .file(let path):
            return files.exists(path) ? try files.readText(path) : nil
        case .keychain(let account):
            return try keychain.readGenericPassword(service: Self.keychainService, account: account)
        case .pi:
            throw CodexAuthError.tokenConflict
        }
    }

    /// Whether the access token should be proactively refreshed.
    ///
    /// Prefers the access token's own JWT `exp` — refresh only when it is at (or within
    /// `accessTokenRefreshWindow` of) expiry, mirroring the `codex` CLI. The hardcoded 8-day
    /// wall-clock age is only a fallback for tokens whose `exp` we can't read; on its own it forced a
    /// refresh while the access token was still valid, tripping `refresh_token_reused` (issue #516).
    /// A brand-new login with no `last_refresh` and no readable `exp` does NOT need a refresh.
    func needsRefresh(_ auth: CodexAuth) -> Bool {
        if let accessToken = auth.tokens?.accessToken,
           let expiresAt = accessTokenExpiresAt(accessToken) {
            return expiresAt.timeIntervalSince(now()) <= Self.accessTokenRefreshWindow
        }
        guard let lastRefresh = auth.lastRefresh,
              let date = OpenUsageISO8601.date(from: lastRefresh)
        else {
            return false
        }
        return now().timeIntervalSince(date) > 8 * 24 * 60 * 60
    }

    /// The access token's expiry from its JWT `exp` claim, or `nil` when the token isn't a decodable
    /// JWT or omits `exp`.
    func accessTokenExpiresAt(_ token: String) -> Date? {
        guard let exp = ProviderParse.jwtPayload(token)?["exp"].flatMap(ProviderParse.number) else {
            return nil
        }
        return Date(timeIntervalSince1970: exp)
    }

    func authPaths() -> [String] {
        let homes = CodexHomeScanner.configuredHomeValues(environment: environment) + additionalAuthHomes
        var seen = Set<String>()
        return homes.compactMap { home in
            let path = joinPath(home, Self.authFile)
            let key = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
            return seen.insert(key).inserted ? path : nil
        }
    }

    func codexHome() -> String? {
        guard let codexHome = environment.value(for: "CODEX_HOME")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !codexHome.isEmpty
        else {
            return nil
        }
        return codexHome
    }

    /// Matches Codex's `compute_store_key`: SHA-256 of the canonical home, truncated to 16 hex
    /// characters. If realpath fails, Codex hashes the original path rather than a partial resolve.
    /// The CLI's default Keychain home is ~/.codex; the legacy file search order is independent.
    static func keychainAccount(codexHome: String) -> String {
        let expanded = expandHome(codexHome)
        let canonical = expanded.withCString { path -> String in
            guard let resolved = realpath(path, nil) else { return expanded }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return "cli|" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func parseAuth(_ text: String) -> CodexAuth? {
        ProviderParse.decodeJSONWithHexFallback(text, as: CodexAuth.self)
    }

    static func hasTokenLikeAuth(_ auth: CodexAuth) -> Bool {
        if auth.tokens?.accessToken?.isEmpty == false { return true }
        if auth.apiKey?.isEmpty == false { return true }
        return false
    }

    private func joinPath(_ base: String, _ leaf: String) -> String {
        base.trimmingTrailingSlashes + "/" + leaf
    }
}

private extension CodexAuthState.Source {
    var isFile: Bool {
        if case .file = self { return true }
        return false
    }
}
