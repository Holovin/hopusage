import Foundation

protocol AntigravityDatabaseReading: Sendable {
    func read(path: String, after: Int, hadSteps: Bool?, pending: [Int: Int], since: Date) throws -> AntigravityGenerations
}

/// One incremental result. Do not advance the cached cursor until the whole read succeeds.
struct AntigravityGenerations {
    var lastIndex: Int
    let hasSteps: Bool
    var sawOversizedBlob = false
    var events: [AntigravityProtoDecoder.GenerationEvent] = []
    /// Generation index → first step. Never retain the protobuf while waiting for the date.
    var pending: [Int: Int] = [:]

    mutating func append(
        index: Int, blob: [UInt8]?, since: Date, readStep: (Int) throws -> [UInt8]? = { _ in nil }
    ) throws {
        guard index > lastIndex else {
            throw SQLiteError.queryFailed("Antigravity generation indices are not strictly increasing")
        }
        lastIndex = index
        guard let blob else {
            sawOversizedBlob = true
            return
        }
        var firstStep: Int?
        let event = try AntigravityProtoDecoder.generationEvent(from: blob) {
            let first = AntigravityProtoDecoder.stepIndices(fromGeneration: blob).first ?? index
            firstStep = first
            return try readStep(first)
        }
        guard let event else {
            if hasSteps, let firstStep { pending[index] = firstStep }
            return
        }
        guard Date(timeIntervalSince1970: TimeInterval(event.timestampSeconds)) >= since else { return }
        events.append(event)
    }
}

struct AntigravityDatabase: AntigravityDatabaseReading {
    enum Query: Sendable { case schema, generations, step }
    var onQuery: (@Sendable (Query) -> Void)?

    /// Ask SQLite for the length before materializing any protobuf. Keep only the current pair of blobs.
    static let generationsSQL = """
        SELECT idx, CASE WHEN length(data) <= \(AntigravityDbUsageScanner.maximumBlobBytes) THEN data END
        FROM gen_metadata WHERE idx > ?1 AND data IS NOT NULL ORDER BY idx
        """
    static let stepSQL = """
        SELECT CASE WHEN length(metadata) <= \(AntigravityDbUsageScanner.maximumBlobBytes) THEN metadata END
        FROM steps WHERE idx = ?1 LIMIT 1
        """

    func read(path: String, after: Int, hadSteps: Bool?, pending: [Int: Int], since: Date) throws -> AntigravityGenerations {
        try SQLiteReader.read(path: path) { database in
            // Older stores may lack the table or just its metadata column. If it appeared since
            // our last read, replay undated generations so they can now contribute to the total.
            let probe = "SELECT 1 FROM pragma_table_info('steps') WHERE name = 'metadata'"
            let hasSteps: Bool
            if hadSteps == true {
                hasSteps = true
            } else {
                onQuery?(.schema)
                hasSteps = try database.prepare(probe).next()
            }
            var step: SQLiteReader.Statement?
            func metadata(_ index: Int) throws -> [UInt8]? {
                guard hasSteps else { return nil }
                if step == nil { step = try database.prepare(Self.stepSQL) }
                guard let step else { return nil }
                onQuery?(.step)
                try step.bind(index)
                return try step.next() ? step.bytes(0) : nil
            }
            let start = hasSteps && hadSteps == false ? -1 : after
            var result = AntigravityGenerations(lastIndex: -1, hasSteps: hasSteps)
            if start >= 0, !pending.isEmpty {
                // Steps may be committed after their generation. Load only the blobs that gained
                // a timestamp, then continue at the old high-water mark without repeating neighbours.
                let retry = try database.prepare("""
                    SELECT CASE WHEN length(data) <= \(AntigravityDbUsageScanner.maximumBlobBytes) THEN data END
                    FROM gen_metadata WHERE idx = ?1 AND data IS NOT NULL
                    """)
                for (index, stepID) in pending.sorted(by: { $0.key < $1.key }) {
                    guard let bytes = try metadata(stepID),
                          AntigravityProtoDecoder.timestamp(fromStepMetadata: bytes) != nil else {
                        result.pending[index] = stepID
                        continue
                    }
                    try retry.bind(index)
                    if try retry.next() {
                        try result.append(index: index, blob: retry.bytes(0), since: since) { _ in bytes }
                    }
                }
            }
            result.lastIndex = start
            onQuery?(.generations)
            let rows = try database.prepare(Self.generationsSQL)
            try rows.bind(start)
            while try rows.next() {
                try result.append(index: rows.integer(0), blob: rows.bytes(1), since: since, readStep: metadata)
            }
            return result
        }
    }
}
