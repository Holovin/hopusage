import XCTest
@testable import OpenUsage

/// A token refresh is a network round trip. While it is in flight the user can sign out or sign in
/// as someone else; the late answer for the old login must not overwrite either outcome.
@MainActor
final class CredentialRefreshRaceTests: XCTestCase {
    private let grokKey = "https://auth.x.ai::client"
    private let now = OpenUsageISO8601.date(from: "2026-02-02T00:00:00.000Z")!

    private func grokAuth(key: String, refresh: String, expiresAt: String = "2026-01-01T00:00:00.000Z") -> String {
        """
        {"\(grokKey)":{"key":"\(key)","refresh_token":"\(refresh)","expires_at":"\(expiresAt)"}}
        """
    }

    private func grokProvider(files: FakeFiles, onRefresh: @escaping @Sendable () -> Void) -> GrokProvider {
        let http = RoutingHTTPClient { request in
            if request.url == GrokUsageClient.refreshURL {
                onRefresh()
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"{"access_token":"a-rotated","refresh_token":"a-refresh-2","expires_in":3600}"#.utf8)
                )
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        let now = self.now
        return GrokProvider(
            authStore: GrokAuthStore(files: files, now: { now }),
            usageClient: GrokUsageClient(httpClient: http),
            logUsageScanner: GrokLogFixture.scanner(home: nil),
            now: { now },
            pricing: { TestPricing.bundled }
        )
    }

    func testGrokLateRefreshAfterLogoutLeavesTheFileDeleted() async {
        let files = FakeFiles([GrokAuthStore.authPath: grokAuth(key: "a-expired", refresh: "a-refresh")])
        let provider = grokProvider(files: files) {
            files.files.removeValue(forKey: GrokAuthStore.authPath)
        }

        _ = await provider.refresh()

        XCTAssertNil(files.files[GrokAuthStore.authPath], "a late refresh must not recreate a signed-out auth.json")
    }

    func testGrokLateRefreshAfterSwitchingAccountsKeepsTheNewLogin() async {
        let files = FakeFiles([GrokAuthStore.authPath: grokAuth(key: "a-expired", refresh: "a-refresh")])
        let loginB = grokAuth(key: "b-token", refresh: "b-refresh", expiresAt: "2026-12-01T00:00:00.000Z")
        let provider = grokProvider(files: files) {
            files.files[GrokAuthStore.authPath] = loginB
        }

        _ = await provider.refresh()

        XCTAssertEqual(files.files[GrokAuthStore.authPath], loginB, "account B's login must survive A's late refresh")
    }

    // MARK: - Cursor

    private func cursorProvider(
        sqlite: SQLiteAccessing,
        keychain: KeychainAccessing,
        onRefresh: @escaping @Sendable () -> Void
    ) -> CursorProvider {
        let http = RoutingHTTPClient { request in
            if request.url == CursorUsageClient.refreshURL {
                onRefresh()
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"access_token":"a-rotated"}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
        return CursorProvider(
            authStore: CursorAuthStore(sqlite: sqlite, keychain: keychain),
            usageClient: CursorUsageClient(http: http)
        )
    }

    func testCursorLateRefreshAfterLogoutWritesNothing() async {
        let sqlite = KeyValueSQLite(values: [
            CursorAuthStore.accessTokenKey: "a-expired",
            CursorAuthStore.refreshTokenKey: "a-refresh"
        ])
        let provider = cursorProvider(sqlite: sqlite, keychain: ServiceKeychain()) {
            sqlite.values = [:]
        }

        _ = await provider.refresh()

        XCTAssertNil(sqlite.writtenValues[CursorAuthStore.accessTokenKey], "a signed-out state DB must stay signed out")
    }

    func testCursorLateRefreshAfterSwitchingAccountsKeepsTheNewLogin() async {
        let sqlite = KeyValueSQLite(values: [
            CursorAuthStore.accessTokenKey: "a-expired",
            CursorAuthStore.refreshTokenKey: "a-refresh"
        ])
        let provider = cursorProvider(sqlite: sqlite, keychain: ServiceKeychain()) {
            sqlite.values = [
                CursorAuthStore.accessTokenKey: makeCursorJWT(sub: "b"),
                CursorAuthStore.refreshTokenKey: "b-refresh"
            ]
        }

        _ = await provider.refresh()

        XCTAssertNil(sqlite.writtenValues[CursorAuthStore.accessTokenKey], "A's token must not land on B's login")
    }

    func testCursorKeychainLateRefreshAfterSwitchingAccountsKeepsTheNewLogin() async {
        let keychain = ServiceKeychain(values: [
            CursorAuthStore.keychainAccessTokenService: "a-expired",
            CursorAuthStore.keychainRefreshTokenService: "a-refresh"
        ])
        let provider = cursorProvider(sqlite: KeyValueSQLite(), keychain: keychain) {
            keychain.values = [
                CursorAuthStore.keychainAccessTokenService: makeCursorJWT(sub: "b"),
                CursorAuthStore.keychainRefreshTokenService: "b-refresh"
            ]
        }

        _ = await provider.refresh()

        XCTAssertEqual(keychain.values[CursorAuthStore.keychainAccessTokenService], makeCursorJWT(sub: "b"))
    }

    func testCursorRefreshForTheSameLoginStillPersists() async {
        let sqlite = KeyValueSQLite(values: [
            CursorAuthStore.accessTokenKey: "a-expired",
            CursorAuthStore.refreshTokenKey: "a-refresh"
        ])
        let provider = cursorProvider(sqlite: sqlite, keychain: ServiceKeychain()) {}

        _ = await provider.refresh()

        XCTAssertEqual(sqlite.writtenValues[CursorAuthStore.accessTokenKey], "a-rotated")
    }
}
