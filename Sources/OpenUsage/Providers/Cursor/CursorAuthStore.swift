import Foundation

struct CursorAuthState: Hashable, Sendable {
    enum Source: Hashable, Sendable {
        case sqlite
        case keychain
    }

    var accessToken: String?
    var refreshToken: String?
    /// Lowercased `cursorAuth/stripeMembershipType` from the Cursor state DB when present.
    var membershipType: String?
    var source: Source
}

enum CursorAuthError: Error, LocalizedError, Equatable {
    case notLoggedIn
    case sessionExpired
    case tokenExpired
    case credentialsChanged

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Not logged in. Sign in via the Grok Build app or run `agent login`."
        case .sessionExpired:
            return "Session expired. Sign in via the Grok Build app or run `agent login`."
        case .tokenExpired:
            return "Token expired. Sign in via the Grok Build app or run `agent login`."
        case .credentialsChanged:
            return "Grok Build login changed during refresh. Refresh again."
        }
    }
}

struct CursorAuthStore: Sendable {
    static let stateDBPath = "~/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
    static let accessTokenKey = "cursorAuth/accessToken"
    static let refreshTokenKey = "cursorAuth/refreshToken"
    static let membershipTypeKey = "cursorAuth/stripeMembershipType"
    static let keychainAccessTokenService = "cursor-access-token"
    static let keychainRefreshTokenService = "cursor-refresh-token"
    static let refreshBufferSeconds: TimeInterval = 5 * 60

    var sqlite: SQLiteAccessing
    var keychain: KeychainAccessing
    var now: @Sendable () -> Date

    init(
        sqlite: SQLiteAccessing = SystemSQLite(),
        keychain: KeychainAccessing = SecurityKeychainAccessor(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.sqlite = sqlite
        self.keychain = keychain
        self.now = now
    }

    func loadAuthState() -> CursorAuthState? {
        let stored = readState()
        let access = stored[Self.accessTokenKey]
        let refresh = stored[Self.refreshTokenKey]
        let membership = stored[Self.membershipTypeKey]?.lowercased()

        if access != nil || refresh != nil {
            // Only a Free login with a known, different subject can be displaced by Keychain.
            if membership == "free", let subject = Self.tokenSubject(access),
               let other = readKeychainValue(Self.keychainAccessTokenService),
               let otherSubject = Self.tokenSubject(other), subject != otherSubject {
                return keychainState(access: other)
            }
            return CursorAuthState(accessToken: access, refreshToken: refresh,
                                   membershipType: membership, source: .sqlite)
        }
        return keychainState(access: readKeychainValue(Self.keychainAccessTokenService))
    }

    private func keychainState(access: String?) -> CursorAuthState? {
        let refresh = readKeychainValue(Self.keychainRefreshTokenService)
        guard access != nil || refresh != nil else { return nil }
        // A membership from SQLite has no proven link to this subject.
        return CursorAuthState(accessToken: access, refreshToken: refresh, membershipType: nil, source: .keychain)
    }

    func needsRefresh(_ accessToken: String?) -> Bool {
        guard let accessToken,
              let expiresAt = Self.tokenExpiration(accessToken)
        else {
            return true
        }
        return expiresAt.timeIntervalSince(now()) <= Self.refreshBufferSeconds
    }

    /// Persist a rotated access token only while the login it was minted for is still in place.
    /// The refresh token identifies that login: if it is gone (signed out) or different (another
    /// account signed in) while the request was in flight, nothing is written and `false` is
    /// returned.
    ///
    /// The state database gets the check and the write as one SQL statement, so the condition and
    /// the write see the same row under SQLite's write lock: a switch lands either before it (nothing
    /// is written) or after it (the new login replaces the token). The Keychain offers no
    /// compare-and-swap; there the check is re-read right before the write, which narrows the window
    /// to that one write but can't close it.
    func saveAccessToken(
        _ accessToken: String,
        source: CursorAuthState.Source,
        ifRefreshTokenIs expectedRefreshToken: String
    ) throws -> Bool {
        let expected = expectedRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        switch source {
        case .sqlite:
            let sql = """
            INSERT OR REPLACE INTO ItemTable (key, value) \
            SELECT '\(Self.sqlEscaped(Self.accessTokenKey))', '\(Self.sqlEscaped(accessToken))' \
            WHERE EXISTS (SELECT 1 FROM ItemTable WHERE key = '\(Self.sqlEscaped(Self.refreshTokenKey))' \
            AND trim(CAST(value AS TEXT), char(32,9,10,13)) = '\(Self.sqlEscaped(expected))');
            """
            return try sqlite.executeCountingChanges(path: Self.stateDBPath, sql: sql) > 0
        case .keychain:
            guard readKeychainValue(Self.keychainRefreshTokenService) == expected else { return false }
            try keychain.writeGenericPassword(service: Self.keychainAccessTokenService, value: accessToken)
            return true
        }
    }

    func saveAccessToken(_ accessToken: String, source: CursorAuthState.Source) throws {
        switch source {
        case .sqlite:
            try writeStateValue(Self.accessTokenKey, accessToken)
        case .keychain:
            try keychain.writeGenericPassword(service: Self.keychainAccessTokenService, value: accessToken)
        }
    }

    /// One SQLite snapshot prevents combining rows from opposite sides of a login change.
    private func readState() -> [String: String] {
        let keys = [Self.accessTokenKey, Self.refreshTokenKey, Self.membershipTypeKey]
        let sql = """
        SELECT json_group_object(key, CAST(value AS TEXT)) FROM ItemTable
        WHERE key IN (\(keys.map { "'\(Self.sqlEscaped($0))'" }.joined(separator: ", "))) AND value IS NOT NULL;
        """
        do {
            guard let json = try sqlite.queryValue(path: Self.stateDBPath, sql: sql) else { return [:] }
            return try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
                .compactMapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        } catch {
            // A SQLite diagnostic can contain credentials. Log only the affected source.
            AppLog.warn(LogTag.auth("cursor"), "Could not read the state database. Checking Keychain.")
            return [:]
        }
    }

    private func writeStateValue(_ key: String, _ value: String) throws {
        let sql = """
        INSERT OR REPLACE INTO ItemTable (key, value) VALUES ('\(Self.sqlEscaped(key))', '\(Self.sqlEscaped(value))');
        """
        try sqlite.execute(path: Self.stateDBPath, sql: sql)
    }

    private func readKeychainValue(_ service: String) -> String? {
        guard let value = try? keychain.readGenericPassword(service: service) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func tokenExpiration(_ token: String) -> Date? {
        guard let exp = ProviderParse.jwtPayload(token)?["exp"].flatMap(ProviderParse.number) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    static func tokenSubject(_ token: String?) -> String? {
        guard let token,
              let subject = ProviderParse.jwtPayload(token)?["sub"] as? String
        else {
            return nil
        }
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func sqlEscaped(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "''")
    }
}
