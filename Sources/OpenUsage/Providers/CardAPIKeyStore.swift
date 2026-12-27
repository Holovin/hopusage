import Foundation

/// Fork: what differs between the per-card key stores: the folder of the key files and the failure texts.
protocol CardAPIKeyError: LocalizedError {
    static var configDirectory: String { get }
    static var missingKey: Self { get }
    static var saveFailed: Self { get }
    static var deleteFailed: Self { get }
}

/// Fork: the API key a user saved for one card, in a file named after the card id. There is no
/// environment fallback: one variable can't say which account it belongs to.
struct CardAPIKeyStore<KeyError: CardAPIKeyError>: Sendable {
    static func configPath(cardID: String) -> String {
        "\(KeyError.configDirectory)/\(cardID).json"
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
            makeError: { failure in
                switch failure {
                case .missingKey: KeyError.missingKey
                case .saveFailed: KeyError.saveFailed
                case .deleteFailed: KeyError.deleteFailed
                }
            }
        )
    }

    func currentAPIKey() -> String? { store.loadKey() }
    func keyStatus() -> APIKeyStatus { store.keyStatus() }
    func saveAPIKey(_ key: String) throws { try store.saveKey(key) }
    func deleteAPIKey() throws { try store.deleteKey() }
}

/// A file store that holds nothing and accepts nothing — the key store of a row source that must never
/// read a saved key (`OpenAIAPIUsage`, `ClaudeAPIUsage`, and `OpenCodeConsoleUsage`'s `inert`).
struct EmptyTextFiles: TextFileAccessing {
    struct Unavailable: Error {}

    func exists(_ path: String) -> Bool { false }
    func readTextIfPresent(_ path: String) throws -> String? { nil }
    func readText(_ path: String) throws -> String { throw Unavailable() }
    func writeText(_ path: String, _ text: String) throws { throw Unavailable() }
    func remove(_ path: String) throws {}
}
