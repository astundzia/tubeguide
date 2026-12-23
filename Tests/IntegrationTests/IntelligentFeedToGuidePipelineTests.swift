import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacHistorySync
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTestSupport

@Suite("End-to-End Intelligent Feed Sync -> Smart Routing -> Live Guide Provenance")
@MainActor
struct IntelligentFeedToGuidePipelineTests {
    @Test("Full pipeline syncs Home & Watch Later feeds, provisions smart channels once, routes into topic themes, and surfaces provenance badges")
    func endToEndIntelligentFeedPipeline() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_770_000_000
        let clock = FixedClock(nowUnix: now)

        // Start with existing custom/starter topic theme only (simulating an existing user upgrading)
        let techTheme = Theme(
            themeId: "starter-tech-hardware",
            channelNumber: 4,
            name: "Tech & Hardware",
            colorHex: "#00CEC9",
            iconName: "cpu",
            isActive: true,
            minDurationSec: 120,
            maxDurationSec: 7200,
            allowShorts: false,
            discoveryQueries: ["apple silicon cpu gpu benchmark", "swift programming compiler"],
            sortOrder: 4
        )
        try await store.upsertTheme(techTheme)
        _ = try await store.addKeywordRule(
            ThemeKeywordRule(themeId: techTheme.themeId, ruleType: .include, pattern: "benchmark")
        )

        // 1. Sync Home Feed + Topic Chip + Watch Later via BackgroundFeedSyncService (zero-OAuth fallback path)
        let homeJSON = Self.makeRichGridJSON(videos: [
            (id: "home_gpu_01", title: "M5 Max GPU Benchmark Deep Dive", channelId: "UC_GPU_01", channelTitle: "Silicon Bench", length: "18:30", views: "340K views"),
            (id: "home_gen_02", title: "How Modern Bridges Survive Earthquakes", channelId: "UC_ENG_01", channelTitle: "Civil World", length: "21:10", views: "500K views")
        ])
        let wlJSON = Self.makePlaylistJSON(videos: [
            (id: "wl_doc_0001", title: "History of Early Computing Hardware", channelId: "UC_HIST_1", channelTitle: "Retro Tech", length: "32:00")
        ])
        let payload = YouTubeWebFeedPayload(
            homePages: [homeJSON],
            watchLaterPages: [wlJSON],
            didFetchWatchLater: true
        )

        let feedSync = BackgroundFeedSyncService(
            store: store,
            feedLoader: StaticYouTubeWebFeedLoader(payload: payload),
            clock: clock
        )
        let summary = try await feedSync.syncFeedsNow()
        #expect(summary.homeFeedCount == 2)
        #expect(summary.watchLaterCount == 1)

        // 2. Provision CH 01 For You and CH 03 Watch Later once
        let provisioned = try await StarterThemesCatalog.ensureSmartFeedChannelsOnce(
            in: store,
            includeForYou: summary.homeFeedCount > 0,
            includeWatchLater: summary.watchLaterCount > 0,
            now: now
        )
        #expect(Set(provisioned.map(\.themeId)) == [SpecialThemeIDs.forYouFeed, SpecialThemeIDs.watchLater])

        // Re-running ensureSmartFeedChannelsOnce after user deletes Watch Later respects user deletion!
        try await store.deleteTheme(themeId: SpecialThemeIDs.watchLater)
        let secondProvision = try await StarterThemesCatalog.ensureSmartFeedChannelsOnce(
            in: store,
            includeForYou: true,
            includeWatchLater: true,
            now: now + 60
        )
        #expect(secondProvision.isEmpty)
        #expect(try await store.fetchTheme(id: SpecialThemeIDs.watchLater) == nil)

        // Restore Watch Later explicitly for full schedule verification below
        _ = try await StarterThemesCatalog.restoreStarterThemes(in: store, now: now + 120)

        // 3. Run SmartThemeRouter to route the Home GPU benchmark video into Tech & Hardware
        let router = SmartThemeRouter(useOnDeviceEmbeddings: false)
        let routedCount = try await router.routeAndPersist(in: store, now: now)
        #expect(routedCount >= 1)
        let techAssignments = try await store.fetchSmartThemeAssignments(forTheme: techTheme.themeId)
        #expect(techAssignments.contains { $0.videoId == "home_gpu_01" })

        // 4. Build EPG schedule and hydrate GuideViewModel with provenance badges
        let scheduler = EPGScheduler(store: store, segmentProvider: SponsorBlockClient())
        try await scheduler.rebuildSchedule(now: now)

        let guideVM = GuideViewModel(
            store: store,
            scheduler: scheduler,
            clock: clock,
            autoTuneOnLoad: false
        )
        await guideVM.loadGuide(ensureSchedule: false)

        let forYouSlots = guideVM.slotsByTheme[SpecialThemeIDs.forYouFeed] ?? []
        let watchLaterSlots = guideVM.slotsByTheme[SpecialThemeIDs.watchLater] ?? []
        #expect(!forYouSlots.isEmpty)
        #expect(forYouSlots.first?.provenanceBadge == "For You")
        #expect(forYouSlots.first?.provenanceDetail?.contains("YouTube Home") == true)

        #expect(watchLaterSlots.map(\.video.videoId) == ["wl_doc_0001"])
        #expect(watchLaterSlots.first?.provenanceBadge == "Watch Later")
        #expect(watchLaterSlots.first?.provenanceDetail?.contains("Watch Later") == true)
    }

    // MARK: - Helpers

    private static func makeRichGridJSON(
        videos: [(id: String, title: String, channelId: String, channelTitle: String, length: String, views: String)]
    ) -> String {
        let items: [[String: Any]] = videos.map { v in
            [
                "richItemRenderer": [
                    "content": [
                        "videoRenderer": [
                            "videoId": v.id,
                            "title": ["simpleText": v.title],
                            "longBylineText": [
                                "runs": [[
                                    "text": v.channelTitle,
                                    "navigationEndpoint": ["browseEndpoint": ["browseId": v.channelId]]
                                ]]
                            ],
                            "lengthText": ["simpleText": v.length],
                            "viewCountText": ["simpleText": v.views]
                        ]
                    ]
                ]
            ]
        }
        let root: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": ["contents": items]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: root)
        return String(data: data, encoding: .utf8)!
    }

    private static func makePlaylistJSON(
        videos: [(id: String, title: String, channelId: String, channelTitle: String, length: String)]
    ) -> String {
        let items: [[String: Any]] = videos.map { v in
            [
                "playlistVideoRenderer": [
                    "videoId": v.id,
                    "title": ["simpleText": v.title],
                    "shortBylineText": [
                        "runs": [[
                            "text": v.channelTitle,
                            "navigationEndpoint": ["browseEndpoint": ["browseId": v.channelId]]
                        ]]
                    ],
                    "lengthText": ["simpleText": v.length]
                ]
            ]
        }
        let root: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "itemSectionRenderer": [
                                            "contents": [[
                                                "playlistVideoListRenderer": ["contents": items]
                                            ]]
                                        ]
                                    ]]
                                ]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: root)
        return String(data: data, encoding: .utf8)!
    }
}
