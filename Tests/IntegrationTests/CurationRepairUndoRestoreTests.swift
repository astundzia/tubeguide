import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacHoverHUD
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTestSupport

@Suite("Workflow 3: Interactive Hover Curation + Instant Schedule Repair + 6s Undo + Settings Restore E2E")
struct CurationRepairUndoRestoreTests {
    private static let baseNow = 1_797_422_400

    /// Seeds a deterministic two-theme world (`theme-tech` CH 02 and `theme-science` CH 05) where
    /// `UC_SHARED_STAR` is a top-scoring subscribed creator appearing in BOTH themes via keyword scoping,
    /// alongside 3 dedicated creators per theme for healthy replacement pools.
    private static func seedMultiThemeWorld(
        store: SQLiteDatabaseStore,
        now: Int
    ) async throws -> (techTheme: Theme, scienceTheme: Theme) {
        let channels: [Channel] = [
            TestFixtures.channel(id: "UC_SHARED_STAR", title: "Shared Star Creator", isSubscribed: true, medianViews: 150_000),
            TestFixtures.channel(id: "UC_TECH_B", title: "Tech Builder B", isSubscribed: true, medianViews: 100_000),
            TestFixtures.channel(id: "UC_TECH_C", title: "Tech Builder C", isSubscribed: true, medianViews: 100_000),
            TestFixtures.channel(id: "UC_TECH_D", title: "Tech Builder D", isSubscribed: true, medianViews: 100_000),
            TestFixtures.channel(id: "UC_SCI_E", title: "Science Lab E", isSubscribed: true, medianViews: 100_000),
            TestFixtures.channel(id: "UC_SCI_F", title: "Science Lab F", isSubscribed: true, medianViews: 100_000),
            TestFixtures.channel(id: "UC_SCI_G", title: "Science Lab G", isSubscribed: true, medianViews: 100_000)
        ]
        try await store.upsertChannels(channels)

        let techTheme = TestFixtures.theme(
            id: "theme-tech",
            channelNumber: 2,
            name: "Tech & Engineering",
            minDurationSec: 180,
            maxDurationSec: 7200
        )
        let scienceTheme = TestFixtures.theme(
            id: "theme-science",
            channelNumber: 5,
            name: "Science & Space",
            minDurationSec: 180,
            maxDurationSec: 7200
        )
        try await store.upsertTheme(techTheme)
        try await store.upsertTheme(scienceTheme)

        // Assign shared creator to BOTH themes, plus 3 distinct backup creators per theme.
        for cid in ["UC_SHARED_STAR", "UC_TECH_B", "UC_TECH_C", "UC_TECH_D"] {
            try await store.assignChannel(cid, toTheme: techTheme.themeId)
        }
        for cid in ["UC_SHARED_STAR", "UC_SCI_E", "UC_SCI_F", "UC_SCI_G"] {
            try await store.assignChannel(cid, toTheme: scienceTheme.themeId)
        }

        // Exclude cross-theme tagged videos of UC_SHARED_STAR so both themes reliably schedule
        // UC_SHARED_STAR without 72h cross-theme video ID starvation.
        _ = try await store.addKeywordRule(ThemeKeywordRule(themeId: techTheme.themeId, ruleType: .exclude, pattern: "SciOnly"))
        _ = try await store.addKeywordRule(ThemeKeywordRule(themeId: scienceTheme.themeId, ruleType: .exclude, pattern: "TechOnly"))

        var videos: [Video] = []

        // Shared creator's top-scoring videos for Tech (high views & freshest so one airs first)
        for i in 1...6 {
            videos.append(
                TestFixtures.video(
                    id: "vid_shared_tech_\(i)",
                    channelId: "UC_SHARED_STAR",
                    title: "Shared Star TechOnly Episode \(i)",
                    publishedAt: now - (i * 600),
                    rawDurationSec: 3600,
                    viewCount: 950_000 - (i * 10_000),
                    likeCount: 45_000,
                    fetchedAt: now
                )
            )
        }
        // Shared creator's top-scoring videos for Science
        for i in 1...6 {
            videos.append(
                TestFixtures.video(
                    id: "vid_shared_sci_\(i)",
                    channelId: "UC_SHARED_STAR",
                    title: "Shared Star SciOnly Episode \(i)",
                    publishedAt: now - (i * 600),
                    rawDurationSec: 3600,
                    viewCount: 950_000 - (i * 10_000),
                    likeCount: 45_000,
                    fetchedAt: now
                )
            )
        }

        // Dedicated Tech creators' videos (10 each = 30h backup pool)
        for (cIdx, cid) in ["UC_TECH_B", "UC_TECH_C", "UC_TECH_D"].enumerated() {
            for i in 1...10 {
                videos.append(
                    TestFixtures.video(
                        id: "vid_tech_\(cIdx)_\(i)",
                        channelId: cid,
                        title: "Tech Backup \(cid) #\(i)",
                        publishedAt: now - 50_000 - (cIdx * 3600) - (i * 1800),
                        rawDurationSec: 3600,
                        viewCount: 180_000 - (i * 5_000),
                        likeCount: 7_000,
                        fetchedAt: now
                    )
                )
            }
        }

        // Dedicated Science creators' videos (10 each = 30h backup pool)
        for (cIdx, cid) in ["UC_SCI_E", "UC_SCI_F", "UC_SCI_G"].enumerated() {
            for i in 1...10 {
                videos.append(
                    TestFixtures.video(
                        id: "vid_sci_\(cIdx)_\(i)",
                        channelId: cid,
                        title: "Science Backup \(cid) #\(i)",
                        publishedAt: now - 50_000 - (cIdx * 3600) - (i * 1800),
                        rawDurationSec: 3600,
                        viewCount: 180_000 - (i * 5_000),
                        likeCount: 7_000,
                        fetchedAt: now
                    )
                )
            }
        }

        try await store.upsertVideos(videos)
        return (techTheme, scienceTheme)
    }

