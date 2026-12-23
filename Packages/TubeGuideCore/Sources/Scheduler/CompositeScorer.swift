import Foundation
import TubeGuideDomain

/// Pre-jitter score breakdown for a single candidate video within a theme pool (Section 5.3).
public struct VideoScoreComponents: Sendable, Equatable {
    public let videoId: String
    public let themeViewPercentile: Double
    public let channelViewPercentile: Double
    public let vNorm: Double
    public let freshness: Double
    public let engagement: Double
    public let baseScore: Double
    public let creatorAffinity: Double?
    public let feedSignalScore: Double?
    public let personalizationScore: Double?

    public init(
        videoId: String,
        themeViewPercentile: Double,
        channelViewPercentile: Double,
        vNorm: Double,
        freshness: Double,
        engagement: Double,
        baseScore: Double,
        creatorAffinity: Double? = nil,
        feedSignalScore: Double? = nil,
        personalizationScore: Double? = nil
    ) {
        self.videoId = videoId
        self.themeViewPercentile = themeViewPercentile
        self.channelViewPercentile = channelViewPercentile
        self.vNorm = vNorm
        self.freshness = freshness
        self.engagement = engagement
        self.baseScore = baseScore
        self.creatorAffinity = creatorAffinity
        self.feedSignalScore = feedSignalScore
        self.personalizationScore = personalizationScore
    }
}

/// Candidate paired with its full Section 5.3 composite curation score and deterministic jitter.
public struct ScoredCandidate: Sendable, Equatable {
    public let video: Video
    public let components: VideoScoreComponents
    public let jitter: Double
    public let score: Double

    public var vNorm: Double { components.vNorm }
    public var freshness: Double { components.freshness }
    public var engagement: Double { components.engagement }
    public var baseScore: Double { components.baseScore }

    public init(
        video: Video,
        components: VideoScoreComponents,
        jitter: Double,
        score: Double
    ) {
        self.video = video
        self.components = components
        self.jitter = jitter
        self.score = score
    }
}

/// Implements the Section 5.3 normalized view, freshness decay, engagement, and composite
/// curation scoring model verbatim.
public struct CompositeScorer: Sendable {
    public static let freshnessWeight: Double = 0.6
    public static let engagementWeight: Double = 0.4

    public init() {}

    /// Computes the percentile rank of `value` within `values` mapped to `[0.0, 1.0]`.
    ///
    /// Uses mid-rank tie handling normalized by `(n - 1)` when `value` appears in `values`
    /// (`0.5` for singleton or all-tied pools), guaranteeing full `[0.0, 1.0]` dynamic range.
    public static func percentileRank(of value: Double, in values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.5 }
        if values.count == 1 {
            if value < values[0] { return 0.0 }
            if value > values[0] { return 1.0 }
            return 0.5
        }

        var lessCount = 0
        var equalCount = 0
        for item in values {
            if item < value {
                lessCount += 1
            } else if item == value {
                equalCount += 1
            }
        }

