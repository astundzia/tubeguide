import Foundation
import TubeGuideDomain

/// Identifies unsubscribed creators the user repeatedly watches or likes so TubeGuide can
/// silently poll their zero-quota YouTube RSS feeds (`videos.xml?channel_id=...`) and
/// stay fresh on their new uploads without modifying the user's YouTube subscriptions.
public struct ImplicitCreatorTracker: Sendable {
    public let minWatches: Int
    public let maxChannels: Int

    public init(
        minWatches: Int = ConfigConstants.implicitFavoriteMinWatches,
        maxChannels: Int = ConfigConstants.implicitFavoriteMaxChannels
    ) {
        self.minWatches = max(1, minWatches)
        self.maxChannels = max(1, maxChannels)
    }

    /// Pure selection logic returning up to `maxChannels` unsubscribed, non-blocked channels
    /// ranked by implicit watch & engagement affinity.
    public func selectImplicitFavoriteChannels(
        channels: [Channel],
        videosById: [String: Video],
        watchHistory: [WatchHistoryEntry],
        feedSignals: [FeedSignal] = [],
        interactions: [VideoInteractionSignal] = []
    ) -> [Channel] {
        let candidateChannelsById = Dictionary(
            uniqueKeysWithValues: channels
                .filter { !$0.isSubscribed && !$0.isBlocked && $0.channelId.hasPrefix("UC") }
                .map { ($0.channelId, $0) }
        )
        guard !candidateChannelsById.isEmpty else { return [] }

        var watchedVideoIdsByChannel: [String: Set<String>] = [:]
        var latestWatchedAtByChannel: [String: Int] = [:]
        var feedVideoIdsByChannel: [String: Set<String>] = [:]
        var likedCountByChannel: [String: Int] = [:]
        var negativeCountByChannel: [String: Int] = [:]

        for entry in watchHistory {
            guard entry.percentWatched >= 40 || entry.progressSec >= 120 else { continue }
            guard let video = videosById[entry.videoId],
                  candidateChannelsById[video.channelId] != nil else {
                continue
            }
            watchedVideoIdsByChannel[video.channelId, default: []].insert(entry.videoId)
            latestWatchedAtByChannel[video.channelId] = max(
                latestWatchedAtByChannel[video.channelId] ?? 0,
                entry.watchedAt
            )
        }

        for signal in feedSignals {
            guard signal.source == .homeFeed
                || signal.source == .homeTopicChip
                || signal.source == .watchLater
                || signal.source == .relatedUpNext else {
                continue
            }
            guard let video = videosById[signal.videoId],
                  candidateChannelsById[video.channelId] != nil else {
                continue
            }
            feedVideoIdsByChannel[video.channelId, default: []].insert(signal.videoId)
        }

        for interaction in interactions {
            guard candidateChannelsById[interaction.channelId] != nil else { continue }
            switch interaction.kind {
            case .like, .finish:
                likedCountByChannel[interaction.channelId, default: 0] += 1
                latestWatchedAtByChannel[interaction.channelId] = max(
                    latestWatchedAtByChannel[interaction.channelId] ?? 0,
                    interaction.recordedAt
                )
            case .dislike, .dismiss:
                negativeCountByChannel[interaction.channelId, default: 0] += 1
            case .showLess:
                negativeCountByChannel[interaction.channelId, default: 0] += 2
            case .quickSkip, .snooze:
                break
            }
        }

        var scored: [(channel: Channel, score: Int, latestAt: Int)] = []
        for (channelId, channel) in candidateChannelsById {
            let watchCount = watchedVideoIdsByChannel[channelId]?.count ?? 0
            let feedCount = feedVideoIdsByChannel[channelId]?.count ?? 0
            let likeCount = likedCountByChannel[channelId] ?? 0
            let negCount = negativeCountByChannel[channelId] ?? 0

            // Never auto-follow a creator the user actively dislikes/dismisses more than watches.
            if negCount > 0 && negCount >= (watchCount + likeCount) {
                continue
            }

            let qualifies = watchCount >= minWatches
                || (watchCount >= 2 && feedCount >= 2)
                || (likeCount >= 1 && watchCount >= 1)
            guard qualifies else { continue }

            let score = (watchCount * 3) + (likeCount * 4) + min(feedCount, 6) - (negCount * 3)
            guard score > 0 else { continue }

            scored.append((
                channel: channel,
                score: score,
                latestAt: latestWatchedAtByChannel[channelId] ?? 0
            ))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.latestAt != rhs.latestAt { return lhs.latestAt > rhs.latestAt }
            return lhs.channel.channelId < rhs.channel.channelId
        }

        return Array(scored.prefix(maxChannels).map(\.channel))
    }

    /// Convenience loader that queries `store` and returns top implicit favorite unsubscribed channels.
    public func findImplicitFavoriteChannels(
        in store: any DatabaseStore,
        now: Int
    ) async throws -> [Channel] {
        let channels = try await store.fetchAllChannels()
        let watchHistory = try await store.fetchAllWatchHistory()
        let feedSignals = try await store.fetchAllFeedSignals(since: now - ConfigConstants.feedSignalRetentionSec)
        let interactions = try await store.fetchVideoInteractions(since: now - 180 * 86_400)

        var videoIdsToLoad: Set<String> = []
        for entry in watchHistory {
            videoIdsToLoad.insert(entry.videoId)
        }
        for signal in feedSignals {
            videoIdsToLoad.insert(signal.videoId)
        }
        guard !videoIdsToLoad.isEmpty else { return [] }

        let videos = try await store.fetchVideos(ids: Array(videoIdsToLoad))
        let videosById = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })

        return selectImplicitFavoriteChannels(
            channels: channels,
            videosById: videosById,
            watchHistory: watchHistory,
            feedSignals: feedSignals,
            interactions: interactions
        )
    }
}
