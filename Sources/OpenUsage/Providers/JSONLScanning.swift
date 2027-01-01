import Darwin
import Foundation

/// The `Item`-independent half of the incremental scan machinery: file discovery and the scan-window
/// lower bound. A non-generic namespace keeps file discovery independent of each provider's parsed
/// row type and lets call sites read `JSONLScanning.sinceDate(...)`.
enum JSONLScanning {
    /// A discovered log file plus the stat fields the parse cache is keyed on.
    struct DiscoveredFile: Equatable, Sendable {
        var path: String
        var size: Int
        var mtime: Date
        var version: FileVersion?
    }

    /// The inode changes on replacement. ctime also changes on in-place rewrites with restored mtime.
    /// No device number: macOS can assign the same volume another one after a reboot, which would
    /// discard the whole saved cache.
    struct FileVersion: Equatable, Sendable, Codable {
        let inode: UInt64
        let changeSeconds: Int
        let changeNanoseconds: Int
    }

    /// Start of the day `daysBack` days before `now` — the lower bound of the scan window.
    static func sinceDate(daysBack: Int, now: Date) -> Date {
        let shifted = Calendar.current.date(byAdding: .day, value: -daysBack, to: now) ?? now
        return Calendar.current.startOfDay(for: shifted)
    }

    /// Every `*.jsonl` regular file under `dir` (recursively), path-sorted so a keep-first dedup is
    /// deterministic. Empty when `dir` can't be enumerated.
    static func jsonlFiles(under dir: URL, named name: String? = nil) -> [DiscoveredFile] {
        jsonlFiles(under: [dir], named: name)
    }

    /// Sort once across roots. Filter ledger names before collecting metadata for unrelated logs.
    static func jsonlFiles(under roots: [URL], named name: String? = nil) -> [DiscoveredFile] {
        var files: [DiscoveredFile] = []
        for root in roots {
            // FileManager.enumerator silently yields nothing when the directory itself is a symlink.
            guard let enumerator = FileManager.default.enumerator(
                at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [], options: []
            ) else { continue }
            for case let url as URL in enumerator {
                guard url.pathExtension == "jsonl", name == nil || name == url.lastPathComponent,
                      let file = regularFile(at: url) else { continue }
                files.append(file)
            }
        }
        files.sort { $0.path < $1.path }
        return files
    }

    static func regularFile(at url: URL) -> DiscoveredFile? {
        try? statRegularFile(path: url.path)
    }

    /// Use one fresh, non-symlink-following stat. URL resource values can be cached across writes.
    /// Writers distinguish disappearing files (stale input) from transient failures (retry).
    static func statRegularFile(path: String) throws -> DiscoveredFile? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        // Subtract the Foundation epoch before adding the fraction so we retain subsecond precision.
        let modified = info.st_mtimespec
        let seconds = Double(modified.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate
        return DiscoveredFile(
            path: path,
            size: Int(info.st_size),
            mtime: Date(timeIntervalSinceReferenceDate: seconds + Double(modified.tv_nsec) / 1e9),
            version: FileVersion(
                inode: info.st_ino,
                changeSeconds: info.st_ctimespec.tv_sec, changeNanoseconds: info.st_ctimespec.tv_nsec
            )
        )
    }
}
