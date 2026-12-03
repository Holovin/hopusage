import Foundation
import Network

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
    private let queue = DispatchQueue(label: "openusage.local-api")
    private var listener: NWListener?
    private var slots = LocalUsageConnectionSlots(capacity: LocalUsageServer.maxConcurrentConnections)

    init(state: @escaping @MainActor () -> LocalUsageAPI.State) {
        self.state = state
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
        listener.newConnectionHandler = { connection in
            Task { @MainActor [weak self] in
                self?.accept(connection)
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        guard let slot = slots.acquire() else {
            Self.send(LocalUsageAPI.busy, over: connection)
            return
        }
        receiveHead(connection, slot: slot, buffered: Data())
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.headTimeout))
            guard let self, self.slots.isHeld(slot) else { return }
            AppLog.debug(.localAPI, "request head not received within \(Int(Self.headTimeout))s; closing")
            self.finish(connection, slot: slot, with: nil)
        }
    }

    /// Reads until the end of the request head (`\r\n\r\n`). GET/OPTIONS bodies are irrelevant,
    /// so the head is all the router needs.
    private func receiveHead(_ connection: NWConnection, slot: LocalUsageConnectionSlots.Slot, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headLimit) { data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self else {
                    connection.cancel()
                    return
                }
                // Timed out (or already answered) while this read was pending: the slot is gone.
                guard self.slots.isHeld(slot) else { return }
                var buffered = buffered
                if let data {
                    buffered.append(data)
                }
                if let headEnd = buffered.range(of: Data("\r\n\r\n".utf8)) {
                    let head = String(data: buffered[..<headEnd.lowerBound], encoding: .utf8) ?? ""
                    self.finish(connection, slot: slot, with: self.route(head: head))
                } else if error != nil || isComplete || buffered.count >= Self.headLimit {
                    self.finish(connection, slot: slot, with: nil)
                } else {
                    self.receiveHead(connection, slot: slot, buffered: buffered)
                }
            }
        }
    }

    private func route(head: String) -> LocalUsageAPI.Response {
        let (method, path) = Self.parseRequestLine(head)
        // Path is secret-free (the loopback API serves only normalized usage); Debug-only.
        AppLog.debug(.localAPI, "\(method) \(path)")
        return LocalUsageAPI.respond(method: method, path: path, state: state())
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

    private func finish(_ connection: NWConnection, slot: LocalUsageConnectionSlots.Slot, with response: LocalUsageAPI.Response?) {
        // The head timeout and the read completion can both try to finish; only the first one counts.
        guard slots.release(slot) else { return }
        if let response {
            Self.send(response, over: connection)
        } else {
            connection.cancel()
        }
    }

    private nonisolated static func send(_ response: LocalUsageAPI.Response, over connection: NWConnection) {
        let reason: String = switch response.status {
        case 200: "OK"
        case 204: "No Content"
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
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
                connection.cancel()
            })
        } else {
            head += "Content-Length: 0\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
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
