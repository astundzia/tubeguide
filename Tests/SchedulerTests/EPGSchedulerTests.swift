import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
@testable import TubeGuideScheduler
import TubeGuideSponsorBlock
import TubeGuideTestSupport

// MARK: - Mock SegmentProviding

private final class MockSegmentProvider: SegmentProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var segmentsByVideoId: [String: [SponsorSegment]]
    private var errorToThrow: (any Error)?
    private var fetchedIds: [String] = []
    private let delayNanoseconds: UInt64
    private let calculator = SponsorBlockClient()

    init(
        segmentsByVideoId: [String: [SponsorSegment]] = [:],
        errorToThrow: (any Error)? = nil,
        delayNanoseconds: UInt64 = 0
    ) {
        self.segmentsByVideoId = segmentsByVideoId
        self.errorToThrow = errorToThrow
        self.delayNanoseconds = delayNanoseconds
    }

    var fetchedVideoIds: [String] {
        lock.lock()
        defer { lock.unlock() }
        return fetchedIds
    }

    func fetchSegments(videoId: String, categories: [SponsorCategory]) async throws -> [SponsorSegment] {
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        let (error, segments): ((any Error)?, [SponsorSegment]) = lock.withLock {
            fetchedIds.append(videoId)
            return (errorToThrow, segmentsByVideoId[videoId] ?? [])
        }
        if let error {
            throw error
        }
        let allowed = Set(categories)
        return segments.filter { allowed.contains($0.category) }
    }

    func mergeOverlappingIntervals(
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> [TimeIntervalRange] {
        calculator.mergeOverlappingIntervals(
            segments: segments,
            autoSkipCategories: autoSkipCategories
        )
    }

    func effectiveDuration(
        rawDurationSec: Int,
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> Int {
        calculator.effectiveDuration(
            rawDurationSec: rawDurationSec,
            segments: segments,
            autoSkipCategories: autoSkipCategories
        )
    }
}

// MARK: - EPGScheduler Integration & Behavior Tests

@Suite("EPGScheduler Curation, Packing & Mid-Stream Repair Tests")
struct EPGSchedulerTests {
    private let now = 1_797_379_200 // 2026-12-16T00:00:00Z

    // MARK: - Subscription Pool Split (p_sub)

    @Test("p_sub = 1.0 strictly excludes non-subscribed videos even when subscribed pool runs dry")
    func pSubOneStrictlyExcludesDiscovery() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_sub_only", channelNumber: 2)
        try await store.upsertTheme(theme)

        let chSub = TestFixtures.channel(id: "c_sub", title: "Sub Creator", isSubscribed: true)
        let chDisc = TestFixtures.channel(id: "c_disc", title: "Disc Creator", isSubscribed: false)
        try await store.upsertChannels([chSub, chDisc])
        try await store.assignChannel(chSub.channelId, toTheme: theme.themeId)
        try await store.assignChannel(chDisc.channelId, toTheme: theme.themeId)

        // Only 3 subscribed videos (3 * 1800s = 5400s << 24h) and 20 discovery videos
        var videos: [Video] = []
        for i in 0..<3 {
            videos.append(TestFixtures.video(
                id: "sub_\(i)",
                channelId: chSub.channelId,
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 1800
            ))
        }
        for i in 0..<20 {
            videos.append(TestFixtures.video(
                id: "disc_\(i)",
                channelId: chDisc.channelId,
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 1800,
                viewCount: 5_000_000,
                likeCount: 300_000,
                discoveryThemeId: theme.themeId
            ))
        }
        try await store.upsertVideos(videos)

        let settings = CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: false)
        try await store.saveCurationSettings(settings, updatedAt: now)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: MockSegmentProvider(),
            prefetchSponsorBlockOnSchedule: false
        )
        try await scheduler.rebuildSchedule(now: now)

        let slots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(slots.count == 3)
        #expect(slots.allSatisfy { $0.videoId.hasPrefix("sub_") })
    }

    @Test("p_sub = 0.8 deterministically mixes subscribed and discovery pools")
    func pSubPointEightMixesBothPoolsDeterministically() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)

        func seed(_ store: SQLiteDatabaseStore) async throws {
            let theme = TestFixtures.theme(id: "t_mix", channelNumber: 3)
            try await store.upsertTheme(theme)

            var channels: [Channel] = []
            for i in 0..<4 {
                channels.append(TestFixtures.channel(id: "c_sub_\(i)", isSubscribed: true))
                channels.append(TestFixtures.channel(id: "c_disc_\(i)", isSubscribed: false))
            }
            try await store.upsertChannels(channels)
            for ch in channels {
                try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
            }

            var videos: [Video] = []
            for i in 0..<60 {
                let subCh = "c_sub_\(i % 4)"
                let discCh = "c_disc_\(i % 4)"
                videos.append(TestFixtures.video(
                    id: "sub_\(i)",
                    channelId: subCh,
                    publishedAt: now - (i + 1) * 1800,
                    rawDurationSec: 1800,
                    viewCount: 100_000 + i * 1_000
                ))
                videos.append(TestFixtures.video(
                    id: "disc_\(i)",
                    channelId: discCh,
                    publishedAt: now - (i + 1) * 1800,
                    rawDurationSec: 1800,
                    viewCount: 100_000 + i * 1_000
                ))
            }
            try await store.upsertVideos(videos)

            let settings = CurationSettings(preferSubscribedRatio: 0.8, dynamicCreatorVariety: true)
            try await store.saveCurationSettings(settings, updatedAt: now)
        }

        try await seed(storeA)
        try await seed(storeB)

        let schedulerA = EPGScheduler(store: storeA, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let schedulerB = EPGScheduler(store: storeB, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        try await schedulerA.rebuildSchedule(now: now)
        try await schedulerB.rebuildSchedule(now: now)

        let slotsA = try await storeA.fetchSlots(forTheme: "t_mix", from: now, to: now + 86_400)
        let slotsB = try await storeB.fetchSlots(forTheme: "t_mix", from: now, to: now + 86_400)

        // 48 slots of 1800s fill 86400s
        #expect(slotsA.count == 48)
        // Reproducibility across independent stores & schedulers
        #expect(slotsA.map(\.videoId) == slotsB.map(\.videoId))
        #expect(slotsA.map(\.startTime) == slotsB.map(\.startTime))
        #expect(slotsA.map(\.endTime) == slotsB.map(\.endTime))

        let subCount = slotsA.filter { $0.videoId.hasPrefix("sub_") }.count
        let discCount = slotsA.filter { $0.videoId.hasPrefix("disc_") }.count
        #expect(subCount > 0)
        #expect(discCount > 0)
        #expect(subCount > discCount)

        // Rebuilding a second time on the same store at the same `now` is 100% idempotent
        try await schedulerA.rebuildSchedule(now: now)
        let slotsA2 = try await storeA.fetchSlots(forTheme: "t_mix", from: now, to: now + 86_400)
        #expect(slotsA2.map(\.videoId) == slotsA.map(\.videoId))
    }

    // MARK: - Creator Cooldown (2-Slot Cooldown + <3 Creators Fallback)

    @Test("Creator cooldown enforces 2 intervening slots when >=3 distinct creators remain and relaxes when <3 remain")
    func creatorCooldownAndFallback() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_var", channelNumber: 4)
        try await store.upsertTheme(theme)

        // 3 creators: C1 has highest scores, C2 medium, C3 lowest
        let c1 = TestFixtures.channel(id: "C1", title: "Alpha", isSubscribed: true, medianViews: 100_000)
        let c2 = TestFixtures.channel(id: "C2", title: "Beta", isSubscribed: true, medianViews: 100_000)
        let c3 = TestFixtures.channel(id: "C3", title: "Gamma", isSubscribed: true, medianViews: 100_000)
        try await store.upsertChannels([c1, c2, c3])
        for ch in [c1, c2, c3] {
            try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        }

        // C1 gets 10 videos, C2 gets 4 videos, C3 gets 2 videos (total 16 videos, 1800s each = 28800s < 86400s).
        // For the first 6 slots, all 3 creators remain so cooldown strictly enforces no repeat within 2 slots.
        // Once C3 is exhausted (only C1 & C2 remain -> < 3 distinct creators), cooldown relaxes and all 16 videos pack.
        var videos: [Video] = []
        for i in 0..<10 {
            videos.append(TestFixtures.video(
                id: "c1_\(i)",
                channelId: "C1",
                publishedAt: now - 3600,
                rawDurationSec: 1800,
                viewCount: 1_000_000,
                likeCount: 100_000
            ))
        }
        for i in 0..<4 {
            videos.append(TestFixtures.video(
                id: "c2_\(i)",
                channelId: "C2",
                publishedAt: now - 7200,
                rawDurationSec: 1800,
                viewCount: 500_000,
                likeCount: 40_000
            ))
        }
        for i in 0..<2 {
            videos.append(TestFixtures.video(
                id: "c3_\(i)",
                channelId: "C3",
                publishedAt: now - 10_800,
                rawDurationSec: 1800,
                viewCount: 100_000,
                likeCount: 5_000
            ))
        }
        try await store.upsertVideos(videos)

        let settings = CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true)
        try await store.saveCurationSettings(settings, updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let slots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        // All 16 videos must be packed (fallback worked after C3 ran out!)
        #expect(slots.count == 16)

        let videoById = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })
        let channelSequence = slots.compactMap { videoById[$0.videoId]?.channelId }
        #expect(channelSequence.count == 16)

        // While all 3 creators still exist (first 6 slots: 2 full rotations of C1, C2, C3),
        // no creator appears in any 3-slot sliding window!
        for i in 0..<6 {
            if i >= 1 {
                #expect(channelSequence[i] != channelSequence[i - 1])
            }
            if i >= 2 {
                #expect(channelSequence[i] != channelSequence[i - 2])
            }
        }
    }

    // MARK: - SponsorBlock Effective Duration & Offline Resilience

    @Test("SponsorBlock prefetch and cache adjust effective_duration_sec and pack slots contiguously")
    func sponsorBlockEffectiveDurationPacking() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_sb", channelNumber: 5)
        try await store.upsertTheme(theme)

        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        let vCached = TestFixtures.video(id: "v_cached", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1000, viewCount: 900_000, likeCount: 90_000)
        let vPrefetch = TestFixtures.video(id: "v_prefetch", channelId: "c1", publishedAt: now - 200, rawDurationSec: 800, viewCount: 100_000, likeCount: 5_000)
        try await store.upsertVideos([vCached, vPrefetch])

        // Pre-cache segments for v_cached: two overlapping auto-skip segments [100, 200] and [150, 260] -> 160s skipped -> effective = 840s
        try await store.replaceSegments(forVideo: "v_cached", segments: [
            SponsorSegment(segmentUUID: "s1", videoId: "v_cached", category: .sponsor, actionType: .skip, startSec: 100, endSec: 200),
            SponsorSegment(segmentUUID: "s2", videoId: "v_cached", category: .selfpromo, actionType: .skip, startSec: 150, endSec: 260)
        ])

        // Provider returns segments for v_prefetch: 120s sponsor (auto-skip) + 30s interaction (seekbarOnly -> NOT subtracted) -> effective = 680s
        let mockProvider = MockSegmentProvider(segmentsByVideoId: [
            "v_prefetch": [
                SponsorSegment(segmentUUID: "p1", videoId: "v_prefetch", category: .sponsor, actionType: .skip, startSec: 60, endSec: 180),
                SponsorSegment(segmentUUID: "p2", videoId: "v_prefetch", category: .interaction, actionType: .skip, startSec: 300, endSec: 330)
            ]
        ])

        let settings = CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: false, sponsorBlockEnabled: true)
        try await store.saveCurationSettings(settings, updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: mockProvider, prefetchSponsorBlockOnSchedule: true)
        try await scheduler.rebuildSchedule(now: now)

        let slots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(slots.count == 2)
        #expect(slots[0].videoId == "v_cached")
        #expect(slots[0].startTime == now)
        #expect(slots[0].endTime == now + 840)
        #expect(slots[1].videoId == "v_prefetch")
        #expect(slots[1].startTime == now + 840)
        #expect(slots[1].endTime == now + 840 + 680)

        // Cached video was NOT re-fetched from network; prefetched video WAS fetched & persisted
        #expect(mockProvider.fetchedVideoIds == ["v_prefetch"])
        let persistedCached = try await store.fetchVideo(id: "v_cached")
        let persistedPrefetch = try await store.fetchVideo(id: "v_prefetch")
        #expect(persistedCached?.effectiveDurationSec == 840)
        #expect(persistedPrefetch?.effectiveDurationSec == 680)
        let savedSegments = try await store.fetchSegments(forVideo: "v_prefetch")
        #expect(savedSegments.count == 2)
    }

    @Test("SponsorBlock network errors are gracefully swallowed so offline scheduling succeeds")
    func offlineSponsorBlockFallback() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_offline", channelNumber: 6)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        let video = TestFixtures.video(id: "v_off", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1200)
        try await store.upsertVideo(video)

        let failingProvider = MockSegmentProvider(errorToThrow: DomainError.networkError("Offline"))
        let scheduler = EPGScheduler(store: store, segmentProvider: failingProvider, prefetchSponsorBlockOnSchedule: true)
        try await scheduler.rebuildSchedule(now: now)

        let slots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(slots.count == 1)
        #expect(slots[0].durationSec == 1200)
    }

    // MARK: - Rolling Horizon Immutability & Cross-Theme 72h Dedup

    @Test("ensureRollingSchedule preserves past & currently airing slots, retains 72h dedup history, prunes >72h, and extends to +24h")
    func rollingHorizonImmutabilityAndPruning() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_roll", channelNumber: 7)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        // 40 videos of 3600s each (40 hours of content)
        let videos = (0..<40).map { i in
            TestFixtures.video(
                id: "v_\(String(format: "%02d", i))",
                channelId: "c1",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 3600,
                viewCount: 100_000 + i * 500
            )
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        // Initial rolling schedule at `now`: packs 24 hourly slots [now .. now + 86400]
        try await scheduler.ensureRollingSchedule(now: now)
        let initialSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(initialSlots.count == 24)
        #expect(initialSlots.first?.startTime == now)
        #expect(initialSlots.last?.endTime == now + 86_400)

        // Advance 3.5 hours (12600s):
        // - 72-hour dedup retention keeps Slot 0 [now .. now+3600] so Rule 6 still sees it!
        // - Slot 3 [now+10800 .. now+14400] is currently airing at now+12600 => PRESERVED!
        // - Horizon extends from now+86400 through now+12600+86400 = now+99000 (4 new hourly slots: 86400..100800)
        let later = now + 12_600
        try await scheduler.ensureRollingSchedule(now: later)
        let extendedSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)

        // All 24 initial slots retained for 72h dedup + 4 new slots => 28 slots
        #expect(extendedSlots.count == 28)
        for i in 0..<24 {
            #expect(extendedSlots[i].videoId == initialSlots[i].videoId)
            #expect(extendedSlots[i].startTime == initialSlots[i].startTime)
            #expect(extendedSlots[i].endTime == initialSlots[i].endTime)
        }
        // Currently airing slot at `later` is untouched
        let airing = try #require(extendedSlots.first { $0.isAiring(at: later) })
        #expect(airing.videoId == initialSlots[3].videoId)
        #expect(airing.startTime == initialSlots[3].startTime)
        // Extended through at least later + 86400
        #expect((extendedSlots.last?.endTime ?? 0) >= later + 86_400)
        // Zero duplicate videos across the extended rolling schedule
        #expect(Set(extendedSlots.map(\.videoId)).count == extendedSlots.count)

        // Advance past 72h + 1h: Slot 0 [now .. now+3600] is now older than 72h and IS pruned!
        let farLater = now + (ConfigConstants.scheduleDedupHours * 3600) + 3600
        try await scheduler.ensureRollingSchedule(now: farLater)
        let postRetentionSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(!postRetentionSlots.contains { $0.startTime == now && $0.videoId == initialSlots[0].videoId })
    }

    @Test("Cross-theme 72h deduplication prevents the same video airing across two themes")
    func crossThemeDeduplication() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let t1 = TestFixtures.theme(id: "t1", channelNumber: 2, name: "Theme One")
        let t2 = TestFixtures.theme(id: "t2", channelNumber: 4, name: "Theme Two")
        try await store.upsertTheme(t1)
        try await store.upsertTheme(t2)

        let ch = TestFixtures.channel(id: "c_shared", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: t1.themeId)
        try await store.assignChannel(ch.channelId, toTheme: t2.themeId)

        let videos = (0..<60).map { i in
            TestFixtures.video(
                id: "shared_\(i)",
                channelId: ch.channelId,
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 3600
            )
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let t1Slots = try await store.fetchSlots(forTheme: "t1", from: now, to: now + 86_400)
        let t2Slots = try await store.fetchSlots(forTheme: "t2", from: now, to: now + 86_400)
        let t1Set = Set(t1Slots.map(\.videoId))
        let t2Set = Set(t2Slots.map(\.videoId))
        #expect(t1Slots.count == 24)
        #expect(t2Slots.count == 24)
        #expect(t1Set.isDisjoint(with: t2Set))
    }

    // MARK: - Mid-Stream Curation & Instant Repair + Undo (Section 7.3)

    @Test("skipCurrentVideo (<15s) marks video dismissed, repairs immediately at now, and Undo restores completely")
    func quickSkipDismissAndUndo() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_skip", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        let videos = (0..<10).map { i in
            TestFixtures.video(
                id: "v_\(i)",
                channelId: "c1",
                title: "Episode \(i)",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 1800,
                viewCount: 100_000 + (10 - i) * 10_000
            )
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let beforeSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        let airingBefore = try #require(beforeSlots.first)
        let skipTime = now + 8 // 8s into the video (< 15s threshold)

        let undoAction = try await scheduler.skipCurrentVideo(
            themeId: theme.themeId,
            videoId: airingBefore.videoId,
            watchedSec: 8,
            now: skipTime
        )

        #expect(undoAction.kind == .skipVideo)
        #expect(undoAction.videoId == airingBefore.videoId)
        #expect(undoAction.expiresAt == skipTime + ConfigConstants.curationActionUndoWindowSec)

        // Video marked dismissed and NO watch_history row created
        let skippedVideo = try #require(try await store.fetchVideo(id: airingBefore.videoId))
        #expect(skippedVideo.isDismissed == true)
        #expect(try await store.fetchWatchHistory(videoId: airingBefore.videoId) == nil)

        // Replacement starts immediately at `skipTime` with a different video
        let afterSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        let replacement = try #require(afterSlots.first { $0.isAiring(at: skipTime) })
        #expect(replacement.startTime == skipTime)
        #expect(replacement.videoId != airingBefore.videoId)
        #expect(!afterSlots.contains { $0.videoId == airingBefore.videoId })

        // Undo restores dismissed = false and exact original schedule
        try await scheduler.undoCurationAction(undoAction, now: skipTime + 2)
        let restoredVideo = try #require(try await store.fetchVideo(id: airingBefore.videoId))
        #expect(restoredVideo.isDismissed == false)
        let restoredSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(restoredSlots.map(\.videoId) == beforeSlots.map(\.videoId))
        #expect(restoredSlots.map(\.startTime) == beforeSlots.map(\.startTime))
        #expect(restoredSlots.map(\.endTime) == beforeSlots.map(\.endTime))
    }

    @Test("skipCurrentVideo (>=15s) records local watch_history, repairs at now, and Undo deletes watch history & restores slots")
    func watchedSkipRecordsHistoryAndUndo() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_skip_watch", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        let videos = (0..<6).map { i in
            TestFixtures.video(
                id: "w_\(i)",
                channelId: "c1",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 1800
            )
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let beforeSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        let airing = try #require(beforeSlots.first)
        let skipTime = now + 45

        let undoAction = try await scheduler.skipCurrentVideo(
            themeId: theme.themeId,
            videoId: airing.videoId,
            watchedSec: 45,
            now: skipTime
        )

        // Not dismissed; instead recorded in watch_history with source == .local, progressSec == 45, percentWatched == 100
        let videoAfter = try #require(try await store.fetchVideo(id: airing.videoId))
        #expect(videoAfter.isDismissed == false)
        let historyEntry = try #require(try await store.fetchWatchHistory(videoId: airing.videoId))
        #expect(historyEntry.source == .local)
        #expect(historyEntry.progressSec == 45)
        #expect(historyEntry.percentWatched == 100)
        #expect(historyEntry.allowReplay == false)

        // Replacement starts immediately at skipTime
        let afterSlots = try await store.fetchSlots(forTheme: theme.themeId, from: skipTime, to: skipTime + 86_400)
        #expect(afterSlots.first?.startTime == skipTime)
        #expect(afterSlots.first?.videoId != airing.videoId)

        // Undo removes local watch history and restores original slots
        try await scheduler.undoCurationAction(undoAction, now: skipTime + 3)
        #expect(try await store.fetchWatchHistory(videoId: airing.videoId) == nil)
        let restoredSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(restoredSlots.map(\.videoId) == beforeSlots.map(\.videoId))
        #expect(restoredSlots.map(\.startTime) == beforeSlots.map(\.startTime))
    }

    @Test("dismissVideo marks dismissed, repairs immediately, and Undo restores cleanly")
    func dismissVideoAndUndo() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_dismiss", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        let videos = (0..<5).map { i in
            TestFixtures.video(id: "d_\(i)", channelId: "c1", publishedAt: now - (i + 1) * 3600, rawDurationSec: 1800)
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let before = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        let current = try #require(before.first)
        let actionTime = now + 120

        let undo = try await scheduler.dismissVideo(themeId: theme.themeId, videoId: current.videoId, now: actionTime)
        #expect(undo.kind == .dismissVideo)
        #expect(try await store.fetchVideo(id: current.videoId)?.isDismissed == true)

        let after = try await store.fetchSlots(forTheme: theme.themeId, from: actionTime, to: actionTime + 86_400)
        #expect(after.first?.startTime == actionTime)
        #expect(after.first?.videoId != current.videoId)

        try await scheduler.undoCurationAction(undo, now: actionTime + 2)
        #expect(try await store.fetchVideo(id: current.videoId)?.isDismissed == false)
        let restored = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(restored.map(\.videoId) == before.map(\.videoId))
    }

    @Test("hideCreatorFromTheme purges creator on target theme only, leaves other themes intact, and Undo restores")
    func hideCreatorFromThemeAndUndo() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let t1 = TestFixtures.theme(id: "t1", channelNumber: 2, name: "Tech")
        let t2 = TestFixtures.theme(id: "t2", channelNumber: 4, name: "Science")
        try await store.upsertTheme(t1)
        try await store.upsertTheme(t2)

        let cHide = TestFixtures.channel(id: "c_hide", title: "Noisy Creator", isSubscribed: true)
        let cKeep = TestFixtures.channel(id: "c_keep", title: "Calm Creator", isSubscribed: true)
        try await store.upsertChannels([cHide, cKeep])
        for t in [t1, t2] {
            try await store.assignChannel(cHide.channelId, toTheme: t.themeId)
            try await store.assignChannel(cKeep.channelId, toTheme: t.themeId)
        }

        var videos: [Video] = []
        for i in 0..<30 {
            videos.append(TestFixtures.video(
                id: "hide_\(i)",
                channelId: cHide.channelId,
                publishedAt: now - 3600 - i * 60,
                rawDurationSec: 3600,
                viewCount: 500_000
            ))
            videos.append(TestFixtures.video(
                id: "keep_\(i)",
                channelId: cKeep.channelId,
                publishedAt: now - 7200 - i * 60,
                rawDurationSec: 3600,
                viewCount: 100_000
            ))
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let t1Before = try await store.fetchSlots(forTheme: "t1", from: Int.min, to: Int.max)
        let t2Before = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)
        let firstT1 = try #require(t1Before.first)
        #expect(firstT1.videoId.hasPrefix("hide_"))
        #expect(t2Before.contains { $0.videoId.hasPrefix("hide_") })

        let hideTime = now + 200
        let undo = try await scheduler.hideCreatorFromTheme(
            themeId: "t1",
            channelId: cHide.channelId,
            currentVideoId: firstT1.videoId,
            now: hideTime
        )

        #expect(undo.kind == .hideCreatorFromTheme)
        let excludedT1 = try await store.fetchExcludedChannelIds(forTheme: "t1")
        let excludedT2 = try await store.fetchExcludedChannelIds(forTheme: "t2")
        #expect(excludedT1.contains(cHide.channelId))
        #expect(!excludedT2.contains(cHide.channelId))

        // Theme 1 has zero active/upcoming slots from cHide and replaced immediately at hideTime
        let t1After = try await store.fetchSlots(forTheme: "t1", from: hideTime, to: hideTime + 86_400)
        #expect(!t1After.isEmpty)
        #expect(t1After.first?.startTime == hideTime)
        #expect(t1After.allSatisfy { $0.videoId.hasPrefix("keep_") })

        // Theme 2 is completely untouched
        let t2After = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)
        #expect(t2After.map(\.videoId) == t2Before.map(\.videoId))

        // Undo removes exclusion and restores Theme 1 slots verbatim
        try await scheduler.undoCurationAction(undo, now: hideTime + 2)
        #expect((try await store.fetchExcludedChannelIds(forTheme: "t1")).isEmpty)
        let t1Restored = try await store.fetchSlots(forTheme: "t1", from: Int.min, to: Int.max)
        #expect(t1Restored.map(\.videoId) == t1Before.map(\.videoId))
        #expect(t1Restored.map(\.startTime) == t1Before.map(\.startTime))
    }

    @Test("blockChannelGlobally purges creator across multiple active themes and Undo restores all affected themes")
    func blockChannelGloballyAcrossThemesAndUndo() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let t1 = TestFixtures.theme(id: "t1", channelNumber: 2, name: "Tech")
        let t2 = TestFixtures.theme(id: "t2", channelNumber: 4, name: "Design")
        try await store.upsertTheme(t1)
        try await store.upsertTheme(t2)

        let cBad = TestFixtures.channel(id: "c_bad", title: "Blocked Creator", isSubscribed: true)
        let cGood1 = TestFixtures.channel(id: "c_good1", title: "Good One", isSubscribed: true)
        let cGood2 = TestFixtures.channel(id: "c_good2", title: "Good Two", isSubscribed: true)
        try await store.upsertChannels([cBad, cGood1, cGood2])
        for t in [t1, t2] {
            for c in [cBad, cGood1, cGood2] {
                try await store.assignChannel(c.channelId, toTheme: t.themeId)
            }
        }

        var videos: [Video] = []
        for i in 0..<30 {
            videos.append(TestFixtures.video(id: "bad_\(i)", channelId: cBad.channelId, publishedAt: now - 1000 - i * 60, rawDurationSec: 3600, viewCount: 900_000))
            videos.append(TestFixtures.video(id: "g1_\(i)", channelId: cGood1.channelId, publishedAt: now - 2000 - i * 60, rawDurationSec: 3600, viewCount: 400_000))
            videos.append(TestFixtures.video(id: "g2_\(i)", channelId: cGood2.channelId, publishedAt: now - 3000 - i * 60, rawDurationSec: 3600, viewCount: 200_000))
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let t1Before = try await store.fetchSlots(forTheme: "t1", from: Int.min, to: Int.max)
        let t2Before = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)
        #expect(t1Before.contains { $0.videoId.hasPrefix("bad_") })
        #expect(t2Before.contains { $0.videoId.hasPrefix("bad_") })

        let blockTime = now + 300
        let undo = try await scheduler.blockChannelGlobally(
            channelId: cBad.channelId,
            activeThemeId: "t1",
            currentVideoId: t1Before.first?.videoId,
            now: blockTime
        )

        #expect(undo.kind == .blockChannelGlobally)
        #expect(try await store.fetchChannel(id: cBad.channelId)?.isBlocked == true)

        // Both themes must have ZERO active/upcoming slots from cBad
        let t1After = try await store.fetchSlots(forTheme: "t1", from: blockTime, to: blockTime + 86_400)
        let t2After = try await store.fetchSlots(forTheme: "t2", from: blockTime, to: blockTime + 86_400)
        #expect(!t1After.isEmpty)
        #expect(!t2After.isEmpty)
        #expect(t1After.allSatisfy { !$0.videoId.hasPrefix("bad_") })
        #expect(t2After.allSatisfy { !$0.videoId.hasPrefix("bad_") })
        #expect(t1After.first?.startTime == blockTime)

        // Cross-theme dedup still holds after multi-theme repair
        #expect(Set(t1After.map(\.videoId)).isDisjoint(with: Set(t2After.map(\.videoId))))

        // Undo unblocks channel AND restores BOTH themes' exact prior slots
        try await scheduler.undoCurationAction(undo, now: blockTime + 2)
        #expect(try await store.fetchChannel(id: cBad.channelId)?.isBlocked == false)

        let t1Restored = try await store.fetchSlots(forTheme: "t1", from: Int.min, to: Int.max)
        let t2Restored = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)
        #expect(t1Restored.map(\.videoId) == t1Before.map(\.videoId))
        #expect(t2Restored.map(\.videoId) == t2Before.map(\.videoId))
        #expect(t1Restored.map(\.startTime) == t1Before.map(\.startTime))
        #expect(t2Restored.map(\.startTime) == t2Before.map(\.startTime))
    }

    @Test("blockChannelGlobally preserves currently airing non-blocked slot on secondary theme while purging upcoming blocked slots")
    func blockChannelGloballyPreservesUnaffectedAiringSlot() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let t1 = TestFixtures.theme(id: "t1", channelNumber: 2, name: "Active Theme")
        let t2 = TestFixtures.theme(id: "t2", channelNumber: 4, name: "Secondary Theme")
        try await store.upsertTheme(t1)
        try await store.upsertTheme(t2)

        let cBad = TestFixtures.channel(id: "c_bad", title: "Bad Creator", isSubscribed: true)
        let cGood = TestFixtures.channel(id: "c_good", title: "Good Creator", isSubscribed: true)
        try await store.upsertChannels([cBad, cGood])
        for t in [t1, t2] {
            try await store.assignChannel(cBad.channelId, toTheme: t.themeId)
            try await store.assignChannel(cGood.channelId, toTheme: t.themeId)
        }

        let videos = [
            TestFixtures.video(id: "bad_t1", channelId: "c_bad", publishedAt: now - 100, rawDurationSec: 1800),
            TestFixtures.video(id: "bad_t2", channelId: "c_bad", publishedAt: now - 100, rawDurationSec: 1800),
            TestFixtures.video(id: "good_airing", channelId: "c_good", publishedAt: now - 100, rawDurationSec: 1800),
            TestFixtures.video(id: "good_backup1", channelId: "c_good", publishedAt: now - 200, rawDurationSec: 1800),
            TestFixtures.video(id: "good_backup2", channelId: "c_good", publishedAt: now - 300, rawDurationSec: 1800)
        ]
        try await store.upsertVideos(videos)

        // Seed deterministic pre-existing schedules:
        // t1: bad_t1 currently airing [now .. now+1800]
        // t2: good_airing currently airing [now .. now+1800], bad_t2 upcoming [now+1800 .. now+3600]
        try await store.replaceAllSlots(forTheme: "t1", with: [
            EPGSlot(themeId: "t1", videoId: "bad_t1", startTime: now, endTime: now + 1800, curationScore: 0.9)
        ])
        try await store.replaceAllSlots(forTheme: "t2", with: [
            EPGSlot(themeId: "t2", videoId: "good_airing", startTime: now, endTime: now + 1800, curationScore: 0.9),
            EPGSlot(themeId: "t2", videoId: "bad_t2", startTime: now + 1800, endTime: now + 3600, curationScore: 0.8)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let blockTime = now + 400
        let undo = try await scheduler.blockChannelGlobally(
            channelId: "c_bad",
            activeThemeId: "t1",
            currentVideoId: "bad_t1",
            now: blockTime
        )

        // t1 replaced immediately at blockTime
        let t1After = try await store.fetchSlots(forTheme: "t1", from: Int.min, to: Int.max)
        #expect(t1After.first?.startTime == blockTime)
        #expect(t1After.allSatisfy { $0.videoId != "bad_t1" && $0.videoId != "bad_t2" })

        // t2 kept good_airing [now .. now+1800] intact, purged bad_t2, and backfilled at now+1800
        let t2After = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)
        #expect(t2After.first?.videoId == "good_airing")
        #expect(t2After.first?.startTime == now)
        #expect(t2After.first?.endTime == now + 1800)
        #expect(t2After.allSatisfy { $0.videoId != "bad_t2" && $0.videoId != "bad_t1" })
        if t2After.count > 1 {
            #expect(t2After[1].startTime == now + 1800)
        }

        // Undo restores both themes completely
        try await scheduler.undoCurationAction(undo, now: blockTime + 2)
        let t1Restored = try await store.fetchSlots(forTheme: "t1", from: Int.min, to: Int.max)
        let t2Restored = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)
        #expect(t1Restored.map(\.videoId) == ["bad_t1"])
        #expect(t2Restored.map(\.videoId) == ["good_airing", "bad_t2"])
    }

    @Test("skipCurrentVideo replaces with a different video even when doNotReplayWatched is false")
    func skipCurrentVideoAdvancesWhenDoNotReplayDisabled() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_replay", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel("c1", toTheme: theme.themeId)

        let v1 = TestFixtures.video(id: "top_vid", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1800, viewCount: 5_000_000, likeCount: 500_000)
        let v2 = TestFixtures.video(id: "next_vid", channelId: "c1", publishedAt: now - 500, rawDurationSec: 1800, viewCount: 50_000, likeCount: 1_000)
        try await store.upsertVideos([v1, v2])

        let settings = CurationSettings(doNotReplayWatched: false, preferSubscribedRatio: 1.0)
        try await store.saveCurationSettings(settings, updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)
        let before = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(before.first?.videoId == "top_vid")

        let skipTime = now + 60
        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "top_vid", watchedSec: 60, now: skipTime)
        let after = try await store.fetchSlots(forTheme: theme.themeId, from: skipTime, to: skipTime + 86_400)
        #expect(after.first?.videoId == "next_vid")
        #expect(after.first?.startTime == skipTime)
    }

    @Test("replaceUnplayableVideo marks video unavailable, repairs immediately, and returns replacement EPGSlot")
    func replaceUnplayableVideoFlow() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_unplay", channelNumber: 8)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        let v1 = TestFixtures.video(id: "broken_vid", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1800, viewCount: 900_000)
        let v2 = TestFixtures.video(id: "backup_vid", channelId: "c1", publishedAt: now - 200, rawDurationSec: 1800, viewCount: 100_000)
        try await store.upsertVideos([v1, v2])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let repairTime = now + 50
        let replacement = try await scheduler.replaceUnplayableVideo(
            themeId: theme.themeId,
            videoId: "broken_vid",
            now: repairTime
        )

        let slot = try #require(replacement)
        #expect(slot.videoId == "backup_vid")
        #expect(slot.startTime == repairTime)
        #expect(slot.endTime == repairTime + 1800)
        #expect(slot.slotId != nil)
        #expect(try await store.fetchVideo(id: "broken_vid")?.isUnavailable == true)

        // When no backup video remains, replacing the last video returns nil cleanly
        let noMore = try await scheduler.replaceUnplayableVideo(
            themeId: theme.themeId,
            videoId: "backup_vid",
            now: repairTime + 10
        )
        #expect(noMore == nil)
        #expect(try await store.fetchVideo(id: "backup_vid")?.isUnavailable == true)
    }

    @Test("rebuildSchedule(forTheme:) rebuilds only the requested theme and preserves other themes")
    func rebuildSingleThemePreservesOthers() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let t1 = TestFixtures.theme(id: "t1", channelNumber: 2, name: "Tech")
        let t2 = TestFixtures.theme(id: "t2", channelNumber: 4, name: "Music")
        try await store.upsertTheme(t1)
        try await store.upsertTheme(t2)

        let c1 = TestFixtures.channel(id: "c1", isSubscribed: true)
        let c2 = TestFixtures.channel(id: "c2", isSubscribed: true)
        try await store.upsertChannels([c1, c2])
        try await store.assignChannel("c1", toTheme: "t1")
        try await store.assignChannel("c2", toTheme: "t2")

        var videos: [Video] = []
        for i in 0..<10 {
            videos.append(TestFixtures.video(id: "t1_v\(i)", channelId: "c1", publishedAt: now - i * 3600, rawDurationSec: 3600))
            videos.append(TestFixtures.video(id: "t2_v\(i)", channelId: "c2", publishedAt: now - i * 3600, rawDurationSec: 3600))
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)
        let t2Initial = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)

        // Add a brand-new high-view video to t1 and rebuild ONLY t1 at now + 600
        let viral = TestFixtures.video(id: "t1_viral", channelId: "c1", publishedAt: now + 500, rawDurationSec: 3600, viewCount: 9_000_000, likeCount: 900_000)
        try await store.upsertVideo(viral)
        try await scheduler.rebuildSchedule(forTheme: "t1", now: now + 600)

        let t1Rebuilt = try await store.fetchSlots(forTheme: "t1", from: now + 600, to: now + 600 + 86_400)
        let t2After = try await store.fetchSlots(forTheme: "t2", from: Int.min, to: Int.max)
        #expect(t1Rebuilt.first?.videoId == "t1_viral")
        #expect(t1Rebuilt.first?.startTime == now + 600)
        #expect(t2After.map(\.videoId) == t2Initial.map(\.videoId))
        #expect(t2After.map(\.startTime) == t2Initial.map(\.startTime))
    }

    @Test("rebuildSchedule(forTheme:) throws DomainError.notFound for unknown theme")
    func unknownThemeThrowsNotFound() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        await #expect(throws: DomainError.notFound("Theme 'missing-theme' not found.")) {
            try await scheduler.rebuildSchedule(forTheme: "missing-theme", now: now)
        }
    }

    // MARK: - Audit Regression Tests (#15, #16, #72, #73, #74, #75, #76, #77)

    @Test("ensureRollingSchedule(now:preservingActiveVideo:) preserves active slot and preceding eligible slots when a later slot becomes watched")
    func ensureRollingSchedulePreservesActiveAndPrecedingEligibleSlots() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_preserve", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel("c1", toTheme: theme.themeId)

        let videos = (0..<6).map { i in
            TestFixtures.video(
                id: "v_\(i)",
                channelId: "c1",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 3600,
                viewCount: 500_000 - i * 10_000
            )
        }
        try await store.upsertVideos(videos)

        // Pre-seed deterministic schedule:
        // slot 0 [now - 300 .. now + 3300]: v_0 (actively playing, ALSO marked watched via >= 60s rule)
        // slot 1 [now + 3300 .. now + 6900]: v_1 (eligible)
        // slot 2 [now + 6900 .. now + 10500]: v_2 (watched via >= 60s rule with 1% progress -> ineligible!)
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "v_0", startTime: now - 300, endTime: now + 3300, curationScore: 0.95),
            EPGSlot(themeId: theme.themeId, videoId: "v_1", startTime: now + 3300, endTime: now + 6900, curationScore: 0.90),
            EPGSlot(themeId: theme.themeId, videoId: "v_2", startTime: now + 6900, endTime: now + 10500, curationScore: 0.85)
        ])

        // Mark both v_0 (active) and v_2 (slot 2) as locally watched via 65s (< 15% of 3600s).
        try await store.upsertWatchHistoryBatch([
            WatchHistoryEntry(videoId: "v_0", watchedAt: now - 60, progressSec: 65, percentWatched: 1, allowReplay: false, source: .local),
            WatchHistoryEntry(videoId: "v_2", watchedAt: now - 30, progressSec: 65, percentWatched: 1, allowReplay: false, source: .local)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.ensureRollingSchedule(
            now: now,
            preservingActiveVideo: (themeId: theme.themeId, videoId: "v_0")
        )

        let after = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        try #require(after.count >= 3)
        // Slot 0 (active) and Slot 1 (preceding eligible) MUST remain verbatim!
        #expect(after[0].videoId == "v_0")
        #expect(after[0].startTime == now - 300)
        #expect(after[0].endTime == now + 3300)
        #expect(after[1].videoId == "v_1")
        #expect(after[1].startTime == now + 3300)
        #expect(after[1].endTime == now + 6900)
        // Slot 2 onward starts at slot 2's original startTime, evicts v_2, and never duplicates v_0 or v_1.
        #expect(after[2].startTime == now + 6900)
        #expect(!after.contains { $0.videoId == "v_2" })
        #expect(Set(after.map(\.videoId)).count == after.count)
    }

    @Test("ensureRollingSchedule(now:preservingActiveVideo:) preserves slot 0 when slot 1 immediately after becomes watched")
    func ensureRollingSchedulePreservesActiveWhenSlot1Ineligible() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_pres_s1", channelNumber: 3)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel("c1", toTheme: theme.themeId)

        let videos = (0..<5).map { i in
            TestFixtures.video(id: "sv_\(i)", channelId: "c1", publishedAt: now - (i + 1) * 3600, rawDurationSec: 1800)
        }
        try await store.upsertVideos(videos)

        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "sv_0", startTime: now - 100, endTime: now + 1700, curationScore: 0.9),
            EPGSlot(themeId: theme.themeId, videoId: "sv_1", startTime: now + 1700, endTime: now + 3500, curationScore: 0.8)
        ])
        try await store.upsertWatchHistory(
            WatchHistoryEntry(videoId: "sv_1", watchedAt: now - 10, progressSec: 90, percentWatched: 5, allowReplay: false, source: .local)
        )

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.ensureRollingSchedule(
            now: now,
            preservingActiveVideo: (themeId: theme.themeId, videoId: "sv_0")
        )

        let after = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        try #require(after.count >= 2)
        #expect(after[0].videoId == "sv_0")
        #expect(after[0].startTime == now - 100)
        #expect(after[0].endTime == now + 1700)
        #expect(after[1].startTime == now + 1700)
        #expect(after[1].videoId != "sv_1")
        #expect(!after.contains { $0.videoId == "sv_1" })
        #expect(Set(after.map(\.videoId)).count == after.count)
    }

    @Test("hideCreatorFromTheme and blockChannelGlobally do NOT interrupt unrelated active currentVideoId from another channel")
    func hideAndBlockDoNotInterruptUnrelatedActiveCreator() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let t1 = TestFixtures.theme(id: "t1", channelNumber: 2, name: "Tech")
        try await store.upsertTheme(t1)

        let chA = TestFixtures.channel(id: "UC_A", title: "Creator A", isSubscribed: true)
        let chB = TestFixtures.channel(id: "UC_B", title: "Creator B", isSubscribed: true)
        let chC = TestFixtures.channel(id: "UC_C", title: "Creator C", isSubscribed: true)
        try await store.upsertChannels([chA, chB, chC])
        for ch in [chA, chB, chC] {
            try await store.assignChannel(ch.channelId, toTheme: t1.themeId)
        }

        let videos = [
            TestFixtures.video(id: "vid_A1", channelId: "UC_A", publishedAt: now - 100, rawDurationSec: 1800),
            TestFixtures.video(id: "vid_B1", channelId: "UC_B", publishedAt: now - 200, rawDurationSec: 1800),
            TestFixtures.video(id: "vid_C1", channelId: "UC_C", publishedAt: now - 300, rawDurationSec: 1800),
            TestFixtures.video(id: "vid_C2", channelId: "UC_C", publishedAt: now - 400, rawDurationSec: 1800)
        ]
        try await store.upsertVideos(videos)

        try await store.replaceAllSlots(forTheme: t1.themeId, with: [
            EPGSlot(themeId: t1.themeId, videoId: "vid_A1", startTime: now, endTime: now + 1800, curationScore: 0.9),
            EPGSlot(themeId: t1.themeId, videoId: "vid_B1", startTime: now + 1800, endTime: now + 3600, curationScore: 0.8)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let actionTime = now + 200

        // Hide Creator B while Creator A's vid_A1 is playing.
        let hideUndo = try await scheduler.hideCreatorFromTheme(
            themeId: t1.themeId,
            channelId: "UC_B",
            currentVideoId: "vid_A1",
            now: actionTime
        )
        let afterHide = try await store.fetchSlots(forTheme: t1.themeId, from: Int.min, to: Int.max)
        #expect(afterHide.first?.videoId == "vid_A1")
        #expect(afterHide.first?.startTime == now)
        #expect(afterHide.first?.endTime == now + 1800)
        #expect(!afterHide.contains { $0.videoId == "vid_B1" })
        #expect(afterHide.count >= 2)
        #expect(afterHide[1].startTime == now + 1800)

        // Undo hide so vid_B1 returns, then test blockChannelGlobally with unrelated currentVideoId.
        try await scheduler.undoCurationAction(hideUndo, now: actionTime + 1)
        _ = try await scheduler.blockChannelGlobally(
            channelId: "UC_B",
            activeThemeId: t1.themeId,
            currentVideoId: "vid_A1",
            now: actionTime + 2
        )
        let afterBlock = try await store.fetchSlots(forTheme: t1.themeId, from: Int.min, to: Int.max)
        #expect(afterBlock.first?.videoId == "vid_A1")
        #expect(afterBlock.first?.startTime == now)
        #expect(afterBlock.first?.endTime == now + 1800)
        #expect(!afterBlock.contains { $0.videoId == "vid_B1" })
    }

    @Test("skipCurrentVideo(scope: .once) advances through distinct videos without 2-video ping-pong, clears on Undo, and expires after cooldown")
    func skipOnceAdvancesDistinctVideosWithoutPingPong() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_once", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel("c1", toTheme: theme.themeId)

        let videos = (0..<4).map { i in
            TestFixtures.video(
                id: "once_\(i)",
                channelId: "c1",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 1800,
                viewCount: 1_000_000 - i * 100_000
            )
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let v0 = try #require((try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)).first?.videoId)
        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: v0, scope: .once, now: now + 5)

        let v1 = try #require((try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)).first?.videoId)
        #expect(v1 != v0)
        // `.once` must NOT dismiss or write watch_history.
        #expect(try await store.fetchVideo(id: v0)?.isDismissed == false)
        #expect(try await store.fetchWatchHistory(videoId: v0) == nil)

        let undoSecondSkip = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: v1, scope: .once, now: now + 10)
        let v2 = try #require((try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)).first?.videoId)
        #expect(v2 != v0)
        #expect(v2 != v1)

        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: v2, scope: .once, now: now + 15)
        let v3 = try #require((try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)).first?.videoId)
        #expect(Set([v0, v1, v2, v3]).count == 4)

        // Undoing the second skip clears v1's session cooldown and restores its slot snapshot.
        try await scheduler.undoCurationAction(undoSecondSkip, now: now + 12)
        let restoredFirst = try #require((try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)).first?.videoId)
        #expect(restoredFirst == v1)

        // After 6h cooldown expires, v0 becomes eligible again on rebuild.
        let afterCooldown = now + EPGScheduler.onceSkipCooldownSec + 60
        try await scheduler.rebuildSchedule(now: afterCooldown)
        let slotsAfterCooldown = try await store.fetchSlots(forTheme: theme.themeId, from: afterCooldown, to: afterCooldown + 86_400)
        #expect(slotsAfterCooldown.contains { $0.videoId == v0 })
    }

    @Test("Undo enforces expiresAt, is idempotent on double-invoke, preserves pre-existing state on stateless fallback, and caps undo records at 64")
    func undoHygieneExpiryIdempotencyAndCap() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_undo", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        let chOther = TestFixtures.channel(id: "c_unused", isSubscribed: true)
        try await store.upsertChannels([ch, chOther])
        try await store.assignChannel("c1", toTheme: theme.themeId)

        let videos = (0..<70).map { i in
            TestFixtures.video(id: "u_\(i)", channelId: "c1", publishedAt: now - (i + 1) * 3600, rawDurationSec: 1800)
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        // 1. Expired undo must be ignored.
        let firstSlot = try #require((try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)).first)
        let expiredAction = try await scheduler.dismissVideo(themeId: theme.themeId, videoId: firstSlot.videoId, now: now + 10)
        try await scheduler.undoCurationAction(expiredAction, now: expiredAction.expiresAt)
        #expect(try await store.fetchVideo(id: firstSlot.videoId)?.isDismissed == true)

        // 2. Double-clicking Undo on a `.once` skip must NOT wipe pre-existing watch_history or 30-day snoozes.
        let secondSlot = try #require((try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)).first)
        let preExistingWatch = WatchHistoryEntry(
            videoId: secondSlot.videoId,
            watchedAt: now - 500,
            progressSec: 30,
            percentWatched: 5,
            allowReplay: true,
            source: .local
        )
        try await store.upsertWatchHistory(preExistingWatch)
        let onceAction = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: secondSlot.videoId, scope: .once, now: now + 20)
        try await scheduler.undoCurationAction(onceAction, now: now + 21)
        try await scheduler.undoCurationAction(onceAction, now: now + 22) // Duplicate invoke
        #expect(try await store.fetchWatchHistory(videoId: secondSlot.videoId) == preExistingWatch)

        // 3. Stateless fallback on a fresh EPGScheduler instance must NOT wipe pre-existing watch_history.
        let freshScheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await freshScheduler.undoCurationAction(onceAction, now: now + 23)
        #expect(try await store.fetchWatchHistory(videoId: secondSlot.videoId) == preExistingWatch)

        // 4. Undoing hideCreatorFromTheme when creator had NO affected slots must NOT wipe newly scheduled slots.
        let slotsBeforeUnrelatedHide = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        let noOpHide = try await scheduler.hideCreatorFromTheme(
            themeId: theme.themeId,
            channelId: "c_unused",
            currentVideoId: nil,
            now: now + 30
        )
        try await scheduler.undoCurationAction(noOpHide, now: now + 31)
        let slotsAfterUnrelatedHideUndo = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(slotsAfterUnrelatedHideUndo.map(\.videoId) == slotsBeforeUnrelatedHide.map(\.videoId))

        // 5. Undo record dictionary stays capped at 64 entries.
        for i in 0..<70 {
            _ = try await scheduler.skipCurrentVideo(
                themeId: theme.themeId,
                videoId: "u_\(i)",
                scope: .once,
                now: now + 100
            )
        }
        let storedCount = await scheduler.storedUndoRecordCountForTesting
        #expect(storedCount <= 64)
    }

    @Test("Actor serialization gate prevents concurrent ensureRollingSchedule from clobbering curation actions or snoozes")
    func actorGateSerializesConcurrentMutations() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_conc", channelNumber: 2)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel("c1", toTheme: theme.themeId)

        let videos = (0..<6).map { i in
            TestFixtures.video(
                id: "conc_\(i)",
                channelId: "c1",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 3600,
                viewCount: 500_000 - i * 10_000
            )
        }
        try await store.upsertVideos(videos)

        // Slow SponsorBlock provider forces await suspension inside ensureRollingSchedule.
        let slowProvider = MockSegmentProvider(delayNanoseconds: 25_000_000)
        let scheduler = EPGScheduler(store: store, segmentProvider: slowProvider, prefetchSponsorBlockOnSchedule: true)

        // Launch two concurrent 30-day skips and an ensureRollingSchedule concurrently.
        let tEnsure = Task {
            try await scheduler.ensureRollingSchedule(now: now)
        }
        let tSkipA = Task {
            try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "conc_0", scope: .thirtyDays, now: now + 1)
        }
        let tSkipB = Task {
            try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "conc_1", scope: .thirtyDays, now: now + 2)
        }

        try await tEnsure.value
        _ = try await tSkipA.value
        _ = try await tSkipB.value

        // Both 30-day snoozes must survive in SQLite settings without overwriting each other.
        let snoozeSetting = try #require(try await store.fetchSetting(key: EPGScheduler.localSnoozedVideosSettingKey))
        let snoozeMap = try JSONDecoder().decode([String: Int].self, from: Data(snoozeSetting.valueJSON.utf8))
        #expect(snoozeMap["conc_0"] != nil)
        #expect(snoozeMap["conc_1"] != nil)

        // Final schedule must contain neither snoozed video.
        let finalSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(!finalSlots.contains { $0.videoId == "conc_0" || $0.videoId == "conc_1" })
    }

    @Test("Skipping a future timeline slot preserves earlier slots, repacks from target slot start, and undoes cleanly")
    func skipFutureTimelineSlotPreservesEarlierSlots() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_future_skip", channelNumber: 4)
        try await store.upsertTheme(theme)

        let channels = (1...5).map { TestFixtures.channel(id: "ch_\($0)", title: "Creator \($0)", isSubscribed: true) }
        try await store.upsertChannels(channels)
        for ch in channels {
            try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        }

        let videos = (0..<8).map { i in
            TestFixtures.video(
                id: "vf_\(i)",
                channelId: channels[i % channels.count].channelId,
                title: "Future Video \(i)",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 1800,
                viewCount: 200_000 - i * 5_000
            )
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let initialSlots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(initialSlots.count >= 4)
        let slot0 = initialSlots[0]
        let slot1 = initialSlots[1]
        let slot2 = initialSlots[2]
        #expect(slot2.startTime > now)

        // Skip future slot2 for 30 days (right-click in timeline).
        let undoAction = try await scheduler.skipCurrentVideo(
            themeId: theme.themeId,
            videoId: slot2.videoId,
            scope: .thirtyDays,
            now: now + 60
        )

        let afterSkip = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(afterSkip.count >= 3)
        // Currently airing slot0 and earlier queued slot1 MUST remain untouched!
        #expect(afterSkip[0].videoId == slot0.videoId)
        #expect(afterSkip[0].startTime == slot0.startTime)
        #expect(afterSkip[1].videoId == slot1.videoId)
        #expect(afterSkip[1].startTime == slot1.startTime)
        // Skipped future slot2 MUST be gone and replaced starting at slot2.startTime.
        #expect(!afterSkip.contains { $0.videoId == slot2.videoId })
        #expect(afterSkip[2].startTime == slot2.startTime)

        // Undo restores the exact original queue including slot2.
        try await scheduler.undoCurationAction(undoAction, now: now + 62)
        let afterUndo = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(afterUndo.map(\.videoId) == initialSlots.map(\.videoId))
    }

    @Test("Blocking a channel globally removes ALL scheduled videos from that channel across every theme")
    func blockChannelGloballyRemovesAllScheduledVideosAcrossAllThemes() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme1 = TestFixtures.theme(id: "t_blk_1", channelNumber: 2, name: "All Subs")
        let theme2 = TestFixtures.theme(id: "t_blk_2", channelNumber: 4, name: "Tech")
        try await store.upsertTheme(theme1)
        try await store.upsertTheme(theme2)

        let blockedCh = TestFixtures.channel(id: "UC_BAD", title: "Noisy Channel", isSubscribed: true)
        let goodCh1 = TestFixtures.channel(id: "UC_GOOD1", title: "Good Channel 1", isSubscribed: true)
        let goodCh2 = TestFixtures.channel(id: "UC_GOOD2", title: "Good Channel 2", isSubscribed: true)
        try await store.upsertChannels([blockedCh, goodCh1, goodCh2])

        try await store.assignChannel(blockedCh.channelId, toTheme: theme1.themeId)
        try await store.assignChannel(blockedCh.channelId, toTheme: theme2.themeId)
        try await store.assignChannel(goodCh1.channelId, toTheme: theme1.themeId)
        try await store.assignChannel(goodCh2.channelId, toTheme: theme2.themeId)

        let badVideos = (0..<6).map { i in
            TestFixtures.video(
                id: "bad_\(i)",
                channelId: blockedCh.channelId,
                title: "Bad Video \(i)",
                publishedAt: now - (i + 1) * 1800,
                rawDurationSec: 1200,
                viewCount: 900_000
            )
        }
        let goodVideos = (0..<8).map { i in
            TestFixtures.video(
                id: "good_\(i)",
                channelId: i % 2 == 0 ? goodCh1.channelId : goodCh2.channelId,
                title: "Good Video \(i)",
                publishedAt: now - (i + 1) * 2000,
                rawDurationSec: 1200,
                viewCount: 100_000
            )
        }
        try await store.upsertVideos(badVideos + goodVideos)

        // Seed multiple videos from UC_BAD interleaved across BOTH themes (airing + future slots).
        try await store.replaceAllSlots(forTheme: theme1.themeId, with: [
            EPGSlot(themeId: theme1.themeId, videoId: "good_0", startTime: now - 100, endTime: now + 1100, curationScore: 0.8),
            EPGSlot(themeId: theme1.themeId, videoId: "bad_0", startTime: now + 1100, endTime: now + 2300, curationScore: 0.9),
            EPGSlot(themeId: theme1.themeId, videoId: "good_1", startTime: now + 2300, endTime: now + 3500, curationScore: 0.8),
            EPGSlot(themeId: theme1.themeId, videoId: "bad_1", startTime: now + 3500, endTime: now + 4700, curationScore: 0.9),
            EPGSlot(themeId: theme1.themeId, videoId: "bad_2", startTime: now + 4700, endTime: now + 5900, curationScore: 0.9)
        ])
        try await store.replaceAllSlots(forTheme: theme2.themeId, with: [
            EPGSlot(themeId: theme2.themeId, videoId: "bad_3", startTime: now - 100, endTime: now + 1100, curationScore: 0.9),
            EPGSlot(themeId: theme2.themeId, videoId: "good_2", startTime: now + 1100, endTime: now + 2300, curationScore: 0.8),
            EPGSlot(themeId: theme2.themeId, videoId: "bad_4", startTime: now + 2300, endTime: now + 3500, curationScore: 0.9)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        _ = try await scheduler.blockChannelGlobally(
            channelId: blockedCh.channelId,
            activeThemeId: theme2.themeId,
            currentVideoId: "bad_3",
            now: now
        )

        let badIds = Set(badVideos.map(\.videoId))
        let slotsT1 = try await store.fetchSlots(forTheme: theme1.themeId, from: now, to: now + 86_400)
        let slotsT2 = try await store.fetchSlots(forTheme: theme2.themeId, from: now, to: now + 86_400)

        // ZERO videos from UC_BAD may remain anywhere on ANY theme timeline!
        #expect(slotsT1.allSatisfy { !badIds.contains($0.videoId) })
        #expect(slotsT2.allSatisfy { !badIds.contains($0.videoId) })
        // Preserved earlier unrelated slot on theme1 remains intact!
        #expect(slotsT1.first?.videoId == "good_0")
        // Active slot on theme2 was replaced immediately!
        #expect(!slotsT2.isEmpty)
    }

    @Test("Strict creator non-adjacency holds for 2-creator themes, rolling 24h top-ups, active-slot skips, and airing evictions")
    func strictCreatorNonAdjacencyForTwoCreatorsRollingTopUpAndActiveSkip() async throws {
        // MARK: Part 1 & 2 & 3 — 2-Creator Theme: Initial 24h, Rolling 24h Top-Up, and Active-Slot Skip
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_two_creators", channelNumber: 10, name: "Two Creators")
        try await store.upsertTheme(theme)

        // C_ALPHA has dramatically higher views/likes so score alone would schedule C_ALPHA back-to-back.
        let chAlpha = TestFixtures.channel(id: "C_ALPHA", title: "Alpha Channel", isSubscribed: true, medianViews: 1_000_000)
        let chBeta = TestFixtures.channel(id: "C_BETA", title: "Beta Channel", isSubscribed: true, medianViews: 10_000)
        try await store.upsertChannels([chAlpha, chBeta])
        try await store.assignChannel(chAlpha.channelId, toTheme: theme.themeId)
        try await store.assignChannel(chBeta.channelId, toTheme: theme.themeId)

        var videos: [Video] = []
        for i in 0..<24 {
            videos.append(TestFixtures.video(
                id: "alpha_\(String(format: "%02d", i))",
                channelId: chAlpha.channelId,
                publishedAt: now - (i + 1) * 1800,
                rawDurationSec: 3600,
                viewCount: 5_000_000 - i * 10_000,
                likeCount: 400_000 - i * 1_000
            ))
            videos.append(TestFixtures.video(
                id: "beta_\(String(format: "%02d", i))",
                channelId: chBeta.channelId,
                publishedAt: now - (i + 1) * 1800 - 900,
                rawDurationSec: 3600,
                viewCount: 50_000 - i * 500,
                likeCount: 1_000
            ))
        }
        try await store.upsertVideos(videos)
        let channelByVideoId = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0.channelId) })

        let settings = CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true)
        try await store.saveCurationSettings(settings, updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        // 1. Initial 24h schedule on a 2-creator theme must NEVER repeat a channel back-to-back.
        try await scheduler.rebuildSchedule(now: now)
        let initialSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(initialSlots.count == 24)
        for i in 1..<initialSlots.count {
            let prevChannel = try #require(channelByVideoId[initialSlots[i - 1].videoId])
            let currChannel = try #require(channelByVideoId[initialSlots[i].videoId])
            #expect(currChannel != prevChannel, "Back-to-back channel \(currChannel) at initial slot \(i)")
        }

        // 2. Rolling 24h top-up (+6h) must preserve strict non-adjacency across the boundary and tail.
        let topUpTime = now + 6 * 3600
        try await scheduler.ensureRollingSchedule(now: topUpTime)
        let toppedUpSlots = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(toppedUpSlots.count >= 25)
        for i in 1..<toppedUpSlots.count {
            let prevChannel = try #require(channelByVideoId[toppedUpSlots[i - 1].videoId])
            let currChannel = try #require(channelByVideoId[toppedUpSlots[i].videoId])
            #expect(currChannel != prevChannel, "Back-to-back channel \(currChannel) at topped-up slot \(i)")
        }

        // 3. Active-slot quick skip (dismissed so absent from fetchCandidateVideos) must NOT
        //    replace with the just-skipped creator AND must keep strict alternation afterward.
        let skipTime = topUpTime + 120
        let airingBeforeSkip = try #require(toppedUpSlots.first { $0.isAiring(at: skipTime) })
        let skippedChannel = try #require(channelByVideoId[airingBeforeSkip.videoId])

        _ = try await scheduler.skipCurrentVideo(
            themeId: theme.themeId,
            videoId: airingBeforeSkip.videoId,
            watchedSec: 5, // < 15s -> marks video dismissed!
            now: skipTime
        )

        let afterSkipSlots = try await store.fetchSlots(forTheme: theme.themeId, from: skipTime, to: skipTime + 86_400)
        let replacement = try #require(afterSkipSlots.first { $0.isAiring(at: skipTime) })
        let replacementChannel = try #require(channelByVideoId[replacement.videoId])
        #expect(replacementChannel != skippedChannel, "Active-slot skip repeated creator \(skippedChannel)")
        // Verify non-adjacency across the newly packed slots while both creators still have videos.
        let nonAdjacentPrefixCount = min(afterSkipSlots.count, 10)
        for i in 1..<nonAdjacentPrefixCount {
            let prevChannel = try #require(channelByVideoId[afterSkipSlots[i - 1].videoId])
            let currChannel = try #require(channelByVideoId[afterSkipSlots[i].videoId])
            #expect(currChannel != prevChannel, "Back-to-back channel \(currChannel) after skip at slot \(i)")
        }

        // MARK: Part 4 — 3-Creator Active-Slot Skip & Airing Ineligible Eviction Avoid BOTH Preceding & Replaced Creator
        let store3 = try SQLiteDatabaseStore(inMemory: true)
        let theme3 = TestFixtures.theme(id: "t_three_creators", channelNumber: 12, name: "Three Creators")
        try await store3.upsertTheme(theme3)

        let c1 = TestFixtures.channel(id: "C1", title: "Creator 1", isSubscribed: true, medianViews: 1_000_000)
        let c2 = TestFixtures.channel(id: "C2", title: "Creator 2", isSubscribed: true, medianViews: 500_000)
        let c3 = TestFixtures.channel(id: "C3", title: "Creator 3", isSubscribed: true, medianViews: 100_000)
        try await store3.upsertChannels([c1, c2, c3])
        for ch in [c1, c2, c3] {
            try await store3.assignChannel(ch.channelId, toTheme: theme3.themeId)
        }

        let videos3 = [
            TestFixtures.video(id: "c1_past", channelId: "C1", publishedAt: now - 3600, rawDurationSec: 1800, viewCount: 2_000_000, likeCount: 200_000),
            TestFixtures.video(id: "c1_top", channelId: "C1", publishedAt: now - 1800, rawDurationSec: 1800, viewCount: 5_000_000, likeCount: 500_000),
            TestFixtures.video(id: "c2_airing", channelId: "C2", publishedAt: now - 3000, rawDurationSec: 1800, viewCount: 1_000_000, likeCount: 80_000),
            TestFixtures.video(id: "c2_backup", channelId: "C2", publishedAt: now - 2400, rawDurationSec: 1800, viewCount: 1_500_000, likeCount: 100_000),
            TestFixtures.video(id: "c3_only", channelId: "C3", publishedAt: now - 7200, rawDurationSec: 1800, viewCount: 10_000, likeCount: 500)
        ]
        try await store3.upsertVideos(videos3)
        try await store3.saveCurationSettings(settings, updatedAt: now)

        // Seed past Slot 0 (C1) and currently airing Slot 1 (C2).
        try await store3.replaceAllSlots(forTheme: theme3.themeId, with: [
            EPGSlot(themeId: theme3.themeId, videoId: "c1_past", startTime: now - 1800, endTime: now, curationScore: 0.9),
            EPGSlot(themeId: theme3.themeId, videoId: "c2_airing", startTime: now, endTime: now + 1800, curationScore: 0.85)
        ])

        let scheduler3 = EPGScheduler(store: store3, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let undo3 = try await scheduler3.skipCurrentVideo(
            themeId: theme3.themeId,
            videoId: "c2_airing",
            scope: .once,
            now: now + 100
        )

        // Replacement at now+100 must avoid BOTH preceding C1 and just-skipped C2 -> picks C3!
        let slotsAfter3Skip = try await store3.fetchSlots(forTheme: theme3.themeId, from: now + 100, to: now + 86_400)
        #expect(slotsAfter3Skip.first?.videoId == "c3_only")

        // Restore original slots, mark airing c2_airing dismissed, and trigger ensureRollingSchedule eviction.
        try await scheduler3.undoCurationAction(undo3, now: now + 102)
        try await store3.setVideoDismissed(videoId: "c2_airing", isDismissed: true)
        try await scheduler3.ensureRollingSchedule(now: now + 200)

        let slotsAfterEvict = try await store3.fetchSlots(forTheme: theme3.themeId, from: now + 200, to: now + 86_400)
        #expect(slotsAfterEvict.first?.videoId == "c3_only")
    }

    @Test("ensureRollingSchedule evicts an ineligible slot preceding preservedActiveSlot instead of leaving it stranded")
    func ensureRollingScheduleEvictsIneligibleBeforePreservedActiveSlot() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_order_fix", channelNumber: 14)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "c1", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel("c1", toTheme: theme.themeId)

        let videos = [
            TestFixtures.video(id: "bad_early", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1800, isDismissed: true),
            TestFixtures.video(id: "future_preserved", channelId: "c1", publishedAt: now - 200, rawDurationSec: 1800),
            TestFixtures.video(id: "fresh_1", channelId: "c1", publishedAt: now - 300, rawDurationSec: 1800),
            TestFixtures.video(id: "fresh_2", channelId: "c1", publishedAt: now - 400, rawDurationSec: 1800)
        ]
        try await store.upsertVideos(videos)

        // Slot 0 [now - 100 .. now + 500] is ineligible; Slot 1 [now + 500 .. now + 2300] matches preservingActiveVideo
        // (strictly after Slot 0, not airing at `now`).
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "bad_early", startTime: now - 100, endTime: now + 500, curationScore: 0.9),
            EPGSlot(themeId: theme.themeId, videoId: "future_preserved", startTime: now + 500, endTime: now + 2300, curationScore: 0.8)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.ensureRollingSchedule(
            now: now,
            preservingActiveVideo: (themeId: theme.themeId, videoId: "future_preserved")
        )

        let after = try await store.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
        #expect(!after.contains { $0.videoId == "bad_early" })
        #expect(after.first?.startTime == now)
    }

    @Test("blockChannelGlobally clears inactive theme future slots without packing a 24h schedule")
    func blockChannelGloballyClearsInactiveThemeWithoutPacking() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let activeTheme = TestFixtures.theme(id: "t_act", channelNumber: 2, name: "Active")
        var inactiveTheme = TestFixtures.theme(id: "t_inact", channelNumber: 4, name: "Inactive")
        inactiveTheme.isActive = false
        try await store.upsertTheme(activeTheme)
        try await store.upsertTheme(inactiveTheme)

        let badCh = TestFixtures.channel(id: "UC_BAD", isSubscribed: true)
        let goodCh = TestFixtures.channel(id: "UC_GOOD", isSubscribed: true)
        try await store.upsertChannels([badCh, goodCh])
        for t in [activeTheme, inactiveTheme] {
            try await store.assignChannel(badCh.channelId, toTheme: t.themeId)
            try await store.assignChannel(goodCh.channelId, toTheme: t.themeId)
        }

        let videos = [
            TestFixtures.video(id: "bad_act", channelId: badCh.channelId, publishedAt: now - 100, rawDurationSec: 1800),
            TestFixtures.video(id: "bad_inact", channelId: badCh.channelId, publishedAt: now - 150, rawDurationSec: 1800),
            TestFixtures.video(id: "good_1", channelId: goodCh.channelId, publishedAt: now - 200, rawDurationSec: 1800),
            TestFixtures.video(id: "good_2", channelId: goodCh.channelId, publishedAt: now - 300, rawDurationSec: 1800)
        ]
        try await store.upsertVideos(videos)

        try await store.replaceAllSlots(forTheme: activeTheme.themeId, with: [
            EPGSlot(themeId: activeTheme.themeId, videoId: "bad_act", startTime: now, endTime: now + 1800, curationScore: 0.9)
        ])
        try await store.replaceAllSlots(forTheme: inactiveTheme.themeId, with: [
            EPGSlot(themeId: inactiveTheme.themeId, videoId: "bad_inact", startTime: now, endTime: now + 1800, curationScore: 0.9)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let undo = try await scheduler.blockChannelGlobally(
            channelId: badCh.channelId,
            activeThemeId: activeTheme.themeId,
            currentVideoId: "bad_act",
            now: now + 60
        )

        let activeSlots = try await store.fetchSlots(forTheme: activeTheme.themeId, from: Int.min, to: Int.max)
        let inactiveSlots = try await store.fetchSlots(forTheme: inactiveTheme.themeId, from: Int.min, to: Int.max)
        #expect(!activeSlots.isEmpty)
        #expect(activeSlots.allSatisfy { $0.videoId != "bad_act" && $0.videoId != "bad_inact" })
        // Inactive theme had its affected future slots cleared without packing new 24h slots.
        #expect(inactiveSlots.isEmpty)

        // Undo still restores both themes cleanly.
        try await scheduler.undoCurationAction(undo, now: now + 62)
        let restoredInactive = try await store.fetchSlots(forTheme: inactiveTheme.themeId, from: Int.min, to: Int.max)
        #expect(restoredInactive.map(\.videoId) == ["bad_inact"])
    }

    @Test("Blocking, hiding, or dismissing the next video never repeats the just-played creator (even via local watch history)")
    func blockingNextVideoNeverRepeatsJustPlayedCreator() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_block_cooldown", channelNumber: 8, name: "Cooldown Test")
        try await store.upsertTheme(theme)

        // Creator A has vastly higher score so without cooldown it would ALWAYS be chosen first.
        let chA = TestFixtures.channel(id: "CH_A", title: "Creator A", isSubscribed: true, medianViews: 5_000_000)
        let chB = TestFixtures.channel(id: "CH_B", title: "Creator B", isSubscribed: true, medianViews: 500_000)
        let chC = TestFixtures.channel(id: "CH_C", title: "Creator C", isSubscribed: true, medianViews: 10_000)
        try await store.upsertChannels([chA, chB, chC])
        for ch in [chA, chB, chC] {
            try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        }

        let videos = [
            TestFixtures.video(id: "a_just_played", channelId: "CH_A", publishedAt: now - 3600, rawDurationSec: 1200, viewCount: 10_000_000, likeCount: 800_000),
            TestFixtures.video(id: "a_next_huge", channelId: "CH_A", publishedAt: now - 1200, rawDurationSec: 1200, viewCount: 9_000_000, likeCount: 700_000),
            TestFixtures.video(id: "b_to_block", channelId: "CH_B", publishedAt: now - 2400, rawDurationSec: 1200, viewCount: 500_000, likeCount: 25_000),
            TestFixtures.video(id: "c_fresh", channelId: "CH_C", publishedAt: now - 7200, rawDurationSec: 1200, viewCount: 5_000, likeCount: 200)
        ]
        try await store.upsertVideos(videos)
        try await store.saveCurationSettings(CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true), updatedAt: now)

        // Case 1: Only b_to_block is in epg_schedule (preceding slot absent), while a_just_played is in recent local watch_history.
        try await store.upsertWatchHistory(WatchHistoryEntry(
            videoId: "a_just_played",
            watchedAt: now - 10,
            progressSec: 1200,
            percentWatched: 100,
            allowReplay: false,
            source: .local
        ))
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "b_to_block", startTime: now, endTime: now + 1200, curationScore: 0.8)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let blockUndo = try await scheduler.blockChannelGlobally(
            channelId: "CH_B",
            activeThemeId: theme.themeId,
            currentVideoId: "b_to_block",
            now: now + 15
        )
        let slotsAfterBlock = try await store.fetchSlots(forTheme: theme.themeId, from: now + 15, to: now + 86_400)
        #expect(slotsAfterBlock.first?.videoId == "c_fresh")

        // Case 2: Undo block, then hide CH_B from theme -> still picks CH_C (never repeats CH_A).
        try await scheduler.undoCurationAction(blockUndo, now: now + 16)
        let hideUndo = try await scheduler.hideCreatorFromTheme(
            themeId: theme.themeId,
            channelId: "CH_B",
            currentVideoId: "b_to_block",
            now: now + 20
        )
        let slotsAfterHide = try await store.fetchSlots(forTheme: theme.themeId, from: now + 20, to: now + 86_400)
        #expect(slotsAfterHide.first?.videoId == "c_fresh")

        // Case 3: Undo hide, then dismiss b_to_block (CH_B has 0 other videos) -> CH_B must NOT steal Tier-2 cooldown from CH_A!
        try await scheduler.undoCurationAction(hideUndo, now: now + 21)
        _ = try await scheduler.dismissVideo(
            themeId: theme.themeId,
            videoId: "b_to_block",
            now: now + 25
        )
        let slotsAfterDismiss = try await store.fetchSlots(forTheme: theme.themeId, from: now + 25, to: now + 86_400)
        #expect(slotsAfterDismiss.first?.videoId == "c_fresh")
    }

    @Test("Consecutive skips avoid creator ping-pong, mutation gate honors cancellation, and empty-theme block undoes cleanly")
    func consecutiveSkipsCancellableGateAndEmptyThemeBlockUndo() async throws {
        // 1. Consecutive skips across 3 creators must visit all 3 instead of ping-ponging between 2
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_pingpong", channelNumber: 3)
        try await store.upsertTheme(theme)
        let creators = ["C_A", "C_B", "C_C"]
        for c in creators {
            try await store.upsertChannel(TestFixtures.channel(id: c, title: c, isSubscribed: true))
            try await store.assignChannel(c, toTheme: theme.themeId)
        }
        var vids: [Video] = []
        for c in creators {
            for idx in 0..<4 {
                vids.append(TestFixtures.video(
                    id: "\(c)_v\(idx)",
                    channelId: c,
                    publishedAt: now - (idx + 1) * 600,
                    rawDurationSec: 1200,
                    viewCount: c == "C_A" ? 500_000 : (c == "C_B" ? 400_000 : 100_000)
                ))
            }
        }
        try await store.upsertVideos(vids)
        try await store.saveCurationSettings(CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true), updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let slot0 = try #require(try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400).first)
        let ch0 = try #require(try await store.fetchVideo(id: slot0.videoId)?.channelId)

        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: slot0.videoId, scope: .once, now: now + 1)
        let slot1 = try #require(try await store.fetchSlots(forTheme: theme.themeId, from: now + 1, to: now + 86_400).first)
        let ch1 = try #require(try await store.fetchVideo(id: slot1.videoId)?.channelId)
        #expect(ch1 != ch0)

        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: slot1.videoId, scope: .once, now: now + 2)
        let slot2 = try #require(try await store.fetchSlots(forTheme: theme.themeId, from: now + 2, to: now + 86_400).first)
        let ch2 = try #require(try await store.fetchVideo(id: slot2.videoId)?.channelId)
        // Must pick the 3rd creator instead of ping-ponging back to ch0!
        #expect(ch2 != ch1 && ch2 != ch0)

        // 2. blockChannelGlobally on a previously EMPTY active theme restores it to empty [] on Undo
        let emptyStore = try SQLiteDatabaseStore(inMemory: true)
        let emptyTheme = TestFixtures.theme(id: "t_empty_undo", channelNumber: 9)
        try await emptyStore.upsertTheme(emptyTheme)
        try await emptyStore.upsertChannel(TestFixtures.channel(id: "CH_BLOCK", isSubscribed: true))
        try await emptyStore.upsertChannel(TestFixtures.channel(id: "CH_ALT", isSubscribed: true))
        try await emptyStore.assignChannel("CH_BLOCK", toTheme: emptyTheme.themeId)
        try await emptyStore.assignChannel("CH_ALT", toTheme: emptyTheme.themeId)
        try await emptyStore.upsertVideos([
            TestFixtures.video(id: "v_block", channelId: "CH_BLOCK", publishedAt: now - 300, rawDurationSec: 600),
            TestFixtures.video(id: "v_alt", channelId: "CH_ALT", publishedAt: now - 300, rawDurationSec: 600)
        ])
        let emptySched = EPGScheduler(store: emptyStore, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let undoAction = try await emptySched.blockChannelGlobally(
            channelId: "CH_BLOCK",
            activeThemeId: emptyTheme.themeId,
            currentVideoId: "v_block",
            now: now
        )
        #expect(!(try await emptyStore.fetchSlots(forTheme: emptyTheme.themeId, from: Int.min, to: Int.max)).isEmpty)
        try await emptySched.undoCurationAction(undoAction, now: now + 1)
        #expect((try await emptyStore.fetchSlots(forTheme: emptyTheme.themeId, from: Int.min, to: Int.max)).isEmpty)

        // 3. Cancelled queued waiter wakes promptly with CancellationError without corrupting the gate
        let gateStore = try SQLiteDatabaseStore(inMemory: true)
        let gateTheme = TestFixtures.theme(id: "t_gate", channelNumber: 11)
        try await gateStore.upsertTheme(gateTheme)
        try await gateStore.upsertChannel(TestFixtures.channel(id: "CH_G", isSubscribed: true))
        try await gateStore.assignChannel("CH_G", toTheme: gateTheme.themeId)
        try await gateStore.upsertVideo(TestFixtures.video(id: "v_g1", channelId: "CH_G", publishedAt: now - 300, rawDurationSec: 600))
        let slowProvider = MockSegmentProvider(delayNanoseconds: 200_000_000)
        let gateSched = EPGScheduler(store: gateStore, segmentProvider: slowProvider, prefetchSponsorBlockOnSchedule: true)
        let holder = Task { try await gateSched.rebuildSchedule(now: now) }
        try await Task.sleep(for: .milliseconds(15))
        let waiter = Task { try await gateSched.ensureRollingSchedule(now: now + 5) }
        try await Task.sleep(for: .milliseconds(15))
        waiter.cancel()
        let cancelStart = ContinuousClock.now
        do {
            try await waiter.value
            Issue.record("Expected CancellationError for cancelled mutation-gate waiter")
        } catch is CancellationError {
            #expect(ContinuousClock.now - cancelStart < .milliseconds(120))
        }
        try await holder.value
        // Subsequent uncancelled call must acquire and release the gate cleanly
        try await gateSched.ensureRollingSchedule(now: now + 10)
    }

    // MARK: - Full Fresh-Lineup Regeneration

    @Test("regenerateSchedule produces a completely disjoint lineup when unseen videos exist and rebuildSchedule stays deterministic")
    func regenerateScheduleDisjointAndRebuildDeterministic() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_900_000
        let theme = TestFixtures.theme(id: "t_regen", channelNumber: 2, name: "Regen Channel")
        try await store.upsertTheme(theme)

        var channels: [Channel] = []
        for i in 0..<4 {
            channels.append(TestFixtures.channel(id: "UC_RG_\(i)", title: "Creator \(i)", isSubscribed: true, medianViews: 50_000))
        }
        try await store.upsertChannels(channels)
        for ch in channels {
            try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        }

        // 120 videos of 1800s each (60h total; 24h needs 48 videos -> plenty for 2 completely disjoint lineups)
        var videos: [Video] = []
        for i in 0..<120 {
            videos.append(TestFixtures.video(
                id: "rg_v_\(i)",
                channelId: "UC_RG_\(i % 4)",
                publishedAt: now - (i + 1) * 1800,
                rawDurationSec: 1800,
                viewCount: 50_000 + i * 500
            ))
        }
        try await store.upsertVideos(videos)
        try await store.saveCurationSettings(CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true), updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        // rebuildSchedule must remain 100% deterministic at the same `now`
        try await scheduler.rebuildSchedule(now: now)
        let initialSlots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        try await scheduler.rebuildSchedule(now: now)
        let rebuiltSlots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(initialSlots.count == 48)
        #expect(rebuiltSlots.map(\.videoId) == initialSlots.map(\.videoId))

        // First regenerateSchedule must produce ZERO overlap with the prior 48-slot lineup
        let initialIds = Set(initialSlots.map(\.videoId))
        try await scheduler.regenerateSchedule(now: now)
        let regen1Slots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        let regen1Ids = Set(regen1Slots.map(\.videoId))
        #expect(regen1Slots.count == 48)
        #expect(regen1Ids.intersection(initialIds).isEmpty)

        // Second consecutive regenerateSchedule at the exact same `now` produces a different lineup
        try await scheduler.regenerateSchedule(now: now)
        let regen2Slots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        let regen2Ids = Set(regen2Slots.map(\.videoId))
        #expect(regen2Slots.count == 48)
        #expect(regen2Ids.intersection(regen1Ids).isEmpty)
        #expect(regen2Slots.map(\.videoId) != regen1Slots.map(\.videoId))
    }

    @Test("regenerateSchedule falls back gracefully to reshuffled prior videos when unseen pool cannot fill 24h")
    func regenerateScheduleSmallPoolFallback() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_900_000
        let theme = TestFixtures.theme(
            id: "t_small_rg",
            channelNumber: 4,
            name: "Small Regen",
            maxDurationSec: 28_800
        )
        try await store.upsertTheme(theme)

        for i in 0..<3 {
            try await store.upsertChannel(TestFixtures.channel(id: "UC_SM_\(i)", isSubscribed: true, medianViews: 10_000))
            try await store.assignChannel("UC_SM_\(i)", toTheme: theme.themeId)
        }

        // Only 6 videos of 6h each (36h total; 24h uses 4 videos, leaving 2 unseen for Pass 1 and 2 reshuffled for Pass 2)
        var videos: [Video] = []
        for i in 0..<6 {
            videos.append(TestFixtures.video(
                id: "sm_v_\(i)",
                channelId: "UC_SM_\(i % 3)",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 21_600,
                viewCount: 10_000 + i * 1_000
            ))
        }
        try await store.upsertVideos(videos)
        // Also add a watched video that must NEVER reappear even during Pass 2 fallback
        try await store.upsertVideo(TestFixtures.video(
            id: "sm_watched",
            channelId: "UC_SM_0",
            publishedAt: now - 100,
            rawDurationSec: 21_600,
            viewCount: 999_999
        ))
        try await store.upsertWatchHistory(WatchHistoryEntry(
            videoId: "sm_watched",
            watchedAt: now - 50,
            progressSec: 21_600,
            percentWatched: 100,
            allowReplay: false,
            source: .local
        ))
        try await store.saveCurationSettings(CurationSettings(doNotReplayWatched: true, preferSubscribedRatio: 1.0, dynamicCreatorVariety: true), updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)
        let first = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        let firstIds = Set(first.map(\.videoId))
        #expect(first.count == 4)
        #expect(!firstIds.contains("sm_watched"))

        try await scheduler.regenerateSchedule(now: now, seed: 42)
        let regen = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(regen.count == 4)
        // First 2 slots MUST be the 2 previously unseen videos
        let unseenIds = Set(videos.map(\.videoId)).subtracting(firstIds)
        #expect(Set(regen.prefix(2).map(\.videoId)) == unseenIds)
        #expect(!regen.contains { $0.videoId == "sm_watched" })
        // No duplicate videos within the regenerated schedule
        #expect(Set(regen.map(\.videoId)).count == regen.count)
    }

    @Test("regenerateSchedule(forTheme:) replaces only the requested theme and leaves other themes untouched")
    func regenerateSingleThemePreservesOtherThemes() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_900_000
        let t1 = TestFixtures.theme(id: "t_one", channelNumber: 2, name: "One", maxDurationSec: 14_400)
        let t2 = TestFixtures.theme(id: "t_two", channelNumber: 4, name: "Two", maxDurationSec: 14_400)
        try await store.upsertTheme(t1)
        try await store.upsertTheme(t2)

        for chId in ["UC_T1_A", "UC_T1_B", "UC_T1_C"] {
            try await store.upsertChannel(TestFixtures.channel(id: chId, isSubscribed: true))
            try await store.assignChannel(chId, toTheme: t1.themeId)
        }
        for chId in ["UC_T2_A", "UC_T2_B", "UC_T2_C"] {
            try await store.upsertChannel(TestFixtures.channel(id: chId, isSubscribed: true))
            try await store.assignChannel(chId, toTheme: t2.themeId)
        }
        for i in 0..<24 {
            try await store.upsertVideo(TestFixtures.video(
                id: "t1_v_\(i)",
                channelId: ["UC_T1_A", "UC_T1_B", "UC_T1_C"][i % 3],
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 10_800
            ))
            try await store.upsertVideo(TestFixtures.video(
                id: "t2_v_\(i)",
                channelId: ["UC_T2_A", "UC_T2_B", "UC_T2_C"][i % 3],
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 10_800
            ))
        }
        try await store.saveCurationSettings(CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true), updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)
        let t1Before = try await store.fetchSlots(forTheme: t1.themeId, from: now, to: now + 86_400)
        let t2Before = try await store.fetchSlots(forTheme: t2.themeId, from: now, to: now + 86_400)

        try await scheduler.regenerateSchedule(forTheme: t1.themeId, now: now, seed: 99)
        let t1After = try await store.fetchSlots(forTheme: t1.themeId, from: now, to: now + 86_400)
        let t2After = try await store.fetchSlots(forTheme: t2.themeId, from: now, to: now + 86_400)

        #expect(t1Before.count == 8)
        #expect(t2Before.count == 8)
        #expect(t1After.count == 8)
        #expect(Set(t1After.map(\.videoId)).intersection(Set(t1Before.map(\.videoId))).isEmpty)
        #expect(t2After.map(\.videoId) == t2Before.map(\.videoId))
    }

    @Test("skipCurrentVideo(.showLessFromChannel) snoozes video, steps channelShowLessLevels 1->2->3, dampens score & cooldown, and Undo restores exact state")
    func showLessFromChannelSkipProgressionCooldownAndUndo() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_show_less", channelNumber: 4, name: "Tech", maxDurationSec: 7200)
        try await store.upsertTheme(theme)

        let creators = ["UC_NOISY", "UC_GOOD_A", "UC_GOOD_B", "UC_GOOD_C", "UC_GOOD_D"]
        for chId in creators {
            try await store.upsertChannel(TestFixtures.channel(id: chId, title: "Creator \(chId)", isSubscribed: true))
            try await store.assignChannel(chId, toTheme: theme.themeId)
        }

        // Give UC_NOISY slightly higher views so it naturally dominates before "Show Less",
        // and give 4 other creators plenty of videos (60 × 30m = 30h > 24h) so extended cooldown
        // never has to fall back to UC_NOISY due to exhausting other creators.
        var allVideos: [Video] = []
        for i in 0..<12 {
            allVideos.append(TestFixtures.video(
                id: "noisy_\(i)",
                channelId: "UC_NOISY",
                title: "Noisy Upload \(i)",
                publishedAt: now - (i + 1) * 1800,
                rawDurationSec: 1800,
                viewCount: 600_000,
                likeCount: 30_000
            ))
        }
        for creator in ["UC_GOOD_A", "UC_GOOD_B", "UC_GOOD_C", "UC_GOOD_D"] {
            for i in 0..<15 {
                allVideos.append(TestFixtures.video(
                    id: "\(creator)_\(i)",
                    channelId: creator,
                    title: "Good Upload \(creator) \(i)",
                    publishedAt: now - (i + 2) * 3600,
                    rawDurationSec: 1800,
                    viewCount: 250_000,
                    likeCount: 15_000
                ))
            }
        }
        try await store.upsertVideos(allVideos)

        // Even with personalizationStrength == 0, direct Show Less score damping + cooldown must work!
        let baseSettings = CurationSettings(
            preferSubscribedRatio: 1.0,
            dynamicCreatorVariety: true,
            personalizationStrength: 0.0
        )
        try await store.saveCurationSettings(baseSettings, updatedAt: now)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)
        let beforeSlots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        let firstNoisySlot = try #require(beforeSlots.first { $0.videoId.hasPrefix("noisy_") })
        let noisyCountBefore = beforeSlots.filter { $0.videoId.hasPrefix("noisy_") }.count
        #expect(noisyCountBefore > 0)

        // 1. Trigger Show Less from This Channel on UC_NOISY
        let undo1 = try await scheduler.skipCurrentVideo(
            themeId: theme.themeId,
            videoId: firstNoisySlot.videoId,
            scope: .showLessFromChannel,
            now: now
        )
        #expect(undo1.message.contains("showing less from Creator UC_NOISY"))

        let settingsAfter1 = try await store.fetchCurationSettings()
        #expect(settingsAfter1.showLessLevel(for: "UC_NOISY") == 1)

        let interactionsAfter1 = try await store.fetchVideoInteractions(since: nil)
        #expect(interactionsAfter1.contains { $0.videoId == firstNoisySlot.videoId && $0.kind == .showLess })

        let slotsAfter1 = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(!slotsAfter1.contains { $0.videoId == firstNoisySlot.videoId })

        // Verify direct score damping at level 1 even with 0% personalization
        let scorer = CompositeScorer()
        let sampleVideo = try #require(allVideos.first { $0.videoId == "noisy_1" })
        let chMap = Dictionary(uniqueKeysWithValues: creators.map { ($0, TestFixtures.channel(id: $0)) })
        let normalMap = scorer.computeBaseComponents(
            for: [sampleVideo],
            channelsById: chMap,
            viewPriority: .medium,
            activeRecencyWindow: .pastMonth,
            now: now
        )
        let dampedMap = scorer.computeBaseComponents(
            for: [sampleVideo],
            channelsById: chMap,
            viewPriority: .medium,
            activeRecencyWindow: .pastMonth,
            now: now,
            channelShowLessLevels: ["UC_NOISY": 1]
        )
        let normalComp = try #require(normalMap[sampleVideo.videoId])
        let dampedComp = try #require(dampedMap[sampleVideo.videoId])
        #expect(dampedComp.baseScore < normalComp.baseScore - 0.20)

        // 2. Undo restores exact previous state (level removed, interaction removed, slot restored)
        try await scheduler.undoCurationAction(undo1, now: now + 2)
        let settingsAfterUndo = try await store.fetchCurationSettings()
        #expect(settingsAfterUndo.showLessLevel(for: "UC_NOISY") == 0)
        #expect(settingsAfterUndo.channelShowLessLevels["UC_NOISY"] == nil)
        let interactionsAfterUndo = try await store.fetchVideoInteractions(since: nil)
        #expect(!interactionsAfterUndo.contains { $0.videoId == firstNoisySlot.videoId && $0.kind == .showLess })
        let slotsAfterUndo = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(slotsAfterUndo.map(\.videoId) == beforeSlots.map(\.videoId))

        // 3. Repeated Show Less escalates level 1 -> 2 -> 3 and caps at 3, dramatically thinning UC_NOISY
        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "noisy_0", scope: .showLessFromChannel, now: now + 10)
        #expect((try await store.fetchCurationSettings()).showLessLevel(for: "UC_NOISY") == 1)

        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "noisy_1", scope: .showLessFromChannel, now: now + 20)
        #expect((try await store.fetchCurationSettings()).showLessLevel(for: "UC_NOISY") == 2)

        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "noisy_2", scope: .showLessFromChannel, now: now + 30)
        #expect((try await store.fetchCurationSettings()).showLessLevel(for: "UC_NOISY") == 3)

        let undo4 = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "noisy_3", scope: .showLessFromChannel, now: now + 40)
        #expect((try await store.fetchCurationSettings()).showLessLevel(for: "UC_NOISY") == 3)

        try await scheduler.rebuildSchedule(now: now + 50)
        let thinnedSlots = try await store.fetchSlots(forTheme: theme.themeId, from: now + 50, to: now + 50 + 86_400)
        let noisyIndices = thinnedSlots.enumerated().compactMap { $0.element.videoId.hasPrefix("noisy_") ? $0.offset : nil }
        #expect(noisyIndices.count < noisyCountBefore)
        // If UC_NOISY appears multiple times, consecutive appearances must respect the level-3 14-slot gap when pool allows.
        if noisyIndices.count >= 2 {
            for idx in 1..<noisyIndices.count {
                #expect(noisyIndices[idx] - noisyIndices[idx - 1] >= ConfigConstants.showLessCooldownSlots(forLevel: 3))
            }
        }

        // Undo at cap keeps level at 3 (since previous level was 3)
        try await scheduler.undoCurationAction(undo4, now: now + 52)
        #expect((try await store.fetchCurationSettings()).showLessLevel(for: "UC_NOISY") == 3)

        // 4. Verify extended cooldown specifically on a high-view reduced creator (still appears, spaced >= 14 slots apart)
        // and graceful fallback on a single-creator channel (never empties the channel).
        let soloTheme = TestFixtures.theme(id: "t_solo_show_less", channelNumber: 8, name: "Solo", maxDurationSec: 7200)
        try await store.upsertTheme(soloTheme)
        try await store.assignChannel("UC_NOISY", toTheme: soloTheme.themeId)
        try await scheduler.rebuildSchedule(now: now + 60)
        let soloSlots = try await store.fetchSlots(forTheme: soloTheme.themeId, from: now + 60, to: now + 60 + 86_400)
        #expect(!soloSlots.isEmpty)
    }

    @Test("EPGScheduler excludes recorded livestreams by default and schedules them when avoidLivestreamsAndReplays is disabled")
    func schedulerHonorsAvoidLivestreamsAndReplaysSetting() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t_streams", channelNumber: 6, name: "Streams Test", maxDurationSec: 14_400)
        try await store.upsertTheme(theme)
        let ch = TestFixtures.channel(id: "UC_STREAMER", title: "Dev Streamer", isSubscribed: true)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        try await store.upsertVideos([
            TestFixtures.video(
                id: "v_edited_1",
                channelId: ch.channelId,
                title: "Clean Edited Architecture Talk",
                publishedAt: now - 3600,
                rawDurationSec: 1800
            ),
            TestFixtures.video(
                id: "v_recorded_stream",
                channelId: ch.channelId,
                title: "Friday Coding Session",
                publishedAt: now - 1800,
                rawDurationSec: 7200,
                isRecordedLivestream: true
            ),
            TestFixtures.video(
                id: "v_replay_title",
                channelId: ch.channelId,
                title: "Full Livestream Replay #12",
                publishedAt: now - 2400,
                rawDurationSec: 5400
            )
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        // Default ON -> only edited video scheduled
        try await store.saveCurationSettings(CurationSettings(preferSubscribedRatio: 1.0), updatedAt: now)
        try await scheduler.rebuildSchedule(now: now)
        let filteredSlots = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(Set(filteredSlots.map(\.videoId)) == ["v_edited_1"])

        // Toggle OFF -> recorded streams & replays are admitted
        var allowSettings = CurationSettings(preferSubscribedRatio: 1.0)
        allowSettings.avoidLivestreamsAndReplays = false
        try await store.saveCurationSettings(allowSettings, updatedAt: now + 10)
        try await scheduler.rebuildSchedule(now: now + 10)
        let unfilteredSlots = try await store.fetchSlots(forTheme: theme.themeId, from: now + 10, to: now + 10 + 86_400)
        #expect(Set(unfilteredSlots.map(\.videoId)) == ["v_edited_1", "v_recorded_stream", "v_replay_title"])
    }
}
