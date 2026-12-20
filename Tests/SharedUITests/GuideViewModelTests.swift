import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("GuideViewModel")
@MainActor
struct GuideViewModelTests {
    // MARK: - Guide Loading & Enrichment

    @Test("loadGuide loads active themes, enriches slots with channels and SponsorBlock segments, and sets active/next slots")
    func loadsActiveThemesAndEnrichedSlots() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)

        await vm.loadGuide(ensureSchedule: true)

        #expect(vm.errorMessage == nil)
        #expect(vm.isLoading == false)
        #expect(vm.themes.map(\.themeId) == ["theme-tech", "theme-science", "theme-history"])
        #expect(!vm.themes.contains { $0.themeId == env.inactiveTheme.themeId })

        let techSlots = try #require(vm.slotsByTheme["theme-tech"])
        #expect(techSlots.count >= 2)
        #expect(vm.activeThemeId == "theme-tech")
        #expect(vm.activeTheme?.channelNumber == 2)

        let active = try #require(vm.activeSlot)
        let next = try #require(vm.nextSlot)
        #expect(active.slot.themeId == "theme-tech")
        #expect(next.slot.themeId == "theme-tech")
        #expect(next.slot.startTime == active.slot.endTime)
        #expect(!active.channel.title.isEmpty)

        // Verify SponsorBlock segments were hydrated onto the matching enriched slot
        let slotWithSponsor = techSlots.first { $0.video.videoId == "vid_tech_1_1" }
        #expect(slotWithSponsor?.segments.count == 1)
        #expect(slotWithSponsor?.segments.first?.category == .sponsor)

        // Verify searchResults matches titles, creators, and theme names
        vm.searchQuery = "Mars Orbit"
        #expect(!vm.searchResults.isEmpty)
        #expect(vm.searchResults.allSatisfy { $0.slot.themeId == "theme-science" })

        vm.searchQuery = "   "
        #expect(vm.searchResults.isEmpty)
    }

    // MARK: - Channel Surfing & 2-Digit Numeric Tuning

    @Test("surfChannel wraps forward and backward across active themes")
    func channelSurfWrapAround() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        #expect(vm.activeThemeId == "theme-tech") // index 0

        await vm.surfChannel(delta: 1)
        #expect(vm.activeThemeId == "theme-science") // index 1
        #expect(vm.activeSlot?.slot.themeId == "theme-science")

        await vm.surfChannel(delta: 1)
        #expect(vm.activeThemeId == "theme-history") // index 2

        // Wrap forward from last to first
        await vm.surfChannel(delta: 1)
        #expect(vm.activeThemeId == "theme-tech") // index 0

        // Wrap backward from first to last
        await vm.surfChannel(delta: -1)
        #expect(vm.activeThemeId == "theme-history") // index 2
    }

    @Test("appendNumericDigit buffers 2 digits ('0', '4') and tunes immediately to CH 04, plus commitNumericBuffer handles single-digit timeout")
    func numericChannelTuning() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        #expect(vm.activeTheme?.channelNumber == 2)

        // Non-digit characters are ignored
        await vm.appendNumericDigit("x")
        #expect(vm.numericTuneBuffer.isEmpty)

        // First digit buffers without tuning yet
        await vm.appendNumericDigit("0")
        #expect(vm.numericTuneBuffer == "0")
        #expect(vm.activeTheme?.channelNumber == 2)

        // Second digit triggers immediate tune to CH 04 and clears buffer
        await vm.appendNumericDigit("4")
        #expect(vm.numericTuneBuffer == "")
        #expect(vm.activeThemeId == "theme-science")
        #expect(vm.activeTheme?.channelNumber == 4)

        // Single digit + timeout commit tunes to CH 07
        await vm.appendNumericDigit("7")
        #expect(vm.numericTuneBuffer == "7")
        await vm.commitNumericBuffer()
        #expect(vm.numericTuneBuffer == "")
        #expect(vm.activeThemeId == "theme-history")
        #expect(vm.activeTheme?.channelNumber == 7)

        // Unknown channel clears buffer and keeps current channel
        await vm.appendNumericDigit("9")
        await vm.appendNumericDigit("9")
        #expect(vm.numericTuneBuffer == "")
        #expect(vm.activeThemeId == "theme-history")
    }

    @Test("selectSlot honors startFromBeginning, live clock sync, launchFullScreenOnSelect, and restartCurrentVideoFromBeginning")
    func selectSlotAndRestart() async throws {
        let env = try await SeededGuideEnvironment.make()
        var customSettings = CurationSettings()
        customSettings.launchFullScreenOnSelect = true
        customSettings.channelTuningMode = .syncToLiveClock
        try await env.store.saveCurationSettings(customSettings, updatedAt: env.clock.nowUnix)

        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        // Advance 90 seconds into the active slot
        env.clock.advance(by: 90)
        let scienceSlot = try #require(vm.slotsByTheme["theme-science"]?.first)

        await vm.selectSlot(scienceSlot, startFromBeginning: false)
        #expect(vm.activeThemeId == "theme-science")
        #expect(vm.requestedStartSeconds == 90)
        #expect(vm.isFullScreen == true)

        let previousRequestId = vm.playbackRequestId
        vm.restartCurrentVideoFromBeginning()
        #expect(vm.requestedStartSeconds == 0)
        #expect(vm.playbackRequestId != previousRequestId)
        #expect(vm.telemetry.currentTimeSec == 0)
    }

    // MARK: - Mid-Stream Curation & Undo Restoration

    @Test("skipCurrentVideo replaces active slot immediately and undoLastCurationAction restores exact state")
    func skipAndUndoRestoresExactState() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let originalSlot = try #require(vm.activeSlot)
        let originalSlots = try #require(vm.slotsByTheme["theme-tech"]).map(\.slot)
        let originalVideoId = originalSlot.video.videoId

        // Quick skip (< 15s) -> dismisses video and replaces slot immediately
        vm.telemetry = PlayerTelemetry(videoId: originalVideoId, currentTimeSec: 8, durationSec: 1200)
        await vm.skipCurrentVideo()

        let undoAction = try #require(vm.activeUndoAction)
        #expect(undoAction.kind == .skipVideo)
        #expect(undoAction.videoId == originalVideoId)
        #expect(vm.activeSlot?.video.videoId != originalVideoId)

        let dismissedVideo = try await env.store.fetchVideo(id: originalVideoId)
        #expect(dismissedVideo?.isDismissed == true)

        // Undo restores dismissed flag and exact slot snapshot
        await vm.undoLastCurationAction()

        #expect(vm.activeUndoAction == nil)
        #expect(vm.activeSlot?.video.videoId == originalVideoId)
        let restoredVideo = try await env.store.fetchVideo(id: originalVideoId)
        #expect(restoredVideo?.isDismissed == false)
        let restoredSlots = try #require(vm.slotsByTheme["theme-tech"]).map(\.slot)
        #expect(restoredSlots.map(\.videoId) == originalSlots.map(\.videoId))
        #expect(restoredSlots.map(\.startTime) == originalSlots.map(\.startTime))
    }

    @Test("hideCurrentCreatorFromTheme excludes creator from active theme only and undo restores it")
    func hideCreatorFromThemeAndUndo() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let originalSlot = try #require(vm.activeSlot)
        let creatorId = originalSlot.video.channelId
        let originalVideoId = originalSlot.video.videoId

        await vm.hideCurrentCreatorFromTheme()

        #expect(vm.activeUndoAction?.kind == .hideCreatorFromTheme)
        #expect(vm.activeSlot?.video.channelId != creatorId)

        let excluded = try await env.store.fetchExcludedChannelIds(forTheme: "theme-tech")
        #expect(excluded.contains(creatorId))

        // Every remaining slot in theme-tech must exclude that creator
        let remainingTechSlots = vm.slotsByTheme["theme-tech"] ?? []
        #expect(!remainingTechSlots.contains { $0.video.channelId == creatorId })

        await vm.undoLastCurationAction()

        #expect(vm.activeUndoAction == nil)
        let excludedAfterUndo = try await env.store.fetchExcludedChannelIds(forTheme: "theme-tech")
        #expect(!excludedAfterUndo.contains(creatorId))
        #expect(vm.activeSlot?.video.videoId == originalVideoId)
    }

    @Test("blockCurrentChannelGlobally removes creator from all themes and undo unblocks and restores")
    func blockChannelGloballyAndUndo() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let originalSlot = try #require(vm.activeSlot)
        let creatorId = originalSlot.video.channelId
        let originalVideoId = originalSlot.video.videoId

        await vm.blockCurrentChannelGlobally()

        #expect(vm.activeUndoAction?.kind == .blockChannelGlobally)
        let blockedChannel = try await env.store.fetchChannel(id: creatorId)
        #expect(blockedChannel?.isBlocked == true)
        #expect(vm.activeSlot?.video.channelId != creatorId)

        // Creator must not appear in any active theme's schedule
        for (_, slots) in vm.slotsByTheme {
            #expect(!slots.contains { $0.video.channelId == creatorId })
        }

        await vm.undoLastCurationAction()

        #expect(vm.activeUndoAction == nil)
        let unblockedChannel = try await env.store.fetchChannel(id: creatorId)
        #expect(unblockedChannel?.isBlocked == false)
        #expect(vm.activeSlot?.video.videoId == originalVideoId)
    }

    @Test("dismissCurrentVideo and clearExpiredUndoAction work with deterministic clock")
    func dismissAndUndoExpiry() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let originalVideoId = try #require(vm.activeSlot?.video.videoId)
        await vm.dismissCurrentVideo()

        #expect(vm.activeUndoAction?.kind == .dismissVideo)
        #expect((try await env.store.fetchVideo(id: originalVideoId))?.isDismissed == true)

        // Still valid 3 seconds later
        env.clock.advance(by: 3)
        vm.clearExpiredUndoAction()
        #expect(vm.activeUndoAction != nil)

        // Expired after 6-second window
        env.clock.advance(by: ConfigConstants.curationActionUndoWindowSec)
        vm.clearExpiredUndoAction()
        #expect(vm.activeUndoAction == nil)
    }

    // MARK: - Telemetry Watch Tracking

    @Test("handleTelemetry marks video watched once at >= 15% or >= 60s with source .local")
    func handleTelemetryWatchedThresholds() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        // 1) Below both thresholds (10% of 300s = 30s < 60s) -> not recorded
        await vm.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tech_1_1", currentTimeSec: 30, durationSec: 300, isPlaying: true)
        )
        #expect(try await env.store.fetchWatchHistory(videoId: "vid_tech_1_1") == nil)

        // 2) Crosses 15% threshold (45s / 300s = 15%) -> recorded once with source .local
        await vm.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tech_1_1", currentTimeSec: 45, durationSec: 300, isPlaying: true)
        )
        let firstRecord = try #require(try await env.store.fetchWatchHistory(videoId: "vid_tech_1_1"))
        #expect(firstRecord.source == .local)
        #expect(firstRecord.percentWatched == 15)
        #expect(firstRecord.progressSec == 45)

        // Subsequent telemetry tick for the same video must NOT overwrite watch_history
        env.clock.advance(by: 100)
        await vm.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tech_1_1", currentTimeSec: 180, durationSec: 300, isPlaying: true)
        )
        let afterSecondTick = try #require(try await env.store.fetchWatchHistory(videoId: "vid_tech_1_1"))
        #expect(afterSecondTick.progressSec == 45)
        #expect(afterSecondTick.watchedAt == firstRecord.watchedAt)

        // 3) Long video (3600s) at 60s is only 1% (< 15%) but meets watchedMinSeconds (60s) -> recorded!
        await vm.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tech_2_1", currentTimeSec: 60, durationSec: 3600, isPlaying: true)
        )
        let longVideoRecord = try #require(try await env.store.fetchWatchHistory(videoId: "vid_tech_2_1"))
        #expect(longVideoRecord.source == .local)
        #expect(longVideoRecord.progressSec == 60)
        #expect(longVideoRecord.percentWatched == 1)
    }

    // MARK: - SponsorBlock Skip Stats

    @Test("recordSponsorSkip prepends recent event, persists stat, updates totalTimeSavedSec, and clears matching prompt")
    func recordSponsorSkipPersistsAndAccumulates() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let promptSeg = SponsorSegment(
            segmentUUID: "seg-uuid-1",
            videoId: "vid_tech_1_1",
            category: .sponsor,
            startSec: 100,
            endSec: 145
        )
        vm.pendingSponsorPrompt = promptSeg

        let event1 = SponsorSkipEvent(
            videoId: "vid_tech_1_1",
            segmentUUID: "seg-uuid-1",
            category: .sponsor,
            startSec: 100,
            endSec: 145,
            savedSec: 45,
            skippedAt: env.clock.nowUnix
        )
        await vm.recordSponsorSkip(event1)

        #expect(vm.pendingSponsorPrompt == nil)
        #expect(vm.recentSkipEvents.count == 1)
        #expect(vm.recentSkipEvents.first == event1)
        #expect(abs(vm.totalTimeSavedSec - 45.0) < 0.001)

        let event2 = SponsorSkipEvent(
            videoId: "vid_tech_1_1",
            segmentUUID: "seg-uuid-2",
            category: .selfpromo,
            startSec: 500,
            endSec: 530,
            savedSec: 30,
            skippedAt: env.clock.nowUnix + 10
        )
        await vm.recordSponsorSkip(event2)

        #expect(vm.recentSkipEvents.count == 2)
        #expect(vm.recentSkipEvents.first == event2)
        #expect(abs(vm.totalTimeSavedSec - 75.0) < 0.001)

        let storedStats = try await env.store.fetchSponsorStats()
        #expect(storedStats.count == 2)
    }

    // MARK: - Audio Normalization Cycling

    @Test("cycleAudioNormalizationMode cycles Standard -> Night -> Off -> Standard and persists to store")
    func cycleAudioNormalizationMode() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        #expect(vm.activeAudioMode == .standardBroadcast)

        await vm.cycleAudioNormalizationMode()
        #expect(vm.activeAudioMode == .lateNightBoost)
        #expect((try await env.store.fetchCurationSettings()).audioNormalizationMode == .lateNightBoost)

        await vm.cycleAudioNormalizationMode()
        #expect(vm.activeAudioMode == .off)
        #expect((try await env.store.fetchCurationSettings()).audioNormalizationMode == .off)

        await vm.cycleAudioNormalizationMode()
        #expect(vm.activeAudioMode == .standardBroadcast)
        #expect((try await env.store.fetchCurationSettings()).audioNormalizationMode == .standardBroadcast)
    }

    // MARK: - Unplayable Video, Continuous Play & Watch History Flags

    @Test("handleUnplayableVideo marks video unavailable and replaces active slot")
    func handleUnplayableVideoReplacesSlot() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let brokenVideoId = try #require(vm.activeSlot?.video.videoId)
        let priorRequestId = vm.playbackRequestId

        await vm.handleUnplayableVideo(videoId: brokenVideoId)

        let videoRecord = try await env.store.fetchVideo(id: brokenVideoId)
        #expect(videoRecord?.isUnavailable == true)
        #expect(vm.activeSlot != nil)
        #expect(vm.activeSlot?.video.videoId != brokenVideoId)
        #expect(vm.playbackRequestId != priorRequestId)
    }

    @Test("handleVideoEnded advances to next slot when continuousPlay is enabled and pauses when disabled")
    func handleVideoEndedContinuousPlay() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let firstSlot = try #require(vm.activeSlot)
        let expectedNext = try #require(vm.nextSlot)

        // When disabled, does not advance
        vm.settings.continuousPlay = false
        await vm.handleVideoEnded()
        #expect(vm.activeSlot?.video.videoId == firstSlot.video.videoId)

        // When enabled, advances to next scheduled slot
        vm.settings.continuousPlay = true
        await vm.handleVideoEnded()
        #expect(vm.activeSlot?.video.videoId == expectedNext.video.videoId)
        #expect(vm.requestedStartSeconds == 0)
    }

    @Test("markVideoWatched and setAllowReplay update watch_history cleanly")
    func markWatchedAndAllowReplay() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        await vm.markVideoWatched(videoId: "vid_tech_1_1", watched: true)
        let entry = try #require(try await env.store.fetchWatchHistory(videoId: "vid_tech_1_1"))
        #expect(entry.source == .manual)
        #expect(entry.percentWatched == 100)
        #expect(entry.allowReplay == false)

        await vm.setAllowReplay(videoId: "vid_tech_1_1", allowReplay: true)
        let updated = try #require(try await env.store.fetchWatchHistory(videoId: "vid_tech_1_1"))
        #expect(updated.allowReplay == true)

        await vm.markVideoWatched(videoId: "vid_tech_1_1", watched: false)
        #expect(try await env.store.fetchWatchHistory(videoId: "vid_tech_1_1") == nil)
    }

    @Test("autoTuneOnLoad false stays untuned so untuned channels scroll past without watching, and StarterThemesCatalog seeds channels")
    func untunedChannelsScrollPastWithoutWatchingAndStarterThemesSeed() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock, autoTuneOnLoad: false)
        await vm.loadGuide()

        // Does NOT auto-tune or play any channel on launch
        #expect(vm.activeThemeId == nil)
        #expect(vm.activeSlot == nil)
        #expect(!(vm.slotsByTheme["theme-tech"] ?? []).isEmpty)

        // Non-playing or untuned telemetry MUST NOT record watch_history
        await vm.handleTelemetry(
            PlayerTelemetry(videoId: "vid_tech_1_1", currentTimeSec: 300, durationSec: 600, isPlaying: true)
        )
        #expect(try await env.store.fetchWatchHistory(videoId: "vid_tech_1_1") == nil)

        // Explicitly tuning into theme-tech activates playback, and untuneChannel() stops watching cleanly
        await vm.selectTheme("theme-tech")
        let tunedVideoId = try #require(vm.activeSlot?.video.videoId)
        await vm.handleTelemetry(
            PlayerTelemetry(videoId: tunedVideoId, currentTimeSec: 120, durationSec: 600, isPlaying: false)
        )
        #expect(try await env.store.fetchWatchHistory(videoId: tunedVideoId) == nil)

        await vm.handleTelemetry(
            PlayerTelemetry(videoId: tunedVideoId, currentTimeSec: 120, durationSec: 600, isPlaying: true)
        )
        #expect(try await env.store.fetchWatchHistory(videoId: tunedVideoId)?.source == .local)

        vm.untuneChannel()
        #expect(vm.activeThemeId == nil)
        #expect(vm.activeSlot == nil)

        // StarterThemesCatalog seeds all 8 starter themes on an empty database and maps subscriptions
        let freshStore = try SQLiteDatabaseStore(inMemory: true)
        let seeded = try await StarterThemesCatalog.seedIfEmpty(in: freshStore, now: env.clock.nowUnix)
        #expect(seeded.count == StarterThemesCatalog.definitions.count)
        let settings = try await freshStore.fetchCurationSettings()
        #expect(settings.perThemeAudioOverrides["starter-music"] == .attenuateOnly)

        let ch = TestFixtures.channel(id: "UC_STARTER_1", title: "Tech Sub", isSubscribed: true)
        try await freshStore.upsertChannel(ch)
        var vid = TestFixtures.video(id: "vid_starter_1", channelId: ch.channelId)
        vid.categoryId = "28"
        try await freshStore.upsertVideo(vid)
        try await StarterThemesCatalog.assignSubscribedChannels([ch], videos: [vid], in: freshStore)

        let allSubsAssigned = try await freshStore.fetchChannelIds(forTheme: StarterThemesCatalog.allSubscriptionsThemeId)
        let techAssigned = try await freshStore.fetchChannelIds(forTheme: "starter-tech-hardware")
        #expect(allSubsAssigned.contains(ch.channelId))
        #expect(techAssigned.contains(ch.channelId))
    }

    @Test("cycleAudioNormalizationMode re-fetches latest CurationSettings and never overwrites unrelated Settings edits")
    func cycleAudioNormalizationPreservesUnrelatedSettings() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        // Simulate SettingsViewModel & ThemeEditorViewModel persisting changes directly to SQLite
        // while GuideViewModel still holds its launch-time snapshot.
        var externallyUpdated = try await env.store.fetchCurationSettings()
        externallyUpdated.viewPriority = .maximum
        externallyUpdated.recencyWindow = .pastMonth
        externallyUpdated.epgZoomPointsPerMinute = 14.0
        externallyUpdated.perThemeAudioOverrides["theme-science"] = .attenuateOnly
        try await env.store.saveCurationSettings(externallyUpdated, updatedAt: env.clock.nowUnix + 5)

        await vm.cycleAudioNormalizationMode()

        let persisted = try await env.store.fetchCurationSettings()
        #expect(persisted.audioNormalizationMode == .lateNightBoost)
        #expect(persisted.viewPriority == .maximum)
        #expect(persisted.recencyWindow == .pastMonth)
        #expect(persisted.epgZoomPointsPerMinute == 14.0)
        #expect(persisted.perThemeAudioOverrides["theme-science"] == .attenuateOnly)
        #expect(vm.settings.viewPriority == .maximum)
    }

    @Test("NaN and infinite telemetry values are safely clamped without trapping")
    func handlesNonFiniteTelemetrySafely() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let active = try #require(vm.activeSlot)
        vm.requestedStartSeconds = .nan

        await vm.handleTelemetry(
            PlayerTelemetry(
                videoId: active.video.videoId,
                currentTimeSec: .infinity,
                durationSec: .nan,
                isPlaying: true
            )
        )
        #expect(vm.remainingSeconds(for: active) != nil)
        #expect(vm.progressFraction(for: active) != nil)
        _ = vm.displaySlots(for: active.slot.themeId, at: env.clock.nowUnix)

        await vm.handleTelemetry(
            PlayerTelemetry(
                videoId: active.video.videoId,
                currentTimeSec: .nan,
                durationSec: .infinity,
                isPlaying: true
            )
        )
        await vm.markVideoWatched(videoId: active.video.videoId, watched: true)
        let entry = try #require(try await env.store.fetchWatchHistory(videoId: active.video.videoId))
        #expect(entry.progressSec == 0)
    }

    @Test("displaySlots emits strictly non-overlapping timeline for anchorIndex > 0 and EOF does not rewind to raw.first")
    func nonOverlappingTimelineAndEOFAdvance() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(
            store: env.store,
            scheduler: env.scheduler,
            clock: env.clock,
            autoTuneOnLoad: false,
            freezeUntunedTimelines: true
        )
        await vm.loadGuide()

        let techSlots = try #require(vm.slotsByTheme["theme-tech"])
        #expect(techSlots.count >= 2)
        let secondSlot = techSlots[1]

        // Tune directly into index 1 (anchorIndex > 0) and send live progress.
        await vm.selectSlot(secondSlot, startFromBeginning: true)
        await vm.handleTelemetry(
            PlayerTelemetry(
                videoId: secondSlot.video.videoId,
                currentTimeSec: 120,
                durationSec: Double(secondSlot.video.rawDurationSec),
                isPlaying: true
            )
        )
        let displayed = vm.displaySlots(for: "theme-tech", at: env.clock.nowUnix)
        #expect(!displayed.isEmpty)
        for idx in 0..<max(0, displayed.count - 1) {
            #expect(displayed[idx].slot.endTime <= displayed[idx + 1].slot.startTime)
        }

        // Advance clock by 300s so raw[0] starts before anchorStart (now - 120) and extends past it:
        // buildRemainingTimeline must clip raw[0] cleanly to anchorStart with zero overlap.
        let laterDisplayed = vm.displaySlots(for: "theme-tech", at: env.clock.nowUnix + 300)
        #expect(laterDisplayed.count >= 2)
        for idx in 0..<(laterDisplayed.count - 1) {
            #expect(laterDisplayed[idx].slot.endTime <= laterDisplayed[idx + 1].slot.startTime)
        }

        // Now tune theme-science, play video 0 to EOF, advance to video 1, switch away, and verify no rewind.
        await vm.selectTheme("theme-science")
        let sciFirst = try #require(vm.activeSlot)
        let sciNext = try #require(vm.nextSlot)
        await vm.handleVideoEnded()
        #expect(vm.activeSlot?.video.videoId == sciNext.video.videoId)
        #expect(vm.startedProgressByVideoId[sciFirst.video.videoId] == nil)

        await vm.selectTheme("theme-tech")
        let frozenSci = vm.displaySlots(for: "theme-science", at: env.clock.nowUnix + 60)
        #expect(frozenSci.first?.video.videoId == sciNext.video.videoId)
    }

    @Test("handleUnplayableVideo ignores stale callbacks after channel switch and tracking caches stay bounded")
    func staleUnplayableIgnoredAndCachesBounded() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.loadGuide()

        let oldVideoId = try #require(vm.activeSlot?.video.videoId)
        await vm.selectTheme("theme-science")
        let scienceVideoId = try #require(vm.activeSlot?.video.videoId)

        // Late unplayable callback for previously tuned video must NOT replace current channel's video.
        await vm.handleUnplayableVideo(videoId: oldVideoId)
        #expect(vm.activeThemeId == "theme-science")
        #expect(vm.activeSlot?.video.videoId == scienceVideoId)

        // Seed > 500 progress entries and verify reloadGuideSnapshot prunes them cleanly.
        for idx in 0..<550 {
            vm.startedProgressByVideoId["stale_vid_\(idx)"] = 42
        }
        await vm.loadGuide(ensureSchedule: false)
        #expect(vm.startedProgressByVideoId.count <= 500)
    }

    @Test("Mid-video restart restore, partial-progress resume option, and end-screen early skip mark watched & advance")
    func midVideoRestorePartialResumeAndEndScreenSkip() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm1 = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock, autoTuneOnLoad: false)
        await vm1.loadGuide()
        await vm1.selectTheme("theme-tech")

        let firstSlot = try #require(vm1.activeSlot)
        let secondSlot = try #require(vm1.nextSlot)
        let durationSec = Double(max(600, firstSlot.video.rawDurationSec))

        // Simulate watching 240s into the video, then closing the app mid-video.
        await vm1.handleTelemetry(PlayerTelemetry(
            videoId: firstSlot.video.videoId,
            currentTimeSec: 240,
            durationSec: durationSec,
            isPlaying: true
        ))
        await vm1.persistCurrentPlaybackCheckpoint(force: true)

        // Fresh GuideViewModel (simulating app relaunch): restores exact channel, video at head, and 240s position!
        let vm2 = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock, autoTuneOnLoad: false)
        await vm2.loadGuide(ensureSchedule: false)
        let didRestore = await vm2.restoreLastPlaybackSessionIfNeeded()
        #expect(didRestore == true)
        #expect(vm2.activeThemeId == "theme-tech")
        #expect(vm2.activeSlot?.video.videoId == firstSlot.video.videoId)
        #expect(abs(vm2.requestedStartSeconds - 240) < 2.0)

        // At `duration - 4s` (seconds before end), millisecond end-screen skip (default 400 ms)
        // must NOT prematurely cut off the video.
        await vm2.handleTelemetry(PlayerTelemetry(
            videoId: firstSlot.video.videoId,
            currentTimeSec: durationSec - 4.0,
            durationSec: durationSec,
            isPlaying: true
        ))
        #expect(vm2.activeSlot?.video.videoId == firstSlot.video.videoId)

        // Missing live telemetry duration (`durationSec == 0`) must never trigger early skip via integer `rawDurationSec`.
        await vm2.handleTelemetry(PlayerTelemetry(
            videoId: firstSlot.video.videoId,
            currentTimeSec: durationSec - 0.2,
            durationSec: 0,
            isPlaying: true
        ))
        #expect(vm2.activeSlot?.video.videoId == firstSlot.video.videoId)

        // Within the final 400 ms (`duration - 0.3s`), must mark video 100% watched and advance to `secondSlot`.
        await vm2.handleTelemetry(PlayerTelemetry(
            videoId: firstSlot.video.videoId,
            currentTimeSec: durationSec - 0.3,
            durationSec: durationSec,
            isPlaying: true
        ))
        #expect(vm2.activeSlot?.video.videoId == secondSlot.video.videoId)
        let watchedEntry = try await env.store.fetchWatchHistory(videoId: firstSlot.video.videoId)
        #expect(watchedEntry?.percentWatched == 100)

        // Test partial-progress resume option toggled ON vs OFF on a video started earlier (e.g. months ago).
        try await env.store.upsertWatchHistory(WatchHistoryEntry(
            videoId: secondSlot.video.videoId,
            watchedAt: env.clock.nowUnix - 86_400 * 90,
            progressSec: 185,
            percentWatched: 30,
            allowReplay: false,
            source: .local
        ))
        var settings = try await env.store.fetchCurationSettings()
        settings.resumePartiallyWatchedVideos = false
        try await env.store.saveCurationSettings(settings, updatedAt: env.clock.nowUnix)
        let vmDisabled = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock, autoTuneOnLoad: false)
        await vmDisabled.loadGuide(ensureSchedule: false)
        await vmDisabled.selectSlot(secondSlot, startFromBeginning: false)
        #expect(vmDisabled.requestedStartSeconds == 0)

        settings.resumePartiallyWatchedVideos = true
        try await env.store.saveCurationSettings(settings, updatedAt: env.clock.nowUnix + 1)
        let vmEnabled = GuideViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock, autoTuneOnLoad: false)
        await vmEnabled.loadGuide(ensureSchedule: false)
        await vmEnabled.selectSlot(secondSlot, startFromBeginning: false)
        #expect(abs(vmEnabled.requestedStartSeconds - 185) < 1.0)
    }

    @Test("handleVideoEnded preserves past slot so blocking next creator never repeats just-played creator even with watch history paused")
    func handleVideoEndedThenBlockNextDoesNotRepeatJustPlayedCreator() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_750_000_000)
        let theme = TestFixtures.theme(id: "t_no_repeat", channelNumber: 2, name: "Tech & Hardware")
        try await store.upsertTheme(theme)

        let chA = TestFixtures.channel(id: "UC_A", title: "Creator A", isSubscribed: true, medianViews: 5_000_000)
        let chB = TestFixtures.channel(id: "UC_B", title: "Creator B", isSubscribed: true, medianViews: 400_000)
        let chC = TestFixtures.channel(id: "UC_C", title: "Creator C", isSubscribed: true, medianViews: 10_000)
        try await store.upsertChannels([chA, chB, chC])
        for ch in [chA, chB, chC] {
            try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        }

        let baseNow = clock.nowUnix
        try await store.upsertVideos([
            TestFixtures.video(id: "v_a1", channelId: "UC_A", publishedAt: baseNow - 3600, rawDurationSec: 900, viewCount: 10_000_000, likeCount: 900_000),
            TestFixtures.video(id: "v_a2", channelId: "UC_A", publishedAt: baseNow - 1800, rawDurationSec: 900, viewCount: 9_000_000, likeCount: 800_000),
            TestFixtures.video(id: "v_b1", channelId: "UC_B", publishedAt: baseNow - 2400, rawDurationSec: 900, viewCount: 300_000, likeCount: 20_000),
            TestFixtures.video(id: "v_c1", channelId: "UC_C", publishedAt: baseNow - 7200, rawDurationSec: 900, viewCount: 5_000, likeCount: 150)
        ])

        // Disable watch history recording to prove SQLite past-slot preservation alone prevents repeats!
        var settings = CurationSettings(preferSubscribedRatio: 1.0, dynamicCreatorVariety: true)
        settings.recordWatchHistory = false
        try await store.saveCurationSettings(settings, updatedAt: baseNow)

        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "v_a1", startTime: baseNow, endTime: baseNow + 900, curationScore: 0.95),
            EPGSlot(themeId: theme.themeId, videoId: "v_b1", startTime: baseNow + 900, endTime: baseNow + 1800, curationScore: 0.80)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: true)
        await vm.loadGuide(ensureSchedule: false)
        #expect(vm.activeSlot?.video.videoId == "v_a1")

        // Finish Video A1 and advance to Video B1 (Creator B).
        clock.advance(by: 600)
        await vm.handleVideoEnded()
        #expect(vm.activeSlot?.video.videoId == "v_b1")

        // Immediately block Creator B -> must tune to Creator C (v_c1), NEVER repeat Creator A (v_a2)!
        clock.advance(by: 10)
        await vm.blockCurrentChannelGlobally()
        #expect(vm.activeSlot?.video.channelId == "UC_C")
        #expect(vm.activeSlot?.video.videoId == "v_c1")
    }

    @Test("Guide auto-refreshes every 30 minutes or faster when queue drops to <= 3 hours without interrupting playback")
    func rollingGuideAutoRefreshCadenceAndLowQueueTopUp() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_750_000_000)
        let theme = TestFixtures.theme(id: "t_rolling", channelNumber: 4, name: "Science & Space")
        try await store.upsertTheme(theme)

        let ch1 = TestFixtures.channel(id: "UC_R1", title: "Channel 1", isSubscribed: true, medianViews: 100_000)
        let ch2 = TestFixtures.channel(id: "UC_R2", title: "Channel 2", isSubscribed: true, medianViews: 100_000)
        let ch3 = TestFixtures.channel(id: "UC_R3", title: "Channel 3", isSubscribed: true, medianViews: 100_000)
        try await store.upsertChannels([ch1, ch2, ch3])
        for ch in [ch1, ch2, ch3] {
            try await store.assignChannel(ch.channelId, toTheme: theme.themeId)
        }

        let baseNow = clock.nowUnix
        // Seed 18 one-hour videos (18h total), but initially schedule only a 3-hour queue (3 slots).
        var allVideos: [Video] = []
        for idx in 0..<18 {
            let chId = ["UC_R1", "UC_R2", "UC_R3"][idx % 3]
            allVideos.append(TestFixtures.video(
                id: "roll_\(idx)",
                channelId: chId,
                publishedAt: baseNow - (idx + 1) * 600,
                rawDurationSec: 3600,
                viewCount: 100_000 - idx * 500,
                likeCount: 5_000
            ))
        }
        try await store.upsertVideos(allVideos)
        try await store.saveCurationSettings(CurationSettings(preferSubscribedRatio: 1.0), updatedAt: baseNow)

        // Start with only 3 hours queued on the channel.
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "roll_0", startTime: baseNow, endTime: baseNow + 3600, curationScore: 0.9),
            EPGSlot(themeId: theme.themeId, videoId: "roll_1", startTime: baseNow + 3600, endTime: baseNow + 7200, curationScore: 0.8),
            EPGSlot(themeId: theme.themeId, videoId: "roll_2", startTime: baseNow + 7200, endTime: baseNow + 10_800, curationScore: 0.7)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: true)
        await vm.loadGuide(ensureSchedule: false)

        let initialActiveId = try #require(vm.activeSlot?.video.videoId)
        let initialRequestId = vm.playbackRequestId
        #expect(vm.remainingQueueSeconds(for: theme.themeId) == 10_800)
        #expect(vm.themesNeedingQueueTopUp() == [theme.themeId])
        #expect(vm.shouldRefreshRollingSchedule() == true)

        // Fast refresh triggers immediately for <= 3h queue and tops up to all 18h WITHOUT disrupting active playback!
        let didFastRefresh = await vm.refreshRollingScheduleIfNeeded()
        #expect(didFastRefresh == true)
        #expect(vm.activeSlot?.video.videoId == initialActiveId)
        #expect(vm.playbackRequestId == initialRequestId)
        #expect(vm.remainingQueueSeconds(for: theme.themeId) > ConfigConstants.epgLowQueueThresholdSec)
        #expect(vm.themesNeedingQueueTopUp().isEmpty)

        // With healthy >3h queue, should NOT refresh at +10 min, MUST refresh at +30 min (1800s).
        clock.advance(by: 600)
        #expect(vm.shouldRefreshRollingSchedule() == false)
        #expect(await vm.refreshRollingScheduleIfNeeded() == false)

        clock.advance(by: 1200) // total +1800s (30 minutes)
        #expect(vm.shouldRefreshRollingSchedule() == true)
        let didPeriodicRefresh = await vm.refreshRollingScheduleIfNeeded()
        #expect(didPeriodicRefresh == true)
        #expect(vm.activeSlot?.video.videoId == initialActiveId)
        #expect(vm.playbackRequestId == initialRequestId)
    }

    @Test("Early end-screen skip plus native ended never double-advances, deduped recordSponsorSkip clears prompt, and SponsorBlock resume keeps endTime > now")
    func endScreenNoDoubleAdvancePromptClearAndSponsorResumeEndTime() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_750_000_000)
        let theme = TestFixtures.theme(id: "t_p3", channelNumber: 6, name: "Tech")
        let ch = TestFixtures.channel(id: "UC_P3", title: "Creator", isSubscribed: true, medianViews: 50_000)
        try await store.upsertTheme(theme)
        try await store.upsertChannel(ch)
        try await store.assignChannel(ch.channelId, toTheme: theme.themeId)

        let now = clock.nowUnix
        // Video A has rawDurationSec = 600, SponsorBlock effectiveDurationSec = 480
        var vA = TestFixtures.video(id: "vA", channelId: ch.channelId, publishedAt: now - 3600, rawDurationSec: 600)
        vA.effectiveDurationSec = 480
        let vB = TestFixtures.video(id: "vB", channelId: ch.channelId, publishedAt: now - 1800, rawDurationSec: 600)
        let vC = TestFixtures.video(id: "vC", channelId: ch.channelId, publishedAt: now - 900, rawDurationSec: 600)
        try await store.upsertVideos([vA, vB, vC])
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: "vA", startTime: now, endTime: now + 480, curationScore: 0.9),
            EPGSlot(themeId: theme.themeId, videoId: "vB", startTime: now + 480, endTime: now + 1080, curationScore: 0.8),
            EPGSlot(themeId: theme.themeId, videoId: "vC", startTime: now + 1080, endTime: now + 1680, curationScore: 0.7)
        ])

        // 1. Resuming vA at 520s (past effectiveDurationSec=480, before rawDurationSec=600) MUST persist endTime > now!
        await LastPlaybackSession.save(
            LastPlaybackSession(themeId: theme.themeId, videoId: "vA", positionSec: 520, durationSec: 600, savedAt: now - 10),
            in: store
        )
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider(), prefetchSponsorBlockOnSchedule: false)
        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock, autoTuneOnLoad: false)
        await vm.loadGuide(ensureSchedule: false)
        let restored = await vm.restoreLastPlaybackSessionIfNeeded()
        #expect(restored == true)
        #expect(vm.activeSlot?.video.videoId == "vA")
        let restoredEndTime = try #require(vm.slotsByTheme[theme.themeId]?.first?.slot.endTime)
        #expect(restoredEndTime > now)

        // 2. Deduped recordSponsorSkip on retry MUST still clear pendingSponsorPrompt!
        let promptSeg = SponsorSegment(segmentUUID: "seg-pr-1", videoId: "vA", category: .musicOfftopic, actionType: .skip, startSec: 530, endSec: 550)
        let skipEvt = SponsorSkipEvent(videoId: "vA", segmentUUID: "seg-pr-1", category: .musicOfftopic, startSec: 530, endSec: 550, savedSec: 20, skippedAt: now)
        vm.pendingSponsorPrompt = promptSeg
        await vm.recordSponsorSkip(skipEvt)
        #expect(vm.pendingSponsorPrompt == nil)
        // Simulate retry re-prompting same UUID -> second recordSponsorSkip hits dedup yet MUST still clear prompt!
        vm.pendingSponsorPrompt = promptSeg
        await vm.recordSponsorSkip(skipEvt)
        #expect(vm.pendingSponsorPrompt == nil)

        // 3. Early end-screen skip advances vA -> vB; trailing native handleVideoEnded with vA's stale requestId MUST NOT advance vB -> vC!
        let vARequestId = vm.playbackRequestId
        let didEarly = await vm.handleTelemetry(
            PlayerTelemetry(videoId: "vA", currentTimeSec: 599.7, durationSec: 600.0, isPlaying: true)
        )
        #expect(didEarly == true)
        #expect(vm.activeSlot?.video.videoId == "vB")

        await vm.handleVideoEnded(expectedVideoId: "vA", expectedPlaybackRequestId: vARequestId)
        #expect(vm.activeSlot?.video.videoId == "vB")
    }
}
