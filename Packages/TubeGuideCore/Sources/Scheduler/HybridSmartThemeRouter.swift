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

    /// Runs full hybrid routing, persisting positive & negative verdicts to `gemini_routing_cache`,
    /// recording usage metrics, and materializing `smart_theme_assignments`.
    ///
    /// - Parameters:
    ///   - targetThemeIds: Optional subset of theme IDs to re-evaluate with Gemini (all active topic themes when `nil`).
    ///   - bypassCache: When `true`, skips cache lookup for prioritized misses (used by explicit "Re-route" actions).
    ///   - fallbackRoutingInstructions: Starter default instructions keyed by `themeId` when `theme.routingInstructions` is `nil`.
    @discardableResult
    public func routeAndPersist(
        in store: any DatabaseStore,
        now: Int,
        client: (any GeminiDecisionsClienting)?,
        thumbnailFetcher: (any VideoThumbnailFetching)? = nil,
        targetThemeIds: Set<String>? = nil,
        bypassCache: Bool = false,
        fallbackRoutingInstructions: [String: String] = [:],
        onProgress: (@Sendable (Double, String) async -> Void)? = nil
    ) async throws -> SmartRoutingRunSummary {
        let settings = try await store.fetchCurationSettings()
        guard settings.autoRouteFeedVideosToThemes else {
            return SmartRoutingRunSummary()
        }

        let activeThemes = try await store.fetchActiveThemes()
        let topicThemes = activeThemes.filter { !SpecialThemeIDs.isExcludedFromSmartTopicRouting($0.themeId) }
        guard !topicThemes.isEmpty else {
            return SmartRoutingRunSummary()
        }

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
            now: now
        )

        // Stage 0 + Stage 1 off @MainActor.
        let routerCopy = localRouter
        let localAnalysis = await Task.detached(priority: .userInitiated) {
            routerCopy.analyzeLocal(routingContext)
        }.value

        let videosById = Dictionary(uniqueKeysWithValues: activeVideos.map { ($0.videoId, $0) })

        // Fast-path when Gemini is disabled or unconfigured: materialize local-only cleanly with 0 network calls.
        let geminiReady: Bool
        if settings.geminiDecisionsEnabled, let client {
            geminiReady = await client.isConfigured()
        } else {
            geminiReady = false
        }

        guard geminiReady, let client else {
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
            for theme in topicThemes {
                try await store.deleteSmartThemeAssignments(forTheme: theme.themeId)
            }
            if !localAssignments.isEmpty {
                try await store.upsertSmartThemeAssignments(localAssignments)
            }
            try await store.pruneSmartThemeAssignments(olderThan: signalCutoff)
            return SmartRoutingRunSummary(
                totalAssigned: localAssignments.count,
                localAssigned: localAssignments.count,
                didFallbackToLocal: settings.geminiDecisionsEnabled
            )
        }

        // Stage 2: Per-theme profile hashes + cache lookup.
        let model = settings.geminiDecisionsModel
        let useThumbnails = settings.geminiIncludeThumbnails && thumbnailFetcher != nil

        var themeProfileHashByThemeId: [String: String] = [:]
        for theme in topicThemes {
            let hash = ThemeProfileHasher.computeThemeProfileHash(
                theme: theme,
                keywordRules: rulesByTheme[theme.themeId] ?? [],
                fallbackRoutingInstructions: fallbackRoutingInstructions[theme.themeId]
            )
            themeProfileHashByThemeId[theme.themeId] = hash
            // Prune obsolete cache rows for this theme when its rules/tags/instructions changed.
            try? await store.deleteGeminiRoutingCache(forTheme: theme.themeId, keepingProfileHash: hash)
        }

        // Determine which videos qualify for Gemini evaluation based on `geminiRoutingMode`.
        var candidateVideoIdsForGemini: [String] = []
        for videoId in localAnalysis.orderedVideoIds {
            guard let assessment = localAnalysis.assessmentsByVideoId[videoId] else { continue }
            switch settings.geminiRoutingMode {
            case .hybrid:
                // Fast-accepted videos skip Gemini; borderline and unrouted videos go to Stage 2.
                if !assessment.isFastAccept {
                    candidateVideoIdsForGemini.append(videoId)
                }
            case .verifyAndAugment, .geminiPrimary:
                candidateVideoIdsForGemini.append(videoId)
            }
        }

        // Load existing cache rows for all analyzed videos so cached decisions always apply during merge.
        var validCacheByVideoAndTheme: [String: GeminiRoutingCacheEntry] = [:]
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

        let cachedRows = (try? await store.fetchGeminiRoutingCache(
            forVideos: localAnalysis.orderedVideoIds,
            model: model,
            usedThumbnail: nil
        )) ?? []

        var cacheHits = 0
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
            // Respect thumbnail preference: if user wants thumbnails, text-only misses; if text mode, either text or thumbnail hits.
            if useThumbnails && !entry.usedThumbnail {
                continue
            }
            let key = "\(entry.videoId):\(entry.themeId)"
            if let existing = validCacheByVideoAndTheme[key] {
                if entry.evaluatedAt > existing.evaluatedAt {
                    validCacheByVideoAndTheme[key] = entry
                }
            } else {
                validCacheByVideoAndTheme[key] = entry
                cacheHits += 1
            }
        }

        // Prioritize cache misses by feed prominence (Watch Later > Home > Topic Chip / Tag > Up Next > Subs > Uncategorized).
        let scopedThemeSet = targetThemeIds ?? Set(topicThemes.map(\.themeId))
        let prioritizedMissVideos: [(video: Video, missingThemeIds: [String], priority: Int)] = candidateVideoIdsForGemini
            .compactMap { videoId in
                guard let video = videosById[videoId],
                      let assessment = localAnalysis.assessmentsByVideoId[videoId] else {
                    return nil
                }
                let scopedEligible = assessment.eligibleThemeIds.filter { scopedThemeSet.contains($0) }
                let missingThemes = scopedEligible.filter { themeId in
                    bypassCache || validCacheByVideoAndTheme["\(videoId):\(themeId)"] == nil
                }
                guard !missingThemes.isEmpty else { return nil }
                let bestPriority = (feedByVideo[videoId] ?? []).map(\.source.badgePriority).max() ?? 0
                return (video: video, missingThemeIds: missingThemes, priority: bestPriority)
            }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                if lhs.video.publishedAt != rhs.video.publishedAt { return lhs.video.publishedAt > rhs.video.publishedAt }
                return lhs.video.videoId < rhs.video.videoId
            }

        let cappedMisses = Array(prioritizedMissVideos.prefix(settings.geminiMaxCandidatesPerRun))

        // Build unsubscribed/tag-pulled quality-check video set when quality filter is enabled.
        var qualityCheckIds: Set<String> = []
        if settings.geminiQualityFilterEnabled {
            for item in cappedMisses {
                let isSubscribed = channelsById[item.video.channelId]?.isSubscribed ?? false
                let signals = feedByVideo[item.video.videoId] ?? []
                let isTagOrDiscovery = signals.contains { $0.source == .channelTag || $0.source == .homeFeed || $0.source == .homeTopicChip }
                if !isSubscribed && isTagOrDiscovery {
                    qualityCheckIds.insert(item.video.videoId)
                }
            }
        }

        var apiCalls = 0
        var videosEvaluatedByGemini = 0
        var totalInputTokens = 0
        var totalCachedTokens = 0
        var didFallback = false
        var lastErrorMessage: String?

        if !cappedMisses.isEmpty {
            var batches: [GeminiDecisionsBatch] = []

            if useThumbnails, let thumbnailFetcher {
                var textFallbackVideos: [Video] = []
                var textFallbackEligible: [String: [String]] = [:]

                for item in cappedMisses {
                    if let thumbURL = item.video.thumbnailURL,
                       let jpeg = await thumbnailFetcher.fetchJPEGData(for: thumbURL),
                       let multimodalBatch = promptBuilder.buildMultimodalBatch(
                           video: item.video,
                           thumbnailJPEGData: jpeg,
                           eligibleThemeIds: item.missingThemeIds,
                           includeQualityScore: qualityCheckIds.contains(item.video.videoId),
                           themes: topicThemes,
                           keywordRulesByTheme: rulesByTheme,
                           fallbackRoutingInstructions: fallbackRoutingInstructions,
                           channelsById: channelsById,
                           feedSignals: feedByVideo[item.video.videoId] ?? [],
                           model: model
                       ) {
                        batches.append(multimodalBatch)
                    } else {
                        textFallbackVideos.append(item.video)
                        textFallbackEligible[item.video.videoId] = item.missingThemeIds
                    }
                }
                if !textFallbackVideos.isEmpty {
                    batches.append(contentsOf: promptBuilder.buildTextBatches(
                        videos: textFallbackVideos,
                        eligibleThemeIdsByVideoId: textFallbackEligible,
                        qualityCheckVideoIds: qualityCheckIds,
                        themes: topicThemes,
                        keywordRulesByTheme: rulesByTheme,
                        fallbackRoutingInstructions: fallbackRoutingInstructions,
                        channelsById: channelsById,
                        feedSignalsByVideoId: feedByVideo,
                        model: model
                    ))
                }
            } else {
                let eligibleMap = Dictionary(uniqueKeysWithValues: cappedMisses.map { ($0.video.videoId, $0.missingThemeIds) })
                batches = promptBuilder.buildTextBatches(
                    videos: cappedMisses.map(\.video),
                    eligibleThemeIdsByVideoId: eligibleMap,
                    qualityCheckVideoIds: qualityCheckIds,
                    themes: topicThemes,
                    keywordRulesByTheme: rulesByTheme,
                    fallbackRoutingInstructions: fallbackRoutingInstructions,
                    channelsById: channelsById,
                    feedSignalsByVideoId: feedByVideo,
                    model: model
                )
            }

            let thresholds = GeminiRoutingThresholds(
                primaryMinProbability: settings.geminiMinProbability,
                qualityFilterEnabled: settings.geminiQualityFilterEnabled
            )

            var newCacheEntries: [GeminiRoutingCacheEntry] = []

            func recordBatchResponse(_ response: GeminiDecisionResponse, for batch: GeminiDecisionsBatch) {
                apiCalls += 1
                videosEvaluatedByGemini += batch.videoIds.count
                totalInputTokens += response.usage.totalInputTokens
                totalCachedTokens += response.usage.totalCachedTokens

                // Collect optional quality scores per video first.
                var qualityByVideoId: [String: Double] = [:]
                for slot in batch.slots {
                    if case .qualityScore = slot.kind,
                       let ans = response.answers[slot.questionId],
                       let score = ans.score {
                        qualityByVideoId[slot.videoId] = score
                    }
                }

                for slot in batch.slots {
                    guard case .themeFit(let themeId) = slot.kind,
                          let ans = response.answers[slot.questionId],
                          let noul = ans.noul,
                          let themeHash = themeProfileHashByThemeId[themeId] else {
                        continue
                    }
                    let positiveDecision = noul >= thresholds.primaryMinProbability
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
                        qualityScore: qualityByVideoId[slot.videoId],
                        reason: positiveDecision ? "Gemini matched (\(Int((noul * 100).rounded()))%)" : nil,
                        evaluatedAt: now
                    )
                    newCacheEntries.append(entry)
                    validCacheByVideoAndTheme["\(slot.videoId):\(themeId)"] = entry
                }
            }

            for (batchIndex, batch) in batches.enumerated() {
                if Task.isCancelled { break }
                if let onProgress {
                    let frac = Double(batchIndex) / Double(max(1, batches.count))
                    await onProgress(frac, "Evaluating batch \(batchIndex + 1) of \(batches.count) with Gemini Decisions…")
                }

                do {
                    let response = try await client.evaluate(batch.request)
                    recordBatchResponse(response, for: batch)
                } catch GeminiDecisionsError.promptBlocked {
                    // Input safety filter blocked a multi-video batch (e.g. a sensitive true-crime/interrogation title).
                    // Automatically isolate individual videos so one sensitive title never drops the whole batch.
                    if batch.videoIds.count > 1 {
                        for singleVideoId in batch.videoIds {
                            guard !Task.isCancelled,
                                  let singleVideo = videosById[singleVideoId] else { continue }
                            let singleThemeIds = batch.slots.compactMap { slot -> String? in
                                guard slot.videoId == singleVideoId, case .themeFit(let tid) = slot.kind else { return nil }
                                return tid
                            }
                            let singleBatches = promptBuilder.buildTextBatches(
                                videos: [singleVideo],
                                eligibleThemeIdsByVideoId: [singleVideoId: singleThemeIds],
                                qualityCheckVideoIds: qualityCheckIds.contains(singleVideoId) ? [singleVideoId] : [],
                                themes: topicThemes,
                                keywordRulesByTheme: rulesByTheme,
                                fallbackRoutingInstructions: fallbackRoutingInstructions,
                                channelsById: channelsById,
                                feedSignalsByVideoId: feedByVideo,
                                model: model,
                                maxVideosPerBatch: 1
                            )
                            if let singleBatch = singleBatches.first {
                                if let singleResp = try? await client.evaluate(singleBatch.request) {
                                    recordBatchResponse(singleResp, for: singleBatch)
                                } else {
                                    didFallback = true
                                }
                            }
                        }
                    } else {
                        didFallback = true
                    }
                } catch let err as GeminiDecisionsError {
                    didFallback = true
                    lastErrorMessage = err.localizedDescription
                    // Stop remaining batches immediately on auth, budget, rate-limit, or open breaker.
                    switch err {
                    case .apiKeyNotConfigured, .invalidAPIKey, .dailyBudgetExceeded, .rateLimited, .circuitBreakerOpen:
                        break
                    default:
                        continue
                    }
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    didFallback = true
                    lastErrorMessage = error.localizedDescription
                }
            }

            if !newCacheEntries.isEmpty {
                try? await store.upsertGeminiRoutingCache(newCacheEntries)
            }
        }

        // Record candidates evaluated + cache hits to today's usage ledger.
        let dateKey = Self.pacificDateKey(for: Date(timeIntervalSince1970: TimeInterval(now)))
        if videosEvaluatedByGemini > 0 || cacheHits > 0 {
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

        // Merge Stage 1 + Stage 2 verdicts & materialize `smart_theme_assignments`.
        let mergeThresholds = GeminiRoutingThresholds(
            primaryMinProbability: settings.geminiMinProbability,
            qualityFilterEnabled: settings.geminiQualityFilterEnabled
        )
        let merged = merger.merge(
            analysis: localAnalysis,
            cachedDecisionsByVideoAndTheme: validCacheByVideoAndTheme,
            mode: settings.geminiRoutingMode,
            thresholds: mergeThresholds,
            maxThemesPerVideo: localRouter.maxThemesPerVideo,
            now: now
        )

        for theme in topicThemes {
            try await store.deleteSmartThemeAssignments(forTheme: theme.themeId)
        }
        if !merged.assignments.isEmpty {
            try await store.upsertSmartThemeAssignments(merged.assignments)
        }
        try await store.pruneSmartThemeAssignments(olderThan: signalCutoff)
        _ = try? await store.pruneGeminiRoutingCache(
            positiveCutoffUnix: now - ConfigConstants.geminiCachePositiveTTLSec,
            negativeCutoffUnix: now - ConfigConstants.geminiCacheNegativeTTLSec,
            maxRows: ConfigConstants.geminiCacheMaxRows
        )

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
