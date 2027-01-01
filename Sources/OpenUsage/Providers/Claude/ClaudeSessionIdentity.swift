import Foundation

/// Share parsed evidence across cards, never a decision about which card may show a session.
/// Serializing a miss here also keeps two accounts from rereading the same large parent together.
actor ClaudeSessionIdentityCache {
    static let shared = ClaudeSessionIdentityCache { try Data(contentsOf: $0, options: .mappedIfSafe) }

    private final class Entry {
        let file: JSONLScanning.DiscoveredFile
        let identity: ClaudeSessionIdentity
        let expiresAt: ContinuousClock.Instant

        init(file: JSONLScanning.DiscoveredFile, identity: ClaudeSessionIdentity, now: ContinuousClock.Instant) {
            // A long-running app must eventually revalidate even a parent restored with identical metadata.
            expiresAt = now.advanced(by: .seconds((UsageHistoryWindow.previousDays + 1) * 86_400))
            self.file = file
            self.identity = identity
        }
    }

    private let cache = NSCache<NSString, Entry>()
    private let read: @Sendable (URL) throws -> Data
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        read: @escaping @Sendable (URL) throws -> Data
    ) {
        self.now = now
        self.read = read
        cache.countLimit = 16_384
    }

    func identity(for file: JSONLScanning.DiscoveredFile) -> ClaudeSessionIdentity? {
        guard !Task.isCancelled else { return nil }
        let key = file.path as NSString
        let instant = now()
        if let hit = cache.object(forKey: key), instant < hit.expiresAt, hit.file == file {
            return hit.identity
        }
        do {
            // A changed file may contain a late or conflicting owner anywhere, including its prefix.
            let data = try read(URL(fileURLWithPath: file.path))
            guard let identity = ClaudeSessionIdentity.parse(data), !Task.isCancelled else { return nil }
            cache.setObject(Entry(file: file, identity: identity, now: instant), forKey: key)
            return identity
        } catch {
            AppLog.warn(LogTag.plugin("claude"), "Failed to read Claude session ownership from \(file.path): \(error)")
            return nil
        }
    }
}

/// Conflicting ownership must never be treated as an unattributed session.
enum ClaudeSessionIdentity: Equatable, Sendable {
    case owned(organizationID: String, accountID: String?)
    case unattributed
    case conflicted

    /// Search bounded byte ranges instead of materializing an array of every line. Even a huge
    /// single record checks cancellation each megabyte; complete records still cross chunk edges.
    static func parse(
        _ data: Data,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> Self? {
        let newline = Data([UInt8(ascii: "\n")])
        let marker = Data(#""ownerOrganizationUuid""#.utf8)
        var owner: String?
        var account: String?
        var lineStart = data.startIndex
        var cursor = lineStart
        while cursor < data.endIndex {
            guard !isCancelled() else { return nil }
            let chunkEnd = min(cursor + 1_048_576, data.endIndex)
            while cursor < chunkEnd {
                let separator = data.range(of: newline, in: cursor..<chunkEnd)
                let end = separator?.lowerBound ?? chunkEnd
                cursor = separator?.upperBound ?? chunkEnd
                guard separator != nil || end == data.endIndex else { continue }
                let line = data[lineStart..<end]
                lineStart = cursor
                guard line.range(of: marker) != nil,
                      let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let value = object["ownerOrganizationUuid"] as? String, !value.isEmpty
                else { continue }
                let candidate = value.lowercased()
                if let owner, owner != candidate { return .conflicted }
                owner = candidate
                if let value = object["ownerAccountUuid"] as? String, !value.isEmpty {
                    let candidate = value.lowercased()
                    if let account, account != candidate { return .conflicted }
                    account = candidate
                }
            }
        }
        guard !isCancelled() else { return nil }
        return owner.map { .owned(organizationID: $0, accountID: account) } ?? .unattributed
    }
}
