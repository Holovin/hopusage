import Foundation
import Security

protocol KeychainAccessing: Sendable {
    func readGenericPassword(service: String) throws -> String?
    func writeGenericPassword(service: String, value: String) throws
    func readGenericPasswordForCurrentUser(service: String) throws -> String?
    func writeGenericPasswordForCurrentUser(service: String, value: String) throws
    /// Read a generic password scoped to an explicit account (`-a`). Used when another app stored the
    /// item under a known account name (e.g. Antigravity's `agy` token under service `gemini`,
    /// account `antigravity`) rather than the current user.
    func readGenericPassword(service: String, account: String) throws -> String?
    /// Update the item belonging to this exact account, without changing another account's login.
    func writeGenericPassword(service: String, account: String, value: String) throws
    /// Whether an item exists for `service`, without reading its secret. `nil` means the probe
    /// itself failed (locked keychain, denied) — the caller picks its own safe side, which is not
    /// the same for every caller.
    func genericPasswordExists(service: String) -> Bool?
}

extension KeychainAccessing {
    func readGenericPasswordForCurrentUser(service: String) throws -> String? {
        try readGenericPassword(service: service)
    }

    func writeGenericPasswordForCurrentUser(service: String, value: String) throws {
        try writeGenericPassword(service: service, value: value)
    }

    /// Default for mocks that don't model accounts: fall back to the service-only lookup. The real
    /// `SecurityKeychainAccessor` overrides this to pass `-a <account>`.
    func readGenericPassword(service: String, account: String) throws -> String? {
        try readGenericPassword(service: service)
    }

    /// An accessor without scoped-write support must fail rather than drop the account and risk
    /// overwriting a different login. The production accessor implements the explicit `-a` write.
    func writeGenericPassword(service: String, account: String, value: String) throws {
        throw KeychainError.writeFailed("Account-scoped Keychain writes are unavailable.")
    }

    /// Default for mocks: falls back to a read.
    func genericPasswordExists(service: String) -> Bool? {
        do {
            return try readGenericPassword(service: service) != nil
        } catch {
            return nil
        }
    }
}

protocol SecurityItemAccessing: Sendable {
    func readGenericPasswordData(service: String, account: String?) -> (status: OSStatus, data: Data?)
    func firstGenericPasswordAccount(service: String) -> (status: OSStatus, account: String?)
    func updateGenericPasswordData(service: String, account: String?, data: Data) -> OSStatus
    func addGenericPasswordData(service: String, account: String?, data: Data) -> OSStatus
    /// Looks for an item without asking for its secret. Must never show UI or start a process: it
    /// runs on the launch path.
    func probeGenericPassword(service: String) -> OSStatus
}

struct SystemSecurityItemAccessor: SecurityItemAccessing {
    func readGenericPasswordData(service: String, account: String?) -> (status: OSStatus, data: Data?) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIAllow,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func firstGenericPasswordAccount(service: String) -> (status: OSStatus, account: String?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let account = (result as? [String: Any])?[kSecAttrAccount as String] as? String ?? ""
        return (status, account)
    }

