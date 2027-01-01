import Foundation

/// Decides what to re-read using only discovery metadata. The scanner applies parse results after
/// the asynchronous work completes, so cancellation leaves the prior partition intact.
struct JSONLScanPlan<Item: Codable & Sendable> {
    var nextCache: [String: JSONLScanCachedFile<Item>]
    var evictedPaths: Set<String> = []
    var toParse: [JSONLParseRequest] = []

    init(
        files: [JSONLScanning.DiscoveredFile], since: Date,
        currentCache: [String: JSONLScanCachedFile<Item>], allowsResume: Bool
    ) {
        // Keep other same-parser scans' files in the shared partition until they age out of the window.
        // This lets multi-account cards with disjoint roots share one actor safely; only the current
        // call's input paths are returned below.
        nextCache = currentCache
        for (path, cached) in currentCache where cached.mtime < since {
            nextCache[path] = nil
            evictedPaths.insert(path)
        }
        for file in files {
            guard file.mtime >= since else {
                // A restored archive can move the same path back outside the window.
                if nextCache.removeValue(forKey: file.path) != nil { evictedPaths.insert(file.path) }
                continue
            }
            if let cached = nextCache[file.path], cached.size == file.size,
               cached.mtime == file.mtime, cached.version == file.version {
                continue
            }
            if nextCache.removeValue(forKey: file.path) != nil { evictedPaths.insert(file.path) }
            var resume: JSONLResumeHint?
            if allowsResume,
               let cached = currentCache[file.path],
               cached.version?.inode == file.version?.inode,
               let offset = cached.parsedOffset,
               let fingerprint = cached.tailFingerprint,
               file.size > cached.size,
               offset <= cached.size
            {
                resume = JSONLResumeHint(offset: offset, state: cached.resumeState, fingerprint: fingerprint)
            }
            toParse.append(JSONLParseRequest(file: file, resume: resume))
        }
    }
}
