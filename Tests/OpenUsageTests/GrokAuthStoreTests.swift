import XCTest
@testable import OpenUsage

final class GrokAuthStoreTests: XCTestCase {
    func testReadsTokenExpiryFromJWT() {
        let store = GrokAuthStore(now: { OpenUsageISO8601.date(from: "2026-02-02T00:00:00.000Z")! })
        let token = makeJWT(exp: 1_770_000_000)

        let expiry = store.tokenExpiresAt(token)

        XCTAssertEqual(expiry?.timeIntervalSince1970, 1_770_000_000)
    }

    func testLoadsAuthCandidatesFromGrokAuthFile() throws {
        let files = FakeFiles([
            GrokAuthStore.authPath: #"{"https://auth.x.ai::client":{"key":"token","refresh_token":"refresh"}}"#
        ])
        let store = GrokAuthStore(files: files)

        let candidates = try store.loadAuthCandidates()

        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.token, "token")
        XCTAssertEqual(candidates.first?.entryKey, "https://auth.x.ai::client")
    }

    func testSaveRefusesToOverwriteACorruptAuthFile() throws {
        // A present-but-corrupt auth.json must NOT be silently rebuilt from in-memory state (which
        // would drop other accounts' entries). save() must throw and leave the file untouched.
        let validJSON = #"{"https://auth.x.ai::client":{"key":"token","refresh_token":"refresh","expires_at":"2026-07-01T00:00:00.000Z"}}"#
        let files = FakeFiles([GrokAuthStore.authPath: validJSON])
        let store = GrokAuthStore(files: files, now: { OpenUsageISO8601.date(from: "2026-02-02T00:00:00.000Z")! })
        var state = try XCTUnwrap(store.loadAuthCandidates().first)
        let original = state.entry
        state.entry.key = "rotated-token"

        // Corrupt the file on disk, then attempt to persist the rotation.
        let corrupt = "{ not valid json"
        files.files[GrokAuthStore.authPath] = corrupt

        XCTAssertThrowsError(try store.save(state, replacing: original))
        XCTAssertEqual(files.files[GrokAuthStore.authPath], corrupt, "corrupt file must be left untouched, not clobbered")
    }

    func testSaveKeepsBothLoginsWhenAnotherEntryChangesWhileTheFileIsRewritten() throws {
        func authFile(otherToken: String) -> String {
            #"{"https://auth.x.ai::a":{"key":"a","refresh_token":"a-refresh"},"https://auth.x.ai::b":{"key":"\#(otherToken)"}}"#
        }
        let rotatedElsewhere = authFile(otherToken: "b-rotated")
        let files = FilesChangedAfterRead(authFile(otherToken: "b"))
        let store = GrokAuthStore(files: files)
        var state = try XCTUnwrap(store.loadAuthCandidates().first { $0.token == "a" })
        let original = state.entry
        state.entry.key = "a-rotated"

        files.textAfterNextRead = rotatedElsewhere

        XCTAssertTrue(try store.save(state, replacing: original))
        XCTAssertEqual(
            Set(try store.loadAuthCandidates().map(\.token)), ["a-rotated", "b-rotated"],
            "neither login's newer token may be lost"
        )
    }

    /// Throwing, not `false`: the caller then finishes its refresh with the rotated token instead of
    /// reloading the login whose refresh token is already spent.
    func testSaveGivesUpWithAnErrorWhenTheFileNeverStopsChanging() throws {
        let files = FilesChangedAfterRead(#"{"https://auth.x.ai::a":{"key":"a","refresh_token":"a-refresh"}}"#)
        let store = GrokAuthStore(files: files)
        var state = try XCTUnwrap(store.loadAuthCandidates().first)
        let original = state.entry
        state.entry.key = "a-rotated"

        files.changesLeft = 50

        XCTAssertThrowsError(try store.save(state, replacing: original)) {
            XCTAssertNotEqual($0 as? GrokAuthError, .credentialsChanged)
        }
        XCTAssertGreaterThan(files.changesLeft, 30, "the number of attempts must be bounded")
        XCTAssertFalse(files.text.contains("a-rotated"))
    }
}

/// One auth file that another writer replaces right after it is read.
private final class FilesChangedAfterRead: TextFileAccessing, @unchecked Sendable {
    private(set) var text: String
    var textAfterNextRead: String?
    /// How many more reads are each followed by a harmless change to the file.
    var changesLeft = 0

    init(_ text: String) { self.text = text }

    func exists(_ path: String) -> Bool { true }

    func readText(_ path: String) throws -> String {
        defer {
            if let next = textAfterNextRead { text = next }
            textAfterNextRead = nil
            if changesLeft > 0 {
                text += "\n"
                changesLeft -= 1
            }
        }
        return text
    }

    func writeText(_ path: String, _ text: String) throws { self.text = text }
    func remove(_ path: String) throws {}
}

private func makeJWT(exp: Int) -> String {
    let header = base64URL(Data(#"{"alg":"none"}"#.utf8))
    let payload = base64URL(Data(#"{"exp":\#(exp)}"#.utf8))
    return "\(header).\(payload).signature"
}

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
