import Darwin
import Foundation

/// Serializes manifest publication within the process and uses `flock` to order app/CLI writers. Each
/// batch carries path-level mutations, which are merged with the current manifest while locked so
/// overlapping processes preserve one another's work. Records land before the manifest, so a crash can
/// leave an orphan record but never publish metadata for a half-written one.
actor JSONLScanCacheWriter {
    static let shared = JSONLScanCacheWriter()

    func commit(_ batch: JSONLScanCacheWriteBatch) throws -> JSONLScanCacheCommitResult {
        let persistence = batch.persistence
        let identity = batch.identity
        let manifestURL = JSONLScanCachePaths.manifestURL(
            persistence: persistence,
            identity: identity
        )

        return try Self.withExclusiveLock(
            at: JSONLScanCachePaths.lockURL(persistence: persistence, identity: identity)
        ) {
            let current = Self.readManifest(at: manifestURL)
            var lastReconciliation: Date?
            var mergedFiles: [String: JSONLScanCacheFileMetadata]
            if current?.formatVersion == JSONLScanCachePaths.formatVersion,
               current?.schemaVersion == persistence.schemaVersion,
               current?.identity == identity
            {
                mergedFiles = current?.files ?? [:]
                lastReconciliation = current?.lastReconciliation
            } else {
                mergedFiles = [:]
            }

            var obsolete = Set<String>()
            for (path, expectedMetadata) in batch.removals
                where mergedFiles[path] == expectedMetadata
            {
                mergedFiles[path] = nil
                let name = JSONLScanCachePaths.recordFileName(path: path)
                obsolete.insert(name)
                if expectedMetadata.hasTail { obsolete.insert(name + ".tail.plist") }
            }

            let identityDirectory = JSONLScanCachePaths.identityDirectory(
                persistence: persistence,
                identity: identity
            )
            let recordsDirectory = JSONLScanCachePaths.recordsDirectory(
                persistence: persistence,
                identity: identity
            )
            var acceptedUpsertPaths: Set<String> = []
            var staleUpsertPaths: Set<String> = []
            var needsFullRecord: Set<String> = []
            // The lock already created the private root. Create each remaining directory once.
            if !mergedFiles.isEmpty || !batch.upserts.isEmpty {
                try Self.createPrivateDirectory(identityDirectory)
                try Self.createPrivateDirectory(recordsDirectory)
                for (path, upsert) in batch.upserts {
                    do {
                        guard try Self.sourceMatches(path: path, metadata: upsert.metadata) else {
                            staleUpsertPaths.insert(path)
                            continue
                        }
                    } catch {
                        // Keep this parse pending for a retry without delaying unrelated files.
                        AppLog.warn(.cache, "\(persistence.namespace) could not check a log before writing: \(error.localizedDescription)")
                        continue
                    }
                    let metadata = upsert.metadata
                    if metadata.hasTail {
                        let baseURL = recordsDirectory.appendingPathComponent(metadata.recordFileName)
                        guard mergedFiles[path]?.base == metadata.base,
                              FileManager.default.fileExists(atPath: baseURL.path) else {
                            needsFullRecord.insert(path)
                            continue
                        }
                    } else if mergedFiles[path]?.hasTail == true {
                        obsolete.insert(metadata.tailName)
                    }
                    try Self.writePrivate(
                        upsert.recordData, to: recordsDirectory.appendingPathComponent(metadata.outputName)
                    )
                    mergedFiles[path] = upsert.metadata
                    acceptedUpsertPaths.insert(path)
                }
            }

            let now = Date()
            let reconcile = lastReconciliation.map { now.timeIntervalSince($0) >= 86_400 || now < $0 } ?? true
            if let current, !reconcile, acceptedUpsertPaths.isEmpty, obsolete.isEmpty {
                return JSONLScanCacheCommitResult(
                    manifest: current, acceptedUpsertPaths: [], staleUpsertPaths: staleUpsertPaths,
                    needsFullRecord: needsFullRecord
                )
            }
            let manifest = JSONLScanCacheManifest(
                formatVersion: JSONLScanCachePaths.formatVersion,
                schemaVersion: persistence.schemaVersion,
                identity: identity,
                generatedAt: now,
                lastReconciliation: reconcile ? now : lastReconciliation,
                files: mergedFiles
            )
            let result = JSONLScanCacheCommitResult(
                manifest: manifest, acceptedUpsertPaths: acceptedUpsertPaths,
                staleUpsertPaths: staleUpsertPaths, needsFullRecord: needsFullRecord
            )
            if mergedFiles.isEmpty {
                if FileManager.default.fileExists(atPath: identityDirectory.path) {
                    try FileManager.default.removeItem(at: identityDirectory)
                }
                return result
            }

            // Publish metadata last. A reader either sees the complete old generation or complete new one.
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try Self.writePrivate(try encoder.encode(manifest), to: manifestURL)

            // Prune after publication, still holding the writer lock. Usually there are no removals.
            // A daily sweep also catches records orphaned by an interrupted write.
            if reconcile {
                let names = try FileManager.default.contentsOfDirectory(atPath: recordsDirectory.path)
                obsolete.formUnion(names.filter { $0.hasSuffix(".plist") && !$0.hasPrefix(".") })
            }
            if !obsolete.isEmpty {
                for file in mergedFiles.values {
                    obsolete.remove(file.recordFileName)
                    if file.hasTail { obsolete.remove(file.tailName) }
                }
                for name in obsolete {
                    let url = recordsDirectory.appendingPathComponent(name)
                    do { try FileManager.default.removeItem(at: url) }
                    catch CocoaError.fileNoSuchFile { continue }
                }
            }
            return result
        }
    }

    /// Reads one identity under a shared cross-process lock and marks it recently used before releasing
    /// that lock. A concurrent stale-cache cleanup must then re-check the touched directory and keep it.
    nonisolated func load<Item: Codable & Sendable>(
        persistence: JSONLScanCachePersistence,
        identity: String,
        itemType: Item.Type,
        requestedPaths: Set<String>? = nil,
        since: Date = .distantPast,
        previous: JSONLManifestIndex? = nil
    ) throws -> JSONLScanCacheReadSnapshot<Item>? {
        _ = itemType
        let identityDirectory = JSONLScanCachePaths.identityDirectory(
            persistence: persistence,
            identity: identity
        )
        guard FileManager.default.fileExists(atPath: identityDirectory.path) else { return nil }
        return try Self.withSharedLock(
            at: JSONLScanCachePaths.lockURL(persistence: persistence, identity: identity)
        ) {
            let manifestURL = JSONLScanCachePaths.manifestURL(
                persistence: persistence,
                identity: identity
            )
            let version = JSONLManifestIndex.Version(manifestURL)
            let manifest: JSONLScanCacheManifest
            let candidates: [String: JSONLScanCacheFileMetadata]
            let reused: Bool
            if let previous, let version, previous.version == version, let requestedPaths,
               previous.manifest.identity == identity, previous.manifest.schemaVersion == persistence.schemaVersion {
                manifest = previous.manifest
                candidates = Dictionary(uniqueKeysWithValues: requestedPaths.compactMap { path in
                    manifest.files[path].map { (path, $0) }
                })
                reused = true
            } else {
                let data = try Data(contentsOf: manifestURL, options: .mappedIfSafe)
                manifest = try PropertyListDecoder().decode(JSONLScanCacheManifest.self, from: data)
                candidates = manifest.files
                reused = false
            }
            var files: [String: JSONLScanCachedFile<Item>] = [:]
            var invalidRecords: [String: JSONLScanCacheFileMetadata] = [:]
            var expiredRecords: [String: JSONLScanCacheFileMetadata] = [:]
            var deferredRecords: [String: JSONLScanCacheFileMetadata] = [:]
            if manifest.formatVersion == JSONLScanCachePaths.formatVersion,
               manifest.schemaVersion == persistence.schemaVersion,
               manifest.identity == identity
            {
                files.reserveCapacity(min(requestedPaths?.count ?? .max, manifest.files.count))
                let recordDecoder = PropertyListDecoder()
                for (path, metadata) in candidates {
                    if metadata.mtime < since {
                        expiredRecords[path] = metadata
                        continue
                    }
                    guard requestedPaths?.contains(path) != false else {
                        deferredRecords[path] = metadata
                        continue
                    }
                    guard metadata.recordFileName == JSONLScanCachePaths.recordFileName(path: path) else {
                        invalidRecords[path] = metadata
                        continue
                    }
                    let directory = JSONLScanCachePaths.recordsDirectory(persistence: persistence, identity: identity)
                    if let file = JSONLScanCachedFile<Item>.load(
                        path: path, metadata: metadata, directory: directory, decoder: recordDecoder
                    ) {
                        files[path] = file
                    } else {
                        invalidRecords[path] = metadata
                    }
                }
            }
            do {
                try FileManager.default.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: identityDirectory.path
                )
            } catch {
                AppLog.warn(
                    .cache,
                    "could not mark \(persistence.namespace) log parse cache as used: \(error.localizedDescription)"
                )
            }
            return JSONLScanCacheReadSnapshot(
                files: files,
                invalidRecords: invalidRecords,
                expiredRecords: expiredRecords,
                deferredRecords: deferredRecords,
                index: JSONLManifestIndex(manifest: manifest, version: version),
                reusedManifest: reused
            )
        }
    }

    /// Removes identity directories that have not been read or written for longer than the retained scan
    /// window. The tiny lock files contain no usage data and intentionally remain: unlinking a lock
    /// file while another process holds its inode would undermine cross-process exclusion.
    func pruneStaleIdentities(
        persistence: JSONLScanCachePersistence,
        before cutoff: Date
    ) {
        let prefix = "\(persistence.namespace)-"
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: persistence.directory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for directory in contents where directory.lastPathComponent.hasPrefix(prefix) {
            guard let values = try? directory.resourceValues(
                forKeys: [.isDirectoryKey, .contentModificationDateKey]
            ),
            values.isDirectory == true,
            let modified = values.contentModificationDate,
            modified < cutoff
            else { continue }

            let lockURL = persistence.directory.appendingPathComponent(".\(directory.lastPathComponent).lock")
            do {
                try Self.withExclusiveLock(at: lockURL, nonblocking: true) {
                    guard let lockedValues = try? directory.resourceValues(
                        forKeys: [.isDirectoryKey, .contentModificationDateKey]
                    ),
                    lockedValues.isDirectory == true,
                    let lockedModified = lockedValues.contentModificationDate,
                    lockedModified < cutoff
                    else { return }
                    try FileManager.default.removeItem(at: directory)
                }
            } catch let error as POSIXError where error.code == .EWOULDBLOCK {
                continue
            } catch {
                AppLog.warn(
                    .cache,
                    "could not prune stale \(persistence.namespace) log parse cache: \(error.localizedDescription)"
                )
            }
        }
    }

    private static func readManifest(at url: URL) -> JSONLScanCacheManifest? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return try? PropertyListDecoder().decode(JSONLScanCacheManifest.self, from: data)
    }

    private static func sourceMatches(
        path: String,
        metadata: JSONLScanCacheFileMetadata
    ) throws -> Bool {
        guard let file = try JSONLScanning.statRegularFile(path: path) else { return false }
        return file.size == metadata.size && file.mtime == metadata.mtime
            && (metadata.version == nil || metadata.version == file.version)
    }

    private static func createPrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func withExclusiveLock<Result>(
        at url: URL,
        nonblocking: Bool = false,
        _ body: () throws -> Result
    ) throws -> Result {
        try withLock(
            at: url,
            operation: LOCK_EX | (nonblocking ? LOCK_NB : 0),
            body
        )
    }

    private static func withSharedLock<Result>(
        at url: URL,
        _ body: () throws -> Result
    ) throws -> Result {
        try withLock(at: url, operation: LOCK_SH, body)
    }

    private static func withLock<Result>(
        at url: URL,
        operation: Int32,
        _ body: () throws -> Result
    ) throws -> Result {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: url.deletingLastPathComponent().path
        )
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer {
            flock(fd, LOCK_UN)
            Darwin.close(fd)
        }
        guard Darwin.fchmod(fd, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        guard flock(fd, operation) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return try body()
    }
}
