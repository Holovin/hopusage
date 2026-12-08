import Foundation

struct ClaudeAPIAuth: Hashable, Sendable {
    var apiKey: String
}

enum ClaudeAPIAuthError: Error, LocalizedError, Equatable {
    case missingKey
    case invalidKey
    case saveFailed
    case deleteFailed

    init(_ failure: UserAPIKeyStore.Failure) {
        switch failure {
        case .missingKey: self = .missingKey
        case .saveFailed: self = .saveFailed
        case .deleteFailed: self = .deleteFailed
        }
    }

    var errorDescription: String? {
        switch self {
        case .missingKey:
            return "No Anthropic Admin key."
        case .invalidKey:
            return "Anthropic rejected the Admin key. API Usage needs an organization Admin key (sk-ant-admin01-…) from platform.claude.com/settings/admin-keys."
        case .saveFailed:
            return "Couldn't save the Anthropic Admin key."
        case .deleteFailed:
            return "Couldn't remove the saved Anthropic Admin key."
        }
    }
}

/// Fork: the Anthropic Admin key for one Claude card's API Usage row, saved in Customize ▸ Claude ▸
/// Anthropic Admin Key to a file named after the card id. No environment fallback: one variable can't
/// say which account it belongs to, and a regular API key (`ANTHROPIC_API_KEY`) can't read the
/// organization's cost report anyway.
struct ClaudeAPIAuthStore: Sendable {
    static let configDirectory = "~/.config/hopusage/anthropic-api"

    static func configPath(cardID: String) -> String {
        "\(configDirectory)/\(cardID).json"
    }

    private let store: UserAPIKeyStore

    init(
        cardID: String,
        files: TextFileAccessing = LocalTextFileAccessor(),
        environment: EnvironmentReading = ProcessEnvironmentReader()
    ) {
        store = UserAPIKeyStore(
            configPaths: [Self.configPath(cardID: cardID)],
            environmentNames: [],
            files: files,
            environment: environment,
            makeError: { ClaudeAPIAuthError($0) }
        )
    }

    func loadAPIKey() -> ClaudeAPIAuth? { store.loadKey().map(ClaudeAPIAuth.init(apiKey:)) }
    func currentAPIKey() -> String? { store.loadKey() }
    func keyStatus() -> APIKeyStatus { store.keyStatus() }
    func saveAPIKey(_ key: String) throws { try store.saveKey(key) }
    func deleteAPIKey() throws { try store.deleteKey() }
}
