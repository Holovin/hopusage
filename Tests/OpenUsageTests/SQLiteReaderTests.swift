import Foundation
import SQLite3
import XCTest
@testable import OpenUsage

final class SQLiteReaderTests: XCTestCase {
    private func database(populate: String? = nil) throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("read test.db").path
        if let populate {
            var handle: OpaquePointer?
            defer { sqlite3_close(handle) }
            guard sqlite3_open(path, &handle) == SQLITE_OK, sqlite3_exec(handle, populate, nil, nil, nil) == SQLITE_OK
            else { throw SQLiteError.queryFailed("Could not create SQLite fixture.") }
        }
        return path
    }

    func testOpenCodeScanAggregatesLargeNativeQuery() async throws {
        let count = ProcessInfo.processInfo.environment["HOPUSAGE_BENCHMARKS"] == "1" ? 100_000 : 250
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let path = try database(populate: """
            CREATE TABLE message(id TEXT, time_created INTEGER, data TEXT);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < \(count))
            INSERT INTO message SELECT 'row-' || i, 1800000000000,
              '{"role":"assistant","providerID":"opencode-go","modelID":"tiny","cost":0.125,"tokens":{"total":30}}'
              FROM n;
            """)
        let scanner = OpenCodeUsageScanner(databasePaths: { [path] })
        let start = ContinuousClock.now
        let scan = try await scanner.scan(now: now)
        let duration = start.duration(to: .now)
        let day = try XCTUnwrap(scan?.logScan.series.daily.first)
        XCTAssertEqual(day.totalTokens, count * 30)
        XCTAssertEqual(day.costUSD, Double(count) * 0.125)
        print("Benchmark OpenCode SQLite rows=\(count) scan=\(duration)")
    }

    func testMissingDatabaseIsNeverCreatedByEitherReadMode() throws {
        let path = try database()
        XCTAssertNil(try SystemSQLite().queryValue(path: path, sql: "SELECT 1"))
        XCTAssertNil(try SystemSQLite().reduceRows(path: path, sql: "SELECT 1", into: 0) { _, _ in XCTFail() })
        XCTAssertThrowsError(try SQLiteReader.read(path: path) { _ in () })
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testNativeRowTypesAndFailedQueryDoesNotPublishPartialTotals() throws {
        let path = try database(populate: "CREATE TABLE t(v INTEGER);")
        let sqlite = SystemSQLite()
        let empty = try sqlite.reduceRows(path: path, sql: "SELECT v FROM t", into: 42) { _, _ in XCTFail() }
        XCTAssertEqual(empty, 42)
        let sql = "SELECT 7, 0.125, ' 12 ', NULL, 'oops', 'ü' || char(0) || 'end', 1e500"
        let count = try sqlite.reduceRows(path: path, sql: sql, into: 0) { count, row in
            count += 1
            XCTAssertEqual(row.columnCount, 7)
            XCTAssertEqual(row.number(0), 7)
            XCTAssertNil(row.string(0))
            XCTAssertEqual(row.number(1), 0.125)
            XCTAssertEqual(row.number(2), 12)
            XCTAssertNil(row.number(3))
            XCTAssertNil(row.string(3))
            XCTAssertNil(row.number(4))
            XCTAssertEqual(row.string(5), "ü\0end")
            XCTAssertNil(row.number(6))
        }
        XCTAssertEqual(count, 1)

        var saved = [42]
        var steps = 0
        let failingSQL = "SELECT 1 UNION ALL SELECT abs(-9223372036854775808)"
        do {
            saved = try sqlite.reduceRows(path: path, sql: failingSQL, into: saved) { state, row in
                steps += 1
                state.append(Int(row.number(0)!))
            } ?? saved
            XCTFail("SQLite must report integer overflow")
        } catch SQLiteError.queryFailed {}
        XCTAssertEqual(steps, 1)
        XCTAssertEqual(saved, [42])
    }

    func testCodexNativeProjectionDeduplicatesMigrationsAndKeepsUnkeyedMessages() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let path = try database(populate: """
            CREATE TABLE message(id TEXT, time_created INTEGER, data TEXT);
            CREATE TABLE session_message(id TEXT, time_created INTEGER, type TEXT, data TEXT);
            INSERT INTO message VALUES
              ('m1', 1800000000000, '{"role":"assistant","providerID":"openai","modelID":"tiny","finish":"stop","cost":0,"tokens":{"input":10}}'),
              (NULL, 1800000000000, '{"role":"assistant","providerID":"openai","modelID":"tiny","finish":"stop","cost":0,"tokens":{"output":4}}'),
              ('paid', 1800000000000, '{"role":"assistant","providerID":"openai","modelID":"tiny","finish":"stop","cost":1,"tokens":{"input":1000}}');
            INSERT INTO session_message VALUES
              ('m1', 1800000000000, 'assistant', '{"model":{"id":"tiny","providerID":"openai"},"finish":"stop","cost":0,"tokens":{"input":30}}'),
              (NULL, 1800000000000, 'compaction', '{"model":{"id":"tiny","providerID":"openai"},"status":"completed","cost":0,"tokens":{"reasoning":6}}');
            """)
        let auth = openCodeAuthStore(files: FakeFiles(["/oc/auth.json": #"{"openai":{"type":"oauth","access":"test"}}"#]))
        let scanner = OpenCodeCodexUsageScanner(authStore: auth, databasePaths: { [path] })
        let pricing = ModelPricing(
            supplement: PricingSupplement(),
            primary: PricingCatalog(entries: ["tiny": ModelRates(
                inputPerMillion: 2, outputPerMillion: 10, cacheWritePerMillion: 2, cacheReadPerMillion: 0.2
            )]),
            secondary: PricingCatalog(entries: [:])
        )
        let result = await scanner.scan(now: now, pricing: pricing)
        XCTAssertEqual(result?.series.daily.first?.totalTokens, 40)
        XCTAssertEqual(try XCTUnwrap(result?.series.daily.first?.costUSD), 0.00016, accuracy: 1e-10)
    }

    func testNativeReadRejectsMutationsAndDistinguishesNullAndEmptyRows() throws {
        let path = try database(populate: "CREATE TABLE t(v TEXT); INSERT INTO t VALUES (' first '), (NULL);")
        let reader = SystemSQLite()
        XCTAssertThrowsError(try reader.queryValue(path: path, sql: "DELETE FROM t"))
        XCTAssertEqual(try reader.queryValue(path: path, sql: "SELECT count(*) FROM t"), "2")
        XCTAssertEqual(try reader.queryValue(path: path, sql: "SELECT v FROM t WHERE rowid = 1"), "first")
        XCTAssertNil(try reader.queryValue(path: path, sql: "SELECT v FROM t WHERE rowid = 2"))
        XCTAssertNil(try reader.queryValue(path: path, sql: "SELECT v FROM t WHERE rowid = 3"))
        XCTAssertEqual(try reader.queryValue(path: path, sql: "SELECT 'ü' || char(0) || 'end'"), "ü\0end")
        XCTAssertThrowsError(try reader.queryValue(path: path, sql: "SELECT v FROM missing_table"))
    }

    func testCancellationStopsIterationBeforeReadingAnotherRow() async throws {
        let path = try database(populate: "CREATE TABLE t(v INTEGER); INSERT INTO t VALUES (1), (2);")
        let task = Task {
            try SQLiteReader.read(path: path) { reader in
                let rows = try reader.prepare("SELECT v FROM t")
                XCTAssertTrue(try rows.next())
                withUnsafeCurrentTask { $0?.cancel() }
                return try rows.next()
            }
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled statement returned another row")
        } catch is CancellationError {}
    }

    private struct FixtureAccess: SQLiteAccessing {
        let fixturePath: String

        func queryValue(path: String, sql: String) throws -> String? {
            try SystemSQLite().queryValue(path: fixturePath, sql: sql)
        }

        func execute(path: String, sql: String) throws {
            throw SQLiteError.queryFailed("Unexpected unconditional write.")
        }

        func executeCountingChanges(path: String, sql: String) throws -> Int {
            try SystemSQLite().executeCountingChanges(path: fixturePath, sql: sql)
        }
    }

    func testCursorReadsBlobAndTextTogetherAndOnlyRotatesTheExpectedLogin() throws {
        let path = try database(populate: """
            CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value BLOB);
            INSERT INTO ItemTable VALUES
                ('cursorAuth/accessToken', CAST(' access-ü ' AS BLOB)),
                ('cursorAuth/refreshToken', CAST('token''s value' AS BLOB)),
                ('cursorAuth/stripeMembershipType', ' TEAM ');
            """)
        let store = CursorAuthStore(sqlite: FixtureAccess(fixturePath: path), keychain: FakeKeychain("unused"))
        XCTAssertEqual(store.loadAuthState(), CursorAuthState(
            accessToken: "access-ü", refreshToken: "token's value", membershipType: "team", source: .sqlite
        ))
        XCTAssertFalse(try store.saveAccessToken("wrong", source: .sqlite, ifRefreshTokenIs: "another"))
        XCTAssertEqual(store.loadAuthState()?.accessToken, "access-ü")
        XCTAssertTrue(try store.saveAccessToken("rotated", source: .sqlite, ifRefreshTokenIs: "token's value"))
        XCTAssertEqual(store.loadAuthState()?.accessToken, "rotated")
    }
}
