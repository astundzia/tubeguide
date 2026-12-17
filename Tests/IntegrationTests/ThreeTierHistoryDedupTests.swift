import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacHistorySync
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTelemetry
import TubeGuideTestSupport

@Suite("Workflow 2: Three-Tier Watch History Deduplication E2E")
struct ThreeTierHistoryDedupTests {
    private static let baseNow = 1_797_422_400

    @Test("Tier 3 Takeout + Tier 2 /feed/history + Tier 1 Telemetry exclude watched videos, and allowReplay=true re-admits them")
    @MainActor
    func threeTierDeduplicationAndAllowReplayReadmission() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)

        // Seed 4 subscribed channels and 1 active theme.
        let channelIds = ["UC_HIST_01", "UC_HIST_02", "UC_HIST_03", "UC_HIST_04"]
        let channels = channelIds.enumerated().map { idx, id in
            TestFixtures.channel(id: id, title: "History Creator \(idx + 1)", isSubscribed: true, medianViews: 100_000)
        }
        try await store.upsertChannels(channels)

        let theme = TestFixtures.theme(
            id: "theme-history",
            channelNumber: 3,
            name: "Documentaries",
            minDurationSec: 180,
            maxDurationSec: 7200
        )
        try await store.upsertTheme(theme)
        for id in channelIds {
            try await store.assignChannel(id, toTheme: theme.themeId)
        }

        // Seed 12 videos covering all 3 watch-history tiers plus unwatched & sub-threshold controls.
        // Give watched videos high views and recent publish timestamps so they would definitely
        // be scheduled if not filtered out by watch_history.
        let catalogVideos: [Video] = [
            // Tier 3 (Takeout) targets
            TestFixtures.video(
                id: "vid_tier3_takeout_a",
                channelId: "UC_HIST_01",
                title: "Tier 3 Takeout Video A",
                publishedAt: Self.baseNow - 1000,
                rawDurationSec: 1200,
                viewCount: 900_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_tier3_takeout_b",
                channelId: "UC_HIST_02",
                title: "Tier 3 Takeout Video B",
                publishedAt: Self.baseNow - 1200,
                rawDurationSec: 1200,
                viewCount: 850_000,
                fetchedAt: Self.baseNow
            ),
            // Tier 2 (BackgroundHistorySyncService /feed/history) targets
            TestFixtures.video(
                id: "vid_tier2_sync_std",
                channelId: "UC_HIST_03",
                title: "Tier 2 Standard Renderer Video",
                publishedAt: Self.baseNow - 1400,
                rawDurationSec: 1200,
                viewCount: 800_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_tier2_sync_lockup",
                channelId: "UC_HIST_04",
                title: "Tier 2 Lockup Renderer Video",
                publishedAt: Self.baseNow - 1600,
                rawDurationSec: 1200,
                viewCount: 780_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_tier2_glanced_5pct",
                channelId: "UC_HIST_01",
                title: "Tier 2 Glanced Only 5 Percent",
                publishedAt: Self.baseNow - 1800,
                rawDurationSec: 1200,
                viewCount: 760_000,
                fetchedAt: Self.baseNow
            ),
            // Tier 1 (GuideViewModel.handleTelemetry) targets
            TestFixtures.video(
                id: "vid_tier1_pct_16",
                channelId: "UC_HIST_02",
                title: "Tier 1 Watched >= 15% (Short Form)",
                publishedAt: Self.baseNow - 2000,
                rawDurationSec: 240, // 40s watched = 16% (< 60s, >= 15%)
                viewCount: 740_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_tier1_dur_65s",
                channelId: "UC_HIST_03",
                title: "Tier 1 Watched >= 60s",
                publishedAt: Self.baseNow - 2200,
                rawDurationSec: 360, // 65s watched = 18% (>= 60s and >= 15%)
                viewCount: 720_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_tier1_long_65s",
                channelId: "UC_HIST_04",
                title: "Tier 1 Long Essay 65s Threshold Record",
                publishedAt: Self.baseNow - 2400,
                rawDurationSec: 3600, // 65s watched = 1% (triggers >= 60s persistence)
                viewCount: 700_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_tier1_below_threshold",
                channelId: "UC_HIST_01",
                title: "Tier 1 Below Threshold Control",
                publishedAt: Self.baseNow - 2600,
                rawDurationSec: 600, // 20s watched = 3% (< 15% and < 60s)
                viewCount: 680_000,
                fetchedAt: Self.baseNow
            ),
            // Fresh unwatched catalog videos
            TestFixtures.video(
                id: "vid_unwatched_01",
                channelId: "UC_HIST_02",
                title: "Fresh Unwatched Documentary 1",
                publishedAt: Self.baseNow - 3000,
                rawDurationSec: 1200,
                viewCount: 200_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_unwatched_02",
                channelId: "UC_HIST_03",
                title: "Fresh Unwatched Documentary 2",
                publishedAt: Self.baseNow - 3200,
                rawDurationSec: 1200,
                viewCount: 190_000,
                fetchedAt: Self.baseNow
            ),
            TestFixtures.video(
                id: "vid_unwatched_03",
                channelId: "UC_HIST_04",
                title: "Fresh Unwatched Documentary 3",
                publishedAt: Self.baseNow - 3400,
                rawDurationSec: 1200,
                viewCount: 180_000,
                fetchedAt: Self.baseNow
            )
        ]
        try await store.upsertVideos(catalogVideos)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)

        // --- Tier 3: Seed watch history via GoogleTakeoutImporter ---
        let takeoutData = try IntegrationFixtures.makeTakeoutJSON(entries: [
            (videoId: "vid_tier3_takeout_a", title: "Tier 3 Takeout Video A", watchedAt: Self.baseNow - 86_400),
            (videoId: "vid_tier3_takeout_b", title: "Tier 3 Takeout Video B", watchedAt: Self.baseNow - 43_200)
        ])
        let takeoutImporter = GoogleTakeoutImporter(store: store)
        let takeoutSummary = try await takeoutImporter.importTakeoutJSON(data: takeoutData)
        #expect(takeoutSummary.importedCount == 2)
        #expect(takeoutSummary.malformedCount == 0)

        let tier3Row = try #require(try await store.fetchWatchHistory(videoId: "vid_tier3_takeout_a"))
        #expect(tier3Row.source == .takeout)
        #expect(tier3Row.percentWatched == 100)
        #expect(tier3Row.allowReplay == false)

        // --- Tier 2: Seed watch history via BackgroundHistorySyncService with realistic ytInitialData ---
        let historyHTML = IntegrationFixtures.makeHistoryFeedHTML(
            standardEntries: [
                (videoId: "vid_tier2_sync_std", length: "20:00", percent: 48),
                (videoId: "vid_tier2_glanced_5pct", length: "20:00", percent: 5)
            ],
            lockupEntries: [
                (videoId: "vid_tier2_sync_lockup", length: "20:00", percent: 75)
            ]
        )
        let historySyncService = BackgroundHistorySyncService(
            store: store,
            pageLoader: StaticHistoryPageLoader(html: historyHTML),
            clock: clock
        )
        let tier2SyncedCount = try await historySyncService.syncWatchHistoryNow()
        #expect(tier2SyncedCount == 3)

        let tier2StdRow = try #require(try await store.fetchWatchHistory(videoId: "vid_tier2_sync_std"))
        #expect(tier2StdRow.source == .ytHistorySync)
        #expect(tier2StdRow.percentWatched == 48)
        #expect(tier2StdRow.progressSec == 576)

        let tier2LockupRow = try #require(try await store.fetchWatchHistory(videoId: "vid_tier2_sync_lockup"))
        #expect(tier2LockupRow.source == .ytHistorySync)
        #expect(tier2LockupRow.percentWatched == 75)

        // --- Tier 1: Seed watch history via GuideViewModel.handleTelemetry (>= 15% or >= 60s) ---
        // Control below both thresholds (3%, 20s) -> must NOT write watch_history.
        await guideVM.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tier1_below_threshold", currentTimeSec: 20, durationSec: 600, isPlaying: true)
        )
        #expect(try await store.fetchWatchHistory(videoId: "vid_tier1_below_threshold") == nil)

        // Crosses >= 15% threshold (40s / 240s = 16%, < 60s).
        await guideVM.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tier1_pct_16", currentTimeSec: 40, durationSec: 240, isPlaying: true)
        )
        let tier1PctRow = try #require(try await store.fetchWatchHistory(videoId: "vid_tier1_pct_16"))
        #expect(tier1PctRow.source == .local)
        #expect(tier1PctRow.percentWatched == 16)
        #expect(tier1PctRow.progressSec == 40)

        // Crosses >= 60s threshold (65s / 360s = 18%).
        await guideVM.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tier1_dur_65s", currentTimeSec: 65, durationSec: 360, isPlaying: true)
        )
        let tier1DurRow = try #require(try await store.fetchWatchHistory(videoId: "vid_tier1_dur_65s"))
        #expect(tier1DurRow.source == .local)
        #expect(tier1DurRow.progressSec == 65)
        #expect(tier1DurRow.percentWatched == 18)

        // Long 1-hour video crossing >= 60s threshold (65s / 3600s = 1%) also records local watch history row.
        await guideVM.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tier1_long_65s", currentTimeSec: 65, durationSec: 3600, isPlaying: true)
        )
        let tier1LongRow = try #require(try await store.fetchWatchHistory(videoId: "vid_tier1_long_65s"))
        #expect(tier1LongRow.source == .local)
        #expect(tier1LongRow.progressSec == 65)

        // --- Build EPG schedule & verify watched videos across all 3 tiers are strictly excluded ---
        await guideVM.rebuildGuide()
        #expect(guideVM.errorMessage == nil)

        let scheduledBeforeReplay = Set((guideVM.slotsByTheme[theme.themeId] ?? []).map(\.video.videoId))
        let expectedExcluded: Set<String> = [
            "vid_tier3_takeout_a",
            "vid_tier3_takeout_b",
            "vid_tier2_sync_std",
            "vid_tier2_sync_lockup",
            "vid_tier1_pct_16",
            "vid_tier1_dur_65s"
        ]
        for excludedId in expectedExcluded {
            #expect(!scheduledBeforeReplay.contains(excludedId), "Watched video \(excludedId) must not be scheduled")
        }

        // Unwatched and sub-threshold (< 15%) videos MUST remain eligible and appear in the schedule.
        #expect(scheduledBeforeReplay.contains("vid_tier2_glanced_5pct"))
        #expect(scheduledBeforeReplay.contains("vid_tier1_below_threshold"))
        #expect(scheduledBeforeReplay.contains("vid_unwatched_01"))
        #expect(scheduledBeforeReplay.contains("vid_unwatched_02"))
        #expect(scheduledBeforeReplay.contains("vid_unwatched_03"))

        // --- Toggle allowReplay = true -> verify immediate re-admission on rebuild ---
        await guideVM.setAllowReplay(videoId: "vid_tier3_takeout_a", allowReplay: true)
        await guideVM.setAllowReplay(videoId: "vid_tier2_sync_std", allowReplay: true)
        await guideVM.setAllowReplay(videoId: "vid_tier1_pct_16", allowReplay: true)

        // Re-running Tier 2 history sync must NOT overwrite allowReplay = true.
        clock.advance(by: 60)
        _ = try await historySyncService.syncWatchHistoryNow()
        let preservedReplay = try #require(try await store.fetchWatchHistory(videoId: "vid_tier2_sync_std"))
        #expect(preservedReplay.allowReplay == true)

        await guideVM.rebuildGuide()
        let scheduledAfterReplay = Set((guideVM.slotsByTheme[theme.themeId] ?? []).map(\.video.videoId))

        #expect(scheduledAfterReplay.contains("vid_tier3_takeout_a"))
        #expect(scheduledAfterReplay.contains("vid_tier2_sync_std"))
        #expect(scheduledAfterReplay.contains("vid_tier1_pct_16"))

        // Still-watched videos with allowReplay == false remain excluded.
        #expect(!scheduledAfterReplay.contains("vid_tier3_takeout_b"))
        #expect(!scheduledAfterReplay.contains("vid_tier2_sync_lockup"))
        #expect(!scheduledAfterReplay.contains("vid_tier1_dur_65s"))
    }
}
