import Foundation

enum ClaudeAPIAuthError: CardAPIKeyError, Equatable {
    case missingKey
    case invalidKey
    case saveFailed
    case deleteFailed

    static let configDirectory = "~/.config/hopusage/anthropic-api"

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
typealias ClaudeAPIAuthStore = CardAPIKeyStore<ClaudeAPIAuthError>
