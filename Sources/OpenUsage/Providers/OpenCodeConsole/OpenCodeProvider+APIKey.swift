import Foundation

/// Fork: the Zen Balance and API Usage rows' OpenCode API key, managed in Customize ▸ OpenCode like the
/// other providers' keys.
extension OpenCodeProvider: APIKeyManaging {
    var apiKeyStatus: APIKeyStatus { consoleUsage.authStore.keyStatus() }
    var apiKeyPlaceholder: String { "oc_sk_…" }
    var apiKeySectionTitle: String { "OpenCode API Key" }
    func currentAPIKey() -> String? { consoleUsage.authStore.currentAPIKey() }

    func saveAPIKey(_ key: String) throws {
        try consoleUsage.authStore.saveAPIKey(key)
        consoleUsage.invalidate()
    }

    func deleteAPIKey() throws {
        try consoleUsage.authStore.deleteAPIKey()
        consoleUsage.invalidate()
    }
}
