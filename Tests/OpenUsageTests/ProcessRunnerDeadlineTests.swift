import XCTest
@testable import OpenUsage

/// The deadline covers the whole call: the child's exit and draining both pipes. A detached
/// grandchild that inherits the pipes must not keep the caller waiting after the child exits.
final class ProcessRunnerDeadlineTests: XCTestCase {
    private func runOffThread(
        timeout: TimeInterval, script: String
    ) -> (result: Result<ProcessResult, Error>?, elapsed: TimeInterval) {
        let box = ResultBox()
        let finished = expectation(description: "runner returned")
        let start = Date()
        Thread.detachNewThread {
            let result = Result {
                try SystemProcessRunner().run(executable: "/bin/sh", arguments: ["-c", script], environment: [:], timeout: timeout)
            }
            box.set(result)
            finished.fulfill()
        }
        wait(for: [finished], timeout: timeout + 6)
        return (box.get(), Date().timeIntervalSince(start))
    }

    func testReturnsOutputAlreadyReadWhenADetachedChildKeepsThePipesOpen() throws {
        // The shell prints, starts a background sleeper that inherits stdout/stderr, and exits at once.
        let run = runOffThread(timeout: 20, script: "echo ready; echo warn >&2; sleep 8 & exit 0")

        let result = try XCTUnwrap(run.result).get()
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, "ready\n")
        XCTAssertEqual(result.stderr, "warn\n")
        XCTAssertLessThan(run.elapsed, 5, "the caller must not wait for the detached child")
    }

    func testDeadlineStillBoundsAChildThatNeverExits() throws {
        let run = runOffThread(timeout: 1, script: "echo started; sleep 8 & sleep 8")

        guard case .failure(let error)? = run.result else { return XCTFail("expected a timeout") }
        XCTAssertEqual(error as? ProcessRunnerError, .timedOut(executable: "/bin/sh", timeout: 1))
        XCTAssertLessThan(run.elapsed, 4)
    }

    func testLargeOutputIsStillReadCompletely() throws {
        let run = runOffThread(timeout: 20, script: "i=0; while [ $i -lt 20000 ]; do echo 0123456789; i=$((i+1)); done")

        let result = try XCTUnwrap(run.result).get()
        XCTAssertEqual(result.stdout.count, 20_000 * 11)
    }

    func testStandardInputReachesTheChild() throws {
        let result = try SystemProcessRunner().run(
            executable: "/bin/cat", arguments: [], environment: [:], timeout: 5, standardInput: Data("piped\n".utf8)
        )
        XCTAssertEqual(result.stdout, "piped\n")
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<ProcessResult, Error>?
    func set(_ value: Result<ProcessResult, Error>) { lock.lock(); self.value = value; lock.unlock() }
    func get() -> Result<ProcessResult, Error>? { lock.lock(); defer { lock.unlock() }; return value }
}
