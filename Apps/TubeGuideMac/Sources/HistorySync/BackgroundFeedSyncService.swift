import Foundation
import TubeGuideDomain

/// Summary of a completed multi-feed sync pass across Home, Topic Chips, Subscriptions, Watch Later, and Liked Videos.
public struct FeedSyncSummary: Sendable, Equatable {
    public var homeFeedCount: Int
    public var topicChipCount: Int
    public var subscriptionsFeedCount: Int
    public var watchLaterCount: Int
    public var likedVideosCount: Int
    public var newlyEnrichedCount: Int
    public var fallbackPersistedCount: Int
    public var topicChipNames: [String]
    public var syncedAt: Int

    public init(
        homeFeedCount: Int = 0,
        topicChipCount: Int = 0,
        subscriptionsFeedCount: Int = 0,
        watchLaterCount: Int = 0,
        likedVideosCount: Int = 0,
        newlyEnrichedCount: Int = 0,
        fallbackPersistedCount: Int = 0,
        topicChipNames: [String] = [],
        syncedAt: Int = 0
    ) {
        self.homeFeedCount = homeFeedCount
        self.topicChipCount = topicChipCount
        self.subscriptionsFeedCount = subscriptionsFeedCount
        self.watchLaterCount = watchLaterCount
        self.likedVideosCount = likedVideosCount
        self.newlyEnrichedCount = newlyEnrichedCount
        self.fallbackPersistedCount = fallbackPersistedCount
        self.topicChipNames = topicChipNames
        self.syncedAt = syncedAt
    }

    public var totalFeedVideos: Int {
        homeFeedCount + topicChipCount + subscriptionsFeedCount + watchLaterCount
    }
}

