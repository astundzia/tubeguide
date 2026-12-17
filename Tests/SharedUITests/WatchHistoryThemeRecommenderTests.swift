import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("WatchHistoryThemeRecommender & Metadata Enricher")
struct WatchHistoryThemeRecommenderTests {
    @Test("Clusters watch history into ranked topic themes with creators, sample titles, and keywords")
    func clustersWatchHistoryIntoRankedThemes() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000

        let channels = [
            TestFixtures.channel(id: "UC_AI", title: "AI Engineering Lab", isSubscribed: true),
            TestFixtures.channel(id: "UC_COOK", title: "Bistro Kitchen", isSubscribed: false),
            TestFixtures.channel(id: "UC_MUSIC", title: "Tiny Desk Sessions", isSubscribed: false)
        ]
        try await store.upsertChannels(channels)

        var videos: [Video] = [
            TestFixtures.video(id: "v_ai_1", channelId: "UC_AI", title: "Building Local LLM Agents in Swift & Python", publishedAt: now - 3600, rawDurationSec: 1200, tags: ["llm", "swift", "python"]),
            TestFixtures.video(id: "v_ai_2", channelId: "UC_AI", title: "Fine-Tuning Neural Network Models for Coding", publishedAt: now - 7200, rawDurationSec: 900, tags: ["neural network", "coding"]),
            TestFixtures.video(id: "v_ai_3", channelId: "UC_AI", title: "OpenAI vs Claude Benchmark Deep Dive", publishedAt: now - 10800, rawDurationSec: 1100, tags: ["openai", "claude"]),
            TestFixtures.video(id: "v_cook_1", channelId: "UC_COOK", title: "Perfect Cast Iron Steak Recipe & Pasta Technique", publishedAt: now - 14400, rawDurationSec: 780, tags: ["steak", "recipe"]),
            TestFixtures.video(id: "v_cook_2", channelId: "UC_COOK", title: "Sourdough Baking & Homemade Ramen Guide", publishedAt: now - 18000, rawDurationSec: 840, tags: ["sourdough", "ramen"]),
            TestFixtures.video(id: "v_music_1", channelId: "UC_MUSIC", title: "Acoustic Guitar Live Session Concert", publishedAt: now - 21600, rawDurationSec: 1500, tags: ["acoustic", "guitar"]),
            TestFixtures.video(id: "v_music_2", channelId: "UC_MUSIC", title: "Analog Synthesizer Beats & Lo-Fi Album Mix", publishedAt: now - 25200, rawDurationSec: 1800, tags: ["synth", "lofi"])
        ]
        videos[3].categoryId = nil
        videos[4].categoryId = nil
        videos[5].categoryId = "10"
        videos[6].categoryId = "10"
        try await store.upsertVideos(videos)

        try await store.upsertWatchHistoryBatch(
            videos.enumerated().map { idx, video in
                WatchHistoryEntry(
                    videoId: video.videoId,
                    watchedAt: now - idx * 600,
                    progressSec: video.rawDurationSec,
                    percentWatched: 100,
                    source: .ytHistorySync
                )
            }
        )

        // Seed one existing theme so we verify `alreadyExists == true` detection.
        try await store.upsertTheme(
            TestFixtures.theme(
                id: "existing-cooking",
                channelNumber: 1,
                name: "Cooking & Food",
                colorHex: "#E67E22"
            )
        )

        let report = try await WatchHistoryThemeRecommender.analyze(in: store)
        #expect(report.totalWatchHistoryCount == 7)
        #expect(report.analyzedVideoCount == 7)
        #expect(report.recommendations.count >= 3)

        let aiRec = try #require(report.recommendations.first { $0.id == "rec-ai-ml" })
        #expect(aiRec.matchedVideoCount == 3)
        #expect(aiRec.alreadyExists == false)
        #expect(aiRec.sampleCreators.contains("AI Engineering Lab"))
        #expect(aiRec.matchedChannelIds.contains("UC_AI"))
        #expect(!aiRec.suggestedKeywords.isEmpty)
        #expect(aiRec.sampleTitles.count == 3)

        let cookRec = try #require(report.recommendations.first { $0.id == "rec-cooking-food" })
        #expect(cookRec.matchedVideoCount == 2)
        #expect(cookRec.alreadyExists == true)

