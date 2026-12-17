import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacThemesSettings
import TubeGuidePersistence
import TubeGuideTestSupport

@Suite("SponsorBlockStatsAggregator & ViewModel")
struct SponsorBlockStatsTests {
    @Test("summarize returns zeroed summary for empty stats")
    func emptyStatsSummary() {
        let summary = SponsorBlockStatsAggregator.summarize([])

        #expect(summary.totalSavedSec == 0)
        #expect(summary.totalSkipCount == 0)
        #expect(summary.byCategory.isEmpty)
        #expect(summary.recentStats.isEmpty)
        #expect(summary.averageSavedSecPerSkip == 0)
        #expect(summary.topCategory == nil)
    }

    @Test("summarize aggregates multiple categories, computes exact percentage shares, and sorts descending by saved seconds")
    func multiCategoryAggregationSharesAndSort() throws {
        let stats: [SponsorBlockStat] = [
            SponsorBlockStat(statId: 1, videoId: "v1", segmentUUID: "s1", category: .intro, savedSec: 15.0, skippedAt: 1_765_900_100),
            SponsorBlockStat(statId: 2, videoId: "v1", segmentUUID: "s2", category: .sponsor, savedSec: 60.0, skippedAt: 1_765_900_200),
            SponsorBlockStat(statId: 3, videoId: "v2", segmentUUID: "s3", category: .selfpromo, savedSec: 30.0, skippedAt: 1_765_900_300),
            SponsorBlockStat(statId: 4, videoId: "v2", segmentUUID: "s4", category: .sponsor, savedSec: 45.0, skippedAt: 1_765_900_400),
            SponsorBlockStat(statId: 5, videoId: "v3", segmentUUID: "s5", category: .outro, savedSec: 30.0, skippedAt: 1_765_900_500),
            SponsorBlockStat(statId: 6, videoId: "v3", segmentUUID: "s6", category: .outro, savedSec: 20.0, skippedAt: 1_765_900_600)
        ]
        // Totals:
        // sponsor:   105.0 (2 skips) -> 52.5%
        // outro:      50.0 (2 skips) -> 25.0%
        // selfpromo:  30.0 (1 skip)  -> 15.0%
        // intro:      15.0 (1 skip)  ->  7.5%
        // Grand total: 200.0 across 6 skips

        let summary = SponsorBlockStatsAggregator.summarize(stats)

        #expect(abs(summary.totalSavedSec - 200.0) < 0.0001)
        #expect(summary.totalSkipCount == 6)
        #expect(abs(summary.averageSavedSecPerSkip - (200.0 / 6.0)) < 0.0001)

        #expect(summary.byCategory.map(\.category) == [.sponsor, .outro, .selfpromo, .intro])
        #expect(summary.topCategory?.category == .sponsor)

        let sponsor = try #require(summary.byCategory.first { $0.category == .sponsor })
        #expect(abs(sponsor.savedSec - 105.0) < 0.0001)
        #expect(sponsor.skipCount == 2)
        #expect(abs(sponsor.percentageShare - 0.525) < 0.0001)

        let outro = try #require(summary.byCategory.first { $0.category == .outro })
        #expect(abs(outro.savedSec - 50.0) < 0.0001)
        #expect(outro.skipCount == 2)
        #expect(abs(outro.percentageShare - 0.25) < 0.0001)

        let selfpromo = try #require(summary.byCategory.first { $0.category == .selfpromo })
        #expect(abs(selfpromo.savedSec - 30.0) < 0.0001)
        #expect(selfpromo.skipCount == 1)
        #expect(abs(selfpromo.percentageShare - 0.15) < 0.0001)

        let intro = try #require(summary.byCategory.first { $0.category == .intro })
        #expect(abs(intro.savedSec - 15.0) < 0.0001)
        #expect(intro.skipCount == 1)
        #expect(abs(intro.percentageShare - 0.075) < 0.0001)

        let shareSum = summary.byCategory.reduce(0.0) { $0 + $1.percentageShare }
        #expect(abs(shareSum - 1.0) < 0.0001)
    }

    @Test("summarize orders recentStats newest first with deterministic tie-breaking and clamps invalid durations")
    func recentStatsOrderingAndDefensiveClamping() {
        let stats: [SponsorBlockStat] = [
            SponsorBlockStat(statId: 10, videoId: "v1", segmentUUID: "s_old", category: .sponsor, savedSec: 40.0, skippedAt: 1_765_900_100),
            SponsorBlockStat(statId: 12, videoId: "v2", segmentUUID: "s_tie_low", category: .intro, savedSec: 20.0, skippedAt: 1_765_900_500),
            SponsorBlockStat(statId: 15, videoId: "v3", segmentUUID: "s_tie_high", category: .filler, savedSec: -5.0, skippedAt: 1_765_900_500),
            SponsorBlockStat(statId: 11, videoId: "v4", segmentUUID: "s_newest", category: .selfpromo, savedSec: .nan, skippedAt: 1_765_900_900)
        ]

        let summary = SponsorBlockStatsAggregator.summarize(stats)

        #expect(summary.recentStats.map(\.segmentUUID) == ["s_newest", "s_tie_high", "s_tie_low", "s_old"])
        #expect(abs(summary.totalSavedSec - 60.0) < 0.0001)
        #expect(summary.totalSkipCount == 4)

        let limited = SponsorBlockStatsAggregator.summarize(stats, recentLimit: 2)
        #expect(limited.recentStats.map(\.segmentUUID) == ["s_newest", "s_tie_high"])
    }

    @Test("SponsorBlockStatsViewModel loads stats and resolves cached video titles from in-memory SQLite")
    @MainActor
    func viewModelLoadsFromInMemorySQLite() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertChannel(TestFixtures.channel(id: "UC_SB_1", title: "Maker Lab"))
        try await store.upsertVideo(
            TestFixtures.video(id: "vid_sb_1", channelId: "UC_SB_1", title: "Custom PCB Reflow Oven Build")
        )
        try await store.recordSponsorStat(
            SponsorBlockStat(videoId: "vid_sb_1", segmentUUID: "seg-1", category: .sponsor, savedSec: 75.0, skippedAt: 1_765_900_200)
        )
        try await store.recordSponsorStat(
            SponsorBlockStat(videoId: "vid_uncached", segmentUUID: "seg-2", category: .intro, savedSec: 25.0, skippedAt: 1_765_900_300)
        )

        let vm = SponsorBlockStatsViewModel(store: store)
        await vm.load()

        #expect(vm.errorMessage == nil)
        #expect(vm.isLoading == false)
        #expect(abs(vm.summary.totalSavedSec - 100.0) < 0.0001)
        #expect(vm.summary.totalSkipCount == 2)
        #expect(vm.summary.byCategory.map(\.category) == [.sponsor, .intro])
        #expect(vm.title(for: "vid_sb_1") == "Custom PCB Reflow Oven Build")
        #expect(vm.title(for: "vid_uncached") == "vid_uncached")
    }
}
