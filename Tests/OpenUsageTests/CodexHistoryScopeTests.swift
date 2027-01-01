import Synchronization
import XCTest
@testable import OpenUsage

/// Codex account cards count the local history of the homes their account is signed in to.
@MainActor
final class CodexHistoryScopeTests: XCTestCase {
    private typealias Fixtures = CodexMultiAccountFixtures
    private let now = Date()
    private nonisolated let userHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("openusage-codex-owner-\(UUID().uuidString)", isDirectory: true)
    private let a = CodexAccountIdentity(accountID: "A", email: "a@test")!
    private let b = CodexAccountIdentity(accountID: "B", email: "b@test")!

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: userHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: userHome)
    }

    private func write(_ relativePath: String, _ contents: String) throws {
        let url = userHome.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func rollout(input: Int, output: Int) -> String {
        CodexLogFixture.tokenCount(timestamp: OpenUsageISO8601.string(from: now),
                                   last: CodexLogFixture.usage(input: input, output: output), model: "gpt-5.2")
    }

    private func assemble(
        defaults: UserDefaults, environment: [String: String] = [:]
    ) async -> ProviderAccountAssembly {
        let home = userHome
        let observer = DefaultAccountObserver(
            environment: FakeEnvironment(environment), files: LocalTextFileAccessor(),
            keychain: FakeKeychain(), homeDirectory: { home }
        )
        return await ProviderAccountAssembly.make(
            observer: observer, accountsStore: ProviderAccountsStore(defaults: defaults), families: ["codex"]
        )
    }

    private func tokens(for card: CodexAccountCard, in assembly: ProviderAccountAssembly,
                        scanner: IncrementalJSONLScanner<CodexLogUsageScanner.Event>) async -> Int {
        let authStore = CodexAuthStore(environment: FakeEnvironment([:]), files: LocalTextFileAccessor(),
                                       keychain: FakeKeychain(), expectedIdentity: card.identity)
        let claims = assembly.codex.historyHomes.claims(for: card.identity, authStore: authStore)
        let scan = await CodexLogUsageScanner(incrementalScanner: scanner)
            .scan(homes: claims.logHomes, now: now, pricing: TestPricing.bundled)
        return scan?.series.daily.reduce(0) { $0 + $1.totalTokens } ?? 0
    }

    func testLoneCardKeepsItsHistoryWhenTheRegistryRemembersAnotherAccount() async throws {
        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "A", email: "a@test"))
        try write(".codex/sessions/a.jsonl", rollout(input: 100, output: 50))
        let defaults = makeScratchDefaults()
        _ = ProviderAccountsStore(defaults: defaults).reconcile(with: [
            .init(family: "codex", identityKey: "b|b@test", label: "b@test",
                  sources: [.init(kind: .codexHome, anchor: "/gone", holdsDefaultSource: false)])
        ])

        let assembly = await assemble(defaults: defaults)

        let card = try XCTUnwrap(assembly.codexCards.first)
        XCTAssertEqual(assembly.codexCards.count, 1)
        let total = await tokens(for: card, in: assembly, scanner: IncrementalJSONLScanner())
        XCTAssertEqual(total, 150)
    }

    func testEachCardCountsOnlyTheHomeItIsSignedInToAndASwitchMovesIt() async throws {
        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "A", email: "a@test"))
        try write(".codex/sessions/a.jsonl", rollout(input: 100, output: 50))
        try write(".codex-work/auth.json", Fixtures.codexAuth(accountID: "B", email: "b@test"))
        try write(".codex-work/sessions/b.jsonl", rollout(input: 20, output: 10))
        let assembly = await assemble(defaults: makeScratchDefaults())
        let cardA = try XCTUnwrap(assembly.codexCards.first { $0.identity == a })
        let cardB = try XCTUnwrap(assembly.codexCards.first { $0.identity == b })
        let scanner = IncrementalJSONLScanner<CodexLogUsageScanner.Event>()

        var totals = [await tokens(for: cardA, in: assembly, scanner: scanner),
                      await tokens(for: cardB, in: assembly, scanner: scanner)]
        XCTAssertEqual(totals, [150, 30])

        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "B", email: "b@test"))
        totals = [await tokens(for: cardA, in: assembly, scanner: scanner),
                  await tokens(for: cardB, in: assembly, scanner: scanner)]
        XCTAssertEqual(totals, [0, 180])
    }

    func testSharedXswapHistoryCountsOnceWithTheMainHomesLogin() async throws {
        let main = userHome.appendingPathComponent(".codex").path
        let saved = userHome.appendingPathComponent("xswap/b").path
        try write("xswap-data/accounts.json", #"{"schemaVersion":1,"mainHome":"\#(main)","accounts":[{"number":1,"home":"\#(main)","identity":{"accountId":"A","email":"a@test"}},{"number":2,"home":"\#(saved)","shareHistory":true,"identity":{"accountId":"B","email":"b@test"}}]}"#)
        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "A", email: "a@test"))
        try write(".codex/sessions/shared.jsonl", rollout(input: 100, output: 50))
        try write("xswap/b/auth.json", Fixtures.codexAuth(accountID: "B", email: "b@test"))
        try FileManager.default.createSymbolicLink(atPath: saved + "/sessions", withDestinationPath: main + "/sessions")
        let assembly = await assemble(
            defaults: makeScratchDefaults(),
            environment: ["XSWAP_HOME": userHome.appendingPathComponent("xswap-data").path]
        )
        let cardA = try XCTUnwrap(assembly.codexCards.first { $0.identity == a })
        let cardB = try XCTUnwrap(assembly.codexCards.first { $0.identity == b })
        let scanner = IncrementalJSONLScanner<CodexLogUsageScanner.Event>()

        let totals = [await tokens(for: cardA, in: assembly, scanner: scanner),
                      await tokens(for: cardB, in: assembly, scanner: scanner)]
        XCTAssertEqual(totals, [150, 0])
    }

    func testRegisteredXswapHomeWithoutAuthStillBelongsToItsAccount() throws {
        let saved = userHome.appendingPathComponent("xswap/b").path
        try write("xswap/b/sessions/b.jsonl", rollout(input: 20, output: 10))
        let homes = CodexHistoryHomes(homes: [saved], defaultHome: "/nonexistent", registeredOwners: [saved: b])

        XCTAssertEqual(homes.ownedHomes(by: b, files: LocalTextFileAccessor()), [saved])
    }

    func testGroupReadsEachLoginOnceEvenWhenTheFirstCardDoesNotOwnTheKeychain() async {
        final class CountedFiles: TextFileAccessing, Sendable {
            let reads = Mutex(0)
            func exists(_ path: String) -> Bool { false }
            func readTextIfPresent(_ path: String) throws -> String? {
                reads.withLock { $0 += 1 }
                return nil
            }
            func readText(_ path: String) throws -> String { throw CocoaError(.fileNoSuchFile) }
            func writeText(_ path: String, _ text: String) throws { XCTFail() }
            func remove(_ path: String) throws { XCTFail() }
        }
        let files = CountedFiles()
        let keychain = FakeKeychain(Fixtures.codexAuth(accountID: "B", email: "b@test"))
        let homes = CodexHistoryHomes(homes: ["/main", "/other"], defaultHome: "/main", registeredOwners: ["/other": a])
        let first = CodexAuthStore(files: files, keychain: keychain, expectedIdentity: a)
        let second = CodexAuthStore(files: files, keychain: keychain, expectedIdentity: b)
        await ProviderRefreshContext.$batch.withValue(ProviderRefreshBatch()) {
            let aClaims = await homes.currentClaims(for: a, authStore: first)
            let bClaims = await homes.currentClaims(for: b, authStore: second)
            XCTAssertEqual(aClaims.logHomes.read.map(\.path), ["/other"])
            XCTAssertEqual(bClaims.logHomes.read.map(\.path), ["/main"])
            XCTAssertTrue(bClaims.ownsDefaultLogin)
            XCTAssertEqual(files.reads.withLock { $0 }, 2)
            _ = homes.recheck(aClaims, for: a, authStore: first)
            _ = homes.recheck(bClaims, for: b, authStore: second)
            XCTAssertEqual(files.reads.withLock { $0 }, 4, "Only the owner rechecks a home")
        }
        XCTAssertNil(first.loadKeychainAuth(account: "test"), "A cannot use B's credentials")
        keychain.value = Fixtures.codexAuth(accountID: "A", email: "a@test")
        let next = await ProviderRefreshContext.$batch.withValue(ProviderRefreshBatch()) {
            await homes.currentClaims(for: a, authStore: first)
        }
        XCTAssertTrue(next.ownsDefaultLogin)
        XCTAssertEqual(files.reads.withLock { $0 }, 6)
    }

    func testKeychainLoginOwnsTheDefaultHomeAndItsOpenCodeHistory() {
        let homes = CodexHistoryHomes(homes: ["/Users/dev/.codex", "/Users/dev/.codex-old"],
                                      defaultHome: "/Users/dev/.codex", registeredOwners: [:])
        let authStore = CodexAuthStore(environment: FakeEnvironment([:]), files: FakeFiles([:]),
                                       keychain: FakeKeychain(Fixtures.codexAuth(accountID: "A", email: "a@test")),
                                       expectedIdentity: a)

        let claims = homes.claims(for: a, authStore: authStore)

        XCTAssertEqual(claims.logHomes.read.map(\.path), ["/Users/dev/.codex"])
        XCTAssertTrue(claims.ownsDefaultLogin)
    }

    func testAKeychainLoginNeverClaimsAnotherDefaultFolderOrOpenCode() {
        let homes = CodexHistoryHomes(homes: ["/Users/dev/.codex", "/Users/dev/.config/codex"],
                                      defaultHome: "/Users/dev/.codex", registeredOwners: [:])
        let files = FakeFiles(["/Users/dev/.codex/auth.json": Fixtures.codexAuth(accountID: "A", email: "a@test")])
        let keychain = FakeKeychain(Fixtures.codexAuth(accountID: "B", email: "b@test"))
        func claims(_ identity: CodexAccountIdentity) -> CodexHistoryClaims {
            homes.claims(for: identity, authStore: CodexAuthStore(
                environment: FakeEnvironment([:]), files: files, keychain: keychain, expectedIdentity: identity
            ))
        }

        XCTAssertEqual(claims(a).logHomes.read.map(\.path), ["/Users/dev/.codex"])
        XCTAssertTrue(claims(a).ownsDefaultLogin)
        XCTAssertEqual(claims(b).logHomes.read, [])
        XCTAssertFalse(claims(b).ownsDefaultLogin, "OpenCode history must land on exactly one card")
    }

    func testANamelessLoginInARegisteredHomeCountsForTheRegisteredAccount() {
        let homes = CodexHistoryHomes(homes: ["/xswap/b"], defaultHome: "/Users/dev/.codex",
                                      registeredOwners: ["/xswap/b": b])
        let files = FakeFiles(["/xswap/b/auth.json": Self.namelessAuth])

        XCTAssertEqual(homes.ownedHomes(by: b, files: files), ["/xswap/b"])
    }

    func testANamelessLoginInTheDefaultHomeCountsForTheKeychainLogin() {
        let homes = CodexHistoryHomes(homes: ["/Users/dev/.codex"], defaultHome: "/Users/dev/.codex",
                                      registeredOwners: [:])
        let authStore = CodexAuthStore(environment: FakeEnvironment([:]),
                                       files: FakeFiles(["/Users/dev/.codex/auth.json": Self.namelessAuth]),
                                       keychain: FakeKeychain(Fixtures.codexAuth(accountID: "A", email: "a@test")),
                                       expectedIdentity: a)

        let claims = homes.claims(for: a, authStore: authStore)

        XCTAssertEqual(claims.logHomes.read.map(\.path), ["/Users/dev/.codex"])
        XCTAssertTrue(claims.ownsDefaultLogin)
    }

    func testAnAliasOfAnOwnedHomeNeverHidesItsHistory() async throws {
        let main = userHome.appendingPathComponent(".codex").path
        let alias = userHome.appendingPathComponent(".config/codex").path
        try write(".codex/sessions/a.jsonl", rollout(input: 100, output: 50))
        try FileManager.default.createDirectory(atPath: userHome.appendingPathComponent(".config").path,
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: main)
        let homes = CodexHistoryHomes(homes: [alias, main], defaultHome: main, registeredOwners: [:])
        let authStore = CodexAuthStore(environment: FakeEnvironment([:]), files: LocalTextFileAccessor(),
                                       keychain: FakeKeychain(Fixtures.codexAuth(accountID: "A", email: "a@test")),
                                       expectedIdentity: a)

        let scan = await CodexLogUsageScanner(incrementalScanner: IncrementalJSONLScanner())
            .scan(homes: homes.claims(for: a, authStore: authStore).logHomes, now: now, pricing: TestPricing.bundled)

        XCTAssertEqual(scan?.series.daily.reduce(0) { $0 + $1.totalTokens }, 150)
    }

    func testACardThatLostItsHomeReportsNoUsageInsteadOfPending() async throws {
        let main = userHome.appendingPathComponent(".codex").path
        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "B", email: "b@test"))
        try write(".codex/sessions/a.jsonl", rollout(input: 100, output: 50))
        let homes = CodexHistoryHomes(homes: [main], defaultHome: main, registeredOwners: [:])
        let provider = CodexProvider.isolated(
            authStore: CodexAuthStore(environment: FakeEnvironment([:]), files: LocalTextFileAccessor(),
                                      keychain: FakeKeychain(), expectedIdentity: a),
            logUsageScanner: CodexLogUsageScanner(incrementalScanner: IncrementalJSONLScanner()),
            historyScope: .account(a, homes, claimsPiUsage: false)
        )

        let snapshot = await provider.snapshot(mapped: CodexMappedUsage(plan: nil, lines: []))

        XCTAssertEqual(snapshot.usageHistory, ProviderUsageHistory(series: DailyUsageSeries(daily: [])),
                       "nil would make the store restore spend that now belongs to B")
    }

    func testAnotherHomeSwitchingDuringTheScanCannotContributeToTheOldCard() async throws {
        let main = userHome.appendingPathComponent(".codex").path
        let extra = userHome.appendingPathComponent(".codex-work").path
        let login = Fixtures.codexAuth(accountID: "A", email: "a@test")
        try write(".codex/auth.json", login)
        try write(".codex-work/auth.json", login)
        try write(".codex-work/sessions/rollout-work.jsonl", rollout(input: 100, output: 50))
        let homes = CodexHistoryHomes(homes: [main, extra], defaultHome: main, registeredOwners: [:])
        let store = CodexAuthStore(environment: FakeEnvironment([:]), files: LocalTextFileAccessor(),
                                   keychain: FakeKeychain(), expectedIdentity: a)
        let before = homes.claims(for: a, authStore: store)
        let replacement = Fixtures.codexAuth(accountID: "B", email: "b@test")
        let provider = CodexProvider.isolated(
            authStore: store, logUsageScanner: CodexLogUsageScanner(incrementalScanner: IncrementalJSONLScanner()),
            historyScope: .account(a, homes, claimsPiUsage: false),
            pricing: {
                do { try replacement.write(toFile: extra + "/auth.json", atomically: true, encoding: .utf8) }
                catch { XCTFail("Could not switch test login: \(error)") }
                return TestPricing.bundled
            }
        )
        let snapshot = await provider.snapshot(mapped: CodexMappedUsage(plan: nil, lines: []))
        XCTAssertNil(snapshot.usageHistory)
        let old = CodexHistoryKey(login: CodexHistoryKey.fingerprint(a.key), fallbackModel: nil,
                                  claimsPiUsage: false, claims: before)
        XCTAssertEqual(snapshot.historyContext?.canReuse(old.context), false)
    }

    func testSecondaryHomeSwitchDuringBillingRejectsBothFreshAndCarriedHistory() async throws {
        let main = userHome.appendingPathComponent(".codex").path
        let extra = userHome.appendingPathComponent(".codex-work").path
        let login = Fixtures.codexAuth(accountID: "A", email: "a@test")
        try write(".codex/auth.json", login)
        try write(".codex-work/sessions/rollout-work.jsonl", rollout(input: 100, output: 50))
        let homes = CodexHistoryHomes(homes: [main, extra], defaultHome: main, registeredOwners: [:])
        let store = CodexAuthStore(environment: FakeEnvironment([:]), files: LocalTextFileAccessor(),
                                   keychain: FakeKeychain(), expectedIdentity: a)
        let replacement = Fixtures.codexAuth(accountID: "B", email: "b@test")
        for wait in [Duration.seconds(5), .zero] {
            try write(".codex-work/auth.json", login)
            let before = homes.claims(for: a, authStore: store)
            let http = RoutingHTTPClient { _ in
                try replacement.write(toFile: extra + "/auth.json", atomically: true, encoding: .utf8)
                return HTTPResponse(statusCode: 503, headers: [:], body: Data())
            }
            let keyPath = OpenAIAPIAuthStore.configPath(cardID: "codex")
            let billing = OpenAIAPIUsage(
                cardID: "codex", authStore: OpenAIAPIAuthStore(
                    cardID: "codex", files: FakeFiles([keyPath: #"{"apiKey":"sk-admin-test"}"#]),
                    environment: FakeEnvironment()
                ),
                usageClient: OpenAIAPIUsageClient(http: http), defaults: makeScratchDefaults()
            )
            let provider = CodexProvider(
                localHistoryWait: wait, authStore: store,
                logUsageScanner: CodexLogUsageScanner(incrementalScanner: IncrementalJSONLScanner()),
                piUsageScanner: .emptyFixture(),
                openCodeUsageScanner: OpenCodeCodexUsageScanner(databasePaths: { [] }),
                historyScope: .account(a, homes, claimsPiUsage: false),
                pricing: { TestPricing.bundled }, fallbackModel: { nil }, apiUsage: billing
            )
            let snapshot = await provider.snapshot(mapped: CodexMappedUsage(plan: nil, lines: []))
            XCTAssertFalse(http.requests.isEmpty)
            XCTAssertEqual(homes.claims(for: b, authStore: store).logHomes.read.map(\.path), [extra])
            XCTAssertNil(snapshot.usageHistory, "A cannot publish B's 150 tokens")
            let old = CodexHistoryKey(login: CodexHistoryKey.fingerprint(a.key), fallbackModel: nil,
                                      claimsPiUsage: false, claims: before)
            XCTAssertEqual(snapshot.historyContext?.canReuse(old.context), false, "Cannot carry B's history")
        }
    }

    func testRetainedHistoryDoesNotFollowAHomeThatChangedOwner() async throws {
        let main = userHome.appendingPathComponent(".codex").path
        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "A", email: "a@test"))
        try write(".codex/sessions/a.jsonl", rollout(input: 100, output: 50))
        let homes = CodexHistoryHomes(homes: [main], defaultHome: main, registeredOwners: [:])
        let started = expectation(description: "owned homes resolved for A")
        started.assertForOverFulfill = false
        let provider = CodexProvider.isolated(
            localHistoryWait: .zero,
            authStore: CodexAuthStore(environment: FakeEnvironment([:]), files: LocalTextFileAccessor(),
                                      keychain: FakeKeychain(), expectedIdentity: a),
            logUsageScanner: CodexLogUsageScanner(incrementalScanner: IncrementalJSONLScanner()),
            historyScope: .account(a, homes, claimsPiUsage: false),
            pricing: { started.fulfill(); return TestPricing.bundled }
        )
        let quota = CodexMappedUsage(plan: nil, lines: [])
        let first = await provider.snapshot(mapped: quota)
        XCTAssertNotNil(first.warning)
        await fulfillment(of: [started], timeout: 3)
        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "B", email: "b@test"))
        for _ in 0..<200 {
            let next = await provider.snapshot(mapped: quota)
            if let history = next.usageHistory {
                XCTAssertTrue(history.series.daily.isEmpty, "A no longer owns the home")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("No completed scan")
    }

    func testACardWhoseOwnSourcesComeBackEmptyKeepsTheLastGoodHistory() async throws {
        let main = userHome.appendingPathComponent(".codex").path
        try write(".codex/auth.json", Fixtures.codexAuth(accountID: "A", email: "a@test"))
        let homes = CodexHistoryHomes(homes: [main], defaultHome: main, registeredOwners: [:])
        let provider = CodexProvider.isolated(
            authStore: CodexAuthStore(environment: FakeEnvironment([:]), files: LocalTextFileAccessor(),
                                      keychain: FakeKeychain(), expectedIdentity: a),
            logUsageScanner: CodexLogUsageScanner(incrementalScanner: IncrementalJSONLScanner()),
            historyScope: .account(a, homes, claimsPiUsage: false)
        )

        let snapshot = await provider.snapshot(mapped: CodexMappedUsage(plan: nil, lines: []))

        XCTAssertNil(snapshot.usageHistory, "a source that failed to read must not wipe spend to zero")
    }

    func testAnUnreadableLoginKeepsTheLastGoodHistory() {
        let homes = CodexHistoryHomes(homes: ["/Users/dev/.codex"], defaultHome: "/Users/dev/.codex",
                                      registeredOwners: [:])
        let authStore = CodexAuthStore(environment: FakeEnvironment([:]), files: UnreadableFiles(present: ["/Users/dev/.codex/auth.json"]),
                                       keychain: FakeKeychain(), expectedIdentity: a)

        XCTAssertFalse(homes.claims(for: a, authStore: authStore).ownsNoHome)
    }

    func testStoredContextAllowsTemporaryReadFailuresButRejectsTransfersAndPriceChanges() throws {
        let path = "/Users/dev/.codex"
        let homes = CodexHistoryHomes(homes: [path], defaultHome: path, registeredOwners: [:])
        func context(_ files: any TextFileAccessing, fallback: String? = "A") -> UsageHistoryContext {
            let store = CodexAuthStore(environment: FakeEnvironment([:]), files: files,
                                       keychain: FakeKeychain(), expectedIdentity: a)
            return CodexHistoryKey(login: CodexHistoryKey.fingerprint(a.key), fallbackModel: fallback,
                                   claimsPiUsage: false, claims: homes.claims(for: a, authStore: store)).context
        }
        let signedIn = FakeFiles([path + "/auth.json": Fixtures.codexAuth(accountID: "A", email: "a@test")])
        let old = context(signedIn)
        let timedOut = CodexHistoryKey(login: CodexHistoryKey.fingerprint(a.key), fallbackModel: "A",
                                       claimsPiUsage: false, claims: homes.unresolvedClaims).context
        XCTAssertTrue(timedOut.canReuse(old))
        XCTAssertFalse(timedOut.canReuse(context(signedIn, fallback: "B")))
        // The same timeout also leaves the fallback rates unresolved. That is not a price change.
        var priced = old
        priced.fallbackPricing = .available(ModelRates(
            inputPerMillion: 1, outputPerMillion: 2, cacheWritePerMillion: 1, cacheReadPerMillion: 0.1
        ))
        XCTAssertTrue(timedOut.canReuse(priced))
        var withdrawn = old
        withdrawn.fallbackPricing = .unavailable
        XCTAssertFalse(withdrawn.canReuse(priced))
        XCTAssertFalse(priced.canReuse(withdrawn))
        let otherLogin = CodexHistoryKey(login: CodexHistoryKey.fingerprint(b.key), fallbackModel: "A",
                                         claimsPiUsage: false, claims: homes.unresolvedClaims).context
        XCTAssertFalse(otherLogin.canReuse(old))
        XCTAssertTrue(context(UnreadableFiles(present: [path + "/auth.json"])).canReuse(old))
        XCTAssertFalse(context(signedIn, fallback: nil).canReuse(old))
        XCTAssertFalse(context(signedIn, fallback: "B").canReuse(old))
        signedIn.files[path + "/auth.json"] = Fixtures.codexAuth(accountID: "B", email: "b@test")
        XCTAssertFalse(context(signedIn).canReuse(old))
        let encoded = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
        XCTAssertFalse(encoded.contains("/Users/dev"))
        XCTAssertFalse(encoded.contains("a@test"))
    }

    private static let namelessAuth = #"{"tokens":{"access_token":"opaque"}}"#
}
