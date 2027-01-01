import Foundation

/// Fork: the OpenAI organization Costs, Usage, and Projects endpoints. All three need an Admin key and
/// page through results; each fetch follows the cursor to the end (bounded by `BilledUsagePages.maxPages`). A fetch that
/// cannot reach the end — a repeated cursor, "more" with no cursor, or the page budget spent — fails with
/// `incompleteResults` rather than returning part of the period as if it were all of it.
struct OpenAIAPIUsageClient: Sendable {
    static let baseURL = "https://api.openai.com/v1/organization"

    var http: any HTTPClient

    init(http: any HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    /// Daily cost buckets since `start`, grouped by project.
    func fetchCosts(since start: Date, apiKey: String) async throws -> [[String: Any]] {
        try await fetchBuckets(path: "costs", since: start, limit: 180, apiKey: apiKey)
    }

    /// Daily completions token buckets since `start`, grouped by project.
    func fetchCompletionsUsage(since start: Date, apiKey: String) async throws -> [[String: Any]] {
        try await fetchBuckets(path: "usage/completions", since: start, limit: 31, apiKey: apiKey)
    }

    /// Project id → name, archived projects included so older spend still gets a name.
    func fetchProjectNames(apiKey: String) async throws -> [String: String] {
        let query = [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "include_archived", value: "true")]
        return try await pages("projects").collect(
            initial: [String: String](), query: query, cursorName: "after",
            fetch: { try await get(path: "projects", query: $0, apiKey: apiKey) }
        ) { names, data in
            guard let page = OpenAIAPIUsageMapper.projectsPage(data) else { throw OpenAIAPIUsageError.invalidResponse }
            names.merge(page.names) { _, new in new }
            return (page.hasMore, page.lastID)
        }
    }

    private func pages(_ path: String) -> BilledUsagePages {
        BilledUsagePages(tag: LogTag.plugin("openai-api"), report: "OpenAI \(path)",
                         invalidResponse: OpenAIAPIUsageError.invalidResponse,
                         incompleteResults: OpenAIAPIUsageError.incompleteResults)
    }

    private func fetchBuckets(path: String, since start: Date, limit: Int, apiKey: String) async throws -> [[String: Any]] {
        let query = [
            URLQueryItem(name: "start_time", value: String(Int(start.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "group_by", value: "project_id"),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        return try await pages(path).buckets(query: query) { try await get(path: path, query: $0, apiKey: apiKey) }
    }

    private func get(path: String, query: [URLQueryItem], apiKey: String) async throws -> Data {
        guard var components = URLComponents(string: "\(Self.baseURL)/\(path)") else {
            throw OpenAIAPIUsageError.invalidResponse
        }
        components.queryItems = query
        guard let url = components.url else { throw OpenAIAPIUsageError.invalidResponse }

        let response: HTTPResponse
        do {
            response = try await http.send(HTTPRequest(
                method: "GET",
                url: url,
                headers: ["Authorization": "Bearer \(apiKey)", "Accept": "application/json"],
                timeout: 20
            ))
        } catch {
            throw OpenAIAPIUsageError.connectionFailed
        }
        if response.statusCode == 401 || response.statusCode == 403 { throw OpenAIAPIAuthError.invalidKey }
        guard (200..<300).contains(response.statusCode) else {
            let failure = Self.failureDetails(response)
            // OpenAI's error message can name the organization, so only its code and type are logged.
            AppLog.warn(LogTag.plugin("openai-api"), "OpenAI \(path) answered HTTP \(response.statusCode)"
                + " (code \(failure.code ?? "none"), type \(failure.type ?? "none")"
                + ", Retry-After \(response.header("retry-after") ?? "none"))")
            if response.statusCode == 429 {
                // A rate limit (`rate_limit_exceeded`) and an exhausted quota (`insufficient_quota`)
                // both arrive as 429; the code tells them apart.
                throw OpenAIAPIUsageError.rateLimited(code: failure.code, retryAfter: failure.retryAfter)
            }
            throw OpenAIAPIUsageError.requestFailed(response.statusCode)
        }
        return response.body
    }

    /// The `error.code` / `error.type` of an OpenAI error body, and `Retry-After` in seconds (given as
    /// seconds or as an HTTP date).
    static func failureDetails(_ response: HTTPResponse, now: Date = Date()) -> (code: String?, type: String?, retryAfter: TimeInterval?) {
        let error = ProviderParse.jsonObject(response.body)?["error"] as? [String: Any]
        let code = (error?["code"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let type = (error?["type"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var retryAfter: TimeInterval?
        if let raw = response.header("retry-after")?.trimmingCharacters(in: .whitespaces) {
            if let seconds = TimeInterval(raw), seconds.isFinite, seconds >= 0 {
                retryAfter = seconds
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: "GMT")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                retryAfter = formatter.date(from: raw).map { max(0, $0.timeIntervalSince(now)) }
            }
        }
        return (code, type, retryAfter)
    }
}

enum OpenAIAPIUsageError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)
    /// HTTP 429. `code` is OpenAI's error code (`rate_limit_exceeded`, `insufficient_quota`, …).
    case rateLimited(code: String?, retryAfter: TimeInterval?)
    case incompleteResults

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return "Couldn't reach OpenAI. Check your connection."
        case .invalidResponse:
            return "OpenAI usage data unavailable. Try again later."
        case .requestFailed(let status):
            return "OpenAI request failed (HTTP \(status))."
        case .rateLimited(let code, _):
            return code.map { "OpenAI request failed (HTTP 429, \($0))." } ?? "OpenAI request failed (HTTP 429)."
        case .incompleteResults:
            return "OpenAI returned incomplete usage data. Try again later."
        }
    }
}
