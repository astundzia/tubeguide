import CryptoKit
import Foundation
import TubeGuideDomain

/// Computes deterministic canonical SHA-256 hashes for theme routing rubrics and video metadata
/// so cached Gemini Decisions verdicts survive cosmetic UI changes (reordering, colors, icons)
/// while invalidating immediately when a theme's rules, tags, or routing instructions change.
public enum ThemeProfileHasher: Sendable {
    /// Bump if prompt semantics change in a way that should invalidate old cached verdicts.
    public static let schemaVersion: Int = 1

    private struct CanonicalThemeRubricEntry: Codable {
        let schemaVersion: Int
        let themeId: String
        let name: String
        let routingInstructions: String
        let topicTags: [String]
        let discoveryQueries: [String]
        let includeKeywords: [String]
        let excludeKeywords: [String]
        let preferredLanguage: String?
    }

    private struct CanonicalVideoContentEntry: Codable {
        let title: String
        let channelTitle: String
        let categoryId: String
        let tags: [String]
        let descriptionPrefix: String
        let topicLabels: [String]
    }

    /// Computes a per-theme canonical SHA-256 profile hash so editing one theme invalidates ONLY that theme's cache.
    /// Intentionally excludes `filterSyntheticAndFakeStories` and `geminiQualityFilterEnabled` so toggling
    /// video-level quality/authenticity filters does not invalidate valid theme-fit verdicts across all channels.
    public static func computeThemeProfileHash(
        theme: Theme,
        keywordRules: [ThemeKeywordRule],
        fallbackRoutingInstructions: String? = nil,
        preferredLanguage: VideoLanguagePreference = .any,
        filterSyntheticAndFakeStories: Bool = true
    ) -> String {
        _ = filterSyntheticAndFakeStories
        let rawInstructions = Theme.normalizeRoutingInstructions(theme.routingInstructions)
            ?? Theme.normalizeRoutingInstructions(fallbackRoutingInstructions)
        let normalizedInstructions = normalizeText(rawInstructions)
        let includeKeywords = normalizeSortedUnique(
            keywordRules.filter { $0.ruleType == .include }.map(\.pattern)
        )
        let excludeKeywords = normalizeSortedUnique(
            keywordRules.filter { $0.ruleType == .exclude }.map(\.pattern)
        )
        let entry = CanonicalThemeRubricEntry(
            schemaVersion: schemaVersion,
            themeId: theme.themeId,
            name: normalizeText(theme.name),
            routingInstructions: normalizedInstructions,
            topicTags: normalizeSortedUnique(theme.topicTags),
            discoveryQueries: normalizeSortedUnique(theme.discoveryQueries),
            includeKeywords: includeKeywords,
            excludeKeywords: excludeKeywords,
            preferredLanguage: preferredLanguage.isoCode
        )
        return sha256Hex(of: entry)
    }

    /// Computes a short 16-hex content fingerprint for a video's classification inputs.
    public static func computeVideoContentHash(
        video: Video,
        channelTitle: String,
        feedSignals: [FeedSignal]
    ) -> String {
        let topicLabels = normalizeSortedUnique(feedSignals.compactMap(\.topicLabel))
        let tags = normalizeSortedUnique(Array(video.tags.prefix(12)))
        let descPrefix = normalizeText(video.description.map { String($0.prefix(320)) })
        let entry = CanonicalVideoContentEntry(
            title: normalizeText(video.title),
            channelTitle: normalizeText(channelTitle),
            categoryId: normalizeText(video.categoryId),
            tags: tags,
            descriptionPrefix: descPrefix,
            topicLabels: topicLabels
        )
        return String(sha256Hex(of: entry).prefix(16))
    }

    internal static func normalizeText(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeSortedUnique(_ items: [String]) -> [String] {
        let normalized = items
            .map { normalizeText($0).lowercased() }
            .filter { !$0.isEmpty }
        return Array(Set(normalized)).sorted()
    }

    private static func sha256Hex<T: Encodable>(of value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(value)) ?? Data()
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
