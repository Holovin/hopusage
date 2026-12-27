import Foundation

extension CodexAuthStore {
    func scoped(_ candidate: CodexAuthState) -> CodexAuthState? {
        var candidate = candidate
        if let expectedIdentity {
            guard candidate.hasUsableAccessToken,
                  CodexAccountIdentity(auth: candidate.auth) == expectedIdentity else { return nil }
            candidate.auth.tokens?.accountID = expectedIdentity.accountID.nilIfEmpty
            if isWritable(candidate.source) { return candidate }
        } else if isWritable(candidate.source) {
            // Account assembly already proved this home independent of xswap (`writableAuthHomes`
            // excludes every xswap-managed home).
            return candidate
        } else if !isDiscovered(candidate.source), !isManagedBySwap(candidate.source) {
            return candidate
        }
        // A first Finder launch can defer account assembly until shell discovery completes.
        // Its temporary default card must also stay read-only, even with incomplete identity data.
        // xswap snapshots can share a refresh token with a running CLI. Only Codex may rotate it.
        candidate.auth.tokens?.refreshToken = nil
        candidate.readOnly = true
        return candidate
    }

    /// Whether xswap owns this source and rotates its token itself. Ownership is by path: the homes a
    /// readable registry names (its main home and every slot home, even slots without a recognised
    /// identity). A Codex home the registry doesn't name stays the user's own. The Keychain item has no
    /// home path here, so any readable registry keeps it read-only, as before.
    private func isManagedBySwap(_ source: CodexAuthState.Source) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let managed = CodexSwapAccount.managedHomes(environment: environment, files: files, home: home)
        guard !managed.isEmpty else { return false }
        switch source {
        case .file(let path):
            let candidateHome = CodexHomeScanner.canonicalHome((path as NSString).deletingLastPathComponent, homeDirectory: home)
            return managed.contains { CodexHomeScanner.canonicalHome($0, homeDirectory: home) == candidateHome }
        case .keychain, .pi:
            return true
        }
    }

    /// Sibling homes and pi entries reach the plain card only through account discovery, which keeps
    /// them read-only unless the home was found to be independent (see `isWritable`).
    private func isDiscovered(_ source: CodexAuthState.Source) -> Bool {
        switch source {
        case .file(let path): additionalAuthHomes.contains { path == $0.trimmingTrailingSlashes + "/auth.json" }
        case .keychain: false
        case .pi: true
        }
    }

    /// Only an independent Codex home may have its token rotated by OpenUsage. xswap's main and saved
    /// homes, pi, and the Keychain belong to tools that manage their own credential lifecycle.
    func isWritable(_ source: CodexAuthState.Source) -> Bool {
        guard case .file(let path) = source else { return false }
        return writableAuthHomes.contains(CodexHomeScanner.canonicalHome((path as NSString).deletingLastPathComponent))
    }

    /// Re-reads the credential from its original source (the same on-disk file, Keychain entry, or pi
    /// login), so a token its owner rotated out-of-band is picked up. Reads only that one source, not
    /// every candidate path, and never a kept copy: conflict checks depend on it being fresh.
    func reload(_ source: CodexAuthState.Source) async -> CodexAuthState? {
        await loadOffMainActor {
            switch source {
            case .file(let path): loadAuth(at: path)
            case .keychain(let account): loadKeychainAuth(account: account)
            case .pi(let source): loadPiAuth(source)
            }
        }
    }

    func isCurrent(_ candidate: CodexAuthState) async -> Bool {
        await reload(candidate.source) == candidate
    }
}