        return normalizePercentileRank(
            lessCount: lessCount,
            equalCount: equalCount,
            totalCount: values.count
        )
    }

    /// Binary-search percentile rank over a pre-sorted ascending array.
    internal static func percentileRank(of value: Double, inSorted sortedValues: [Double]) -> Double {
        guard !sortedValues.isEmpty else { return 0.5 }
        if sortedValues.count == 1 {
            if value < sortedValues[0] { return 0.0 }
            if value > sortedValues[0] { return 1.0 }
            return 0.5
        }

        // lowerBound: first index with sortedValues[i] >= value
        var low = 0
        var high = sortedValues.count
        while low < high {
            let mid = low + (high - low) / 2
            if sortedValues[mid] < value {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let lessCount = low

        // upperBound: first index with sortedValues[i] > value
        var upperLow = lessCount
        var upperHigh = sortedValues.count
        while upperLow < upperHigh {
            let mid = upperLow + (upperHigh - upperLow) / 2
            if sortedValues[mid] <= value {
                upperLow = mid + 1
            } else {
                upperHigh = mid
            }
        }
        let equalCount = upperLow - lessCount

        return normalizePercentileRank(
            lessCount: lessCount,
            equalCount: equalCount,
            totalCount: sortedValues.count
        )
    }

    private static func normalizePercentileRank(
        lessCount: Int,
        equalCount: Int,
        totalCount: Int
    ) -> Double {
        if equalCount > 0 {
            let midRank = Double(lessCount) + 0.5 * Double(equalCount - 1)
            return min(1.0, max(0.0, midRank / Double(totalCount - 1)))
        } else {
            return min(1.0, max(0.0, Double(lessCount) / Double(totalCount)))
        }
    }

    /// Theme-level view metric: `log10(views + 1)`.
    public static func logViewsMetric(viewCount: Int) -> Double {
        log10(Double(max(0, viewCount)) + 1.0)
    }

    /// Channel-relative view metric: `views / max(median_views_c, 1)`.
    public static func channelRelativeViewsMetric(viewCount: Int, medianViews: Int) -> Double {
        Double(max(0, viewCount)) / Double(max(medianViews, 1))
    }

    /// Engagement metric: `like_count / max(view_count, 1)`.
    public static func engagementMetric(likeCount: Int, viewCount: Int) -> Double {
        Double(max(0, likeCount)) / Double(max(viewCount, 1))
    }

    /// Exponential freshness decay: `F(v) = 2^(-max(0, age_days) / tau)`.
    public static func freshnessScore(
        publishedAt: Int,
        now: Int,
        halfLifeDays: Double
    ) -> Double {
        guard halfLifeDays > 0 else { return 0.0 }
        let ageDays = max(0.0, Double(now - publishedAt) / 86_400.0)
        return pow(2.0, -ageDays / halfLifeDays)
    }

    /// Weighted pre-jitter composite score:
    /// `(w_views * V_norm + 0.6 * F + 0.4 * E) / (w_views + 0.6 + 0.4)`.
    public static func baseScore(
        vNorm: Double,
        freshness: Double,
        engagement: Double,
        viewPriority: ViewPriorityLevel
    ) -> Double {
        let wViews = viewPriority.weight
        let numerator = wViews * vNorm + freshnessWeight * freshness + engagementWeight * engagement
        let denominator = wViews + freshnessWeight + engagementWeight
        return numerator / denominator
    }

    /// Computes pre-jitter `VideoScoreComponents` for every candidate in the theme pool.
    public func computeBaseComponents(
        for candidates: [Video],
        channelsById: [String: Channel],
        viewPriority: ViewPriorityLevel,
        activeRecencyWindow: RecencyWindow,
        now: Int,
        channelShowLessLevels: [String: Int] = [:]
    ) -> [String: VideoScoreComponents] {
        guard !candidates.isEmpty else { return [:] }

        var themeLogViews: [Double] = []
        themeLogViews.reserveCapacity(candidates.count)
        var themeEngagements: [Double] = []
        themeEngagements.reserveCapacity(candidates.count)
        var channelRelViewsPerCandidate: [Double] = []
        channelRelViewsPerCandidate.reserveCapacity(candidates.count)
        var channelRelViewsRaw: [String: [Double]] = [:]

        for video in candidates {
            let logViews = Self.logViewsMetric(viewCount: video.viewCount)
            let medianViews = channelsById[video.channelId]?.medianViews ?? 1
            let channelRelViews = Self.channelRelativeViewsMetric(
                viewCount: video.viewCount,
                medianViews: medianViews
            )
            let engagement = Self.engagementMetric(
                likeCount: video.likeCount,
                viewCount: video.viewCount
            )

            themeLogViews.append(logViews)
            themeEngagements.append(engagement)
            channelRelViewsPerCandidate.append(channelRelViews)
            channelRelViewsRaw[video.channelId, default: []].append(channelRelViews)
        }

        let sortedThemeLogViews = themeLogViews.sorted()
        let sortedThemeEngagements = themeEngagements.sorted()
        let sortedChannelRelViews = channelRelViewsRaw.mapValues { $0.sorted() }

        let halfLifeDays = activeRecencyWindow.halfLifeDays
        var componentsById: [String: VideoScoreComponents] = [:]
        componentsById.reserveCapacity(candidates.count)

        for (index, video) in candidates.enumerated() {
            let logViews = themeLogViews[index]
            let channelRel = channelRelViewsPerCandidate[index]
            let engMetric = themeEngagements[index]

            let pctTheme = Self.percentileRank(of: logViews, inSorted: sortedThemeLogViews)
            let pctChannel = Self.percentileRank(
                of: channelRel,
                inSorted: sortedChannelRelViews[video.channelId] ?? []
            )
            let vNorm = 0.5 * pctTheme + 0.5 * pctChannel
            let freshness = Self.freshnessScore(
                publishedAt: video.publishedAt,
                now: now,
                halfLifeDays: halfLifeDays
            )
            let engagement = Self.percentileRank(of: engMetric, inSorted: sortedThemeEngagements)
            let rawBase = Self.baseScore(
                vNorm: vNorm,
                freshness: freshness,
                engagement: engagement,
                viewPriority: viewPriority
            )
            let showLessPenalty = ConfigConstants.showLessScorePenalty(
                forLevel: channelShowLessLevels[video.channelId] ?? 0
            )
            let base = max(0.0, rawBase - showLessPenalty)

            componentsById[video.videoId] = VideoScoreComponents(
                videoId: video.videoId,
                themeViewPercentile: pctTheme,
                channelViewPercentile: pctChannel,
                vNorm: vNorm,
                freshness: freshness,
                engagement: engagement,
                baseScore: base
            )
        }

        return componentsById
    }

    /// Computes pre-jitter `VideoScoreComponents` with optional personalization signals
    /// (creator affinity, YouTube feed prominence, duration preference, and age-adjusted
    /// velocity for new uploads).
    ///
    /// When `personalization` is `nil`, has no signals, or `personalizationStrength <= 0`,
    /// delegates directly to the exact Section 5.3 baseline calculation.
    public func computeBaseComponents(
        for candidates: [Video],
        channelsById: [String: Channel],
        viewPriority: ViewPriorityLevel,
        activeRecencyWindow: RecencyWindow,
        now: Int,
        personalization: PersonalizationProfile?,
        personalizationStrength: Double,
        channelShowLessLevels: [String: Int] = [:]
    ) -> [String: VideoScoreComponents] {
        guard !candidates.isEmpty else { return [:] }
        let strength = personalizationStrength.isFinite
            ? min(1.0, max(0.0, personalizationStrength))
            : 0.0
        guard let profile = personalization, strength > 0.0001, profile.hasAnySignals else {
            return computeBaseComponents(
                for: candidates,
                channelsById: channelsById,
                viewPriority: viewPriority,
                activeRecencyWindow: activeRecencyWindow,
                now: now,
                channelShowLessLevels: channelShowLessLevels
            )
        }

        var themeLogViews: [Double] = []
        themeLogViews.reserveCapacity(candidates.count)
        var themeEngagements: [Double] = []
        themeEngagements.reserveCapacity(candidates.count)
        var channelRelViewsPerCandidate: [Double] = []
        channelRelViewsPerCandidate.reserveCapacity(candidates.count)
        var channelRelViewsRaw: [String: [Double]] = [:]

        for video in candidates {
            let logViews = Self.logViewsMetric(viewCount: video.viewCount)
            let medianViews = channelsById[video.channelId]?.medianViews ?? 1
            let rawChannelRel = Self.channelRelativeViewsMetric(
                viewCount: video.viewCount,
                medianViews: medianViews
            )
            let velocityChannelRel = PersonalizationProfile.effectiveChannelRelativeViewsMetric(
                viewCount: video.viewCount,
                medianViews: medianViews,
                publishedAt: video.publishedAt,
                now: now
            )
            let blendedChannelRel = rawChannelRel + (velocityChannelRel - rawChannelRel) * strength
            let engagement = Self.engagementMetric(
                likeCount: video.likeCount,
                viewCount: video.viewCount
            )

            themeLogViews.append(logViews)
            themeEngagements.append(engagement)
            channelRelViewsPerCandidate.append(blendedChannelRel)
            channelRelViewsRaw[video.channelId, default: []].append(blendedChannelRel)
        }

        let sortedThemeLogViews = themeLogViews.sorted()
        let sortedThemeEngagements = themeEngagements.sorted()
        let sortedChannelRelViews = channelRelViewsRaw.mapValues { $0.sorted() }

        let halfLifeDays = activeRecencyWindow.halfLifeDays
        let hasAffinity = !profile.creatorAffinityByChannelId.isEmpty
        let hasFeedSignals = !profile.feedSignalsByVideoId.isEmpty
        let wViews = viewPriority.weight
        let wAffinity = hasAffinity ? (0.85 * strength) : 0.0
        let wFeed = hasFeedSignals ? (0.90 * strength) : 0.0

        var componentsById: [String: VideoScoreComponents] = [:]
        componentsById.reserveCapacity(candidates.count)

        for (index, video) in candidates.enumerated() {
            let logViews = themeLogViews[index]
            let channelRel = channelRelViewsPerCandidate[index]
            let engMetric = themeEngagements[index]

            let pctTheme = Self.percentileRank(of: logViews, inSorted: sortedThemeLogViews)
            let pctChannel = Self.percentileRank(
                of: channelRel,
                inSorted: sortedChannelRelViews[video.channelId] ?? []
            )
            let vNorm = 0.5 * pctTheme + 0.5 * pctChannel
            let freshness = Self.freshnessScore(
                publishedAt: video.publishedAt,
                now: now,
                halfLifeDays: halfLifeDays
            )
            let engagement = Self.percentileRank(of: engMetric, inSorted: sortedThemeEngagements)

            let rawAffinity = profile.creatorAffinity(for: video.channelId)
            let affinityUnit = profile.creatorAffinityUnit(for: video.channelId)
            let feedScore = profile.feedScore(for: video.videoId, now: now)
            let durationMatch = profile.durationMatchScore(for: video.rawDurationSec)
            let wDuration = durationMatch != nil ? (0.20 * strength) : 0.0
            let showLessLevel = channelShowLessLevels[video.channelId] ?? 0
            let showLessPenalty = ConfigConstants.showLessScorePenalty(forLevel: showLessLevel)
            let freshUploadBonus = showLessLevel > 0
                ? 0.0
                : profile.freshUploadBonus(
                    for: video,
                    channel: channelsById[video.channelId],
                    now: now
                ) * strength

            let numerator = (wViews * vNorm)
                + (Self.freshnessWeight * freshness)
                + (Self.engagementWeight * engagement)
                + (wAffinity * affinityUnit)
                + (wFeed * feedScore)
                + (wDuration * (durationMatch ?? 0.5))
            let denominator = wViews + Self.freshnessWeight + Self.engagementWeight + wAffinity + wFeed + wDuration
            let base = min(1.0, max(0.0, (numerator / denominator) + freshUploadBonus - showLessPenalty))

            let personalizationWeightSum = wAffinity + wFeed + wDuration
            let personalizationCombined: Double? = personalizationWeightSum > 0
                ? ((wAffinity * affinityUnit) + (wFeed * feedScore) + (wDuration * (durationMatch ?? 0.5))) / personalizationWeightSum
                : nil

            componentsById[video.videoId] = VideoScoreComponents(
                videoId: video.videoId,
                themeViewPercentile: pctTheme,
                channelViewPercentile: pctChannel,
                vNorm: vNorm,
                freshness: freshness,
                engagement: engagement,
                baseScore: base,
                creatorAffinity: hasAffinity ? rawAffinity : nil,
                feedSignalScore: hasFeedSignals ? feedScore : nil,
                personalizationScore: personalizationCombined
            )
        }

        return componentsById
    }

    /// Scores and deterministically ranks `candidates` for `(utcDateString(now), themeId, slotIndex)`.
    public func scoreCandidates(
        _ candidates: [Video],
        channelsById: [String: Channel],
        settings: CurationSettings,
        activeRecencyWindow: RecencyWindow,
        now: Int,
        themeId: String,
        slotIndex: Int
    ) -> [ScoredCandidate] {
        scoreCandidates(
            candidates,
            channelsById: channelsById,
            settings: settings,
            activeRecencyWindow: activeRecencyWindow,
            now: now,
            themeId: themeId,
            slotIndex: slotIndex,
            personalization: nil
        )
    }

    /// Scores and deterministically ranks `candidates` with optional personalization signals.
    public func scoreCandidates(
        _ candidates: [Video],
        channelsById: [String: Channel],
        settings: CurationSettings,
        activeRecencyWindow: RecencyWindow,
        now: Int,
        themeId: String,
        slotIndex: Int,
        personalization: PersonalizationProfile?
    ) -> [ScoredCandidate] {
        guard !candidates.isEmpty else { return [] }
        let baseComponents = computeBaseComponents(
            for: candidates,
            channelsById: channelsById,
            viewPriority: settings.viewPriority,
            activeRecencyWindow: activeRecencyWindow,
            now: now,
            personalization: personalization,
            personalizationStrength: settings.personalizationStrength,
            channelShowLessLevels: settings.channelShowLessLevels
        )
        let utcDate = DeterministicPRNG.utcDateString(from: now)
        return applySlotJitter(
            to: candidates,
            baseComponents: baseComponents,
            utcDateString: utcDate,
            themeId: themeId,
            slotIndex: slotIndex
        )
    }

    /// Applies deterministic slot-specific jitter `J in [-0.03, +0.03]` to pre-computed
    /// `baseComponents` and returns candidates sorted highest-score first.
    public func applySlotJitter(
        to candidates: [Video],
        baseComponents: [String: VideoScoreComponents],
        utcDateString: String,
        themeId: String,
        slotIndex: Int
    ) -> [ScoredCandidate] {
        let jitterPrefix = DeterministicPRNG.jitterSeedPrefix(
            utcDateString: utcDateString,
            themeId: themeId,
            slotIndex: slotIndex
        )
        var scored: [ScoredCandidate] = []
        scored.reserveCapacity(candidates.count)

        for video in candidates {
            guard let components = baseComponents[video.videoId] else { continue }
            let jitter = DeterministicPRNG.jitter(
                fromJitterPrefix: jitterPrefix,
                videoId: video.videoId
            )
            scored.append(
                ScoredCandidate(
                    video: video,
                    components: components,
                    jitter: jitter,
                    score: components.baseScore + jitter
                )
            )
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.video.publishedAt != rhs.video.publishedAt {
                return lhs.video.publishedAt > rhs.video.publishedAt
            }
            return lhs.video.videoId < rhs.video.videoId
        }
        return scored
    }
}
