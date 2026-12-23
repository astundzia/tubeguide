import Foundation
import TubeGuideDomain

/// Immutable per-scheduling-pass personalization model derived from watch history,
/// explicit interactions (likes/dislikes/skips/snoozes/dismissals), and live YouTube feed signals.
public struct PersonalizationProfile: Sendable, Equatable {
    /// Bayesian-shrunk creator affinity score in `[-1.0, +1.0]` keyed by `channelId`.
    public let creatorAffinityByChannelId: [String: Double]
    /// Active YouTube feed signals keyed by `videoId`.
    public let feedSignalsByVideoId: [String: [FeedSignal]]
    /// Median duration in seconds of completed videos (`nil` when fewer than 3 completions exist).
    public let preferredDurationSec: Double?

    public init(
        creatorAffinityByChannelId: [String: Double] = [:],
        feedSignalsByVideoId: [String: [FeedSignal]] = [:],
        preferredDurationSec: Double? = nil
    ) {
        self.creatorAffinityByChannelId = creatorAffinityByChannelId
        self.feedSignalsByVideoId = feedSignalsByVideoId
        self.preferredDurationSec = preferredDurationSec
    }

    public static let empty = PersonalizationProfile()

    public var hasAnySignals: Bool {
        !creatorAffinityByChannelId.isEmpty
            || !feedSignalsByVideoId.isEmpty
            || preferredDurationSec != nil
    }

    /// Raw creator affinity in `[-1.0, +1.0]` (`0.0` = neutral / unknown).
    public func creatorAffinity(for channelId: String) -> Double {
        creatorAffinityByChannelId[channelId] ?? 0.0
    }

    /// Creator affinity mapped linearly to `[0.0, 1.0]` (`0.5` = neutral).
    public func creatorAffinityUnit(for channelId: String) -> Double {
        min(1.0, max(0.0, (creatorAffinity(for: channelId) + 1.0) * 0.5))
    }

    /// Computes feed prominence score in `[0.0, 1.0]` based on where and how prominently
    /// YouTube surfaced `videoId` (Watch Later, Home Feed, Topic Chip, Up Next, Sub Feed).
    public func feedScore(for videoId: String, now: Int) -> Double {
        guard let signals = feedSignalsByVideoId[videoId], !signals.isEmpty else {
            return 0.0
        }

        var bestScore = 0.0
        var distinctSources: Set<VideoFeedSource> = []

        for signal in signals {
            distinctSources.insert(signal.source)
            let ageHours = max(0.0, Double(now - signal.seenAt) / 3600.0)
            let rank = Double(max(0, signal.rank))
            let candidateScore: Double

            switch signal.source {
            case .watchLater:
                // User explicitly saved this video — keep strong prominence with gentle rank preference.
                candidateScore = max(0.75, 0.96 - 0.002 * rank)
            case .homeFeed:
                let rankBase = max(0.38, 0.92 - 0.012 * rank)
                let decay = pow(2.0, -ageHours / 72.0)
                candidateScore = rankBase * decay
            case .homeTopicChip:
                let rankBase = max(0.32, 0.82 - 0.012 * rank)
                let decay = pow(2.0, -ageHours / 72.0)
                candidateScore = rankBase * decay
            case .channelTag:
                let rankBase = max(0.34, 0.80 - 0.010 * rank)
                let decay = pow(2.0, -ageHours / 96.0)
                candidateScore = rankBase * decay
            case .relatedUpNext:
                let rankBase = max(0.30, 0.80 - 0.020 * rank)
                let decay = pow(2.0, -ageHours / 96.0)
                candidateScore = rankBase * decay
            case .subscriptionsFeed:
                let rankBase = max(0.28, 0.72 - 0.008 * rank)
                let decay = pow(2.0, -ageHours / 96.0)
                candidateScore = rankBase * decay
            case .likedVideos:
                candidateScore = 0.22
            }

            if candidateScore > bestScore {
                bestScore = candidateScore
            }
        }

        // Small corroboration bonus when multiple distinct YouTube surfaces agree on a video.
        let corroborationBonus = distinctSources.count >= 2 ? 0.08 : 0.0
        return min(1.0, max(0.0, bestScore + corroborationBonus))
    }

    /// Soft duration preference match in `(0.0, 1.0]` relative to the user's completed-video median.
    public func durationMatchScore(for durationSec: Int) -> Double? {
        guard let preferred = preferredDurationSec, preferred >= 60, durationSec > 0 else {
            return nil
        }
        let ratio = log(Double(max(60, durationSec)) / preferred)
        return min(1.0, max(0.0, exp(-abs(ratio) / 1.15)))
    }

    /// Age-adjusted channel-relative view metric so brand-new uploads (< 72h old) are evaluated
    /// by early view velocity rather than being penalized against week-old catalog videos.
    public static func effectiveChannelRelativeViewsMetric(
        viewCount: Int,
        medianViews: Int,
        publishedAt: Int,
        now: Int
    ) -> Double {
        let rawRatio = Double(max(0, viewCount)) / Double(max(medianViews, 1))
        let ageSec = now - publishedAt
        guard ageSec > 0 && ageSec < (72 * 3600) else {
            return rawRatio
        }
        let ageHours = max(1.0, Double(ageSec) / 3600.0)
        let viewsPerHour = Double(max(0, viewCount)) / ageHours
        let baselineViewsPerHour = Double(max(medianViews, 1)) / 168.0
        let velocityRatio = min(4.0, viewsPerHour / max(baselineViewsPerHour, 0.01))
        return max(rawRatio, velocityRatio)
    }