/// Periodically and on-demand syncs the user's personalized YouTube Home (`FEwhat_to_watch`),
/// Subscriptions (`FEsubscriptions`), Watch Later (`VLWL`), and Liked (`VLLL`) feeds via an
/// authenticated `YouTubeWebFeedLoading` session at 0 search API quota, enriching uncached videos
/// and persisting `feed_signals` & `video_interactions` into SQLite.
public actor BackgroundFeedSyncService {
    private let store: any DatabaseStore
    private let feedLoader: any YouTubeWebFeedLoading
    private let clock: any ClockProviding
    private let parser: YouTubeFeedInitialDataParser
    public let pollIntervalSec: Int
    private let sleepInterval: @Sendable (Int) async throws -> Void
    private var enrichUncachedVideos: (@Sendable ([String]) async throws -> [Video])?
    private var onFeedSynced: (@Sendable (FeedSyncSummary) async -> Void)?

    private var periodicTask: Task<Void, Never>?
    private var periodicTaskToken: UUID?
    private var inFlightSyncTask: Task<FeedSyncSummary, Error>?
    private var inFlightSyncToken: UUID?
    private var syncWaiters: [UUID: CheckedContinuation<FeedSyncSummary, any Error>] = [:]

    private var lastSyncAt: Int?
    private var lastHomeCount: Int = 0
    private var lastSubsCount: Int = 0
    private var lastWatchLaterCount: Int = 0
    private var lastRoutedCount: Int = 0
    private var lastError: String?

    public init(
        store: any DatabaseStore,
        feedLoader: any YouTubeWebFeedLoading,
        clock: any ClockProviding = SystemClock(),
        pollIntervalSec: Int = ConfigConstants.feedSyncIntervalSec,
        enrichUncachedVideos: (@Sendable ([String]) async throws -> [Video])? = nil,
        onFeedSynced: (@Sendable (FeedSyncSummary) async -> Void)? = nil
    ) {
        self.store = store
        self.feedLoader = feedLoader
        self.clock = clock
        self.parser = YouTubeFeedInitialDataParser()
        self.pollIntervalSec = max(60, pollIntervalSec)
        self.sleepInterval = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
        self.enrichUncachedVideos = enrichUncachedVideos
        self.onFeedSynced = onFeedSynced
    }

    internal init(
        store: any DatabaseStore,
        feedLoader: any YouTubeWebFeedLoading,
        clock: any ClockProviding = SystemClock(),
        pollIntervalSec: Int = ConfigConstants.feedSyncIntervalSec,
        parser: YouTubeFeedInitialDataParser = YouTubeFeedInitialDataParser(),
        enrichUncachedVideos: (@Sendable ([String]) async throws -> [Video])? = nil,
        sleepInterval: @escaping @Sendable (Int) async throws -> Void
    ) {
        self.store = store
        self.feedLoader = feedLoader
        self.clock = clock
        self.parser = parser
        self.pollIntervalSec = max(1, pollIntervalSec)
        self.enrichUncachedVideos = enrichUncachedVideos
        self.sleepInterval = sleepInterval
    }

    deinit {
        periodicTask?.cancel()
        inFlightSyncTask?.cancel()
    }

    public func setOnFeedSynced(_ handler: (@Sendable (FeedSyncSummary) async -> Void)?) {
        self.onFeedSynced = handler
    }

    public func setEnrichUncachedVideos(_ handler: (@Sendable ([String]) async throws -> [Video])?) {
        self.enrichUncachedVideos = handler
    }

    public func updateRoutedVideoCount(_ count: Int) {
        self.lastRoutedCount = max(0, count)
    }

    /// Runs a single coalesced multi-feed sync respecting `CurationSettings` toggles (unless `force` is `true`).
    @discardableResult
    public func syncFeedsNow(force: Bool = false) async throws -> FeedSyncSummary {
        try Task.checkCancellation()

        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        let wantsHome = force || settings.syncYouTubeHomeFeed
        let wantsWatchLater = settings.syncWatchLaterFeed
        guard wantsHome || wantsWatchLater else {
            return FeedSyncSummary(syncedAt: clock.nowUnix)
        }

        let token: UUID
        if let existingToken = inFlightSyncToken, inFlightSyncTask != nil {
            token = existingToken
        } else {
            let newToken = UUID()
            inFlightSyncToken = newToken
            let request = YouTubeWebFeedRequest(
                includeHomeFeed: wantsHome,
                includeSubscriptionsFeed: wantsHome,
                includeWatchLater: wantsWatchLater,
                includeLikedVideos: wantsHome || wantsWatchLater
            )
            let newTask = Task<FeedSyncSummary, Error> {
                do {
                    let summary = try await self.performFeedSync(request: request)
                    self.completeSyncWaiters(token: newToken, result: .success(summary))
                    return summary
                } catch {
                    self.completeSyncWaiters(token: newToken, result: .failure(error))
                    throw error
                }
            }
            inFlightSyncTask = newTask
            token = newToken
        }

        let waiterId = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FeedSyncSummary, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if inFlightSyncToken == token && syncWaiters.isEmpty {
                        let task = inFlightSyncTask
                        inFlightSyncTask = nil
                        inFlightSyncToken = nil
                        task?.cancel()
                    }
                    return
                }
                guard inFlightSyncToken == token, inFlightSyncTask != nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                syncWaiters[waiterId] = continuation
            }
        } onCancel: {
            Task {
                await self.cancelSyncWaiter(waiterId: waiterId, token: token)
            }
        }
    }

    public func startPeriodicSync() {
        guard periodicTask == nil else { return }

        let token = UUID()
        periodicTaskToken = token
        let interval = pollIntervalSec
        let sleepFn = sleepInterval

        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                let shouldContinue: Bool = await {
                    guard let service = self else { return false }
                    if await service.shouldRunPeriodicSync() {
                        do {
                            _ = try await service.syncFeedsNow(force: false)
                        } catch is CancellationError {
                            return false
                        } catch {
                            // lastError already captured inside performFeedSync
                        }
                    }
                    return true
                }()

                guard shouldContinue, !Task.isCancelled else { break }
                do {
                    try await sleepFn(interval)
                } catch {
                    break
                }
            }
            await self?.clearPeriodicTaskIfMatching(token)
        }
    }

    public func stopPeriodicSync() {
        periodicTaskToken = nil
        periodicTask?.cancel()
        periodicTask = nil
    }

    public func status() -> FeedSyncStatus {
        let running = periodicTask != nil && !(periodicTask?.isCancelled ?? true)
        return FeedSyncStatus(
            isRunning: running,
            lastSyncAt: lastSyncAt,
            homeFeedCount: lastHomeCount,
            subscriptionsFeedCount: lastSubsCount,
            watchLaterCount: lastWatchLaterCount,
            routedVideoCount: lastRoutedCount,
            lastError: lastError
        )
    }

    // MARK: - Core Ingestion Pipeline

    private func performFeedSync(request: YouTubeWebFeedRequest) async throws -> FeedSyncSummary {
        do {
            try Task.checkCancellation()
            let payload = try await feedLoader.loadFeeds(request: request)
            try Task.checkCancellation()

            let now = clock.nowUnix

            var homeVideos: [ParsedFeedVideo] = []
            var seenHome: Set<String> = []
            for rawPage in payload.homePages {
                guard let parsed = try? parser.parseFeedPage(
                    from: rawPage,
                    topicLabel: nil,
                    syncedAt: now,
                    startingRank: homeVideos.count
                ) else { continue }
                for item in parsed.videos where !item.isShort && !item.isLiveOrUpcoming {
                    if seenHome.insert(item.videoId).inserted {
                        homeVideos.append(item)
                    }
                }
            }

            var chipVideos: [ParsedFeedVideo] = []
            var seenChip: Set<String> = []
            var chipNames: [String] = []
            for chipPayload in payload.homeChipPages {
                guard let parsed = try? parser.parseFeedPage(
                    from: chipPayload.json,
                    topicLabel: chipPayload.chipTitle,
                    syncedAt: now,
                    startingRank: chipVideos.count
                ) else { continue }
                if !parsed.videos.isEmpty {
                    chipNames.append(chipPayload.chipTitle)
                }
                for item in parsed.videos where !item.isShort && !item.isLiveOrUpcoming {
                    if seenChip.insert(item.videoId).inserted {
                        chipVideos.append(item)
                    }
                }
            }

            var subVideos: [ParsedFeedVideo] = []
            var seenSub: Set<String> = []
            for rawPage in payload.subscriptionsPages {
                guard let parsed = try? parser.parseFeedPage(
                    from: rawPage,
                    topicLabel: nil,
                    syncedAt: now,
                    startingRank: subVideos.count
                ) else { continue }
                for item in parsed.videos where !item.isShort && !item.isLiveOrUpcoming {
                    if seenSub.insert(item.videoId).inserted {
                        subVideos.append(item)
                    }
                }
            }

            var watchLaterVideos: [ParsedFeedVideo] = []
            var seenWL: Set<String> = []
            for rawPage in payload.watchLaterPages {
                guard let parsed = try? parser.parseFeedPage(
                    from: rawPage,
                    topicLabel: "Watch Later",
                    syncedAt: now,
                    startingRank: watchLaterVideos.count
                ) else { continue }
                for item in parsed.videos where !item.isShort && !item.isLiveOrUpcoming {
                    if seenWL.insert(item.videoId).inserted {
                        watchLaterVideos.append(item)
                    }
                }
            }

            var likedVideos: [ParsedFeedVideo] = []
            var seenLiked: Set<String> = []
            for rawPage in payload.likedVideosPages {
                guard let parsed = try? parser.parseFeedPage(
                    from: rawPage,
                    topicLabel: nil,
                    syncedAt: now,
                    startingRank: likedVideos.count
                ) else { continue }
                for item in parsed.videos {
                    if seenLiked.insert(item.videoId).inserted {
                        likedVideos.append(item)
                    }
                }
            }

            // Collect ordered unique candidate IDs for API batch enrichment (Watch Later + Home + Subs + Chips).
            var allParsedByVideoId: [String: ParsedFeedVideo] = [:]
            var enrichOrderIds: [String] = []
            var seenEnrichIds: Set<String> = []

            func collectForEnrichment(_ list: [ParsedFeedVideo]) {
                for item in list {
                    if allParsedByVideoId[item.videoId] == nil {
                        allParsedByVideoId[item.videoId] = item
                    }
                    if seenEnrichIds.insert(item.videoId).inserted {
                        enrichOrderIds.append(item.videoId)
                    }
                }
            }

            collectForEnrichment(watchLaterVideos)
            collectForEnrichment(homeVideos)
            collectForEnrichment(subVideos)
            collectForEnrichment(chipVideos)

            // 1. Batch-enrich uncached video IDs via YouTube Data API v3 (`videos.list`, 1 unit/50 videos)
            //    when OAuth is connected.
            var newlyEnrichedCount = 0
            if !enrichOrderIds.isEmpty, let enrichFn = enrichUncachedVideos {
                let capIds = Array(enrichOrderIds.prefix(350))
                if let fetched = try? await enrichFn(capIds) {
                    newlyEnrichedCount = fetched.count
                }
            }

            // 2. Zero-OAuth / quota-exhausted fallback: for any feed videos still absent from SQLite
            //    that have parsed title & positive duration, persist clean Video + Channel rows directly
            //    from the InnerTube feed card so the user's feed still works without burning quota.
            let existingVideos = enrichOrderIds.isEmpty
                ? []
                : ((try? await store.fetchVideos(ids: enrichOrderIds)) ?? [])
            var persistedVideoIds = Set(existingVideos.map(\.videoId))

            var fallbackChannels: [Channel] = []
            var queuedChannelIds: Set<String> = []
            var fallbackVideos: [Video] = []

            for vid in enrichOrderIds where !persistedVideoIds.contains(vid) {
                guard let parsed = allParsedByVideoId[vid],
                      !parsed.title.isEmpty,
                      let duration = parsed.durationSec,
                      duration > 0
                else {
                    continue
                }
                let channelTitle = (parsed.channelTitle?.isEmpty == false) ? parsed.channelTitle! : "YouTube Creator"
                let channelId: String
                if let rawChId = parsed.channelId, !rawChId.isEmpty {
                    channelId = rawChId
                } else {
                    channelId = "feed-ch-\(Self.slugify(channelTitle))"
                }
                if queuedChannelIds.insert(channelId).inserted {
                    fallbackChannels.append(
                        Channel(
                            channelId: channelId,
                            title: channelTitle,
                            handle: parsed.channelHandle,
                            isSubscribed: false
                        )
                    )
                }
                let publishedAt = parsed.estimatedPublishedAt ?? now
                fallbackVideos.append(
                    Video(
                        videoId: vid,
                        channelId: channelId,
                        title: parsed.title,
                        publishedAt: publishedAt,
                        rawDurationSec: duration,
                        effectiveDurationSec: duration,
                        viewCount: parsed.viewCount ?? 0,
                        likeCount: 0,
                        thumbnailURL: parsed.thumbnailURL,
                        isShort: parsed.isShort,
                        isLiveOrUpcoming: parsed.isLiveOrUpcoming,
                        fetchedAt: now
                    )
                )
                persistedVideoIds.insert(vid)
            }

            if !fallbackChannels.isEmpty {
                try await store.insertChannelsIfAbsent(fallbackChannels)
            }
            if !fallbackVideos.isEmpty {
                try await store.insertVideosIfAbsent(fallbackVideos)
            }

            // 3. Persist FeedSignals for every video that actually exists in `videos` (FK-safe).
            var signalsToUpsert: [FeedSignal] = []
            for item in homeVideos where persistedVideoIds.contains(item.videoId) {
                signalsToUpsert.append(
                    FeedSignal(
                        videoId: item.videoId,
                        source: .homeFeed,
                        rank: item.rank,
                        topicLabel: nil,
                        seenAt: now
                    )
                )
            }
            for item in chipVideos where persistedVideoIds.contains(item.videoId) {
                signalsToUpsert.append(
                    FeedSignal(
                        videoId: item.videoId,
                        source: .homeTopicChip,
                        rank: item.rank,
                        topicLabel: item.topicLabel,
                        seenAt: now
                    )
                )
            }
            for item in subVideos where persistedVideoIds.contains(item.videoId) {
                signalsToUpsert.append(
                    FeedSignal(
                        videoId: item.videoId,
                        source: .subscriptionsFeed,
                        rank: item.rank,
                        topicLabel: nil,
                        seenAt: now
                    )
                )
            }

            if !signalsToUpsert.isEmpty {
                try await store.upsertFeedSignals(signalsToUpsert)
            }

            if payload.didFetchWatchLater {
                let wlSignals = watchLaterVideos.compactMap { item -> FeedSignal? in
                    guard persistedVideoIds.contains(item.videoId) else { return nil }
                    return FeedSignal(
                        videoId: item.videoId,
                        source: .watchLater,
                        rank: item.rank,
                        topicLabel: "Watch Later",
                        seenAt: now
                    )
                }
                try await store.replaceWatchLaterSignals(wlSignals)
            }

            // 4. Record Liked Videos (`VLLL`) as positive creator taste interactions (no FK on video_interactions).
            var likeInteractions: [VideoInteractionSignal] = []
            for item in likedVideos {
                if let chId = item.channelId, !chId.isEmpty {
                    likeInteractions.append(
                        VideoInteractionSignal(
                            videoId: item.videoId,
                            channelId: chId,
                            kind: .like,
                            recordedAt: now
                        )
                    )
                }
            }
            if !likeInteractions.isEmpty {
                try await store.recordVideoInteractions(likeInteractions)
            }

            // 5. Prune stale ephemeral Home/Subscriptions/UpNext feed signals (> 14 days old).
            try await store.pruneFeedSignals(olderThan: now - ConfigConstants.feedSignalRetentionSec)

            let summary = FeedSyncSummary(
                homeFeedCount: homeVideos.count,
                topicChipCount: chipVideos.count,
                subscriptionsFeedCount: subVideos.count,
                watchLaterCount: watchLaterVideos.count,
                likedVideosCount: likedVideos.count,
                newlyEnrichedCount: newlyEnrichedCount,
                fallbackPersistedCount: fallbackVideos.count,
                topicChipNames: chipNames,
                syncedAt: now
            )

            lastSyncAt = now
            lastHomeCount = homeVideos.count + chipVideos.count
            lastSubsCount = subVideos.count
            lastWatchLaterCount = watchLaterVideos.count
            lastError = nil

            if let onFeedSynced {
                await onFeedSynced(summary)
            }
            return summary
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    private func shouldRunPeriodicSync() async -> Bool {
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        return settings.syncYouTubeHomeFeed || settings.syncWatchLaterFeed
    }

    private func clearPeriodicTaskIfMatching(_ token: UUID) {
        if periodicTaskToken == token {
            periodicTaskToken = nil
            periodicTask = nil
        }
    }

    private func completeSyncWaiters(token: UUID, result: Result<FeedSyncSummary, any Error>) {
        guard inFlightSyncToken == token else { return }
        inFlightSyncTask = nil
        inFlightSyncToken = nil
        let waiters = Array(syncWaiters.values)
        syncWaiters.removeAll()
        for continuation in waiters {
            continuation.resume(with: result)
        }
    }

    private func cancelSyncWaiter(waiterId: UUID, token: UUID) {
        guard inFlightSyncToken == token else { return }
        if let continuation = syncWaiters.removeValue(forKey: waiterId) {
            continuation.resume(throwing: CancellationError())
        }
        if syncWaiters.isEmpty {
            let task = inFlightSyncTask
            inFlightSyncTask = nil
            inFlightSyncToken = nil
            task?.cancel()
        }
    }

    private static func slugify(_ text: String) -> String {
        let lower = text.lowercased()
        let allowed = lower.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsed = String(allowed).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "unknown" : String(collapsed.prefix(48))
    }
}
