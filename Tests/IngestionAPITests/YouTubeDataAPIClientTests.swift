import Foundation
import Testing
import TubeGuideAuth
import TubeGuideDomain
import TubeGuideIngestionAPI
import TubeGuidePersistence
import TubeGuideTestSupport

// MARK: - Local Test Doubles

private actor StubAuthProvider: AuthProviding {
    private var token: String?
    private var errorToThrow: Error?

    init(token: String? = "test-access-token", errorToThrow: Error? = nil) {
        self.token = token
        self.errorToThrow = errorToThrow
    }

    func currentTokens() async throws -> OAuthTokenSet? {
        guard let token else { return nil }
        return OAuthTokenSet(accessToken: token, expiresAt: 1_900_000_000)
    }

    func validAccessToken() async throws -> String {
        if let errorToThrow {
            throw errorToThrow
        }
        guard let token else {
            throw DomainError.authenticationRequired
        }
        return token
    }

    func signOut() async throws {
        token = nil
    }

    func isSignedIn() async -> Bool {
        token != nil
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []

    func record(_ request: URLRequest) {
        lock.lock()
        _requests.append(request)
        lock.unlock()
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requests.count
    }

    func requests(matchingPathSuffix suffix: String) -> [URLRequest] {
        requests.filter { $0.url?.path.hasSuffix(suffix) == true }
    }
}

// MARK: - JSON Helpers

private actor ForceRefreshStubAuthProvider: ForceRefreshableAuthProviding {
    private var currentToken: String
    private let refreshedToken: String
    private(set) var forceRefreshCallCount: Int = 0

    init(initialToken: String, refreshedToken: String) {
        self.currentToken = initialToken
        self.refreshedToken = refreshedToken
    }

    func currentTokens() async throws -> OAuthTokenSet? {
        OAuthTokenSet(accessToken: currentToken, expiresAt: 1_900_000_000)
    }

    func validAccessToken() async throws -> String {
        currentToken
    }

    func forceRefreshAccessToken() async throws -> String {
        forceRefreshCallCount += 1
        currentToken = refreshedToken
        return refreshedToken
    }

    func signOut() async throws {}

    func isSignedIn() async -> Bool { true }
}

private func makeJSONResponse(
    url: URL,
    statusCode: Int = 200,
    headers: [String: String] = [:],
    jsonObject: Any
) throws -> (HTTPURLResponse, Data) {
    let data = try JSONSerialization.data(withJSONObject: jsonObject, options: [])
    var mergedHeaders = ["Content-Type": "application/json"]
    for (key, value) in headers {
        mergedHeaders[key] = value
    }
    let response = HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: mergedHeaders
    )!
    return (response, data)
}

private func queryDictionary(for request: URLRequest) -> [String: String] {
    guard let url = request.url,
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let items = components.queryItems
    else {
        return [:]
    }
    var dict: [String: String] = [:]
    for item in items {
        dict[item.name] = item.value ?? ""
    }
    return dict
}

private func makeVideoItemJSON(
    id: String,
    channelId: String,
    channelTitle: String = "Creator Channel",
    title: String = "Video Title",
    description: String = "Video Description",
    publishedAt: String = "2025-12-10T12:00:00Z",
    duration: String = "PT10M",
    viewCount: String = "10000",
    likeCount: String = "500",
    tags: [String] = ["tech"],
    categoryId: String = "28",
    liveBroadcastContent: String = "none",
    thumbnails: [String: [String: String]]? = nil,
    liveStreamingDetails: [String: Any]? = nil
) -> [String: Any] {
    var snippet: [String: Any] = [
        "publishedAt": publishedAt,
        "channelId": channelId,
        "channelTitle": channelTitle,
        "title": title,
        "description": description,
        "tags": tags,
        "categoryId": categoryId,
        "liveBroadcastContent": liveBroadcastContent
    ]
    if let thumbnails {
        snippet["thumbnails"] = thumbnails
    } else {
        snippet["thumbnails"] = [
            "default": ["url": "https://i.ytimg.com/vi/\(id)/default.jpg"],
            "medium": ["url": "https://i.ytimg.com/vi/\(id)/mqdefault.jpg"],
            "high": ["url": "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"]
        ]
    }

    var item: [String: Any] = [
        "kind": "youtube#video",
        "id": id,
        "snippet": snippet,
        "contentDetails": ["duration": duration],
        "statistics": [
            "viewCount": viewCount,
            "likeCount": likeCount
        ]
    ]
    if let liveStreamingDetails {
        item["liveStreamingDetails"] = liveStreamingDetails
    }
    return item
}

// MARK: - Test Suite

@Suite("YouTubeDataAPIClient")
struct YouTubeDataAPIClientTests {
    private static let testBaseURL = URL(string: "https://mock.googleapis.test/youtube/v3")!
    // 2025-12-16T12:00:00Z
    private static let fixedTimestamp = 1_765_886_400

    // MARK: - syncSubscriptions

    @Test("syncSubscriptions paginates, preserves local channel fields, and marks missing subscriptions unsubscribed")
    func syncSubscriptionsPaginationAndReconciliation() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider(token: "oauth-token-123")
        let recorder = RequestRecorder()

        let existingKeep = Channel(
            channelId: "UC_KEEP",
            title: "Old Title",
            handle: "@keepcreator",
            thumbnailURL: "https://old.example/keep.jpg",
            isSubscribed: true,
            isBlocked: true,
            medianViews: 42_000,
            rssETag: "\"etag-keep\"",
            rssLastModified: "Mon, 01 Dec 2025 00:00:00 GMT",
            lastPolledAt: 1_765_800_000
        )
        let existingUnsub = Channel(
            channelId: "UC_UNSUB",
            title: "Removed Creator",
            handle: "@removed",
            thumbnailURL: "https://old.example/unsub.jpg",
            isSubscribed: true,
            isBlocked: false,
            medianViews: 9_500,
            rssETag: "\"etag-unsub\"",
            rssLastModified: nil,
            lastPolledAt: 1_765_700_000
        )
        let existingDiscovered = Channel(
            channelId: "UC_DISC_ONLY",
            title: "Discovered Channel",
            isSubscribed: false,
            isBlocked: false,
            medianViews: 3_000
        )
        try await store.upsertChannels([existingKeep, existingUnsub, existingDiscovered])

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            let query = queryDictionary(for: request)

