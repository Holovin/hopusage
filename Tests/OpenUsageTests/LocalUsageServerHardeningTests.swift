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

/// Re-review of item 8: a connection keeps its slot until its response has actually gone out (or the
/// send failed or was cancelled), so 16 slow readers can't stack up unlimited pending responses.
@MainActor
final class LocalUsageServerSendSlotTests: XCTestCase {
    final class SlowConnection: LocalUsageConnection, @unchecked Sendable {
        private let lock = NSLock()
        private let request: String
        private var pendingSend: (@Sendable () -> Void)?
        private(set) var sendCount = 0
        private(set) var cancelCount = 0
        private(set) var sent = Data()

        init(request: String = "GET /v1/usage HTTP/1.1\r\nHost: x\r\n\r\n") {
            self.request = request
        }

        func start(queue: DispatchQueue) {}
        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Bool) -> Void) {
            guard !request.isEmpty else { return }
            completion(Data(request.utf8), false, false)
        }
        func send(_ data: Data, completion: @escaping @Sendable () -> Void) {
            lock.withLock { sendCount += 1; sent = data; pendingSend = completion }
        }
        func cancel() { lock.withLock { cancelCount += 1 } }
        var isSending: Bool { lock.withLock { pendingSend != nil } }
        /// Lets the delayed send finish, as `.contentProcessed` would.
        func completeSend() {
            let completion = lock.withLock { () -> (@Sendable () -> Void)? in
                defer { pendingSend = nil }
                return pendingSend
            }
            completion?()
        }
    }

    private func settle(until condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func testNoRequestHeadReleasesTheSlotWithoutSending() {
        let clock = ManualDelayScheduler()
        let server = LocalUsageServer(scheduler: clock.scheduler) {
            LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:])
        }
        let connection = SlowConnection(request: "")
        server.accept(connection)
        XCTAssertEqual(server.slots.inUse, 1)
        clock.advance(by: .seconds(LocalUsageServer.headTimeout))
        XCTAssertEqual(server.slots.inUse, 0)
        XCTAssertEqual(connection.cancelCount, 1)
        XCTAssertEqual(connection.sendCount, 0)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    func testTheSlotIsHeldUntilTheSendCompletesAndReleasedOnce() async {
        let clock = ManualDelayScheduler()
        let server = LocalUsageServer(scheduler: clock.scheduler) { LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:]) }
        let connection = SlowConnection()

        server.accept(connection)
        await settle { connection.isSending }
        XCTAssertTrue(connection.isSending, "precondition: the response is being sent")
        XCTAssertEqual(server.slots.inUse, 1, "a response still being sent keeps its slot")

        connection.completeSend()
        await settle { server.slots.inUse == 0 }
        XCTAssertEqual(server.slots.inUse, 0, "the slot is released once the send finished")
        XCTAssertEqual(connection.cancelCount, 1)

        XCTAssertEqual(clock.pendingCount, 0)
        clock.advance(by: .seconds(LocalUsageServer.headTimeout))
        XCTAssertEqual(server.slots.inUse, 0)
        XCTAssertEqual(connection.sendCount, 1)
    }

    func testAMalformedTargetIsAnsweredWithABadRequestStatusLine() async {
        let server = LocalUsageServer { LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:]) }
        let connection = SlowConnection(request: "GET * HTTP/1.1\r\nHost: x\r\n\r\n")

        server.accept(connection)
        await settle { connection.isSending }
        let head = String(decoding: connection.sent, as: UTF8.self)
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), head)

        connection.completeSend()
        await settle { server.slots.inUse == 0 }
        XCTAssertEqual(server.slots.inUse, 0)
    }

    func testAFullServerStaysBusyWhileResponsesAreStillBeingSent() async {
        let server = LocalUsageServer { LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:]) }
        let slow = (0..<16).map { _ in SlowConnection() }
        for connection in slow { server.accept(connection) }
        await settle { slow.allSatisfy(\.isSending) }

        let extra = SlowConnection()
        server.accept(extra)
        XCTAssertEqual(server.slots.inUse, 16)
        XCTAssertEqual(extra.sendCount, 1, "the 17th connection gets the busy answer")

        for connection in slow { connection.completeSend() }
        await settle { server.slots.inUse == 0 }
        XCTAssertEqual(server.slots.inUse, 0)
    }

    func testAClientThatNeverReadsLosesItsSlotAfterTheSendTimeout() async throws {
        let clock = ManualDelayScheduler()
        let server = LocalUsageServer(scheduler: clock.scheduler) { LocalUsageAPI.State(enabledOrderedIDs: [], knownIDs: [], snapshots: [:]) }
        let connection = SlowConnection()
        server.accept(connection)
        await settle { connection.isSending }

        XCTAssertTrue(connection.isSending)
        XCTAssertEqual(clock.pendingCount, 1, "the head watchdog has been cancelled")
        clock.advance(by: .seconds(LocalUsageServer.sendTimeout))

        XCTAssertEqual(server.slots.inUse, 0)
        XCTAssertEqual(connection.cancelCount, 1)
        // NWConnection completes a cancelled send; that late completion releases nothing more.
        connection.completeSend()
        await Task.yield()
        XCTAssertEqual(clock.pendingCount, 0)
        XCTAssertEqual(server.slots.inUse, 0)
    }
}
