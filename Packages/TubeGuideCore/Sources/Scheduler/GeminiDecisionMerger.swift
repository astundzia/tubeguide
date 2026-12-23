import Foundation
import TubeGuideDomain

/// Tunable decision thresholds for merging Stage 1 local scores with Stage 2 Gemini Decisions probabilities.
public struct GeminiRoutingThresholds: Sendable, Equatable {
    public var primaryMinProbability: Double
    public var primaryMinConfidence: Double
    public var secondaryMinProbability: Double
    public var secondaryMinConfidence: Double
    public var secondaryMaxDelta: Double
    public var hybridMinProbability: Double
    public var hybridMinLocalScore: Double
    public var hybridMinBlendedConfidence: Double
    public var localRejectMaxProbability: Double
    public var localRejectMinConfidence: Double
    public var qualityFilterEnabled: Bool
    public var minQualityScore: Double
    public var filterSyntheticAndFakeStories: Bool
    public var minAuthenticityProbability: Double

    public init(
        primaryMinProbability: Double = ConfigConstants.geminiDefaultMinProbability,
        primaryMinConfidence: Double = ConfigConstants.geminiMinModelConfidence,
        secondaryMinProbability: Double? = nil,
        secondaryMinConfidence: Double = ConfigConstants.geminiSecondaryMinConfidence,
        secondaryMaxDelta: Double = ConfigConstants.geminiSecondaryMaxDelta,
        hybridMinProbability: Double? = nil,
        hybridMinLocalScore: Double = ConfigConstants.geminiHybridMinLocalScore,
        hybridMinBlendedConfidence: Double? = nil,
        localRejectMaxProbability: Double = ConfigConstants.geminiLocalRejectMaxProbability,
        localRejectMinConfidence: Double = ConfigConstants.geminiLocalRejectMinConfidence,
        qualityFilterEnabled: Bool = true,
        minQualityScore: Double = ConfigConstants.geminiQualityMinScore,
        filterSyntheticAndFakeStories: Bool = true,
        minAuthenticityProbability: Double = ConfigConstants.geminiMinAuthenticityProbability
    ) {
        let safePrimary = primaryMinProbability.isFinite ? min(0.95, max(0.50, primaryMinProbability)) : ConfigConstants.geminiDefaultMinProbability
        self.primaryMinProbability = safePrimary
        // For `noul` questions, confidence = max(p, 1 - p), so primaryMinConfidence must never exceed safePrimary
        // (otherwise setting the slider to 50% would silently reject probabilities in 0.50..<0.55).
        self.primaryMinConfidence = min(primaryMinConfidence, safePrimary)
        self.secondaryMinProbability = secondaryMinProbability ?? min(0.96, max(ConfigConstants.geminiSecondaryMinProbability, safePrimary + 0.07))
        self.secondaryMinConfidence = min(secondaryMinConfidence, self.secondaryMinProbability)
        self.secondaryMaxDelta = secondaryMaxDelta
        // Scale hybrid corroboration relative to `safePrimary` so raising the slider to 85-95% isn't bypassed.
        self.hybridMinProbability = hybridMinProbability ?? min(safePrimary, max(ConfigConstants.geminiHybridMinProbability, safePrimary - 0.07))
        self.hybridMinLocalScore = hybridMinLocalScore
        self.hybridMinBlendedConfidence = hybridMinBlendedConfidence ?? min(safePrimary, max(ConfigConstants.geminiHybridMinBlendedConfidence, safePrimary - 0.05))
        self.localRejectMaxProbability = localRejectMaxProbability
        self.localRejectMinConfidence = localRejectMinConfidence
        self.qualityFilterEnabled = qualityFilterEnabled
        self.minQualityScore = minQualityScore
        self.filterSyntheticAndFakeStories = filterSyntheticAndFakeStories
        self.minAuthenticityProbability = minAuthenticityProbability
    }
}

