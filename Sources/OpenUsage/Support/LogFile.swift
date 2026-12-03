import Darwin
import Foundation
import os

/// Resolves the log file URL and owns a serial, lock-guarded `FileHandle` appender with single-archive
/// rotation. `@unchecked Sendable` because all mutable state is guarded by an internal `NSLock`, so it
/// can be written to from any isolation (the `Sendable` provider structs, the `@MainActor` UI, etc.) —
/// the `nonisolated`-static-`Logger` precedent in `LocalUsageServer`, plus the lock for the handle.
///
/// Rotation matches the Tauri cap (`.max_file_size(10_000_000)`): when a write would exceed 10 MB the
/// current file becomes `OpenUsage.1.log` and a fresh `OpenUsage.log` opens — bounding disk to ~20 MB
/// while keeping one archive of recent history for user-submitted reports (a deliberate, minor
/// improvement over Tauri's KeepOne, which discards all history). On launch an already-oversize file is
/// rotated once before the first write. If opening/rotating fails the sink fails loudly to `os.Logger`
/// at error and disables itself for the session — never crashes, never silently spins.
final class LogFile: @unchecked Sendable {
    /// The shared production sink. Other code logs through `AppLog`, which writes here. Resolves
    /// `~/Library/Logs/OpenUsage/OpenUsage.log` via `FileManager`, never hardcoded from `$HOME`; the
    /// `Logs/OpenUsage` subfolder is a literal (not bundle-id-keyed), so the dev and release builds
    /// agree on the same file — acceptable since they are separate builds.
    static let shared = LogFile(directory: defaultDirectory(), fileName: "HopUsage.log")

    /// The advertised log path (logged at startup, copied/revealed from Settings). Derived from the
    /// shared sink so the path shown to the user always equals where logs are actually written.
    static let url: URL = shared.fileURL

    static let defaultMaxBytes = 10_000_000

    /// Where this sink actually writes. Exposed (read-only) so `url` can derive the advertised path
    /// from the single source of truth rather than recomputing it.
    let fileURL: URL
    private let archiveURL: URL
    private let lockURL: URL
    private let directory: URL
    private let maxBytes: Int
    private let fallbackLogger = Logger(subsystem: "OpenUsage", category: "logfile")

    // The app and the `hopusage` CLI each own a `LogFile` on the same path. `lock` serializes this
    // process's threads; `flock` on `lockFD` serializes the processes, so a rotation never lands in
    // the middle of another writer's append. Writes use O_APPEND, so each lands at the real end of
    // the file rather than at a per-process offset that would overwrite the other writer's lines.
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var lockFD: Int32 = -1
    private var disabled = false
    private var opened = false

    /// - Parameters:
    ///   - directory: the folder the log file lives in (created on open if missing).
    ///   - fileName: the log file name (the archive appends `.1` before the extension).
    ///   - maxBytes: rotation cap; defaults to the 10 MB Tauri cap.
    init(directory: URL, fileName: String, maxBytes: Int = defaultMaxBytes) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(fileName)
        self.maxBytes = maxBytes
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let archiveName = ext.isEmpty ? "\(base).1" : "\(base).1.\(ext)"
        self.archiveURL = directory.appendingPathComponent(archiveName)
        self.lockURL = directory.appendingPathComponent(".\(fileName).lock")
    }

    static func defaultDirectory() -> URL {
        // `.first` with a fallback rather than `[0]`: the lookup effectively always resolves on stock
        // macOS, but a force-index would crash the app at launch (this runs during `bootstrap()`) if it
        // ever returned empty in an unusual container. A non-ideal-but-valid directory keeps the app alive.
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return library.appendingPathComponent("Logs/HopUsage", isDirectory: true)
    }

    /// Create the directory and file, seed the in-memory size from disk, and perform the launch-time
    /// trim (rotate once if an already-oversize file is left over from a long-dead session). Idempotent.
    func open() {
        lock.lock()
        defer { lock.unlock() }
        guard !opened else { return }
        opened = true
        do {
            try openLocked()
        } catch {
            failLocked("open failed: \(error.localizedDescription)")
        }
    }

    /// Append one already-formatted line (a newline is added). Rotates first if the line would push the
    /// file past the cap. No-op once the sink is disabled.
    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !disabled else { return }
        if !opened {
            opened = true
            do {
                try openLocked()
            } catch {
                failLocked("open failed: \(error.localizedDescription)")
                return
            }
        }
        guard fd >= 0 else { return }

        let data = Data("\(line)\n".utf8)
        do {
            try withProcessLock {
                // Another writer may have rotated: the path then names a new file, not ours.
                if !pathIsOpenFile() { try reopenLocked() }
                if try currentSize() + data.count > maxBytes { try rotateLocked() }
                try writeAll(data)
            }
        } catch {
            failLocked("write failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Locked internals (caller holds `lock`)

    private struct POSIXFailure: LocalizedError {
        let operation: String
        let code: Int32
        var errorDescription: String? { "\(operation): \(String(cString: strerror(code)))" }
    }

    private func openLocked() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard lockFD >= 0 else { throw POSIXFailure(operation: "open lock", code: errno) }
        try withProcessLock {
            try reopenLocked()
            // Launch-time trim: a leftover oversize file is rotated once before the first write.
            if try currentSize() > maxBytes { try rotateLocked() }
        }
    }

    private func withProcessLock(_ body: () throws -> Void) throws {
        while flock(lockFD, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXFailure(operation: "lock", code: errno) }
        }
        defer { flock(lockFD, LOCK_UN) }
        try body()
    }

    private func reopenLocked() throws {
        if fd >= 0 { Darwin.close(fd) }
        fd = Darwin.open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXFailure(operation: "open", code: errno) }
    }

    private func pathIsOpenFile() -> Bool {
        var open = stat()
        var onDisk = stat()
        guard fstat(fd, &open) == 0, stat(fileURL.path, &onDisk) == 0 else { return false }
        return open.st_dev == onDisk.st_dev && open.st_ino == onDisk.st_ino
    }

    private func currentSize() throws -> Int {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXFailure(operation: "stat", code: errno) }
        return Int(info.st_size)
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXFailure(operation: "write", code: errno)
                }
                offset += written
            }
        }
    }

    /// Caller holds the process lock, so no other writer appends between the rename and the reopen.
    private func rotateLocked() throws {
        if FileManager.default.fileExists(atPath: archiveURL.path) {
            try FileManager.default.removeItem(at: archiveURL)
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.moveItem(at: fileURL, to: archiveURL)
        }
        try reopenLocked()
    }

    private func failLocked(_ message: String) {
        fallbackLogger.error("File log sink disabled: \(message, privacy: .public)")
        if fd >= 0 { Darwin.close(fd) }
        if lockFD >= 0 { Darwin.close(lockFD) }
        fd = -1
        lockFD = -1
        disabled = true
    }
}
