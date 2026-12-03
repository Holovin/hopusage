import XCTest

/// `script/build_and_run.sh` must reject an unknown mode before its first side effect: killing the
/// running dev build, building, or replacing `dist/HopUsage.app`.
final class BuildScriptModeTests: XCTestCase {
    func testUnknownModeExitsTwoBeforeAnySideEffect() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fakeBin = FileManager.default.temporaryDirectory.appendingPathComponent("build-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: fakeBin) }
        let calls = fakeBin.appendingPathComponent("calls.log")
        // Stand-ins that only record they were called; a real side effect never runs.
        for command in ["pkill", "swift", "rm", "codesign", "open"] {
            let url = fakeBin.appendingPathComponent(command)
            try "#!/bin/sh\necho \"\(command) $*\" >> '\(calls.path)'\nexit 1\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent("script/build_and_run.sh").path, "tpyo"]
        process.environment = ["PATH": "\(fakeBin.path):/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: calls.path), (try? String(contentsOf: calls, encoding: .utf8)) ?? "")
    }
}