    /// Gentle fresh-upload bonus in `[0.0, 0.16]` for uploads < 48h old from subscribed
    /// or positively-rated creators so brand-new drops surface promptly.
    public func freshUploadBonus(
        for video: Video,
        channel: Channel?,
        now: Int
    ) -> Double {
        let ageSec = now - video.publishedAt
        guard ageSec >= 0 && ageSec < (48 * 3600) else { return 0.0 }
        let affinity = creatorAffinity(for: video.channelId)
        let isSubscribed = channel?.isSubscribed ?? false
        guard isSubscribed || affinity >= 0.15 else { return 0.0 }
        guard affinity > -0.25 else { return 0.0 }

        let ageFactor = 1.0 - (Double(ageSec) / Double(48 * 3600))
        let creatorBoost = isSubscribed ? 0.10 : 0.08
        let affinityExtra = max(0.0, affinity) * 0.06
        return min(0.16, (creatorBoost + affinityExtra) * ageFactor)
    }
}

/// Builds a `PersonalizationProfile` from local watch history, explicit user interactions,
/// dismissed videos, and synced YouTube feed signals.
public struct PersonalizationEngine: Sendable {
    public static let affinityHalfLifeDays: Double = 60.0
    public static let bayesianPriorStrength: Double = 2.0

    public init() {}

    public func buildProfile(
        watchHistory: [WatchHistoryEntry],
        videosById: [String: Video],
        feedSignals: [FeedSignal],
        interactions: [VideoInteractionSignal],
        now: Int
    ) -> PersonalizationProfile {
        var numeratorByChannel: [String: Double] = [:]
        var denominatorByChannel: [String: Double] = [:]
        var completedDurations: [Double] = []

        // 1. Watch history completion & recency signals.
        for entry in watchHistory {
            guard let video = videosById[entry.videoId] else { continue }
            let ageDays = max(0.0, Double(now - entry.watchedAt) / 86_400.0)
            let decay = pow(2.0, -ageDays / Self.affinityHalfLifeDays)

            let qualitySignal: Double
            if entry.percentWatched >= 70 {
                qualitySignal = 1.0
                if video.rawDurationSec >= 60 {
                    completedDurations.append(Double(video.rawDurationSec))
                }
            } else if entry.percentWatched >= 40 {
                qualitySignal = 0.65
                if video.rawDurationSec >= 60 && entry.progressSec >= 300 {
                    completedDurations.append(Double(video.rawDurationSec))
                }
            } else if entry.percentWatched >= 15 {
                qualitySignal = 0.25
            } else if entry.progressSec > 0 {
                // Started playing in TubeGuide and bailed early (< 15%).
                qualitySignal = -0.20
            } else {
                // Imported from YouTube watch history (which omits exact completion %):
                // the user still actively chose to watch this creator on YouTube.
                qualitySignal = 0.55
            }

            numeratorByChannel[video.channelId, default: 0] += qualitySignal * decay
            denominatorByChannel[video.channelId, default: 0] += abs(qualitySignal) * decay
        }

        // 2. Explicit user interactions (likes, dislikes, finishes, quick skips, snoozes, dismissals).
        var dismissedInteractionVideoIds: Set<String> = []
        for interaction in interactions {
            guard !interaction.channelId.isEmpty else { continue }
            let ageDays = max(0.0, Double(now - interaction.recordedAt) / 86_400.0)
            let decay = pow(2.0, -ageDays / Self.affinityHalfLifeDays)

            let weight: Double
            switch interaction.kind {
            case .like:
                weight = 1.5
            case .finish:
                weight = 1.0
            case .dislike:
                weight = -1.5
            case .dismiss:
                weight = -0.8
                dismissedInteractionVideoIds.insert(interaction.videoId)
            case .quickSkip:
                weight = -0.6
            case .snooze:
                weight = -0.4
            case .showLess:
                weight = -2.0
            }

            numeratorByChannel[interaction.channelId, default: 0] += weight * decay
            denominatorByChannel[interaction.channelId, default: 0] += abs(weight) * decay
        }

        // 3. Legacy dismissed video flags not yet mirrored in `video_interactions`.
        for video in videosById.values where video.isDismissed && !dismissedInteractionVideoIds.contains(video.videoId) {
            numeratorByChannel[video.channelId, default: 0] += -0.5
            denominatorByChannel[video.channelId, default: 0] += 0.5
        }

        // Bayesian shrinkage: `score = num / (den + prior)` keeps low-sample creators near 0.
        var affinityByChannel: [String: Double] = [:]
        affinityByChannel.reserveCapacity(denominatorByChannel.count)
        for (channelId, den) in denominatorByChannel where den > 1e-6 {
            let num = numeratorByChannel[channelId] ?? 0.0
            let shrunk = num / (den + Self.bayesianPriorStrength)
            affinityByChannel[channelId] = min(1.0, max(-1.0, shrunk))
        }

        let feedSignalsByVideoId = Dictionary(grouping: feedSignals, by: \.videoId)

        let preferredDurationSec: Double?
        if completedDurations.count >= 3 {
            completedDurations.sort()
            let mid = completedDurations.count / 2
            if completedDurations.count.isMultiple(of: 2) {
                preferredDurationSec = (completedDurations[mid - 1] + completedDurations[mid]) * 0.5
            } else {
                preferredDurationSec = completedDurations[mid]
            }
        } else {
            preferredDurationSec = nil
        }

        return PersonalizationProfile(
            creatorAffinityByChannelId: affinityByChannel,
            feedSignalsByVideoId: feedSignalsByVideoId,
            preferredDurationSec: preferredDurationSec
        )
    }
}
