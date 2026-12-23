import Foundation
import TubeGuideDomain
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Input snapshot for pure, deterministic smart topic routing across custom themed channels.
public struct SmartThemeRoutingContext: Sendable {
    public var themes: [Theme]
    public var channelsById: [String: Channel]
    public var channelIdsByTheme: [String: Set<String>]
    public var excludedChannelIdsByTheme: [String: Set<String>]
    public var keywordRulesByTheme: [String: [ThemeKeywordRule]]
    public var videos: [Video]
    public var feedSignalsByVideoId: [String: [FeedSignal]]
    public var watchHistoryByVideoId: [String: WatchHistoryEntry]
    public var now: Int

    public init(
        themes: [Theme],
        channelsById: [String: Channel],
        channelIdsByTheme: [String: Set<String>],
        excludedChannelIdsByTheme: [String: Set<String>] = [:],
        keywordRulesByTheme: [String: [ThemeKeywordRule]] = [:],
        videos: [Video],
        feedSignalsByVideoId: [String: [FeedSignal]] = [:],
        watchHistoryByVideoId: [String: WatchHistoryEntry] = [:],
        now: Int
    ) {
        self.themes = themes
        self.channelsById = channelsById
        self.channelIdsByTheme = channelIdsByTheme
        self.excludedChannelIdsByTheme = excludedChannelIdsByTheme
        self.keywordRulesByTheme = keywordRulesByTheme
        self.videos = videos
        self.feedSignalsByVideoId = feedSignalsByVideoId
        self.watchHistoryByVideoId = watchHistoryByVideoId
        self.now = now
    }
}

/// Multi-signal, on-device semantic router that automatically assigns Home Feed, Topic Chip,
/// Watch Later, Up Next, and uncategorized videos into matching themed channels.
///
/// Combines:
/// 1. Explicit include keyword/regex rules (with exclude keyword & excluded-channel hard vetoes),
/// 2. Home Feed Topic Chip label alignment (`FeedSignal.topicLabel`),
/// 3. Related / "Up Next" source-video theme affinity (`FeedSignal.sourceVideoId`),
/// 4. TF-IDF lexical cosine similarity + Apple `NaturalLanguage` on-device sentence/word embeddings,
/// 5. YouTube `categoryId` alignment prior (modest tie-breaker when text/chip/source signal exists).
public struct SmartThemeRouter: Sendable {
    public let minConfidence: Double
    public let maxThemesPerVideo: Int
    public let useOnDeviceEmbeddings: Bool

    public init(
        minConfidence: Double = ConfigConstants.smartThemeMinConfidence,
        maxThemesPerVideo: Int = 2,
        useOnDeviceEmbeddings: Bool = true
    ) {
        self.minConfidence = min(1.0, max(0.0, minConfidence))
        self.maxThemesPerVideo = max(1, maxThemesPerVideo)
        self.useOnDeviceEmbeddings = useOnDeviceEmbeddings
    }

    /// Computes high-confidence smart theme assignments for eligible candidate videos.
    public func route(_ context: SmartThemeRoutingContext) -> [SmartThemeAssignment] {
        let eligibleThemes = context.themes
            .filter { $0.isActive && !SpecialThemeIDs.isExcludedFromSmartTopicRouting($0.themeId) }
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.themeId < rhs.themeId
            }
        guard !eligibleThemes.isEmpty, !context.videos.isEmpty else { return [] }

        let videosById = Dictionary(uniqueKeysWithValues: context.videos.map { ($0.videoId, $0) })

        // Build direct theme ownership for every video (used for Up Next source-video affinity
        // and to learn each theme's representative vocabulary & YouTube category distribution).
        var directThemesByVideoId: [String: Set<String>] = [:]
        var assignedCustomChannels: Set<String> = []
        for theme in eligibleThemes {
            let channels = context.channelIdsByTheme[theme.themeId] ?? []
            assignedCustomChannels.formUnion(channels)
        }

