import Foundation
import TubeGuideDomain

/// Summary of a completed multi-feed sync pass across Home, Topic Chips, Subscriptions, Watch Later, and Liked Videos.
public struct FeedSyncSummary: Sendable, Equatable {
    public var homeFeedCount: Int
    public var topicChipCount: Int
    public var subscriptionsFeedCount: Int
    public var watchLaterCount: Int
    public var likedVideosCount: Int
    public var tagFeedCount: Int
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
        tagFeedCount: Int = 0,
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
        self.tagFeedCount = tagFeedCount
        self.newlyEnrichedCount = newlyEnrichedCount
        self.fallbackPersistedCount = fallbackPersistedCount
        self.topicChipNames = topicChipNames
        self.syncedAt = syncedAt
    }

    public var totalFeedVideos: Int {
        homeFeedCount + topicChipCount + subscriptionsFeedCount + watchLaterCount + tagFeedCount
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
    private var lastTagFeedCount: Int = 0
    private var lastRoutedCount: Int = 0
    private var tagRotationCursor: Int = 0
    private var tagVariantTick: Int = 0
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
    /// Pass `notifyObservers: true` only for periodic background ticks so explicit foreground callers never double-fire post-sync handlers.
    @discardableResult
    public func syncFeedsNow(force: Bool = false, notifyObservers: Bool = false) async throws -> FeedSyncSummary {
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
            // Synchronously assign BOTH token and task before any `await` so concurrent callers
            // can never race across actor suspension and spawn overlapping offscreen WKWebViews!
            let newToken = UUID()
            inFlightSyncToken = newToken
            let newTask = Task<FeedSyncSummary, Error> {
                do {
                    let tagPlan = await self.buildTagAndTopicChipPlan(maxTagQueries: force ? 10 : 6, onlyThemeId: nil)
                    let request = YouTubeWebFeedRequest(
                        includeHomeFeed: wantsHome,
                        includeSubscriptionsFeed: wantsHome,
                        includeWatchLater: wantsWatchLater,
                        includeLikedVideos: wantsHome || wantsWatchLater,
                        maxHomeTopicChips: 6,
                        preferredTopicKeywords: tagPlan.preferredKeywords,
                        tagQueries: settings.preferSubscribedRatio < 1.0 ? tagPlan.queries : [],
                        preferredLanguageCode: settings.preferredVideoLanguage.isoCode
                    )
                    let summary = try await self.performFeedSync(request: request, notifyObservers: notifyObservers)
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
                            _ = try await service.syncFeedsNow(force: false, notifyObservers: true)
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
        if let task = inFlightSyncTask {
            inFlightSyncTask = nil
            inFlightSyncToken = nil
            task.cancel()
        }
        let waiters = Array(syncWaiters.values)
        syncWaiters.removeAll()
        for continuation in waiters {
            continuation.resume(throwing: CancellationError())
        }
    }

    /// Fetches zero-quota YouTube web search / hashtag videos specifically for a single channel's `topicTags`.
    /// Waits for any in-flight full feed sync to finish so two offscreen WKWebViews never run concurrently.
    @discardableResult
    public func syncChannelTagsNow(forThemeId themeId: String, notifyObservers: Bool = false) async throws -> FeedSyncSummary {
        try Task.checkCancellation()
        if let activeTask = inFlightSyncTask {
            _ = try? await activeTask.value
            try Task.checkCancellation()
        }
        let tagPlan = await buildTagAndTopicChipPlan(maxTagQueries: 8, onlyThemeId: themeId)
        guard !tagPlan.queries.isEmpty else {
            return FeedSyncSummary(syncedAt: clock.nowUnix)
        }
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        let request = YouTubeWebFeedRequest(
            includeHomeFeed: false,
            includeSubscriptionsFeed: false,
            includeWatchLater: false,
            includeLikedVideos: false,
            maxHomeContinuationPages: 0,
            maxHomeTopicChips: 0,
            maxSubscriptionPages: 0,
            maxWatchLaterPages: 0,
            preferredTopicKeywords: tagPlan.preferredKeywords,
            tagQueries: tagPlan.queries,
            preferredLanguageCode: settings.preferredVideoLanguage.isoCode
        )
        return try await performFeedSync(request: request, notifyObservers: notifyObservers)
    }

    public func status() -> FeedSyncStatus {
        let running = periodicTask != nil && !(periodicTask?.isCancelled ?? true)
        return FeedSyncStatus(
            isRunning: running,
            lastSyncAt: lastSyncAt,
            homeFeedCount: lastHomeCount,
            subscriptionsFeedCount: lastSubsCount,
            watchLaterCount: lastWatchLaterCount,
            tagFeedCount: lastTagFeedCount,
            routedVideoCount: lastRoutedCount,
            lastError: lastError
        )
    }

    /// Raw Base64 YouTube InnerTube `/youtubei/v1/search` `params` protobufs (NOT URL-percent-encoded!):
    /// - `EgIYAw==`: type=VIDEO + duration=MEDIUM (4–20m)
    /// - `EgIYAg==`: type=VIDEO + duration=LONG (>20m)
    /// - `EgYIBBABGAM=`: upload_date=THIS_MONTH + type=VIDEO + duration=MEDIUM (4–20m)
    private static let mediumVideoSearchParams = "EgIYAw=="
    private static let longVideoSearchParams = "EgIYAg=="
    private static let recentMonthVideoSearchParams = "EgYIBBABGAM="

    private func buildTagAndTopicChipPlan(
        maxTagQueries: Int,
        onlyThemeId: String?
    ) async -> (preferredKeywords: [String], queries: [TagFeedQuery]) {
        let themes = (try? await store.fetchActiveThemes()) ?? []
        let topicThemes = themes.filter { theme in
            guard !SpecialThemeIDs.isExcludedFromSmartTopicRouting(theme.themeId) else { return false }
            if let onlyThemeId {
                return theme.themeId == onlyThemeId
            }
            return true
        }
        guard !topicThemes.isEmpty else { return ([], []) }

        var preferred: [String] = []
        var seenPreferred: Set<String> = []
        func addPref(_ raw: String) {
            let trimmed = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
            let lower = trimmed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.count >= 2 && seenPreferred.insert(lower).inserted {
                preferred.append(lower)
            }
        }

        // Order themes by fewest upcoming scheduled slots first so sparse channels get filled first.
        let now = clock.nowUnix
        let allSlots = (try? await store.fetchAllSlots(from: now, to: now + ConfigConstants.epgFutureHorizonSec)) ?? []
        var upcomingSecByTheme: [String: Int] = [:]
        for slot in allSlots where slot.endTime > now {
            upcomingSecByTheme[slot.themeId, default: 0] += max(0, slot.endTime - max(slot.startTime, now))
        }
        let orderedThemes = topicThemes.sorted { lhs, rhs in
            let lSec = upcomingSecByTheme[lhs.themeId] ?? 0
            let rSec = upcomingSecByTheme[rhs.themeId] ?? 0
            if lSec != rSec { return lSec < rSec }
            return lhs.sortOrder < rhs.sortOrder
        }

        var allQueries: [TagFeedQuery] = []
        let variantTick = tagVariantTick
        tagVariantTick &+= 1

        for theme in orderedThemes {
            addPref(theme.name)
            for tag in theme.topicTags {
                addPref(tag)
            }
            let effectiveTags = !theme.topicTags.isEmpty ? theme.topicTags : Array(theme.discoveryQueries.prefix(2))
            // Pick search filter variants that actually match the theme's duration bounds!
            var themeVariants: [String] = []
            if theme.minDurationSec < 1200 {
                themeVariants.append(Self.mediumVideoSearchParams)
                themeVariants.append(Self.recentMonthVideoSearchParams)
            }
            if theme.maxDurationSec >= 1200 {
                themeVariants.append(Self.longVideoSearchParams)
            }
            if themeVariants.isEmpty {
                themeVariants = [Self.mediumVideoSearchParams]
            }
            for (tagIdx, tag) in effectiveTags.enumerated() {
                let sp = themeVariants[(variantTick + tagIdx) % themeVariants.count]
                allQueries.append(TagFeedQuery(themeId: theme.themeId, tag: tag, searchParams: sp))
            }
        }

        guard !allQueries.isEmpty, maxTagQueries > 0 else {
            return (preferred, [])
        }

        if allQueries.count <= maxTagQueries {
            return (preferred, allQueries)
        }

        // Rotate deterministically across sync cycles (including single-theme tag refreshes with >8 tags).
        let start = tagRotationCursor % allQueries.count
        var rotated: [TagFeedQuery] = []
        rotated.reserveCapacity(maxTagQueries)
        for offset in 0..<maxTagQueries {
            rotated.append(allQueries[(start + offset) % allQueries.count])
        }
        tagRotationCursor = (start + maxTagQueries) % allQueries.count
        return (preferred, rotated)
    }

    // MARK: - Core Ingestion Pipeline

    private func performFeedSync(request: YouTubeWebFeedRequest, notifyObservers: Bool = false) async throws -> FeedSyncSummary {
        do {
            try Task.checkCancellation()
            let now = clock.nowUnix

            var homeVideos: [ParsedFeedVideo] = []
            var chipVideos: [ParsedFeedVideo] = []
            var chipNames: [String] = []
            var subVideos: [ParsedFeedVideo] = []
            var watchLaterVideos: [ParsedFeedVideo] = []
            var likedVideos: [ParsedFeedVideo] = []
            var tagVideos: [(themeId: String, tag: String, item: ParsedFeedVideo)] = []
            var didFetchWatchLater = false

            // Parse raw JSON strings inside a scoped autoreleasepool so the large multi-feed payload
            // is freed immediately before network enrichment and SQLite persistence.
            do {
                let payload = try await feedLoader.loadFeeds(request: request)
                try Task.checkCancellation()
                didFetchWatchLater = payload.didFetchWatchLater

                autoreleasepool {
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

                    var seenChip: Set<String> = []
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

                    var seenTagPairs: Set<String> = []
                    for tagPayload in payload.tagFeedPages {
                        guard let parsed = try? parser.parseFeedPage(
                            from: tagPayload.json,
                            topicLabel: tagPayload.tag,
                            syncedAt: now,
                            startingRank: tagVideos.count
                        ) else { continue }
                        for item in parsed.videos where !item.isShort && !item.isLiveOrUpcoming {
                            let pairKey = "\(tagPayload.themeId):\(item.videoId)"
                            if seenTagPairs.insert(pairKey).inserted {
                                tagVideos.append((themeId: tagPayload.themeId, tag: tagPayload.tag, item: item))
                            }
                        }
                    }
                }
            }

            // Load active themes & channels early so tag-search spam/out-of-duration/blocked items are filtered
            // BEFORE wasting API enrichment quota or persisting rejected videos into SQLite.
            let initialChannelsById: [String: Channel] = Dictionary(
                uniqueKeysWithValues: (((try? await store.fetchAllChannels()) ?? []))
                    .map { ($0.channelId, $0) }
            )
            let themesById: [String: Theme] = Dictionary(
                uniqueKeysWithValues: (((try? await store.fetchActiveThemes()) ?? []))
                    .map { ($0.themeId, $0) }
            )
            let preFilteredTagVideos = tagVideos.filter { entry in
                guard let theme = themesById[entry.themeId] else { return false }
                if let chId = entry.item.channelId, initialChannelsById[chId]?.isBlocked == true {
                    return false
                }
                if let dur = entry.item.durationSec, dur > 0 {
                    if dur < theme.minDurationSec || dur > theme.maxDurationSec {
                        return false
                    }
                }
                let isSub = entry.item.channelId.flatMap { initialChannelsById[$0]?.isSubscribed } ?? false
                if !isSub, let parsedViews = entry.item.viewCount {
                    let ageSec = entry.item.estimatedPublishedAt.map { max(0, now - $0) } ?? (7 * 86_400)
                    let minViews = ageSec <= (48 * 3600)
                        ? ConfigConstants.minTagVideoViewsRecent48h
                        : ConfigConstants.minTagVideoViewsOlder48h
                    if parsedViews < minViews {
                        return false
                    }
                }
                return true
            }

            // Collect ordered unique candidate IDs for API batch enrichment (Watch Later + Home + Subs + Chips + pre-filtered Tags).
            var allParsedByVideoId: [String: ParsedFeedVideo] = [:]
            var enrichOrderIds: [String] = []
            var seenEnrichIds: Set<String> = []
            let nonTagFeedIds: Set<String> = Set(
                watchLaterVideos.map(\.videoId)
                    + homeVideos.map(\.videoId)
                    + subVideos.map(\.videoId)
                    + chipVideos.map(\.videoId)
            )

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
            collectForEnrichment(preFilteredTagVideos.map(\.item))

            // 1. Filter out already-cached SQLite videos BEFORE applying the 350 enrichment cap so
            //    tag-fetched videos are never starved behind hundreds of already-cached Watch Later/Home items.
            let preExistingVideos = enrichOrderIds.isEmpty
                ? []
                : ((try? await store.fetchVideos(ids: enrichOrderIds)) ?? [])
            let cachedPlayableIds = Set(
                preExistingVideos
                    .filter { $0.rawDurationSec > 0 && !$0.isUnavailable && !$0.channelId.hasPrefix("feed-ch-") }
                    .map(\.videoId)
            )
            let uncachedOrderIds = enrichOrderIds.filter { !cachedPlayableIds.contains($0) }

            var newlyEnrichedCount = 0
            if !uncachedOrderIds.isEmpty, let enrichFn = enrichUncachedVideos {
                let capIds = Array(uncachedOrderIds.prefix(350))
                if let fetched = try? await enrichFn(capIds) {
                    newlyEnrichedCount = fetched.count
                }
            }

            // 2. Zero-OAuth / quota-exhausted fallback: for any feed videos still absent from SQLite
            //    that have parsed title & positive duration, persist clean Video + Channel rows directly.
            //    Never stamp unknown publish dates with `now` (use `0` so old Watch Later items never display fake "NEW • Just now").
            let existingVideos = enrichOrderIds.isEmpty
                ? []
                : ((try? await store.fetchVideos(ids: enrichOrderIds)) ?? [])
            var persistedVideoIds = Set(existingVideos.map(\.videoId))

            // Upgrade pre-existing cached videos if YouTube web feed explicitly labels them "Streamed X ago".
            var livestreamFlagUpgrades: [Video] = []
            for existing in existingVideos where !existing.isRecordedLivestream {
                if let parsed = allParsedByVideoId[existing.videoId], parsed.isRecordedLivestream {
                    var upgraded = existing
                    upgraded.isRecordedLivestream = true
                    livestreamFlagUpgrades.append(upgraded)
                }
            }
            if !livestreamFlagUpgrades.isEmpty {
                try? await store.upsertVideos(livestreamFlagUpgrades)
            }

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
                // For tag-only videos without API enrichment, require a known positive parsed view count
                // meeting the quality floor so unparsed 0-view spam is never persisted into `videos`.
                if !nonTagFeedIds.contains(vid) {
                    let parsedViews = parsed.viewCount ?? 0
                    let ageSec = parsed.estimatedPublishedAt.map { max(0, now - $0) } ?? (7 * 86_400)
                    let minViews = ageSec <= (48 * 3600)
                        ? ConfigConstants.minTagVideoViewsRecent48h
                        : ConfigConstants.minTagVideoViewsOlder48h
                    if parsedViews < minViews {
                        continue
                    }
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
                let publishedAt = parsed.estimatedPublishedAt ?? 0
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
                        isRecordedLivestream: parsed.isRecordedLivestream,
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
            //    Defer language/synthetic filtering to SmartThemeRouter / CandidateFilter so toggling
            //    settings immediately recovers tag signals without waiting for another scrape.
            var storedVideosById = Dictionary(uniqueKeysWithValues: existingVideos.map { ($0.videoId, $0) })
            for v in fallbackVideos where storedVideosById[v.videoId] == nil {
                storedVideosById[v.videoId] = v
            }
            let allChannelsById: [String: Channel] = Dictionary(
                uniqueKeysWithValues: (((try? await store.fetchAllChannels()) ?? []))
                    .map { ($0.channelId, $0) }
            )

            var acceptedTagCount = 0
            var tagAssignmentsToUpsert: [SmartThemeAssignment] = []
            var seenTagSignalVideoIds: Set<String> = []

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
            for entry in preFilteredTagVideos where persistedVideoIds.contains(entry.item.videoId) {
                guard let video = storedVideosById[entry.item.videoId],
                      let theme = themesById[entry.themeId],
                      !video.isUnavailable, !video.isLiveOrUpcoming, !video.isDismissed else {
                    continue
                }
                if let channel = allChannelsById[video.channelId], channel.isBlocked {
                    continue
                }
                if video.rawDurationSec < theme.minDurationSec || video.rawDurationSec > theme.maxDurationSec {
                    continue
                }
                if !theme.allowShorts && video.isShort {
                    continue
                }
                let isSubscribed = allChannelsById[video.channelId]?.isSubscribed ?? false
                if !isSubscribed {
                    let ageSec = video.publishedAt > 0 ? max(0, now - video.publishedAt) : (7 * 86_400)
                    let minViews = ageSec <= (48 * 3600)
                        ? ConfigConstants.minTagVideoViewsRecent48h
                        : ConfigConstants.minTagVideoViewsOlder48h
                    if video.viewCount < minViews {
                        continue
                    }
                }
                acceptedTagCount += 1
                if seenTagSignalVideoIds.insert(entry.item.videoId).inserted {
                    signalsToUpsert.append(
                        FeedSignal(
                            videoId: entry.item.videoId,
                            source: .channelTag,
                            rank: entry.item.rank,
                            topicLabel: entry.tag,
                            seenAt: now
                        )
                    )
                }
                tagAssignmentsToUpsert.append(
                    SmartThemeAssignment(
                        videoId: entry.item.videoId,
                        themeId: entry.themeId,
                        confidence: 0.72,
                        reason: "Matched channel tag \"\(entry.tag)\"",
                        assignedAt: now,
                        source: .localHeuristic
                    )
                )
            }

            if !signalsToUpsert.isEmpty {
                try await store.upsertFeedSignals(signalsToUpsert)
            }
            if !tagAssignmentsToUpsert.isEmpty {
                // Never downgrade existing `.geminiDecisions` or `.hybrid` rows!
                try await store.insertSmartThemeAssignmentsIfAbsent(tagAssignmentsToUpsert)
            }

            if didFetchWatchLater {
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
                tagFeedCount: acceptedTagCount,
                newlyEnrichedCount: newlyEnrichedCount,
                fallbackPersistedCount: fallbackVideos.count,
                topicChipNames: chipNames,
                syncedAt: now
            )

            lastSyncAt = now
            if request.includeHomeFeed {
                lastHomeCount = homeVideos.count + chipVideos.count
            }
            if request.includeSubscriptionsFeed {
                lastSubsCount = subVideos.count
            }
            if request.includeWatchLater {
                lastWatchLaterCount = watchLaterVideos.count
            }
            if !request.tagQueries.isEmpty {
                lastTagFeedCount = acceptedTagCount
            }
            lastError = nil

            if notifyObservers, let onFeedSynced {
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
