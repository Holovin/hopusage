import Foundation

struct OpenCodeConsoleAuth: Hashable, Sendable {
    var apiKey: String
}

enum OpenCodeConsoleAuthError: Error, LocalizedError, Equatable {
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
            return "No OpenCode API key."
        case .invalidKey:
            return "OpenCode rejected the API key. Create one at opencode.ai with Billing: Read and Usage: Read."
        case .saveFailed:
            return "Couldn't save the OpenCode API key."
        case .deleteFailed:
            return "Couldn't remove the saved OpenCode API key."
        }
    }
}

/// Fork: the OpenCode Console API key (`oc_sk_…`) behind the OpenCode card's Zen Balance and API Usage
/// rows, saved in Customize ▸ OpenCode ▸ OpenCode API Key. It's a separate key from the local
/// `opencode-go` login: the default "Models only" key can't read billing or usage, so the user creates
/// one with those scopes. No environment fallback, like the Anthropic Admin key.
struct OpenCodeConsoleAuthStore: Sendable {
    static let configDirectory = "~/.config/hopusage/opencode-console"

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
            makeError: { OpenCodeConsoleAuthError($0) }
        )
    }

    func loadAPIKey() -> OpenCodeConsoleAuth? { store.loadKey().map(OpenCodeConsoleAuth.init(apiKey:)) }
    func currentAPIKey() -> String? { store.loadKey() }
    func keyStatus() -> APIKeyStatus { store.keyStatus() }
    func saveAPIKey(_ key: String) throws { try store.saveKey(key) }
    func deleteAPIKey() throws { try store.deleteKey() }
}
