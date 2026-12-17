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

    public init(
        videoId: String,
        themeViewPercentile: Double,
        channelViewPercentile: Double,
        vNorm: Double,
        freshness: Double,
        engagement: Double,
        baseScore: Double
    ) {
        self.videoId = videoId
        self.themeViewPercentile = themeViewPercentile
        self.channelViewPercentile = channelViewPercentile
        self.vNorm = vNorm
        self.freshness = freshness
        self.engagement = engagement
        self.baseScore = baseScore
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
        now: Int
    ) -> [String: VideoScoreComponents] {
        guard !candidates.isEmpty else { return [:] }

        var themeLogViews: [Double] = []
        themeLogViews.reserveCapacity(candidates.count)
        var themeEngagements: [Double] = []
        themeEngagements.reserveCapacity(candidates.count)
        var channelRelViewsRaw: [String: [Double]] = [:]

        var perVideoLogViews: [String: Double] = [:]
        perVideoLogViews.reserveCapacity(candidates.count)
        var perVideoChannelRelViews: [String: Double] = [:]
        perVideoChannelRelViews.reserveCapacity(candidates.count)
        var perVideoEngagement: [String: Double] = [:]
        perVideoEngagement.reserveCapacity(candidates.count)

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
            channelRelViewsRaw[video.channelId, default: []].append(channelRelViews)

            perVideoLogViews[video.videoId] = logViews
            perVideoChannelRelViews[video.videoId] = channelRelViews
            perVideoEngagement[video.videoId] = engagement
        }

        let sortedThemeLogViews = themeLogViews.sorted()
        let sortedThemeEngagements = themeEngagements.sorted()
        let sortedChannelRelViews = channelRelViewsRaw.mapValues { $0.sorted() }

        let halfLifeDays = activeRecencyWindow.halfLifeDays
        var componentsById: [String: VideoScoreComponents] = [:]
        componentsById.reserveCapacity(candidates.count)

        for video in candidates {
            let logViews = perVideoLogViews[video.videoId] ?? 0.0
            let channelRel = perVideoChannelRelViews[video.videoId] ?? 0.0
            let engMetric = perVideoEngagement[video.videoId] ?? 0.0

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
            let base = Self.baseScore(
                vNorm: vNorm,
                freshness: freshness,
                engagement: engagement,
                viewPriority: viewPriority
            )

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
        guard !candidates.isEmpty else { return [] }
        let baseComponents = computeBaseComponents(
            for: candidates,
            channelsById: channelsById,
            viewPriority: settings.viewPriority,
            activeRecencyWindow: activeRecencyWindow,
            now: now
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
        var scored: [ScoredCandidate] = []
        scored.reserveCapacity(candidates.count)

        for video in candidates {
            guard let components = baseComponents[video.videoId] else { continue }
            let jitter = DeterministicPRNG.jitter(
                utcDateString: utcDateString,
                themeId: themeId,
                slotIndex: slotIndex,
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
