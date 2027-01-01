import Darwin
import Foundation
import os

/// One FIFO per cache. The worker never calls the main actor, so termination can drain it synchronously.
/// Writers across cache instances and processes still serialize the complete read-merge-write operation.
final class SnapshotPersistenceCoordinator: Sendable {
    struct Payload: Codable, Sendable {
        var snapshots: [String: ProviderSnapshot] = [:]
        var producedByIdentityKeys: [String: String] = [:]
        // Missing on v9 snapshots saved before the first settings change.
        var settingsRevisions: [String: String]?

        func revision(for id: String) -> String { settingsRevisions?[id] ?? "" }

        mutating func setRevision(_ revision: String, for id: String) {
            if revision.isEmpty {
                settingsRevisions?[id] = nil
            } else {
                if settingsRevisions == nil { settingsRevisions = [:] }
                settingsRevisions?[id] = revision
            }
        }

        mutating func apply(_ entry: Entry) {
            let id = entry.snapshot.providerID
            snapshots[id] = entry.snapshot
            // Clear the previous stamp when a new reading has no known owner.
            producedByIdentityKeys[id] = entry.owner
            setRevision(entry.settingsRevision, for: id)
        }
    }

    struct Entry: Sendable {
        let snapshot: ProviderSnapshot
        let owner: String?
        let revision: Int
        let settingsGeneration: Int?
        let settingsRevision: String
    }

    struct Merge: Sendable {
        let entries: [Entry]
        let payload: Payload?
        let keptNewer: Set<String>
    }

    private let queue = DispatchQueue(label: "openusage.snapshot-writer", qos: .utility)
    private let completed = OSAllocatedUnfairLock<[Merge]>(initialState: [])
    private static let processLock = NSLock()
    private let domain: SendableDefaults
    private var userDefaults: UserDefaults { domain.defaults }
    private let storageKey: String
    private let lockURL: URL?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(userDefaults: UserDefaults, storageKey: String, lockURL: URL?) {
        self.domain = SendableDefaults(defaults: userDefaults)
        self.storageKey = storageKey
        self.lockURL = lockURL
        // Milliseconds, not whole seconds: the app and the CLI can both write within one second, and
        // `merge` orders their entries by `refreshedAt`. A v9 payload written with whole
        // seconds still decodes.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Self.fractionalDateStyle))
        }
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = try? Date(text, strategy: Self.fractionalDateStyle) { return date }
            if let date = try? Date(text, strategy: .iso8601) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(text)")
        }
        self.decoder = decoder
    }

    /// One independent marker per card. No key material or provider settings go into the marker.
    func settingsRevision(for id: String) -> String {
        userDefaults.string(forKey: "\(storageKey).settings.\(id)") ?? ""
    }

    func invalidateSettings(for id: String) {
        userDefaults.set(UUID().uuidString, forKey: "\(storageKey).settings.\(id)")
        queue.async { [self] in
            if !userDefaults.synchronize() { AppLog.warn(.cache, "settings revision was not synchronized") }
        }
    }

    func submit(_ entries: [Entry]) {
        guard !entries.isEmpty else { return }
        queue.async { [self] in
            let result = merge(entries)
            completed.withLock { $0.append(result) }
        }
    }

    func waitForWrites() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    func waitForWritesAtExit() {
        let drained = DispatchSemaphore(value: 0)
        queue.async { drained.signal() }
        if drained.wait(timeout: .now() + 1) != .success {
            AppLog.warn(.cache, "snapshot writer did not finish before the exit deadline")
        }
    }

    /// Take completions on the caller's actor. Overlapping drains can finish in either order.
    func takeCompleted() -> [Merge] {
        completed.withLock { results in
            defer { results = [] }
            return results
        }
    }

    private func merge(_ entries: [Entry]) -> Merge {
        var keptNewer = Set<String>()
        var payload = Payload()
        let committed = withWriteLock {
            guard userDefaults.synchronize() else {
                AppLog.warn(.cache, "could not synchronize snapshots before merging")
                return false
            }
            payload = decodeStoredPayload()
            for entry in entries {
                let snapshot = entry.snapshot
                let id = snapshot.providerID
                guard entry.settingsRevision == settingsRevision(for: id) else {
                    AppLog.info(.cache, "discarding \(id) with superseded settings")
                    keptNewer.insert(id)
                    continue
                }
                if payload.revision(for: id) == entry.settingsRevision,
                   let stored = payload.snapshots[id], stored.refreshedAt > snapshot.refreshedAt {
                    AppLog.debug(.cache, "keep newer stored \(snapshot.providerID) over a late write")
                    keptNewer.insert(snapshot.providerID)
                } else {
                    payload.apply(entry)
                }
            }
            return keptNewer.count == entries.count || save(payload)
        }
        return Merge(entries: entries, payload: committed ? payload : nil, keptNewer: keptNewer)
    }

    private func withWriteLock(_ body: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
        while !Self.processLock.try() {
            guard ContinuousClock.now < deadline else {
                AppLog.warn(.cache, "snapshot writer busy, deferring write")
                return false
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        defer { Self.processLock.unlock() }
        guard let lockURL else { return body() }
        do {
            try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            AppLog.warn(.cache, "snapshot cache lock directory unavailable: \(error.localizedDescription)")
            return false
        }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else {
            AppLog.warn(.cache, "snapshot cache lock could not be opened (errno \(errno))")
            return false
        }
        defer { Darwin.close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK || code == EINTR, ContinuousClock.now < deadline else {
                AppLog.warn(.cache, "snapshot cache lock unavailable (errno \(code)), deferring write")
                return false
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    func decodeStoredPayload() -> Payload {
        // No stored data is the legitimate first-launch / cleared-cache case — recover to empty
        // silently. Data present but undecodable is a real problem (post-upgrade schema drift, a
        // half-written blob, a manual `defaults` edit): fail loudly, then recover to empty. A silent
        // drop here empties ALL providers' caches at once and feeds the refresh storm. Mirrors the
        // loud `save` path above. Each merge re-reads under the process lock.
        guard let data = userDefaults.data(forKey: storageKey) else {
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
        do {
            return try decoder.decode(Payload.self, from: data)
        } catch {
            AppLog.warn(.cache, "cache decode failed, dropping stored snapshots: \(error.localizedDescription)")
            return Payload(snapshots: [:], producedByIdentityKeys: [:])
        }
    }

    private static let fractionalDateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private func save(_ payload: Payload) -> Bool {
        do {
            let data = try encoder.encode(payload)
            userDefaults.set(data, forKey: storageKey)
            guard userDefaults.synchronize(), userDefaults.data(forKey: storageKey) == data else {
                AppLog.warn(.cache, "snapshot write could not be confirmed")
                return false
            }
            return true
        } catch {
            AppLog.warn(.cache, "encode failed, snapshot not persisted: \(error.localizedDescription)")
            return false
        }
    }
}