        for video in context.videos {
            var owners: Set<String> = []
            for theme in eligibleThemes {
                let channels = context.channelIdsByTheme[theme.themeId] ?? []
                let excluded = context.excludedChannelIdsByTheme[theme.themeId] ?? []
                if excluded.contains(video.channelId) { continue }
                if channels.contains(video.channelId) || video.discoveryThemeId == theme.themeId {
                    owners.insert(theme.themeId)
                }
            }
            if !owners.isEmpty {
                directThemesByVideoId[video.videoId] = owners
            }
        }

        // Build per-theme token frequency profiles and corpus document frequencies for TF-IDF.
        var rawProfiles: [RawThemeProfile] = []
        rawProfiles.reserveCapacity(eligibleThemes.count)

        for theme in eligibleThemes {
            let rules = context.keywordRulesByTheme[theme.themeId] ?? []
            let includePatterns = rules.filter { $0.ruleType == .include }.map(\.pattern)
            let excludePatterns = rules.filter { $0.ruleType == .exclude }.map(\.pattern)
            let assignedChannelIds = context.channelIdsByTheme[theme.themeId] ?? []
            let excludedChannelIds = context.excludedChannelIdsByTheme[theme.themeId] ?? []

            var termWeights: [String: Double] = [:]
            var nameAndQueryTokens: Set<String> = []
            var categoryCounts: [String: Int] = [:]
            var categoryTotal = 0

            // Strong anchor weights from theme name, discovery queries, and include keyword rules.
            let nameTokens = Self.tokenize(theme.name)
            for token in nameTokens {
                termWeights[token, default: 0] += 4.0
                nameAndQueryTokens.insert(token)
            }
            for query in theme.discoveryQueries {
                for token in Self.tokenize(query) {
                    termWeights[token, default: 0] += 3.0
                    nameAndQueryTokens.insert(token)
                }
            }
            for pattern in includePatterns where !(pattern.hasPrefix("/") && pattern.hasSuffix("/")) {
                for token in Self.tokenize(pattern) {
                    termWeights[token, default: 0] += 3.0
                    nameAndQueryTokens.insert(token)
                }
            }

            // Representative vocabulary from assigned channels' titles & videos in this theme.
            for channelId in assignedChannelIds {
                if let channel = context.channelsById[channelId] {
                    for token in Self.tokenize(channel.title) {
                        termWeights[token, default: 0] += 1.5
                    }
                }
            }

            // Sample up to 80 recent/watched videos already belonging to this theme to build
            // its lexical centroid and YouTube category distribution.
            var themeVideos: [Video] = []
            for video in context.videos {
                guard directThemesByVideoId[video.videoId]?.contains(theme.themeId) == true else { continue }
                themeVideos.append(video)
            }
            themeVideos.sort { lhs, rhs in
                let lhsWatched = context.watchHistoryByVideoId[lhs.videoId] != nil
                let rhsWatched = context.watchHistoryByVideoId[rhs.videoId] != nil
                if lhsWatched != rhsWatched { return lhsWatched }
                if lhs.publishedAt != rhs.publishedAt { return lhs.publishedAt > rhs.publishedAt }
                return lhs.videoId < rhs.videoId
            }

            for video in themeVideos.prefix(80) {
                let watchBoost = context.watchHistoryByVideoId[video.videoId] != nil ? 1.5 : 1.0
                for token in Self.tokenize(video.title) {
                    termWeights[token, default: 0] += 1.0 * watchBoost
                }
                for tag in video.tags.prefix(12) {
                    for token in Self.tokenize(tag) {
                        termWeights[token, default: 0] += 0.65 * watchBoost
                    }
                }
                if let cat = video.categoryId?.trimmingCharacters(in: .whitespacesAndNewlines), !cat.isEmpty {
                    categoryCounts[cat, default: 0] += 1
                    categoryTotal += 1
                }
            }

            var dominantCategories: Set<String> = []
            if categoryTotal >= 2 {
                for (cat, count) in categoryCounts {
                    if count >= 2 && (Double(count) / Double(categoryTotal)) >= 0.25 {
                        dominantCategories.insert(cat)
                    }
                }
            }

            let referencePhrase = Self.buildReferencePhrase(
                theme: theme,
                includePatterns: includePatterns,
                topTerms: termWeights
            )

            rawProfiles.append(
                RawThemeProfile(
                    theme: theme,
                    assignedChannelIds: assignedChannelIds,
                    excludedChannelIds: excludedChannelIds,
                    includePatterns: includePatterns,
                    excludePatterns: excludePatterns,
                    nameAndQueryTokens: nameAndQueryTokens,
                    termWeights: termWeights,
                    dominantCategories: dominantCategories,
                    referencePhrase: referencePhrase
                )
            )
        }