            if query["pageToken"] == nil {
                return try makeJSONResponse(url: url, jsonObject: [
                    "nextPageToken": "PAGE_2_TOKEN",
                    "items": [
                        [
                            "snippet": [
                                "title": "Updated Keep Title",
                                "resourceId": ["kind": "youtube#channel", "channelId": "UC_KEEP"],
                                "thumbnails": [
                                    "default": ["url": "https://img.example/keep-default.jpg"],
                                    "high": ["url": "https://img.example/keep-high.jpg"]
                                ]
                            ]
                        ],
                        [
                            "snippet": [
                                "title": "Brand New One",
                                "resourceId": ["kind": "youtube#channel", "channelId": "UC_NEW_1"],
                                "thumbnails": [
                                    "medium": ["url": "https://img.example/new1-medium.jpg"],
                                    "default": ["url": "https://img.example/new1-default.jpg"]
                                ]
                            ]
                        ]
                    ]
                ])
            } else {
                #expect(query["pageToken"] == "PAGE_2_TOKEN")
                return try makeJSONResponse(url: url, jsonObject: [
                    "items": [
                        [
                            "snippet": [
                                "title": "Brand New Two",
                                "resourceId": ["kind": "youtube#channel", "channelId": "UC_NEW_2"],
                                "thumbnails": [
                                    "default": ["url": "https://img.example/new2-default.jpg"]
                                ]
                            ]
                        ]
                    ]
                ])
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        let synced = try await client.syncSubscriptions()

        #expect(recorder.count == 2)
        for request in recorder.requests {
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer oauth-token-123")
            let query = queryDictionary(for: request)
            #expect(query["part"] == "snippet")
            #expect(query["mine"] == "true")
            #expect(query["maxResults"] == "50")
        }

        #expect(synced.map(\.channelId) == ["UC_KEEP", "UC_NEW_1", "UC_NEW_2"])
        let allSubscribed = synced.allSatisfy(\.isSubscribed)
        #expect(allSubscribed)

        let persistedKeep = try #require(await store.fetchChannel(id: "UC_KEEP"))
        #expect(persistedKeep.title == "Updated Keep Title")
        #expect(persistedKeep.thumbnailURL == "https://img.example/keep-high.jpg")
        #expect(persistedKeep.isSubscribed == true)
        #expect(persistedKeep.isBlocked == true)
        #expect(persistedKeep.medianViews == 42_000)
        #expect(persistedKeep.rssETag == "\"etag-keep\"")
        #expect(persistedKeep.rssLastModified == "Mon, 01 Dec 2025 00:00:00 GMT")
        #expect(persistedKeep.lastPolledAt == 1_765_800_000)
        #expect(persistedKeep.handle == "@keepcreator")

        let persistedNew1 = try #require(await store.fetchChannel(id: "UC_NEW_1"))
        #expect(persistedNew1.thumbnailURL == "https://img.example/new1-medium.jpg")
        #expect(persistedNew1.isSubscribed == true)

        let persistedNew2 = try #require(await store.fetchChannel(id: "UC_NEW_2"))
        #expect(persistedNew2.thumbnailURL == "https://img.example/new2-default.jpg")
        #expect(persistedNew2.isSubscribed == true)

        // Missing previously subscribed channel is marked unsubscribed without deletion.
        let persistedUnsub = try #require(await store.fetchChannel(id: "UC_UNSUB"))
        #expect(persistedUnsub.isSubscribed == false)
        #expect(persistedUnsub.medianViews == 9_500)
        #expect(persistedUnsub.rssETag == "\"etag-unsub\"")

        let persistedDiscovered = try #require(await store.fetchChannel(id: "UC_DISC_ONLY"))
        #expect(persistedDiscovered.isSubscribed == false)

        let quota = try await client.currentQuotaStatus()
        #expect(quota.dateKey == "2025-12-16")
        #expect(quota.totalUnitsUsed == 2)
        #expect(quota.searchUnitsUsed == 0)
    }

    // MARK: - enrichVideos

    @Test("enrichVideos deduplicates and batches 120 IDs into 3 requests (3 quota units), auto-creates channels, and computes medianViews")
    func enrichVideosBatchingAutoChannelsAndMedianViews() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        // 120 unique video IDs + duplicates to verify deduplication preserves order.
        let uniqueIds = (1...120).map { String(format: "vid_%03d", $0) }
        var inputWithDuplicates = uniqueIds
        inputWithDuplicates.insert("vid_001", at: 10)
        inputWithDuplicates.append("vid_050")
        inputWithDuplicates.append("vid_120")
        inputWithDuplicates.append("   ")

        let oddChannelViews: [String: Int] = [
            "vid_001": 100,
            "vid_002": 10_000,
            "vid_003": 500
        ]
        let evenChannelViews: [String: Int] = [
            "vid_004": 100,
            "vid_005": 200,
            "vid_006": 400,
            "vid_007": 1_000
        ]

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            let query = queryDictionary(for: request)
            #expect(query["part"] == "contentDetails,statistics,snippet,liveStreamingDetails")

            let requestedIds = (query["id"] ?? "").split(separator: ",").map(String.init)
            let items: [[String: Any]] = requestedIds.map { vid in
                let channelId: String
                let channelTitle: String
                let views: Int
                if let v = oddChannelViews[vid] {
                    channelId = "UC_AUTO_ODD"
                    channelTitle = "Odd Median Channel"
                    views = v
                } else if let v = evenChannelViews[vid] {
                    channelId = "UC_AUTO_EVEN"
                    channelTitle = "Even Median Channel"
                    views = v
                } else {
                    channelId = "UC_BULK"
                    channelTitle = "Bulk Channel"
                    views = 5_000
                }
                return makeVideoItemJSON(
                    id: vid,
                    channelId: channelId,
                    channelTitle: channelTitle,
                    title: "Title \(vid)",
                    duration: "PT12M30S",
                    viewCount: String(views),
                    likeCount: "250"
                )
            }

            return try makeJSONResponse(url: url, jsonObject: ["items": items])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        let enriched = try await client.enrichVideos(videoIds: inputWithDuplicates)

        // 120 unique IDs -> 3 batches (50, 50, 20) = 3 HTTP requests = 3 quota units.
        #expect(recorder.count == 3)
        let batchSizes = recorder.requests.map { req -> Int in
            let idParam = queryDictionary(for: req)["id"] ?? ""
            return idParam.split(separator: ",").count
        }
        #expect(batchSizes == [50, 50, 20])
        #expect(enriched.map(\.videoId) == uniqueIds)

        let quota = try await client.currentQuotaStatus()
        #expect(quota.totalUnitsUsed == 3)
        #expect(quota.searchUnitsUsed == 0)

        // Auto-created non-subscribed channels with recomputed medianViews.
        let oddChannel = try #require(await store.fetchChannel(id: "UC_AUTO_ODD"))
        #expect(oddChannel.isSubscribed == false)
        #expect(oddChannel.title == "Odd Median Channel")
        #expect(oddChannel.medianViews == 500)

        let evenChannel = try #require(await store.fetchChannel(id: "UC_AUTO_EVEN"))
        #expect(evenChannel.isSubscribed == false)
        #expect(evenChannel.medianViews == 300)

