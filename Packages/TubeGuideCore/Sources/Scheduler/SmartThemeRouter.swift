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

/// Structured Stage 1 match output for a single `(video, theme)` pair used by both local and hybrid routers.
public struct LocalCandidateMatch: Sendable, Equatable {
    public var themeId: String
    public var score: Double
    public var hasExplicitIncludeRule: Bool
    public var primaryReason: String

    public init(
        themeId: String,
        score: Double,
        hasExplicitIncludeRule: Bool,
        primaryReason: String
    ) {
        self.themeId = themeId
        self.score = score
        self.hasExplicitIncludeRule = hasExplicitIncludeRule
        self.primaryReason = primaryReason
    }
}

/// Stage 0 + Stage 1 evaluation result for a single candidate video.
public struct LocalVideoAssessment: Sendable, Equatable {
    public var videoId: String
    public var eligibleThemeIds: [String]
    public var allScoredMatches: [LocalCandidateMatch]
    public var acceptedMatches: [LocalCandidateMatch]
    public var isFastAccept: Bool
    public var hasFeedSignals: Bool

    public init(
        videoId: String,
        eligibleThemeIds: [String],
        allScoredMatches: [LocalCandidateMatch],
        acceptedMatches: [LocalCandidateMatch],
        isFastAccept: Bool,
        hasFeedSignals: Bool
    ) {
        self.videoId = videoId
        self.eligibleThemeIds = eligibleThemeIds
        self.allScoredMatches = allScoredMatches
        self.acceptedMatches = acceptedMatches
        self.isFastAccept = isFastAccept
        self.hasFeedSignals = hasFeedSignals
    }

    public var bestLocalScore: Double {
        allScoredMatches.first?.score ?? 0.0
    }
}

/// Full Stage 0 + Stage 1 routing snapshot shared between `SmartThemeRouter` and `HybridSmartThemeRouter`.
public struct LocalRoutingAnalysis: Sendable {
    public var eligibleThemes: [Theme]
    public var assessmentsByVideoId: [String: LocalVideoAssessment]
    public var orderedVideoIds: [String]

    public init(
        eligibleThemes: [Theme],
        assessmentsByVideoId: [String: LocalVideoAssessment],
        orderedVideoIds: [String]
    ) {
        self.eligibleThemes = eligibleThemes
        self.assessmentsByVideoId = assessmentsByVideoId
        self.orderedVideoIds = orderedVideoIds
    }
}

