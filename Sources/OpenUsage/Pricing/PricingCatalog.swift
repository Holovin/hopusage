import Foundation
import os

/// One pricing source (LiteLLM or models.dev) as a flat model-key -> rates table with ccusage's
/// lookup semantics: exact key first, then a boundary-aware fuzzy match that tolerates provider
/// prefixes (`xai/grok-4.3`), separator variants (`.` / `@` vs `-`), and date suffixes
/// (`claude-sonnet-4` -> `claude-sonnet-4-20250514`) without conflating numeric versions
/// (`claude-sonnet-4` never matches `claude-sonnet-4-5`).
struct PricingCatalog: Sendable, Equatable {
    let entries: [String: ModelRates]
    private let fuzzyIndex = OSAllocatedUnfairLock<[SearchKey]?>(initialState: nil)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.retrievedAt == rhs.retrievedAt && lhs.entries == rhs.entries
    }

    private struct SearchKey: Sendable {
        let name: String
        let raw: [UInt8]
        let normalized: [UInt8]?

        init(_ name: String) {
            self.name = name
            raw = Array(name.utf8)
            let key = PricingCatalog.normalizedKey(name)
            normalized = key == name ? nil : Array(key.utf8)
        }

        func matches(_ other: Self) -> Bool {
            if containsKey(raw, key: other.raw) || containsKey(other.raw, key: raw) { return true }
            guard normalized != nil || other.normalized != nil else { return false }
            let lhs = normalized ?? raw
            let rhs = other.normalized ?? other.raw
            return containsKey(lhs, key: rhs) || containsKey(rhs, key: lhs)
        }
    }

    /// When the source published its data (informational, for logs).
    var retrievedAt: String?

    init(entries: [String: ModelRates] = [:], retrievedAt: String? = nil) {
        self.entries = entries
        self.retrievedAt = retrievedAt
    }

    func findExact(_ model: String) -> (key: String, rates: ModelRates)? {
        entries[model].map { (model, $0) }
    }

    /// Fuzzy lookup over every entry; prefers the longest matching key (then the lexicographically
    /// smallest for determinism). Only called after exact lookups miss.
    func findFuzzy(_ model: String) -> (key: String, rates: ModelRates)? {
        // A secondary catalog is exact-only, so only build this index on the first fuzzy lookup.
        let candidates = fuzzyIndex.withLock { index -> [SearchKey] in
            if let index { return index }
            let built = entries.keys.map(SearchKey.init)
            index = built
            return built
        }
        let query = SearchKey(model)
        var best: String?
        for candidate in candidates where candidate.matches(query) {
            let name = candidate.name
            if let best, best.count > name.count || (best.count == name.count && best < name) { continue }
            best = name
        }
        return best.flatMap(findExact)
    }

    /// Merge another catalog on top of this one; `other`'s entries win per key.
    func merging(_ other: PricingCatalog) -> PricingCatalog {
        var merged = entries
        merged.merge(other.entries) { _, new in new }
        return PricingCatalog(entries: merged, retrievedAt: other.retrievedAt ?? retrievedAt)
    }
}

// MARK: - Fuzzy matching (port of ccusage pricing.rs)

extension PricingCatalog {
    /// Normalizes separator variants: `.` and `@` become `-` (`grok-4.3` -> `grok-4-3`).
    static func normalizedKey(_ value: String) -> String {
        guard value.contains(".") || value.contains("@") else { return value }
        return value.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "@", with: "-")
    }

    /// Finds `key` inside `value` only where the surrounding characters are non-alphanumeric
    /// boundaries, and the suffix does not continue a numeric version.
    private static func containsKey(_ value: [UInt8], key: [UInt8]) -> Bool {
        guard let first = key.first, key.count <= value.count else { return false }
        for start in 0...(value.count - key.count) where value[start] == first {
            guard start == 0 || !value[start - 1].isASCIIAlphanumeric else { continue }
            let end = start + key.count
            if value[start..<end].elementsEqual(key), suffixAllowsMatch(key: key, suffix: value[end...]) {
                return true
            }
        }
        return false
    }

    private static func suffixAllowsMatch(key: [UInt8], suffix: ArraySlice<UInt8>) -> Bool {
        guard let separator = suffix.first else { return true }
        if separator.isASCIIAlphanumeric { return false }
        return !suffixStartsWithNumericModelVersion(key: key, suffix: suffix)
    }

    /// Rejects matches where the suffix looks like a version continuation of a numeric key
    /// (`claude-sonnet-4` + `-5-...`), while allowing 8-digit date suffixes (`-20250514`).
    private static func suffixStartsWithNumericModelVersion(key: [UInt8], suffix: ArraySlice<UInt8>) -> Bool {
        let dateSuffixDigits = 8
        guard let last = key.last, last.isASCIIDigit else { return false }
        guard let separator = suffix.first, separator == UInt8(ascii: "-") || separator == UInt8(ascii: ".") else {
            return false
        }
        let rest = suffix.dropFirst()
        let digitCount = rest.prefix(while: \.isASCIIDigit).count
        guard digitCount > 0 else { return false }
        let afterDigits = rest.dropFirst(digitCount).first
        let isDateSuffix = digitCount == dateSuffixDigits && (afterDigits.map { !$0.isASCIIAlphanumeric } ?? true)
        return !isDateSuffix
    }
}

private extension UInt8 {
    var isASCIIDigit: Bool { self >= UInt8(ascii: "0") && self <= UInt8(ascii: "9") }
    var isASCIIAlphanumeric: Bool {
        isASCIIDigit
            || (self >= UInt8(ascii: "a") && self <= UInt8(ascii: "z"))
            || (self >= UInt8(ascii: "A") && self <= UInt8(ascii: "Z"))
    }
}