        // Compute IDF across theme profiles so generic terms ("video", "new", "episode") carry low weight.
        let themeCount = Double(rawProfiles.count)
        var docFreq: [String: Int] = [:]
        for profile in rawProfiles {
            for token in profile.termWeights.keys {
                docFreq[token, default: 0] += 1
            }
        }
        var idfByToken: [String: Double] = [:]
        idfByToken.reserveCapacity(docFreq.count)
        for (token, df) in docFreq {
            idfByToken[token] = log((themeCount + 1.5) / (Double(df) + 0.5)) + 0.5
        }

        let compiledProfiles: [CompiledThemeProfile] = rawProfiles.map { raw in
            var tfidf: [String: Double] = [:]
            tfidf.reserveCapacity(raw.termWeights.count)
            var sumSq = 0.0
            for (token, rawWeight) in raw.termWeights {
                let weight = log(1.0 + rawWeight) * (idfByToken[token] ?? 1.0)
                tfidf[token] = weight
                sumSq += weight * weight
            }
            return CompiledThemeProfile(
                raw: raw,
                tfidfVector: tfidf,
                vectorNorm: sqrt(sumSq)
            )
        }

        let semanticHelper = OnDeviceSemanticSimilarityHelper(enabled: useOnDeviceEmbeddings)

        var assignments: [SmartThemeAssignment] = []

