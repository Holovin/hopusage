import Foundation

/// Fork: the API Usage row's Admin key, managed in Customize ▸ Claude like the other providers' keys.
extension ClaudeProvider: APIKeyManaging {
    var apiKeyStatus: APIKeyStatus { apiUsage.authStore.keyStatus() }
    var apiKeyPlaceholder: String { "sk-ant-admin01-…" }
    var apiKeySectionTitle: String { "Anthropic Admin Key" }
    func currentAPIKey() -> String? { apiUsage.authStore.currentAPIKey() }

    func saveAPIKey(_ key: String) throws {
        try apiUsage.authStore.saveAPIKey(key)
        apiUsage.invalidate()
    }

    func deleteAPIKey() throws {
        try apiUsage.authStore.deleteAPIKey()
        apiUsage.invalidate()
    }
}
