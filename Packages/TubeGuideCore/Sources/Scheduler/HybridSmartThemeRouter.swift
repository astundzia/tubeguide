import Foundation
import TubeGuideDomain

/// Coordinates optional Stage 2 Google Gemini Decisions routing on top of Stage 1 on-device `SmartThemeRouter`.
///
/// Strictly opt-in: when `settings.geminiDecisionsEnabled == false`, or no local API key is configured,
/// or `client == nil`, executes zero network calls and falls back cleanly to local `SmartThemeRouter`.
public struct HybridSmartThemeRouter: Sendable {
    private let localRouter: SmartThemeRouter
    private let promptBuilder: GeminiDecisionsPromptBuilder
    private let merger: GeminiDecisionMerger

    public init(
        localRouter: SmartThemeRouter = SmartThemeRouter(),
        promptBuilder: GeminiDecisionsPromptBuilder = GeminiDecisionsPromptBuilder(),
        merger: GeminiDecisionMerger = GeminiDecisionMerger()
    ) {
        self.localRouter = localRouter
        self.promptBuilder = promptBuilder
        self.merger = merger
    }

    /// Runs full hybrid routing (or zero-API cached re-materialization when `allowNetworkCalls == false`),
    /// persisting positive & negative verdicts to `gemini_routing_cache`, recording usage metrics,
    /// and atomically materializing `smart_theme_assignments`.
    @discardableResult
    public func routeAndPersist(
        in store: any DatabaseStore,
        now: Int,
        client: (any GeminiDecisionsClienting)?,
        thumbnailFetcher: (any VideoThumbnailFetching)? = nil,
        targetThemeIds: Set<String>? = nil,
        bypassCache: Bool = false,
        allowNetworkCalls: Bool = true,
        fallbackRoutingInstructions: [String: String] = [:],
        onProgress: (@Sendable (Double, String) async -> Void)? = nil
    ) async throws -> SmartRoutingRunSummary {
        try Task.checkCancellation()
        let settings = try await store.fetchCurationSettings()
        guard settings.autoRouteFeedVideosToThemes else {
            return SmartRoutingRunSummary()
        }

        let activeThemes = try await store.fetchActiveThemes()
        let topicThemes = activeThemes.filter { !SpecialThemeIDs.isExcludedFromSmartTopicRouting($0.themeId) }
        guard !topicThemes.isEmpty else {
            return SmartRoutingRunSummary()
        }
        let topicThemeIds = topicThemes.map(\.themeId)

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

        let channelsById = Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) })
        let watchByVideo = Dictionary(uniqueKeysWithValues: watchHistory.map { ($0.videoId, $0) })
        let feedByVideo = Dictionary(grouping: allFeedSignals, by: \.videoId)

        let activeVideos = SmartThemeRouter.selectActiveRoutingVideos(
            from: candidateVideos,
            feedVideoIds: Set(feedByVideo.keys),
            directThemeChannelIds: allDirectChannelIds,
            watchHistoryByVideoId: watchByVideo,
            settings: settings,
            now: now
        )

        let routingContext = SmartThemeRoutingContext(
            themes: topicThemes,
            channelsById: channelsById,
            channelIdsByTheme: channelIdsByTheme,
            excludedChannelIdsByTheme: excludedByTheme,
            keywordRulesByTheme: rulesByTheme,
            videos: activeVideos,
            feedSignalsByVideoId: feedByVideo,
            watchHistoryByVideoId: watchByVideo,
            preferredVideoLanguage: settings.preferredVideoLanguage,
            filterSyntheticAndFakeStories: settings.filterSyntheticAndFakeStories,
            avoidLivestreamsAndReplays: settings.avoidLivestreamsAndReplays,
            now: now
        )

        // Stage 0 + Stage 1 off @MainActor.
        let routerCopy = localRouter
        let localAnalysis = await Task.detached(priority: .userInitiated) {
            routerCopy.analyzeLocal(routingContext)
        }.value
        try Task.checkCancellation()

        let videosById = Dictionary(uniqueKeysWithValues: activeVideos.map { ($0.videoId, $0) })
        let subscribedVideoIds = Set(activeVideos.compactMap { video in
            (channelsById[video.channelId]?.isSubscribed == true) ? video.videoId : nil
        })

        // Determine if Gemini routing should materialize cached/network verdicts or fall back purely to local.
        let geminiEnabled = settings.geminiDecisionsEnabled
        let geminiNetworkReady: Bool
        if geminiEnabled, allowNetworkCalls, let client {
            geminiNetworkReady = await client.isConfigured()
        } else {
            geminiNetworkReady = false
        }

        // Fast-path when Gemini is disabled (or unconfigured when network calls are required).
        if !geminiEnabled || (allowNetworkCalls && !geminiNetworkReady) {
            var localAssignments: [SmartThemeAssignment] = []
            for videoId in localAnalysis.orderedVideoIds {
                guard let assessment = localAnalysis.assessmentsByVideoId[videoId] else { continue }
                for match in assessment.acceptedMatches.prefix(localRouter.maxThemesPerVideo) {
                    localAssignments.append(
                        SmartThemeAssignment(
                            videoId: videoId,
                            themeId: match.themeId,
                            confidence: match.score,
                            reason: match.primaryReason,
                            assignedAt: now,
                            source: .localHeuristic
                        )
                    )
                }
            }
            try Task.checkCancellation()
            try await store.replaceSmartThemeAssignments(
                forThemeIds: topicThemeIds,
                replacingOnlySource: nil,
                preservingGeminiBacked: false,
                with: localAssignments,
                pruneOlderThan: signalCutoff
            )
            return SmartRoutingRunSummary(
                totalAssigned: localAssignments.count,
                localAssigned: localAssignments.count,
                didFallbackToLocal: geminiEnabled
            )
        }

        // Stage 2: Per-theme profile hashes + TTL-enforced cache lookup.
        let model = settings.geminiDecisionsModel
        let useThumbnails = settings.geminiIncludeThumbnails && thumbnailFetcher != nil

        var themeProfileHashByThemeId: [String: String] = [:]
        for theme in topicThemes {
            let hash = ThemeProfileHasher.computeThemeProfileHash(
                theme: theme,
                keywordRules: rulesByTheme[theme.themeId] ?? [],
                fallbackRoutingInstructions: fallbackRoutingInstructions[theme.themeId],
                preferredLanguage: settings.preferredVideoLanguage
            )
            themeProfileHashByThemeId[theme.themeId] = hash
            // Prune obsolete cache rows for this theme when its rules/tags/instructions changed.
            try? await store.deleteGeminiRoutingCache(forTheme: theme.themeId, keepingProfileHash: hash)
        }

        var candidateVideoIdsForGemini: [String] = []
        for videoId in localAnalysis.orderedVideoIds {
            guard let assessment = localAnalysis.assessmentsByVideoId[videoId] else { continue }
            switch settings.geminiRoutingMode {
            case .hybrid:
                if !assessment.isFastAccept {
                    candidateVideoIdsForGemini.append(videoId)
                }
            case .verifyAndAugment, .geminiPrimary:
                candidateVideoIdsForGemini.append(videoId)
            }
        }

        var videoContentHashById: [String: String] = [:]
        for videoId in localAnalysis.orderedVideoIds {
            if let video = videosById[videoId] {
                let channelTitle = channelsById[video.channelId]?.title ?? ""
                videoContentHashById[videoId] = ThemeProfileHasher.computeVideoContentHash(
                    video: video,
                    channelTitle: channelTitle,
                    feedSignals: feedByVideo[videoId] ?? []
                )
            }
        }

        let positiveCutoff = now - ConfigConstants.geminiCachePositiveTTLSec
        let negativeCutoff = now - ConfigConstants.geminiCacheNegativeTTLSec

        let cachedRows = (try? await store.fetchGeminiRoutingCache(
            forVideos: localAnalysis.orderedVideoIds,
            model: model,
            usedThumbnail: nil
        )) ?? []

        // Keep both exact thumbnail-compatible cache rows AND text-only fallback rows (so unavailable thumbnails
        // don't trigger an infinite re-billing loop every 30 minutes).
        var validCacheByVideoAndTheme: [String: GeminiRoutingCacheEntry] = [:]
        var textOnlyCacheByVideoAndTheme: [String: GeminiRoutingCacheEntry] = [:]

        for entry in cachedRows {
            guard let expectedThemeHash = themeProfileHashByThemeId[entry.themeId],
                  entry.themeProfileHash == expectedThemeHash else {
                continue
            }
            if let expectedVideoHash = videoContentHashById[entry.videoId],
               !entry.videoContentHash.isEmpty,
               entry.videoContentHash != expectedVideoHash {
                continue
            }
            // Enforce positive vs negative TTL before serving cached rows.
            let minEvaluatedAt = entry.decision ? positiveCutoff : negativeCutoff
            guard entry.evaluatedAt >= minEvaluatedAt else {
                continue
            }
            let key = "\(entry.videoId):\(entry.themeId)"

            // Safety-blocked single-video sentinels are valid regardless of thumbnail mode (7d TTL).
            if entry.reason == "prompt_blocked" {
                if let existing = validCacheByVideoAndTheme[key] {
                    if entry.evaluatedAt > existing.evaluatedAt {
                        validCacheByVideoAndTheme[key] = entry
                    }
                } else {
                    validCacheByVideoAndTheme[key] = entry
                }
                continue
            }

            if useThumbnails && !entry.usedThumbnail {
                // Record text fallback row separately (reused if thumbnail download fails).
                if let existing = textOnlyCacheByVideoAndTheme[key] {
                    if entry.evaluatedAt > existing.evaluatedAt {
                        textOnlyCacheByVideoAndTheme[key] = entry
                    }
                } else {
                    textOnlyCacheByVideoAndTheme[key] = entry
                }
                // In zero-network cache-only mode, also surface text-only cached verdicts gracefully.
                if !allowNetworkCalls && validCacheByVideoAndTheme[key] == nil {
                    validCacheByVideoAndTheme[key] = entry
                }
                continue
            }

            if let existing = validCacheByVideoAndTheme[key] {
                if entry.evaluatedAt > existing.evaluatedAt {
                    validCacheByVideoAndTheme[key] = entry
                }
            } else {
                validCacheByVideoAndTheme[key] = entry
            }
        }

        // Helper to determine whether an unsubscribed candidate needs quality / authenticity scoring.
        func needsQualityCheck(_ videoId: String) -> Bool {
            guard settings.geminiQualityFilterEnabled, !subscribedVideoIds.contains(videoId) else {
                return false
            }
            let signals = feedByVideo[videoId] ?? []
            return signals.contains {
                $0.source == .channelTag || $0.source == .homeFeed || $0.source == .homeTopicChip || $0.source == .relatedUpNext
            }
        }

        func needsAuthenticityCheck(_ videoId: String) -> Bool {
            guard settings.filterSyntheticAndFakeStories, !subscribedVideoIds.contains(videoId) else {
                return false
            }
            // Exempt pure music/gaming/comedy categories from authenticity API questions to avoid noise & cost.
            if let cat = videosById[videoId]?.categoryId, ["10", "20", "23"].contains(cat) {
                return false
            }
            return true
        }

        let scopedThemeSet = targetThemeIds ?? Set(topicThemes.map(\.themeId))
        var cacheHits = 0
        var prioritizedMissVideos: [(video: Video, missingThemeIds: [String], priority: Int)] = []

        for videoId in candidateVideoIdsForGemini {
            guard let video = videosById[videoId],
                  let assessment = localAnalysis.assessmentsByVideoId[videoId] else {
                continue
            }
            let scopedEligible = assessment.eligibleThemeIds.filter { scopedThemeSet.contains($0) }
            guard !scopedEligible.isEmpty else { continue }

            let wantsQuality = needsQualityCheck(videoId)
            let wantsAuth = needsAuthenticityCheck(videoId)

            var missingThemes: [String] = []
            for themeId in scopedEligible {
                let key = "\(videoId):\(themeId)"
                if !bypassCache, let cached = validCacheByVideoAndTheme[key] {
                    // Check targeted misses if user newly enabled quality/authenticity filters on unsubscribed videos.
                    let isPromptBlocked = (cached.reason == "prompt_blocked")
                    let missingQuality = !isPromptBlocked && wantsQuality && cached.qualityScore == nil
                    let missingAuth = !isPromptBlocked && wantsAuth && cached.authenticityProbability == nil
                    if !missingQuality && !missingAuth {
                        cacheHits += 1
                        continue
                    }
                }
                missingThemes.append(themeId)
            }

            if !missingThemes.isEmpty {
                let bestPriority = (feedByVideo[videoId] ?? []).map(\.source.badgePriority).max() ?? 0
                prioritizedMissVideos.append((video: video, missingThemeIds: missingThemes, priority: bestPriority))
            }
        }

        prioritizedMissVideos.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.video.publishedAt != rhs.video.publishedAt { return lhs.video.publishedAt > rhs.video.publishedAt }
            return lhs.video.videoId < rhs.video.videoId
        }

        let cappedMisses = allowNetworkCalls
            ? Array(prioritizedMissVideos.prefix(settings.geminiMaxCandidatesPerRun))
            : []

        var qualityCheckIds: Set<String> = []
        var authenticityCheckIds: Set<String> = []
        for item in cappedMisses {
            if needsQualityCheck(item.video.videoId) {
                qualityCheckIds.insert(item.video.videoId)
            }
            if needsAuthenticityCheck(item.video.videoId) {
                authenticityCheckIds.insert(item.video.videoId)
            }
        }

        var apiCalls = 0
        var videosEvaluatedByGemini = 0
        var totalInputTokens = 0
        var totalCachedTokens = 0
        var totalEstimatedCostUSD = 0.0
        var didFallback = false
        var lastErrorMessage: String?

        if allowNetworkCalls, let client, !cappedMisses.isEmpty {
            let thresholds = GeminiRoutingThresholds(
                primaryMinProbability: settings.geminiMinProbability,
                qualityFilterEnabled: settings.geminiQualityFilterEnabled,
                filterSyntheticAndFakeStories: settings.filterSyntheticAndFakeStories
            )

            var newCacheEntries: [GeminiRoutingCacheEntry] = []

            func recordBatchResponse(_ response: GeminiDecisionResponse, for batch: GeminiDecisionsBatch) {
                apiCalls += 1
                videosEvaluatedByGemini += batch.videoIds.count
                totalInputTokens += response.usage.totalInputTokens
                totalCachedTokens += response.usage.totalCachedTokens
                totalEstimatedCostUSD += GeminiDecisionsPricing.estimatedCostUSD(
                    inputTokens: response.usage.totalInputTokens,
                    model: model
                )

                var qualityByVideoId: [String: Double] = [:]
                var authByVideoId: [String: Double] = [:]
                for slot in batch.slots {
                    switch slot.kind {
                    case .qualityScore:
                        if let ans = response.answers[slot.questionId], let score = ans.score {
                            qualityByVideoId[slot.videoId] = score
                        }
                    case .authenticityCheck:
                        if let ans = response.answers[slot.questionId], let prob = ans.noul {
                            authByVideoId[slot.videoId] = prob
                        }
                    case .themeFit:
                        break
                    }
                }

                for slot in batch.slots {
                    guard case .themeFit(let themeId) = slot.kind,
                          let ans = response.answers[slot.questionId],
                          let noul = ans.noul,
                          let themeHash = themeProfileHashByThemeId[themeId] else {
                        continue
                    }
                    let qScore = qualityByVideoId[slot.videoId]
                    let authProb = authByVideoId[slot.videoId]
                    let failsQuality = thresholds.qualityFilterEnabled
                        && (qScore.map { $0 < thresholds.minQualityScore } ?? false)
                    let failsAuth = thresholds.filterSyntheticAndFakeStories
                        && (authProb.map { $0 < thresholds.minAuthenticityProbability } ?? false)
                    let positiveDecision = !failsQuality
                        && !failsAuth
                        && noul >= thresholds.primaryMinProbability
                        && ans.confidence >= thresholds.primaryMinConfidence
                    let entry = GeminiRoutingCacheEntry(
                        videoId: slot.videoId,
                        themeId: themeId,
                        themeProfileHash: themeHash,
                        videoContentHash: videoContentHashById[slot.videoId] ?? "",
                        model: model,
                        usedThumbnail: batch.usedThumbnail,
                        decision: positiveDecision,
                        probability: noul,
                        confidence: ans.confidence,
                        qualityScore: qScore,
                        authenticityProbability: authProb,
                        reason: positiveDecision ? "Gemini matched (\(Int((noul * 100).rounded()))%)" : nil,
                        evaluatedAt: now
                    )
                    newCacheEntries.append(entry)
                    validCacheByVideoAndTheme["\(slot.videoId):\(themeId)"] = entry
                }
            }

            func recordPromptBlockedSentinel(videoId: String, themeIds: [String], usedThumbnail: Bool) {
                // Store a 7-day sentinel (backdated relative to negativeTTL) so a safety-blocked video
                // does not poison 12-video batches on every 30-minute sync.
                let sentinelEvaluatedAt = now - max(0, ConfigConstants.geminiCacheNegativeTTLSec - ConfigConstants.geminiBlockedVideoCacheTTLSec)
                for themeId in themeIds {
                    guard let themeHash = themeProfileHashByThemeId[themeId] else { continue }
                    let sentinel = GeminiRoutingCacheEntry(
                        videoId: videoId,
                        themeId: themeId,
                        themeProfileHash: themeHash,
                        videoContentHash: videoContentHashById[videoId] ?? "",
                        model: model,
                        usedThumbnail: usedThumbnail,
                        decision: false,
                        probability: 0.0,
                        confidence: 0.0,
                        qualityScore: nil,
                        authenticityProbability: nil,
                        reason: "prompt_blocked",
                        evaluatedAt: sentinelEvaluatedAt
                    )
                    newCacheEntries.append(sentinel)
                    validCacheByVideoAndTheme["\(videoId):\(themeId)"] = sentinel
                }
            }

            func isFatalRunError(_ err: GeminiDecisionsError) -> Bool {
                switch err {
                case .apiKeyNotConfigured,
                     .invalidAPIKey,
                     .paymentRequired,
                     .dailyBudgetExceeded,
                     .dailyCostCapExceeded,
                     .rateLimited,
                     .circuitBreakerOpen:
                    return true
                case .invalidRequest(let msg):
                    let lower = msg.lowercased()
                    return lower.contains("model_not_found")
                        || lower.contains("failed_precondition")
                        || lower.contains("http 404")
                default:
                    return false
                }
            }

            func executeBatch(_ batch: GeminiDecisionsBatch) async throws -> Bool {
                do {
                    let response = try await client.evaluate(batch.request)
                    recordBatchResponse(response, for: batch)
                    return true
                } catch GeminiDecisionsError.promptBlocked {
                    // Input safety filter blocked a multi-video batch; isolate individual videos so one
                    // sensitive title never drops innocent videos, and cache blocked singletons for 7 days.
                    if batch.videoIds.count > 1 {
                        for singleVideoId in batch.videoIds {
                            try Task.checkCancellation()
                            guard let singleVideo = videosById[singleVideoId] else { continue }
                            let singleThemeIds = batch.slots.compactMap { slot -> String? in
                                guard slot.videoId == singleVideoId, case .themeFit(let tid) = slot.kind else { return nil }
                                return tid
                            }
                            let singleBatches = promptBuilder.buildTextBatches(
                                videos: [singleVideo],
                                eligibleThemeIdsByVideoId: [singleVideoId: singleThemeIds],
                                qualityCheckVideoIds: qualityCheckIds.contains(singleVideoId) ? [singleVideoId] : [],
                                authenticityCheckVideoIds: authenticityCheckIds.contains(singleVideoId) ? [singleVideoId] : [],
                                themes: topicThemes,
                                keywordRulesByTheme: rulesByTheme,
                                fallbackRoutingInstructions: fallbackRoutingInstructions,
                                channelsById: channelsById,
                                feedSignalsByVideoId: feedByVideo,
                                model: model,
                                preferredLanguage: settings.preferredVideoLanguage,
                                filterSyntheticAndFakeStories: settings.filterSyntheticAndFakeStories,
                                maxVideosPerBatch: 1
                            )
                            for singleBatch in singleBatches {
                                try Task.checkCancellation()
                                do {
                                    let singleResp = try await client.evaluate(singleBatch.request)
                                    recordBatchResponse(singleResp, for: singleBatch)
                                } catch GeminiDecisionsError.promptBlocked {
                                    didFallback = true
                                    recordPromptBlockedSentinel(videoId: singleVideoId, themeIds: singleThemeIds, usedThumbnail: false)
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch let innerErr as GeminiDecisionsError {
                                    didFallback = true
                                    lastErrorMessage = innerErr.localizedDescription
                                    if isFatalRunError(innerErr) {
                                        return false
                                    }
                                } catch {
                                    didFallback = true
                                    lastErrorMessage = error.localizedDescription
                                }
                            }
                        }
                    } else if let singleVideoId = batch.videoIds.first {
                        didFallback = true
                        let singleThemeIds = batch.slots.compactMap { slot -> String? in
                            guard slot.videoId == singleVideoId, case .themeFit(let tid) = slot.kind else { return nil }
                            return tid
                        }
                        recordPromptBlockedSentinel(videoId: singleVideoId, themeIds: singleThemeIds, usedThumbnail: batch.usedThumbnail)
                    }
                    return true
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as GeminiDecisionsError {
                    didFallback = true
                    lastErrorMessage = err.localizedDescription
                    return !isFatalRunError(err)
                } catch {
                    didFallback = true
                    lastErrorMessage = error.localizedDescription
                    return true
                }
            }

            var wasCancelled = false
            do {
                if useThumbnails, let thumbnailFetcher {
                    // Lazy per-chunk multimodal batching: fetch only `geminiMaxVideosPerMultimodalBatch` (4)
                    // thumbnails at a time to cap peak RAM and abort cleanly on budget/auth/cancel!
                    let chunkSize = ConfigConstants.geminiMaxVideosPerMultimodalBatch
                    var textFallbackVideos: [Video] = []
                    var textFallbackEligible: [String: [String]] = [:]
                    var shouldContinue = true
                    var processedCount = 0

                    var offset = 0
                    while offset < cappedMisses.count && shouldContinue {
                        try Task.checkCancellation()
                        let end = min(cappedMisses.count, offset + chunkSize)
                        let slice = cappedMisses[offset..<end]
                        offset = end

                        if let onProgress {
                            let frac = Double(processedCount) / Double(max(1, cappedMisses.count))
                            await onProgress(frac, "Evaluating videos \(processedCount + 1)–\(end) of \(cappedMisses.count) with Gemini Decisions…")
                        }

                        var readyMultimodal: [(video: Video, thumbnail: FetchedVideoThumbnail, eligibleThemeIds: [String])] = []
                        for item in slice {
                            try Task.checkCancellation()
                            if let thumbURL = item.video.thumbnailURL,
                               let fetched = await thumbnailFetcher.fetchThumbnail(for: thumbURL) {
                                readyMultimodal.append((item.video, fetched, item.missingThemeIds))
                            } else {
                                // Thumbnail unavailable: reuse fresh text-only cached entries so we never re-bill every 30 min.
                                var stillMissing: [String] = []
                                for themeId in item.missingThemeIds {
                                    let key = "\(item.video.videoId):\(themeId)"
                                    if !bypassCache, let textCached = textOnlyCacheByVideoAndTheme[key] {
                                        validCacheByVideoAndTheme[key] = textCached
                                        cacheHits += 1
                                    } else {
                                        stillMissing.append(themeId)
                                    }
                                }
                                if !stillMissing.isEmpty {
                                    textFallbackVideos.append(item.video)
                                    textFallbackEligible[item.video.videoId] = stillMissing
                                }
                            }
                        }

                        if !readyMultimodal.isEmpty {
                            let mmBatches = promptBuilder.buildMultimodalBatch(
                                items: readyMultimodal,
                                qualityCheckVideoIds: qualityCheckIds,
                                authenticityCheckVideoIds: authenticityCheckIds,
                                themes: topicThemes,
                                keywordRulesByTheme: rulesByTheme,
                                fallbackRoutingInstructions: fallbackRoutingInstructions,
                                channelsById: channelsById,
                                feedSignalsByVideoId: feedByVideo,
                                model: model,
                                preferredLanguage: settings.preferredVideoLanguage,
                                filterSyntheticAndFakeStories: settings.filterSyntheticAndFakeStories
                            )
                            for mmBatch in mmBatches {
                                try Task.checkCancellation()
                                shouldContinue = try await executeBatch(mmBatch)
                                if !shouldContinue { break }
                            }
                        }
                        processedCount = end
                    }

                    if shouldContinue && !textFallbackVideos.isEmpty {
                        let fallbackBatches = promptBuilder.buildTextBatches(
                            videos: textFallbackVideos,
                            eligibleThemeIdsByVideoId: textFallbackEligible,
                            qualityCheckVideoIds: qualityCheckIds,
                            authenticityCheckVideoIds: authenticityCheckIds,
                            themes: topicThemes,
                            keywordRulesByTheme: rulesByTheme,
                            fallbackRoutingInstructions: fallbackRoutingInstructions,
                            channelsById: channelsById,
                            feedSignalsByVideoId: feedByVideo,
                            model: model,
                            preferredLanguage: settings.preferredVideoLanguage,
                            filterSyntheticAndFakeStories: settings.filterSyntheticAndFakeStories
                        )
                        for fbBatch in fallbackBatches {
                            try Task.checkCancellation()
                            if !(try await executeBatch(fbBatch)) { break }
                        }
                    }
                } else {
                    let eligibleMap = Dictionary(uniqueKeysWithValues: cappedMisses.map { ($0.video.videoId, $0.missingThemeIds) })
                    let batches = promptBuilder.buildTextBatches(
                        videos: cappedMisses.map(\.video),
                        eligibleThemeIdsByVideoId: eligibleMap,
                        qualityCheckVideoIds: qualityCheckIds,
                        authenticityCheckVideoIds: authenticityCheckIds,
                        themes: topicThemes,
                        keywordRulesByTheme: rulesByTheme,
                        fallbackRoutingInstructions: fallbackRoutingInstructions,
                        channelsById: channelsById,
                        feedSignalsByVideoId: feedByVideo,
                        model: model,
                        preferredLanguage: settings.preferredVideoLanguage,
                        filterSyntheticAndFakeStories: settings.filterSyntheticAndFakeStories
                    )

                    for (batchIndex, batch) in batches.enumerated() {
                        try Task.checkCancellation()
                        if let onProgress {
                            let frac = Double(batchIndex) / Double(max(1, batches.count))
                            await onProgress(frac, "Evaluating batch \(batchIndex + 1) of \(batches.count) with Gemini Decisions…")
                        }
                        if !(try await executeBatch(batch)) { break }
                    }
                }
            } catch is CancellationError {
                wasCancelled = true
            }

            // Always persist already-paid Gemini cache verdicts even if cancelled mid-run so we never re-bill.
            if !newCacheEntries.isEmpty {
                try? await store.upsertGeminiRoutingCache(newCacheEntries)
            }
            if wasCancelled {
                if videosEvaluatedByGemini > 0 || cacheHits > 0 {
                    let dateKey = Self.pacificDateKey(for: Date(timeIntervalSince1970: TimeInterval(now)))
                    _ = try? await store.recordGeminiUsage(
                        dateKey: dateKey,
                        requestDelta: 0,
                        candidatesDelta: videosEvaluatedByGemini,
                        inputTokensDelta: 0,
                        cachedTokensDelta: 0,
                        cacheHitsDelta: cacheHits,
                        errorsDelta: 0,
                        updatedAt: now
                    )
                }
                throw CancellationError()
            }
        }

        try Task.checkCancellation()

        // Record candidates evaluated + cache hits to today's usage ledger.
        let dateKey = Self.pacificDateKey(for: Date(timeIntervalSince1970: TimeInterval(now)))
        if allowNetworkCalls && (videosEvaluatedByGemini > 0 || cacheHits > 0) {
            _ = try? await store.recordGeminiUsage(
                dateKey: dateKey,
                requestDelta: 0,
                candidatesDelta: videosEvaluatedByGemini,
                inputTokensDelta: 0,
                cachedTokensDelta: 0,
                cacheHitsDelta: cacheHits,
                errorsDelta: 0,
                updatedAt: now
            )
        }

        // Merge Stage 1 + Stage 2 verdicts & atomically materialize `smart_theme_assignments`.
        let mergeThresholds = GeminiRoutingThresholds(
            primaryMinProbability: settings.geminiMinProbability,
            qualityFilterEnabled: settings.geminiQualityFilterEnabled,
            filterSyntheticAndFakeStories: settings.filterSyntheticAndFakeStories
        )
        let merged = merger.merge(
            analysis: localAnalysis,
            cachedDecisionsByVideoAndTheme: validCacheByVideoAndTheme,
            mode: settings.geminiRoutingMode,
            thresholds: mergeThresholds,
            maxThemesPerVideo: localRouter.maxThemesPerVideo,
            now: now,
            subscribedVideoIds: subscribedVideoIds
        )

        try Task.checkCancellation()
        try await store.replaceSmartThemeAssignments(
            forThemeIds: topicThemeIds,
            replacingOnlySource: nil,
            preservingGeminiBacked: false,
            with: merged.assignments,
            pruneOlderThan: signalCutoff
        )

        _ = try? await store.pruneGeminiRoutingCache(
            positiveCutoffUnix: positiveCutoff,
            negativeCutoffUnix: negativeCutoff,
            maxRows: ConfigConstants.geminiCacheMaxRows
        )
        let usageRetentionCutoffDate = Date(
            timeIntervalSince1970: TimeInterval(now - (ConfigConstants.geminiUsageLedgerRetentionDays * 86_400))
        )
        try? await store.pruneGeminiUsageLedger(beforeDateKey: Self.pacificDateKey(for: usageRetentionCutoffDate))

        if let onProgress {
            await onProgress(1.0, "Routed \(merged.assignments.count) videos (\(merged.geminiCount + merged.hybridCount) Gemini, \(cacheHits) cached).")
        }

        return SmartRoutingRunSummary(
            totalAssigned: merged.assignments.count,
            localAssigned: merged.localCount,
            geminiAssigned: merged.geminiCount,
            hybridAssigned: merged.hybridCount,
            cacheHits: cacheHits,
            apiCalls: apiCalls,
            videosEvaluatedByGemini: videosEvaluatedByGemini,
            totalInputTokens: totalInputTokens,
            totalCachedTokens: totalCachedTokens,
            estimatedCostUSD: totalEstimatedCostUSD,
            didFallbackToLocal: didFallback,
            lastError: lastErrorMessage
        )
    }

    private static func pacificDateKey(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")
            ?? TimeZone(secondsFromGMT: -8 * 3600)
            ?? .gmt
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }
}