/// Multi-signal, on-device semantic router that automatically assigns Home Feed, Topic Chip,
/// Channel Tag, Watch Later, Up Next, and uncategorized videos into matching themed channels.
///
/// Optimized for `O(V + T)` sentence-embedding computation (precomputing each theme vector and
/// each video vector once) and executed off `@MainActor` inside `routeAndPersist`.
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

    /// Runs Stage 0 hard vetoes + Stage 1 local multi-signal scoring across all eligible videos,
    /// returning structured per-video assessments shared with `HybridSmartThemeRouter`.
    public func analyzeLocal(
        _ context: SmartThemeRoutingContext,
        fastAcceptThreshold: Double = ConfigConstants.geminiLocalFastAcceptConfidence
    ) -> LocalRoutingAnalysis {
        let eligibleThemes = context.themes
            .filter { $0.isActive && !SpecialThemeIDs.isExcludedFromSmartTopicRouting($0.themeId) }
            .sorted { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.themeId < rhs.themeId
            }
        guard !eligibleThemes.isEmpty, !context.videos.isEmpty else {
            return LocalRoutingAnalysis(
                eligibleThemes: eligibleThemes,
                assessmentsByVideoId: [:],
                orderedVideoIds: []
            )
        }

        let videosById = Dictionary(uniqueKeysWithValues: context.videos.map { ($0.videoId, $0) })

        // Build direct theme ownership for every video (used for Up Next source-video affinity
        // and to learn each theme's representative vocabulary & YouTube category distribution).
        var directThemesByVideoId: [String: Set<String>] = [:]
        var assignedCustomChannels: Set<String> = []
        for theme in eligibleThemes {
            let channels = context.channelIdsByTheme[theme.themeId] ?? []
            assignedCustomChannels.formUnion(channels)
        }

        var directVideosByThemeId: [String: [Video]] = [:]
        for video in context.videos {
            var owners: Set<String> = []
            for theme in eligibleThemes {
                let channels = context.channelIdsByTheme[theme.themeId] ?? []
                let excluded = context.excludedChannelIdsByTheme[theme.themeId] ?? []
                if excluded.contains(video.channelId) { continue }
                if channels.contains(video.channelId) || video.discoveryThemeId == theme.themeId {
                    owners.insert(theme.themeId)
                    directVideosByThemeId[theme.themeId, default: []].append(video)
                }
            }
            if !owners.isEmpty {
                directThemesByVideoId[video.videoId] = owners
            }
        }

        let semanticHelper = OnDeviceSemanticSimilarityHelper(enabled: useOnDeviceEmbeddings)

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

            // Strong anchor weights from theme name, topic tags, discovery queries, routing instructions, and include rules.
            for token in Self.tokenize(theme.name) {
                termWeights[token, default: 0] += 4.0
                nameAndQueryTokens.insert(token)
            }
            for tag in theme.topicTags {
                let cleaned = tag.hasPrefix("#") ? String(tag.dropFirst()) : tag
                for token in Self.tokenize(cleaned) {
                    termWeights[token, default: 0] += 3.5
                    nameAndQueryTokens.insert(token)
                }
            }
            for query in theme.discoveryQueries {
                for token in Self.tokenize(query) {
                    termWeights[token, default: 0] += 3.0
                    nameAndQueryTokens.insert(token)
                }
            }
            if let instructions = theme.routingInstructions, !instructions.isEmpty {
                for token in Self.tokenize(instructions).prefix(24) {
                    termWeights[token, default: 0] += 2.0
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
            var themeVideos = directVideosByThemeId[theme.themeId] ?? []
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
            // Precompute theme embedding ONCE per theme (O(T)).
            let referenceEmbedding = semanticHelper.embeddingVector(for: referencePhrase)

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
                    referencePhrase: referencePhrase,
                    referenceEmbedding: referenceEmbedding
                )
            )
        }

        // Compute IDF across theme profiles so generic terms carry low weight.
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

        // Small chip-label vector cache (typically < 30 distinct chip labels across a whole sync).
        var chipEmbeddingCache: [String: NormalizedEmbeddingVector?] = [:]
        func chipVector(for label: String) -> NormalizedEmbeddingVector? {
            let key = label.lowercased()
            if let existing = chipEmbeddingCache[key] {
                return existing
            }
            let computed = semanticHelper.embeddingVector(for: label)
            chipEmbeddingCache[key] = computed
            return computed
        }

        var assessmentsByVideoId: [String: LocalVideoAssessment] = [:]
        var orderedVideoIds: [String] = []
        assessmentsByVideoId.reserveCapacity(min(context.videos.count, 2048))
        orderedVideoIds.reserveCapacity(min(context.videos.count, 2048))

        for video in context.videos {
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

            guard hasFeedSignals || !channelHasCustomTheme else {
                continue
            }

            // Stage 0: determine non-vetoed eligible themes for this video BEFORE computing embeddings.
            var nonVetoedProfiles: [CompiledThemeProfile] = []
            nonVetoedProfiles.reserveCapacity(compiledProfiles.count)
            for profile in compiledProfiles {
                let theme = profile.raw.theme
                if profile.raw.assignedChannelIds.contains(video.channelId)
                    || video.discoveryThemeId == theme.themeId {
                    continue
                }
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
                nonVetoedProfiles.append(profile)
            }

            guard !nonVetoedProfiles.isEmpty else { continue }

            let videoTFIDF = Self.buildVideoTFIDF(
                video: video,
                channelTitle: channel.title,
                idfByToken: idfByToken
            )
            // Precompute video embedding ONCE per eligible video (O(V)), NEVER inside the theme loop!
            let videoEmbedText = Self.buildVideoEmbedText(video: video, channelTitle: channel.title)
            let videoEmbedding = semanticHelper.embeddingVector(for: videoEmbedText)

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

            let descriptionText = video.description ?? ""
            var allScored: [LocalCandidateMatch] = []
            allScored.reserveCapacity(4)

            for profile in nonVetoedProfiles {
                let theme = profile.raw.theme
                var score = 0.0
                var hasExplicitInclude = false
                var reasons: [(priority: Int, text: String)] = []

                // Signal 1: Explicit include keyword rule match.
                let matchedIncludePattern = profile.raw.includePatterns.first { pattern in
                    CandidateFilter.matchesKeywordPattern(pattern, in: video.title, tags: video.tags)
                        || (!descriptionText.isEmpty && CandidateFilter.matchesKeywordPattern(pattern, in: descriptionText, tags: []))
                }
                if let pattern = matchedIncludePattern {
                    hasExplicitInclude = true
                    score += 0.55
                    reasons.append((1, "Matched rule \"\(pattern)\""))
                }

                // Signal 2: Home Feed Topic Chip or Channel Tag label alignment.
                var bestChipScore = 0.0
                var matchedChipLabel: String?
                for label in topicLabels {
                    let cleanedLabel = label.hasPrefix("#") ? String(label.dropFirst()) : label
                    let chipTokens = Set(Self.tokenize(cleanedLabel))
                    guard !chipTokens.isEmpty else { continue }
                    let overlap = chipTokens.intersection(profile.raw.nameAndQueryTokens)
                    var chipSim = overlap.isEmpty
                        ? 0.0
                        : Double(overlap.count) / Double(min(chipTokens.count, max(1, profile.raw.nameAndQueryTokens.count)))
                    if chipSim < 0.5,
                       let cVec = chipVector(for: cleanedLabel),
                       let tVec = profile.raw.referenceEmbedding {
                        chipSim = max(chipSim, NormalizedEmbeddingVector.cosineSimilarity(cVec, tVec))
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

                // Signal 4: Lexical TF-IDF cosine + precomputed on-device embedding similarity.
                let lexicalCosine = Self.cosineSimilarity(
                    videoVector: videoTFIDF.vector,
                    videoNorm: videoTFIDF.norm,
                    themeVector: profile.tfidfVector,
                    themeNorm: profile.vectorNorm
                )
                let directAnchorHits = videoTFIDF.titleAndTagTokens.intersection(profile.raw.nameAndQueryTokens).count
                let anchorBoost = min(0.32, Double(directAnchorHits) * 0.16)

                var semanticSim = lexicalCosine
                if let vVec = videoEmbedding,
                   let tVec = profile.raw.referenceEmbedding {
                    let embedSim = NormalizedEmbeddingVector.cosineSimilarity(vVec, tVec)
                    if embedSim > 0.35 {
                        semanticSim = max(semanticSim, embedSim * 0.85)
                    }
                }

                let textSignal = min(0.68, (semanticSim * 0.72) + anchorBoost)
                if textSignal >= 0.18 {
                    score += textSignal
                    let pct = Int((min(1.0, max(semanticSim, textSignal)) * 100.0).rounded())
                    reasons.append((4, "Topic match for \(theme.name) (\(pct)%)"))
                }

                // Signal 5: YouTube categoryId alignment prior.
                if score > 0.15,
                   let cat = video.categoryId,
                   profile.raw.dominantCategories.contains(cat) {
                    score += 0.10
                }

                let clamped = min(1.0, max(0.0, score))
                if clamped > 0.0 {
                    let primaryReason = reasons.sorted { $0.priority < $1.priority }.first?.text
                        ?? "Matched \(theme.name)"
                    allScored.append(
                        LocalCandidateMatch(
                            themeId: theme.themeId,
                            score: clamped,
                            hasExplicitIncludeRule: hasExplicitInclude,
                            primaryReason: primaryReason
                        )
                    )
                }
            }

            allScored.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.themeId < rhs.themeId
            }

            let accepted = allScored.filter { $0.score >= minConfidence }
            let isFastAccept = accepted.contains { $0.hasExplicitIncludeRule || $0.score >= fastAcceptThreshold }

            orderedVideoIds.append(video.videoId)
            assessmentsByVideoId[video.videoId] = LocalVideoAssessment(
                videoId: video.videoId,
                eligibleThemeIds: nonVetoedProfiles.map(\.raw.theme.themeId),
                allScoredMatches: allScored,
                acceptedMatches: accepted,
                isFastAccept: isFastAccept,
                hasFeedSignals: hasFeedSignals
            )
        }

        return LocalRoutingAnalysis(
            eligibleThemes: eligibleThemes,
            assessmentsByVideoId: assessmentsByVideoId,
            orderedVideoIds: orderedVideoIds
        )
    }

    /// Computes high-confidence local smart theme assignments for eligible candidate videos.
    public func route(_ context: SmartThemeRoutingContext) -> [SmartThemeAssignment] {
        let analysis = analyzeLocal(context)
        var assignments: [SmartThemeAssignment] = []
        for videoId in analysis.orderedVideoIds {
            guard let assessment = analysis.assessmentsByVideoId[videoId],
                  !assessment.acceptedMatches.isEmpty else {
                continue
            }
            for match in assessment.acceptedMatches.prefix(maxThemesPerVideo) {
                assignments.append(
                    SmartThemeAssignment(
                        videoId: videoId,
                        themeId: match.themeId,
                        confidence: match.score,
                        reason: match.primaryReason,
                        assignedAt: context.now,
                        source: .localHeuristic
                    )
                )
            }
        }
        return assignments
    }

    /// Filters candidate videos for fast store-backed routing: always retains feed-sourced videos
    /// and direct-theme profile seed videos while skipping already-watched videos (when
    /// `doNotReplayWatched` is on) and bounding stale non-feed uncategorized rows.
    public static func selectActiveRoutingVideos(
        from allCandidateVideos: [Video],
        feedVideoIds: Set<String>,
        directThemeChannelIds: Set<String>,
        watchHistoryByVideoId: [String: WatchHistoryEntry],
        settings: CurationSettings,
        now: Int,
        maxUncategorizedCount: Int = ConfigConstants.smartRouterMaxUncategorizedVideos
    ) -> [Video] {
        let recencyCutoff: Int? = settings.recencyWindow.durationSeconds.map { now - $0 }
        var selected: [Video] = []
        selected.reserveCapacity(min(allCandidateVideos.count, maxUncategorizedCount + feedVideoIds.count + 512))
        var uncategorizedCount = 0
        var directSeedCountByChannel: [String: Int] = [:]

        for video in allCandidateVideos {
            let isFeed = feedVideoIds.contains(video.videoId)
            let isDirectOwned = directThemeChannelIds.contains(video.channelId) || video.discoveryThemeId != nil

            if isDirectOwned && !isFeed {
                // Keep a compact recent sample per assigned creator so theme TF-IDF profiles stay rich without scanning 20k rows.
                let seen = directSeedCountByChannel[video.channelId, default: 0]
                if seen < 12 {
                    directSeedCountByChannel[video.channelId] = seen + 1
                    selected.append(video)
                }
                continue
            }

            if settings.doNotReplayWatched,
               let history = watchHistoryByVideoId[video.videoId],
               !history.allowReplay,
               history.percentWatched >= settings.watchedThresholdPct {
                continue
            }

            if isFeed {
                selected.append(video)
                continue
            }

            if let cutoff = recencyCutoff, video.publishedAt > 0, video.publishedAt < cutoff {
                continue
            }
            if uncategorizedCount < maxUncategorizedCount {
                uncategorizedCount += 1
                selected.append(video)
            }
        }
        return selected
    }

    /// Loads current store state, routes eligible active feed/uncategorized videos off `@MainActor`,
    /// replaces only `.localHeuristic` assignments (preserving valid cached Gemini rows), and returns count.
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
        var allDirectChannelIds: Set<String> = []
        for theme in topicThemes {
            let assigned = try await store.fetchChannelIds(forTheme: theme.themeId)
            channelIdsByTheme[theme.themeId] = assigned
            allDirectChannelIds.formUnion(assigned)
            excludedByTheme[theme.themeId] = try await store.fetchExcludedChannelIds(forTheme: theme.themeId)
            rulesByTheme[theme.themeId] = try await store.fetchKeywordRules(forTheme: theme.themeId)
        }

        let watchByVideo = Dictionary(uniqueKeysWithValues: watchHistory.map { ($0.videoId, $0) })
        let feedByVideo = Dictionary(grouping: allFeedSignals, by: \.videoId)
        let activeVideos = Self.selectActiveRoutingVideos(
            from: candidateVideos,
            feedVideoIds: Set(feedByVideo.keys),
            directThemeChannelIds: allDirectChannelIds,
            watchHistoryByVideoId: watchByVideo,
            settings: settings,
            now: now
        )

        let context = SmartThemeRoutingContext(
            themes: topicThemes,
            channelsById: Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) }),
            channelIdsByTheme: channelIdsByTheme,
            excludedChannelIdsByTheme: excludedByTheme,
            keywordRulesByTheme: rulesByTheme,
            videos: activeVideos,
            feedSignalsByVideoId: feedByVideo,
            watchHistoryByVideoId: watchByVideo,
            now: now
        )

        let routerCopy = self
        let assignments = await Task.detached(priority: .userInitiated) {
            routerCopy.route(context)
        }.value

        // Preserve any unexpired Gemini-backed assignments unless Gemini is disabled; refresh local rows cleanly.
        for theme in topicThemes {
            if settings.geminiDecisionsEnabled {
                try await store.deleteSmartThemeAssignments(forTheme: theme.themeId, source: .localHeuristic)
            } else {
                try await store.deleteSmartThemeAssignments(forTheme: theme.themeId)
            }
        }
        if !assignments.isEmpty {
            // Avoid overwriting existing Gemini assignments with lower-priority local matches when Gemini is active.
            let toPersist: [SmartThemeAssignment]
            if settings.geminiDecisionsEnabled {
                let existingGeminiKeys = Set(
                    ((try? await store.fetchAllSmartThemeAssignments()) ?? [])
                        .filter { $0.source.isGeminiBacked }
                        .map { "\($0.videoId):\($0.themeId)" }
                )
                toPersist = assignments.filter { !existingGeminiKeys.contains("\($0.videoId):\($0.themeId)") }
            } else {
                toPersist = assignments
            }
            if !toPersist.isEmpty {
                try await store.upsertSmartThemeAssignments(toPersist)
            }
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
        let referenceEmbedding: NormalizedEmbeddingVector?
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
        parts.append(contentsOf: theme.topicTags.prefix(6).map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 })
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

