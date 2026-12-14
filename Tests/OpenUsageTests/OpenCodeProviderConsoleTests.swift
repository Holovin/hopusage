import XCTest
@testable import OpenUsage

/// Fork: the OpenCode card's API Balance row alongside the local tiles — an unreadable database or a
/// rejected key must not hide the row or the reason.
@MainActor
final class OpenCodeProviderConsoleTests: XCTestCase {
    private func provider(scanner: OpenCodeUsageScanner, console: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) -> OpenCodeProvider {
        let consoleUsage = OpenCodeConsoleUsage(
            cardID: "opencode",
            authStore: OpenCodeConsoleAuthStore(
                cardID: "opencode",
                files: FakeFiles([OpenCodeConsoleAuthStore.configPath(cardID: "opencode"): #"{"apiKey":"oc_sk_test"}"#]),
                environment: FakeEnvironment()
            ),
            client: OpenCodeConsoleClient(http: RoutingHTTPClient(handler: console)),
            refreshInterval: { 7_200 }
        )
        return OpenCodeProvider(
            authStore: openCodeAuthStore(files: FakeFiles(), sqlite: OpenCodeFakeSQLite(), databasePaths: []),
            usageClient: OpenCodeUsageClient(http: FakeHTTPClient(response: HTTPResponse(statusCode: 500, headers: [:], body: Data()))),
            usageScanner: scanner,
            consoleUsage: consoleUsage
        )
    }

    private static let balanceOnly: @Sendable (HTTPRequest) async throws -> HTTPResponse = { request in
        switch request.url.path {
        case "/console/api/v2/me":
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"workspace":{"id":"wrk_1"},"scopes":["billing:read"]}"#.utf8))
        case "/console/api/billing/status":
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"availableMicroCents":"500000000"}"#.utf8))
        default:
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }
    }

    func testUnreadableDatabaseStillShowsAPIBalance() async {
        let snapshot = await provider(
            scanner: OpenCodeUsageScanner(sqlite: OpenCodeFakeSQLite(failing: ["/oc/opencode.db"]),
                                          databasePaths: { ["/oc/opencode.db"] }),
            console: Self.balanceOnly
        ).refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertNotNil(snapshot.line(label: "API Balance"))
    }

    func testRejectedKeyWithNothingElseShowsTheReason() async {
        let snapshot = await provider(
            scanner: OpenCodeUsageScanner(sqlite: OpenCodeFakeSQLite(), databasePaths: { [] }),
            console: { _ in HTTPResponse(statusCode: 401, headers: [:], body: Data()) }
        ).refresh()

        XCTAssertEqual(snapshot.errorCategory, .other)
        guard case .badge(_, let text, _, _)? = snapshot.lines.first else { return XCTFail("expected an error badge") }
        XCTAssertEqual(text, "OpenCode API: \(OpenCodeConsoleAuthError.invalidKey.localizedDescription)")
    }
}