/// Pure, deterministic merge engine combining Stage 1 `LocalRoutingAnalysis` with Stage 2 cached/fresh
/// `GeminiRoutingCacheEntry` verdicts while enforcing Stage 0 hard vetoes and deterministic tie-breaking.
public struct GeminiDecisionMerger: Sendable {
    public struct MergeOutput: Sendable, Equatable {
        public var assignments: [SmartThemeAssignment]
        public var localCount: Int
        public var geminiCount: Int
        public var hybridCount: Int

        public init(
            assignments: [SmartThemeAssignment] = [],
            localCount: Int = 0,
            geminiCount: Int = 0,
            hybridCount: Int = 0
        ) {
            self.assignments = assignments
            self.localCount = localCount
            self.geminiCount = geminiCount
            self.hybridCount = hybridCount
        }
    }

    public init() {}

    public func merge(
        analysis: LocalRoutingAnalysis,
        cachedDecisionsByVideoAndTheme: [String: GeminiRoutingCacheEntry],
        mode: GeminiRoutingMode,
        thresholds: GeminiRoutingThresholds,
        maxThemesPerVideo: Int,
        now: Int,
        subscribedVideoIds: Set<String> = []
    ) -> MergeOutput {
        let themesById = Dictionary(uniqueKeysWithValues: analysis.eligibleThemes.map { ($0.themeId, $0) })
        let safeMaxThemes = max(1, maxThemesPerVideo)

        var allAssignments: [SmartThemeAssignment] = []
        var localCount = 0
        var geminiCount = 0
        var hybridCount = 0

        struct CandidateProposal {
            let themeId: String
            let sortOrder: Int
            let hasExplicitInclude: Bool
            let effectiveConfidence: Double
            let modelConfidence: Double?
            let localScore: Double
            let source: SmartThemeAssignmentSource
            let modelName: String?
            let reason: String
            let rawGeminiProbability: Double?
        }

        for videoId in analysis.orderedVideoIds {
            guard let assessment = analysis.assessmentsByVideoId[videoId] else { continue }
            let liveEligibleSet = Set(assessment.eligibleThemeIds)
            guard !liveEligibleSet.isEmpty else { continue }

            let isSubscribed = subscribedVideoIds.contains(videoId)
            let localByTheme = Dictionary(uniqueKeysWithValues: assessment.allScoredMatches.map { ($0.themeId, $0) })

            var proposals: [CandidateProposal] = []

            for themeId in assessment.eligibleThemeIds {
                guard let theme = themesById[themeId] else { continue }
                let localMatch = localByTheme[themeId]
                let localScore = localMatch?.score ?? 0.0
                let hasExplicitInclude = localMatch?.hasExplicitIncludeRule ?? false
                let cacheKey = "\(videoId):\(themeId)"
                let geminiEntry = cachedDecisionsByVideoAndTheme[cacheKey]

                // Optional quality rubric gate on unsubscribed/tag videos (never vetoes explicit `.include` or subscribed creators).
                if thresholds.qualityFilterEnabled,
                   !hasExplicitInclude,
                   !isSubscribed,
                   let qScore = geminiEntry?.qualityScore,
                   qScore < thresholds.minQualityScore {
                    continue
                }

                // Authenticity gate: reject AI-generated slop, fake crime stories, and hypothetical scenarios
                // on unsubscribed candidates (never vetoes explicit `.include` rules or subscribed creators).
                if thresholds.filterSyntheticAndFakeStories,
                   !hasExplicitInclude,
                   !isSubscribed,
                   let authProb = geminiEntry?.authenticityProbability,
                   authProb < thresholds.minAuthenticityProbability {
                    continue
                }

                // 1. Explicit `.include` keyword rule always wins priority (never vetoed by Gemini).
                if hasExplicitInclude, let localMatch {
                    if let geminiEntry,
                       geminiEntry.reason != "prompt_blocked",
                       geminiEntry.probability >= thresholds.hybridMinProbability {
                        let rawBlended = max(localMatch.score, 0.70 * geminiEntry.probability + 0.30 * localMatch.score)
                        // Floor explicit-include hybrid confidence so EPGScheduler's threshold check never drops it.
                        let blended = min(1.0, max(thresholds.hybridMinBlendedConfidence, rawBlended))
                        let pct = Int((geminiEntry.probability * 100.0).rounded())
                        proposals.append(
                            CandidateProposal(
                                themeId: themeId,
                                sortOrder: theme.sortOrder,
                                hasExplicitInclude: true,
                                effectiveConfidence: blended,
                                modelConfidence: geminiEntry.confidence,
                                localScore: localScore,
                                source: .hybrid,
                                modelName: geminiEntry.model,
                                reason: "Gemini (\(pct)%) + \(localMatch.primaryReason)",
                                rawGeminiProbability: geminiEntry.probability
                            )
                        )
                    } else {
                        proposals.append(
                            CandidateProposal(
                                themeId: themeId,
                                sortOrder: theme.sortOrder,
                                hasExplicitInclude: true,
                                effectiveConfidence: localMatch.score,
                                modelConfidence: nil,
                                localScore: localScore,
                                source: .localHeuristic,
                                modelName: nil,
                                reason: localMatch.primaryReason,
                                rawGeminiProbability: nil
                            )
                        )
                    }
                    continue
                }

                // 2. If we have a valid Gemini verdict for `(videoId, themeId)` (excluding safety-blocked sentinels), apply calibrated gates.
                if let geminiEntry, geminiEntry.reason != "prompt_blocked" {
                    let prob = geminiEntry.probability
                    let conf = geminiEntry.confidence
                    let pct = Int((prob * 100.0).rounded())
                    let visualTag = geminiEntry.usedThumbnail ? " visual" : ""

                    // Primary Gemini acceptance.
                    if prob >= thresholds.primaryMinProbability && conf >= thresholds.primaryMinConfidence {
                        let isHybrid = localScore >= thresholds.hybridMinLocalScore
                        let effective = isHybrid
                            ? min(1.0, max(prob, 0.75 * prob + 0.25 * localScore))
                            : prob
                        let reason: String
                        if isHybrid, let localReason = localMatch?.primaryReason {
                            reason = "Gemini\(visualTag) (\(pct)%) + \(localReason)"
                        } else {
                            reason = "Gemini\(visualTag) match for \(theme.name) (\(pct)%)"
                        }
                        proposals.append(
                            CandidateProposal(
                                themeId: themeId,
                                sortOrder: theme.sortOrder,
                                hasExplicitInclude: false,
                                effectiveConfidence: effective,
                                modelConfidence: conf,
                                localScore: localScore,
                                source: isHybrid ? .hybrid : .geminiDecisions,
                                modelName: geminiEntry.model,
                                reason: reason,
                                rawGeminiProbability: prob
                            )
                        )
                        continue
                    }

                    // Hybrid corroborated promotion (moderate Gemini + solid local signal; disabled in `.geminiPrimary`).
                    if mode != .geminiPrimary,
                       prob >= thresholds.hybridMinProbability,
                       localScore >= thresholds.hybridMinLocalScore {
                        let blended = 0.70 * prob + 0.30 * localScore
                        if blended >= thresholds.hybridMinBlendedConfidence {
                            let localReason = localMatch?.primaryReason ?? "local signal"
                            proposals.append(
                                CandidateProposal(
                                    themeId: themeId,
                                    sortOrder: theme.sortOrder,
                                    hasExplicitInclude: false,
                                    effectiveConfidence: min(1.0, blended),
                                    modelConfidence: conf,
                                    localScore: localScore,
                                    source: .hybrid,
                                    modelName: geminiEntry.model,
                                    reason: "Gemini\(visualTag) (\(pct)%) + \(localReason)",
                                    rawGeminiProbability: prob
                                )
                            )
                            continue
                        }
                    }

                    // High-confidence Gemini rejection overrides local matches.
                    if prob < thresholds.localRejectMaxProbability && conf >= thresholds.localRejectMinConfidence {
                        continue
                    }

                    // In `.geminiPrimary`, strictly require Gemini acceptance above threshold.
                    if mode == .geminiPrimary {
                        continue
                    }

                    // When text-only Gemini is genuinely uncertain on a cryptic title (`0.35..<hybridMinProbability`),
                    // preserve strong local matches (`>= 0.65` in `.hybrid` / `.verifyAndAugment`) rather than silently dropping them.
                    let uncertainFallbackFloor = mode == .hybrid ? 0.65 : ConfigConstants.geminiLocalFastAcceptConfidence
                    if let localMatch, localMatch.score >= uncertainFallbackFloor {
                        proposals.append(
                            CandidateProposal(
                                themeId: themeId,
                                sortOrder: theme.sortOrder,
                                hasExplicitInclude: false,
                                effectiveConfidence: localMatch.score,
                                modelConfidence: nil,
                                localScore: localScore,
                                source: .localHeuristic,
                                modelName: nil,
                                reason: localMatch.primaryReason,
                                rawGeminiProbability: nil
                            )
                        )
                    }
                    continue
                }

                // 3. No Gemini verdict (fast-accepted locally, prompt-blocked sentinel, offline, or over budget): graceful fallback to Stage 1 accepted matches.
                if let localMatch, localMatch.score >= ConfigConstants.smartThemeMinConfidence {
                    proposals.append(
                        CandidateProposal(
                            themeId: themeId,
                            sortOrder: theme.sortOrder,
                            hasExplicitInclude: false,
                            effectiveConfidence: localMatch.score,
                            modelConfidence: nil,
                            localScore: localScore,
                            source: .localHeuristic,
                            modelName: nil,
                            reason: localMatch.primaryReason,
                            rawGeminiProbability: nil
                        )
                    )
                }
            }

            guard !proposals.isEmpty else { continue }

            // Deterministic 6-key tie-breaking.
            proposals.sort { lhs, rhs in
                if lhs.hasExplicitInclude != rhs.hasExplicitInclude {
                    return lhs.hasExplicitInclude
                }
                let lConf = (lhs.effectiveConfidence * 1_000_000.0).rounded()
                let rConf = (rhs.effectiveConfidence * 1_000_000.0).rounded()
                if lConf != rConf { return lConf > rConf }
                let lModel = lhs.modelConfidence ?? 0.0
                let rModel = rhs.modelConfidence ?? 0.0
                if abs(lModel - rModel) > 1e-6 { return lModel > rModel }
                if abs(lhs.localScore - rhs.localScore) > 1e-6 { return lhs.localScore > rhs.localScore }
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.themeId < rhs.themeId
            }

            // Secondary match guard for Gemini-sourced slot #2 so channels stay crisp unless truly dual-topic.
            let primaryProposal = proposals[0]
            var acceptedForVideo: [CandidateProposal] = [primaryProposal]

            if safeMaxThemes > 1 && proposals.count > 1 {
                for candidate in proposals.dropFirst() {
                    if acceptedForVideo.count >= safeMaxThemes { break }
                    if candidate.hasExplicitInclude || candidate.source == .localHeuristic {
                        acceptedForVideo.append(candidate)
                        continue
                    }
                    if let candProb = candidate.rawGeminiProbability {
                        let primaryProb = primaryProposal.rawGeminiProbability ?? primaryProposal.effectiveConfidence
                        let passesSecondary = candProb >= thresholds.secondaryMinProbability
                            && candProb >= (primaryProb - thresholds.secondaryMaxDelta)
                        if passesSecondary {
                            acceptedForVideo.append(candidate)
                        }
                    }
                }
            }

            for chosen in acceptedForVideo {
                switch chosen.source {
                case .localHeuristic: localCount += 1
                case .geminiDecisions: geminiCount += 1
                case .hybrid: hybridCount += 1
                }
                allAssignments.append(
                    SmartThemeAssignment(
                        videoId: videoId,
                        themeId: chosen.themeId,
                        confidence: chosen.effectiveConfidence,
                        reason: chosen.reason,
                        assignedAt: now,
                        source: chosen.source,
                        modelName: chosen.modelName,
                        modelConfidence: chosen.modelConfidence
                    )
                )
            }
        }

        return MergeOutput(
            assignments: allAssignments,
            localCount: localCount,
            geminiCount: geminiCount,
            hybridCount: hybridCount
        )
    }
}
