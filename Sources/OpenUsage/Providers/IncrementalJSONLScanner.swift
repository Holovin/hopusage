import Foundation

/// A partial read can still yield useful rows, but it cannot prove zero usage.
struct JSONLRead<Item: Sendable>: Sendable {
    // Each array shares storage with a cached file or tail. Combining the events here would
    // copy a whole multi-hour session before the provider can start deduplication or pricing.
    let chunks: [[Item]]
    let hasReadFailures: Bool

    var entries: FlattenSequence<[[Item]]> { chunks.joined() }

    var availableItems: [Item]? {
        if hasReadFailures && entries.isEmpty { return nil }
        return chunks.count == 1 ? chunks[0] : Array(entries)
    }

    func deduplicated(using dedup: (FlattenSequence<[[Item]]>) -> [Item]) -> Self {
        Self(chunks: [dedup(entries)], hasReadFailures: hasReadFailures)
    }

    func history(_ aggregate: (FlattenSequence<[[Item]]>) -> LogUsageScan) -> LogUsageScan {
        var history = aggregate(entries)
        if hasReadFailures { history.hasReadFailures = true }
        return history
    }
}

/// The incremental, off-main-actor scan machinery shared by the Claude, Codex, Copilot, Grok and pi:
/// discover `*.jsonl` files, re-parse only those changed since the last scan (a per-file cache keyed by path +
/// size + mtime + version), and return the parsed chunks in file order. Each provider supplies its own
/// file discovery, per-file parser, and post-parse dedup/aggregation; this owns the cache, the parallel
/// parse, the mtime-window skip, and (via `JSONLScanning`) the jsonl enumeration so that scaffolding
/// isn't copied per provider.
///
/// An actor so the parse cache persists across the ~5-minute provider refreshes while staying off the
/// main actor. Provider scanner instances share one actor per parser; `Item` is that parser's row.
actor IncrementalJSONLScanner<Item: Codable & Sendable> {
    private typealias CachedFile = JSONLScanCachedFile<Item>

    private struct IdentityWaiter {
        var id: UUID
        var continuation: CheckedContinuation<Bool, Never>
    }

    /// One in-memory partition per provider/home identity. Provider scanner instances share this actor,
    /// so same-home multi-account cards reuse both memory and disk without letting disjoint homes prune
    /// one another's files.
    private var caches: [String: [String: CachedFile]] = [:]
    private var dirtyUpsertPaths: [String: Set<String>] = [:]
    private var dirtyRemovals: [String: [String: JSONLScanCacheFileMetadata]] = [:]
    private var invalidPersistenceIdentities: Set<String> = []
    // Account cards can request disjoint subsets of the same manifest. Keep just metadata for later cards.
    private var deferredRecords: [String: DeferredJSONLRecords] = [:]
    private var loadedIdentities: Set<String> = []
    private var activeIdentities: Set<String> = []
    private var identityWaiters: [String: [IdentityWaiter]] = [:]
    private var writeTasks: [String: Task<Void, Never>] = [:]
    private var writeGenerations: [String: Int] = [:]
    private let maxConcurrentParses: Int
    private let logTag: String
    private let parsePermitPool: JSONLParsePermitPool
    private let readFailureReporter: UsageLogReadFailureReporter
    private let persistence: JSONLScanCachePersistence?

    init(
        maxConcurrentParses: Int = 8,
        logTag: String = LogTag.refresh.rawValue,
        readFailureWarning: UsageLogReadFailureReporter.Warning? = nil,
        persistence: JSONLScanCachePersistence? = nil
    ) {
        precondition(maxConcurrentParses > 0)
        self.maxConcurrentParses = maxConcurrentParses
        self.logTag = logTag
        self.parsePermitPool = JSONLParsePermitPool(limit: maxConcurrentParses)
        self.readFailureReporter = UsageLogReadFailureReporter(logTag: logTag, warning: readFailureWarning)
        self.persistence = persistence
    }

    private func pruneOnFirstRead(_ persistence: JSONLScanCachePersistence) {
        if loadedIdentities.isEmpty {
            let cutoff = Date().addingTimeInterval(-JSONLScanCachePaths.staleIdentityRetention)
            Task.detached(priority: .utility) {
                await JSONLScanCacheWriter.shared.pruneStaleIdentities(
                    persistence: persistence,
                    before: cutoff
                )
            }
        }
    }

    /// Re-parse the in-window files (reusing the cache on an unchanged path + size + mtime + version), then return
    /// every file's items concatenated in the input order — callers pass a path-sorted list so a
    /// keep-first dedup stays deterministic. Files whose mtime predates `since` are skipped, so a
    /// years-deep tree stays cheap to rescan; an unreadable file is skipped and not cached, so a
    /// transient read failure doesn't stick. `nil` means cancellation or a failed read without rows. A completed scan with
    /// no parsed rows returns `[]`, so callers never mistake cancellation for authoritative empty data.
    func items(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String = "default",
        parse: @Sendable @escaping (Data) -> [Item]?
    ) async -> [Item]? {
        await items(
            from: files,
            since: since,
            cacheIdentity: cacheIdentity,
            initialState: JSONLStatelessParserState(),
            parse: { data, _ in parse(data) }
        )
    }

    /// Stateful parsers keep one independent state per file while the reader delivers bounded batches.
    func items<State: Sendable>(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String = "default",
        initialState: State,
        parse: @Sendable @escaping (Data, inout State) -> [Item]?
    ) async -> [Item]? {
        let strategy: JSONLParseStrategy<Item> = .streamed { file in
            do {
                let streamed = try JSONLStreamingReader.read(
                    path: file.path,
                    initialState: initialState,
                    parse: parse
                )
                guard let items = streamed.items else {
                    return JSONLParseResult(
                        outcome: .skipped,
                        oversizedRecordCount: streamed.oversizedRecordCount
                    )
                }
                return JSONLParseResult(
                    outcome: .replaced(
                        items: items,
                        offset: nil,
                        state: nil,
                        fingerprint: nil
                    ),
                    oversizedRecordCount: streamed.oversizedRecordCount
                )
            } catch {
                return JSONLParseResult(outcome: .unreadable, oversizedRecordCount: 0)
            }
        }
        return await read(
            from: files, since: since, cacheIdentity: cacheIdentity, strategy: strategy
        )?.availableItems
    }

    /// A parser with opaque resumable state reads only complete lines appended after a cached offset.
    func items(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String = "default",
        tailParser: JSONLTailParser<Item>
    ) async -> [Item]? {
        await read(
            from: files, since: since, cacheIdentity: cacheIdentity, tailParser: tailParser
        )?.availableItems
    }

    func read(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String,
        tailParser: JSONLTailParser<Item>
    ) async -> JSONLRead<Item>? {
        await read(from: files, since: since, cacheIdentity: cacheIdentity, strategy: .tail(tailParser))
    }

    private func read(
        from files: [JSONLScanning.DiscoveredFile],
        since: Date,
        cacheIdentity: String,
        strategy: JSONLParseStrategy<Item>
    ) async -> JSONLRead<Item>? {
        precondition(!cacheIdentity.isEmpty)
        guard await acquire(cacheIdentity) else { return nil }
        defer { release(cacheIdentity) }
        guard !Task.isCancelled else { return nil }

        await loadCacheIfNeeded(identity: cacheIdentity, files: files, since: since)
        guard !Task.isCancelled else { return nil }
        let currentCache = caches[cacheIdentity] ?? [:]
        let allowsResume: Bool
        if case .tail = strategy { allowsResume = true } else { allowsResume = false }
        var plan = JSONLScanPlan(files: files, since: since, currentCache: currentCache, allowsResume: allowsResume)
        let parseResults = await JSONLScanParseWorker.parseFiles(
            plan.toParse,
            maxConcurrentParses: maxConcurrentParses,
            permitPool: parsePermitPool,
            strategy: strategy
        )
        guard !Task.isCancelled else { return nil }
        let oversizedRecordCount = parseResults.reduce(0) { $0 + $1.oversizedRecordCount }
        if oversizedRecordCount > 0 {
            AppLog.warn(
                logTag,
                "Skipped \(oversizedRecordCount) oversized local usage log records "
                    + "(maximum \(JSONLStreamingReader.maximumRecordBytes) bytes); spend may be incomplete"
            )
        }
        let checkedPaths = Set(parseResults.lazy.map(\.file.path))
        let unreadablePaths = Set(
            parseResults.lazy.filter {
                if case .unreadable = $0.outcome { return true }
                return false
            }.map(\.file.path)
        )
        await readFailureReporter.update(checkedPaths: checkedPaths, failingPaths: unreadablePaths)
        guard !Task.isCancelled else { return nil }
        var parsedPaths: Set<String> = []
        for result in parseResults {
            let file = result.file
            switch result.outcome {
            case .replaced(let items, let offset, let state, let fingerprint):
                plan.nextCache[file.path] = CachedFile(
                    size: file.size,
                    mtime: file.mtime,
                    version: file.version,
                    items: items,
                    parsedOffset: offset,
                    resumeState: state,
                    tailFingerprint: fingerprint
                )
                parsedPaths.insert(file.path)
            case .appended(let newItems, let offset, let state, let fingerprint):
                guard let original = currentCache[file.path] else { preconditionFailure("Missing resume source") }
                plan.nextCache[file.path] = original.appending(
                    newItems, file: file, offset: offset, state: state, fingerprint: fingerprint,
                    saved: dirtyUpsertPaths[cacheIdentity]?.contains(file.path) != true
                )
                parsedPaths.insert(file.path)
            case .skipped, .unreadable:
                break
            }
        }
        caches[cacheIdentity] = plan.nextCache
        if persistence != nil {
            for path in plan.evictedPaths where plan.nextCache[path] == nil {
                guard let cached = currentCache[path] else { continue }
                // Pruning can overtake a debounced insert. Never request an upsert for an absent
                // record. The conditional removal still protects a newer app/CLI generation.
                dirtyUpsertPaths[cacheIdentity]?.remove(path)
                dirtyRemovals[cacheIdentity, default: [:]][path] = cached.metadata(path: path)
            }
            dirtyUpsertPaths[cacheIdentity, default: []].formUnion(parsedPaths)
            if dirtyUpsertPaths[cacheIdentity]?.isEmpty == false
                || dirtyRemovals[cacheIdentity]?.isEmpty == false
                || invalidPersistenceIdentities.contains(cacheIdentity)
            {
                scheduleWrite(identity: cacheIdentity)
            }
        }

        var chunks: [[Item]] = []
        chunks.reserveCapacity(files.count)
        for file in files {
            guard let cached = plan.nextCache[file.path] else { continue }
            if let prefix = cached.prefix { chunks.append(prefix.items) }
            if !cached.items.isEmpty { chunks.append(cached.items) }
        }
        return Task.isCancelled ? nil : JSONLRead(chunks: chunks, hasReadFailures: !unreadablePaths.isEmpty)
    }

    /// Wait for the real debounced tasks rather than bypassing them. Tests configure a tiny debounce,
    /// then use this to prove ordinary scans actually schedule and finish persistence.
    func waitForPendingWritesForTesting() async {
        for task in Array(writeTasks.values) {
            await task.value
        }
    }

    /// Commits the latest snapshots immediately. One-shot processes call this before exiting; the
    /// long-lived app keeps the ordinary debounced path so refresh latency is unaffected.
    func flushPendingWrites() async {
        var identities = Set(writeTasks.keys)
        identities.formUnion(dirtyUpsertPaths.compactMap { $0.value.isEmpty ? nil : $0.key })
        identities.formUnion(dirtyRemovals.compactMap { $0.value.isEmpty ? nil : $0.key })
        identities.formUnion(invalidPersistenceIdentities)
        for identity in identities {
            writeTasks[identity]?.cancel()
            writeTasks[identity] = nil
            // Supersede an encoding or writer operation already in flight. Its generation guards then
            // leave the dirty state for this explicit drain to commit instead of racing to clear it.
            let generation = writeGenerations[identity, default: 0] + 1
            writeGenerations[identity] = generation
            await persistCache(identity: identity, generation: generation)
        }
    }

    func cacheRecordURLForTesting(identity: String, filePath: String) -> URL? {
        guard let persistence else { return nil }
        return JSONLScanCachePaths.recordURL(
            persistence: persistence,
            identity: identity,
            fileName: JSONLScanCachePaths.recordFileName(path: filePath)
        )
    }

    func pendingUpsertCountForTesting(identity: String) -> Int {
        dirtyUpsertPaths[identity]?.count ?? 0
    }

    func queuedScanCountForTesting(identity: String) -> Int {
        identityWaiters[identity]?.count ?? 0
    }

    // MARK: - Same-identity scan serialization

    /// Actors are reentrant at `await parseFiles`; without this gate two cards launched together can
    /// cold-parse the same home concurrently and then race to replace its cache. Different identities
    /// remain independent, while matching ones queue behind the first parse and immediately hit cache.
    private func acquire(_ identity: String) async -> Bool {
        guard activeIdentities.contains(identity) else {
            activeIdentities.insert(identity)
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    identityWaiters[identity, default: []].append(
                        IdentityWaiter(id: waiterID, continuation: continuation)
                    )
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(identity: identity, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(identity: String, waiterID: UUID) {
        guard var waiters = identityWaiters[identity],
              let index = waiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let waiter = waiters.remove(at: index)
        identityWaiters[identity] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(returning: false)
    }

    private func release(_ identity: String) {
        guard var waiters = identityWaiters[identity], !waiters.isEmpty else {
            activeIdentities.remove(identity)
            identityWaiters[identity] = nil
            return
        }
        let next = waiters.removeFirst()
        identityWaiters[identity] = waiters.isEmpty ? nil : waiters
        next.continuation.resume(returning: true)
    }

    // MARK: - Persistence

    private func loadCacheIfNeeded(
        identity: String, files: [JSONLScanning.DiscoveredFile], since: Date
    ) async {
        guard let persistence else { return }
        pruneOnFirstRead(persistence)
        let first = loadedIdentities.insert(identity).inserted
        let previous = deferredRecords[identity]?.index
        let requested: Set<String>
        if first {
            requested = Set(files.lazy.filter { $0.mtime >= since }.map(\.path))
        } else {
            guard let paths = deferredRecords[identity]?.take(
                files, since: since, removals: &dirtyRemovals[identity, default: [:]]
            ) else { return }
            if deferredRecords[identity]?.remaining.isEmpty == true { deferredRecords[identity] = nil }
            guard !paths.isEmpty else { return }
            requested = paths
        }
        do {
            // Detached, so another home's scan isn't held up and a cancelled scan still keeps the result.
            let loaded = try await Task.detached(priority: .utility) {
                try JSONLScanCacheWriter.shared.load(
                    persistence: persistence, identity: identity, itemType: Item.self,
                    requestedPaths: requested, since: since, previous: previous
                )
            }.value
            guard let snapshot = loaded else { return }
            let manifest = snapshot.manifest
            guard manifest.formatVersion == JSONLScanCachePaths.formatVersion,
                  manifest.schemaVersion == persistence.schemaVersion,
                  manifest.identity == identity
            else {
                AppLog.info(.cache, "\(persistence.namespace) log parse cache schema changed; rebuilding")
                invalidPersistenceIdentities.insert(identity)
                return
            }
            if first { caches[identity] = snapshot.files }
            else { caches[identity, default: [:]].merge(snapshot.files) { current, _ in current } }
            if !snapshot.reusedManifest {
                var paths = Set(snapshot.deferredRecords.keys)
                if let loaded = caches[identity] { paths.subtract(loaded.keys) }
                deferredRecords[identity] = paths.isEmpty ? nil : DeferredJSONLRecords(
                    index: snapshot.index, remaining: paths, cutoff: since
                )
            }
            dirtyRemovals[identity, default: [:]].merge(snapshot.expiredRecords) { _, new in new }
            dirtyRemovals[identity, default: [:]].merge(snapshot.invalidRecords) { _, new in new }
            if !snapshot.invalidRecords.isEmpty {
                AppLog.warn(
                    .cache,
                    "\(persistence.namespace) log parse cache has \(snapshot.invalidRecords.count) unreadable file records; reparsing"
                )
            }
            AppLog.debug(
                .cache,
                "loaded \(snapshot.files.count) \(persistence.namespace) log files from parse cache"
            )
        } catch {
            invalidPersistenceIdentities.insert(identity)
            AppLog.warn(
                .cache,
                "\(persistence.namespace) log parse cache unreadable; rebuilding: \(error.localizedDescription)"
            )
        }
    }

    private func scheduleWrite(identity: String) {
        guard let persistence else { return }
        PendingJSONLWrites.current?.register(self)
        let generation = writeGenerations[identity, default: 0] + 1
        writeGenerations[identity] = generation
        writeTasks[identity]?.cancel()
        writeTasks[identity] = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: persistence.writeDebounce)
            } catch {
                await self.finishWriteTask(identity: identity, generation: generation)
                return
            }
            guard !Task.isCancelled else { return }
            await self.persistCache(identity: identity, generation: generation)
            await self.finishWriteTask(identity: identity, generation: generation)
        }
    }

    private func finishWriteTask(identity: String, generation: Int) {
        guard writeGenerations[identity] == generation else { return }
        writeTasks[identity] = nil
    }

    private func persistCache(identity: String, generation: Int) async {
        guard let persistence,
              writeGenerations[identity] == generation,
              let files = caches[identity]
        else { return }

        let pathsToWrite = dirtyUpsertPaths[identity, default: []]
        let removalSnapshot = dirtyRemovals[identity, default: [:]]
        do {
            let upserts = try await JSONLScanCacheUpsert.encodeChanged(paths: pathsToWrite, files: files)
            guard !Task.isCancelled, writeGenerations[identity] == generation else { return }
            let result = try await JSONLScanCacheWriter.shared.commit(
                JSONLScanCacheWriteBatch(
                    persistence: persistence,
                    identity: identity,
                    upserts: upserts,
                    removals: removalSnapshot
                )
            )
            guard writeGenerations[identity] == generation else { return }
            dirtyUpsertPaths[identity, default: []].subtract(result.acceptedUpsertPaths)
            dirtyUpsertPaths[identity, default: []].subtract(result.staleUpsertPaths)
            for path in removalSnapshot.keys {
                dirtyRemovals[identity]?[path] = nil
            }
            invalidPersistenceIdentities.remove(identity)
            if !result.needsFullRecord.isEmpty {
                // A competing writer replaced our base. Retry once with standalone records.
                for path in result.needsFullRecord { caches[identity]?[path]?.compact() }
                await persistCache(identity: identity, generation: generation)
            }
            AppLog.debug(
                .cache,
                "persisted \(result.acceptedUpsertPaths.count) changed / \(result.manifest.files.count) retained \(persistence.namespace) log files"
            )
        } catch is CancellationError {
            return
        } catch {
            AppLog.warn(
                .cache,
                "could not persist \(persistence.namespace) log parse cache: \(error.localizedDescription)"
            )
        }
    }
}