        for video in context.videos {
            // Skip unavailable, dismissed, live/upcoming, or unenriched stubs.
            guard !video.isUnavailable, !video.isLiveOrUpcoming, !video.isDismissed else {
                continue
            }
            guard video.rawDurationSec > 0 else { continue }
            guard let channel = context.channelsById[video.channelId], !channel.isBlocked else {
                continue
            }

            let signals = context.feedSignalsByVideoId[video.videoId] ?? []
            let hasFeedSignals = !signals.isEmpty
            let channelHasCustomTheme = assignedCustomChannels.contains(video.channelId)

            // Route feed-sourced videos (Home, Topic Chips, Watch Later, Up Next, Sub Feed)
            // plus uncategorized videos whose creator is not yet assigned to any custom theme.
            guard hasFeedSignals || !channelHasCustomTheme else {
                continue
            }

            let videoTFIDF = Self.buildVideoTFIDF(
                video: video,
                channelTitle: channel.title,
                idfByToken: idfByToken
            )
            let videoEmbedText = Self.buildVideoEmbedText(video: video, channelTitle: channel.title)

            // Collect topic chip labels and Up Next source themes once per video.
            let topicLabels: [String] = signals.compactMap { signal in
                guard let label = signal.topicLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty else {
                    return nil
                }
                return label
            }
            let upNextSourceIds: [String] = signals.compactMap { signal in
                guard signal.source == .relatedUpNext,
                      let sourceId = signal.sourceVideoId,
                      !sourceId.isEmpty else {
                    return nil
                }
                return sourceId
            }

            var scoredMatches: [(themeId: String, confidence: Double, reason: String)] = []

            for profile in compiledProfiles {
                let theme = profile.raw.theme

                // Skip themes that already directly include this video via channel or discoveryThemeId.
                if profile.raw.assignedChannelIds.contains(video.channelId)
                    || video.discoveryThemeId == theme.themeId {
                    continue
                }

                // Hard vetoes: per-theme channel exclusion, duration bounds, Shorts policy, exclude rules.
                if profile.raw.excludedChannelIds.contains(video.channelId) {
                    continue
                }
                if video.rawDurationSec < theme.minDurationSec || video.rawDurationSec > theme.maxDurationSec {
                    continue
                }
                if !theme.allowShorts && video.isShort {
                    continue
                }
                if profile.raw.excludePatterns.contains(where: { pattern in
                    CandidateFilter.matchesKeywordPattern(pattern, in: video.title, tags: video.tags)
                }) {
                    continue
                }

                var score = 0.0
                var reasons: [(priority: Int, text: String)] = []

                // Signal 1: Explicit include keyword rule match (title, tags, or description snippet).
                let descriptionText = video.description ?? ""
                let matchedIncludePattern = profile.raw.includePatterns.first { pattern in
                    CandidateFilter.matchesKeywordPattern(pattern, in: video.title, tags: video.tags)
                        || (!descriptionText.isEmpty && CandidateFilter.matchesKeywordPattern(pattern, in: descriptionText, tags: []))
                }
                if let pattern = matchedIncludePattern {
                    score += 0.55
                    reasons.append((1, "Matched rule \"\(pattern)\""))
                }

                // Signal 2: Home Feed Topic Chip label alignment.
                var bestChipScore = 0.0
                var matchedChipLabel: String?
                for label in topicLabels {
                    let chipTokens = Set(Self.tokenize(label))
                    guard !chipTokens.isEmpty else { continue }
                    let overlap = chipTokens.intersection(profile.raw.nameAndQueryTokens)
                    var chipSim = overlap.isEmpty
                        ? 0.0
                        : Double(overlap.count) / Double(min(chipTokens.count, max(1, profile.raw.nameAndQueryTokens.count)))
                    if chipSim < 0.5, let embedSim = semanticHelper.similarity(between: label, and: profile.raw.referencePhrase) {
                        chipSim = max(chipSim, embedSim)
                    }
                    if chipSim > bestChipScore {
                        bestChipScore = chipSim
                        matchedChipLabel = label
                    }
                }
                if bestChipScore >= 0.45, let chipLabel = matchedChipLabel {
                    score += 0.52 * min(1.0, bestChipScore)
                    reasons.append((2, "Topic chip: \(chipLabel)"))
                }

                // Signal 3: Related / Up Next source-video theme affinity.
                let matchedUpNextSource = upNextSourceIds.first { sourceId in
                    if directThemesByVideoId[sourceId]?.contains(theme.themeId) == true {
                        return true
                    }
                    if let sourceVideo = videosById[sourceId],
                       profile.raw.assignedChannelIds.contains(sourceVideo.channelId) {
                        return true
                    }
                    return false
                }
                if matchedUpNextSource != nil {
                    score += 0.48
                    reasons.append((3, "Up Next from \(theme.name)"))
                }

                // Signal 4: Lexical TF-IDF cosine + on-device NaturalLanguage embedding similarity.
                let lexicalCosine = Self.cosineSimilarity(
                    videoVector: videoTFIDF.vector,
                    videoNorm: videoTFIDF.norm,
                    themeVector: profile.tfidfVector,
                    themeNorm: profile.vectorNorm
                )
                let directAnchorHits = videoTFIDF.titleAndTagTokens.intersection(profile.raw.nameAndQueryTokens).count
                let anchorBoost = min(0.32, Double(directAnchorHits) * 0.16)

                var semanticSim = lexicalCosine
                if let embedSim = semanticHelper.similarity(between: videoEmbedText, and: profile.raw.referencePhrase),
                   embedSim > 0.35 {
                    semanticSim = max(semanticSim, embedSim * 0.85)
                }

                let textSignal = min(0.68, (semanticSim * 0.72) + anchorBoost)
                if textSignal >= 0.18 {
                    score += textSignal
                    let pct = Int((min(1.0, max(semanticSim, textSignal)) * 100.0).rounded())
                    reasons.append((4, "Topic match for \(theme.name) (\(pct)%)"))
                }

                // Signal 5: YouTube categoryId alignment prior (only reinforces an existing match).
                if score > 0.15,
                   let cat = video.categoryId,
                   profile.raw.dominantCategories.contains(cat) {
                    score += 0.10
                }

                let clamped = min(1.0, max(0.0, score))
                guard clamped >= minConfidence else { continue }

                let primaryReason = reasons.sorted { $0.priority < $1.priority }.first?.text
                    ?? "Matched \(theme.name)"
                scoredMatches.append((themeId: theme.themeId, confidence: clamped, reason: primaryReason))
            }

            guard !scoredMatches.isEmpty else { continue }
            scoredMatches.sort { lhs, rhs in
                if lhs.confidence != rhs.confidence {
                    return lhs.confidence > rhs.confidence
                }
                return lhs.themeId < rhs.themeId
            }

            for match in scoredMatches.prefix(maxThemesPerVideo) {
                assignments.append(
                    SmartThemeAssignment(
                        videoId: video.videoId,
                        themeId: match.themeId,
                        confidence: match.confidence,
                        reason: match.reason,
                        assignedAt: context.now
                    )
                )
            }
        }