/// Pre-normalized dense embedding vector for fast `O(D)` dot-product cosine similarity.
private struct NormalizedEmbeddingVector: Sendable {
    let unitValues: [Double]

    init?(raw: [Double]) {
        guard !raw.isEmpty else { return nil }
        var sumSq = 0.0
        for v in raw {
            sumSq += v * v
        }
        let norm = sqrt(sumSq)
        guard norm > 1e-9 else { return nil }
        let inv = 1.0 / norm
        self.unitValues = raw.map { $0 * inv }
    }

    static func cosineSimilarity(_ lhs: NormalizedEmbeddingVector, _ rhs: NormalizedEmbeddingVector) -> Double {
        guard lhs.unitValues.count == rhs.unitValues.count else { return 0.0 }
        var dot = 0.0
        for i in 0..<lhs.unitValues.count {
            dot += lhs.unitValues[i] * rhs.unitValues[i]
        }
        return min(1.0, max(0.0, dot))
    }
}

/// Optional on-device semantic helper powered by Apple's `NaturalLanguage` framework.
/// Returns pre-normalized vectors computed once per theme and once per candidate video (`O(V + T)`).
private final class OnDeviceSemanticSimilarityHelper {
    #if canImport(NaturalLanguage)
    private let sentenceEmbedding: NLEmbedding?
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

    func embeddingVector(for text: String) -> NormalizedEmbeddingVector? {
        #if canImport(NaturalLanguage)
        guard let embedding = sentenceEmbedding else { return nil }
        let key = String(text.prefix(240))
        guard !key.isEmpty, let vector = embedding.vector(for: key) else {
            return nil
        }
        return NormalizedEmbeddingVector(raw: vector)
        #else
        _ = text
        return nil
        #endif
    }
}
