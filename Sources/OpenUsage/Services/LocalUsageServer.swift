import Foundation
import Network

/// The parts of a connection the server uses. `NWConnection` in the app; a fake in tests, so the
/// slot accounting can be checked against a send that completes late.
protocol LocalUsageConnection: AnyObject, Sendable {
    func start(queue: DispatchQueue)
    /// `failed` is true when the read ended with an error.
    func receive(maximumLength: Int, completion: @escaping @Sendable (_ data: Data?, _ isComplete: Bool, _ failed: Bool) -> Void)
    /// `completion` runs once the data is handed to the network, or the send failed or was cancelled.
    func send(_ data: Data, completion: @escaping @Sendable () -> Void)
    func cancel()
}

extension NWConnection: LocalUsageConnection {
    func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, Bool) -> Void) {
        receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, isComplete, error in
            completion(data, isComplete, error != nil)
        }
    }

    func send(_ data: Data, completion: @escaping @Sendable () -> Void) {
        send(content: data, completion: .contentProcessed { _ in completion() })
    }
}

/// Loopback-only HTTP/1.1 listener for the read-only usage API on `127.0.0.1:6736`. Starts with
/// the app; when the port is already taken the feature is silently disabled for the session
/// (matching the original app). At most 16 requests are served concurrently — beyond that a
/// connection gets `503 {"error":"server_busy"}` immediately.
@MainActor
final class LocalUsageServer {
    static let port: UInt16 = 6736
    private static let maxConcurrentConnections = 16
    private static let headLimit = 8192
    /// A client that never finishes its request head (slowloris, a stuck script) would otherwise hold
    /// one of the 16 slots forever. Loopback clients send their head in one packet.
    static let headTimeout: TimeInterval = 5

    private let state: @MainActor () -> LocalUsageAPI.State
    private let scheduler: DelayScheduler
    private var watchdogs: [LocalUsageConnectionSlots.Slot: DelayScheduler.Cancel] = [:]
    private let queue = DispatchQueue(label: "openusage.local-api")
    private var listener: NWListener?
    private(set) var slots = LocalUsageConnectionSlots(capacity: LocalUsageServer.maxConcurrentConnections)
    /// Slots whose response is being sent. They stay held until the send completes, fails or is
    /// cancelled, so a client that reads slowly can't free its slot early (re-review #8).
    private var responding: Set<LocalUsageConnectionSlots.Slot> = []
    /// A client that stops reading would keep a sending slot forever; past this the connection is
    /// cancelled, which completes the send.
    static let sendTimeout: TimeInterval = 5

    init(scheduler: DelayScheduler = .live, state: @escaping @MainActor () -> LocalUsageAPI.State) {
        self.state = state
        self.scheduler = scheduler
    }

