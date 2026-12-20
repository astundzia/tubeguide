import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("SyncActivityTracker, Slot Swapping, Live Edge, and TubeGuide-Only Skip Scopes")
struct PlaybackAndSyncUXTests {
    @Test("SyncActivityTracker tracks pipeline steps, progress fraction, footer subtitle, and recent logs")
    @MainActor
    func syncActivityTrackerLifecycle() {
        let tracker = SyncActivityTracker(maxLogEntries: 20)
        #expect(tracker.isSyncing == false)
        #expect(tracker.footerSubtitle == nil)

        tracker.beginPipeline(
            headline: "Refreshing Live Guide…",
            steps: [
                (id: "subs", title: "Subscriptions"),
                (id: "rss", title: "RSS Feeds")
            ]
        )
        #expect(tracker.isSyncing == true)
        #expect(tracker.overallProgress == 0.0)
        #expect(tracker.steps.count == 2)

        tracker.updateStep(id: "subs", state: .running, detail: "Fetching 40 channels…", progressFraction: 0.5)
        #expect(tracker.footerSubtitle?.contains("Fetching 40 channels") == true)
        #expect((tracker.overallProgress ?? 0) > 0.2)

        tracker.updateStep(id: "subs", state: .completed, detail: "Synced 40 channels.")
        tracker.updateStep(id: "rss", state: .completed, detail: "Polled 40 feeds.")
        tracker.finishPipeline(headline: "Sync complete.")

        #expect(tracker.isSyncing == false)
        #expect(tracker.overallProgress == 1.0)
        #expect(tracker.footerSubtitle == nil)
        #expect(tracker.lastCompletedAt != nil)
        #expect(tracker.recentLogs.count >= 4)
    }

    @Test("SyncActivityTracker formats footerPrefix alongside running step and clears it on finish")
    @MainActor
    func syncActivityTrackerFooterPrefix() {
        let tracker = SyncActivityTracker()
        #expect(tracker.footerSubtitle == nil)

        tracker.beginPipeline(
            headline: "Actively refreshing 3 channels (< 3h queued)…",
            steps: [
                (id: "local", title: "Local Guide Schedule"),
                (id: "rss", title: "Zero-Quota RSS Feeds")
            ],
            footerPrefix: "Actively refreshing 3 channels"
        )
        #expect(tracker.footerStatusPrefix == "Actively refreshing 3 channels")
        #expect(tracker.footerSubtitle == "Actively refreshing 3 channels (< 3h queued)…")

        tracker.updateStep(id: "rss", state: .running, detail: "Polling feeds…", progressFraction: 0.4)
        #expect(tracker.footerSubtitle == "Actively refreshing 3 channels — Zero-Quota RSS Feeds")

        tracker.finishPipeline(headline: "Done")
        #expect(tracker.footerStatusPrefix == nil)
        #expect(tracker.footerSubtitle == nil)
    }