        return assignments
    }

    /// Loads current store state, routes eligible feed/uncategorized videos into active topic themes,
    /// clears stale assignments for active topic themes, and persists fresh `SmartThemeAssignment` rows.
    @discardableResult
    public func routeAndPersist(
        in store: any DatabaseStore,
        now: Int
    ) async throws -> Int {
        let settings = try await store.fetchCurationSettings()
        guard settings.autoRouteFeedVideosToThemes else { return 0 }

        let activeThemes = try await store.fetchActiveThemes()
        let topicThemes = activeThemes.filter { !SpecialThemeIDs.isExcludedFromSmartTopicRouting($0.themeId) }
        guard !topicThemes.isEmpty else { return 0 }

        let allChannels = try await store.fetchAllChannels()
        let candidateVideos = try await store.fetchCandidateVideos()
        let watchHistory = try await store.fetchAllWatchHistory()
        let signalCutoff = now - ConfigConstants.feedSignalRetentionSec
        let allFeedSignals = try await store.fetchAllFeedSignals(since: signalCutoff)

        var channelIdsByTheme: [String: Set<String>] = [:]
        var excludedByTheme: [String: Set<String>] = [:]
        var rulesByTheme: [String: [ThemeKeywordRule]] = [:]
        for theme in topicThemes {
            channelIdsByTheme[theme.themeId] = try await store.fetchChannelIds(forTheme: theme.themeId)
            excludedByTheme[theme.themeId] = try await store.fetchExcludedChannelIds(forTheme: theme.themeId)
            rulesByTheme[theme.themeId] = try await store.fetchKeywordRules(forTheme: theme.themeId)
        }

        let context = SmartThemeRoutingContext(
            themes: topicThemes,
            channelsById: Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) }),
            channelIdsByTheme: channelIdsByTheme,
            excludedChannelIdsByTheme: excludedByTheme,
            keywordRulesByTheme: rulesByTheme,
            videos: candidateVideos,
            feedSignalsByVideoId: Dictionary(grouping: allFeedSignals, by: \.videoId),
            watchHistoryByVideoId: Dictionary(uniqueKeysWithValues: watchHistory.map { ($0.videoId, $0) }),
            now: now
        )

        let assignments = route(context)

        // Clear prior smart assignments for each evaluated topic theme so channel exclusions
        // or updated keyword rules take effect cleanly, then upsert the fresh assignments.
        for theme in topicThemes {
            try await store.deleteSmartThemeAssignments(forTheme: theme.themeId)
        }
        if !assignments.isEmpty {
            try await store.upsertSmartThemeAssignments(assignments)
        }
        try await store.pruneSmartThemeAssignments(olderThan: signalCutoff)
        return assignments.count
    }

    // MARK: - Tokenization & Similarity Helpers

    private struct RawThemeProfile {
        let theme: Theme
        let assignedChannelIds: Set<String>
        let excludedChannelIds: Set<String>
        let includePatterns: [String]
        let excludePatterns: [String]
        let nameAndQueryTokens: Set<String>
        let termWeights: [String: Double]
        let dominantCategories: Set<String>
        let referencePhrase: String
    }

    private struct CompiledThemeProfile {
        let raw: RawThemeProfile
        let tfidfVector: [String: Double]
        let vectorNorm: Double
    }

    private struct VideoTFIDF {
        let vector: [String: Double]
        let norm: Double
        let titleAndTagTokens: Set<String>
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "best", "by", "can", "channel",
        "day", "do", "ep", "episode", "for", "from", "full", "get", "guide", "have",
        "here", "how", "i", "in", "into", "is", "it", "its", "just", "like", "live",
        "made", "make", "me", "more", "most", "my", "new", "not", "now", "of", "official",
        "on", "one", "only", "or", "our", "out", "over", "part", "real", "review",
        "show", "so", "some", "that", "the", "their", "them", "they", "this", "time",
        "to", "top", "try", "up", "us", "use", "using", "very", "video", "videos",
        "vs", "watch", "watching", "we", "what", "when", "where", "why", "will", "with",
        "you", "your", "youtube"
    ]

    public static func tokenize(_ text: String) -> [String] {
        let folded = text
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var tokens: [String] = []
        var current = ""
        current.reserveCapacity(16)

        func flush() {
            if current.count >= 2 && !stopWords.contains(current) {
                let normalized = stemSimplePlural(current)
                if normalized.count >= 2 && !stopWords.contains(normalized) {
                    tokens.append(normalized)
                }
            }
            current.removeAll(keepingCapacity: true)
        }

        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                flush()
            }
        }
        if !current.isEmpty {
            flush()
        }
        return tokens
    }

    private static func stemSimplePlural(_ token: String) -> String {
        guard token.count >= 5 else { return token }
        if token.hasSuffix("ies") {
            return String(token.dropLast(3)) + "y"
        }
        if token.hasSuffix("s") && !token.hasSuffix("ss") && !token.hasSuffix("us") && !token.hasSuffix("is") {
            return String(token.dropLast())
        }
        return token
    }

    private static func buildVideoTFIDF(
        video: Video,
        channelTitle: String,
        idfByToken: [String: Double]
    ) -> VideoTFIDF {
        var rawCounts: [String: Double] = [:]
        var titleAndTagTokens: Set<String> = []

        for token in tokenize(video.title) {
            rawCounts[token, default: 0] += 2.5
            titleAndTagTokens.insert(token)
        }
        for tag in video.tags.prefix(15) {
            for token in tokenize(tag) {
                rawCounts[token, default: 0] += 1.5
                titleAndTagTokens.insert(token)
            }
        }
        if let desc = video.description, !desc.isEmpty {
            for token in tokenize(String(desc.prefix(320))) {
                rawCounts[token, default: 0] += 0.6
            }
        }
        for token in tokenize(channelTitle) {
            rawCounts[token, default: 0] += 1.0
        }

        var vector: [String: Double] = [:]
        vector.reserveCapacity(rawCounts.count)
        var sumSq = 0.0
        for (token, count) in rawCounts {
            let weight = log(1.0 + count) * (idfByToken[token] ?? 1.0)
            vector[token] = weight
            sumSq += weight * weight
        }
        return VideoTFIDF(vector: vector, norm: sqrt(sumSq), titleAndTagTokens: titleAndTagTokens)
    }

    private static func cosineSimilarity(
        videoVector: [String: Double],
        videoNorm: Double,
        themeVector: [String: Double],
        themeNorm: Double
    ) -> Double {
        guard videoNorm > 1e-9, themeNorm > 1e-9 else { return 0.0 }
        let (smaller, larger) = videoVector.count <= themeVector.count
            ? (videoVector, themeVector)
            : (themeVector, videoVector)
        var dot = 0.0
        for (token, weight) in smaller {
            if let other = larger[token] {
                dot += weight * other
            }
        }
        return min(1.0, max(0.0, dot / (videoNorm * themeNorm)))
    }

    private static func buildReferencePhrase(
        theme: Theme,
        includePatterns: [String],
        topTerms: [String: Double]
    ) -> String {
        var parts: [String] = [theme.name]
        parts.append(contentsOf: theme.discoveryQueries.prefix(4))
        parts.append(contentsOf: includePatterns.filter { !($0.hasPrefix("/") && $0.hasSuffix("/")) }.prefix(4))
        let sortedTop = topTerms
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(8)
            .map(\.key)
        parts.append(contentsOf: sortedTop)
        return parts.joined(separator: " ")
    }

    private static func buildVideoEmbedText(video: Video, channelTitle: String) -> String {
        var parts: [String] = [video.title]
        if !channelTitle.isEmpty {
            parts.append(channelTitle)
        }
        if !video.tags.isEmpty {
            parts.append(video.tags.prefix(5).joined(separator: " "))
        }
        return parts.joined(separator: " ")
    }
}

