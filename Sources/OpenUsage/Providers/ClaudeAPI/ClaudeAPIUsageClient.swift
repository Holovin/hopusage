import Foundation

/// Fork: the Anthropic Admin API's Cost and Messages Usage reports. Both need an organization Admin key
/// (`sk-ant-admin01-…`) and page through daily buckets; each fetch follows `next_page` to the end
/// (bounded by `maxPages`). A fetch that cannot reach the end fails with `incompleteResults` rather than
/// returning part of the period as if it were all of it.
struct ClaudeAPIUsageClient: Sendable {
    static let baseURL = "https://api.anthropic.com/v1/organizations"
    static let anthropicVersion = "2023-06-01"
    /// A period is at most 31 daily buckets and a page holds up to 31, so one or two pages cover it; the
    /// cap only stops a misbehaving cursor from looping forever.
    static let maxPages = 20

    var http: any HTTPClient

    init(http: any HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    /// Daily cost buckets since `start`, grouped by description (which fills in each row's model).
    func fetchCosts(since start: Date, apiKey: String) async throws -> [[String: Any]] {
        try await fetchBuckets(path: "cost_report", since: start, groupBy: "description", apiKey: apiKey)
    }

    /// Daily Messages token buckets since `start`, grouped by model.
    func fetchMessagesUsage(since start: Date, apiKey: String) async throws -> [[String: Any]] {
        try await fetchBuckets(path: "usage_report/messages", since: start, groupBy: "model", apiKey: apiKey)
    }

    private func fetchBuckets(path: String, since start: Date, groupBy: String, apiKey: String) async throws -> [[String: Any]] {
        var buckets: [[String: Any]] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<Self.maxPages {
            var query = [
                URLQueryItem(name: "starting_at", value: ISO8601DateFormatter().string(from: start)),
                URLQueryItem(name: "bucket_width", value: "1d"),
                URLQueryItem(name: "group_by[]", value: groupBy),
                URLQueryItem(name: "limit", value: "31")
            ]
            if let cursor { query.append(URLQueryItem(name: "page", value: cursor)) }
            let body = try await get(path: path, query: query, apiKey: apiKey)
            guard let page = OpenAIAPIUsageMapper.bucketPage(body) else { throw ClaudeAPIUsageError.invalidResponse }
            buckets += page.buckets
            guard page.hasMore else { return buckets }
            guard let next = page.nextPage, seen.insert(next).inserted else {
                AppLog.warn(LogTag.plugin("anthropic-api"), "Anthropic \(path) pagination did not advance; discarding the partial result")
                throw ClaudeAPIUsageError.incompleteResults
            }
            cursor = next
        }
        AppLog.warn(LogTag.plugin("anthropic-api"), "Anthropic \(path) still had more pages after \(Self.maxPages); discarding the partial result")
        throw ClaudeAPIUsageError.incompleteResults
    }

    private func get(path: String, query: [URLQueryItem], apiKey: String) async throws -> Data {
        guard var components = URLComponents(string: "\(Self.baseURL)/\(path)") else {
            throw ClaudeAPIUsageError.invalidResponse
        }
        components.queryItems = query
        guard let url = components.url else { throw ClaudeAPIUsageError.invalidResponse }

        let response: HTTPResponse
        do {
            response = try await http.send(HTTPRequest(
                method: "GET",
                url: url,
                headers: [
                    "x-api-key": apiKey,
                    "anthropic-version": Self.anthropicVersion,
                    "Accept": "application/json"
                ],
                timeout: 20
            ))
        } catch {
            throw ClaudeAPIUsageError.connectionFailed
        }
        if response.statusCode == 401 || response.statusCode == 403 { throw ClaudeAPIAuthError.invalidKey }
        guard (200..<300).contains(response.statusCode) else {
            let error = ProviderParse.jsonObject(response.body)?["error"] as? [String: Any]
            let type = (error?["type"] as? String) ?? "none"
            // The error message can name the organization, so only its type is logged.
            AppLog.warn(LogTag.plugin("anthropic-api"), "Anthropic \(path) answered HTTP \(response.statusCode)"
                + " (type \(type), Retry-After \(response.header("retry-after") ?? "none"))")
            if response.statusCode == 429 {
                let retryAfter = OpenAIAPIUsageClient.failureDetails(response).retryAfter
                throw ClaudeAPIUsageError.rateLimited(retryAfter: retryAfter)
            }
            throw ClaudeAPIUsageError.requestFailed(response.statusCode)
        }
        return response.body
    }
}

enum ClaudeAPIUsageError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)
    case rateLimited(retryAfter: TimeInterval?)
    case incompleteResults

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return "Couldn't reach Anthropic. Check your connection."
        case .invalidResponse:
            return "Anthropic usage data unavailable. Try again later."
        case .requestFailed(let status):
            return "Anthropic request failed (HTTP \(status))."
        case .rateLimited:
            return "Anthropic request failed (HTTP 429)."
        case .incompleteResults:
            return "Anthropic returned incomplete usage data. Try again later."
        }
    }
}
