import Foundation

/// A partial billing period would understate spend. Publish a result only after the last page.
struct BilledUsagePages {
    static let maxPages = 20

    let tag: String
    let report: String
    let invalidResponse: any Error
    let incompleteResults: any Error

    struct BucketPage {
        var buckets: [[String: Any]]
        var nextPage: String?
        var hasMore: Bool
    }

    static func bucketPage(_ body: Data) -> BucketPage? {
        guard let object = ProviderParse.jsonObject(body), let data = object["data"] as? [[String: Any]] else {
            return nil
        }
        let hasMore = (object["has_more"] as? Bool) == true
        let next = hasMore ? object["next_page"] as? String : nil
        return BucketPage(buckets: data, nextPage: next?.isEmpty == false ? next : nil, hasMore: hasMore)
    }

    func buckets(
        query: [URLQueryItem], fetch: ([URLQueryItem]) async throws -> Data
    ) async throws -> [[String: Any]] {
        try await collect(initial: [[String: Any]](), query: query, cursorName: "page", fetch: fetch) { buckets, data in
            guard let page = Self.bucketPage(data) else { throw invalidResponse }
            buckets += page.buckets
            return (page.hasMore, page.nextPage)
        }
    }

    func collect<Value>(
        initial: Value, query: [URLQueryItem], cursorName: String,
        fetch: ([URLQueryItem]) async throws -> Data,
        append: (inout Value, Data) throws -> (hasMore: Bool, next: String?)
    ) async throws -> Value {
        var result = initial
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<Self.maxPages {
            try Task.checkCancellation()
            var params = query
            if let cursor { params.append(URLQueryItem(name: cursorName, value: cursor)) }
            let data = try await fetch(params)
            let page = try append(&result, data)
            guard page.hasMore else { return result }
            guard let next = page.next, !next.isEmpty, seen.insert(next).inserted else {
                AppLog.warn(tag, "\(report) pagination did not advance. Discarding partial results.")
                throw incompleteResults
            }
            cursor = next
        }
        AppLog.warn(tag, "\(report) exceeded \(Self.maxPages) pages. Discarding partial results.")
        throw incompleteResults
    }
}
