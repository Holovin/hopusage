import XCTest
import os
@testable import OpenUsage

/// The shipped pricing resources (supplement + LiteLLM/models.dev snapshots) as a ready-to-use
/// `ModelPricing` — loaded once, entirely offline (no store, no network, no disk cache). Tests that
/// price real model names use this the way production code uses `ModelPricingStore.current()`.
enum TestPricing {
    static let bundled: ModelPricing = {
        func resource(_ name: String) -> Data {
            guard let url = Bundle.openUsageResources.url(forResource: name, withExtension: "json"),
                  let data = try? Data(contentsOf: url) else {
                fatalError("bundled resource \(name).json missing")
            }
            return data
        }
        return ModelPricing(
            supplement: try! PricingSupplement.decode(from: resource("pricing_supplement")),
            primary: try! PricingCatalogCodecs.catalogFromCompact(resource("pricing_litellm_snapshot")),
            secondary: try! PricingCatalogCodecs.catalogFromCompact(resource("pricing_models_dev_snapshot"))
        )
    }()
}

/// Shared test doubles used across provider and store tests.
struct FakeEnvironment: EnvironmentReading {
    var values: [String: String]

    init(_ values: [String: String] = [:]) {
        self.values = values
    }

    func value(for name: String) -> String? {
        values[name]
    }
}

final class FakeFiles: TextFileAccessing, @unchecked Sendable {
    var files: [String: String]

    init(_ files: [String: String] = [:]) {
        self.files = files
    }

    func exists(_ path: String) -> Bool {
        files[path] != nil
    }

    func readText(_ path: String) throws -> String {
        files[path] ?? ""
    }

    func writeText(_ path: String, _ text: String) throws {
        files[path] = text
    }

    func remove(_ path: String) throws {
        files.removeValue(forKey: path)
    }
}

final class FakeKeychain: KeychainAccessing, @unchecked Sendable {
    var value: String?

    init(_ value: String? = nil) {
        self.value = value
    }

    func readGenericPassword(service: String) throws -> String? {
        value
    }

    func writeGenericPassword(service: String, value: String) throws {
        self.value = value
    }
}

final class ThreadRecordingKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    private var writeWasMainThread: Bool?

    var lastWriteWasMainThread: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return writeWasMainThread
    }

    init(values: [String: String] = [:]) {
        self.values = values
    }

    func readGenericPassword(service: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[service]
    }

    func writeGenericPassword(service: String, value: String) throws {
        let isMainThread = Thread.isMainThread
        lock.lock()
        values[service] = value
        writeWasMainThread = isMainThread
        lock.unlock()
    }

    func readGenericPassword(service: String, account: String) throws -> String? {
        try readGenericPassword(service: service)
    }

    func writeGenericPassword(service: String, account: String, value: String) throws {
        try writeGenericPassword(service: service, value: value)
    }
}

final class ServiceKeychain: KeychainAccessing, @unchecked Sendable {
    var values: [String: String]
    var currentUserValues: [String: String]

    init(values: [String: String] = [:], currentUserValues: [String: String] = [:]) {
        self.values = values
        self.currentUserValues = currentUserValues
    }

    func readGenericPassword(service: String) throws -> String? {
        values[service]
    }

    func writeGenericPassword(service: String, value: String) throws {
        values[service] = value
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? {
        currentUserValues[service]
    }

    func writeGenericPasswordForCurrentUser(service: String, value: String) throws {
        currentUserValues[service] = value
    }
}

final class FakeHTTPClient: HTTPClient, @unchecked Sendable {
    var response: HTTPResponse
    var requests: [HTTPRequest] = []