/// Optional on-device semantic similarity powered by Apple's `NaturalLanguage` framework.
/// Gracefully returns `nil` whenever on-device embedding assets are unavailable or disabled.
private final class OnDeviceSemanticSimilarityHelper {
    #if canImport(NaturalLanguage)
    private let sentenceEmbedding: NLEmbedding?
    private var vectorCache: [String: [Double]] = [:]
    #endif

    init(enabled: Bool) {
        #if canImport(NaturalLanguage)
        if enabled {
            self.sentenceEmbedding = NLEmbedding.sentenceEmbedding(for: .english)
        } else {
            self.sentenceEmbedding = nil
        }
        #else
        _ = enabled
        #endif
    }

    func similarity(between lhs: String, and rhs: String) -> Double? {
        #if canImport(NaturalLanguage)
        guard let embedding = sentenceEmbedding else { return nil }
        guard let v1 = cachedVector(for: lhs, embedding: embedding),
              let v2 = cachedVector(for: rhs, embedding: embedding),
              v1.count == v2.count, !v1.isEmpty else {
            return nil
        }
        var dot = 0.0
        var n1 = 0.0
        var n2 = 0.0
        for i in 0..<v1.count {
            dot += v1[i] * v2[i]
            n1 += v1[i] * v1[i]
            n2 += v2[i] * v2[i]
        }
        let denom = sqrt(n1) * sqrt(n2)
        guard denom > 1e-9 else { return nil }
        // Cosine similarity in [-1, 1]; clamp negative values to 0.
        return min(1.0, max(0.0, dot / denom))
        #else
        _ = lhs
        _ = rhs
        return nil
        #endif
    }

    #if canImport(NaturalLanguage)
    private func cachedVector(for text: String, embedding: NLEmbedding) -> [Double]? {
        let key = String(text.prefix(240))
        if let cached = vectorCache[key] {
            return cached
        }
        guard let vector = embedding.vector(for: key) else {
            return nil
        }
        if vectorCache.count < 512 {
            vectorCache[key] = vector
        }
        return vector
    }
    #endif
}
