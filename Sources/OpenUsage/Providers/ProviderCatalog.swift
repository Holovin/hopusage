import Foundation

/// The installed provider set and its canonical order. Both the menu-bar app and one-shot CLI build
/// their runtimes here so credentials, refresh behavior, pricing, and normalization can never drift.
@MainActor
enum ProviderCatalog {
    static func make(
        defaults: UserDefaults = .standard,
        claudeCards: [ClaudeAccountCard] = [],
        codex: CodexAccountDiscovery = CodexAccountDiscovery(),
        claudeIdentityKeys: [String: String] = [:],
        including includes: (String) -> Bool = { _ in true }
    ) -> [ProviderRuntime] {
        registrations(defaults: defaults, claudeCards: claudeCards, codex: codex,
                      claudeIdentityKeys: claudeIdentityKeys, including: includes).map(\.runtime)
    }

    static func registrations(
        defaults: UserDefaults = .standard,
        claudeCards: [ClaudeAccountCard] = [],
        codex: CodexAccountDiscovery = CodexAccountDiscovery(),
        claudeIdentityKeys: [String: String] = [:],
        including includes: (String) -> Bool = { _ in true }
    ) -> [ProviderRegistration] {
        // Fork: default provider order is Claude, Codex, Antigravity, OpenCode, Copilot,
        // Grok Build (Cursor), then the rest alphabetically by display name.
        var providers: [ProviderRegistration] = []
        func add<Runtime: CatalogProvider>(_ card: Provider, build: @escaping @MainActor (Provider) -> Runtime) {
            guard includes(card.id) else { return }
            providers.append(ProviderRegistration(card, build: build))
        }
        func add<Runtime: SingleCardProvider>(_ build: @autoclosure @escaping @MainActor () -> Runtime) {
            add(Runtime.card) { _ in build() }
        }

        if claudeCards.isEmpty {
            add(ClaudeProvider.makeProvider()) { provider in
                ClaudeProvider(provider: provider, apiUsage: ClaudeAPIUsage(cardID: provider.id, defaults: defaults))
            }
        } else {
            for card in claudeCards {
                let info = ClaudeProvider.makeProvider(
                    id: card.id, displayName: claudeCards.count == 1 ? "Claude" : card.displayName
                )
                add(info) { provider in
                    let identity = claudeIdentityKeys[card.id] ?? card.identityKey
                    let user = identity.split(separator: "|").first.map(String.init)
                    let scanner = ClaudeLogUsageScanner(
                        accountUUID: user, organizationUUID: card.organizationID,
                        allowsUnattributedSessions: card.allowsUnattributedPiUsage,
                        additionalConfigDirectories: card.additionalLogDirectories
                    )
                    return ClaudeProvider(
                        provider: provider,
                        authStore: ClaudeAuthStore(
                            desktopOrganization: card.organizationID,
                            expectedIdentityKey: identity,
                            desktopOnly: card.usesDesktopCredentials,
                            swapAccount: card.swapAccount,
                            preferOrganizationScopedDesktop: claudeCards.count > 1
                                && card.organizationID != nil && !card.usesDesktopCredentials
                        ),
                        logUsageScanner: scanner,
                        allowsUnattributedPiUsage: card.allowsUnattributedPiUsage,
                        apiUsage: ClaudeAPIUsage(cardID: card.id, defaults: defaults)
                    )
                }
            }
        }
        if codex.cards.isEmpty {
            add(CodexProvider.makeProvider()) { provider in
                CodexProvider(
                    provider: provider,
                    authStore: CodexAuthStore(
                        additionalAuthHomes: codex.plainAuthHomes,
                        writableAuthHomes: Set(codex.plainWritableAuthHomes),
                        piCredentialSources: codex.plainPiCredentialSources
                    ),
                    logUsageScanner: CodexLogUsageScanner(additionalHomes: codex.plainAuthHomes),
                    fallbackModel: { CodexFallbackModelSetting.current(defaults: defaults) },
                    apiUsage: OpenAIAPIUsage(cardID: provider.id, defaults: defaults)
                )
            }
        } else {
            for card in codex.cards {
                let info = CodexProvider.makeProvider(id: card.id, displayName: card.displayName)
                add(info) { provider in
                    CodexProvider(
                        provider: provider,
                        authStore: CodexAuthStore(
                            expectedIdentity: card.identity,
                            additionalAuthHomes: card.authHomes,
                            writableAuthHomes: Set(card.writableAuthHomes),
                            piCredentialSources: card.piCredentialSources
                        ),
                        historyScope: .account(card.identity, codex.historyHomes, claimsPiUsage: card.claimsPiUsage),
                        fallbackModel: { CodexFallbackModelSetting.current(defaults: defaults) },
                        apiUsage: OpenAIAPIUsage(cardID: card.id, defaults: defaults)
                    )
                }
            }
        }
        add(AntigravityProvider())
        add(OpenCodeProvider(consoleUsage: OpenCodeConsoleUsage(cardID: OpenCodeProvider.card.id, defaults: defaults)))
        add(CopilotProvider.cliCard) { _ in CopilotProvider.cli(defaults: defaults) }
        add(CursorProvider())
        add(DevinProvider())
        add(CopilotProvider.makeProvider()) { CopilotProvider(provider: $0, defaults: defaults) }
        add(GrokProvider())
        add(OllamaProvider())
        add(OpenRouterProvider())
        add(ZAIProvider())
        return providers
    }
}