    init(response: HTTPResponse) {
        self.response = response
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        return response
    }
}

/// Test-target-only default so test doubles don't each need a stub. The app target has no such
/// default on purpose: a real provider must decide its own credential probe (see `FirstRunSeeder`).
extension ProviderRuntime {
    func hasLocalCredentials() async -> Bool { false }
}

extension CodexHistoryHomes {
    /// The homes whose history `identity` owns right now, judged from `files` alone.
    func ownedHomes(by identity: CodexAccountIdentity, files: TextFileAccessing) -> [String] {
        let authStore = CodexAuthStore(environment: FakeEnvironment([:]), files: files, keychain: FakeKeychain())
        return claims(for: identity, authStore: authStore).logHomes.read.map(\.path)
    }
}

extension ClaudeProvider {
    /// Credential and native history tests should never include the developer's personal pi sessions.
    static func isolated(
        authStore: ClaudeAuthStore,
        usageClient: ClaudeUsageClient = ClaudeUsageClient(
            httpClient: FakeHTTPClient(response: HTTPResponse(statusCode: 500, headers: [:], body: Data()))
        ),
        logUsageScanner: ClaudeLogUsageScanner = ClaudeLogFixture.scanner(home: nil),
        now: @escaping @Sendable () -> Date = Date.init
    ) -> ClaudeProvider {
        ClaudeProvider(
            authStore: authStore, usageClient: usageClient, logUsageScanner: logUsageScanner,
            piUsageScanner: .emptyFixture(), now: now, pricing: { TestPricing.bundled }
        )
    }
}

extension CodexProvider {
    /// Counts only `logUsageScanner`'s rollouts, so a developer's real pi and OpenCode history never
    /// folds into fixture totals.
    static func isolated(
        localHistoryWait: Duration = .seconds(5),
        provider: Provider = CodexProvider.makeProvider(),
        authStore: CodexAuthStore = CodexAuthStore(),
        usageClient: CodexUsageClient = CodexUsageClient(),
        logUsageScanner: CodexLogUsageScanner = CodexLogFixture.scanner(home: nil),
        historyScope: CodexHistoryScope = .allHomes,
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = { TestPricing.bundled }
    ) -> CodexProvider {
        CodexProvider(
            localHistoryWait: localHistoryWait, provider: provider, authStore: authStore, usageClient: usageClient,
            logUsageScanner: logUsageScanner, piUsageScanner: .emptyFixture(),
            openCodeUsageScanner: OpenCodeCodexUsageScanner(databasePaths: { [] }), historyScope: historyScope,
            now: now, pricing: pricing, fallbackModel: { nil }
        )
    }
}


@MainActor
final class TestProviderRuntime: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor]
    let snapshot: ProviderSnapshot

    init(provider: Provider, descriptors: [WidgetDescriptor], snapshot: ProviderSnapshot) {
        self.provider = provider
        self.widgetDescriptors = descriptors
        self.snapshot = snapshot
    }

    func refresh() async -> ProviderSnapshot {
        snapshot
    }
}

@MainActor
final class CountingProviderRuntime: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor]
    let snapshot: ProviderSnapshot
    var refreshCount = 0

    init(provider: Provider, descriptors: [WidgetDescriptor], snapshot: ProviderSnapshot) {
        self.provider = provider
        self.widgetDescriptors = descriptors
        self.snapshot = snapshot
    }

    func refresh() async -> ProviderSnapshot {
        refreshCount += 1
        return snapshot
    }
}

/// A runtime whose `refresh()` never returns on its own — it waits until it is cancelled. Models the
/// hung provider the refresh deadline exists to bound (a subprocess that never exits, a credential read
/// that blocks). `wasCancelled` records whether the store actually cancelled the work it gave up on.
@MainActor
final class HangingProviderRuntime: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor]
    private(set) var wasCancelled = false

    init(provider: Provider, descriptors: [WidgetDescriptor]) {
        self.provider = provider
        self.widgetDescriptors = descriptors
    }

    func refresh() async -> ProviderSnapshot {
        // Far longer than any test's injected deadline, so the deadline always wins the race. The sleep
        // is cancellable purely so a test can observe the cancellation and the task doesn't outlive it.
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            wasCancelled = true
        }
        return ProviderSnapshot.error(provider: provider, message: "hung")
    }
}

/// A runtime that returns a different snapshot per refresh (then repeats the last), counting calls —
/// for sequences like a success that later turns into a failure, or a failure that recovers, which
/// `CountingProviderRuntime` (one fixed snapshot) can't express.
@MainActor
final class SequenceProviderRuntime: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor]
    private let snapshots: [ProviderSnapshot]
    private(set) var refreshCount = 0

    init(provider: Provider, descriptors: [WidgetDescriptor], snapshots: [ProviderSnapshot]) {
        self.provider = provider
        self.widgetDescriptors = descriptors
        self.snapshots = snapshots
    }

    func refresh() async -> ProviderSnapshot {
        let snapshot = snapshots[min(refreshCount, snapshots.count - 1)]
        refreshCount += 1
        return snapshot
    }
}

