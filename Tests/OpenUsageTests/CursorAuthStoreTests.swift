import XCTest
@testable import OpenUsage

final class CursorAuthStoreTests: XCTestCase {
    func testPaidSQLiteLoginUsesOneStatementAndNoKeychainReads() {
        struct UnusedKeychain: KeychainAccessing {
            func readGenericPassword(service: String) throws -> String? { XCTFail("Keychain read"); return nil }
            func writeGenericPassword(service: String, value: String) throws { XCTFail("Keychain write") }
        }
        let sqlite = KeyValueSQLite(values: [
            CursorAuthStore.accessTokenKey: " access \n",
            CursorAuthStore.refreshTokenKey: " refresh ",
            CursorAuthStore.membershipTypeKey: " Team "
        ])
        let state = CursorAuthStore(sqlite: sqlite, keychain: UnusedKeychain()).loadAuthState()
        XCTAssertEqual(sqlite.queryCount, 1)
        XCTAssertEqual(state?.accessToken, "access")
        XCTAssertEqual(state?.refreshToken, "refresh")
        XCTAssertEqual(state?.membershipType, "team")
    }

    func testPrefersKeychainWhenSQLiteLooksFreeAndSubjectsDiffer() {
        let sqliteToken = makeCursorJWT(sub: "google-oauth2|sqlite-user")
        let keychainToken = makeCursorJWT(sub: "auth0|keychain-user")
        let sqlite = KeyValueSQLite(values: [
            CursorAuthStore.accessTokenKey: sqliteToken,
            CursorAuthStore.refreshTokenKey: "sqlite-refresh",
            CursorAuthStore.membershipTypeKey: "free"
        ])
        let keychain = ServiceKeychain(values: [
            CursorAuthStore.keychainAccessTokenService: keychainToken,
            CursorAuthStore.keychainRefreshTokenService: "keychain-refresh"
        ])
        let store = CursorAuthStore(sqlite: sqlite, keychain: keychain)

        let state = store.loadAuthState()

        XCTAssertEqual(state?.source, .keychain)
        XCTAssertEqual(state?.accessToken, keychainToken)
        XCTAssertEqual(state?.refreshToken, "keychain-refresh")
        XCTAssertNil(state?.membershipType)
    }

    func testLoadsEnterpriseMembershipTypeFromSQLite() {
        let token = makeCursorJWT(sub: "google-oauth2|enterprise-user")
        let store = CursorAuthStore(
            sqlite: KeyValueSQLite(values: [
                CursorAuthStore.accessTokenKey: token,
                CursorAuthStore.membershipTypeKey: "Enterprise"
            ]),
            keychain: FakeKeychain()
        )

        XCTAssertEqual(store.loadAuthState()?.membershipType, "enterprise")
    }

    func testPersistsSQLiteAccessToken() throws {
        let sqlite = KeyValueSQLite()
        let store = CursorAuthStore(sqlite: sqlite, keychain: FakeKeychain())

        try store.saveAccessToken("fresh-token", source: .sqlite)

        XCTAssertEqual(sqlite.writtenValues[CursorAuthStore.accessTokenKey], "fresh-token")
    }
}
