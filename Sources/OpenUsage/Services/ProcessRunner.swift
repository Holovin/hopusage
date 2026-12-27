import Foundation
import Darwin

struct ProcessResult: Sendable, Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String

    var succeeded: Bool { exitCode == 0 }
}

protocol ProcessRunning: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult

    /// Same as `run`, writing `standardInput` to the child's stdin and then closing it. Secrets go
    /// here, never into `arguments`: argv is readable by every local process through `ps`.
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        standardInput: Data?
    ) throws -> ProcessResult
}

extension ProcessRunning {
    /// Runners that never take input (most test doubles) only implement the stdin-less form.
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        standardInput: Data?
    ) throws -> ProcessResult {
        try run(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
    }
}

struct SystemProcessRunner: ProcessRunning {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        try run(executable: executable, arguments: arguments, environment: environment, timeout: timeout, standardInput: nil)
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval,
        standardInput: Data?
    ) throws -> ProcessResult {
        let process = Process()
        if executable.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }

        // Debug-only, basename + arg count only: arg *values* can carry paths/identifiers, so they
        // are never logged here.
        AppLog.debug(.subprocess, "launch \((executable as NSString).lastPathComponent) (\(arguments.count) args)")

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdinPipe = standardInput.map { _ in Pipe() }
        // No input: give the child /dev/null rather than this process's stdin.
        process.standardInput = stdinPipe ?? FileHandle.nullDevice

        // Drain both pipes on background queues, started BEFORE the child runs. A child that writes
        // more than the OS pipe buffer (~64KB) would otherwise block on write, never exit, and trip the
        // timeout below — reading only after exit deadlocks. (`ps -ax -o command=` alone is ~240KB.)
        let drained = DispatchGroup()
        let stdoutDrain = PipeDrain(stdoutPipe.fileHandleForReading.fileDescriptor)
        let stderrDrain = PipeDrain(stderrPipe.fileHandleForReading.fileDescriptor)
        stdoutDrain.start(on: Self.makeDrainQueue(isStdout: true), group: drained)
        stderrDrain.start(on: Self.makeDrainQueue(isStdout: false), group: drained)
        // The readers must finish before the pipes (and their descriptors) can be released.
        defer {
            stdoutDrain.cancel()
            stderrDrain.cancel()
            drained.wait()
        }
        let deadline = DispatchTime.now() + timeout

        // One kernel-level wait instead of a 50ms poll loop: the termination handler signals
        // (registered before `run()` so an instantly-exiting child can't race it), and `wait` blocks
        // this thread until exit or the deadline. A semaphore, not a group: when `run()` throws the
        // handler never fires, and a semaphore has no `enter()` left unbalanced.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        try process.run()
        if let stdinPipe, let standardInput {
            // Small payloads (a SQL statement, one security command) fit the pipe buffer; write on a
            // background queue anyway so a child that never reads cannot block this thread.
            let writer = FileHandleBox(stdinPipe.fileHandleForWriting)
            DispatchQueue(label: "com.openusage.process-stdin", qos: .utility).async {
                try? writer.handle.write(contentsOf: standardInput)
                try? writer.handle.close()
            }
        }

        if exited.wait(timeout: deadline) == .timedOut {
            terminateProcessTree(rootPID: process.processIdentifier)
            process.terminate()
            _ = exited.wait(timeout: .now() + 0.1)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            throw ProcessRunnerError.timedOut(executable: executable, timeout: timeout)
        }

        process.waitUntilExit()
        // Once the child exits its pipes normally reach EOF at once. A descendant it left running
        // (a daemon it spawned) can inherit them and hold them open indefinitely, so reading is bounded
        // too: by the call's deadline, and by a short grace after exit. Whatever was read is returned.
        let drainDeadline = min(deadline, DispatchTime.now() + Self.postExitDrainGrace)
        if drained.wait(timeout: drainDeadline) == .timedOut {
            AppLog.warn(.subprocess, "\((executable as NSString).lastPathComponent) exited but a child process kept its output open; using the output read so far")
        }
        stdoutDrain.cancel()
        stderrDrain.cancel()
        drained.wait()
        AppLog.debug(.subprocess, "exit \(process.terminationStatus)")
        return ProcessResult(exitCode: process.terminationStatus, stdout: stdoutDrain.string, stderr: stderrDrain.string)
    }

    /// How long to keep reading after the child exited before assuming a descendant holds its pipes.
    static let postExitDrainGrace: TimeInterval = 1

    // A blocking caller can occupy the shared utility pool while waiting for these reads.
    // Private serial queues can make progress independently of that constrained pool. Each pipe
    // needs its own queue: sharing one would block stderr behind stdout waiting for EOF.
    static func makeDrainQueue(isStdout: Bool) -> DispatchQueue {
        let stream = isStdout ? "stdout" : "stderr"
        return DispatchQueue(label: "com.openusage.process-drain.\(stream)", qos: .utility)
    }

    private func terminateProcessTree(rootPID: Int32) {
        let children = childPIDs(of: rootPID)
        for child in children {
            terminateProcessTree(rootPID: child)
        }
        kill(rootPID, SIGTERM)
        for child in children {
            kill(child, SIGKILL)
        }
    }

    private func childPIDs(of pid: Int32) -> [Int32] {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = Pipe()
        do {
            try pgrep.run()
            pgrep.waitUntilExit()
        } catch {
            return []
        }

        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

enum ProcessRunnerError: Error, LocalizedError, Equatable {
    case timedOut(executable: String, timeout: TimeInterval)

    var errorDescription: String? {
        switch self {
        case .timedOut(let executable, let timeout):
            return "\(executable) timed out after \(Int(timeout))s."
        }
    }
}

/// Passes a non-Sendable `FileHandle` into the background drain closure under Swift 6 strict
/// concurrency. The handle is read by exactly one queue, so the unchecked conformance is sound.
private final class FileHandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

/// Reads one pipe on its own queue until EOF or `cancel()`, so the caller can stop waiting for a pipe
/// a stray descendant holds open and the reading thread still ends. `poll` with a short timeout keeps
/// the loop responsive to cancellation without busy-waiting; data read so far is always available.
private final class PipeDrain: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var data = Data()
    private var cancelled = false

    init(_ fd: Int32) { self.fd = fd }

    func start(on queue: DispatchQueue, group: DispatchGroup) {
        group.enter()
        queue.async { [self] in
            defer { group.leave() }
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while !isCancelled {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 100)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if ready == 0 { continue }
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    append(buffer[0..<count])
                } else if count == 0 {
                    return // EOF
                } else if errno != EINTR && errno != EAGAIN {
                    return
                }
            }
        }
    }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }

    var string: String { lock.lock(); defer { lock.unlock() }; return String(data: data, encoding: .utf8) ?? "" }

    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    private func append(_ bytes: ArraySlice<UInt8>) { lock.lock(); data.append(contentsOf: bytes); lock.unlock() }
}
