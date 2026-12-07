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
        sqlite: SQLiteAccessing = SQLiteCLIAccessor(),
        keychain: KeychainAccessing = SecurityKeychainAccessor(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.sqlite = sqlite
        self.keychain = keychain
        self.now = now
    }

    func loadAuthState() -> CursorAuthState? {
        let sqliteAccessToken = readStateValue(Self.accessTokenKey)
        let sqliteRefreshToken = readStateValue(Self.refreshTokenKey)
        let sqliteMembershipType = readStateValue(Self.membershipTypeKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let keychainAccessToken = readKeychainValue(Self.keychainAccessTokenService)
        let keychainRefreshToken = readKeychainValue(Self.keychainRefreshTokenService)

        let hasSQLiteAuth = sqliteAccessToken != nil || sqliteRefreshToken != nil
        let hasKeychainAuth = keychainAccessToken != nil || keychainRefreshToken != nil

        if hasSQLiteAuth {
            let sqliteSubject = Self.tokenSubject(sqliteAccessToken)
            let keychainSubject = Self.tokenSubject(keychainAccessToken)
            let subjectsDiffer = sqliteSubject != nil && keychainSubject != nil && sqliteSubject != keychainSubject
            if hasKeychainAuth, sqliteMembershipType == "free", subjectsDiffer {
                // SQLite looks like a free account for a different subject; do not carry that
                // membership onto the keychain session.
                return CursorAuthState(
                    accessToken: keychainAccessToken,
                    refreshToken: keychainRefreshToken,
                    membershipType: nil,
                    source: .keychain
                )
            }

            return CursorAuthState(
                accessToken: sqliteAccessToken,
                refreshToken: sqliteRefreshToken,
                membershipType: sqliteMembershipType,
                source: .sqlite
            )
        }

        if hasKeychainAuth {
            // Keychain-only auth has no proven link to the state-DB membership row; leave it unset
            // rather than attaching another account's stripeMembershipType.
            return CursorAuthState(
                accessToken: keychainAccessToken,
                refreshToken: keychainRefreshToken,
                membershipType: nil,
                source: .keychain
            )
        }

        return nil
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

    private func readStateValue(_ key: String) -> String? {
        let sql = "SELECT value FROM ItemTable WHERE key = '\(Self.sqlEscaped(key))' LIMIT 1;"
        guard let value = try? sqlite.queryValue(path: Self.stateDBPath, sql: sql) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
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