    @Test("Skip < 15s dismisses and repairs immediately, 6s Undo restores slot and clears isDismissed, and expires at 6s")
    @MainActor
    func skipUnder15sDismissalRepairUndoAndExpiry() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)
        let (techTheme, _) = try await Self.seedMultiThemeWorld(store: store, now: Self.baseNow)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        await guideVM.loadGuide(ensureSchedule: true)

        let originalSlot = try #require(guideVM.activeSlot)
        let originalVideoId = originalSlot.video.videoId

        // Simulate watching 8 seconds (< 15s quick-skip dismiss threshold).
        await guideVM.handleTelemetry(
            PlayerTelemetry(
                videoId: originalVideoId,
                currentTimeSec: 8,
                durationSec: Double(originalSlot.video.rawDurationSec),
                isPlaying: true
            )
        )

        await guideVM.skipCurrentVideo()

        // Active slot must be immediately replaced and original video dismissed in SQLite.
        let replacementSlot = try #require(guideVM.activeSlot)
        #expect(replacementSlot.video.videoId != originalVideoId)

        let dismissedVideo = try #require(try await store.fetchVideo(id: originalVideoId))
        #expect(dismissedVideo.isDismissed == true)
        #expect(try await store.fetchWatchHistory(videoId: originalVideoId) == nil)

        let techVideoIdsAfterSkip = Set((guideVM.slotsByTheme[techTheme.themeId] ?? []).map(\.video.videoId))
        #expect(!techVideoIdsAfterSkip.contains(originalVideoId))

        // Verify 6s Undo window metadata.
        let undoAction = try #require(guideVM.activeUndoAction)
        #expect(undoAction.kind == .skipVideo)
        #expect(undoAction.videoId == originalVideoId)
        #expect(undoAction.expiresAt == Self.baseNow + ConfigConstants.curationActionUndoWindowSec)

        // Still valid after 3 seconds (< 6s).
        clock.advance(by: 3)
        guideVM.clearExpiredUndoAction()
        #expect(guideVM.activeUndoAction != nil)

        // Undo restores the original slot and clears isDismissed in SQLite.
        await guideVM.undoLastCurationAction()
        #expect(guideVM.activeUndoAction == nil)
        #expect(guideVM.activeSlot?.video.videoId == originalVideoId)

        let restoredVideo = try #require(try await store.fetchVideo(id: originalVideoId))
        #expect(restoredVideo.isDismissed == false)

        // Skip again and verify Undo toast expires cleanly once 6s elapse.
        await guideVM.skipCurrentVideo()
        #expect(guideVM.activeUndoAction != nil)
        clock.advance(by: ConfigConstants.curationActionUndoWindowSec)
        guideVM.clearExpiredUndoAction()
        #expect(guideVM.activeUndoAction == nil)
    }

    @Test("Skip >= 15s records local watch history (not isDismissed), replaces slot immediately, and Undo cleans up watch history")
    @MainActor
    func skipOver15sMarksWatchedAndUndoRestores() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)
        _ = try await Self.seedMultiThemeWorld(store: store, now: Self.baseNow)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        await guideVM.loadGuide(ensureSchedule: true)

        let originalSlot = try #require(guideVM.activeSlot)
        let originalVideoId = originalSlot.video.videoId

        // Watch 25s (>= 15s threshold, < 60s & < 15% of 3600s so handleTelemetry hasn't written watch_history yet).
        await guideVM.handleTelemetry(
            PlayerTelemetry(
                videoId: originalVideoId,
                currentTimeSec: 25,
                durationSec: Double(originalSlot.video.rawDurationSec),
                isPlaying: true
            )
        )
        #expect(try await store.fetchWatchHistory(videoId: originalVideoId) == nil)

        await guideVM.skipCurrentVideo()
        #expect(guideVM.activeSlot?.video.videoId != originalVideoId)

        let videoAfterSkip = try #require(try await store.fetchVideo(id: originalVideoId))
        #expect(videoAfterSkip.isDismissed == false)

        let watchEntry = try #require(try await store.fetchWatchHistory(videoId: originalVideoId))
        #expect(watchEntry.source == .local)
        #expect(watchEntry.progressSec == 25)
        #expect(watchEntry.percentWatched == 100)

        // Undo restores the original slot and removes the local watch_history entry created by skip.
        await guideVM.undoLastCurationAction()
        #expect(guideVM.activeSlot?.video.videoId == originalVideoId)
        #expect(try await store.fetchWatchHistory(videoId: originalVideoId) == nil)
    }

    @Test("Hide Creator purges active theme only, Undo restores, and SettingsViewModel.unmuteChannel restores cleanly")
    @MainActor
    func hideCreatorThemeScopedRepairUndoAndSettingsUnmute() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)
        let (techTheme, scienceTheme) = try await Self.seedMultiThemeWorld(store: store, now: Self.baseNow)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        let settingsVM = SettingsViewModel(store: store, scheduler: scheduler, clock: clock)

        await guideVM.loadGuide(ensureSchedule: true)
        await guideVM.selectTheme(techTheme.themeId)

        // Confirm UC_SHARED_STAR is active in Tech AND also scheduled in Science.
        let activeBeforeHide = try #require(guideVM.activeSlot)
        #expect(activeBeforeHide.video.channelId == "UC_SHARED_STAR")

        let scienceSlotsBefore = guideVM.slotsByTheme[scienceTheme.themeId] ?? []
        let scienceSharedBefore = scienceSlotsBefore.filter { $0.video.channelId == "UC_SHARED_STAR" }
        #expect(!scienceSharedBefore.isEmpty)

        // 1. Hide Creator from Tech theme.
        await guideVM.hideCurrentCreatorFromTheme()

        #expect(guideVM.activeUndoAction?.kind == .hideCreatorFromTheme)
        #expect(guideVM.activeSlot?.video.channelId != "UC_SHARED_STAR")

        // Tech theme must contain ZERO slots from UC_SHARED_STAR.
        let techSlotsAfterHide = guideVM.slotsByTheme[techTheme.themeId] ?? []
        #expect(techSlotsAfterHide.allSatisfy { $0.video.channelId != "UC_SHARED_STAR" })
        #expect(!techSlotsAfterHide.isEmpty)

        // Science theme MUST remain completely unaffected!
        let scienceSlotsAfterHide = guideVM.slotsByTheme[scienceTheme.themeId] ?? []
        #expect(scienceSlotsAfterHide.map(\.slot) == scienceSlotsBefore.map(\.slot))

        #expect(try await store.fetchExcludedChannelIds(forTheme: techTheme.themeId).contains("UC_SHARED_STAR"))
        #expect(!((try await store.fetchExcludedChannelIds(forTheme: scienceTheme.themeId)).contains("UC_SHARED_STAR")))

        // 2. Undo restores UC_SHARED_STAR to Tech theme and clears the exclusion.
        await guideVM.undoLastCurationAction()
        #expect(guideVM.activeUndoAction == nil)
        #expect(guideVM.activeSlot?.video.channelId == "UC_SHARED_STAR")
        #expect(try await store.fetchExcludedChannelIds(forTheme: techTheme.themeId).isEmpty)

        // 3. Re-hide UC_SHARED_STAR from Tech, then restore via SettingsViewModel.unmuteChannel(_:fromTheme:).
        await guideVM.hideCurrentCreatorFromTheme()
        #expect((guideVM.slotsByTheme[techTheme.themeId] ?? []).allSatisfy { $0.video.channelId != "UC_SHARED_STAR" })

        await settingsVM.load()
        #expect(settingsVM.themeExclusions.count == 1)
        #expect(settingsVM.themeExclusions.first?.exclusion.channelId == "UC_SHARED_STAR")
        #expect(settingsVM.themeExclusions.first?.exclusion.themeId == techTheme.themeId)
        #expect(settingsVM.themeExclusions.first?.channelTitle == "Shared Star Creator")
        #expect(settingsVM.themeExclusions.first?.themeName == techTheme.name)

        await settingsVM.unmuteChannel("UC_SHARED_STAR", fromTheme: techTheme.themeId)
        #expect(settingsVM.themeExclusions.isEmpty)
        #expect(settingsVM.hasPendingRebuildChanges == true)
        #expect(try await store.fetchExcludedChannelIds(forTheme: techTheme.themeId).isEmpty)

        // Apply settings rebuild to Live Guide and verify UC_SHARED_STAR returns to Tech.
        await settingsVM.saveAndApplyToLiveGuide()
        #expect(settingsVM.hasPendingRebuildChanges == false)

        await guideVM.loadGuide(ensureSchedule: false)
        let techSlotsAfterRestore = guideVM.slotsByTheme[techTheme.themeId] ?? []
        #expect(techSlotsAfterRestore.contains { $0.video.channelId == "UC_SHARED_STAR" })
    }

    @Test("Block Channel Globally purges ALL themes, Undo restores all themes, and SettingsViewModel.unblockChannel restores")
    @MainActor
    func blockChannelGloballyPurgeUndoAndSettingsUnblock() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)
        let (techTheme, scienceTheme) = try await Self.seedMultiThemeWorld(store: store, now: Self.baseNow)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        let settingsVM = SettingsViewModel(store: store, scheduler: scheduler, clock: clock)

        await guideVM.loadGuide(ensureSchedule: true)
        await guideVM.selectTheme(techTheme.themeId)

        let activeBeforeBlock = try #require(guideVM.activeSlot)
        #expect(activeBeforeBlock.video.channelId == "UC_SHARED_STAR")
        #expect((guideVM.slotsByTheme[scienceTheme.themeId] ?? []).contains { $0.video.channelId == "UC_SHARED_STAR" })

        // 1. Block UC_SHARED_STAR globally across ALL active themes.
        await guideVM.blockCurrentChannelGlobally()

        #expect(guideVM.activeUndoAction?.kind == .blockChannelGlobally)
        #expect(guideVM.activeSlot?.video.channelId != "UC_SHARED_STAR")
        #expect(try await store.fetchChannel(id: "UC_SHARED_STAR")?.isBlocked == true)

        // Both Tech AND Science must have ZERO slots from UC_SHARED_STAR.
        let techAfterBlock = guideVM.slotsByTheme[techTheme.themeId] ?? []
        let scienceAfterBlock = guideVM.slotsByTheme[scienceTheme.themeId] ?? []
        #expect(!techAfterBlock.isEmpty)
        #expect(!scienceAfterBlock.isEmpty)
        #expect(techAfterBlock.allSatisfy { $0.video.channelId != "UC_SHARED_STAR" })
        #expect(scienceAfterBlock.allSatisfy { $0.video.channelId != "UC_SHARED_STAR" })

        // 2. Undo restores UC_SHARED_STAR across BOTH themes and unblocks in SQLite.
        await guideVM.undoLastCurationAction()
        #expect(guideVM.activeUndoAction == nil)
        #expect(try await store.fetchChannel(id: "UC_SHARED_STAR")?.isBlocked == false)
        #expect((guideVM.slotsByTheme[techTheme.themeId] ?? []).contains { $0.video.channelId == "UC_SHARED_STAR" })
        #expect((guideVM.slotsByTheme[scienceTheme.themeId] ?? []).contains { $0.video.channelId == "UC_SHARED_STAR" })

        // 3. Re-block globally, verify SettingsViewModel lists it, and restore via unblockChannel(_:).
        await guideVM.blockCurrentChannelGlobally()
        #expect((guideVM.slotsByTheme[techTheme.themeId] ?? []).allSatisfy { $0.video.channelId != "UC_SHARED_STAR" })
        #expect((guideVM.slotsByTheme[scienceTheme.themeId] ?? []).allSatisfy { $0.video.channelId != "UC_SHARED_STAR" })

        await settingsVM.load()
        #expect(settingsVM.blockedChannels.map(\.channelId) == ["UC_SHARED_STAR"])

        await settingsVM.unblockChannel("UC_SHARED_STAR")
        #expect(settingsVM.blockedChannels.isEmpty)
        #expect(settingsVM.hasPendingRebuildChanges == true)
        #expect(try await store.fetchChannel(id: "UC_SHARED_STAR")?.isBlocked == false)

        await settingsVM.saveAndApplyToLiveGuide()
        await guideVM.loadGuide(ensureSchedule: false)

        #expect((guideVM.slotsByTheme[techTheme.themeId] ?? []).contains { $0.video.channelId == "UC_SHARED_STAR" })
        #expect((guideVM.slotsByTheme[scienceTheme.themeId] ?? []).contains { $0.video.channelId == "UC_SHARED_STAR" })
    }

    @Test("KeyboardShortcutRouter drives GuideViewModel channel surfing, audio normalization cycling, and skip curation")
    @MainActor
    func keyboardShortcutRouterDrivesGuideViewModel() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)
        let (techTheme, scienceTheme) = try await Self.seedMultiThemeWorld(store: store, now: Self.baseNow)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        await guideVM.loadGuide(ensureSchedule: true)
        #expect(guideVM.activeThemeId == techTheme.themeId)

        let router = KeyboardShortcutRouter()

        // 1. Numeric channel tune: "0" then "5" -> CH 05 (theme-science).
        for ch in ["0", "5"] {
            let action = router.route(KeyEventInput(characters: ch))
            if case .appendChannelDigit(let digit) = action {
                await guideVM.appendNumericDigit(digit)
            } else {
                Issue.record("Expected .appendChannelDigit for '\(ch)', got \(String(describing: action))")
            }
        }
        #expect(guideVM.activeThemeId == scienceTheme.themeId)

        // 2. Shift+A cycles audio normalization mode and persists to SQLite.
        #expect(guideVM.activeAudioMode == .standardBroadcast)
        let audioAction = router.route(KeyEventInput(characters: "A", modifiers: [.shift]))
        #expect(audioAction == .cycleAudioNormalization)
        await guideVM.cycleAudioNormalizationMode()
        #expect(guideVM.activeAudioMode == .lateNightBoost)
        #expect(try await store.fetchCurationSettings().audioNormalizationMode == .lateNightBoost)

        // 3. "w" triggers skipCurrentVideo.
        let beforeSkipId = try #require(guideVM.activeSlot?.video.videoId)
        let skipAction = router.route(KeyEventInput(characters: "w"))
        #expect(skipAction == .skipCurrentVideo)
        await guideVM.skipCurrentVideo()
        #expect(guideVM.activeSlot?.video.videoId != beforeSkipId)
    }
}
