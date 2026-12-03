import XCTest
@testable import OpenUsage

final class LocalUsageRouterTargetTests: XCTestCase {
    private let state = LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: ["claude"], snapshots: [:])

    func testMalformedRequestTargetsGetABadRequestInsteadOfTrapping() {
        for target in ["?", "?x=1", "", "v1/usage", "*", "http://127.0.0.1:6736/v1/usage"] {
            let response = LocalUsageAPI.respond(method: "GET", path: target, state: state)
            XCTAssertEqual(response.status, 400, "target \(target.debugDescription)")
            XCTAssertEqual(response.body, Data(#"{"error":"bad_request"}"#.utf8))
        }
    }

    func testValidTargetsStillRoute() {
        XCTAssertEqual(LocalUsageAPI.respond(method: "GET", path: "/v1/usage?x=1", state: state).status, 200)
        XCTAssertEqual(LocalUsageAPI.respond(method: "GET", path: "/v1/usage/claude", state: state).status, 200)
        XCTAssertEqual(LocalUsageAPI.respond(method: "GET", path: "/nope", state: state).status, 404)
        XCTAssertEqual(LocalUsageAPI.respond(method: "OPTIONS", path: "*", state: state).status, 204)
    }
}

final class LocalUsageConnectionSlotsTests: XCTestCase {
    func testASlotIsReleasedOnceWhenCompletionAndTimeoutRace() {
        var slots = LocalUsageConnectionSlots(capacity: 2)
        let first = try! XCTUnwrap(slots.acquire())
        let second = try! XCTUnwrap(slots.acquire())
        XCTAssertNil(slots.acquire(), "a full server answers 503")

        XCTAssertTrue(slots.release(first), "the response path releases")
        XCTAssertFalse(slots.release(first), "the head timeout finding it gone does not release again")
        XCTAssertEqual(slots.inUse, 1)
        XCTAssertTrue(slots.isHeld(second))

        let third = try! XCTUnwrap(slots.acquire())
        XCTAssertNotEqual(third, first, "a reused slot count never revives an old token")
        XCTAssertFalse(slots.isHeld(first))
    }
}