    func updateGenericPasswordData(service: String, account: String?, data: Data) -> OSStatus {
        SecItemUpdate(
            itemQuery(service: service, account: account) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
    }

    func addGenericPasswordData(service: String, account: String?, data: Data) -> OSStatus {
        var attributes = itemQuery(service: service, account: account)
        attributes[kSecValueData as String] = data
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    func probeGenericPassword(service: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    private func itemQuery(service: String, account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        return query
    }
}

struct SecurityKeychainAccessor: KeychainAccessing {
    let itemAccessor: any SecurityItemAccessing
    let securityTool: any SecurityItemAccessing

    init() {
        self.init(itemAccessor: SystemSecurityItemAccessor(), securityTool: SecurityToolItemAccessor())
    }

    /// An injected fake serves both paths unless a test sets the `security` path apart, so a test can
    /// never run the real `/usr/bin/security` against the user's Keychain by accident.
    init(itemAccessor: any SecurityItemAccessing, securityTool: (any SecurityItemAccessing)? = nil) {
        self.itemAccessor = itemAccessor
        self.securityTool = securityTool ?? itemAccessor
    }

    func readGenericPassword(service: String) throws -> String? {
        try readPassword(service: service, account: nil)
    }

    /// Attributes-only existence probe used on the launch path: an in-process Security-framework
    /// query (no subprocess, returns in microseconds) that never requests the secret and forbids
    /// any UI, so it can neither trigger an unlock prompt nor stall launch. A failed probe (locked
    /// keychain, denied) reports `nil` ("unknown"), never a definite answer, so callers can pick
    /// their safe side.
    func genericPasswordExists(service: String) -> Bool? {
        switch itemAccessor.probeGenericPassword(service: service) {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: return nil
        }
    }

    func readGenericPasswordForCurrentUser(service: String) throws -> String? {
        try readPassword(service: service, account: currentUserAccount())
    }

    func readGenericPassword(service: String, account: String) throws -> String? {
        try readPassword(service: service, account: account)
    }

    /// Each login is read and saved the way its own tool saves it, so the user's Always Allow survives
    /// that tool's next save.
    private func accessor(for service: String) -> any SecurityItemAccessing {
        SecurityToolItemAccessor.handles(service: service) ? securityTool : itemAccessor
    }

    private func readPassword(service: String, account: String?) throws -> String? {
        let result = KeychainAccessGuard.read(service: service) {
            accessor(for: service).readGenericPasswordData(service: service, account: account)
        }
        guard result.status == errSecSuccess else {
            if result.status == errSecItemNotFound { return nil }
            let message = Self.errorMessage(for: result.status)
            AppLog.warn(.keychain, "read failed for service '\(service)' (\(result.status)): \(message)")
            throw KeychainError.readFailed(message)
        }
        guard let data = result.data, let password = String(data: data, encoding: .utf8) else {
            let message = "Keychain item for service '\(service)' is not valid UTF-8."
            AppLog.warn(.keychain, message)
            throw KeychainError.readFailed(message)
        }
        let value = password.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func writeGenericPassword(service: String, value: String) throws {
        try writePassword(service: service, account: nil, value: value)
    }

    func writeGenericPassword(service: String, account: String, value: String) throws {
        try writePassword(service: service, account: account, value: value)
    }

    func writeGenericPasswordForCurrentUser(service: String, value: String) throws {
        try writePassword(service: service, account: currentUserAccount(), value: value)
    }

    private func writePassword(service: String, account: String?, value: String) throws {
        let data = Data(value.utf8)
        let items = accessor(for: service)
        let status = KeychainAccessGuard.write(service: service) {
            if account == nil {
                let lookup = items.firstGenericPasswordAccount(service: service)
                if lookup.status == errSecItemNotFound {
                    return items.addGenericPasswordData(service: service, account: nil, data: data)
                }
                guard lookup.status == errSecSuccess else { return lookup.status }
                return Self.updateOrAddPassword(items, service: service, account: lookup.account ?? "", data: data)
            }
            return Self.updateOrAddPassword(items, service: service, account: account, data: data)
        }
        guard status == errSecSuccess else {
            let message = Self.errorMessage(for: status)
            AppLog.warn(.keychain, "write failed for service '\(service)' (\(status)): \(message)")
            throw KeychainError.writeFailed(message)
        }
    }

    private static func updateOrAddPassword(
        _ items: any SecurityItemAccessing,
        service: String,
        account: String?,
        data: Data
    ) -> OSStatus {
        let updateStatus = items.updateGenericPasswordData(service: service, account: account, data: data)
        guard updateStatus == errSecItemNotFound else { return updateStatus }
        return items.addGenericPasswordData(service: service, account: account, data: data)
    }

    private static func errorMessage(for status: OSStatus) -> String {
        SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
    }

    private func currentUserAccount() -> String {
        ProcessInfo.processInfo.environment["USER"]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        ?? NSUserName()
    }
}

enum KeychainError: Error, LocalizedError {
    case writeFailed(String)
    case readFailed(String)

    var errorDescription: String? {
        switch self {
        case .writeFailed(let message):
            return message.isEmpty ? "Keychain write failed." : message
        case .readFailed(let message):
            return message.isEmpty ? "Keychain read failed." : message
        }
    }
}
