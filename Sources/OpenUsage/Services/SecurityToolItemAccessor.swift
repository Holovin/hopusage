import Foundation
import Security

/// Keychain access through `/usr/bin/security`, for logins whose own tools save them that way.
///
/// Saving new data resets which apps may read an item without asking: only the app that saved it
/// keeps access. Claude Code, gh, Cursor's agent, and Antigravity save through `security`, so
/// OpenUsage reads and saves those logins through it too. The user's Always Allow then survives
/// every renewal, and OpenUsage's saves never lock those tools out of their own logins.
/// The Copilot desktop app's `copilot-cli` item is only read, through `security` too, so an Always
/// Allow is granted to `security` and survives HopUsage updates (ad-hoc builds change signature).
struct SecurityToolItemAccessor: SecurityItemAccessing {
    var processRunner: any ProcessRunning = SystemProcessRunner()

    /// Ending `security` closes the popup it may be showing before the user can choose Always Allow,
    /// so this only guards against a hung process.
    static let popupWait: TimeInterval = 10 * 60

    /// `security -i` reads one command per line and cuts a line at 4095 characters; the rest runs as
    /// a separate command (checked against `/usr/bin/security` with a harmless lookup).
    static let interactiveLineLimit = 4095

    static func maxSavableBytes(service: String, account: String?) -> Int {
        guard let command = saveCommand(service: service, account: account, hex: "") else { return 0 }
        return max(0, (interactiveLineLimit - command.utf8.count) / 2)
    }

    private static func saveCommand(service: String, account: String?, hex: String) -> String? {
        guard let account = quoted(account ?? ""), let service = quoted(service) else { return nil }
        return "add-generic-password -U -a \(account) -s \(service) -X \(hex)"
    }

    static func handles(service: String) -> Bool {
        service.hasPrefix(ClaudeAuthStore.keychainServicePrefix)
            || service.hasSuffix(KeychainICloudDeviceIDStore.serviceSuffix)
            || [
                CopilotAuthStore.ghKeychainService,
                CopilotCLIAuthStore.keychainService,
                CursorAuthStore.keychainAccessTokenService,
                CursorAuthStore.keychainRefreshTokenService,
                AntigravityAuthStore.keychainService,
            ].contains(service)
    }

    func readGenericPasswordData(service: String, account: String?) -> (status: OSStatus, data: Data?) {
        let result = run(["find-generic-password"] + accountArguments(account) + ["-s", service, "-w"], service: service)
        return (result.status, result.status == errSecSuccess ? Data(result.output.utf8) : nil)
    }

    /// Reads attributes only, which never shows a popup.
    func firstGenericPasswordAccount(service: String) -> (status: OSStatus, account: String?) {
        SystemSecurityItemAccessor().firstGenericPasswordAccount(service: service)
    }

    /// Stays in-process: `security` would start a process on the launch path.
    func probeGenericPassword(service: String) -> OSStatus {
        SystemSecurityItemAccessor().probeGenericPassword(service: service)
    }

    /// `-U` updates the matching item in place, or adds it when none exists. `security` refuses to
    /// save without `-a`, so a login without an account is saved under an empty one.
    ///
    /// The command goes to `security -i` on stdin with the secret as `-X` hex: on the command line it
    /// would be readable by every local process through `ps`. It is still `security` that saves the
    /// item, so the item's access list stays exactly as it was.
    func updateGenericPasswordData(service: String, account: String?, data: Data) -> OSStatus {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        guard let command = Self.saveCommand(service: service, account: account, hex: hex) else {
            AppLog.error(.keychain, "security cannot save '\(service)': account or service holds a line break")
            return errSecParam
        }
        // A longer line would be cut: the first part would save a truncated credential and the rest
        // would run as a command of its own. Refuse the whole save before anything runs, so the stored
        // item stays exactly as it was.
        guard command.utf8.count <= Self.interactiveLineLimit else {
            AppLog.error(.keychain, "security cannot save '\(service)': \(data.count) bytes is over the \(Self.maxSavableBytes(service: service, account: account)) bytes one `security -i` command can carry; the stored item was left unchanged")
            return errSecParam
        }
        let result = run(["-i"], service: service, standardInput: Data((command + "\n").utf8), logsOutput: false)
        guard result.status == errSecSuccess else { return result.status }
        // Interactive mode exits 0 even when the command fails, and reports `<command>: returned <status>`.
        // Its stderr can quote the command (and so the secret's hex): only the status is logged.
        if let status = Self.interactiveFailure(in: result.stderr) {
            AppLog.warn(.keychain, "security could not save '\(service)' (status \(status))")
            return status
        }
        if result.stderr.contains("unknown command") {
            AppLog.error(.keychain, "security could not save '\(service)': it read more than one command")
            return errSecInternalComponent
        }
        return errSecSuccess
    }

    /// `security -i` splits words on spaces; inside double quotes `\\` and `\"` are escapes.
    static func quoted(_ value: String) -> String? {
        guard !value.contains(where: \.isNewline) else { return nil }
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }

    static func interactiveFailure(in stderr: String) -> OSStatus? {
        for line in stderr.split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: ": returned ") else { continue }
            if let status = OSStatus(line[range.upperBound...].trimmingCharacters(in: .whitespaces)), status != 0 {
                return status
            }
        }
        return nil
    }

    func addGenericPasswordData(service: String, account: String?, data: Data) -> OSStatus {
        updateGenericPasswordData(service: service, account: account, data: data)
    }

    private func accountArguments(_ account: String?) -> [String] {
        account.map { ["-a", $0] } ?? []
    }

    private func run(
        _ arguments: [String], service: String, standardInput: Data? = nil, logsOutput: Bool = true
    ) -> (status: OSStatus, output: String, stderr: String) {
        let result: ProcessResult
        do {
            result = try processRunner.run(
                executable: "/usr/bin/security",
                arguments: arguments,
                environment: [:],
                timeout: Self.popupWait,
                standardInput: standardInput
            )
        } catch {
            AppLog.error(.keychain, "security failed for '\(service)': \(error.localizedDescription)")
            return (errSecInternalComponent, "", "")
        }
        if result.succeeded { return (errSecSuccess, result.stdout, result.stderr) }
        if let status = Self.statusByExitCode[result.exitCode] { return (status, "", result.stderr) }
        AppLog.warn(.keychain, "security exited \(result.exitCode) for '\(service)'" + (logsOutput ? ": \(result.stderr)" : ""))
        return (errSecInternalComponent, "", result.stderr)
    }

    /// `security` exits with the low byte of the failing status.
    private static let statusByExitCode = Dictionary(uniqueKeysWithValues: [
        errSecItemNotFound, errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed,
    ].map { ($0 & 0xFF, $0) })
}
