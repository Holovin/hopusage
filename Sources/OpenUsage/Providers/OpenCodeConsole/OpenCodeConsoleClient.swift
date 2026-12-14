import Foundation

/// Fork: the OpenCode Console API behind the OpenCode card's Zen Balance and API Usage rows, read with a
/// user-made `oc_sk_…` key:
///
/// - `GET /console/api/v2/me` (public API): the key's workspace id and scopes.
/// - `GET /console/api/billing/status` (the Console's own endpoint, not in the public OpenAPI; needs
///   `billing:read` and the workspace id in `x-org-id`): the Zen balance.
/// - `GET /console/api/v2/usage/export?range=90d` (public API; needs `usage:read`): spend per day and
///   model as CSV.
struct OpenCodeConsoleClient: Sendable {
    static let baseURL = "https://opencode.ai/console/api"
    /// The longest range the export offers; the rows are then cut to the usage period.
    static let exportRange = "90d"

    var http: any HTTPClient

    init(http: any HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    func fetchIdentity(apiKey: String) async throws -> Data {
        try await get(path: "v2/me", query: [], apiKey: apiKey, accept: "application/json")
    }

    func fetchBillingStatus(apiKey: String, workspaceID: String) async throws -> Data {
        try await get(path: "billing/status", query: [], apiKey: apiKey, accept: "application/json",
                      extraHeaders: ["x-org-id": workspaceID])
    }

    func fetchUsageExport(apiKey: String) async throws -> Data {
        try await get(path: "v2/usage/export", query: [URLQueryItem(name: "range", value: Self.exportRange)],
                      apiKey: apiKey, accept: "text/csv")
    }

    private func get(
        path: String, query: [URLQueryItem], apiKey: String, accept: String,
        extraHeaders: [String: String] = [:]
    ) async throws -> Data {
        guard var components = URLComponents(string: "\(Self.baseURL)/\(path)") else {
            throw OpenCodeConsoleError.invalidResponse
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw OpenCodeConsoleError.invalidResponse }

        var headers = ["Authorization": "Bearer \(apiKey)", "Accept": accept]
        headers.merge(extraHeaders) { _, new in new }
        let response: HTTPResponse
        do {
            response = try await http.send(HTTPRequest(method: "GET", url: url, headers: headers, timeout: 20))
        } catch {
            throw OpenCodeConsoleError.connectionFailed
        }
        if response.statusCode == 401 { throw OpenCodeConsoleAuthError.invalidKey }
        guard (200..<300).contains(response.statusCode) else {
            AppLog.warn(LogTag.plugin("opencode-console"), "OpenCode \(path) answered HTTP \(response.statusCode)")
            if response.statusCode == 403 { throw OpenCodeConsoleError.forbidden }
            if response.statusCode == 429 { throw OpenCodeConsoleError.rateLimited }
            throw OpenCodeConsoleError.requestFailed(response.statusCode)
        }
        return response.body
    }
}

enum OpenCodeConsoleError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)
    case rateLimited
    /// The key is valid but its role or scopes don't reach this endpoint.
    case forbidden
    /// `/v2/me` lists the key's scopes and the one a row needs isn't there.
    case missingScope(String)

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return "Couldn't reach OpenCode. Check your connection."
        case .invalidResponse:
            return "OpenCode usage data unavailable. Try again later."
        case .requestFailed(let status):
            return "OpenCode request failed (HTTP \(status))."
        case .rateLimited:
            return "OpenCode request failed (HTTP 429)."
        case .forbidden:
            return "The OpenCode API key can't read this. It needs an owner or admin key with Billing: Read and Usage: Read."
        case .missingScope(let scope):
            return "The OpenCode API key has no \(scope) permission. Create a key with Billing: Read and Usage: Read."
        }
    }
}
