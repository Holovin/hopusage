import Foundation

enum OpenCodeConsoleAuthError: CardAPIKeyError, Equatable {
    case missingKey
    case invalidKey
    case saveFailed
    case deleteFailed

    static let configDirectory = "~/.config/hopusage/opencode-console"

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

/// Fork: the OpenCode Console API key (`oc_sk_…`) behind the OpenCode card's API Balance
/// row, saved in Customize ▸ OpenCode ▸ OpenCode API Key. It's a separate key from the local
/// `opencode-go` login: the default "Models only" key can't read billing or usage, so the user creates
/// one with those scopes. No environment fallback, like the Anthropic Admin key.
typealias OpenCodeConsoleAuthStore = CardAPIKeyStore<OpenCodeConsoleAuthError>