/// An unsigned Cursor-style JWT whose payload carries the `sub`/`exp` claims the auth store parses.
/// Pass `sub: nil` for a token without a subject claim.
func makeCursorJWT(sub: String? = "google-oauth2|user", exp: Double = 9_999_999_999) -> String {
    let payload = sub.map { #"{"sub":"\#($0)","exp":\#(exp)}"# } ?? #"{"exp":\#(exp)}"#
    let encoded = Data(payload.utf8).base64EncodedString()
        .replacingOccurrences(of: "=", with: "")
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
    return "a.\(encoded).c"
}

/// A key/value-table SQLite stand-in (Cursor's `state.vscdb` shape): `queryValue` returns the value
/// whose key appears in the SQL, and `execute` records `(key, value) VALUES (…)` upserts so tests
/// can assert what was persisted.
final class KeyValueSQLite: SQLiteAccessing, @unchecked Sendable {
    var values: [String: String]
    var writtenValues: [String: String] = [:]

    init(values: [String: String] = [:]) {
        self.values = values
    }

    private(set) var queryCount = 0

    func queryValue(path: String, sql: String) throws -> String? {
        queryCount += 1
        if sql.contains("json_group_object") {
            let selected = values.filter { sql.contains($0.key) }
            return String(decoding: try JSONEncoder().encode(selected), as: UTF8.self)
        }
        for (key, value) in values where sql.contains(key) {
            return value
        }
        return nil
    }

    func execute(path: String, sql: String) throws {
        guard let key = sqlValue(after: "(key, value) VALUES ('", in: sql),
              let value = sqlValue(after: "', '", in: sql)
        else {
            return
        }
        writtenValues[key] = value
    }

    /// The conditional write `CursorAuthStore` issues: `... SELECT '<key>', '<value>' WHERE EXISTS
    /// (... key = '<guard key>' AND trim(value, ...) = '<expected>')`.
    func executeCountingChanges(path: String, sql: String) throws -> Int {
        guard let key = sqlValue(after: "SELECT '", in: sql),
              let value = sqlValue(after: "', '", in: sql),
              let guardKey = sqlValue(after: "WHERE key = '", in: sql),
              let expected = sqlValue(after: ")) = '", in: sql)
        else { return 0 }
        guard values[guardKey]?.trimmingCharacters(in: .whitespacesAndNewlines) == expected else { return 0 }
        writtenValues[key] = value
        values[key] = value
        return 1
    }

    private func sqlValue(after marker: String, in sql: String) -> String? {
        guard let start = sql.range(of: marker)?.upperBound,
              let end = sql[start...].range(of: "'")?.lowerBound
        else {
            return nil
        }
        return String(sql[start..<end]).replacingOccurrences(of: "''", with: "'")
    }
}

/// Routes each request through a handler and records every request — for multi-request flows like
/// the 401 → token refresh → retry sequence, where a single canned response can't express the flow.
final class RoutingHTTPClient: HTTPClient, @unchecked Sendable {
    private let requestsLock = OSAllocatedUnfairLock(initialState: [HTTPRequest]())
    var requests: [HTTPRequest] { requestsLock.withLock { $0 } }
    private let handler: @Sendable (HTTPRequest) async throws -> HTTPResponse

    init(handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) {
        self.handler = handler
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requestsLock.withLock { $0.append(request) }
        return try await handler(request)
    }
}

extension HTTPRequest {
    /// Claude's hourly reset-grants check, which shares the usage endpoint's path.
    var isClaudeResetGrantsCheck: Bool { url.query?.contains("cedar_ember=1") == true }
    /// A regular Claude usage read, not the reset-grants check.
    var isClaudeUsagePoll: Bool { url.path.hasSuffix("/api/oauth/usage") && !isClaudeResetGrantsCheck }
}
