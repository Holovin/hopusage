import Foundation

extension CodexProvider {
    /// Cards bound to one account try every matching login in order, through the same `probe` the
    /// plain card uses. Read-only sources (xswap, pi, the Keychain) count only while their token is
    /// valid; an independent Codex home refreshes and writes back like the plain card. A login that
    /// changes on disk mid-refresh invalidates the pending result, so the pass starts over once.
    /// Rotated credentials that could not be written back stay in memory; the conflict check compares
    /// the source against what the probe last read or wrote there, not against the working copy.
    func refreshAccount() async -> ProviderSnapshot {
        let sources: [@Sendable () -> [CodexAuthState]] = [
            { [authStore] in authStore.loadAuthCandidates() },
            { [authStore] in authStore.loadKeychainAuth().map { [$0] } ?? [] }
        ]
        attempts: for _ in 0..<2 {
            for source in sources {
                let candidates = await loadOffMainActor(source)
                for candidate in candidates {
                    switch await probeAccount(candidate) {
                    case .complete(let snapshot): return snapshot
                    case .next: continue
                    case .changed:
                        AppLog.info(LogTag.auth("codex"), "login changed during usage refresh; discarding the stale result")
                        continue attempts
                    }
                }
            }
            break
        }
        return ProviderSnapshot.error(provider: provider, error: CodexAccountLoginError())
    }

    private enum AccountProbe {
        case complete(ProviderSnapshot)
        case next
        case changed
    }

    private func probeAccount(_ candidate: CodexAuthState) async -> AccountProbe {
        guard await authStore.isCurrent(candidate) else { return .changed }
        if candidate.readOnly, let token = candidate.auth.tokens?.accessToken,
           let expiry = authStore.accessTokenExpiresAt(token), expiry <= now() { return .next }
        var state = candidate
        var onDisk = candidate
        let result: AccountProbe
        do {
            result = .complete(try await probe(authState: &state, onDisk: &onDisk))
        } catch let error as CodexAuthError where error.allowsAuthFallback {
            AppLog.warn(LogTag.auth("codex"), "account credential failed (\(error)); trying a matching login")
            result = .next
        } catch {
            result = .complete(.error(provider: provider, error: error))
        }
        return await authStore.isCurrent(onDisk) ? result : .changed
    }
}

private struct CodexAccountLoginError: LocalizedError, CategorizedError {
    var errorCategory: ErrorCategory { .authExpired }
    var errorDescription: String? {
        "No valid login for this Codex account. Sign in with Codex, xswap, or pi, then refresh."
    }
}