        let musicRec = try #require(report.recommendations.first { $0.id == "rec-music-live" })
        #expect(musicRec.matchedVideoCount == 2)
        #expect(musicRec.audioOverride == .attenuateOnly)
        #expect(musicRec.alreadyExists == false)
    }

    @Test("Short keywords require whole-word boundaries so 'daily' does not match 'ai' and 'card' does not match 'car'")
    func shortKeywordBoundaryMatching() throws {
        let now = 1_765_950_000
        let ch = TestFixtures.channel(id: "UC_MISC", title: "Everyday Stories")
        var videos = [
            TestFixtures.video(id: "v1", channelId: ch.channelId, title: "My Daily Card Routine in a Quiet Room", publishedAt: now - 100, tags: []),
            TestFixtures.video(id: "v2", channelId: ch.channelId, title: "Another Daily Card Trick Showcase", publishedAt: now - 200, tags: []),
            TestFixtures.video(id: "v3", channelId: ch.channelId, title: "Evening Daily Card Magic Notes", publishedAt: now - 300, tags: [])
        ]
        for idx in videos.indices {
            videos[idx].categoryId = nil
        }
        let history = videos.map {
            WatchHistoryEntry(videoId: $0.videoId, watchedAt: $0.publishedAt, progressSec: 300, percentWatched: 100, source: .local)
        }

        let report = WatchHistoryThemeRecommender.analyze(
            watchHistory: history,
            videos: videos,
            channels: [ch],
            existingThemes: []
        )

        #expect(!report.recommendations.contains { $0.id == "rec-ai-ml" })
        #expect(!report.recommendations.contains { $0.id == "rec-cars-aviation" })

        // Because the user watched 3 videos from Everyday Stories, emergent creator-affinity fallback triggers.
        let creatorRec = try #require(report.recommendations.first { $0.id.hasPrefix("rec-creator-") })
        #expect(creatorRec.name == "Everyday Stories Mix")
        #expect(creatorRec.matchedVideoCount == 3)
        #expect(creatorRec.matchedChannelIds == ["UC_MISC"])
    }

    @Test("WatchHistoryMetadataEnricher fetches missing titles via oEmbed at 0 API quota and skips cached videos")
    func metadataEnricherFetchesMissingOnly() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000

        // Seed one already-cached video and two uncached watched videos.
        try await store.upsertChannel(TestFixtures.channel(id: "UC_EXISTING", title: "Already Cached"))
        try await store.upsertVideo(
            TestFixtures.video(id: "vid_cached_01", channelId: "UC_EXISTING", title: "Existing Full Video", rawDurationSec: 950)
        )
        try await store.upsertWatchHistoryBatch([
            WatchHistoryEntry(videoId: "vid_cached_01", watchedAt: now - 100, progressSec: 950, percentWatched: 100, source: .ytHistorySync),
            WatchHistoryEntry(videoId: "vid_need_01", watchedAt: now - 50, progressSec: 400, percentWatched: 80, source: .ytHistorySync),
            WatchHistoryEntry(videoId: "vid_need_02", watchedAt: now - 25, progressSec: 500, percentWatched: 100, source: .ytHistorySync)
        ])

        final class RequestCounter: @unchecked Sendable {
            private let lock = NSLock()
            var requestedURLs: [String] = []
            func append(_ url: String) {
                lock.withLock { requestedURLs.append(url) }
            }
        }
        let counter = RequestCounter()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let urlString = request.url?.absoluteString ?? ""
            counter.append(urlString)
            let body: String
            if urlString.contains("vid_need_01") {
                body = #"{"title":"Porsche 911 GT3 Track Review","author_name":"Motorsport Daily","author_url":"https://www.youtube.com/@motorsportdaily","thumbnail_url":"https://i.ytimg.com/vi/vid_need_01/hqdefault.jpg"}"#
            } else {
                body = #"{"title":"Boeing 787 Aviation Engineering Explained","author_name":"Aero Tech","author_url":"https://www.youtube.com/channel/UC_AERO_787","thumbnail_url":"https://i.ytimg.com/vi/vid_need_02/hqdefault.jpg"}"#
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let enricher = WatchHistoryMetadataEnricher(session: session, maxConcurrency: 4)
        let enrichedCount = try await enricher.enrichMissingWatchedVideos(in: store, limit: 10, now: now)

        #expect(enrichedCount == 2)
        #expect(counter.requestedURLs.count == 2)
        #expect(counter.requestedURLs.allSatisfy { !$0.contains("vid_cached_01") })

        // Verify cached video remained untouched and new videos + channels were persisted.
        let untouched = try #require(await store.fetchVideo(id: "vid_cached_01"))
        #expect(untouched.rawDurationSec == 950)

        let enriched1 = try #require(await store.fetchVideo(id: "vid_need_01"))
        #expect(enriched1.title == "Porsche 911 GT3 Track Review")
        #expect(enriched1.channelId == "oembed-ch-motorsport-daily")

        let enriched2 = try #require(await store.fetchVideo(id: "vid_need_02"))
        #expect(enriched2.title == "Boeing 787 Aviation Engineering Explained")
        #expect(enriched2.channelId == "UC_AERO_787")

        // Verify WatchHistoryThemeRecommender now extracts the Cars & Aviation theme from those oEmbed titles!
        let report = try await WatchHistoryThemeRecommender.analyze(in: store)
        #expect(report.analyzedVideoCount == 3)
        #expect(report.recommendations.contains { $0.id == "rec-cars-aviation" })
    }

    @Test("addRecommendedThemes persists themes, channel links, keyword rules, audio overrides, and triggers EPG rebuild")
    func addRecommendedThemesPersistsEverything() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider())
        let now = 1_765_950_000

        try await store.upsertChannel(TestFixtures.channel(id: "UC_SYNTH", title: "Synth Lab", isSubscribed: true))
        try await store.upsertVideo(
            TestFixtures.video(id: "v_unwatched_1", channelId: "UC_SYNTH", title: "Live Analog Synthesizer Concert", publishedAt: now - 3600, rawDurationSec: 1200, tags: ["synthesizer", "concert"])
        )

        let recommendation = RecommendedTheme(
            id: "rec-music-live",
            name: "Music & Live Sessions",
            colorHex: "#E84393",
            iconName: "music.note",
            matchedVideoCount: 5,
            confidenceScore: 0.85,
            matchedChannelIds: ["UC_SYNTH"],
            sampleCreators: ["Synth Lab"],
            sampleTitles: ["Live Analog Synthesizer Concert"],
            suggestedKeywords: ["synthesizer", "concert", "acoustic"],
            discoveryQueries: ["live concert acoustic session"],
            audioOverride: .attenuateOnly,
            alreadyExists: false
        )

        let created = try await WatchHistoryThemeRecommender.addRecommendedThemes(
            [recommendation],
            in: store,
            scheduler: scheduler,
            now: now
        )

        #expect(created.count == 1)
        let theme = try #require(created.first)
        #expect(theme.name == "Music & Live Sessions")
        #expect(theme.channelNumber == 2)

        let updatedSettings = try await store.fetchCurationSettings()
        #expect(updatedSettings.perThemeAudioOverrides[theme.themeId] == .attenuateOnly)

        let linkedChannels = try await store.fetchChannelIds(forTheme: theme.themeId)
        #expect(linkedChannels == ["UC_SYNTH"])

        let rules = try await store.fetchKeywordRules(forTheme: theme.themeId)
        #expect(rules.count == 3)
        #expect(Set(rules.map(\.pattern)) == ["synthesizer", "concert", "acoustic"])
        #expect(rules.allSatisfy { $0.ruleType == .include })

        // EPG scheduler should have scheduled the unwatched Synth Lab video onto the newly added theme.
        let slots = try await store.fetchSlots(forTheme: theme.themeId, from: now - 3600, to: now + 86_400)
        #expect(!slots.isEmpty)
        #expect(slots.first?.videoId == "v_unwatched_1")
    }

    @Test("WatchHistoryMetadataEnricher never overwrites cached videos past limit * 2 and handles non-positive limits")
    func metadataEnricherNeverOverwritesPastSampleWindow() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000
        let limit = 4 // sample window = limit * 2 = 8; seed 12 already-cached rich videos

        try await store.upsertChannel(TestFixtures.channel(id: "UC_REAL_CH", title: "Real Creator", isSubscribed: true))

        var videos: [Video] = []
        var history: [WatchHistoryEntry] = []
        for idx in 0..<12 {
            let vid = String(format: "vid_rich_%02d", idx)
            var video = TestFixtures.video(
                id: vid,
                channelId: "UC_REAL_CH",
                title: "Enriched Video \(idx)",
                publishedAt: now - (idx + 1) * 3600,
                rawDurationSec: 1200 + idx * 60,
                tags: ["rich", "original"]
            )
            video.viewCount = 50_000 + idx
            video.isDismissed = (idx == 9)
            videos.append(video)
            history.append(
                WatchHistoryEntry(
                    videoId: vid,
                    watchedAt: now - idx * 60,
                    progressSec: 600,
                    percentWatched: 50,
                    source: .ytHistorySync
                )
            )
        }
        try await store.upsertVideos(videos)
        try await store.upsertWatchHistoryBatch(history)

        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count: Int = 0
            func increment() { lock.withLock { count += 1 } }
        }
        let counter = CallCounter()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            counter.increment()
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"title":"Stub Overwrite","author_name":"Fake Author"}"#.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let enricher = WatchHistoryMetadataEnricher(session: session, maxConcurrency: 4)

        // Non-positive limits return 0 safely without trapping.
        #expect(try await enricher.enrichMissingWatchedVideos(in: store, limit: 0, now: now) == 0)
        #expect(try await enricher.enrichMissingWatchedVideos(in: store, limit: -5, now: now) == 0)

        // All 12 videos are already cached (including indices 8..<12 beyond limit * 2).
        let enrichedCount = try await enricher.enrichMissingWatchedVideos(in: store, limit: limit, now: now)
        #expect(enrichedCount == 0)
        #expect(counter.count == 0)

        // Verify videos past `limit * 2` kept their full metadata, duration, real channelId, and dismissed flag.
        for idx in 8..<12 {
            let vid = String(format: "vid_rich_%02d", idx)
            let stored = try #require(await store.fetchVideo(id: vid))
            #expect(stored.channelId == "UC_REAL_CH")
            #expect(stored.rawDurationSec == 1200 + idx * 60)
            #expect(stored.viewCount == 50_000 + idx)
            #expect(stored.tags == ["rich", "original"])
            #expect(stored.isDismissed == (idx == 9))
        }
    }

    @Test("WatchHistoryMetadataEnricher double-checks SQLite before upserting so concurrently enriched rows are never clobbered")
    func metadataEnricherDoubleChecksBeforeUpsert() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000

        try await store.upsertChannel(TestFixtures.channel(id: "UC_API_REAL", title: "API Creator", isSubscribed: true))
        try await store.upsertWatchHistory(
            WatchHistoryEntry(videoId: "vid_raced_01", watchedAt: now - 10, progressSec: 300, percentWatched: 80, source: .ytHistorySync)
        )

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            // Simulate YouTube Data API inserting the full row while oEmbed HTTP is in flight.
            let semaphore = DispatchSemaphore(value: 0)
            Task {
                try? await store.upsertVideo(
                    TestFixtures.video(
                        id: "vid_raced_01",
                        channelId: "UC_API_REAL",
                        title: "Full API Video",
                        publishedAt: now - 7200,
                        rawDurationSec: 1800,
                        tags: ["api-enriched"]
                    )
                )
                semaphore.signal()
            }
            semaphore.wait()

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"title":"oEmbed Stub","author_name":"Stub Creator"}"#.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let enricher = WatchHistoryMetadataEnricher(session: session, maxConcurrency: 2)
        let inserted = try await enricher.enrichMissingWatchedVideos(in: store, limit: 10, now: now)
        #expect(inserted == 0)

        let stored = try #require(await store.fetchVideo(id: "vid_raced_01"))
        #expect(stored.title == "Full API Video")
        #expect(stored.channelId == "UC_API_REAL")
        #expect(stored.rawDurationSec == 1800)
        #expect(stored.tags == ["api-enriched"])
    }
}
