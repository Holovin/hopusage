import Foundation

enum OpenAIAPIAuthError: CardAPIKeyError, Equatable {
    case missingKey
    case invalidKey
    case saveFailed
    case deleteFailed

    static let configDirectory = "~/.config/hopusage/openai-api"

    var errorDescription: String? {
        switch self {
        case .missingKey:
            return "No OpenAI Admin key."
        case .invalidKey:
            return "OpenAI rejected the Admin key. API Usage needs an Admin key (sk-admin-…) from platform.openai.com/settings/organization/admin-keys."
        case .saveFailed:
            return "Couldn't save the OpenAI Admin key."
        case .deleteFailed:
            return "Couldn't remove the saved OpenAI Admin key."
        }
    }
}

/// Fork: the OpenAI Admin key for one Codex card's API Usage row. Each Codex account has its own key,
/// saved in Customize ▸ Codex ▸ OpenAI Admin Key to a file named after the card id. There is no
/// environment fallback: one variable can't say which account it belongs to, and the regular project
/// key (`OPENAI_API_KEY`) is rejected by the organization usage endpoints anyway.
typealias OpenAIAPIAuthStore = CardAPIKeyStore<OpenAIAPIAuthError>
