import Foundation

/// Disk policy for one JSONL parser. `namespace` identifies the provider/parser; the scanner adds a
/// stable provider/home identity below it. Bump `schemaVersion` whenever the persisted item meaning
/// changes, including changes to nested values such as `TokenBreakdown`.
struct JSONLScanCachePersistence: Sendable {
    var namespace: String
    var schemaVersion: Int
    var directory: URL
    var writeDebounce: Duration

    init(
        namespace: String,
        schemaVersion: Int,
        directory: URL = JSONLScanCachePaths.defaultDirectory,
        writeDebounce: Duration = .seconds(2)
    ) {
        precondition(!namespace.isEmpty)
        precondition(namespace.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" })
        precondition(schemaVersion > 0)
        self.namespace = namespace
        self.schemaVersion = schemaVersion
        self.directory = directory
        self.writeDebounce = writeDebounce
    }
}

struct JSONLScanCacheFileMetadata: Codable, Sendable, Equatable {
    var size: Int
    var mtime: Date
    var version: JSONLScanning.FileVersion?
    var recordFileName: String
    var base: JSONLRecordBase?

    var hasTail: Bool { base.map { $0.size < size } ?? false }
    var tailName: String { recordFileName + ".tail.plist" }
    var outputName: String { hasTail ? tailName : recordFileName }
}

/// Identifies the immutable full record that a bounded append record extends.
struct JSONLRecordBase: Codable, Equatable, Sendable {
    let size: Int
    let mtime: Date
    let fingerprint: Int64
}

struct JSONLScanCacheManifest: Codable, Sendable {
    var formatVersion: Int
    var schemaVersion: Int
    var identity: String
    /// Diagnostic/retention timestamp for the last successful lock-scoped manifest merge.
    var generatedAt: Date
    /// Optional so manifests written by older builds can still be read.
    var lastReconciliation: Date?
    var files: [String: JSONLScanCacheFileMetadata]
}

struct JSONLScanCacheUpsert: Sendable {
    var metadata: JSONLScanCacheFileMetadata
    var recordData: Data
}

struct JSONLScanCacheWriteBatch: Sendable {
    var persistence: JSONLScanCachePersistence
    var identity: String
    /// Only new or changed source paths are present. The writer verifies each path's current stat before
    /// publishing it, so a slow process cannot replace a newer parse of the same source file.
    var upserts: [String: JSONLScanCacheUpsert]
    /// A removal applies only while the on-disk metadata still equals the value this scanner observed.
    /// Paths added or changed by another app/CLI process are therefore preserved.
    var removals: [String: JSONLScanCacheFileMetadata]
}

struct JSONLScanCacheCommitResult: Sendable {
    var manifest: JSONLScanCacheManifest
    var acceptedUpsertPaths: Set<String>
    /// Stat succeeded with different metadata, or the source vanished. Retrying that parse cannot help.
    var staleUpsertPaths: Set<String> = []
    var needsFullRecord: Set<String> = []
}

struct JSONLScanCacheRecord<Item: Codable & Sendable>: Codable, Sendable {
    var path: String
    var size: Int
    var mtime: Date
    var version: JSONLScanning.FileVersion?
    var items: [Item]
    /// Byte offset just past the last parsed newline, when append-only resume is safe.
    var parsedOffset: Int? = nil
    /// Opaque provider parser state at `parsedOffset`.
    var resumeState: Data? = nil
    /// Fingerprint of every byte through `parsedOffset`.
    var tailFingerprint: Int64? = nil
}

struct JSONLScanCachedFile<Item: Codable & Sendable>: Sendable {
    /// When present, items holds only events added after this base. Both arrays are immutable
    /// between scans so encoding a changed tail never copies the growing prefix.
    var prefix: (record: JSONLRecordBase, items: [Item])?
    var size: Int
    var mtime: Date
    var version: JSONLScanning.FileVersion?
    var items: [Item]
    var parsedOffset: Int? = nil
    var resumeState: Data? = nil
    var tailFingerprint: Int64? = nil
}

struct JSONLScanCacheReadSnapshot<Item: Codable & Sendable>: Sendable {
    var manifest: JSONLScanCacheManifest { index.manifest }
    var files: [String: JSONLScanCachedFile<Item>]
    var invalidRecords: [String: JSONLScanCacheFileMetadata]
    var expiredRecords: [String: JSONLScanCacheFileMetadata]
    var deferredRecords: [String: JSONLScanCacheFileMetadata]
    var index: JSONLManifestIndex
    var reusedManifest: Bool
}

/// The writer publishes manifests by atomic replacement. Compare the file identity and metadata
/// under the shared lock before reusing a previously decoded manifest.
struct JSONLManifestIndex: Sendable {
    let manifest: JSONLScanCacheManifest
    let version: Version?

    struct Version: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let device = attrs[.systemNumber] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber,
                  let size = attrs[.size] as? NSNumber, let modified = attrs[.modificationDate] as? Date else { return nil }
            self.device = device.uint64Value
            self.inode = inode.uint64Value
            self.size = size.uint64Value
            self.modified = modified
        }
    }
}

struct DeferredJSONLRecords: Sendable {
    let index: JSONLManifestIndex
    var remaining: Set<String>
    var cutoff: Date

    mutating func take(
        _ files: [JSONLScanning.DiscoveredFile], since: Date,
        removals: inout [String: JSONLScanCacheFileMetadata]
    ) -> Set<String> {
        if since > cutoff {
            for path in remaining {
                guard let metadata = index.manifest.files[path], metadata.mtime < since else { continue }
                removals[path] = metadata
                remaining.remove(path)
            }
            cutoff = since
        }
        var result = Set<String>()
        for file in files where file.mtime >= since && remaining.remove(file.path) != nil {
            result.insert(file.path)
        }
        return result
    }
}

enum JSONLScanCachePaths {
    static let formatVersion = 2
    static let staleIdentityRetention: TimeInterval = 35 * 86_400

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HopUsage/log-scan-cache", isDirectory: true)
    }

    static func identityDirectory(
        persistence: JSONLScanCachePersistence,
        identity: String
    ) -> URL {
        persistence.directory.appendingPathComponent(
            "\(persistence.namespace)-\(stableFingerprint(identity))",
            isDirectory: true
        )
    }

    static func manifestURL(persistence: JSONLScanCachePersistence, identity: String) -> URL {
        identityDirectory(persistence: persistence, identity: identity)
            .appendingPathComponent("manifest.plist")
    }

    static func recordsDirectory(persistence: JSONLScanCachePersistence, identity: String) -> URL {
        identityDirectory(persistence: persistence, identity: identity)
            .appendingPathComponent("files", isDirectory: true)
    }

    static func recordFileName(path: String) -> String {
        "\(stableFingerprint(path)).plist"
    }

    static func recordURL(
        persistence: JSONLScanCachePersistence,
        identity: String,
        fileName: String
    ) -> URL {
        recordsDirectory(persistence: persistence, identity: identity)
            .appendingPathComponent(fileName)
    }

    static func lockURL(persistence: JSONLScanCachePersistence, identity: String) -> URL {
        let directoryName = identityDirectory(persistence: persistence, identity: identity).lastPathComponent
        return persistence.directory.appendingPathComponent(".\(directoryName).lock")
    }

    /// Swift's `Hasher` is randomized per process; FNV-1a gives stable compact names across launches.
    /// Manifests/records also carry and validate the unhashed identity/path, so a theoretical collision
    /// causes a safe reparse instead of serving another source's items.
    static func stableFingerprint(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }
}
