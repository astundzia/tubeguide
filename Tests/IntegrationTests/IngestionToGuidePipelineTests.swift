import Foundation
import Testing
import TubeGuideAuth
import TubeGuideDomain
import TubeGuideIngestionAPI
import TubeGuideIngestionRSS
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTestSupport

@Suite("Workflow 1: Full Ingestion -> SponsorBlock -> EPG -> GuideViewModel Pipeline")
struct IngestionToGuidePipelineTests {
    // 2026-12-16T12:00:00Z
    private static let baseNow = 1_797_422_400

    @Test("Subscriptions -> RSS (200+ETag & 304) -> Video Enrichment -> SponsorBlock -> 24h EPG -> GuideViewModel & Quota")
    @MainActor
    func fullIngestionToGuideViewModelPipeline() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)

        // 1. Seed MacAuthService with a valid OAuthTokenSet in an isolated InMemoryCredentialStore.
        let credentialStore = InMemoryCredentialStore()
        let (authSession, authSessionId) = MockURLProtocol.makeSession { request in
            throw DomainError.networkError("Unexpected OAuth refresh request to \(request.url?.absoluteString ?? "nil")")
        }
        defer { MockURLProtocol.unregister(sessionId: authSessionId) }

        let authService = MacAuthService(
            configuration: OAuthClientConfiguration(clientId: "e2e-desktop-client.apps.googleusercontent.com"),
            credentialStore: credentialStore,
            session: authSession,
            clock: clock
        )
        try await authService.saveManualTokens(
            OAuthTokenSet(
                accessToken: "e2e-access-token-v1",
                refreshToken: "e2e-refresh-token-v1",
                expiresAt: Self.baseNow + 3600,
                accountEmail: "viewer@example.com"
            )
        )
        #expect(await authService.isSignedIn())

        // Prepare 4 channels with 6 long-form videos each (24 eligible videos * 4100s = 98,400s > 86,400s 24h horizon)
        // plus 1 YouTube Short and 1 Live broadcast to verify classification & filtering.
        let channelDefs: [(id: String, title: String)] = [
            ("UC_PIPE_01", "Silicon Deep Dive"),
            ("UC_PIPE_02", "Kernel Craft"),
            ("UC_PIPE_03", "Retro Systems Lab"),
            ("UC_PIPE_04", "Distributed Audio")
        ]

        struct VideoSpec: Sendable {
            let videoId: String
            let channelId: String
            let channelTitle: String
            let title: String
            let publishedAt: Int
            let durationISO: String
            let rawDurationSec: Int
            let viewCount: Int
            let likeCount: Int
            let liveBroadcastContent: String
            let tags: [String]
        }

        var allSpecs: [VideoSpec] = []
        var entriesByChannel: [String: [(videoId: String, title: String, publishedAt: Int)]] = [:]

        for (cIdx, channel) in channelDefs.enumerated() {
            var channelEntries: [(videoId: String, title: String, publishedAt: Int)] = []
            for vIdx in 0..<6 {
                let videoId = String(format: "vid_p%02d_%02d", cIdx + 1, vIdx + 1)
                let publishedAt = Self.baseNow - ((cIdx * 6 + vIdx + 1) * 3600)
                let title = "\(channel.title) Episode \(vIdx + 1)"
                let spec = VideoSpec(
                    videoId: videoId,
                    channelId: channel.id,
                    channelTitle: channel.title,
                    title: title,
                    publishedAt: publishedAt,
                    durationISO: "PT1H10M", // 4200s
                    rawDurationSec: 4200,
                    viewCount: 80_000 + (cIdx * 15_000) + (vIdx * 5_000),
                    likeCount: 4_000 + (vIdx * 250),
                    liveBroadcastContent: "none",
                    tags: ["engineering", "systems"]
                )
                allSpecs.append(spec)
                channelEntries.append((videoId: videoId, title: title, publishedAt: publishedAt))
            }
            entriesByChannel[channel.id] = channelEntries
        }

        // Add 1 Short (45s) on channel 1 and 1 Live stream on channel 2.
        let shortSpec = VideoSpec(
            videoId: "vid_short_01",
            channelId: "UC_PIPE_01",
            channelTitle: "Silicon Deep Dive",
            title: "Quick Silicon Teaser #shorts",
            publishedAt: Self.baseNow - 1800,
            durationISO: "PT45S",
            rawDurationSec: 45,
            viewCount: 500_000,
            likeCount: 25_000,
            liveBroadcastContent: "none",
            tags: ["#shorts"]
        )
        let liveSpec = VideoSpec(
            videoId: "vid_live_01",
            channelId: "UC_PIPE_02",
            channelTitle: "Kernel Craft",
            title: "Live Kernel Debugging Stream",
            publishedAt: Self.baseNow - 900,
            durationISO: "PT0S",
            rawDurationSec: 0,
            viewCount: 250_000,
            likeCount: 12_000,
            liveBroadcastContent: "live",
            tags: ["live"]
        )
        allSpecs.append(shortSpec)
        allSpecs.append(liveSpec)
        entriesByChannel["UC_PIPE_01"]?.insert(
            (videoId: shortSpec.videoId, title: shortSpec.title, publishedAt: shortSpec.publishedAt),
            at: 0
        )
        entriesByChannel["UC_PIPE_02"]?.insert(
            (videoId: liveSpec.videoId, title: liveSpec.title, publishedAt: liveSpec.publishedAt),
            at: 0
        )

        let specsByVideoId = Dictionary(uniqueKeysWithValues: allSpecs.map { ($0.videoId, $0) })

        // 2. Wire isolated MockURLProtocol for YouTube Data API v3 (2-page subscriptions + batched videos.list).
        let capturedAPIAuthHeaders = LockedValue<[String]>([])
        let (apiSession, apiSessionId) = MockURLProtocol.makeSession { request in
            let url = request.url!
            if let authHeader = request.value(forHTTPHeaderField: "Authorization") {
                capturedAPIAuthHeaders.withLock { $0.append(authHeader) }
            }
            let query = IntegrationFixtures.queryDictionary(for: request)

            if url.path.hasSuffix("/subscriptions") {
                if query["pageToken"] == nil {
                    let payload: [String: Any] = [
                        "nextPageToken": "PAGE_2",
                        "items": [
                            IntegrationFixtures.makeSubscriptionItemJSON(channelId: "UC_PIPE_01", title: "Silicon Deep Dive"),
                            IntegrationFixtures.makeSubscriptionItemJSON(channelId: "UC_PIPE_02", title: "Kernel Craft")
                        ]
                    ]
                    return try IntegrationFixtures.makeJSONResponse(url: url, jsonObject: payload)
                } else if query["pageToken"] == "PAGE_2" {
                    let payload: [String: Any] = [
                        "items": [
                            IntegrationFixtures.makeSubscriptionItemJSON(channelId: "UC_PIPE_03", title: "Retro Systems Lab"),
                            IntegrationFixtures.makeSubscriptionItemJSON(channelId: "UC_PIPE_04", title: "Distributed Audio")
                        ]
                    ]
                    return try IntegrationFixtures.makeJSONResponse(url: url, jsonObject: payload)
                }
            }

            if url.path.hasSuffix("/videos") {
                let ids = (query["id"] ?? "").split(separator: ",").map(String.init)
                let items: [[String: Any]] = ids.compactMap { videoId in
                    guard let spec = specsByVideoId[videoId] else { return nil }
                    return IntegrationFixtures.makeVideoItemJSON(
                        id: spec.videoId,
                        channelId: spec.channelId,
                        channelTitle: spec.channelTitle,
                        title: spec.title,
                        publishedAt: spec.publishedAt,
                        durationISO: spec.durationISO,
                        viewCount: spec.viewCount,
                        likeCount: spec.likeCount,
                        tags: spec.tags,
                        liveBroadcastContent: spec.liveBroadcastContent
                    )
                }
                return try IntegrationFixtures.makeJSONResponse(url: url, jsonObject: ["items": items])
            }

            throw DomainError.networkError("Unexpected YouTube Data API path: \(url.absoluteString)")
        }
        defer { MockURLProtocol.unregister(sessionId: apiSessionId) }

        let apiClient = YouTubeDataAPIClient(
            auth: authService,
            store: store,
            session: apiSession,
            clock: clock,
            baseURL: URL(string: "https://mock.googleapis.test/youtube/v3")!
        )

        // 3. Sync subscriptions (2 pages = 2 quota units).
        let syncedChannels = try await apiClient.syncSubscriptions()
        #expect(syncedChannels.count == 4)
        #expect(Set(syncedChannels.map(\.channelId)) == Set(channelDefs.map(\.id)))
        #expect(capturedAPIAuthHeaders.get().allSatisfy { $0 == "Bearer e2e-access-token-v1" })

        // Create an active theme and assign all 4 subscribed channels.
        let techTheme = TestFixtures.theme(
            id: "theme-tech",
            channelNumber: 2,
            name: "Tech & Systems",
            minDurationSec: 180,
            maxDurationSec: 7200,
            allowShorts: false
        )
        try await store.upsertTheme(techTheme)
        for channel in syncedChannels {
            try await store.assignChannel(channel.channelId, toTheme: techTheme.themeId)
        }

        // 4. Wire isolated MockURLProtocol for RSSFeedPoller: 1st run HTTP 200 + ETag/Last-Modified, 2nd run HTTP 304.
        let rssIfNoneMatchSeen = LockedValue<[String: String]>([:])
        let rssIfModifiedSinceSeen = LockedValue<[String: String]>([:])
        let expectedLastModified = "Wed, 16 Dec 2026 11:30:00 GMT"
        let frozenEntriesByChannel = entriesByChannel

        let (rssSession, rssSessionId) = MockURLProtocol.makeSession { request in
            let url = request.url!
            let query = IntegrationFixtures.queryDictionary(for: request)
            guard let channelId = query["channel_id"],
                  let entries = frozenEntriesByChannel[channelId]
            else {
                let notFound = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (notFound, Data())
            }

            let expectedETag = "\"etag-\(channelId)-v1\""
            if let incomingETag = request.value(forHTTPHeaderField: "If-None-Match") {
                rssIfNoneMatchSeen.withLock { $0[channelId] = incomingETag }
            }
            if let incomingLM = request.value(forHTTPHeaderField: "If-Modified-Since") {
                rssIfModifiedSinceSeen.withLock { $0[channelId] = incomingLM }
            }

            if request.value(forHTTPHeaderField: "If-None-Match") == expectedETag {
                let notModified = HTTPURLResponse(
                    url: url,
                    statusCode: 304,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": expectedETag]
                )!
                return (notModified, Data())
            }

            let xml = IntegrationFixtures.makeAtomFeedXML(channelId: channelId, entries: entries)
            let ok = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/atom+xml",
                    "ETag": expectedETag,
                    "Last-Modified": expectedLastModified
                ]
            )!
            return (ok, xml)
        }
        defer { MockURLProtocol.unregister(sessionId: rssSessionId) }

        let rssPoller = RSSFeedPoller(
            session: rssSession,
            maxConcurrency: 4,
            clock: clock,
            feedBaseURL: "https://mock.youtube.test/feeds/videos.xml"
        )

        // First RSS poll -> HTTP 200 + ETag capture.
        let firstPollResults = await rssPoller.pollChannels(syncedChannels)
        #expect(firstPollResults.count == 4)

        var discoveredVideoIds: [String] = []
        for result in firstPollResults {
            switch result.status {
            case .updated(let stubs, let etag, let lastModified):
                #expect(etag == "\"etag-\(result.channelId)-v1\"")
                #expect(lastModified == expectedLastModified)
                #expect(stubs.count >= 6)
                try await store.updateChannelRSSMetadata(
                    channelId: result.channelId,
                    etag: etag,
                    lastModified: lastModified,
                    lastPolledAt: result.polledAt
                )
                discoveredVideoIds.append(contentsOf: stubs.map(\.videoId))
            default:
                Issue.record("Expected HTTP 200 .updated on first RSS poll for \(result.channelId), got \(result.status)")
            }
        }
        #expect(discoveredVideoIds.count == 26)

        // Second RSS poll -> sends captured ETag/Last-Modified and receives HTTP 304 Not Modified.
        clock.advance(by: 1800)
        let persistedChannels = try await store.fetchSubscribedChannels()
        let secondPollResults = await rssPoller.pollChannels(persistedChannels)
        #expect(secondPollResults.count == 4)
        for result in secondPollResults {
            #expect(result.status == .notModified)
        }
        for channel in channelDefs {
            #expect(rssIfNoneMatchSeen.get()[channel.id] == "\"etag-\(channel.id)-v1\"")
            #expect(rssIfModifiedSinceSeen.get()[channel.id] == expectedLastModified)
        }

        // 5. Enrich all 26 new video IDs in a single 50-ID batch (1 quota unit).
        let enrichedVideos = try await apiClient.enrichVideos(videoIds: discoveredVideoIds)
        #expect(enrichedVideos.count == 26)

        let storedShort = try #require(try await store.fetchVideo(id: "vid_short_01"))
        #expect(storedShort.isShort == true)
        #expect(storedShort.isLiveOrUpcoming == false)

        let storedLive = try #require(try await store.fetchVideo(id: "vid_live_01"))
        #expect(storedLive.isLiveOrUpcoming == true)

        // Verify channel median views were recomputed during enrichment.
        let ch1 = try #require(try await store.fetchChannel(id: "UC_PIPE_01"))
        #expect(ch1.medianViews > 0)

        // 6. Wire isolated MockURLProtocol for SponsorBlockClient keyed by 4-char SHA-256 hash prefix.
        // Every eligible video gets overlapping sponsor [60, 120] + selfpromo [100, 160] (merged = 100s auto-skip)
        // plus seekbarOnly interaction [200, 230] (NOT deducted from effective_duration_sec).
        var segmentsByPrefix: [String: [String: [SponsorSegment]]] = [:]
        for spec in allSpecs where spec.rawDurationSec == 4200 {
            let prefix = SponsorBlockClient.hashPrefix(for: spec.videoId)
            let segs = [
                SponsorSegment(
                    segmentUUID: "uuid-sponsor-\(spec.videoId)",
                    videoId: spec.videoId,
                    category: .sponsor,
                    actionType: .skip,
                    startSec: 60,
                    endSec: 120,
                    votes: 42
                ),
                SponsorSegment(
                    segmentUUID: "uuid-selfpromo-\(spec.videoId)",
                    videoId: spec.videoId,
                    category: .selfpromo,
                    actionType: .skip,
                    startSec: 100,
                    endSec: 160,
                    votes: 18
                ),
                SponsorSegment(
                    segmentUUID: "uuid-interaction-\(spec.videoId)",
                    videoId: spec.videoId,
                    category: .interaction,
                    actionType: .skip,
                    startSec: 200,
                    endSec: 230,
                    votes: 9
                )
            ]
            segmentsByPrefix[prefix, default: [:]][spec.videoId] = segs
        }

        let frozenSegmentsByPrefix = segmentsByPrefix
        let sbRequestPaths = LockedValue<[String]>([])
        let (sbSession, sbSessionId) = MockURLProtocol.makeSession { request in
            let url = request.url!
            sbRequestPaths.withLock { $0.append(url.absoluteString) }
            let prefix = url.lastPathComponent
            guard let matchingEntries = frozenSegmentsByPrefix[prefix] else {
                let notFound = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (notFound, Data())
            }
            let payload = try IntegrationFixtures.makeSponsorBlockResponsePayload(entriesByVideoId: matchingEntries)
            let ok = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (ok, payload)
        }
        defer { MockURLProtocol.unregister(sessionId: sbSessionId) }

        let sponsorBlockClient = SponsorBlockClient(
            session: sbSession,
            baseURL: URL(string: "https://mock.sponsorblock.test/api/skipSegments")!
        )

        // 7. Build rolling 24h EPG and load GuideViewModel.
        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: sponsorBlockClient,
            prefetchSponsorBlockOnSchedule: true
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        await guideVM.loadGuide(ensureSchedule: true)

        #expect(guideVM.errorMessage == nil)
        #expect(guideVM.themes.count == 1)
        #expect(guideVM.activeThemeId == techTheme.themeId)

        let activeSlot = try #require(guideVM.activeSlot)
        let nextSlot = try #require(guideVM.nextSlot)
        let themeSlots = try #require(guideVM.slotsByTheme[techTheme.themeId])

        let scheduleNow = clock.nowUnix
        #expect(activeSlot.slot.isAiring(at: scheduleNow))
        #expect(activeSlot.slot.startTime == scheduleNow)
        // Overlapping [60, 120] U [100, 160] = 100s deducted from 4200s -> 4100s effective slot duration.
        #expect(activeSlot.video.rawDurationSec == 4200)
        #expect(activeSlot.video.effectiveDurationSec == 4100)
        #expect(activeSlot.slot.durationSec == 4100)
        #expect(activeSlot.segments.count == 3)
        #expect(Set(activeSlot.segments.map(\.category)) == [.sponsor, .selfpromo, .interaction])

        // Next-up slot must seamlessly abut the active slot with its own SponsorBlock segments.
        #expect(nextSlot.slot.startTime == activeSlot.slot.endTime)
        #expect(nextSlot.slot.durationSec == 4100)
        #expect(nextSlot.segments.count == 3)
        #expect(nextSlot.video.videoId != activeSlot.video.videoId)

        // Full 24h rolling horizon covered, with Shorts & Live strictly excluded.
        let lastSlot = try #require(themeSlots.last)
        #expect(lastSlot.slot.endTime >= scheduleNow + ConfigConstants.epgFutureHorizonSec)
        let scheduledVideoIds = Set(themeSlots.map(\.video.videoId))
        #expect(!scheduledVideoIds.contains("vid_short_01"))
        #expect(!scheduledVideoIds.contains("vid_live_01"))

        // Verify SQLite persisted updated effective_duration_sec & SponsorBlock segments.
        let persistedActiveVideo = try #require(try await store.fetchVideo(id: activeSlot.video.videoId))
        #expect(persistedActiveVideo.effectiveDurationSec == 4100)
        let persistedActiveSegments = try await store.fetchSegments(forVideo: activeSlot.video.videoId)
        #expect(persistedActiveSegments.count == 3)

        // Verify SponsorBlock privacy: no plaintext video ID was ever leaked in request URLs.
        let recordedSBURLs = sbRequestPaths.get()
        #expect(!recordedSBURLs.isEmpty)
        for urlString in recordedSBURLs {
            for videoId in scheduledVideoIds {
                #expect(!urlString.contains(videoId))
            }
        }

        // 8. Verify daily quota accounting across API client, SQLite, and SettingsViewModel.
        // Cost: 2 pages subscriptions.list (2 units) + 1 batched videos.list (1 unit) = 3 total units, 0 search units.
        let quotaStatus = try await apiClient.currentQuotaStatus()
        #expect(quotaStatus.dateKey == IntegrationFixtures.utcDateKey(for: scheduleNow))
        #expect(quotaStatus.totalUnitsUsed == 3)
        #expect(quotaStatus.searchUnitsUsed == 0)
        #expect(quotaStatus.remainingTotalUnits == ConfigConstants.maxDailyTotalQuotaUnits - 3)

        let settingsVM = SettingsViewModel(store: store, scheduler: scheduler, clock: clock)
        await settingsVM.load()
        #expect(settingsVM.quotaStatus == quotaStatus)
    }

    @Test("Expired OAuth token auto-refreshes before topic discovery and 48h discovery cache avoids repeat search quota")
    func expiredTokenRefreshAndDiscoveryCacheQuotaAccounting() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)
        let credentialStore = InMemoryCredentialStore()

        let refreshCalls = LockedValue<Int>(0)
        let (authSession, authSessionId) = MockURLProtocol.makeSession { request in
            refreshCalls.withLock { $0 += 1 }
            return try IntegrationFixtures.makeJSONResponse(
                url: request.url!,
                jsonObject: [
                    "access_token": "refreshed-access-token-v2",
                    "expires_in": 3600,
                    "token_type": "Bearer"
                ]
            )
        }
        defer { MockURLProtocol.unregister(sessionId: authSessionId) }

        let authService = MacAuthService(
            configuration: OAuthClientConfiguration(
                clientId: "e2e-client",
                tokenEndpoint: URL(string: "https://mock.oauth.test/token")!
            ),
            credentialStore: credentialStore,
            session: authSession,
            clock: clock
        )
        // Seed an already-expired access token with a valid refresh token.
        try await authService.saveManualTokens(
            OAuthTokenSet(
                accessToken: "expired-token-v1",
                refreshToken: "valid-refresh-token",
                expiresAt: Self.baseNow - 10
            )
        )

        let searchCallCount = LockedValue<Int>(0)
        let observedBearerTokens = LockedValue<[String]>([])
        let (apiSession, apiSessionId) = MockURLProtocol.makeSession { request in
            let url = request.url!
            if let bearer = request.value(forHTTPHeaderField: "Authorization") {
                observedBearerTokens.withLock { $0.append(bearer) }
            }
            if url.path.hasSuffix("/search") {
                searchCallCount.withLock { $0 += 1 }
                return try IntegrationFixtures.makeJSONResponse(
                    url: url,
                    jsonObject: [
                        "items": [
                            ["id": ["videoId": "vid_disc_01"]],
                            ["id": ["videoId": "vid_disc_02"]]
                        ]
                    ]
                )
            }
            if url.path.hasSuffix("/videos") {
                let items = [
                    IntegrationFixtures.makeVideoItemJSON(
                        id: "vid_disc_01",
                        channelId: "UC_DISC_01",
                        channelTitle: "Discovery Synth Lab",
                        title: "Modular Audio Synthesis Tour",
                        publishedAt: Self.baseNow - 7200,
                        durationISO: "PT20M",
                        viewCount: 95_000,
                        likeCount: 5_000
                    ),
                    IntegrationFixtures.makeVideoItemJSON(
                        id: "vid_disc_02",
                        channelId: "UC_DISC_02",
                        channelTitle: "Acoustics Journal",
                        title: "Room Acoustics Explained",
                        publishedAt: Self.baseNow - 10_800,
                        durationISO: "PT25M",
                        viewCount: 140_000,
                        likeCount: 8_500
                    )
                ]
                return try IntegrationFixtures.makeJSONResponse(url: url, jsonObject: ["items": items])
            }
            throw DomainError.networkError("Unexpected path: \(url.absoluteString)")
        }
        defer { MockURLProtocol.unregister(sessionId: apiSessionId) }

        let apiClient = YouTubeDataAPIClient(
            auth: authService,
            store: store,
            session: apiSession,
            clock: clock,
            baseURL: URL(string: "https://mock.googleapis.test/youtube/v3")!
        )

        let audioTheme = TestFixtures.theme(
            id: "theme-audio",
            channelNumber: 8,
            name: "Audio Engineering",
            discoveryQueries: ["modular synthesis"]
        )
        try await store.upsertTheme(audioTheme)

        // First discovery run refreshes token, executes search.list (100 units) + videos.list (1 unit).
        let firstDiscovered = try await apiClient.discoverVideos(forTheme: audioTheme, preferSubscribedRatio: 0.5)
        #expect(firstDiscovered.count == 2)
        #expect(firstDiscovered.allSatisfy { $0.discoveryThemeId == "theme-audio" })
        #expect(refreshCalls.get() == 1)
        #expect(searchCallCount.get() == 1)
        #expect(observedBearerTokens.get().allSatisfy { $0 == "Bearer refreshed-access-token-v2" })

        let quotaAfterFirst = try await apiClient.currentQuotaStatus()
        #expect(quotaAfterFirst.searchUnitsUsed == 100)
        #expect(quotaAfterFirst.totalUnitsUsed == 101)

        // Second discovery run 6 hours later (same UTC day, < 48h TTL) hits SQLite discovery cache with zero extra quota.
        clock.advance(by: 6 * 3600)
        let secondDiscovered = try await apiClient.discoverVideos(forTheme: audioTheme, preferSubscribedRatio: 0.5)
        #expect(secondDiscovered.map(\.videoId) == firstDiscovered.map(\.videoId))
        #expect(searchCallCount.get() == 1)

        let quotaAfterSecond = try await apiClient.currentQuotaStatus()
        #expect(quotaAfterSecond.searchUnitsUsed == 100)
        #expect(quotaAfterSecond.totalUnitsUsed == 101)

        // Third discovery run 18 hours later (next UTC day, still < 48h TTL) also hits cache and uses 0 units on the new day.
        clock.advance(by: 18 * 3600)
        let thirdDiscovered = try await apiClient.discoverVideos(forTheme: audioTheme, preferSubscribedRatio: 0.5)
        #expect(thirdDiscovered.map(\.videoId) == firstDiscovered.map(\.videoId))
        #expect(searchCallCount.get() == 1)

        let quotaNextDay = try await apiClient.currentQuotaStatus()
        #expect(quotaNextDay.searchUnitsUsed == 0)
        #expect(quotaNextDay.totalUnitsUsed == 0)
    }
}