        let bulkChannel = try #require(await store.fetchChannel(id: "UC_BULK"))
        #expect(bulkChannel.isSubscribed == false)
        #expect(bulkChannel.medianViews == 5_000)
    }

    @Test("enrichVideos detects isShort and isLiveOrUpcoming and preserves existing isDismissed, discoveryThemeId, and effectiveDurationSec")
    func enrichVideosFlagsAndFieldPreservation() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()

        let scienceTheme = TestFixtures.theme(id: "theme-sci", channelNumber: 4, name: "Science")
        try await store.upsertTheme(scienceTheme)
        try await store.upsertChannel(TestFixtures.channel(id: "UC_MAIN", title: "Main Creator", isSubscribed: true))

        // Existing stored video with SponsorBlock-adjusted effectiveDurationSec, dismissal, and discoveryThemeId.
        let existingVideo = Video(
            videoId: "vid_existing",
            channelId: "UC_MAIN",
            title: "Old Title",
            publishedAt: 1_765_000_000,
            rawDurationSec: 900,
            effectiveDurationSec: 780,
            viewCount: 1_000,
            likeCount: 50,
            isDismissed: true,
            discoveryThemeId: "theme-sci",
            fetchedAt: 1_765_000_000
        )
        try await store.upsertVideo(existingVideo)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let items: [[String: Any]] = [
                makeVideoItemJSON(
                    id: "vid_existing",
                    channelId: "UC_MAIN",
                    title: "Refreshed Title",
                    publishedAt: "2025-12-10T12:00:00.250Z",
                    duration: "PT15M",
                    viewCount: "50000",
                    likeCount: "2500",
                    tags: ["science", "physics"],
                    categoryId: "28",
                    liveBroadcastContent: "none",
                    thumbnails: [
                        "default": ["url": "https://img/default.jpg"],
                        "medium": ["url": "https://img/medium.jpg"],
                        "high": ["url": "https://img/high.jpg"]
                    ]
                ),
                makeVideoItemJSON(
                    id: "vid_short_dur",
                    channelId: "UC_MAIN",
                    title: "Quick Tip",
                    duration: "PT59S",
                    viewCount: "20000",
                    tags: ["tips"],
                    thumbnails: [
                        "default": ["url": "https://img/short-default.jpg"],
                        "medium": ["url": "https://img/short-medium.jpg"]
                    ]
                ),
                makeVideoItemJSON(
                    id: "vid_short_title",
                    channelId: "UC_MAIN",
                    title: "Crazy Trick #Shorts!",
                    duration: "PT1M30S",
                    viewCount: "30000",
                    tags: ["trick"]
                ),
                makeVideoItemJSON(
                    id: "vid_short_tag",
                    channelId: "UC_MAIN",
                    title: "Vertical Clip",
                    duration: "PT1M45S",
                    viewCount: "40000",
                    tags: ["comedy", "#shorts"]
                ),
                makeVideoItemJSON(
                    id: "vid_normal",
                    channelId: "UC_MAIN",
                    title: "Full Essay",
                    duration: "PT1M1S",
                    viewCount: "60000",
                    tags: ["essay"],
                    thumbnails: [
                        "default": ["url": "https://img/normal-default.jpg"]
                    ]
                ),
                makeVideoItemJSON(
                    id: "vid_live",
                    channelId: "UC_MAIN",
                    title: "Live Broadcast Right Now",
                    duration: "P0D",
                    viewCount: "5000",
                    tags: ["live"],
                    liveBroadcastContent: "live",
                    liveStreamingDetails: ["actualStartTime": "2025-12-16T11:00:00Z"]
                ),
                makeVideoItemJSON(
                    id: "vid_upcoming",
                    channelId: "UC_MAIN",
                    title: "Upcoming Premiere",
                    duration: "PT0S",
                    viewCount: "0",
                    tags: ["premiere"],
                    liveBroadcastContent: "upcoming",
                    liveStreamingDetails: ["scheduledStartTime": "2025-12-17T18:00:00Z"]
                ),
                makeVideoItemJSON(
                    id: "vid_vod",
                    channelId: "UC_MAIN",
                    title: "Archived Stream VOD",
                    duration: "PT2H5M",
                    viewCount: "80000",
                    tags: ["vod"],
                    liveBroadcastContent: "none",
                    liveStreamingDetails: [
                        "actualStartTime": "2025-12-09T18:00:00Z",
                        "actualEndTime": "2025-12-09T20:05:00Z"
                    ]
                )
            ]
            return try makeJSONResponse(url: url, jsonObject: ["items": items])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        let ids = [
            "vid_existing",
            "vid_short_dur",
            "vid_short_title",
            "vid_short_tag",
            "vid_normal",
            "vid_live",
            "vid_upcoming",
            "vid_vod"
        ]
        let videos = try await client.enrichVideos(videoIds: ids)
        let byId = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })

        let refreshed = try #require(byId["vid_existing"])
        #expect(refreshed.title == "Refreshed Title")
        #expect(refreshed.rawDurationSec == 900)
        #expect(refreshed.effectiveDurationSec == 780)
        #expect(refreshed.isDismissed == true)
        #expect(refreshed.discoveryThemeId == "theme-sci")
        #expect(refreshed.viewCount == 50_000)
        #expect(refreshed.likeCount == 2_500)
        #expect(refreshed.thumbnailURL == "https://img/high.jpg")
        #expect(refreshed.tags == ["science", "physics"])
        #expect(refreshed.categoryId == "28")
        #expect(refreshed.publishedAt == 1_765_368_000)
        #expect(refreshed.isShort == false)
        #expect(refreshed.isLiveOrUpcoming == false)
        #expect(refreshed.fetchedAt == Self.fixedTimestamp)

        let shortDur = try #require(byId["vid_short_dur"])
        #expect(shortDur.isShort == true)
        #expect(shortDur.isLiveOrUpcoming == false)
        #expect(shortDur.thumbnailURL == "https://img/short-medium.jpg")

        #expect(byId["vid_short_title"]?.isShort == true)
        #expect(byId["vid_short_tag"]?.isShort == true)

        let normal = try #require(byId["vid_normal"])
        #expect(normal.rawDurationSec == 61)
        #expect(normal.effectiveDurationSec == 61)
        #expect(normal.isShort == false)
        #expect(normal.isLiveOrUpcoming == false)
        #expect(normal.isRecordedLivestream == false)
        #expect(normal.thumbnailURL == "https://img/normal-default.jpg")

        let live = try #require(byId["vid_live"])
        #expect(live.isLiveOrUpcoming == true)
        #expect(live.isShort == false)

        let upcoming = try #require(byId["vid_upcoming"])
        #expect(upcoming.isLiveOrUpcoming == true)
        #expect(upcoming.isShort == false)

        let vod = try #require(byId["vid_vod"])
        #expect(vod.isLiveOrUpcoming == false)
        #expect(vod.isRecordedLivestream == true)
        #expect(vod.isShort == false)
        #expect(vod.rawDurationSec == 7_500)
    }

    @Test("enrichVideos flags recorded livestream archives while preserving shorter edited YouTube Premieres")
    func enrichVideosDistinguishesRecordedLivestreamsFromEditedPremieres() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        try await store.upsertChannel(TestFixtures.channel(id: "UC_PREMIERE", title: "Creator"))

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let items: [[String: Any]] = [
                // 1. Ad-hoc unscheduled livestream archive (no scheduledStartTime) -> recorded livestream even at 18 min
                makeVideoItemJSON(
                    id: "vid_adhoc_vod",
                    channelId: "UC_PREMIERE",
                    title: "Quick Breaking Update",
                    duration: "PT18M",
                    viewCount: "12000",
                    liveBroadcastContent: "none",
                    liveStreamingDetails: [
                        "actualStartTime": "2025-12-10T18:00:00Z",
                        "actualEndTime": "2025-12-10T18:18:00Z"
                    ]
                ),
                // 2. Scheduled 16-minute edited YouTube Premiere -> NOT a recorded livestream
                makeVideoItemJSON(
                    id: "vid_short_premiere",
                    channelId: "UC_PREMIERE",
                    title: "How Rocket Turbopumps Work",
                    duration: "PT16M",
                    viewCount: "90000",
                    liveBroadcastContent: "none",
                    liveStreamingDetails: [
                        "scheduledStartTime": "2025-12-10T17:00:00Z",
                        "actualStartTime": "2025-12-10T17:00:00Z",
                        "actualEndTime": "2025-12-10T17:16:00Z"
                    ]
                ),
                // 3. Scheduled 90-minute livestream archive -> recorded livestream
                makeVideoItemJSON(
                    id: "vid_long_sched_vod",
                    channelId: "UC_PREMIERE",
                    title: "Friday Engineering Office Hours",
                    duration: "PT1H30M",
                    viewCount: "40000",
                    liveBroadcastContent: "none",
                    liveStreamingDetails: [
                        "scheduledStartTime": "2025-12-10T19:00:00Z",
                        "actualStartTime": "2025-12-10T19:01:00Z",
                        "actualEndTime": "2025-12-10T20:31:00Z"
                    ]
                ),
                // 4. Scheduled 20-minute broadcast explicitly titled Live Q&A -> recorded livestream
                makeVideoItemJSON(
                    id: "vid_short_live_qa",
                    channelId: "UC_PREMIERE",
                    title: "Subscriber Live Q&A",
                    duration: "PT20M",
                    viewCount: "15000",
                    liveBroadcastContent: "none",
                    liveStreamingDetails: [
                        "scheduledStartTime": "2025-12-10T21:00:00Z",
                        "actualStartTime": "2025-12-10T21:00:00Z",
                        "actualEndTime": "2025-12-10T21:20:00Z"
                    ]
                )
            ]
            return try makeJSONResponse(url: url, jsonObject: ["items": items])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )
        let videos = try await client.enrichVideos(videoIds: [
            "vid_adhoc_vod",
            "vid_short_premiere",
            "vid_long_sched_vod",
            "vid_short_live_qa"
        ])
        let byId = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })
        #expect(byId["vid_adhoc_vod"]?.isRecordedLivestream == true)
        #expect(byId["vid_short_premiere"]?.isRecordedLivestream == false)
        #expect(byId["vid_long_sched_vod"]?.isRecordedLivestream == true)
        #expect(byId["vid_short_live_qa"]?.isRecordedLivestream == true)
    }

    @Test("enrichVideos with empty input performs zero network requests and uses zero quota")
    func enrichVideosEmptyInput() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            throw DomainError.networkError("Should not be called")
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        let result = try await client.enrichVideos(videoIds: ["", "   "])
        #expect(result.isEmpty)
        #expect(recorder.count == 0)

        let quota = try await client.currentQuotaStatus()
        #expect(quota.totalUnitsUsed == 0)
        #expect(quota.searchUnitsUsed == 0)
    }

    // MARK: - discoverVideos

    @Test("discoverVideos short-circuits with zero API calls when preferSubscribedRatio >= 1.0 or discoveryQueries is empty")
    func discoverVideosShortCircuits() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            throw DomainError.networkError("No HTTP requests allowed when short-circuiting")
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        let themeWithQueries = TestFixtures.theme(
            id: "theme-tech",
            discoveryQueries: ["swift concurrency", "macos engineering"]
        )
        let themeWithoutQueries = TestFixtures.theme(
            id: "theme-empty",
            channelNumber: 3,
            discoveryQueries: []
        )

        let subOnlyResult = try await client.discoverVideos(forTheme: themeWithQueries, preferSubscribedRatio: 1.0)
        let emptyQueriesResult = try await client.discoverVideos(forTheme: themeWithoutQueries, preferSubscribedRatio: 0.5)

        #expect(subOnlyResult.isEmpty)
        #expect(emptyQueriesResult.isEmpty)
        #expect(recorder.count == 0)

        let quota = try await client.currentQuotaStatus()
        #expect(quota.totalUnitsUsed == 0)
        #expect(quota.searchUnitsUsed == 0)
    }

    @Test("discoverVideos caches for 48 hours, expires after 48 hours, and avoids overwriting discoveryThemeId on subscribed videos")
    func discoverVideosCachingExpiryAndTagging() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let techTheme = TestFixtures.theme(
            id: "theme-tech",
            channelNumber: 2,
            name: "Tech & Hardware",
            discoveryQueries: ["  Swift Concurrency  "]
        )
        try await store.upsertTheme(techTheme)

        // Subscribed channel with one pre-existing video and one un-enriched video.
        try await store.upsertChannel(TestFixtures.channel(id: "UC_SUB", title: "Subscribed Creator", isSubscribed: true))
        let existingSubVideo = TestFixtures.video(
            id: "vid_sub_existing",
            channelId: "UC_SUB",
            title: "Already Stored Sub Video",
            rawDurationSec: 600,
            discoveryThemeId: nil
        )
        try await store.upsertVideo(existingSubVideo)

        let searchCallNumber = RequestRecorder()
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            let query = queryDictionary(for: request)

            if url.path.hasSuffix("/search") {
                searchCallNumber.record(request)
                #expect(query["part"] == "snippet")
                #expect(query["type"] == "video")
                #expect(query["videoEmbeddable"] == nil)
                #expect(query["maxResults"] == "50")
                #expect(query["q"] == "Swift Concurrency")

                if searchCallNumber.count == 1 {
                    return try makeJSONResponse(url: url, jsonObject: [
                        "items": [
                            ["id": ["kind": "youtube#video", "videoId": "vid_sub_existing"]],
                            ["id": ["kind": "youtube#video", "videoId": "vid_sub_new"]],
                            ["id": ["kind": "youtube#video", "videoId": "vid_disc_1"]]
                        ]
                    ])
                } else {
                    return try makeJSONResponse(url: url, jsonObject: [
                        "items": [
                            ["id": ["kind": "youtube#video", "videoId": "vid_disc_2"]]
                        ]
                    ])
                }
            } else if url.path.hasSuffix("/videos") {
                let ids = (query["id"] ?? "").split(separator: ",").map(String.init)
                let items: [[String: Any]] = ids.map { vid in
                    let isSub = (vid == "vid_sub_new" || vid == "vid_sub_existing")
                    return makeVideoItemJSON(
                        id: vid,
                        channelId: isSub ? "UC_SUB" : "UC_DISC_\(vid)",
                        channelTitle: isSub ? "Subscribed Creator" : "Discovered Creator \(vid)",
                        title: "Enriched \(vid)",
                        duration: "PT14M",
                        viewCount: "25000"
                    )
                }
                return try makeJSONResponse(url: url, jsonObject: ["items": items])
            } else {
                throw DomainError.networkError("Unexpected path: \(url.path)")
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        // 1. Initial call: cache miss -> 100 search units + 1 videos.list unit.
        let firstResults = try await client.discoverVideos(forTheme: techTheme, preferSubscribedRatio: 0.8)
        #expect(firstResults.map(\.videoId) == ["vid_sub_existing", "vid_sub_new", "vid_disc_1"])
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 1)
        #expect(recorder.requests(matchingPathSuffix: "/videos").count == 1)

        let quotaAfterFirst = try await client.currentQuotaStatus()
        #expect(quotaAfterFirst.searchUnitsUsed == 100)
        #expect(quotaAfterFirst.totalUnitsUsed == 101)

        let cacheEntry = try #require(await store.fetchDiscoveryCache(queryKey: "theme-tech::swift concurrency"))
        #expect(cacheEntry.themeId == "theme-tech")
        #expect(cacheEntry.videoIds == ["vid_sub_existing", "vid_sub_new", "vid_disc_1"])
        #expect(cacheEntry.cachedAt == Self.fixedTimestamp)

        // Verify discoveryThemeId tagging rules.
        let persistedDisc1 = try #require(await store.fetchVideo(id: "vid_disc_1"))
        #expect(persistedDisc1.discoveryThemeId == "theme-tech")

        let persistedSubExisting = try #require(await store.fetchVideo(id: "vid_sub_existing"))
        #expect(persistedSubExisting.discoveryThemeId == nil)

        let persistedSubNew = try #require(await store.fetchVideo(id: "vid_sub_new"))
        #expect(persistedSubNew.discoveryThemeId == nil)

        // 2. Just before 48h expiry: cache hit -> zero search calls, zero additional quota.
        clock.advance(by: ConfigConstants.discoveryCacheTTLSec - 1)
        let cachedResults = try await client.discoverVideos(forTheme: techTheme, preferSubscribedRatio: 0.8)
        #expect(cachedResults.map(\.videoId) == ["vid_sub_existing", "vid_sub_new", "vid_disc_1"])
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 1)
        #expect(recorder.requests(matchingPathSuffix: "/videos").count == 1)

        let quotaAfterHit = try await client.currentQuotaStatus()
        #expect(quotaAfterHit.searchUnitsUsed == 0) // New UTC day (2 days later), still 0 spent today!
        #expect(quotaAfterHit.totalUnitsUsed == 0)

        // 3. Exactly 48h elapsed: cache expired -> calls /search and enriches newly discovered video.
        clock.advance(by: 1)
        let expiredResults = try await client.discoverVideos(forTheme: techTheme, preferSubscribedRatio: 0.8)
        #expect(expiredResults.map(\.videoId) == ["vid_disc_2"])
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 2)
        #expect(recorder.requests(matchingPathSuffix: "/videos").count == 2)

        let persistedDisc2 = try #require(await store.fetchVideo(id: "vid_disc_2"))
        #expect(persistedDisc2.discoveryThemeId == "theme-tech")

        let quotaAfterExpiry = try await client.currentQuotaStatus()
        #expect(quotaAfterExpiry.searchUnitsUsed == 100)
        #expect(quotaAfterExpiry.totalUnitsUsed == 101)
    }

    @Test("discoverVideos enforces hard 3000-unit daily search ceiling and resets at midnight Pacific Time (America/Los_Angeles)")
    func discoverVideosEnforcesDailySearchCeilingAndResetsNextPacificDay() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp) // 2025-12-16T12:00:00Z (04:00 PST)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            if url.path.hasSuffix("/search") {
                return try makeJSONResponse(url: url, jsonObject: ["items": []])
            } else if url.path.hasSuffix("/videos") {
                return try makeJSONResponse(url: url, jsonObject: [
                    "items": [
                        makeVideoItemJSON(id: "vid_after_cap", channelId: "UC_OK", duration: "PT5M")
                    ]
                ])
            }
            throw DomainError.networkError("Unexpected endpoint: \(url.path)")
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        // 30 distinct queries consume exactly 3000 search units (the hard daily ceiling).
        let thirtyQueries = (1...30).map { "topic query \($0)" }
        let theme30 = TestFixtures.theme(id: "theme-bulk", discoveryQueries: thirtyQueries)
        _ = try await client.discoverVideos(forTheme: theme30, preferSubscribedRatio: 0.5)

        let statusAtCeiling = try await client.currentQuotaStatus()
        #expect(statusAtCeiling.searchUnitsUsed == ConfigConstants.maxDailySearchQuotaUnits)
        #expect(statusAtCeiling.totalUnitsUsed == ConfigConstants.maxDailySearchQuotaUnits)
        #expect(statusAtCeiling.remainingSearchUnits == 0)
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 30)

        // 31st search query must throw DomainError.quotaExceeded with zero network request.
        let theme31 = TestFixtures.theme(id: "theme-over", channelNumber: 9, discoveryQueries: ["topic query 31"])
        do {
            _ = try await client.discoverVideos(forTheme: theme31, preferSubscribedRatio: 0.5)
            Issue.record("Expected DomainError.quotaExceeded on 31st daily search query")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "search.list", remaining: 0))
        }
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 30)

        // Non-search calls (videos.list) still succeed while totalUnitsUsed < 10_000.
        let enriched = try await client.enrichVideos(videoIds: ["vid_after_cap"])
        #expect(enriched.count == 1)
        let statusAfterVideo = try await client.currentQuotaStatus()
        #expect(statusAfterVideo.totalUnitsUsed == 3_001)
        #expect(statusAfterVideo.searchUnitsUsed == 3_000)

        // Advance across UTC midnight to 2025-12-17T01:00:00Z (17:00 PST on 2025-12-16):
        // Quota MUST NOT reset yet in Pacific Time!
        clock.advance(by: 13 * 3_600)
        let stillSamePTDayStatus = try await client.currentQuotaStatus()
        #expect(stillSamePTDayStatus.dateKey == "2025-12-16")
        #expect(stillSamePTDayStatus.searchUnitsUsed == 3_000)
        do {
            _ = try await client.discoverVideos(forTheme: theme31, preferSubscribedRatio: 0.5)
            Issue.record("Expected quotaExceeded before midnight Pacific Time")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "search.list", remaining: 0))
        }
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 30)

        // Advance 7 more hours to 2025-12-17T08:00:00Z (00:00 PST on 2025-12-17):
        // Fresh Pacific Time quota ledger allows search again.
        clock.advance(by: 7 * 3_600)
        _ = try await client.discoverVideos(forTheme: theme31, preferSubscribedRatio: 0.5)
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 31)

        let nextDayStatus = try await client.currentQuotaStatus()
        #expect(nextDayStatus.dateKey == "2025-12-17")
        #expect(nextDayStatus.searchUnitsUsed == 100)
        #expect(nextDayStatus.totalUnitsUsed == 100)
    }

    @Test("Enforces 10_000-unit daily total quota ceiling across search, videos, and subscriptions")
    func enforcesDailyTotalQuotaCeiling() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        // Seed 9_999 total units used today (0 search units).
        _ = try await store.recordQuotaUsage(dateKey: "2025-12-16", units: 9_999, isSearch: false)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            return try makeJSONResponse(url: url, jsonObject: [
                "items": [
                    makeVideoItemJSON(id: "vid_last_unit", channelId: "UC_LAST", duration: "PT8M")
                ]
            ])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        // search.list needs 100 units, only 1 total unit remains -> throws quotaExceeded(remaining: 1).
        let theme = TestFixtures.theme(id: "theme-cap", discoveryQueries: ["quantum computing"])
        do {
            _ = try await client.discoverVideos(forTheme: theme, preferSubscribedRatio: 0.2)
            Issue.record("Expected DomainError.quotaExceeded when total quota has only 1 unit remaining")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "search.list", remaining: 1))
        }
        #expect(recorder.count == 0)

        // videos.list needs 1 unit -> succeeds and reaches exact 10_000 ceiling.
        let enriched = try await client.enrichVideos(videoIds: ["vid_last_unit"])
        #expect(enriched.count == 1)
        #expect(recorder.count == 1)

        let statusAtTotalCap = try await client.currentQuotaStatus()
        #expect(statusAtTotalCap.totalUnitsUsed == ConfigConstants.maxDailyTotalQuotaUnits)
        #expect(statusAtTotalCap.remainingTotalUnits == 0)

        // subscriptions.list needs 1 unit -> blocked with 0 remaining and zero network calls.
        do {
            _ = try await client.syncSubscriptions()
            Issue.record("Expected DomainError.quotaExceeded for subscriptions.list at 10_000 total units")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "subscriptions.list", remaining: 0))
        }

        // Another videos.list -> blocked with 0 remaining and zero network calls.
        do {
            _ = try await client.enrichVideos(videoIds: ["vid_over_cap"])
            Issue.record("Expected DomainError.quotaExceeded for videos.list at 10_000 total units")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "videos.list", remaining: 0))
        }
        #expect(recorder.count == 1)
    }

    // MARK: - HTTP & Auth Error Handling

    @Test("Maps HTTP 401, remote 403 quotaExceeded, and HTTP 500 to DomainError without charging local quota")
    func mapsHTTPErrorsWithoutChargingQuota() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            switch recorder.count {
            case 1:
                return try makeJSONResponse(url: url, statusCode: 401, jsonObject: [
                    "error": ["code": 401, "message": "Invalid Credentials"]
                ])
            case 2:
                return try makeJSONResponse(url: url, statusCode: 500, jsonObject: [
                    "error": ["code": 500, "message": "Backend Error"]
                ])
            default:
                return try makeJSONResponse(url: url, statusCode: 403, jsonObject: [
                    "error": [
                        "code": 403,
                        "message": "Quota exceeded",
                        "errors": [["reason": "quotaExceeded", "domain": "youtube.quota"]]
                    ]
                ])
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        // 1. 401 -> authenticationFailed (no duplicate request when token doesn't change)
        do {
            _ = try await client.syncSubscriptions()
            Issue.record("Expected authenticationFailed on HTTP 401")
        } catch let error as DomainError {
            guard case .authenticationFailed = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }

        // 2. 500 -> networkError
        do {
            _ = try await client.enrichVideos(videoIds: ["v1"])
            Issue.record("Expected networkError on HTTP 500")
        } catch let error as DomainError {
            guard case .networkError = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }

        // 3. 403 with quotaExceeded reason -> quotaExceeded
        do {
            _ = try await client.enrichVideos(videoIds: ["v1"])
            Issue.record("Expected quotaExceeded on HTTP 403 quotaExceeded")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "videos.list", remaining: 0))
        }

        // HTTP 500 reached Google's endpoint (1 unit billed), while 401 and 403 quotaExceeded did not bill local quota.
        let quota = try await client.currentQuotaStatus()
        #expect(quota.totalUnitsUsed == 1)
        #expect(quota.searchUnitsUsed == 0)
    }

    @Test("enrichVideos recomputes medianViews across both pre-existing and newly enriched videos")
    func enrichVideosRecomputesMedianIncludingExistingVideos() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()

        try await store.upsertChannel(TestFixtures.channel(id: "UC_MED", title: "Median Creator", medianViews: 0))
        try await store.upsertVideos([
            TestFixtures.video(id: "old_1", channelId: "UC_MED", viewCount: 100),
            TestFixtures.video(id: "old_2", channelId: "UC_MED", viewCount: 500)
        ])

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            return try makeJSONResponse(url: url, jsonObject: [
                "items": [
                    makeVideoItemJSON(id: "new_1", channelId: "UC_MED", viewCount: "1500"),
                    makeVideoItemJSON(id: "new_2", channelId: "UC_MED", viewCount: "10000")
                ]
            ])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        _ = try await client.enrichVideos(videoIds: ["new_1", "new_2"])

        // Combined stored view counts: [100, 500, 1_500, 10_000] -> median = (500 + 1_500) / 2 = 1_000.
        let updatedChannel = try #require(await store.fetchChannel(id: "UC_MED"))
        #expect(updatedChannel.medianViews == 1_000)
    }

    @Test("discoverVideos enriches missing videos from a fresh discovery_cache hit without spending search quota")
    func discoverVideosCacheHitEnrichesMissingVideosWithoutSearchQuota() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let theme = TestFixtures.theme(id: "theme-rust", channelNumber: 5, name: "Rust", discoveryQueries: ["Rust Async"])
        try await store.upsertTheme(theme)
        try await store.saveDiscoveryCache(DiscoveryCacheEntry(
            queryKey: "theme-rust::rust async",
            themeId: "theme-rust",
            videoIds: ["vid_cached_1", "vid_cached_2"],
            cachedAt: Self.fixedTimestamp - 3_600
        ))

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            if url.path.hasSuffix("/search") {
                throw DomainError.networkError("search.list must not be called on cache hit")
            }
            return try makeJSONResponse(url: url, jsonObject: [
                "items": [
                    makeVideoItemJSON(id: "vid_cached_1", channelId: "UC_RUST_1", duration: "PT20M", viewCount: "12000"),
                    makeVideoItemJSON(id: "vid_cached_2", channelId: "UC_RUST_2", duration: "PT15M", viewCount: "34000")
                ]
            ])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        let discovered = try await client.discoverVideos(forTheme: theme, preferSubscribedRatio: 0.6)
        #expect(discovered.map(\.videoId) == ["vid_cached_1", "vid_cached_2"])
        let allTagged = discovered.allSatisfy { $0.discoveryThemeId == "theme-rust" }
        #expect(allTagged)
        #expect(recorder.requests(matchingPathSuffix: "/search").count == 0)
        #expect(recorder.requests(matchingPathSuffix: "/videos").count == 1)

        let quota = try await client.currentQuotaStatus()
        #expect(quota.searchUnitsUsed == 0)
        #expect(quota.totalUnitsUsed == 1)
    }

    @Test("Throws DomainError.decodingError when YouTube API returns malformed JSON")
    func throwsDecodingErrorOnMalformedJSON() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data("not valid json".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        do {
            _ = try await client.syncSubscriptions()
            Issue.record("Expected DomainError.decodingError on malformed JSON")
        } catch let error as DomainError {
            guard case .decodingError = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }
    }

    @Test("enrichUncachedVideos reuses locally stored SQLite videos at 0 API quota and fetches only missing IDs")
    func enrichUncachedVideosSkipsStoredVideosToSaveQuota() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let ch = TestFixtures.channel(id: "UC_CACHED", title: "Cached Creator", isSubscribed: true)
        try await store.upsertChannel(ch)
        let cachedVideo = TestFixtures.video(
            id: "vid_already_stored",
            channelId: ch.channelId,
            title: "Already In SQLite",
            rawDurationSec: 900,
            fetchedAt: Self.fixedTimestamp - 3600
        )
        try await store.upsertVideo(cachedVideo)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            let body = """
            {
              "items": [
                {
                  "id": "vid_brand_new",
                  "snippet": {
                    "channelId": "UC_CACHED",
                    "channelTitle": "Cached Creator",
                    "title": "Brand New Upload",
                    "publishedAt": "2026-12-16T10:00:00Z",
                    "categoryId": "28"
                  },
                  "contentDetails": { "duration": "PT12M30S" },
                  "statistics": { "viewCount": "50000", "likeCount": "2500" }
                }
              ]
            }
            """
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(body.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(
            auth: auth,
            store: store,
            session: session,
            clock: clock,
            baseURL: Self.testBaseURL
        )

        // First call: 1 already cached + 1 brand new -> sends ONLY vid_brand_new (1 quota unit)
        let first = try await client.enrichUncachedVideos(videoIds: ["vid_already_stored", "vid_brand_new"])
        #expect(first.cached.map(\.videoId) == ["vid_already_stored"])
        #expect(first.newlyFetched.map(\.videoId) == ["vid_brand_new"])
        #expect(recorder.requests(matchingPathSuffix: "/videos").count == 1)
        let sentIds = URLComponents(url: try #require(recorder.requests(matchingPathSuffix: "/videos").first?.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "id" })?.value
        #expect(sentIds == "vid_brand_new")

        // Second call with BOTH IDs: 0 HTTP requests, 0 additional quota!
        let second = try await client.enrichUncachedVideos(videoIds: ["vid_already_stored", "vid_brand_new"])
        #expect(second.cached.count == 2)
        #expect(second.newlyFetched.isEmpty)
        #expect(recorder.requests(matchingPathSuffix: "/videos").count == 1)
        let quota = try await client.currentQuotaStatus()
        #expect(quota.totalUnitsUsed == 1)
    }

    // MARK: - Audit Regression Tests (#61, #62, #63, #64)

    @Test("Sets explicit 20s request timeout on constructed requests and default URLSession")
    func setsExplicitRequestTimeout() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        #expect(YouTubeDataAPIClient.defaultURLSession.configuration.timeoutIntervalForRequest == 20)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            return try makeJSONResponse(url: url, jsonObject: ["items": []])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)
        _ = try await client.syncSubscriptions()

        let request = try #require(recorder.requests.first)
        #expect(request.timeoutInterval == 20)
    }

    @Test("enrichVideos persists paid 50-ID batches incrementally before a later batch fails")
    func enrichVideosPersistsPaidBatchesBeforeLaterBatchFailure() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let ids = (1...120).map { String(format: "inc_%03d", $0) }
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            // Fail batch 3 with HTTP 500 after batches 1 and 2 succeed.
            if recorder.count == 3 {
                return try makeJSONResponse(url: url, statusCode: 500, jsonObject: [
                    "error": ["code": 500, "message": "Transient failure on batch 3"]
                ])
            }
            let requestedIds = (queryDictionary(for: request)["id"] ?? "").split(separator: ",").map(String.init)
            let items = requestedIds.map { vid in
                makeVideoItemJSON(id: vid, channelId: "UC_INC", channelTitle: "Incremental Creator", duration: "PT10M", viewCount: "10000")
            }
            return try makeJSONResponse(url: url, jsonObject: ["items": items])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)

        do {
            _ = try await client.enrichVideos(videoIds: ids)
            Issue.record("Expected batch 3 HTTP 500 to throw")
        } catch let error as DomainError {
            guard case .networkError = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }

        // Paid batches 1 and 2 (100 videos) MUST already be persisted in SQLite!
        let persisted = try await store.fetchVideos(ids: ids)
        #expect(persisted.count == 100)
        #expect(try await store.fetchChannel(id: "UC_INC")?.medianViews == 10_000)

        // Follow-up enrichUncachedVideos should only request the remaining 20 IDs.
        let followUp = try await client.enrichUncachedVideos(videoIds: ids)
        #expect(followUp.cached.count == 100)
        #expect(followUp.newlyFetched.count == 20)
        let fourthRequestIds = (queryDictionary(for: try #require(recorder.requests.last))["id"] ?? "")
            .split(separator: ",")
            .map(String.init)
        #expect(fourthRequestIds.count == 20)
    }

    @Test("Omitted deleted/private video IDs and 0s non-live items are tombstoned unavailable so refreshes spend 0 quota")
    func omittedAndZeroSecondVideosAreTombstonedToPreventQuotaDrain() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            // Return only vid_ok (valid) and vid_zero (0s non-live); omit vid_deleted completely.
            let items: [[String: Any]] = [
                makeVideoItemJSON(id: "vid_ok", channelId: "UC_LIVE", duration: "PT8M", viewCount: "5000"),
                makeVideoItemJSON(id: "vid_zero", channelId: "UC_LIVE", duration: "PT0S", viewCount: "0", liveBroadcastContent: "none")
            ]
            return try makeJSONResponse(url: url, jsonObject: ["items": items])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)
        let first = try await client.enrichUncachedVideos(videoIds: ["vid_ok", "vid_deleted", "vid_zero"])
        #expect(recorder.count == 1)
        #expect(first.newlyFetched.map(\.videoId) == ["vid_ok", "vid_zero"])

        let deletedRow = try #require(await store.fetchVideo(id: "vid_deleted"))
        #expect(deletedRow.isUnavailable == true)
        let zeroRow = try #require(await store.fetchVideo(id: "vid_zero"))
        #expect(zeroRow.isUnavailable == true)

        // Second refresh with the exact same IDs must perform ZERO HTTP requests and spend 0 additional quota!
        let second = try await client.enrichUncachedVideos(videoIds: ["vid_ok", "vid_deleted", "vid_zero"])
        #expect(recorder.count == 1)
        #expect(second.cached.map(\.videoId) == ["vid_ok"])
        #expect(second.newlyFetched.isEmpty)
        #expect(try await client.currentQuotaStatus().totalUnitsUsed == 1)
    }

    @Test("HTTP 401 triggers a single forced token refresh retry and succeeds with fresh token (or fails once without looping)")
    func http401ForcedTokenRefreshRetriesOnce() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = ForceRefreshStubAuthProvider(initialToken: "stale-token", refreshedToken: "fresh-token")
        let recorder = RequestRecorder()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" {
                return try makeJSONResponse(url: url, jsonObject: [
                    "items": [
                        makeVideoItemJSON(id: "vid_401_ok", channelId: "UC_AUTH", duration: "PT6M")
                    ]
                ])
            }
            return try makeJSONResponse(url: url, statusCode: 401, jsonObject: [
                "error": ["code": 401, "message": "Invalid Credentials"]
            ])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)
        let videos = try await client.enrichVideos(videoIds: ["vid_401_ok"])
        #expect(videos.map(\.videoId) == ["vid_401_ok"])
        #expect(recorder.count == 2)
        #expect(await auth.forceRefreshCallCount == 1)
        #expect(try await client.currentQuotaStatus().totalUnitsUsed == 1)

        // Now verify persistent 401 retries at most once and throws authenticationFailed without charging quota.
        let persistentAuth = ForceRefreshStubAuthProvider(initialToken: "tok-1", refreshedToken: "tok-2")
        let persistentRecorder = RequestRecorder()
        let (failSession, failSessionId) = MockURLProtocol.makeSession { request in
            persistentRecorder.record(request)
            let url = try #require(request.url)
            return try makeJSONResponse(url: url, statusCode: 401, jsonObject: [
                "error": ["code": 401, "message": "Revoked"]
            ])
        }
        defer { MockURLProtocol.unregister(sessionId: failSessionId) }

        let failingClient = YouTubeDataAPIClient(auth: persistentAuth, store: store, session: failSession, clock: clock, baseURL: Self.testBaseURL)
        do {
            _ = try await failingClient.syncSubscriptions()
            Issue.record("Expected authenticationFailed after retry also returns 401")
        } catch let error as DomainError {
            guard case .authenticationFailed = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }
        #expect(persistentRecorder.count == 2)
        #expect(await persistentAuth.forceRefreshCallCount == 1)
        #expect(try await failingClient.currentQuotaStatus().totalUnitsUsed == 1)
    }

    @Test("HTTP 429 and 403 quotaExceeded engage circuit-breaker cooldowns that fast-fail without network calls and recover after expiry")
    func http429AndQuotaExceededCircuitBreakers() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            switch recorder.count {
            case 1:
                return try makeJSONResponse(
                    url: url,
                    statusCode: 429,
                    headers: ["Retry-After": "45"],
                    jsonObject: ["error": ["code": 429, "message": "Too Many Requests"]]
                )
            case 2:
                return try makeJSONResponse(url: url, statusCode: 403, jsonObject: [
                    "error": [
                        "code": 403,
                        "message": "Daily quota exceeded",
                        "errors": [["reason": "quotaExceeded", "domain": "youtube.quota"]]
                    ]
                ])
            default:
                return try makeJSONResponse(url: url, jsonObject: ["items": []])
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)

        // 1. First request hits 429 Retry-After: 45.
        do {
            _ = try await client.syncSubscriptions()
            Issue.record("Expected networkError on HTTP 429")
        } catch let error as DomainError {
            guard case .networkError(let msg) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(msg.contains("429"))
        }
        #expect(recorder.count == 1)

        // 2. Call during 45s cooldown must fast-fail with ZERO network traffic.
        clock.advance(by: 20)
        do {
            _ = try await client.syncSubscriptions()
            Issue.record("Expected rate-limit circuit breaker to fast-fail")
        } catch let error as DomainError {
            guard case .networkError = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }
        #expect(recorder.count == 1)

        // 3. After cooldown elapses, request hits server and receives 403 quotaExceeded.
        clock.advance(by: 30)
        do {
            _ = try await client.syncSubscriptions()
            Issue.record("Expected quotaExceeded on HTTP 403 quotaExceeded")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "subscriptions.list", remaining: 0))
        }
        #expect(recorder.count == 2)

        // 4. Subsequent call during remote-quota cooldown must fast-fail with ZERO network calls.
        clock.advance(by: 60)
        do {
            _ = try await client.enrichVideos(videoIds: ["v_blocked"])
            Issue.record("Expected remote-quota circuit breaker to fast-fail")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "videos.list", remaining: 0))
        }
        #expect(recorder.count == 2)

        // 5. Still paused after 15 minutes (daily quota only resets at midnight Pacific Time).
        clock.advance(by: YouTubeDataAPIClient.defaultRemoteQuotaCooldownSec)
        do {
            _ = try await client.syncSubscriptions()
            Issue.record("Expected remote-quota circuit breaker to stay active until Pacific midnight")
        } catch let error as DomainError {
            #expect(error == .quotaExceeded(operation: "subscriptions.list", remaining: 0))
        }
        #expect(recorder.count == 2)

        // 6. After midnight Pacific Time passes, circuit breaker clears and requests succeed again.
        clock.advance(by: 24 * 3600)
        let synced = try await client.syncSubscriptions()
        #expect(synced.isEmpty)
        #expect(recorder.count == 3)
    }

    @Test("Serialized quota gate prevents double-counting race across concurrent requests near daily ceiling")
    func serializedQuotaGatePreventsConcurrentDoubleCounting() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()

        // Seed 9_995 total units used today (exact room for 5 single-unit requests).
        _ = try await store.recordQuotaUsage(dateKey: "2025-12-16", units: 9_995, isSearch: false)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            return try makeJSONResponse(url: url, jsonObject: ["items": []])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)

        // Launch 7 concurrent 1-unit requests; exactly 5 must succeed and 2 must throw quotaExceeded.
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<7 {
                group.addTask {
                    do {
                        _ = try await client.syncSubscriptions()
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var outcomes: [Bool] = []
            for await ok in group {
                outcomes.append(ok)
            }
            return outcomes
        }

        let succeededCount = results.filter { $0 }.count
        let failedCount = results.filter { !$0 }.count
        #expect(succeededCount == 5)
        #expect(failedCount == 2)
        let finalStatus = try await client.currentQuotaStatus()
        #expect(finalStatus.totalUnitsUsed == ConfigConstants.maxDailyTotalQuotaUnits)
    }

    @Test("Live/upcoming recheck TTL transitions finished premieres to VOD, preserves RFC 3986 '+' encoding, and never clobbers channel state")
    func liveRecheckTTLPlusEncodingAndNonClobberingEnrichment() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        // Pre-seed a subscribed channel and a live/upcoming video fetched at `fixedTimestamp`.
        try await store.upsertChannel(TestFixtures.channel(id: "UC_PREM", title: "Premiere Creator", isSubscribed: true))
        try await store.upsertVideo(Video(
            videoId: "vid_prem_01",
            channelId: "UC_PREM",
            title: "Upcoming Premiere",
            publishedAt: Self.fixedTimestamp - 600,
            rawDurationSec: 0,
            effectiveDurationSec: 0,
            isLiveOrUpcoming: true,
            isUnavailable: false,
            fetchedAt: Self.fixedTimestamp
        ))

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            if url.path.hasSuffix("/search") {
                return try makeJSONResponse(url: url, jsonObject: ["items": []])
            }
            return try makeJSONResponse(url: url, jsonObject: [
                "items": [[
                    "id": "vid_prem_01",
                    "snippet": [
                        "channelId": "UC_PREM",
                        "channelTitle": "Premiere Creator",
                        "title": "Finished Premiere VOD",
                        "publishedAt": "2025-12-16T00:00:00Z",
                        "liveBroadcastContent": "none"
                    ],
                    "contentDetails": ["duration": "PT12M30S"],
                    "statistics": ["viewCount": "42000", "likeCount": "1500"]
                ]]
            ])
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)

        // Within live TTL (< 1800s): cached, zero network calls.
        clock.advance(by: 600)
        let withinTTL = try await client.enrichUncachedVideos(videoIds: ["vid_prem_01"])
        #expect(withinTTL.cached.count == 1)
        #expect(withinTTL.newlyFetched.isEmpty)
        #expect(recorder.count == 0)

        // Past live TTL (>= 1800s): re-queried and transitions cleanly into playable VOD!
        clock.advance(by: YouTubeDataAPIClient.liveOrUpcomingRecheckTTLSec)
        let pastTTL = try await client.enrichUncachedVideos(videoIds: ["vid_prem_01"])
        #expect(pastTTL.newlyFetched.count == 1)
        #expect(pastTTL.newlyFetched.first?.rawDurationSec == 750)
        #expect(pastTTL.newlyFetched.first?.isLiveOrUpcoming == false)
        #expect(pastTTL.newlyFetched.first?.isUnavailable == false)
        #expect(try await store.fetchChannel(id: "UC_PREM")?.isSubscribed == true)

        // Search query with '+' must encode '+' as %2B in raw URL query string.
        let theme = TestFixtures.theme(id: "t_cpp", channelNumber: 5, name: "C++", discoveryQueries: ["C++ tutorial"])
        _ = try await client.discoverVideos(forTheme: theme, preferSubscribedRatio: 0.5)
        let searchReq = try #require(recorder.requests.last)
        #expect(searchReq.url?.query?.contains("q=C%2B%2B%20tutorial") == true)
    }

    // MARK: - Deeper Back-Catalog Uploads & Fresh Paginated Discovery

    @Test("uploadsPlaylistId maps UC channel IDs to UU uploads playlists and rejects invalid IDs")
    func uploadsPlaylistIdMapping() {
        #expect(YouTubeDataAPIClient.uploadsPlaylistId(forChannelId: "UC1234567890") == "UU1234567890")
        #expect(YouTubeDataAPIClient.uploadsPlaylistId(forChannelId: "  UCabc  ") == "UUabc")
        #expect(YouTubeDataAPIClient.uploadsPlaylistId(forChannelId: "UC") == nil)
        #expect(YouTubeDataAPIClient.uploadsPlaylistId(forChannelId: "PL12345") == nil)
        #expect(YouTubeDataAPIClient.uploadsPlaylistId(forChannelId: "") == nil)
    }

    @Test("fetchDeeperUploads paginates with persisted cursors, tracks 1 unit per call, and skips HTTP 404 channels")
    func fetchDeeperUploadsPaginationAnd404() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let chGood = TestFixtures.channel(id: "UC_DEEP_1", title: "Deep Creator", isSubscribed: true)
        let chMissing = TestFixtures.channel(id: "UC_DEEP_404", title: "Missing Playlist", isSubscribed: true)
        try await store.upsertChannels([chGood, chMissing])

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            let query = queryDictionary(for: request)
            if url.path.hasSuffix("/playlistItems") {
                let playlistId = query["playlistId"] ?? ""
                if playlistId == "UU_DEEP_404" {
                    return try makeJSONResponse(url: url, statusCode: 404, jsonObject: [
                        "error": ["code": 404, "message": "Playlist not found"]
                    ])
                }
                if query["pageToken"] == nil {
                    return try makeJSONResponse(url: url, jsonObject: [
                        "nextPageToken": "page_2_tok",
                        "items": [
                            ["contentDetails": ["videoId": "deep_v1"]],
                            ["contentDetails": ["videoId": "deep_v2"]]
                        ]
                    ])
                }
                return try makeJSONResponse(url: url, jsonObject: [
                    "items": [
                        ["contentDetails": ["videoId": "deep_v3"]]
                    ]
                ])
            } else if url.path.hasSuffix("/videos") {
                let ids = (query["id"] ?? "").split(separator: ",").map(String.init)
                let items = ids.map { vid in
                    makeVideoItemJSON(id: vid, channelId: "UC_DEEP_1", channelTitle: "Deep Creator", duration: "PT15M", viewCount: "12000")
                }
                return try makeJSONResponse(url: url, jsonObject: ["items": items])
            }
            throw DomainError.networkError("Unexpected path: \(url.path)")
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)

        // First call fetches page 1 for UC_DEEP_1 (gets nextPageToken) and skips UC_DEEP_404 gracefully
        let pass1 = try await client.fetchDeeperUploads(forChannels: [chGood, chMissing], maxChannels: 10)
        #expect(pass1.channelsFetched == 1)
        #expect(pass1.newlyFetched.map(\.videoId) == ["deep_v1", "deep_v2"])

        // Second call resumes page 2 for UC_DEEP_1 using persisted pageToken and skips exhausted UC_DEEP_404
        clock.advance(by: 60)
        let pass2 = try await client.fetchDeeperUploads(forChannels: [chGood, chMissing], maxChannels: 10)
        #expect(pass2.channelsFetched == 1)
        #expect(pass2.newlyFetched.map(\.videoId) == ["deep_v3"])

        let playlistCalls = recorder.requests(matchingPathSuffix: "/playlistItems")
        #expect(playlistCalls.count == 3)
        let lastQuery = queryDictionary(for: try #require(playlistCalls.last))
        #expect(lastQuery["playlistId"] == "UU_DEEP_1")
        #expect(lastQuery["pageToken"] == "page_2_tok")

        // Quota: 3 reached playlistItems.list calls (including HTTP 404, which YouTube charges 1 unit for) + 2 videos.list = 5 units total
        let quota = try await client.currentQuotaStatus()
        #expect(quota.totalUnitsUsed == 5)
    }

    @Test("discoverVideos with forceRefresh bypasses 48h cache, advances pageToken, rotates order, and tags discoveryThemeId")
    func discoverVideosForceRefreshPaginatesAndRotatesOrder() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.fixedTimestamp)
        let auth = StubAuthProvider()
        let recorder = RequestRecorder()

        let theme = TestFixtures.theme(id: "t_fresh_disc", channelNumber: 6, name: "Fresh", discoveryQueries: ["space documentary"])
        try await store.upsertTheme(theme)
        try await store.saveDiscoveryCache(DiscoveryCacheEntry(
            queryKey: "t_fresh_disc::space documentary",
            themeId: theme.themeId,
            videoIds: ["old_cached_vid"],
            cachedAt: Self.fixedTimestamp
        ))

        let searchCallRecorder = RequestRecorder()
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            recorder.record(request)
            let url = try #require(request.url)
            let query = queryDictionary(for: request)
            if url.path.hasSuffix("/search") {
                searchCallRecorder.record(request)
                switch searchCallRecorder.count {
                case 1:
                    return try makeJSONResponse(url: url, jsonObject: [
                        "nextPageToken": "disc_p2",
                        "items": [["id": ["kind": "youtube#video", "videoId": "fresh_1"]]]
                    ])
                case 2:
                    return try makeJSONResponse(url: url, jsonObject: [
                        "items": [["id": ["kind": "youtube#video", "videoId": "fresh_2"]]]
                    ])
                default:
                    return try makeJSONResponse(url: url, jsonObject: [
                        "items": [["id": ["kind": "youtube#video", "videoId": "fresh_3"]]]
                    ])
                }
            } else if url.path.hasSuffix("/videos") {
                let ids = (query["id"] ?? "").split(separator: ",").map(String.init)
                let items = ids.map { vid in
                    makeVideoItemJSON(id: vid, channelId: "UC_DISC_\(vid)", duration: "PT25M", viewCount: "50000")
                }
                return try makeJSONResponse(url: url, jsonObject: ["items": items])
            }
            throw DomainError.networkError("Unexpected path: \(url.path)")
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = YouTubeDataAPIClient(auth: auth, store: store, session: session, clock: clock, baseURL: Self.testBaseURL)

        let r1 = try await client.discoverVideos(forTheme: theme, preferSubscribedRatio: 0.5, forceRefresh: true)
        #expect(r1.map(\.videoId) == ["fresh_1"])
        #expect(r1.first?.discoveryThemeId == theme.themeId)

        let r2 = try await client.discoverVideos(forTheme: theme, preferSubscribedRatio: 0.5, forceRefresh: true)
        #expect(r2.map(\.videoId) == ["fresh_2"])

        let r3 = try await client.discoverVideos(forTheme: theme, preferSubscribedRatio: 0.5, forceRefresh: true)
        #expect(r3.map(\.videoId) == ["fresh_3"])

        let searchReqs = recorder.requests(matchingPathSuffix: "/search")
        #expect(searchReqs.count == 3)
        let q1 = queryDictionary(for: searchReqs[0])
        let q2 = queryDictionary(for: searchReqs[1])
        let q3 = queryDictionary(for: searchReqs[2])
        #expect(q1["order"] == "relevance")
        #expect(q1["pageToken"] == nil)
        #expect(q2["order"] == "relevance")
        #expect(q2["pageToken"] == "disc_p2")
        #expect(q3["order"] == "date")
        #expect(q3["pageToken"] == nil)
    }
}