    @Test("GuideViewModel.auditChannelQueues classifies empty, <3h, exact 3h boundary, and healthy channels")
    @MainActor
    func auditChannelQueuesClassificationAndFormatting() throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000
        let clock = FixedClock(nowUnix: now)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider())
        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock)

        let tEmpty = TestFixtures.theme(id: "t-empty", channelNumber: 2, name: "Empty")
        let tLow = TestFixtures.theme(id: "t-low", channelNumber: 4, name: "Low")
        let tExact = TestFixtures.theme(id: "t-exact", channelNumber: 6, name: "Exact Three Hours")
        let tHealthy = TestFixtures.theme(id: "t-healthy", channelNumber: 8, name: "Healthy")
        let channel = TestFixtures.channel(id: "UC_TEST", title: "Creator")

        func makeSlot(themeId: String, videoId: String, durationSec: Int) -> EnrichedEPGSlot {
            let video = TestFixtures.video(
                id: videoId,
                channelId: channel.channelId,
                title: "Video \(videoId)",
                publishedAt: now - 3600,
                rawDurationSec: durationSec
            )
            let slot = EPGSlot(
                themeId: themeId,
                videoId: videoId,
                startTime: now,
                endTime: now + durationSec,
                curationScore: 0.8
            )
            return EnrichedEPGSlot(slot: slot, video: video, channel: channel, segments: [])
        }

        // All healthy (>= 3h) -> no refresh needed
        vm.themes = [tExact, tHealthy]
        vm.slotsByTheme = [
            tExact.themeId: [makeSlot(themeId: tExact.themeId, videoId: "v_exact", durationSec: 10_800)],
            tHealthy.themeId: [makeSlot(themeId: tHealthy.themeId, videoId: "v_healthy", durationSec: 21_600)]
        ]
        let healthyAudit = vm.auditChannelQueues(at: now)
        #expect(healthyAudit.needsImmediateRefresh == false)
        #expect(healthyAudit.emptyThemeIds.isEmpty)
        #expect(healthyAudit.lowContentThemeIds.isEmpty)
        #expect(healthyAudit.affectedCount == 0)

        // Mix of empty (0s), < 3h (5400s), exact 3h (10800s -> NOT lacking), and 6h healthy
        vm.themes = [tEmpty, tLow, tExact, tHealthy]
        vm.slotsByTheme = [
            tEmpty.themeId: [],
            tLow.themeId: [makeSlot(themeId: tLow.themeId, videoId: "v_low", durationSec: 5_400)],
            tExact.themeId: [makeSlot(themeId: tExact.themeId, videoId: "v_exact", durationSec: 10_800)],
            tHealthy.themeId: [makeSlot(themeId: tHealthy.themeId, videoId: "v_healthy", durationSec: 21_600)]
        ]
        let mixedAudit = vm.auditChannelQueues(at: now)
        #expect(mixedAudit.totalActiveChannelCount == 4)
        #expect(mixedAudit.emptyThemeIds == [tEmpty.themeId])
        #expect(mixedAudit.lowContentThemeIds == [tLow.themeId])
        #expect(mixedAudit.affectedThemeIds == [tEmpty.themeId, tLow.themeId])
        #expect(mixedAudit.affectedCount == 2)
        #expect(mixedAudit.needsImmediateRefresh == true)
        #expect(mixedAudit.footerRefreshPrefix == "Actively refreshing 2 channels")
        #expect(mixedAudit.refreshingStatusMessage == "Actively refreshing 2 channels (< 3h queued)…")

        // Singular empty channel wording
        let singleEmpty = ChannelQueueAudit(
            totalActiveChannelCount: 4,
            emptyThemeIds: [tEmpty.themeId],
            lowContentThemeIds: []
        )
        #expect(singleEmpty.footerRefreshPrefix == "Actively refreshing 1 channel")
        #expect(singleEmpty.refreshingStatusMessage == "Actively refreshing 1 empty channel…")
    }

    @Test("swapAndPlaySlot swaps clicked future program into NOW slot contiguously without gaps and activates it")
    @MainActor
    func swapAndPlaySlotSwapsIntoNowSlot() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000
        let clock = FixedClock(nowUnix: now)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider())

        let theme = TestFixtures.theme(id: "t-news", channelNumber: 16, name: "News")
        let channel = TestFixtures.channel(id: "UC_NEWS", title: "World Desk")
        let v1 = TestFixtures.video(id: "v_now", channelId: channel.channelId, title: "Current Video", publishedAt: now - 3600, rawDurationSec: 600)
        let v2 = TestFixtures.video(id: "v_next", channelId: channel.channelId, title: "Next Video", publishedAt: now - 7200, rawDurationSec: 900)
        let v3 = TestFixtures.video(id: "v_later", channelId: channel.channelId, title: "Later Video", publishedAt: now - 10800, rawDurationSec: 1200)

        try await store.upsertTheme(theme)
        try await store.upsertChannel(channel)
        try await store.assignChannel(channel.channelId, toTheme: theme.themeId)
        try await store.upsertVideos([v1, v2, v3])
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "v_now", startTime: now - 60, endTime: now + 540, curationScore: 1.0),
            EPGSlot(themeId: theme.themeId, videoId: "v_next", startTime: now + 540, endTime: now + 1440, curationScore: 0.9),
            EPGSlot(themeId: theme.themeId, videoId: "v_later", startTime: now + 1440, endTime: now + 2640, curationScore: 0.8)
        ])

        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: true)
        await vm.loadGuide(ensureSchedule: false)
        #expect(vm.activeSlot?.video.videoId == "v_now")

        let laterSlot = try #require(vm.slotsByTheme[theme.themeId]?.first { $0.video.videoId == "v_later" })
        await vm.swapAndPlaySlot(laterSlot)

        #expect(vm.activeSlot?.video.videoId == "v_later")
        #expect(vm.requestedStartSeconds == 0)

        let updatedSlots = try #require(vm.slotsByTheme[theme.themeId])
        #expect(updatedSlots.map(\.video.videoId) == ["v_later", "v_next", "v_now"])
        // Verify contiguous zero-gap packing
        #expect(updatedSlots[0].slot.startTime == now)
        #expect(updatedSlots[0].slot.endTime == updatedSlots[1].slot.startTime)
        #expect(updatedSlots[1].slot.endTime == updatedSlots[2].slot.startTime)
    }

    @Test("LIVE video starts with startSeconds == 0 and preferLiveEdgeOnStart == true even when live-clock tuning is enabled")
    @MainActor
    func liveVideoStartsAtLiveEdge() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000
        let clock = FixedClock(nowUnix: now)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider())

        let theme = TestFixtures.theme(id: "t-live", channelNumber: 16, name: "Live News")
        let channel = TestFixtures.channel(id: "UC_LIVE", title: "Live Desk")
        let liveVideo = TestFixtures.video(
            id: "v_live_01",
            channelId: channel.channelId,
            title: "LIVE: Breaking Broadcast",
            publishedAt: now - 7200,
            rawDurationSec: 7200,
            isLiveOrUpcoming: true
        )

        try await store.upsertTheme(theme)
        try await store.upsertChannel(channel)
        try await store.assignChannel(channel.channelId, toTheme: theme.themeId)
        try await store.upsertVideo(liveVideo)
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "v_live_01", startTime: now - 300, endTime: now + 6900, curationScore: 1.0)
        ])

        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: false)
        await vm.loadGuide(ensureSchedule: false)
        let slot = try #require(vm.slotsByTheme[theme.themeId]?.first)
        await vm.selectSlot(slot, startFromBeginning: false)

        #expect(vm.requestedStartSeconds == 0)
        #expect(vm.preferLiveEdgeOnStart == true)
    }

    @Test("EPGScheduler skip scopes (.once, .thirtyDays, .forever) operate strictly within TubeGuide with Undo")
    func skipScopesTubeGuideOnlyAndUndo() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider())

        let theme = TestFixtures.theme(id: "t-skip", channelNumber: 2, name: "Tech")
        let ch = TestFixtures.channel(id: "UC_T", title: "Tech Lab")
        let videos = [
            TestFixtures.video(id: "v_once", channelId: ch.channelId, title: "Skip Once Video", publishedAt: now - 1000, rawDurationSec: 600),
            TestFixtures.video(id: "v_30d", channelId: ch.channelId, title: "Skip 30 Days Video", publishedAt: now - 2000, rawDurationSec: 600),
            TestFixtures.video(id: "v_forever", channelId: ch.channelId, title: "Skip Forever Video", publishedAt: now - 3000, rawDurationSec: 600),
            TestFixtures.video(id: "v_keep", channelId: ch.channelId, title: "Keep Video", publishedAt: now - 4000, rawDurationSec: 600)
        ]

        try await store.upsertTheme(theme)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        try await store.upsertVideos(videos)
        try await scheduler.rebuildSchedule(now: now)

        // 1. Skip Once: does NOT dismiss permanently or write watch history.
        _ = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "v_once", scope: .once, now: now)
        let onceVideo = try #require(await store.fetchVideo(id: "v_once"))
        #expect(onceVideo.isDismissed == false)
        #expect(try await store.fetchWatchHistory(videoId: "v_once") == nil)

        // 2. Skip for 30 Days: excluded for 29 days, re-eligible after 30 days, and Undo removes snooze.
        let snoozeAction = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "v_30d", scope: .thirtyDays, now: now)
        let snoozedVideo = try #require(await store.fetchVideo(id: "v_30d"))
        #expect(snoozedVideo.isDismissed == false)

        // Rebuild 29 days later -> v_30d is still snoozed and must NOT be scheduled.
        let day29 = now + (29 * 86_400)
        try await scheduler.rebuildSchedule(forTheme: theme.themeId, now: day29)
        let slotsDay29 = try await store.fetchSlots(forTheme: theme.themeId, from: day29, to: day29 + 86_400)
        #expect(!slotsDay29.contains { $0.videoId == "v_30d" })

        // Undo removes the 30-day snooze cleanly.
        try await scheduler.undoCurationAction(snoozeAction, now: now + 2)
        let snoozeSetting = try await store.fetchSetting(key: EPGScheduler.localSnoozedVideosSettingKey)
        let decodedMap = snoozeSetting.flatMap { try? JSONDecoder().decode([String: Int].self, from: Data($0.valueJSON.utf8)) } ?? [:]
        #expect(decodedMap["v_30d"] == nil)

        // 3. Skip Forever: marks video is_dismissed = true locally inside TubeGuide.
        let foreverAction = try await scheduler.skipCurrentVideo(themeId: theme.themeId, videoId: "v_forever", scope: .forever, now: now)
        let dismissedVideo = try #require(await store.fetchVideo(id: "v_forever"))
        #expect(dismissedVideo.isDismissed == true)

        try await scheduler.undoCurationAction(foreverAction, now: now + 3)
        let restoredVideo = try #require(await store.fetchVideo(id: "v_forever"))
        #expect(restoredVideo.isDismissed == false)
    }

    @Test("Untuned channels remain frozen at 0:00 on the NOW line and start at 0s when tuned later")
    @MainActor
    func untunedChannelsStayFrozenAtZeroSeconds() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let startNow = 1_765_950_000
        let clock = FixedClock(nowUnix: startNow)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider())

        let themeA = TestFixtures.theme(id: "t-a", channelNumber: 2, name: "Tech")
        let themeB = TestFixtures.theme(id: "t-b", channelNumber: 4, name: "Science")
        let ch = TestFixtures.channel(id: "UC_CH", title: "Creator")
        let vA = TestFixtures.video(id: "v_a1", channelId: ch.channelId, title: "Tech Video 1", publishedAt: startNow - 1000, rawDurationSec: 1200)
        let vB1 = TestFixtures.video(id: "v_b1", channelId: ch.channelId, title: "Science Video 1", publishedAt: startNow - 2000, rawDurationSec: 900)
        let vB2 = TestFixtures.video(id: "v_b2", channelId: ch.channelId, title: "Science Video 2", publishedAt: startNow - 3000, rawDurationSec: 600)

        try await store.upsertTheme(themeA)
        try await store.upsertTheme(themeB)
        try await store.upsertChannel(ch)
        try await store.upsertVideos([vA, vB1, vB2])
        try await store.replaceAllSlots(forTheme: themeA.themeId, with: [
            EPGSlot(themeId: themeA.themeId, videoId: "v_a1", startTime: startNow, endTime: startNow + 1200, curationScore: 1.0)
        ])
        try await store.replaceAllSlots(forTheme: themeB.themeId, with: [
            EPGSlot(themeId: themeB.themeId, videoId: "v_b1", startTime: startNow, endTime: startNow + 900, curationScore: 1.0),
            EPGSlot(themeId: themeB.themeId, videoId: "v_b2", startTime: startNow + 900, endTime: startNow + 1500, curationScore: 0.9)
        ])

        let vm = GuideViewModel(
            store: store,
            scheduler: scheduler,
            clock: clock,
            autoTuneOnLoad: false,
            freezeUntunedTimelines: true
        )
        await vm.loadGuide(ensureSchedule: false)

        // Tune into Channel A; Channel B stays untuned.
        await vm.selectTheme(themeA.themeId)
        #expect(vm.activeThemeId == themeA.themeId)
        #expect(vm.requestedStartSeconds == 0)

        // Advance clock by 20 minutes (longer than Science Video 1's 15-minute duration!).
        clock.advance(by: 1200)
        let laterNow = clock.nowUnix

        // Untuned Channel B MUST still show Science Video 1 anchored right at `laterNow` (0s elapsed)!
        let displayB = vm.displaySlots(for: themeB.themeId, at: laterNow)
        #expect(displayB.first?.video.videoId == "v_b1")
        #expect(displayB.first?.slot.startTime == laterNow)
        #expect(displayB.first?.slot.endTime == laterNow + 900)
        #expect(displayB.last?.slot.startTime == laterNow + 900)

        // Tuned Channel A advanced normally (not shifted to laterNow).
        let displayA = vm.displaySlots(for: themeA.themeId, at: laterNow)
        #expect(displayA.first?.slot.startTime == startNow)

        // Now tune into Channel B: Science Video 1 MUST start cleanly at 0 seconds!
        await vm.selectTheme(themeB.themeId)
        #expect(vm.activeThemeId == themeB.themeId)
        #expect(vm.activeSlot?.video.videoId == "v_b1")
        #expect(vm.requestedStartSeconds == 0)
        #expect(vm.activeSlot?.slot.startTime == laterNow)
    }

    @Test("Started video reflects exact remaining playback time in the timeline and shifts Next Up accordingly")
    @MainActor
    func startedVideoShowsRealRemainingTimeInTimeline() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000
        let clock = FixedClock(nowUnix: now)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        let themeA = TestFixtures.theme(id: "t-a", channelNumber: 2, name: "Tech")
        let themeB = TestFixtures.theme(id: "t-b", channelNumber: 4, name: "Science")
        let ch = TestFixtures.channel(id: "UC_CH", title: "Creator")
        let vA1 = TestFixtures.video(id: "v_a1", channelId: ch.channelId, title: "30m Video", publishedAt: now - 1000, rawDurationSec: 1800)
        let vA2 = TestFixtures.video(id: "v_a2", channelId: ch.channelId, title: "Next Up Video", publishedAt: now - 2000, rawDurationSec: 600)
        let vB1 = TestFixtures.video(id: "v_b1", channelId: ch.channelId, title: "Untuned Video", publishedAt: now - 3000, rawDurationSec: 900)

        try await store.upsertTheme(themeA)
        try await store.upsertTheme(themeB)
        try await store.upsertChannel(ch)
        try await store.upsertVideos([vA1, vA2, vB1])
        try await store.replaceAllSlots(forTheme: themeA.themeId, with: [
            EPGSlot(themeId: themeA.themeId, videoId: "v_a1", startTime: now, endTime: now + 1800, curationScore: 1.0),
            EPGSlot(themeId: themeA.themeId, videoId: "v_a2", startTime: now + 1800, endTime: now + 2400, curationScore: 0.9)
        ])
        try await store.replaceAllSlots(forTheme: themeB.themeId, with: [
            EPGSlot(themeId: themeB.themeId, videoId: "v_b1", startTime: now, endTime: now + 900, curationScore: 1.0)
        ])

        let vm = GuideViewModel(
            store: store,
            scheduler: scheduler,
            clock: clock,
            autoTuneOnLoad: false,
            freezeUntunedTimelines: true
        )
        await vm.loadGuide(ensureSchedule: false)
        await vm.selectTheme(themeA.themeId)

        // Simulate watching/scrubbing 12 minutes (720s) into the 30-minute (1800s) video -> 1080s (18:00) left!
        await vm.handleTelemetry(
            PlayerTelemetry(videoId: "v_a1", currentTimeSec: 720, durationSec: 1800, isPlaying: true)
        )

        let slotA1 = try #require(vm.activeSlot)
        #expect(vm.remainingSeconds(for: slotA1) == 1080)
        #expect(abs((vm.progressFraction(for: slotA1) ?? 0) - 0.4) < 0.001)

        // Timeline displaySlots should end v_a1 at `now + 1080` and shift Next Up (v_a2) to start at `now + 1080`!
        let liveTimelineA = vm.displaySlots(for: themeA.themeId, at: now)
        #expect(liveTimelineA[0].slot.endTime == now + 1080)
        #expect(liveTimelineA[1].slot.startTime == now + 1080)
        #expect(liveTimelineA[1].slot.endTime == now + 1080 + 600)

        // Untuned channel B was never started -> remainingSeconds is nil!
        let slotB1 = try #require(vm.slotsByTheme[themeB.themeId]?.first)
        #expect(vm.remainingSeconds(for: slotB1) == nil)

        // Switch away to channel B -> channel A remembers its paused 1080s remaining time!
        await vm.selectTheme(themeB.themeId)
        clock.advance(by: 300)
        let frozenTimelineA = vm.displaySlots(for: themeA.themeId, at: clock.nowUnix)
        #expect(frozenTimelineA[0].slot.endTime == clock.nowUnix + 1080)
        #expect(frozenTimelineA[1].slot.startTime == clock.nowUnix + 1080)

        // Tuning back to channel A resumes at 720s where we left off!
        await vm.selectTheme(themeA.themeId)
        #expect(vm.requestedStartSeconds == 720)
    }

    @Test("Account-level watch history (even at YouTube's 10% red-bar floor) is excluded and ensureRollingSchedule evicts newly watched slots")
    func accountHistoryExcludedAndStaleWatchedSlotsEvicted() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_950_000
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        let theme = TestFixtures.theme(id: "t-evict", channelNumber: 2, name: "Tech")
        let ch = TestFixtures.channel(id: "UC_EV", title: "Dev Channel")
        let v1 = TestFixtures.video(id: "v_watched_10pct", channelId: ch.channelId, title: "Already Watched On YouTube", publishedAt: now - 1000, rawDurationSec: 900)
        let v2 = TestFixtures.video(id: "v_fresh_unwatched", channelId: ch.channelId, title: "Fresh Unwatched Video", publishedAt: now - 2000, rawDurationSec: 900)

        try await store.upsertTheme(theme)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        try await store.upsertVideos([v1, v2])

        // Build schedule BEFORE history sync -> v1 is scheduled first.
        try await scheduler.rebuildSchedule(now: now)
        let before = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(before.contains { $0.videoId == "v_watched_10pct" })

        // Now /feed/history sync records v1 at YouTube's 10% floor (< 15% local threshold).
        try await store.upsertWatchHistory(
            WatchHistoryEntry(
                videoId: "v_watched_10pct",
                watchedAt: now - 50,
                progressSec: 90,
                percentWatched: 10,
                allowReplay: false,
                source: .ytHistorySync
            )
        )

        // Calling ensureRollingSchedule MUST detect that v1 is now watched and evict it cleanly!
        try await scheduler.ensureRollingSchedule(now: now)
        let after = try await store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 86_400)
        #expect(!after.contains { $0.videoId == "v_watched_10pct" })
        #expect(after.contains { $0.videoId == "v_fresh_unwatched" })
    }

    @Test("GuideViewModel.skipSlot skips future timeline slots without interrupting active playback and handles volume/mute cleanly")
    @MainActor
    func guideViewModelSkipSlotAndVolumeControls() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_960_000
        let clock = FixedClock(nowUnix: now)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        let theme = TestFixtures.theme(id: "t-skip-slot", channelNumber: 2, name: "Science")
        let channels = (1...4).map { TestFixtures.channel(id: "UC_S\($0)", title: "Creator \($0)") }
        try await store.upsertTheme(theme)
        try await store.upsertChannels(channels)
        for ch in channels {
            try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        }
        let videos = (0..<6).map { i in
            TestFixtures.video(
                id: "vs_\(i)",
                channelId: channels[i % channels.count].channelId,
                title: "Science Episode \(i)",
                publishedAt: now - (i + 1) * 3600,
                rawDurationSec: 1200,
                viewCount: 300_000 - i * 10_000
            )
        }
        try await store.upsertVideos(videos)
        try await scheduler.rebuildSchedule(now: now)

        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: true)
        await vm.loadGuide(ensureSchedule: false)

        let activeBefore = try #require(vm.activeSlot)
        let requestIdBefore = vm.playbackRequestId
        let slotsBefore = try #require(vm.slotsByTheme[theme.themeId])
        #expect(slotsBefore.count >= 3)
        let futureSlot = slotsBefore[1]

        // 1. Right-click skip a FUTURE slot -> active video & playbackRequestId MUST NOT be interrupted!
        await vm.skipSlot(futureSlot, scope: .thirtyDays)
        #expect(vm.activeSlot?.video.videoId == activeBefore.video.videoId)
        #expect(vm.playbackRequestId == requestIdBefore)
        #expect(vm.activeUndoAction != nil)
        let slotsAfterFutureSkip = try #require(vm.slotsByTheme[theme.themeId])
        #expect(!slotsAfterFutureSkip.contains { $0.video.videoId == futureSlot.video.videoId })

        // Undoing a future-slot skip restores it WITHOUT retuning or restarting active playback!
        await vm.undoLastCurationAction()
        #expect(vm.activeSlot?.video.videoId == activeBefore.video.videoId)
        #expect(vm.playbackRequestId == requestIdBefore)
        let slotsAfterUndo = try #require(vm.slotsByTheme[theme.themeId])
        #expect(slotsAfterUndo.contains { $0.video.videoId == futureSlot.video.videoId })

        // 2. Skipping the ACTIVE slot immediately advances playback!
        await vm.skipSlot(activeBefore, scope: .once)
        #expect(vm.activeSlot?.video.videoId != activeBefore.video.videoId)
        #expect(vm.playbackRequestId != requestIdBefore)

        // 3. Volume & Mute state transitions
        vm.setPlayerVolume(0.42)
        #expect(abs(vm.playerVolume - 0.42) < 1e-6)
        #expect(vm.isPlayerMuted == false)

        vm.togglePlayerMute()
        #expect(vm.isPlayerMuted == true)
        #expect(vm.effectivePlayerVolume == 0.0)

        // Dragging volume up while muted automatically unmutes!
        vm.setPlayerVolume(0.7)
        #expect(vm.isPlayerMuted == false)
        #expect(abs(vm.effectivePlayerVolume - 0.7) < 1e-6)

        // Dragging to 0 then unmuting restores last audible volume!
        vm.setPlayerVolume(0.0)
        vm.togglePlayerMute()
        #expect(vm.isPlayerMuted == false)
        #expect(vm.playerVolume > 0.1)

        // NaN & out-of-range clamping
        vm.setPlayerVolume(.nan)
        #expect(vm.playerVolume > 0.1)
        vm.setPlayerVolume(2.5)
        #expect(vm.playerVolume == 1.0)
        vm.setPlayerVolume(-0.4)
        #expect(vm.playerVolume == 0.0)

        // 4. Mark active video as watched from video options menu -> records watch_history & advances immediately
        let watchedTarget = try #require(vm.activeSlot)
        await vm.markCurrentVideoAsWatched()
        let historyEntry = try await store.fetchWatchHistory(videoId: watchedTarget.video.videoId)
        #expect(historyEntry?.percentWatched == 100)
        #expect(vm.activeSlot?.video.videoId != watchedTarget.video.videoId)
    }

    @MainActor
    @Test("Don't Record Watch History pauses automatic watch tracking, logs ignored IDs, and still honors explicit Mark as Watched (100%)")
    func pauseWatchHistoryRecordingAndExplicitMarkWatched() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_766_110_000
        let clock = FixedClock(nowUnix: now)

        let theme = TestFixtures.theme(id: "t-doc", channelNumber: 8, name: "Documentaries")
        let channel = TestFixtures.channel(id: "UC_DOC_1", title: "Case Files", isSubscribed: true)
        try await store.upsertTheme(theme)
        try await store.upsertChannel(channel)
        try await store.assignChannel(channel.channelId, toTheme: theme.themeId)

        var videos: [Video] = []
        var slots: [EPGSlot] = []
        for idx in 0..<5 {
            let v = TestFixtures.video(
                id: "doc_vid_\(idx)",
                channelId: channel.channelId,
                title: "Case File #\(idx)",
                publishedAt: now - 3600 * (idx + 1),
                rawDurationSec: 1000
            )
            videos.append(v)
            slots.append(
                EPGSlot(
                    themeId: theme.themeId,
                    videoId: v.videoId,
                    startTime: now + idx * 1000,
                    endTime: now + (idx + 1) * 1000,
                    curationScore: 95 - Double(idx)
                )
            )
        }
        try await store.upsertVideos(videos)
        try await store.replaceAllSlots(forTheme: theme.themeId, with: slots)

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: false)
        await vm.loadGuide(ensureSchedule: false)
        await vm.selectTheme(theme.themeId)

        // Turn OFF Record Watch History (Don't Record Watch History)
        await vm.setRecordWatchHistory(false)
        #expect(vm.settings.recordWatchHistory == false)
        #expect(vm.isRecordingWatchHistory == false)

        let pausedSlot = try #require(vm.activeSlot)
        // Simulate watching 75% of the active video while history recording is paused
        await vm.handleTelemetry(
            PlayerTelemetry(
                videoId: pausedSlot.video.videoId,
                currentTimeSec: 750,
                durationSec: 1000,
                isPlaying: true
            )
        )

        // MUST NOT write to watch_history, and MUST record video ID in PausedWatchHistoryRegistry
        #expect(try await store.fetchWatchHistory(videoId: pausedSlot.video.videoId) == nil)
        let ignoredSet = await PausedWatchHistoryRegistry.loadSet(from: store)
        #expect(ignoredSet.contains(pausedSlot.video.videoId))

        // Explicit "Mark as Watched (100%)" on an upcoming slot still records 100% and repairs that theme without interrupting playback
        let upcomingSlot = try #require(vm.slotsByTheme[theme.themeId]?[1])
        await vm.markSlotAsWatched(upcomingSlot)
        let markedFuture = try #require(try await store.fetchWatchHistory(videoId: upcomingSlot.video.videoId))
        #expect(markedFuture.percentWatched == 100)
        #expect(vm.activeSlot?.video.videoId == pausedSlot.video.videoId)

        // Explicit "Mark as Watched (100%)" on the active video records 100%, removes from ignored set, and advances
        await vm.markCurrentVideoAsWatched()
        let markedCurrent = try #require(try await store.fetchWatchHistory(videoId: pausedSlot.video.videoId))
        #expect(markedCurrent.percentWatched == 100)
        let ignoredAfterMark = await PausedWatchHistoryRegistry.loadSet(from: store)
        #expect(!ignoredAfterMark.contains(pausedSlot.video.videoId))
        #expect(vm.activeSlot?.video.videoId != pausedSlot.video.videoId)

        // Resume Record Watch History -> telemetry past threshold records normally again
        await vm.setRecordWatchHistory(true)
        #expect(vm.isRecordingWatchHistory == true)
        let nextActive = try #require(vm.activeSlot)
        await vm.handleTelemetry(
            PlayerTelemetry(
                videoId: nextActive.video.videoId,
                currentTimeSec: 400,
                durationSec: 1000,
                isPlaying: true
            )
        )
        let recordedAfterResume = try #require(try await store.fetchWatchHistory(videoId: nextActive.video.videoId))
        #expect(recordedAfterResume.percentWatched == 40)
    }

    @MainActor
    @Test("GuideViewModel downloads SponsorBlock segments on play & auto-advance, handles settings toggle, expired active slots, and stat dedup")
    func onPlaySponsorBlockHydrationExpiredSlotsAndDedup() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_766_200_000
        let clock = FixedClock(nowUnix: now)

        let theme = TestFixtures.theme(id: "t-sb-live", channelNumber: 9, name: "Tech Live")
        let channel = TestFixtures.channel(id: "UC_SB_1", title: "Sponsor Creator", isSubscribed: true)
        try await store.upsertTheme(theme)
        try await store.upsertChannel(channel)
        try await store.assignChannel(channel.channelId, toTheme: theme.themeId)

        let v1 = TestFixtures.video(
            id: "v_play_1",
            channelId: channel.channelId,
            title: "First Video",
            publishedAt: now - 10 * 86_400,
            rawDurationSec: 900,
            viewCount: 500_000
        )
        let v2 = TestFixtures.video(
            id: "v_play_2",
            channelId: channel.channelId,
            title: "Second Video",
            publishedAt: now - 10 * 86_400,
            rawDurationSec: 900,
            viewCount: 400_000
        )
        try await store.upsertVideos([v1, v2])

        let seg1 = SponsorSegment(
            segmentUUID: "sb-v1-sponsor",
            videoId: "v_play_1",
            category: .sponsor,
            actionType: .skip,
            startSec: 30.0,
            endSec: 90.0
        )
        let seg2 = SponsorSegment(
            segmentUUID: "sb-v2-intro",
            videoId: "v_play_2",
            category: .intro,
            actionType: .skip,
            startSec: 0.0,
            endSec: 20.0
        )
        let provider = MockSegmentProvider(segmentsByVideo: [
            "v_play_1": [seg1],
            "v_play_2": [seg2]
        ])

        // Production config: prefetchSponsorBlockOnSchedule == false!
        let scheduler = EPGScheduler(store: store, segmentProvider: provider, prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        // Start with SponsorBlock disabled so nothing fetches initially.
        var disabledSettings = CurationSettings()
        disabledSettings.sponsorBlockEnabled = false
        try await store.saveCurationSettings(disabledSettings, updatedAt: now)

        let vm = GuideViewModel(
            store: store,
            scheduler: scheduler,
            segmentProvider: provider,
            clock: clock,
            autoTuneOnLoad: true
        )
        var callbackUpdates: [(String, [SponsorSegment])] = []
        vm.onActiveSponsorSegmentsUpdated = { videoId, segs in
            callbackUpdates.append((videoId, segs))
        }

        await vm.loadGuide(ensureSchedule: false)
        await vm.waitForPendingSponsorFetches()
        #expect(vm.activeSlot?.video.videoId == "v_play_1")
        #expect(vm.activeSlot?.segments.isEmpty == true)

        // 1. Enabling SponsorBlock in Settings immediately triggers on-play download for active + nextSlot!
        var enabledSettings = disabledSettings
        enabledSettings.sponsorBlockEnabled = true
        try await store.saveCurationSettings(enabledSettings, updatedAt: now + 1)
        vm.applyUpdatedSettings(enabledSettings)
        await vm.waitForPendingSponsorFetches()

        #expect(vm.activeSlot?.segments == [seg1])
        #expect(vm.nextSlot?.segments == [seg2])
        #expect(callbackUpdates.last?.0 == "v_play_1")
        #expect(callbackUpdates.last?.1 == [seg1])
        #expect(try await store.fetchSponsorFetchMetadata(forVideo: "v_play_1")?.queriedAllCategories == true)
        #expect(try await store.fetchSponsorFetchMetadata(forVideo: "v_play_2")?.queriedAllCategories == true)

        // 2. Restart from beginning resets livePlaybackTimeSec cleanly (never stale latestTelemetrySnapshot).
        await vm.handleTelemetry(PlayerTelemetry(videoId: "v_play_1", currentTimeSec: 240.0, durationSec: 900.0, isPlaying: true))
        #expect(vm.livePlaybackTimeSec == 240.0)
        vm.restartCurrentVideoFromBeginning()
        #expect(vm.livePlaybackTimeSec == 0.0)

        // 3. Stat deduplication within the same playbackRequestId prevents double-counting retried seeks.
        let skipEvent = SponsorSkipEvent(
            videoId: "v_play_1",
            segmentUUID: "sb-v1-sponsor",
            category: .sponsor,
            startSec: 30.0,
            endSec: 90.0,
            savedSec: 60.0,
            skippedAt: now + 10
        )
        await vm.recordSponsorSkip(skipEvent)
        await vm.recordSponsorSkip(skipEvent)
        #expect(try await store.fetchSponsorStats().count == 1)

        // 4. Paused active slot whose EPG endTime <= now still pulls freshly written SQLite segments on loadGuide!
        let newSeg1 = SponsorSegment(
            segmentUUID: "sb-v1-outro",
            videoId: "v_play_1",
            category: .outro,
            actionType: .skip,
            startSec: 840.0,
            endSec: 890.0
        )
        try await store.replaceSegments(
            forVideo: "v_play_1",
            segments: [seg1, newSeg1],
            fetchedAt: now + 2000,
            queriedAllCategories: true
        )
        clock.advance(by: 1200) // Advance past v_play_1's 900s slot endTime!
        await vm.loadGuide(ensureSchedule: false)
        #expect(vm.activeSlot?.video.videoId == "v_play_1")
        #expect(vm.activeSlot?.segments == [seg1, newSeg1])
    }

    @MainActor
    @Test("GuideViewModel refreshes legacy partial-category caches with all categories and cancels stale channel-surf fetches")
    func partialCategoryLegacyRefreshAndChannelSurfCancellation() async throws {
        final class RecordingChannelSurfProvider: SegmentProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var queriedCategoriesByVideo: [String: [SponsorCategory]] = [:]
            private var segmentsByVideo: [String: [SponsorSegment]]
            private var delayVideoId: String?

            init(segmentsByVideo: [String: [SponsorSegment]], delayVideoId: String? = nil) {
                self.segmentsByVideo = segmentsByVideo
                self.delayVideoId = delayVideoId
            }

            func recordedCategories(for videoId: String) -> [SponsorCategory]? {
                lock.withLock { queriedCategoriesByVideo[videoId] }
            }

            func fetchSegments(videoId: String, categories: [SponsorCategory]) async throws -> [SponsorSegment] {
                lock.withLock { queriedCategoriesByVideo[videoId] = categories }
                let shouldDelay = lock.withLock { delayVideoId == videoId }
                if shouldDelay {
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                let allowed = Set(categories)
                let all = lock.withLock { segmentsByVideo[videoId] ?? [] }
                return all.filter { allowed.contains($0.category) }
            }

            func mergeOverlappingIntervals(segments: [SponsorSegment], autoSkipCategories: Set<SponsorCategory>) -> [TimeIntervalRange] {
                []
            }

            func effectiveDuration(rawDurationSec: Int, segments: [SponsorSegment], autoSkipCategories: Set<SponsorCategory>) -> Int {
                max(ConfigConstants.minEffectiveDurationSec, rawDurationSec)
            }
        }

        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_766_300_000
        let clock = FixedClock(nowUnix: now)

        let t1 = TestFixtures.theme(id: "t-surf-1", channelNumber: 2, name: "Channel A")
        let t2 = TestFixtures.theme(id: "t-surf-2", channelNumber: 3, name: "Channel B")
        let c1 = TestFixtures.channel(id: "UC_SURF_1", title: "Creator A", isSubscribed: true)
        let c2 = TestFixtures.channel(id: "UC_SURF_2", title: "Creator B", isSubscribed: true)
        try await store.upsertTheme(t1)
        try await store.upsertTheme(t2)
        try await store.upsertChannels([c1, c2])
        try await store.assignChannel(c1.channelId, toTheme: t1.themeId)
        try await store.assignChannel(c2.channelId, toTheme: t2.themeId)

        let vA = TestFixtures.video(id: "vid_surf_A", channelId: c1.channelId, title: "Slow A", publishedAt: now - 10 * 86_400, rawDurationSec: 900)
        let vB = TestFixtures.video(id: "vid_surf_B", channelId: c2.channelId, title: "Fast B", publishedAt: now - 10 * 86_400, rawDurationSec: 900)
        try await store.upsertVideos([vA, vB])

        // Seed legacy pre-v4 partial cache (only 1 sponsor segment, NO sponsor_fetch_metadata row!)
        let partialSegB = SponsorSegment(segmentUUID: "b-sponsor", videoId: "vid_surf_B", category: .sponsor, actionType: .skip, startSec: 20, endSec: 50)
        let missingIntroB = SponsorSegment(segmentUUID: "b-intro", videoId: "vid_surf_B", category: .intro, actionType: .skip, startSec: 0, endSec: 12)
        try await store.replaceSegments(forVideo: "vid_surf_B", segments: [partialSegB])

        let provider = RecordingChannelSurfProvider(
            segmentsByVideo: [
                "vid_surf_A": [SponsorSegment(segmentUUID: "a-s", videoId: "vid_surf_A", category: .sponsor, actionType: .skip, startSec: 10, endSec: 40)],
                "vid_surf_B": [missingIntroB, partialSegB]
            ],
            delayVideoId: "vid_surf_A"
        )
        let scheduler = EPGScheduler(store: store, segmentProvider: provider, prefetchSponsorBlockOnSchedule: false)
        try await scheduler.rebuildSchedule(now: now)

        let vm = GuideViewModel(
            store: store,
            scheduler: scheduler,
            segmentProvider: provider,
            clock: clock,
            autoTuneOnLoad: false
        )
        await vm.loadGuide(ensureSchedule: false)

        // Tune Channel A (slow network fetch starts), then immediately surf to Channel B!
        await vm.selectTheme(t1.themeId)
        await vm.selectTheme(t2.themeId)
        await vm.waitForPendingSponsorFetches()

        // Channel B MUST be active, refreshed with ALL categories (discovering missingIntroB despite legacy partial row!).
        #expect(vm.activeSlot?.video.videoId == "vid_surf_B")
        #expect(provider.recordedCategories(for: "vid_surf_B") == SponsorCategory.allCases)
        #expect(vm.activeSlot?.segments.map(\.segmentUUID) == ["b-intro", "b-sponsor"])
        #expect(try await store.fetchSponsorFetchMetadata(forVideo: "vid_surf_B")?.queriedAllCategories == true)
    }

    @Test("GuideViewModel.regenerateGuide replaces all channels and regenerateChannel preserves unrelated active playback")
    @MainActor
    func guideViewModelRegenerateAllAndSingleChannel() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_765_960_000
        let clock = FixedClock(nowUnix: now)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)

        let tA = TestFixtures.theme(id: "t-a", channelNumber: 2, name: "Alpha", maxDurationSec: 14_400)
        let tB = TestFixtures.theme(id: "t-b", channelNumber: 4, name: "Beta", maxDurationSec: 14_400)
        try await store.upsertTheme(tA)
        try await store.upsertTheme(tB)

        for i in 0..<3 {
            try await store.upsertChannel(TestFixtures.channel(id: "UC_A_\(i)", isSubscribed: true))
            try await store.assignChannel("UC_A_\(i)", toTheme: tA.themeId)
            try await store.upsertChannel(TestFixtures.channel(id: "UC_B_\(i)", isSubscribed: true))
            try await store.assignChannel("UC_B_\(i)", toTheme: tB.themeId)
        }
        for i in 0..<30 {
            try await store.upsertVideo(TestFixtures.video(
                id: "va_\(i)",
                channelId: "UC_A_\(i % 3)",
                publishedAt: now - (i + 1) * 1800,
                rawDurationSec: 10_800
            ))
            try await store.upsertVideo(TestFixtures.video(
                id: "vb_\(i)",
                channelId: "UC_B_\(i % 3)",
                publishedAt: now - (i + 1) * 1800,
                rawDurationSec: 10_800
            ))
        }
        try await store.saveCurationSettings(CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true), updatedAt: now)

        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: true)
        await vm.loadGuide(ensureSchedule: true)

        let initialAIds = Set((vm.slotsByTheme[tA.themeId] ?? []).map(\.video.videoId))
        let initialBIds = Set((vm.slotsByTheme[tB.themeId] ?? []).map(\.video.videoId))
        #expect(initialAIds.count == 8)
        #expect(initialBIds.count == 8)
        let initialActiveId = try #require(vm.activeSlot?.video.videoId)
        let initialRequestId = vm.playbackRequestId
        #expect(vm.activeThemeId == tA.themeId)

        // Regenerating non-active channel B must NOT interrupt active playback on channel A
        await vm.regenerateChannel(themeId: tB.themeId, seed: 101)
        let afterSingleBIds = Set((vm.slotsByTheme[tB.themeId] ?? []).map(\.video.videoId))
        #expect(afterSingleBIds.count == 8)
        #expect(afterSingleBIds.intersection(initialBIds).isEmpty)
        #expect(vm.activeSlot?.video.videoId == initialActiveId)
        #expect(vm.playbackRequestId == initialRequestId)

        // Regenerating ALL channels replaces both A and B with fresh videos
        await vm.regenerateGuide(seed: 202)
        let afterAllAIds = Set((vm.slotsByTheme[tA.themeId] ?? []).map(\.video.videoId))
        let afterAllBIds = Set((vm.slotsByTheme[tB.themeId] ?? []).map(\.video.videoId))
        #expect(afterAllAIds.count == 8)
        #expect(afterAllBIds.count == 8)
        #expect(afterAllAIds.intersection(initialAIds).isEmpty)
        #expect(afterAllBIds.intersection(afterSingleBIds).isEmpty)
        #expect(vm.activeSlot?.video.videoId != initialActiveId)
    }
}
