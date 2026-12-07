import Foundation

struct CursorUsageDay: Codable, Sendable, Equatable {
    var models: [String: TokenBreakdown]
    /// The day has ended and was read in full: it is not asked for again.
    var isComplete: Bool
    /// No fully read version of this day exists yet (some events were unreadable, or the day comes
    /// from a v2 cache that could mark such a day complete). Its tokens may be low.
    var isPartial: Bool

    private enum CodingKeys: String, CodingKey {
        case models
        case isComplete
        case isPartial
    }

    init(models: [String: TokenBreakdown], isComplete: Bool, isPartial: Bool = false) {
        self.models = models
        self.isComplete = isComplete
        self.isPartial = isPartial
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        models = try container.decode([String: TokenBreakdown].self, forKey: .models)
        isComplete = try container.decodeIfPresent(Bool.self, forKey: .isComplete) ?? false
        isPartial = try container.decodeIfPresent(Bool.self, forKey: .isPartial) ?? false
    }

    mutating func add(_ tokens: TokenBreakdown, for model: String) {
        var existing = models[model] ?? TokenBreakdown()
        existing.input = existing.input.addingSaturated(tokens.input)
        existing.cacheWrite5m = existing.cacheWrite5m.addingSaturated(tokens.cacheWrite5m)
        existing.cacheWrite1h = existing.cacheWrite1h.addingSaturated(tokens.cacheWrite1h)
        existing.cacheRead = existing.cacheRead.addingSaturated(tokens.cacheRead)
        existing.output = existing.output.addingSaturated(tokens.output)
        existing.isFast = existing.isFast || tokens.isFast
        models[model] = existing
    }
}

struct CursorUsageHistoryStore: Sendable {
    private struct File: Codable {
        var schemaVersion: Int
        var userID: String
        var timeZone: String
        var days: [String: CursorUsageDay]
    }

    /// v3: days carry `isPartial`. A v2 day could be marked complete although some of its events
    /// were dropped, so v2 days load as unverified and open: each is asked for once more, and its
    /// tokens keep showing (flagged) until a full version arrives.
    private static let schemaVersion = 3
    private static let unverifiedSchemaVersion = 2

    var directory: URL

    init(directory: URL = CursorUsageHistoryStore.defaultDirectory) {
        self.directory = directory
    }

    func load(userID: String, timeZone: String) -> [String: CursorUsageDay] {
        let url = fileURL(userID: userID)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }

        do {
            let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
            guard file.userID == userID, file.timeZone == timeZone else { return [:] }
            switch file.schemaVersion {
            case Self.schemaVersion:
                return file.days
            case Self.unverifiedSchemaVersion:
                AppLog.info(LogTag.plugin("cursor"), "usage history cache from v2: re-checking \(file.days.count) days once")
                return file.days.mapValues { CursorUsageDay(models: $0.models, isComplete: false, isPartial: true) }
            default:
                return [:]
            }
        } catch {
            AppLog.warn(LogTag.plugin("cursor"), "usage history cache could not be read")
            return [:]
        }
    }

    func save(_ days: [String: CursorUsageDay], userID: String, timeZone: String) {
        let file = File(
            schemaVersion: Self.schemaVersion,
            userID: userID,
            timeZone: timeZone,
            days: days
        )
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(file)
            try data.write(to: fileURL(userID: userID), options: .atomic)
        } catch {
            AppLog.warn(LogTag.plugin("cursor"), "usage history cache could not be saved")
        }
    }

    private func fileURL(userID: String) -> URL {
        directory.appendingPathComponent("\(JSONLScanCachePaths.stableFingerprint(userID)).json")
    }

    private static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HopUsage/cursor-usage-history", isDirectory: true)
    }
}
