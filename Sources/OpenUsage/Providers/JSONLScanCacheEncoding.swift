import Foundation

extension JSONLScanCachedFile {
    private var eligibleBase: JSONLRecordBase? {
        guard items.count >= 512, parsedOffset == size, let tailFingerprint else { return nil }
        return JSONLRecordBase(size: size, mtime: mtime, fingerprint: tailFingerprint)
    }

    /// Keep a single small tail, never a chain of files. A large append or a full tail is
    /// compacted into one record. An unsaved initial parse cannot serve as a disk base.
    func appending(
        _ events: [Item], file: JSONLScanning.DiscoveredFile, offset: Int,
        state: Data?, fingerprint: Int64, saved: Bool
    ) -> Self {
        var next = self
        if next.prefix == nil, saved, let base = eligibleBase {
            next.prefix = (base, items)
            next.items = []
        }
        next.items.append(contentsOf: events)
        if let prefix = next.prefix, next.items.count > min(4_096, prefix.items.count / 4) {
            next.compact()
        }
        next.size = file.size
        next.mtime = file.mtime
        next.version = file.version
        next.parsedOffset = offset
        next.resumeState = state
        next.tailFingerprint = fingerprint
        return next
    }

    mutating func compact() {
        guard let prefix else { return }
        items = prefix.items + items
        self.prefix = nil
    }

    static func load(
        path: String, metadata: JSONLScanCacheFileMetadata, directory: URL, decoder: PropertyListDecoder
    ) -> Self? {
        func read(_ name: String) -> JSONLScanCacheRecord<Item>? {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name), options: .mappedIfSafe),
                  let record = try? decoder.decode(JSONLScanCacheRecord<Item>.self, from: data),
                  record.path == path else { return nil }
            return record
        }
        guard let latest = read(metadata.outputName),
              latest.size == metadata.size, latest.mtime == metadata.mtime,
              latest.version == metadata.version else { return nil }
        var file = Self(
            size: latest.size, mtime: latest.mtime, version: latest.version, items: latest.items,
            parsedOffset: latest.parsedOffset,
            resumeState: latest.resumeState, tailFingerprint: latest.tailFingerprint
        )
        if metadata.hasTail, let base = metadata.base {
            guard let full = read(metadata.recordFileName), full.size == base.size,
                  full.mtime == base.mtime, full.tailFingerprint == base.fingerprint,
                  full.parsedOffset == base.size else { return nil }
            file.prefix = (base, full.items)
        }
        return file
    }

    func metadata(path: String) -> JSONLScanCacheFileMetadata {
        JSONLScanCacheFileMetadata(
            size: size, mtime: mtime, version: version, recordFileName: JSONLScanCachePaths.recordFileName(path: path),
            base: prefix?.record ?? eligibleBase
        )
    }
}

extension JSONLScanCacheUpsert {
    /// Keep plist encoding and filename calculation off the scanner actor. Unchanged paths incur
    /// no metadata construction and no record serialization, even with a very large cache.
    @concurrent
    static func encodeChanged<Item: Codable & Sendable>(
        paths: Set<String>, files: [String: JSONLScanCachedFile<Item>]
    ) async throws -> [String: Self] {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var result = [String: Self](minimumCapacity: paths.count)
        for path in paths {
            try Task.checkCancellation()
            guard let file = files[path] else { continue }
            let record = JSONLScanCacheRecord(
                path: path, size: file.size, mtime: file.mtime, version: file.version, items: file.items,
                parsedOffset: file.parsedOffset, resumeState: file.resumeState, tailFingerprint: file.tailFingerprint
            )
            result[path] = try Self(metadata: file.metadata(path: path), recordData: encoder.encode(record))
        }
        return result
    }
}
