import Foundation
import XCTest
@testable import OpenUsage

/// Re-review of items 1–2: the login check and the token write must not leave a gap in which an
/// account switch lands, and the document that is checked must be the one that is rewritten.
final class CredentialWriteBoundaryTests: XCTestCase {
    // MARK: - Cursor, real SQLite

    /// Delegates to the real sqlite3 accessor on a scratch database and runs `beforeWrite` once,
    /// right before the first write statement reaches the database.
    private final class BoundarySQLite: SQLiteAccessing, @unchecked Sendable {
        let path: String
        let inner = SQLiteCLIAccessor()
        var beforeWrite: (() -> Void)?

        init(path: String) { self.path = path }

        private func fireOnce() {
            let hook = beforeWrite
            beforeWrite = nil
            hook?()
        }

        func queryValue(path _: String, sql: String) throws -> String? {
            try inner.queryValue(path: path, sql: sql)
        }

        func execute(path _: String, sql: String) throws {
            fireOnce()
            try inner.execute(path: path, sql: sql)
        }

        func executeCountingChanges(path _: String, sql: String) throws -> Int {
            fireOnce()
            return try inner.executeCountingChanges(path: path, sql: sql)
        }
    }

    private func scratchDatabase() throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CredentialWriteBoundaryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("state.vscdb").path
        try sqlite(path, "CREATE TABLE ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB);")
        return path
    }

    private func sqlite(_ path: String, _ sql: String) throws {
        try SQLiteCLIAccessor().execute(path: path, sql: sql)
    }

    private func signIn(_ path: String, access: String, refresh: String) throws {
        try sqlite(path, """
        INSERT OR REPLACE INTO ItemTable (key, value) VALUES ('\(CursorAuthStore.accessTokenKey)', '\(access)');
        INSERT OR REPLACE INTO ItemTable (key, value) VALUES ('\(CursorAuthStore.refreshTokenKey)', '\(refresh)');
        """)
    }

    private func stored(_ path: String, _ key: String) throws -> String? {
        try SQLiteCLIAccessor().queryValue(path: path, sql: "SELECT value FROM ItemTable WHERE key = '\(key)';")
    }

    func testCursorSwitchRightBeforeTheWriteKeepsAccountB() throws {
        let path = try scratchDatabase()
        try signIn(path, access: "a-expired", refresh: "a-refresh")
        let db = BoundarySQLite(path: path)
        db.beforeWrite = { try? self.signIn(path, access: "b-access", refresh: "b-refresh") }
        let store = CursorAuthStore(sqlite: db, keychain: ServiceKeychain())

        let written = try store.saveAccessToken("a-rotated", source: .sqlite, ifRefreshTokenIs: "a-refresh")

        XCTAssertFalse(written)
        XCTAssertEqual(try stored(path, CursorAuthStore.accessTokenKey), "b-access")
        XCTAssertEqual(try stored(path, CursorAuthStore.refreshTokenKey), "b-refresh")
    }

    func testCursorSameLoginStillWritesTheRotatedToken() throws {
        let path = try scratchDatabase()
        try signIn(path, access: "a-expired", refresh: "a-refresh")
        let store = CursorAuthStore(sqlite: BoundarySQLite(path: path), keychain: ServiceKeychain())

        let written = try store.saveAccessToken("a-rotated", source: .sqlite, ifRefreshTokenIs: "a-refresh")

        XCTAssertTrue(written)
        XCTAssertEqual(try stored(path, CursorAuthStore.accessTokenKey), "a-rotated")
    }

    func testCursorSignedOutDatabaseGetsNoAccessToken() throws {
        let path = try scratchDatabase()
        let store = CursorAuthStore(sqlite: BoundarySQLite(path: path), keychain: ServiceKeychain())

        let written = try store.saveAccessToken("a-rotated", source: .sqlite, ifRefreshTokenIs: "a-refresh")

        XCTAssertFalse(written)
        XCTAssertNil(try stored(path, CursorAuthStore.accessTokenKey))
    }

    // MARK: - Codex

    private static func authJSON(_ who: String) -> String {
        """
        {"auth_mode":"chatgpt","extra_\(who)":"keep","last_refresh":"2026-01-01T00:00:00Z","tokens":{"access_token":"\(who)-access","refresh_token":"\(who)-refresh","account_id":"\(who)-account","future_field":"\(who)-future"}}
        """
    }

    /// Returns the stored text, then runs `afterRead` once with the read count.
    private final class BoundaryFiles: TextFileAccessing, @unchecked Sendable {
        var files: [String: String]
        var reads = 0
        var afterRead: ((Int) -> Void)?

        init(_ files: [String: String]) { self.files = files }

        func exists(_ path: String) -> Bool { files[path] != nil }
        func readText(_ path: String) throws -> String {
            let text = files[path] ?? ""
            reads += 1
            afterRead?(reads)
            return text
        }
        func writeText(_ path: String, _ text: String) throws { files[path] = text }
        func remove(_ path: String) throws { files.removeValue(forKey: path) }
    }

    private final class BoundaryKeychain: KeychainAccessing, @unchecked Sendable {
        var value: String?
        var reads = 0
        var afterRead: ((Int) -> Void)?

        init(_ value: String?) { self.value = value }

        func readGenericPassword(service: String) throws -> String? {
            let current = value
            reads += 1
            afterRead?(reads)
            return current
        }
        func writeGenericPassword(service: String, value: String) throws { self.value = value }
        func readGenericPassword(service: String, account: String) throws -> String? {
            try readGenericPassword(service: service)
        }
        func writeGenericPassword(service: String, account: String, value: String) throws {
            try writeGenericPassword(service: service, value: value)
        }
        func genericPasswordExists(service: String) -> Bool? { value != nil }
    }

    private func rotated(_ state: CodexAuthState) -> CodexAuthState {
        var next = state
        next.auth.tokens?.accessToken = "a-rotated"
        next.auth.tokens?.refreshToken = "a-refresh-2"
        return next
    }

    private func object(_ text: String?) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(text).utf8)) as? [String: Any])
    }

    func testCodexFileSwitchedBetweenCheckAndRewriteKeepsAccountB() throws {
        let path = "/home/.codex/auth.json"
        let files = BoundaryFiles([path: Self.authJSON("a")])
        let store = CodexAuthStore(environment: FakeEnvironment([:]), files: files, keychain: FakeKeychain())
        let onDisk = try XCTUnwrap(store.loadAuth(at: path))
        files.reads = 0
        files.afterRead = { count in if count == 1 { files.files[path] = Self.authJSON("b") } }

        XCTAssertThrowsError(try store.save(rotated(onDisk), replacing: onDisk))

        XCTAssertEqual(files.files[path], Self.authJSON("b"), "B's document must stay exactly as B wrote it")
    }

    func testCodexKeychainSwitchedBetweenCheckAndRewriteKeepsAccountB() throws {
        let keychain = BoundaryKeychain(Self.authJSON("a"))
        let store = CodexAuthStore(environment: FakeEnvironment([:]), files: FakeFiles(), keychain: keychain)
        let onDisk = try XCTUnwrap(store.loadKeychainAuth(account: "cli|test"))
        keychain.reads = 0
        keychain.afterRead = { count in if count == 1 { keychain.value = Self.authJSON("b") } }

        XCTAssertThrowsError(try store.save(rotated(onDisk), replacing: onDisk))

        XCTAssertEqual(keychain.value, Self.authJSON("b"))
    }

    func testCodexRewriteKeepsUnknownFieldsOfTheSameLogin() throws {
        let path = "/home/.codex/auth.json"
        let files = BoundaryFiles([path: Self.authJSON("a")])
        let store = CodexAuthStore(environment: FakeEnvironment([:]), files: files, keychain: FakeKeychain())
        let onDisk = try XCTUnwrap(store.loadAuth(at: path))

        try store.save(rotated(onDisk), replacing: onDisk)

        let document = try object(files.files[path])
        let tokens = try XCTUnwrap(document["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, "a-rotated")
        XCTAssertEqual(tokens["refresh_token"] as? String, "a-refresh-2")
        XCTAssertEqual(tokens["account_id"] as? String, "a-account")
        XCTAssertEqual(tokens["future_field"] as? String, "a-future")
        XCTAssertEqual(document["extra_a"] as? String, "keep")
        XCTAssertEqual(document["auth_mode"] as? String, "chatgpt")
    }
}
