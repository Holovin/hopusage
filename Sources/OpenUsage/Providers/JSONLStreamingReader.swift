import CryptoKit
import Foundation

/// Reads local provider logs in bounded batches without ever materializing an entire rollout.
/// Complete records stay together, so existing provider parsers can keep accepting JSONL `Data`.
enum JSONLStreamingReader {
    static let readChunkBytes = 64 * 1024
    static let maximumRecordBytes = 1024 * 1024

    struct Result<Item: Sendable, State: Sendable>: Sendable {
        var items: [Item]?
        var state: State
        var oversizedRecordCount: Int
        var parsedOffset: Int
        var endsAtLineBoundary: Bool
        var fingerprint: Int64?
    }

    static func read<Item: Sendable, State: Sendable>(
        path: String,
        resume: JSONLResumeHint? = nil,
        upTo: Int? = nil,
        initialState: State,
        parse: @Sendable (Data, inout State) -> [Item]?
    ) throws -> Result<Item, State> {
        let startingAt = resume?.offset ?? 0
        precondition(startingAt >= 0)
        if let upTo {
            precondition(upTo >= startingAt)
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        // A log can be rewritten in place and then grow. Check the entire old prefix
        // on this same descriptor before handing any new record to a stateful parser.
        var digest = SHA256()
        if let resume {
            var remaining = startingAt
            while remaining > 0 {
                try Task.checkCancellation()
                guard let bytes = try handle.read(upToCount: min(remaining, 256 * 1024)), !bytes.isEmpty
                else { throw ReadError.changedPrefix }
                digest.update(data: bytes)
                remaining -= bytes.count
            }
            guard fingerprint(digest) == resume.fingerprint else { throw ReadError.changedPrefix }
        }

        var state = initialState
        var items: [Item] = []
        var pendingRecord = Data()
        var batch = Data()
        var oversizedRecordCount = 0
        var discardingOversizedRecord = false
        var readAnyBytes = false
        var streamOffset = startingAt
        var parsedOffset = startingAt
        var endsAtLineBoundary = true

        func flushBatch() throws -> Bool {
            guard !batch.isEmpty else { return true }
            try Task.checkCancellation()
            guard let parsed = parse(batch, &state) else { return false }
            items.append(contentsOf: parsed)
            batch.removeAll(keepingCapacity: batch.count <= readChunkBytes)
            return true
        }

        func finishRecord(terminated: Bool) throws -> Bool {
            guard !discardingOversizedRecord else {
                discardingOversizedRecord = false
                return true
            }

            let recordBytes = pendingRecord.count + (terminated ? 1 : 0)
            if !batch.isEmpty, batch.count + recordBytes > readChunkBytes {
                guard try flushBatch() else { return false }
            }

            batch.append(pendingRecord)
            if terminated { batch.append(UInt8(ascii: "\n")) }
            pendingRecord.removeAll(keepingCapacity: pendingRecord.count <= readChunkBytes)

            if batch.count >= readChunkBytes {
                return try flushBatch()
            }
            return true
        }

        while true {
            try Task.checkCancellation()
            let readCount = upTo.map { min(readChunkBytes, max(0, $0 - streamOffset)) } ?? readChunkBytes
            guard readCount > 0,
                  let chunk = try handle.read(upToCount: readCount),
                  !chunk.isEmpty
            else { break }
            digest.update(data: chunk)
            readAnyBytes = true

            var offset = chunk.startIndex
            while offset < chunk.endIndex {
                let newline = chunk[offset..<chunk.endIndex].firstIndex(of: UInt8(ascii: "\n"))
                let end = newline ?? chunk.endIndex
                let fragment = chunk[offset..<end]
                let fragmentCount = fragment.count

                if !discardingOversizedRecord {
                    if fragment.count > maximumRecordBytes - pendingRecord.count {
                        oversizedRecordCount += 1
                        discardingOversizedRecord = true
                        pendingRecord.removeAll(keepingCapacity: false)
                    } else {
                        pendingRecord.append(contentsOf: fragment)
                    }
                }

                if let newline {
                    guard try finishRecord(terminated: true) else {
                        return Result(
                            items: nil,
                            state: state,
                            oversizedRecordCount: oversizedRecordCount,
                            parsedOffset: parsedOffset,
                            endsAtLineBoundary: false
                        )
                    }
                    streamOffset += fragmentCount + 1
                    parsedOffset = streamOffset
                    endsAtLineBoundary = true
                    offset = chunk.index(after: newline)
                } else {
                    streamOffset += fragmentCount
                    endsAtLineBoundary = fragmentCount == 0
                        ? endsAtLineBoundary
                        : false
                    offset = chunk.endIndex
                }
            }
        }

        if !discardingOversizedRecord, !pendingRecord.isEmpty {
            endsAtLineBoundary = false
            guard try finishRecord(terminated: false) else {
                return Result(
                    items: nil,
                    state: state,
                    oversizedRecordCount: oversizedRecordCount,
                    parsedOffset: parsedOffset,
                    endsAtLineBoundary: false
                )
            }
        }
        if discardingOversizedRecord {
            endsAtLineBoundary = false
        }
        guard try flushBatch() else {
            return Result(
                items: nil,
                state: state,
                oversizedRecordCount: oversizedRecordCount,
                parsedOffset: parsedOffset,
                endsAtLineBoundary: false
            )
        }

        if !readAnyBytes {
            guard let parsed = parse(Data(), &state) else {
                return Result(
                    items: nil,
                    state: state,
                    oversizedRecordCount: oversizedRecordCount,
                    parsedOffset: parsedOffset,
                    endsAtLineBoundary: endsAtLineBoundary
                )
            }
            items.append(contentsOf: parsed)
        }

        return Result(
            items: items,
            state: state,
            oversizedRecordCount: oversizedRecordCount,
            parsedOffset: parsedOffset,
            endsAtLineBoundary: endsAtLineBoundary,
            fingerprint: fingerprint(digest)
        )
    }

    private enum ReadError: Error { case changedPrefix }

    // Keep the on-disk Int64 field. An old window-only fingerprint will cause a one-time full parse.
    private static func fingerprint(_ digest: SHA256) -> Int64 {
        digest.finalize().prefix(8).reduce(Int64(0)) { ($0 << 8) | Int64($1) }
    }
}

struct JSONLStatelessParserState: Sendable {}
