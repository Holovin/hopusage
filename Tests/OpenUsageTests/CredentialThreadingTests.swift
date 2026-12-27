import XCTest
@testable import OpenUsage

/// Credential files can sit on a slow disk, so providers must not read or write them on the main thread.
@MainActor
final class CredentialThreadingTests: XCTestCase {
    private typealias Fixtures = CodexMultiAccountFixtures
    private nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private nonisolated static let codexPath = "/test/home/auth.json"

    // MARK: - Codex

    private func codexToken(expiresIn seconds: TimeInterval) -> String {
        Fixtures.token(accountID: "A", email: "a@test", exp: Self.now.addingTimeInterval(seconds))
    }

    private func codexProvider(files: ThreadRecordingFiles, accountCard: Bool) -> CodexProvider {
        let rotated = codexToken(expiresIn: 3600)
        let http = RoutingHTTPClient { request in
            guard request.url.host == "auth.openai.com" else { return Fixtures.usageResponse() }
            let body = #"{"access_token":"\#(rotated)","refresh_token":"rt2"}"#
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
        }
        let store = CodexAuthStore(
            environment: FakeEnvironment(["CODEX_HOME": "/test/home"]), files: files, keychain: FakeKeychain(),
            now: { Self.now },
            expectedIdentity: accountCard ? CodexAccountIdentity(accountID: "A", email: "a@test") : nil,
            writableAuthHomes: accountCard ? [CodexHomeScanner.canonicalHome("/test/home")] : []
        )
        return .isolated(authStore: store, usageClient: CodexUsageClient(http: http), now: { Self.now })
    }

    private func expiredCodexFiles() -> ThreadRecordingFiles {
        ThreadRecordingFiles([
            Self.codexPath: Fixtures.codexAuth(
                accountID: "A", email: "a@test", accessToken: codexToken(expiresIn: -60)
            ),
        ])
    }

    func testCodexPlainCardRefreshKeepsCredentialFilesOffTheMainThread() async {
        let files = expiredCodexFiles()

        let snapshot = await codexProvider(files: files, accountCard: false).refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(files.writtenPaths, [Self.codexPath], "the rotated token is saved")
        XCTAssertTrue(files.readPaths.contains(Self.codexPath))
        XCTAssertEqual(files.mainThreadPaths, [])
    }

    func testCodexAccountCardRefreshKeepsCredentialFilesOffTheMainThread() async {
        let files = expiredCodexFiles()

        let snapshot = await codexProvider(files: files, accountCard: true).refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(files.writtenPaths, [Self.codexPath], "the rotated token is saved")
        XCTAssertTrue(files.readPaths.contains(Self.codexPath))
        XCTAssertEqual(files.mainThreadPaths, [])
    }

    func testCodexCredentialProbeKeepsCredentialFilesOffTheMainThread() async {
        let files = expiredCodexFiles()

        let hasCredentials = await codexProvider(files: files, accountCard: false).hasLocalCredentials()

        XCTAssertTrue(hasCredentials)
        XCTAssertTrue(files.readPaths.contains(Self.codexPath))
        XCTAssertEqual(files.mainThreadPaths, [])
    }

    // MARK: - Grok

    private func grokProvider(
        files: ThreadRecordingFiles, onRefresh: @escaping @Sendable () -> Void = {}
    ) -> GrokProvider {
        let http = RoutingHTTPClient { request in
            guard request.url == GrokUsageClient.refreshURL else {
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
            onRefresh()
            let body = #"{"access_token":"rotated","refresh_token":"refresh-2","expires_in":3600}"#
            return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
        }
        return GrokProvider(
            authStore: GrokAuthStore(files: files, now: { Self.now }),
            usageClient: GrokUsageClient(httpClient: http),
            logUsageScanner: GrokLogFixture.scanner(home: nil),
            now: { Self.now },
            pricing: { TestPricing.bundled }
        )
    }

    private func expiredGrokFiles() -> ThreadRecordingFiles {
        ThreadRecordingFiles([
            GrokAuthStore.authPath: #"""
            {"https://auth.x.ai::client":{"key":"expired","refresh_token":"refresh","expires_at":"2026-01-01T00:00:00.000Z"}}
            """#,
        ])
    }

    func testGrokTokenRotationKeepsTheAuthFileOffTheMainThread() async {
        let files = expiredGrokFiles()

        _ = await grokProvider(files: files).refresh()

        XCTAssertTrue(files.readPaths.contains(GrokAuthStore.authPath))
        XCTAssertEqual(files.writtenPaths, [GrokAuthStore.authPath], "the rotated token is saved")
        XCTAssertEqual(files.mainThreadPaths, [])
    }

    /// The old refresh token is already spent, so losing the new one would sign the user out.
    func testGrokRefreshCancelledDuringRotationStillSavesTheNewToken() async throws {
        let files = expiredGrokFiles()
        let provider = grokProvider(files: files) {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let refresh = Task {
            _ = await provider.refresh()
            return Task.isCancelled
        }

        let wasCancelled = await refresh.value

        XCTAssertTrue(wasCancelled)
        let saved = try XCTUnwrap(GrokAuthStore.parseAuth(files.readText(GrokAuthStore.authPath)))
        XCTAssertEqual(saved["https://auth.x.ai::client"]?.key, "rotated")
        XCTAssertEqual(saved["https://auth.x.ai::client"]?.refreshToken, "refresh-2")
    }
}

/// Records every access and which of them ran on the main thread.
private final class ThreadRecordingFiles: TextFileAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: String]
    private var reads: [String] = []
    private var writes: [String] = []
    private var onMainThread: [String] = []

    init(_ files: [String: String]) { self.files = files }

    var readPaths: [String] { lock.withLock { reads } }
    var writtenPaths: [String] { lock.withLock { writes } }
    var mainThreadPaths: [String] { lock.withLock { onMainThread } }

    func exists(_ path: String) -> Bool {
        access(path) { files[path] != nil }
    }

    func readText(_ path: String) throws -> String {
        try access(path) {
            reads.append(path)
            guard let text = files[path] else { throw CocoaError(.fileReadNoSuchFile) }
            return text
        }
    }

    func writeText(_ path: String, _ text: String) throws {
        access(path) {
            writes.append(path)
            files[path] = text
        }
    }

    func remove(_ path: String) throws {
        access(path) { files[path] = nil }
    }

    private func access<Result>(_ path: String, _ body: () throws -> Result) rethrows -> Result {
        let isMainThread = Thread.isMainThread
        return try lock.withLock {
            if isMainThread { onMainThread.append(path) }
            return try body()
        }
    }
}
