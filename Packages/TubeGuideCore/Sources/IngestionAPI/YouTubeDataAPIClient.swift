import Foundation
import TubeGuideAuth
import TubeGuideDomain

/// Optional auth-provider capability allowing `YouTubeDataAPIClient` to force an OAuth token
/// refresh after receiving HTTP 401 Unauthorized.
public protocol ForceRefreshableAuthProviding: AuthProviding {
    func forceRefreshAccessToken() async throws -> String
}

/// Authenticated YouTube Data API v3 client with SQLite-backed daily quota ledger enforcement,
/// paginated subscription reconciliation, 50-ID batched video enrichment, and 48-hour cached
/// topic discovery.
public actor YouTubeDataAPIClient: YouTubeDataAPIClienting {
    public static let defaultBaseURL = URL(string: "https://www.googleapis.com/youtube/v3")!
    /// YouTube Data API v3 daily quotas reset at midnight Pacific Time (`America/Los_Angeles`).
    public static let quotaTimeZoneIdentifier = "America/Los_Angeles"
    /// Placeholder channel ID used to satisfy the `videos.channel_id` foreign key when persisting
    /// `isUnavailable = true` tombstones for deleted/private video IDs omitted by `videos.list`.
    public static let unavailablePlaceholderChannelId = "UC_TUBEGUIDE_UNAVAILABLE"

    public static let requestTimeoutInterval: TimeInterval = 20
    public static let resourceTimeoutInterval: TimeInterval = 30
    public static let defaultRemoteQuotaCooldownSec: Int = 15 * 60
    public static let defaultRateLimitCooldownSec: Int = 60
    public static let maxRateLimitCooldownSec: Int = 300

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = requestTimeoutInterval
        config.timeoutIntervalForResource = resourceTimeoutInterval
        return URLSession(configuration: config)
    }()

    private static let subscriptionsPageSize = 50
    private static let maxSubscriptionPages = 200
    private static let playlistItemsPageSize = 50
    private static let videosBatchSize = 50
    private static let searchMaxResults = 50

    private static let subscriptionsQuotaCost = 1
    private static let playlistItemsQuotaCost = 1
    private static let videosQuotaCost = 1
    private static let searchQuotaCost = 100

    private static let uploadsCursorSettingKey = "yt_uploads_cursor_v1"
    private static let discoveryCursorSettingKey = "yt_discovery_cursor_v1"
    private static let discoveryOrders = ["relevance", "date", "viewCount"]
    private static let maxDiscoveryPagesPerOrder = 3

    private struct UploadsCursor: Codable, Sendable {
        var nextPageToken: String?
        var lastFetchedAt: Int
        var exhausted: Bool
    }

    private struct DiscoveryCursor: Codable, Sendable {
        var nextPageToken: String?
        var orderIndex: Int
        var pageCount: Int
    }

    private enum RemoteQuotaErrorKind: Sendable {
        case none
        case dailyQuotaExceeded
        case rateLimitExceeded
    }

    private let auth: any AuthProviding
    private let store: any DatabaseStore
    private let session: URLSession
    private let clock: any ClockProviding
    private let baseURL: URL

    private let quotaCalendar: Calendar
    private let fractionalISO8601Formatter: ISO8601DateFormatter
    private let standardISO8601Formatter: ISO8601DateFormatter

    // Actor-serialized FIFO gate for atomic quota check/reserve & SQLite commit/release.
    private var isQuotaGateActive: Bool = false
    private var quotaGateWaiters: [CheckedContinuation<Void, Never>] = []
    private var reservedTotalUnitsByDate: [String: Int] = [:]
    private var reservedSearchUnitsByDate: [String: Int] = [:]

    // Remote quota & transient rate-limit circuit breakers.
    private var remoteQuotaExhaustedUntil: Int?
    private var remoteQuotaExhaustedDateKey: String?
    private var rateLimitedUntil: Int?

    // Single-flight coalescing for HTTP 401 forced token refresh.
    private var inFlightForcedRefresh: (id: UUID, rejectedToken: String, task: Task<String?, Error>)?

    public init(
        auth: any AuthProviding,
        store: any DatabaseStore,
        session: URLSession = YouTubeDataAPIClient.defaultURLSession,
        clock: any ClockProviding = SystemClock(),
        baseURL: URL = YouTubeDataAPIClient.defaultBaseURL
    ) {
        self.auth = auth
        self.store = store
        self.session = session
        self.clock = clock
        self.baseURL = baseURL

        self.quotaCalendar = Self.makeQuotaCalendar()

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.fractionalISO8601Formatter = fractional

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        self.standardISO8601Formatter = standard
    }

    // MARK: - Quota Status

    /// Formats a `YYYY-MM-DD` daily quota key in YouTube Data API v3's reset timezone (`America/Los_Angeles`).
    public static func quotaDateKey(for date: Date) -> String {
        let calendar = makeQuotaCalendar()
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func makeQuotaCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: quotaTimeZoneIdentifier)
            ?? TimeZone(secondsFromGMT: -8 * 3600)
            ?? .gmt
        return calendar
    }

    public func currentQuotaStatus() async throws -> DailyQuotaStatus {
        try await store.fetchQuotaStatus(dateKey: quotaDateKey())
    }

    // MARK: - Subscription Sync

    public func syncSubscriptions() async throws -> [Channel] {
        struct FetchedSubscription {
            let channelId: String
            let title: String
            let thumbnailURL: String?
        }

        var fetchedOrdered: [FetchedSubscription] = []
        var fetchedIndexById: [String: Int] = [:]
        var seenPageTokens: Set<String> = []
        var nextPageToken: String? = nil
        var pagesFetched = 0

        repeat {
            pagesFetched += 1
            var queryItems = [
                URLQueryItem(name: "part", value: "snippet"),
                URLQueryItem(name: "mine", value: "true"),
                URLQueryItem(name: "maxResults", value: String(Self.subscriptionsPageSize))
            ]
            if let pageToken = nextPageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }

            let data = try await performAuthorizedGET(
                pathComponent: "subscriptions",
                queryItems: queryItems,
                operation: "subscriptions.list",
                quotaCost: Self.subscriptionsQuotaCost,
                isSearch: false
            )

            let page = try decodeResponse(YouTubeSubscriptionListResponse.self, from: data, operation: "subscriptions.list")

            for item in page.items {
                guard let snippet = item.snippet,
                      let channelId = Self.nonEmptyTrimmed(snippet.resourceId?.channelId)
                else {
                    continue
                }
                let title = Self.nonEmptyTrimmed(snippet.title) ?? channelId
                let thumbnailURL = snippet.thumbnails?.preferredURL
                let entry = FetchedSubscription(
                    channelId: channelId,
                    title: title,
                    thumbnailURL: thumbnailURL
                )
                if let existingIndex = fetchedIndexById[channelId] {
                    fetchedOrdered[existingIndex] = entry
                } else {
                    fetchedIndexById[channelId] = fetchedOrdered.count
                    fetchedOrdered.append(entry)
                }
            }

            if pagesFetched < Self.maxSubscriptionPages,
               let token = Self.nonEmptyTrimmed(page.nextPageToken),
               seenPageTokens.insert(token).inserted
            {
                nextPageToken = token
            } else {
                nextPageToken = nil
            }
        } while nextPageToken != nil

        let existingChannels = try await store.fetchAllChannels()
        let existingById = Dictionary(uniqueKeysWithValues: existingChannels.map { ($0.channelId, $0) })

        var syncedSubscribedChannels: [Channel] = []
        syncedSubscribedChannels.reserveCapacity(fetchedOrdered.count)
        var syncedIds = Set<String>()
        syncedIds.reserveCapacity(fetchedOrdered.count)

        for entry in fetchedOrdered {
            syncedIds.insert(entry.channelId)
            if var existing = existingById[entry.channelId] {
                existing.title = entry.title
                existing.thumbnailURL = entry.thumbnailURL ?? existing.thumbnailURL
                existing.isSubscribed = true
                syncedSubscribedChannels.append(existing)
            } else {
                syncedSubscribedChannels.append(Channel(
                    channelId: entry.channelId,
                    title: entry.title,
                    handle: nil,
                    thumbnailURL: entry.thumbnailURL,
                    isSubscribed: true,
                    isBlocked: false,
                    medianViews: 0,
                    rssETag: nil,
                    rssLastModified: nil,
                    lastPolledAt: nil
                ))
            }
        }

        var channelsToPersist = syncedSubscribedChannels
        for existing in existingChannels where existing.isSubscribed && !syncedIds.contains(existing.channelId) {
            var unsubscribed = existing
            unsubscribed.isSubscribed = false
            channelsToPersist.append(unsubscribed)
        }

        try await store.upsertChannels(channelsToPersist)
        return syncedSubscribedChannels
    }

    // MARK: - Batch Video Enrichment

    public func enrichVideos(videoIds: [String]) async throws -> [Video] {
        try await enrichVideosInternal(videoIds: videoIds, defaultDiscoveryTheme: nil)
    }

    /// Cache-first video enrichment: returns any videos already stored in SQLite with valid metadata
    /// at **0 YouTube API quota cost**, and only calls `videos.list` (50 IDs/unit) for genuinely uncached IDs.
    public func enrichUncachedVideos(videoIds: [String]) async throws -> (cached: [Video], newlyFetched: [Video]) {
        let uniqueIds = Self.deduplicatedStrings(videoIds)
        guard !uniqueIds.isEmpty else {
            return ([], [])
        }

        let existing = try await store.fetchVideos(ids: uniqueIds)
        let existingById = Dictionary(uniqueKeysWithValues: existing.map { ($0.videoId, $0) })
        let nowUnix = clock.nowUnix

        var cached: [Video] = []
        var missingIds: [String] = []
        for id in uniqueIds {
            if let stored = existingById[id] {
                if stored.isUnavailable {
                    // Deleted/private/0s tombstone already recorded: skip API re-query (0 quota).
                    continue
                }
                let isFreshLiveOrUpcoming = stored.isLiveOrUpcoming
                    && (nowUnix - stored.fetchedAt) < Self.liveOrUpcomingRecheckTTLSec
                if stored.rawDurationSec > 0 || isFreshLiveOrUpcoming {
                    cached.append(stored)
                } else {
                    missingIds.append(id)
                }
            } else {
                missingIds.append(id)
            }
        }

        let newlyFetched: [Video]
        if missingIds.isEmpty {
            newlyFetched = []
        } else {
            newlyFetched = try await enrichVideosInternal(videoIds: missingIds, defaultDiscoveryTheme: nil)
        }

        return (cached, newlyFetched)
    }

    // MARK: - Deeper Back-Catalog Uploads (playlistItems.list)

    /// Converts a canonical YouTube channel ID (`UC...`) to its uploads playlist ID (`UU...`).
    public static func uploadsPlaylistId(forChannelId channelId: String) -> String? {
        let trimmed = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2, trimmed.hasPrefix("UC") else {
            return nil
        }
        return "UU" + trimmed.dropFirst(2)
    }

    /// Pulls deeper historical upload pages via `playlistItems.list` (1 unit per 50 video IDs)
    /// using persisted per-channel cursors so repeated regenerations steadily expand the local
    /// catalog without re-fetching page 1.
    public func fetchDeeperUploads(
        forChannels channels: [Channel],
        maxChannels: Int = 25
    ) async throws -> (channelsFetched: Int, newlyFetched: [Video]) {
        guard maxChannels > 0 else {
            return (0, [])
        }

        var seenChannelIds: Set<String> = []
        var eligible: [(channel: Channel, playlistId: String)] = []
        eligible.reserveCapacity(channels.count)
        for channel in channels where !channel.isBlocked {
            guard seenChannelIds.insert(channel.channelId).inserted,
                  let playlistId = Self.uploadsPlaylistId(forChannelId: channel.channelId) else {
                continue
            }
            eligible.append((channel: channel, playlistId: playlistId))
        }
        guard !eligible.isEmpty else {
            return (0, [])
        }

        var cursors = await loadUploadsCursors()
        let allExhausted = eligible.allSatisfy { cursors[$0.channel.channelId]?.exhausted == true }
        if allExhausted {
            for item in eligible {
                var reset = cursors[item.channel.channelId] ?? UploadsCursor(
                    nextPageToken: nil,
                    lastFetchedAt: 0,
                    exhausted: false
                )
                reset.nextPageToken = nil
                reset.exhausted = false
                cursors[item.channel.channelId] = reset
            }
        } else {
            eligible = eligible.filter { cursors[$0.channel.channelId]?.exhausted != true }
        }

        eligible.sort { lhs, rhs in
            let leftCursor = cursors[lhs.channel.channelId]
            let rightCursor = cursors[rhs.channel.channelId]
            let leftFetched = leftCursor?.lastFetchedAt ?? 0
            let rightFetched = rightCursor?.lastFetchedAt ?? 0
            if leftFetched != rightFetched {
                return leftFetched < rightFetched
            }
            return lhs.channel.channelId < rhs.channel.channelId
        }

        let batchLimit = min(maxChannels, eligible.count)
        let nowUnix = clock.nowUnix
        var collectedVideoIds: [String] = []
        var seenVideoIds: Set<String> = []
        var channelsFetched = 0
        var consecutiveErrors = 0
        var cursorsDirty = false

        for item in eligible.prefix(batchLimit) {
            try Task.checkCancellation()
            let existingCursor = cursors[item.channel.channelId]
            var queryItems = [
                URLQueryItem(name: "part", value: "contentDetails"),
                URLQueryItem(name: "playlistId", value: item.playlistId),
                URLQueryItem(name: "maxResults", value: String(Self.playlistItemsPageSize))
            ]
            if let token = existingCursor?.nextPageToken.flatMap(Self.nonEmptyTrimmed) {
                queryItems.append(URLQueryItem(name: "pageToken", value: token))
            }

            do {
                let data = try await performAuthorizedGET(
                    pathComponent: "playlistItems",
                    queryItems: queryItems,
                    operation: "playlistItems.list",
                    quotaCost: Self.playlistItemsQuotaCost,
                    isSearch: false
                )
                let response = try decodeResponse(
                    YouTubePlaylistItemListResponse.self,
                    from: data,
                    operation: "playlistItems.list"
                )
                consecutiveErrors = 0
                channelsFetched += 1

                for entry in response.items {
                    if let videoId = Self.nonEmptyTrimmed(entry.contentDetails?.videoId),
                       seenVideoIds.insert(videoId).inserted {
                        collectedVideoIds.append(videoId)
                    }
                }

                let nextToken = Self.nonEmptyTrimmed(response.nextPageToken)
                cursors[item.channel.channelId] = UploadsCursor(
                    nextPageToken: nextToken,
                    lastFetchedAt: nowUnix,
                    exhausted: nextToken == nil
                )
                cursorsDirty = true
            } catch is CancellationError {
                if cursorsDirty {
                    await saveUploadsCursors(cursors, updatedAt: nowUnix)
                }
                throw CancellationError()
            } catch DomainError.quotaExceeded {
                if cursorsDirty {
                    await saveUploadsCursors(cursors, updatedAt: nowUnix)
                }
                break
            } catch DomainError.authenticationRequired {
                if cursorsDirty {
                    await saveUploadsCursors(cursors, updatedAt: nowUnix)
                }
                throw DomainError.authenticationRequired
            } catch DomainError.authenticationFailed(let message) {
                if cursorsDirty {
                    await saveUploadsCursors(cursors, updatedAt: nowUnix)
                }
                throw DomainError.authenticationFailed(message)
            } catch DomainError.networkError(let message) where message.contains("HTTP 400") {
                // Invalid or expired pageToken: reset cursor so this channel doesn't loop forever.
                cursors[item.channel.channelId] = UploadsCursor(
                    nextPageToken: nil,
                    lastFetchedAt: nowUnix,
                    exhausted: false
                )
                cursorsDirty = true
                consecutiveErrors = 0
            } catch DomainError.networkError(let message) where message.contains("HTTP 404") {
                cursors[item.channel.channelId] = UploadsCursor(
                    nextPageToken: nil,
                    lastFetchedAt: nowUnix,
                    exhausted: true
                )
                cursorsDirty = true
                consecutiveErrors = 0
            } catch {
                consecutiveErrors += 1
                if consecutiveErrors >= 3 {
                    break
                }
            }
        }

        guard !collectedVideoIds.isEmpty else {
            if cursorsDirty {
                await saveUploadsCursors(cursors, updatedAt: nowUnix)
            }
            return (channelsFetched, [])
        }

        do {
            let enriched = try await enrichUncachedVideos(videoIds: collectedVideoIds)
            // Persist advanced cursors only AFTER collected IDs are enriched so quotaExhausted never drops pages.
            if cursorsDirty {
                await saveUploadsCursors(cursors, updatedAt: nowUnix)
            }
            return (channelsFetched, enriched.newlyFetched)
        } catch DomainError.quotaExceeded {
            return (channelsFetched, [])
        }
    }

    private func loadUploadsCursors() async -> [String: UploadsCursor] {
        guard let stored = try? await store.fetchSetting(key: Self.uploadsCursorSettingKey),
              let data = stored.valueJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: UploadsCursor].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveUploadsCursors(_ cursors: [String: UploadsCursor], updatedAt: Int) async {
        guard let data = try? JSONEncoder().encode(cursors),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        try? await store.saveSetting(
            key: Self.uploadsCursorSettingKey,
            valueJSON: json,
            updatedAt: updatedAt
        )
    }

    private func loadDiscoveryCursors() async -> [String: DiscoveryCursor] {
        guard let stored = try? await store.fetchSetting(key: Self.discoveryCursorSettingKey),
              let data = stored.valueJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: DiscoveryCursor].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveDiscoveryCursors(_ cursors: [String: DiscoveryCursor], updatedAt: Int) async {
        guard let data = try? JSONEncoder().encode(cursors),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        try? await store.saveSetting(
            key: Self.discoveryCursorSettingKey,
            valueJSON: json,
            updatedAt: updatedAt
        )
    }

    // MARK: - Topic Discovery (48h Cache + 3000-Unit Daily Search Ceiling)

    public func discoverVideos(forTheme theme: Theme, preferSubscribedRatio: Double) async throws -> [Video] {
        try await discoverVideos(
            forTheme: theme,
            preferSubscribedRatio: preferSubscribedRatio,
            forceRefresh: false,
            maxQueries: nil
        )
    }

    /// Discovers non-subscribed theme videos via `search.list`. When `forceRefresh` is `true`,
    /// bypasses the 48-hour cache and advances persisted `pageToken` / `order` cursors
    /// (`relevance` -> `date` -> `viewCount`) to pull genuinely fresh candidate IDs.
    public func discoverVideos(
        forTheme theme: Theme,
        preferSubscribedRatio: Double,
        forceRefresh: Bool,
        maxQueries: Int? = nil
    ) async throws -> [Video] {
        guard preferSubscribedRatio < 1.0 else {
            return []
        }

        let normalizedQueries = Self.deduplicatedQueries(theme.discoveryQueries)
        guard !normalizedQueries.isEmpty else {
            return []
        }

        var discoveryCursors = forceRefresh ? await loadDiscoveryCursors() : [:]
        var discoveryCursorsDirty = false
        let queriesToRun: [(trimmed: String, normalized: String)]
        if let maxQueries, maxQueries > 0, maxQueries < normalizedQueries.count {
            let rotationKey = "rotation::\(theme.themeId)"
            let startIdx = (discoveryCursors[rotationKey]?.orderIndex ?? 0) % normalizedQueries.count
            var rotated: [(trimmed: String, normalized: String)] = []
            rotated.reserveCapacity(maxQueries)
            for offset in 0..<maxQueries {
                rotated.append(normalizedQueries[(startIdx + offset) % normalizedQueries.count])
            }
            queriesToRun = rotated
            if forceRefresh {
                discoveryCursors[rotationKey] = DiscoveryCursor(
                    nextPageToken: nil,
                    orderIndex: (startIdx + maxQueries) % normalizedQueries.count,
                    pageCount: 0
                )
                discoveryCursorsDirty = true
            }
        } else {
            queriesToRun = normalizedQueries
        }

        // Fetch preferred language once before the query loop and include it in cache + cursor keys
        // so switching language never serves 48h stale wrong-language results or mismatched pageTokens.
        let preferredLang = (try? await store.fetchCurationSettings())?.preferredVideoLanguage.isoCode
        let durationHint: String? = {
            if theme.minDurationSec >= 1200 { return "long" }
            if !theme.allowShorts && theme.minDurationSec >= 240 && theme.maxDurationSec <= 1200 { return "medium" }
            return nil
        }()

        var orderedVideoIds: [String] = []
        var seenVideoIds: Set<String> = []
        var idsNeedingEnrichment: [String] = []
        var seenIdsNeedingEnrichment: Set<String> = []
        var hitQuotaMidLoop = false

        for query in queriesToRun {
            let queryKey = Self.discoveryCacheKey(
                themeId: theme.themeId,
                normalizedQuery: query.normalized,
                preferredLanguageCode: preferredLang
            )
            let foundIds: [String]

            if !forceRefresh,
               let cached = try await store.fetchDiscoveryCache(queryKey: queryKey),
               clock.nowUnix - cached.cachedAt < ConfigConstants.discoveryCacheTTLSec
            {
                foundIds = cached.videoIds
            } else {
                var queryItems = [
                    URLQueryItem(name: "part", value: "snippet"),
                    URLQueryItem(name: "type", value: "video"),
                    URLQueryItem(name: "maxResults", value: String(Self.searchMaxResults)),
                    URLQueryItem(name: "q", value: query.trimmed)
                ]
                if let durationHint {
                    queryItems.append(URLQueryItem(name: "videoDuration", value: durationHint))
                }
                if let preferredLang {
                    queryItems.append(URLQueryItem(name: "relevanceLanguage", value: preferredLang))
                }
                var activeCursor = discoveryCursors[queryKey] ?? DiscoveryCursor(
                    nextPageToken: nil,
                    orderIndex: 0,
                    pageCount: 0
                )
                if forceRefresh {
                    let order = Self.discoveryOrders[activeCursor.orderIndex % Self.discoveryOrders.count]
                    queryItems.append(URLQueryItem(name: "order", value: order))
                    if let token = activeCursor.nextPageToken.flatMap(Self.nonEmptyTrimmed) {
                        queryItems.append(URLQueryItem(name: "pageToken", value: token))
                    }
                }

                let data: Data
                do {
                    data = try await performAuthorizedGET(
                        pathComponent: "search",
                        queryItems: queryItems,
                        operation: "search.list",
                        quotaCost: Self.searchQuotaCost,
                        isSearch: true
                    )
                } catch let error as DomainError {
                    guard case .quotaExceeded = error else {
                        throw error
                    }
                    if orderedVideoIds.isEmpty {
                        if discoveryCursorsDirty {
                            await saveDiscoveryCursors(discoveryCursors, updatedAt: clock.nowUnix)
                        }
                        throw error
                    }
                    // Preserve paid results from earlier queries in this call rather than discarding them.
                    hitQuotaMidLoop = true
                    break
                }

                let response = try decodeResponse(YouTubeSearchListResponse.self, from: data, operation: "search.list")
                foundIds = Self.deduplicatedStrings(response.items.compactMap { item in
                    Self.nonEmptyTrimmed(item.id?.videoId)
                })

                if forceRefresh {
                    let nextToken = Self.nonEmptyTrimmed(response.nextPageToken)
                    if let nextToken, activeCursor.pageCount + 1 < Self.maxDiscoveryPagesPerOrder {
                        activeCursor.nextPageToken = nextToken
                        activeCursor.pageCount += 1
                    } else {
                        activeCursor.nextPageToken = nil
                        activeCursor.pageCount = 0
                        activeCursor.orderIndex = (activeCursor.orderIndex + 1) % Self.discoveryOrders.count
                    }
                    discoveryCursors[queryKey] = activeCursor
                    discoveryCursorsDirty = true
                }

                let entry = DiscoveryCacheEntry(
                    queryKey: queryKey,
                    themeId: theme.themeId,
                    videoIds: foundIds,
                    cachedAt: clock.nowUnix
                )
                try await store.saveDiscoveryCache(entry)
            }

            for videoId in foundIds where seenVideoIds.insert(videoId).inserted {
                orderedVideoIds.append(videoId)
            }
        }

        if discoveryCursorsDirty {
            await saveDiscoveryCursors(discoveryCursors, updatedAt: clock.nowUnix)
        }
        _ = hitQuotaMidLoop

        guard !orderedVideoIds.isEmpty else {
            return []
        }

        let existingVideos = try await store.fetchVideos(ids: orderedVideoIds)
        var videosById = Dictionary(uniqueKeysWithValues: existingVideos.map { ($0.videoId, $0) })
        let nowUnix = clock.nowUnix

        for videoId in orderedVideoIds {
            let existing = videosById[videoId]
            if existing?.isUnavailable == true {
                continue
            }
            let isStaleLiveOrUpcoming = existing.map {
                $0.isLiveOrUpcoming && (nowUnix - $0.fetchedAt) >= Self.liveOrUpcomingRecheckTTLSec
            } ?? false
            let needsEnrichment = (existing == nil)
                || (existing?.rawDurationSec == 0 && existing?.isLiveOrUpcoming == false)
                || isStaleLiveOrUpcoming
            if needsEnrichment, seenIdsNeedingEnrichment.insert(videoId).inserted {
                idsNeedingEnrichment.append(videoId)
            }
        }

        if !idsNeedingEnrichment.isEmpty {
            let enriched = try await enrichVideosInternal(
                videoIds: idsNeedingEnrichment,
                defaultDiscoveryTheme: theme
            )
            for video in enriched {
                videosById[video.videoId] = video
            }
        }

        // Refresh latest video and channel state after enrichment awaits, then tag only
        // non-subscribed videos whose `discoveryThemeId` is still NULL via targeted SQL UPDATE
        // so concurrent `isDismissed`/`isUnavailable`/`effectiveDurationSec` edits are never clobbered.
        let latestVideos = try await store.fetchVideos(ids: orderedVideoIds)
        videosById = Dictionary(uniqueKeysWithValues: latestVideos.map { ($0.videoId, $0) })
        let existingChannels = try await store.fetchAllChannels()
        let subscribedChannelIds = Set(existingChannels.filter(\.isSubscribed).map(\.channelId))

        var videoIdsToTag: [String] = []
        for videoId in orderedVideoIds {
            guard var video = videosById[videoId], !video.isUnavailable else { continue }
            if !subscribedChannelIds.contains(video.channelId), video.discoveryThemeId == nil {
                video.discoveryThemeId = theme.themeId
                videosById[videoId] = video
                videoIdsToTag.append(videoId)
            }
        }

        if !videoIdsToTag.isEmpty {
            try await ensureThemeExistsIfNeeded(theme)
            try await store.updateVideoDiscoveryThemeIfNil(videoIds: videoIdsToTag, themeId: theme.themeId)
        }

        return orderedVideoIds.compactMap { videoId in
            guard let video = videosById[videoId], !video.isUnavailable else { return nil }
            return video
        }
    }

    // MARK: - Internal Enrichment Pipeline

    private func enrichVideosInternal(
        videoIds: [String],
        defaultDiscoveryTheme: Theme?
    ) async throws -> [Video] {
        let uniqueVideoIds = Self.deduplicatedStrings(videoIds)
        guard !uniqueVideoIds.isEmpty else {
            return []
        }

        var enrichedById: [String: Video] = [:]
        enrichedById.reserveCapacity(uniqueVideoIds.count)
        var allAffectedChannelIds: Set<String> = []
        var ensuredDiscoveryTheme = false

        var offset = 0
        do {
            while offset < uniqueVideoIds.count {
                let end = min(offset + Self.videosBatchSize, uniqueVideoIds.count)
                let batch = Array(uniqueVideoIds[offset..<end])

                let queryItems = [
                    URLQueryItem(name: "part", value: "contentDetails,statistics,snippet,liveStreamingDetails"),
                    URLQueryItem(name: "id", value: batch.joined(separator: ","))
                ]

                let data = try await performAuthorizedGET(
                    pathComponent: "videos",
                    queryItems: queryItems,
                    operation: "videos.list",
                    quotaCost: Self.videosQuotaCost,
                    isSearch: false
                )

                let response = try decodeResponse(YouTubeVideoListResponse.self, from: data, operation: "videos.list")
                let fetchedAt = clock.nowUnix
                // Refresh channel & video state right after network I/O so concurrent subscription,
                // blocklist, RSS, or dismissal updates are never clobbered by stale snapshots.
                let latestChannels = try await store.fetchAllChannels()
                let latestChannelsById = Dictionary(uniqueKeysWithValues: latestChannels.map { ($0.channelId, $0) })
                let existingBatchVideos = try await store.fetchVideos(ids: batch)
                let existingVideosById = Dictionary(uniqueKeysWithValues: existingBatchVideos.map { ($0.videoId, $0) })

                // Identify valid returned items and omitted (deleted/private/unavailable) IDs for this batch.
                var returnedIdsInBatch: Set<String> = []
                returnedIdsInBatch.reserveCapacity(response.items.count)
                var missingChannels: [Channel] = []
                var queuedMissingChannelIds: Set<String> = []

                for item in response.items {
                    guard let videoId = Self.nonEmptyTrimmed(item.id),
                          item.snippet != nil,
                          let channelId = Self.nonEmptyTrimmed(item.snippet?.channelId)
                    else {
                        continue
                    }
                    returnedIdsInBatch.insert(videoId)
                    if latestChannelsById[channelId] == nil, queuedMissingChannelIds.insert(channelId).inserted {
                        let channelTitle = Self.nonEmptyTrimmed(item.snippet?.channelTitle) ?? channelId
                        let newChannel = Channel(
                            channelId: channelId,
                            title: channelTitle,
                            isSubscribed: false
                        )
                        missingChannels.append(newChannel)
                    }
                }

                let omittedIds = batch.filter { !returnedIdsInBatch.contains($0) }
                let needsUnavailablePlaceholderChannel = omittedIds.contains { existingVideosById[$0] == nil }
                if needsUnavailablePlaceholderChannel,
                   latestChannelsById[Self.unavailablePlaceholderChannelId] == nil,
                   queuedMissingChannelIds.insert(Self.unavailablePlaceholderChannelId).inserted
                {
                    let placeholderChannel = Channel(
                        channelId: Self.unavailablePlaceholderChannelId,
                        title: "Unavailable Video",
                        isSubscribed: false
                    )
                    missingChannels.append(placeholderChannel)
                }

                if !missingChannels.isEmpty {
                    try await store.insertChannelsIfAbsent(missingChannels)
                }

                var batchVideosToPersist: [Video] = []
                batchVideosToPersist.reserveCapacity(batch.count)
                var batchNeedsDiscoveryThemeFK = false

                for item in response.items {
                    guard let videoId = Self.nonEmptyTrimmed(item.id),
                          let snippet = item.snippet,
                          let channelId = Self.nonEmptyTrimmed(snippet.channelId)
                    else {
                        continue
                    }

                    let existing = existingVideosById[videoId]
                    let title = Self.nonEmptyTrimmed(snippet.title) ?? existing?.title ?? videoId
                    let description = snippet.description ?? existing?.description
                    let publishedAt = parseISO8601Unix(snippet.publishedAt) ?? existing?.publishedAt ?? fetchedAt
                    let rawDurationSec = item.contentDetails?.duration.flatMap(ISO8601DurationParser.parse)
                        ?? existing?.rawDurationSec
                        ?? 0

                    let effectiveDurationSec: Int
                    if let existing,
                       existing.effectiveDurationSec > 0,
                       existing.rawDurationSec == rawDurationSec
                    {
                        effectiveDurationSec = existing.effectiveDurationSec
                    } else {
                        effectiveDurationSec = rawDurationSec
                    }

                    let viewCount = item.statistics?.viewCount?.value ?? existing?.viewCount ?? 0
                    let likeCount = item.statistics?.likeCount?.value ?? existing?.likeCount ?? 0
                    let thumbnailURL = snippet.thumbnails?.preferredURL ?? existing?.thumbnailURL
                    let tags = snippet.tags ?? existing?.tags ?? []
                    let categoryId = Self.nonEmptyTrimmed(snippet.categoryId) ?? existing?.categoryId
                    let languageCode = Video.normalizedLanguageCode(snippet.defaultAudioLanguage)
                        ?? Video.normalizedLanguageCode(snippet.defaultLanguage)
                        ?? existing?.languageCode

                    let isLiveOrUpcoming = Self.detectIsLiveOrUpcoming(
                        liveBroadcastContent: snippet.liveBroadcastContent,
                        liveStreamingDetails: item.liveStreamingDetails
                    )
                    let isRecordedLivestream = Self.detectIsRecordedLivestream(
                        isLiveOrUpcoming: isLiveOrUpcoming,
                        rawDurationSec: rawDurationSec,
                        liveStreamingDetails: item.liveStreamingDetails,
                        title: title,
                        tags: tags,
                        categoryId: categoryId
                    ) || (existing?.isRecordedLivestream ?? false)
                    let isShort = Self.detectIsShort(
                        rawDurationSec: rawDurationSec,
                        isLiveOrUpcoming: isLiveOrUpcoming,
                        title: title,
                        tags: tags
                    )
                    // Compute unavailability directly from the fresh API response so an explicit
                    // re-enrichment can heal a video that now has a valid playable duration.
                    let isUnavailable = (rawDurationSec == 0 && !isLiveOrUpcoming)

                    let isSubscribedChannel = latestChannelsById[channelId]?.isSubscribed ?? false
                    let discoveryThemeId: String?
                    if let existingThemeId = existing?.discoveryThemeId {
                        discoveryThemeId = existingThemeId
                    } else if !isSubscribedChannel, !isUnavailable, let defaultDiscoveryTheme {
                        discoveryThemeId = defaultDiscoveryTheme.themeId
                        batchNeedsDiscoveryThemeFK = true
                    } else {
                        discoveryThemeId = nil
                    }

                    let video = Video(
                        videoId: videoId,
                        channelId: channelId,
                        title: title,
                        description: description,
                        publishedAt: publishedAt,
                        rawDurationSec: rawDurationSec,
                        effectiveDurationSec: effectiveDurationSec,
                        viewCount: viewCount,
                        likeCount: likeCount,
                        thumbnailURL: thumbnailURL,
                        tags: tags,
                        categoryId: categoryId,
                        isShort: isShort,
                        isLiveOrUpcoming: isLiveOrUpcoming,
                        isRecordedLivestream: isRecordedLivestream,
                        isUnavailable: isUnavailable,
                        isDismissed: existing?.isDismissed ?? false,
                        discoveryThemeId: discoveryThemeId,
                        languageCode: languageCode,
                        fetchedAt: fetchedAt
                    )

                    enrichedById[videoId] = video
                    batchVideosToPersist.append(video)
                    if !isUnavailable {
                        allAffectedChannelIds.insert(channelId)
                    }
                }

                // Persist unavailable tombstones for IDs omitted by YouTube `videos.list`
                // (deleted, private, or region-blocked) so future refreshes spend 0 quota on them.
                for omittedId in omittedIds {
                    if var existing = existingVideosById[omittedId] {
                        existing.isUnavailable = true
                        existing.fetchedAt = fetchedAt
                        batchVideosToPersist.append(existing)
                    } else {
                        batchVideosToPersist.append(Video(
                            videoId: omittedId,
                            channelId: Self.unavailablePlaceholderChannelId,
                            title: "Unavailable video",
                            publishedAt: fetchedAt,
                            rawDurationSec: 0,
                            effectiveDurationSec: 0,
                            isUnavailable: true,
                            fetchedAt: fetchedAt
                        ))
                    }
                }

                if batchNeedsDiscoveryThemeFK, !ensuredDiscoveryTheme, let defaultDiscoveryTheme {
                    try await ensureThemeExistsIfNeeded(defaultDiscoveryTheme)
                    ensuredDiscoveryTheme = true
                }

                // Persist each paid 50-ID batch immediately so later batch failures never discard paid results.
                if !batchVideosToPersist.isEmpty {
                    try await store.upsertVideos(batchVideosToPersist)
                }

                offset = end
            }
        } catch {
            // Recompute median views for any earlier batches that were already persisted before throwing.
            if !allAffectedChannelIds.isEmpty {
                try? await recomputeMedianViews(forChannels: allAffectedChannelIds)
            }
            throw error
        }

        if !allAffectedChannelIds.isEmpty {
            try await recomputeMedianViews(forChannels: allAffectedChannelIds)
        }

        return uniqueVideoIds.compactMap { enrichedById[$0] }
    }

    private func ensureThemeExistsIfNeeded(_ theme: Theme) async throws {
        if try await store.fetchTheme(id: theme.themeId) == nil {
            try await store.upsertTheme(theme)
        }
    }

    private func recomputeMedianViews(forChannels channelIds: Set<String>) async throws {
        guard !channelIds.isEmpty else { return }

        let allVideos = try await store.fetchAllVideos()
        var playableViewsByChannel: [String: [Int]] = [:]
        var fallbackViewsByChannel: [String: [Int]] = [:]
        for video in allVideos where channelIds.contains(video.channelId) && !video.isUnavailable {
            if video.rawDurationSec > 0 {
                playableViewsByChannel[video.channelId, default: []].append(video.viewCount)
            } else {
                fallbackViewsByChannel[video.channelId, default: []].append(video.viewCount)
            }
        }

        for channelId in channelIds.sorted() {
            let views = playableViewsByChannel[channelId] ?? fallbackViewsByChannel[channelId] ?? []
            let median = Self.computeMedian(of: views)
            try await store.updateChannelMedianViews(channelId: channelId, medianViews: median)
        }
    }

    // MARK: - Authorized HTTP Execution & Quota Accounting

    private func acquireQuotaGate() async {
        if isQuotaGateActive {
            await withCheckedContinuation { continuation in
                quotaGateWaiters.append(continuation)
            }
        }
        isQuotaGateActive = true
    }

    private func releaseQuotaGate() {
        if !quotaGateWaiters.isEmpty {
            let next = quotaGateWaiters.removeFirst()
            next.resume()
        } else {
            isQuotaGateActive = false
        }
    }

    private func checkCircuitBreakers(dateKey: String, operation: String) throws {
        let now = clock.nowUnix

        if let exhaustedUntil = remoteQuotaExhaustedUntil {
            if remoteQuotaExhaustedDateKey != dateKey || now >= exhaustedUntil {
                remoteQuotaExhaustedUntil = nil
                remoteQuotaExhaustedDateKey = nil
            } else {
                throw DomainError.quotaExceeded(operation: operation, remaining: 0)
            }
        }

        if let limitedUntil = rateLimitedUntil {
            if now >= limitedUntil {
                rateLimitedUntil = nil
            } else {
                let remainingSec = max(1, limitedUntil - now)
                throw DomainError.networkError(
                    "YouTube API '\(operation)' is temporarily rate-limited; retry after \(remainingSec)s."
                )
            }
        }
    }

    private func performAuthorizedGET(
        pathComponent: String,
        queryItems: [URLQueryItem],
        operation: String,
        quotaCost: Int,
        isSearch: Bool
    ) async throws -> Data {
        let initialDateKey = quotaDateKey()
        try checkCircuitBreakers(dateKey: initialDateKey, operation: operation)

        // Fast-fail before requesting OAuth tokens if daily quota is already exhausted.
        try await checkQuotaAvailable(
            dateKey: initialDateKey,
            cost: quotaCost,
            isSearch: isSearch,
            operation: operation
        )

        let url = try buildEndpointURL(pathComponent: pathComponent, queryItems: queryItems, operation: operation)

        let accessToken = try await auth.validAccessToken()
        guard let trimmedToken = Self.nonEmptyTrimmed(accessToken) else {
            throw DomainError.authenticationRequired
        }

        let reserveDateKey = quotaDateKey()
        try checkCircuitBreakers(dateKey: reserveDateKey, operation: operation)
        try await reserveQuota(
            dateKey: reserveDateKey,
            cost: quotaCost,
            isSearch: isSearch,
            operation: operation
        )

        var reservationHeld = true
        defer {
            if reservationHeld {
                releaseQuotaReservationLocked(dateKey: reserveDateKey, cost: quotaCost, isSearch: isSearch)
            }
        }

        var (data, httpResponse) = try await executeAuthorizedRequest(
            url: url,
            accessToken: trimmedToken,
            operation: operation
        )

        // On HTTP 401, attempt a single forced OAuth token refresh and retry once.
        if httpResponse.statusCode == 401 {
            if let refreshedToken = try await forceRefreshAccessToken(rejectedToken: trimmedToken) {
                (data, httpResponse) = try await executeAuthorizedRequest(
                    url: url,
                    accessToken: refreshedToken,
                    operation: operation
                )
            }
        }

        switch httpResponse.statusCode {
        case 200...299:
            reservationHeld = false
            try await commitQuotaReservation(
                dateKey: reserveDateKey,
                cost: quotaCost,
                isSearch: isSearch
            )
            return data

        case 401:
            let message = Self.parseAPIErrorMessage(from: data) ?? "Unauthorized"
            throw DomainError.authenticationFailed("YouTube API '\(operation)' returned HTTP 401: \(message)")

        case 429:
            let cooldownSec = tripRateLimitCooldown(from: httpResponse)
            let detail = Self.parseAPIErrorMessage(from: data).map { ": \($0)" } ?? ""
            throw DomainError.networkError(
                "YouTube API '\(operation)' returned HTTP 429 (rate limited; retry after \(cooldownSec)s)\(detail)."
            )

        case 403:
            switch Self.classifyRemoteQuotaError(from: data) {
            case .dailyQuotaExceeded:
                // Pause remote calls until next midnight Pacific Time (when YouTube resets daily quota).
                remoteQuotaExhaustedUntil = nextPacificMidnightUnix(after: clock.nowDate)
                remoteQuotaExhaustedDateKey = reserveDateKey
                throw DomainError.quotaExceeded(operation: operation, remaining: 0)
            case .rateLimitExceeded:
                let cooldownSec = tripRateLimitCooldown(from: httpResponse)
                let detail = Self.parseAPIErrorMessage(from: data).map { ": \($0)" } ?? ""
                throw DomainError.networkError(
                    "YouTube API '\(operation)' returned HTTP 403 rate limit (retry after \(cooldownSec)s)\(detail)."
                )
            case .none:
                // Non-quota HTTP 403 still consumes API quota once processed by Google.
                reservationHeld = false
                try? await commitQuotaReservation(dateKey: reserveDateKey, cost: quotaCost, isSearch: isSearch)
                let detail = Self.parseAPIErrorMessage(from: data).map { ": \($0)" } ?? ""
                throw DomainError.networkError("YouTube API '\(operation)' returned HTTP 403\(detail).")
            }

        default:
            // Reached HTTP 400/404/5xx endpoints still incur quota on YouTube Data API v3.
            if (400...599).contains(httpResponse.statusCode) {
                reservationHeld = false
                try? await commitQuotaReservation(dateKey: reserveDateKey, cost: quotaCost, isSearch: isSearch)
            }
            let detail = Self.parseAPIErrorMessage(from: data).map { ": \($0)" } ?? ""
            throw DomainError.networkError("YouTube API '\(operation)' returned HTTP \(httpResponse.statusCode)\(detail).")
        }
    }

    private func executeAuthorizedRequest(
        url: URL,
        accessToken: String,
        operation: String
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.requestTimeoutInterval
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as DomainError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw DomainError.networkError("YouTube API '\(operation)' failed: \(error.localizedDescription)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DomainError.networkError("YouTube API '\(operation)' returned a non-HTTP response.")
        }
        return (data, httpResponse)
    }

    private func forceRefreshAccessToken(rejectedToken: String) async throws -> String? {
        if let existing = inFlightForcedRefresh, existing.rejectedToken == rejectedToken {
            return try await existing.task.value
        }

        let authProvider = self.auth
        let refreshId = UUID()
        let refreshTask = Task<String?, Error> {
            if let refreshable = authProvider as? any ForceRefreshableAuthProviding {
                return Self.nonEmptyTrimmed(try await refreshable.forceRefreshAccessToken())
            }
            let refreshed = try await authProvider.forceRefreshAccessToken(ifMatching: rejectedToken)
            if let trimmed = Self.nonEmptyTrimmed(refreshed), trimmed != rejectedToken {
                return trimmed
            }
            return nil
        }

        inFlightForcedRefresh = (id: refreshId, rejectedToken: rejectedToken, task: refreshTask)
        defer {
            if inFlightForcedRefresh?.id == refreshId {
                inFlightForcedRefresh = nil
            }
        }
        return try await refreshTask.value
    }

    private func tripRateLimitCooldown(from response: HTTPURLResponse) -> Int {
        let parsed = Self.parseRetryAfterSeconds(from: response, now: clock.nowDate)
        let cooldownSec = max(1, min(parsed ?? Self.defaultRateLimitCooldownSec, Self.maxRateLimitCooldownSec))
        let targetUntil = clock.nowUnix + cooldownSec
        rateLimitedUntil = max(rateLimitedUntil ?? 0, targetUntil)
        return cooldownSec
    }

    private func checkQuotaAvailable(
        dateKey: String,
        cost: Int,
        isSearch: Bool,
        operation: String
    ) async throws {
        await acquireQuotaGate()
        defer { releaseQuotaGate() }

        let status = try await store.fetchQuotaStatus(dateKey: dateKey)
        try validateQuota(status: status, dateKey: dateKey, cost: cost, isSearch: isSearch, operation: operation)
    }

    private func reserveQuota(
        dateKey: String,
        cost: Int,
        isSearch: Bool,
        operation: String
    ) async throws {
        await acquireQuotaGate()
        defer { releaseQuotaGate() }

        let status = try await store.fetchQuotaStatus(dateKey: dateKey)
        try validateQuota(status: status, dateKey: dateKey, cost: cost, isSearch: isSearch, operation: operation)

        reservedTotalUnitsByDate[dateKey, default: 0] += cost
        if isSearch {
            reservedSearchUnitsByDate[dateKey, default: 0] += cost
        }
    }

    private func commitQuotaReservation(
        dateKey: String,
        cost: Int,
        isSearch: Bool
    ) async throws {
        await acquireQuotaGate()
        defer {
            releaseQuotaReservationLocked(dateKey: dateKey, cost: cost, isSearch: isSearch)
            releaseQuotaGate()
        }

        _ = try await store.recordQuotaUsage(
            dateKey: dateKey,
            units: cost,
            isSearch: isSearch
        )
    }

    private func validateQuota(
        status: DailyQuotaStatus,
        dateKey: String,
        cost: Int,
        isSearch: Bool,
        operation: String
    ) throws {
        let reservedTotal = reservedTotalUnitsByDate[dateKey, default: 0]
        let reservedSearch = reservedSearchUnitsByDate[dateKey, default: 0]

        let effectiveSearchUsed = status.searchUnitsUsed + reservedSearch
        let effectiveTotalUsed = status.totalUnitsUsed + reservedTotal

        let maxSearchUnits = min(status.maxDailySearchUnits, ConfigConstants.maxDailySearchQuotaUnits)
        let maxTotalUnits = min(status.maxDailyUnits, ConfigConstants.maxDailyTotalQuotaUnits)

        if isSearch && effectiveSearchUsed + cost > maxSearchUnits {
            let remaining = max(0, maxSearchUnits - effectiveSearchUsed)
            throw DomainError.quotaExceeded(operation: operation, remaining: remaining)
        }

        if effectiveTotalUsed + cost > maxTotalUnits {
            let remaining = max(0, maxTotalUnits - effectiveTotalUsed)
            throw DomainError.quotaExceeded(operation: operation, remaining: remaining)
        }
    }

    private func releaseQuotaReservationLocked(dateKey: String, cost: Int, isSearch: Bool) {
        let updatedTotal = max(0, reservedTotalUnitsByDate[dateKey, default: 0] - cost)
        if updatedTotal == 0 {
            reservedTotalUnitsByDate.removeValue(forKey: dateKey)
        } else {
            reservedTotalUnitsByDate[dateKey] = updatedTotal
        }

        if isSearch {
            let updatedSearch = max(0, reservedSearchUnitsByDate[dateKey, default: 0] - cost)
            if updatedSearch == 0 {
                reservedSearchUnitsByDate.removeValue(forKey: dateKey)
            } else {
                reservedSearchUnitsByDate[dateKey] = updatedSearch
            }
        }
    }

    // MARK: - Formatting, Parsing & Classification Helpers

    private func quotaDateKey() -> String {
        let components = quotaCalendar.dateComponents([.year, .month, .day], from: clock.nowDate)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private func nextPacificMidnightUnix(after date: Date) -> Int {
        let startOfDay = quotaCalendar.startOfDay(for: date)
        if let nextDay = quotaCalendar.date(byAdding: .day, value: 1, to: startOfDay) {
            return max(clock.nowUnix + Self.defaultRemoteQuotaCooldownSec, Int(nextDay.timeIntervalSince1970))
        }
        return clock.nowUnix + Self.defaultRemoteQuotaCooldownSec
    }

    private func parseISO8601Unix(_ value: String?) -> Int? {
        guard let trimmed = Self.nonEmptyTrimmed(value) else { return nil }
        if let date = fractionalISO8601Formatter.date(from: trimmed) {
            return Int(date.timeIntervalSince1970)
        }
        if let date = standardISO8601Formatter.date(from: trimmed) {
            return Int(date.timeIntervalSince1970)
        }
        return nil
    }

    private static let rfc3986UnreservedSet = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
    public static let liveOrUpcomingRecheckTTLSec: Int = 1_800

    private static func percentEncodeRFC3986(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: rfc3986UnreservedSet) ?? string
    }

    private func buildEndpointURL(
        pathComponent: String,
        queryItems: [URLQueryItem],
        operation: String
    ) throws -> URL {
        let endpoint = baseURL.appendingPathComponent(pathComponent)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw DomainError.invalidInput("Invalid YouTube Data API base URL: \(baseURL.absoluteString)")
        }
        components.percentEncodedQueryItems = queryItems.map { item in
            URLQueryItem(
                name: Self.percentEncodeRFC3986(item.name),
                value: item.value.map(Self.percentEncodeRFC3986)
            )
        }
        guard let url = components.url else {
            throw DomainError.invalidInput("Failed to construct YouTube Data API URL for '\(operation)'.")
        }
        return url
    }

    private func decodeResponse<T: Decodable>(_ type: T.Type, from data: Data, operation: String) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode YouTube API '\(operation)' response: \(error.localizedDescription)")
        }
    }

    internal static func discoveryCacheKey(
        themeId: String,
        normalizedQuery: String,
        preferredLanguageCode: String? = nil
    ) -> String {
        if let lang = preferredLanguageCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !lang.isEmpty {
            return "\(themeId)::\(lang)::\(normalizedQuery)"
        }
        return "\(themeId)::\(normalizedQuery)"
    }

    internal static func computeMedian(of values: [Int]) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return sorted[mid - 1] + (sorted[mid] - sorted[mid - 1]) / 2
        }
        return sorted[mid]
    }

    internal static func detectIsLiveOrUpcoming(
        liveBroadcastContent: String?,
        liveStreamingDetails: YouTubeVideoItem.LiveStreamingDetails?
    ) -> Bool {
        if let status = nonEmptyTrimmed(liveBroadcastContent)?.lowercased() {
            return status != "none"
        }
        if let live = liveStreamingDetails {
            let hasStartOrViewers = live.actualStartTime != nil
                || live.scheduledStartTime != nil
                || live.concurrentViewers != nil
            return live.actualEndTime == nil && hasStartOrViewers
        }
        return false
    }

    /// Detects archived livestream replays (VODs) from `videos.list` `liveStreamingDetails`
    /// while protecting shorter edited YouTube Premieres (`scheduledStartTime != nil` without livestream markers).
    internal static func detectIsRecordedLivestream(
        isLiveOrUpcoming: Bool,
        rawDurationSec: Int,
        liveStreamingDetails: YouTubeVideoItem.LiveStreamingDetails?,
        title: String,
        tags: [String],
        categoryId: String?
    ) -> Bool {
        guard !isLiveOrUpcoming, let live = liveStreamingDetails else {
            return false
        }
        guard live.actualStartTime != nil, live.actualEndTime != nil else {
            return false
        }
        // Ad-hoc (unscheduled) live broadcasts always omit `scheduledStartTime` — unambiguously a livestream VOD.
        if live.scheduledStartTime == nil {
            return true
        }
        // Scheduled broadcasts lasting >= 45 minutes or carrying explicit livestream markers are livestream VODs;
        // shorter scheduled broadcasts without livestream markers are treated as normal edited YouTube Premieres.
        if rawDurationSec >= 45 * 60 {
            return true
        }
        return LivestreamFilter.isLikelyRecordedLivestreamMetadata(
            title: title,
            tags: tags,
            categoryId: categoryId
        )
    }

    internal static func detectIsShort(
        rawDurationSec: Int,
        isLiveOrUpcoming: Bool,
        title: String,
        tags: [String]
    ) -> Bool {
        if !isLiveOrUpcoming && rawDurationSec <= 60 {
            return true
        }
        // Only apply tag/#shorts heuristics up to YouTube's maximum Shorts length (180s)
        // so 30-minute video essays discussing YouTube Shorts are never flagged as Shorts.
        guard rawDurationSec <= 180 else {
            return false
        }
        if containsShortsHashtag(in: title) {
            return true
        }
        for tag in tags {
            let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized == "#shorts"
                || normalized == "shorts"
                || normalized == "youtubeshorts"
                || normalized == "youtube shorts"
            {
                return true
            }
            if containsShortsHashtag(in: normalized) {
                return true
            }
        }
        return false
    }

    private static func containsShortsHashtag(in text: String) -> Bool {
        let lowercased = text.lowercased()
        let token = "#shorts"
        var searchStart = lowercased.startIndex
        while let range = lowercased.range(of: token, range: searchStart..<lowercased.endIndex) {
            if range.upperBound == lowercased.endIndex {
                return true
            }
            let nextChar = lowercased[range.upperBound]
            if !nextChar.isLetter && !nextChar.isNumber {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func deduplicatedStrings(_ values: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        result.reserveCapacity(values.count)
        for value in values {
            guard let trimmed = nonEmptyTrimmed(value) else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func deduplicatedQueries(_ queries: [String]) -> [(trimmed: String, normalized: String)] {
        var result: [(trimmed: String, normalized: String)] = []
        var seen: Set<String> = []
        for query in queries {
            guard let trimmed = nonEmptyTrimmed(query) else { continue }
            let normalized = trimmed.lowercased()
            if seen.insert(normalized).inserted {
                result.append((trimmed: trimmed, normalized: normalized))
            }
        }
        return result
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseAPIErrorMessage(from data: Data) -> String? {
        guard let envelope = try? JSONDecoder().decode(YouTubeAPIErrorResponse.self, from: data) else {
            return nil
        }
        return nonEmptyTrimmed(envelope.error?.message)
    }

    private static func classifyRemoteQuotaError(from data: Data) -> RemoteQuotaErrorKind {
        guard let envelope = try? JSONDecoder().decode(YouTubeAPIErrorResponse.self, from: data),
              let errors = envelope.error?.errors
        else {
            return .none
        }
        let dailyQuotaReasons: Set<String> = [
            "quotaExceeded",
            "dailyLimitExceeded",
            "dailyLimitExceededUnreg"
        ]
        let rateLimitReasons: Set<String> = [
            "rateLimitExceeded",
            "userRateLimitExceeded"
        ]
        for error in errors {
            guard let reason = error.reason else { continue }
            if dailyQuotaReasons.contains(reason) {
                return .dailyQuotaExceeded
            }
        }
        for error in errors {
            guard let reason = error.reason else { continue }
            if rateLimitReasons.contains(reason) {
                return .rateLimitExceeded
            }
        }
        return .none
    }

    private static func parseRetryAfterSeconds(from response: HTTPURLResponse, now: Date) -> Int? {
        guard let rawValue = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty
        else {
            return nil
        }
        if let seconds = Int(rawValue) {
            return seconds >= 0 ? seconds : nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: rawValue) {
            return max(1, Int(ceil(date.timeIntervalSince(now))))
        }
        return nil
    }
}