    func start() {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: Self.port)!
        )

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            AppLog.info(.localAPI, "disabled: \(error.localizedDescription)")
            return
        }

        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                // Most commonly the port is already in use — silently disable for this session.
                AppLog.info(.localAPI, "disabled: \(error.localizedDescription)")
            }
        }
        listener.newConnectionHandler = { (connection: NWConnection) in
            Task { @MainActor [weak self] in
                self?.accept(connection)
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    /// Internal for tests, which pass a fake connection.
    func accept(_ connection: any LocalUsageConnection) {
        connection.start(queue: queue)
        guard let slot = slots.acquire() else {
            Self.send(LocalUsageAPI.busy, over: connection) {}
            return
        }
        receiveHead(connection, slot: slot, buffered: Data())
        watchdogs[slot] = scheduler.schedule(.seconds(Self.headTimeout)) { [weak self] in
            guard let self, self.slots.isHeld(slot), !self.responding.contains(slot) else { return }
            AppLog.debug(.localAPI, "request head not received within \(Int(Self.headTimeout))s; closing")
            connection.cancel()
            self.release(slot)
        }
    }

    /// Reads until the end of the request head (`\r\n\r\n`). GET/OPTIONS bodies are irrelevant,
    /// so the head is all the router needs.
    private func receiveHead(_ connection: any LocalUsageConnection, slot: LocalUsageConnectionSlots.Slot, buffered: Data) {
        connection.receive(maximumLength: Self.headLimit) { data, isComplete, failed in
            Task { @MainActor [weak self] in
                guard let self else {
                    connection.cancel()
                    return
                }
                // Timed out (or already answered) while this read was pending: the slot is gone.
                guard self.slots.isHeld(slot), !self.responding.contains(slot) else { return }
                var buffered = buffered
                if let data {
                    buffered.append(data)
                }
                if let headEnd = buffered.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(data: buffered[..<headEnd.lowerBound], encoding: .utf8) ?? ""
                    self.route(head: head, connection: connection, slot: slot)
                } else if failed || isComplete || buffered.count >= Self.headLimit {
                    connection.cancel()
                    self.release(slot)
                } else {
                    self.receiveHead(connection, slot: slot, buffered: buffered)
                }
            }
        }
    }

    private func route(head: String, connection: any LocalUsageConnection, slot: LocalUsageConnectionSlots.Slot) {
        guard responding.insert(slot).inserted else { return }
        watchdogs.removeValue(forKey: slot)?()
        let (method, path) = Self.parseRequestLine(head)
        // Path is secret-free (the loopback API serves only normalized usage); Debug-only.
        AppLog.debug(.localAPI, "\(method) \(path)")
        // Freeze the observable state here. Routing and JSON encoding operate on immutable values.
        let snapshot = state()
        Task.detached { [weak self] in
            let response = LocalUsageAPI.respond(method: method, path: path, state: snapshot)
            guard let self else { connection.cancel(); return }
            await self.finish(connection, slot: slot, with: response)
        }
    }

    /// Parse the HTTP request line into `(method, path)`. Tolerates an empty/malformed head: a
    /// request that begins with `\r\n\r\n`, or carries invalid UTF-8 (decoded to `""` at the call
    /// site), yields no request line — which must route to a normal `404` rather than trap. The
    /// previous `head.split(...)[0]` force-index crashed the whole `@MainActor` menu-bar process on
    /// any such loopback payload. `nonisolated` + pure so it's unit-testable without the listener.
    nonisolated static func parseRequestLine(_ head: String) -> (method: String, path: String) {
        guard let requestLine = head.split(separator: "\r\n", maxSplits: 1).first else {
            return ("", "/")
        }
        let parts = requestLine.split(separator: " ")
        let method = parts.indices.contains(0) ? String(parts[0]) : ""
        let path = parts.indices.contains(1) ? String(parts[1]) : "/"
        return (method, path)
    }

    private func finish(_ connection: any LocalUsageConnection, slot: LocalUsageConnectionSlots.Slot, with response: LocalUsageAPI.Response) {
        guard slots.isHeld(slot) else { return }
        Self.send(response, over: connection) {
            Task { @MainActor [weak self] in self?.release(slot) }
        }
        watchdogs[slot] = scheduler.schedule(.seconds(Self.sendTimeout)) { [weak self] in
            guard let self, self.slots.isHeld(slot) else { return }
            AppLog.debug(.localAPI, "response not taken within \(Int(Self.sendTimeout))s; closing")
            connection.cancel()
            self.release(slot)
        }
    }

    private func release(_ slot: LocalUsageConnectionSlots.Slot) {
        guard slots.release(slot) else { return }
        watchdogs.removeValue(forKey: slot)?()
        responding.remove(slot)
    }

    /// Sends the response and closes the connection; `sent` runs once the send has completed,
    /// failed or been cancelled.
    private nonisolated static func send(
        _ response: LocalUsageAPI.Response, over connection: any LocalUsageConnection,
        sent: @escaping @Sendable () -> Void
    ) {
        let reason: String = switch response.status {
        case 200: "OK"
        case 204: "No Content"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 503: "Service Unavailable"
        default: "OK"
        }
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Access-Control-Allow-Methods: GET, OPTIONS\r\n"
        head += "Access-Control-Allow-Headers: Content-Type\r\n"
        head += "Connection: close\r\n"
        if let body = response.body {
            head += "Content-Type: application/json\r\n"
            head += "Content-Length: \(body.count)\r\n\r\n"
            connection.send(Data(head.utf8) + body) { connection.cancel(); sent() }
        } else {
            head += "Content-Length: 0\r\n\r\n"
            connection.send(Data(head.utf8)) { connection.cancel(); sent() }
        }
    }
}

/// Counts the server's in-use connection slots. Each accepted connection holds one `Slot` token; a
/// slot is released exactly once, however many paths (response, error, head timeout) try.
struct LocalUsageConnectionSlots {
    struct Slot: Hashable { fileprivate let id: UInt64 }

    let capacity: Int
    private var held: Set<UInt64> = []
    private var nextID: UInt64 = 0

    init(capacity: Int) { self.capacity = capacity }

    var inUse: Int { held.count }

    mutating func acquire() -> Slot? {
        guard held.count < capacity else { return nil }
        nextID += 1
        held.insert(nextID)
        return Slot(id: nextID)
    }

    func isHeld(_ slot: Slot) -> Bool { held.contains(slot.id) }

    /// `true` only for the call that actually released the slot.
    @discardableResult
    mutating func release(_ slot: Slot) -> Bool { held.remove(slot.id) != nil }
}
