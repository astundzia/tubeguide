import Foundation
import Testing
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideTVLogic
import TubeGuideTestSupport

// MARK: - Test Doubles

private struct EmptySegmentProvider: SegmentProviding {
    func fetchSegments(videoId: String, categories: [SponsorCategory]) async throws -> [SponsorSegment] {
        []
    }

    func mergeOverlappingIntervals(
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> [TimeIntervalRange] {
        []
    }

    func effectiveDuration(
        rawDurationSec: Int,
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> Int {
        rawDurationSec
    }
}

private actor InvocationCounter {
    private(set) var count: Int = 0

    func increment() {
        count += 1
    }
}

// MARK: - Suite 1: TVRemoteCommandRouter

@Suite("TVRemoteCommandRouter (Sections 8.6 & 9)")
struct TVRemoteCommandRouterTests {
    @Test("Full Screen Clickpad Ring Up/Down surfs channels when overlay drawers are closed")
    func fullScreenChannelSurfing() {
        let router = TVRemoteCommandRouter()
        let fullScreen = TVPlayerSurfaceContext(isFullScreen: true)

        #expect(router.route(.moveUp, context: fullScreen) == .surfChannel(delta: -1))
        #expect(router.route(.moveDown, context: fullScreen) == .surfChannel(delta: 1))

        // When Mini-Guide or Quick Action Bar is open, Up/Down yields to tvOS Focus Engine
        let miniGuideOpen = TVPlayerSurfaceContext(isFullScreen: true, isMiniGuideVisible: true)
        #expect(router.route(.moveUp, context: miniGuideOpen) == .none)
        #expect(router.route(.moveDown, context: miniGuideOpen) == .none)

        let quickBarOpen = TVPlayerSurfaceContext(isFullScreen: true, isQuickActionBarVisible: true)
        #expect(router.route(.moveUp, context: quickBarOpen) == .none)
        #expect(router.route(.moveDown, context: quickBarOpen) == .none)

        // Outside Full Screen (EPG Guide), Up/Down yields to grid focus navigation
        let guideContext = TVPlayerSurfaceContext(isFullScreen: false)
        #expect(router.route(.moveUp, context: guideContext) == .none)
        #expect(router.route(.moveDown, context: guideContext) == .none)
    }

    @Test("Full Screen Swipe Up opens Mini-Guide and closes Quick Action Bar; Swipe Down opens Quick Action Bar and closes Mini-Guide")
    func fullScreenSwipeDrawersMutuallyExclusive() {
        let initialQuickBar = TVPlayerSurfaceContext(
            isFullScreen: true,
            isMiniGuideVisible: false,
            isQuickActionBarVisible: true
        )
        let swipeUpAction = TVRemoteCommandRouter.route(.swipeUp, context: initialQuickBar)
        #expect(swipeUpAction == .toggleMiniGuide(true))
        let afterSwipeUp = TVRemoteCommandRouter.nextContext(after: swipeUpAction, from: initialQuickBar)
        #expect(afterSwipeUp.isMiniGuideVisible == true)
        #expect(afterSwipeUp.isQuickActionBarVisible == false)

        let swipeDownAction = TVRemoteCommandRouter.route(.swipeDown, context: afterSwipeUp)
        #expect(swipeDownAction == .toggleQuickActionBar(true))
        let afterSwipeDown = TVRemoteCommandRouter.nextContext(after: swipeDownAction, from: afterSwipeUp)
        #expect(afterSwipeDown.isQuickActionBarVisible == true)
        #expect(afterSwipeDown.isMiniGuideVisible == false)

        // Outside Full Screen, swipes do not open full-screen overlays
        let guideContext = TVPlayerSurfaceContext(isFullScreen: false)
        #expect(TVRemoteCommandRouter.route(.swipeUp, context: guideContext) == .none)
        #expect(TVRemoteCommandRouter.route(.swipeDown, context: guideContext) == .none)
    }

    @Test("Play/Pause toggles playback and Long-Press Play/Pause marks watched and skips")
    func playPauseAndLongPressSkip() {
        let fullScreen = TVPlayerSurfaceContext(isFullScreen: true)
        let guide = TVPlayerSurfaceContext(isFullScreen: false)

        #expect(TVRemoteCommandRouter.route(.playPause, context: fullScreen) == .togglePlayPause)
        #expect(TVRemoteCommandRouter.route(.playPause, context: guide) == .togglePlayPause)
        #expect(TVRemoteCommandRouter.route(.longPressPlayPause, context: fullScreen) == .markWatchedAndSkip)
        #expect(TVRemoteCommandRouter.route(.longPressPlayPause, context: guide) == .markWatchedAndSkip)
    }

    @Test("Select confirms prompted SponsorBlock skip when pending, or opens Full Screen from Guide")
    func selectHandlesSponsorPromptAndFullScreen() {
        let fullScreenPrompt = TVPlayerSurfaceContext(
            isFullScreen: true,
            hasPendingSponsorPrompt: true
        )
        let action = TVRemoteCommandRouter.route(.select, context: fullScreenPrompt)
        #expect(action == .confirmSponsorSkip)
        let next = TVRemoteCommandRouter.nextContext(after: action, from: fullScreenPrompt)
        #expect(next.hasPendingSponsorPrompt == false)

        // Full Screen without prompt passes Select through to focused controls
        #expect(TVRemoteCommandRouter.route(.select, context: TVPlayerSurfaceContext(isFullScreen: true)) == .none)

        // Guide Select opens Full Screen unless a SponsorBlock prompt is active
        let guideIdle = TVPlayerSurfaceContext(isFullScreen: false)
        #expect(TVRemoteCommandRouter.route(.select, context: guideIdle) == .openFullScreen)
        let guidePrompt = TVPlayerSurfaceContext(isFullScreen: false, hasPendingSponsorPrompt: true)
        #expect(TVRemoteCommandRouter.route(.select, context: guidePrompt) == .confirmSponsorSkip)
    }

    @Test("Menu/Back follows strict priority: Quick Action Bar -> Mini-Guide -> Sponsor Undo -> Exit Full Screen")
    func menuBackPriorityStack() {
        var ctx = TVPlayerSurfaceContext(
            isFullScreen: true,
            isMiniGuideVisible: true,
            isQuickActionBarVisible: true,
            hasActiveSponsorUndoToast: true
        )

        // Priority 1: Dismiss Quick Action Bar
        let step1 = TVRemoteCommandRouter.route(.menuBack, context: ctx)
        #expect(step1 == .toggleQuickActionBar(false))
        ctx = TVRemoteCommandRouter.nextContext(after: step1, from: ctx)
        #expect(ctx.isQuickActionBarVisible == false)
        #expect(ctx.isMiniGuideVisible == true)
        #expect(ctx.hasActiveSponsorUndoToast == true)
        #expect(ctx.isFullScreen == true)

        // Priority 2: Dismiss Mini-Guide
        let step2 = TVRemoteCommandRouter.route(.menuBack, context: ctx)
        #expect(step2 == .toggleMiniGuide(false))
        ctx = TVRemoteCommandRouter.nextContext(after: step2, from: ctx)
        #expect(ctx.isMiniGuideVisible == false)
        #expect(ctx.hasActiveSponsorUndoToast == true)
        #expect(ctx.isFullScreen == true)

        // Priority 3: Undo SponsorBlock skip if toast is active
        let step3 = TVRemoteCommandRouter.route(.menuBack, context: ctx)
        #expect(step3 == .undoSponsorSkip)
        ctx = TVRemoteCommandRouter.nextContext(after: step3, from: ctx)
        #expect(ctx.hasActiveSponsorUndoToast == false)
        #expect(ctx.isFullScreen == true)

        // Priority 4: Exit Full Screen
        let step4 = TVRemoteCommandRouter.route(.menuBack, context: ctx)
        #expect(step4 == .exitFullScreen)
        ctx = TVRemoteCommandRouter.nextContext(after: step4, from: ctx)
        #expect(ctx.isFullScreen == false)

        // Priority 5: In Guide with no overlays, Menu/Back yields to system (.none)
        let step5 = TVRemoteCommandRouter.route(.menuBack, context: ctx)
        #expect(step5 == .none)
    }
}

// MARK: - Suite 2: Deep Links

@Suite("TubeGuideDeepLink Parsing & Formatting")
struct TubeGuideDeepLinkTests {
    @Test("Parses valid channel and theme deep links and round-trips URL formatting")
    func validDeepLinks() throws {
        let chURL = try #require(URL(string: "tubeguide://tune/ch/04"))
        let parsedCh = TubeGuideDeepLink.parse(chURL)
        #expect(parsedCh == .tuneChannelNumber(4))
        #expect(parsedCh?.url?.absoluteString == "tubeguide://tune/ch/04")

        let chTwoDigit = try #require(URL(string: "TUBEGUIDE://TUNE/CH/16"))
        #expect(TubeGuideDeepLink.parse(chTwoDigit) == .tuneChannelNumber(16))

        let themeURL = try #require(URL(string: "tubeguide://tune/theme/starter-tech"))
        let parsedTheme = TubeGuideDeepLink.parse(themeURL)
        #expect(parsedTheme == .tuneThemeId("starter-tech"))
        #expect(parsedTheme?.url?.absoluteString == "tubeguide://tune/theme/starter-tech")
    }

    @Test("Rejects invalid schemes, hosts, channel numbers, and malformed paths")
    func invalidDeepLinks() throws {
        let invalidStrings = [
            "https://tune/ch/04",
            "tubeguide://settings/ch/04",
            "tubeguide://tune/ch/notanumber",
            "tubeguide://tune/ch/-5",
            "tubeguide://tune/ch",
            "tubeguide://tune/unknown/04",
            "tubeguide://tune/ch/04/extra",
            "tubeguide://tune"
        ]

        for raw in invalidStrings {
            let url = try #require(URL(string: raw))
            #expect(TubeGuideDeepLink.parse(url) == nil, "Expected nil for \(raw)")
        }
    }
}

// MARK: - Suite 3: TopShelfCacheBridge

@Suite("TopShelfCacheBridge")
struct TopShelfCacheBridgeTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-topshelf-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Orders active ON NOW cards by channelNumber, caps at 12, generates tubeguide://tune/ch/XX, and round-trips atomically")
    func snapshotBuildCapOrderAndRoundTrip() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bridge = TopShelfCacheBridge(directoryURL: tempDir)
        let now = 1_765_900_500

        // Create 15 active themes in reverse order plus 1 inactive theme
        var themes: [Theme] = []
        var slotsByTheme: [String: [EnrichedEPGSlot]] = [:]

        for idx in (1...15).reversed() {
            let theme = TestFixtures.theme(
                id: "theme-\(idx)",
                channelNumber: idx * 2,
                name: "Channel \(idx * 2)"
            )
            themes.append(theme)

            let creator = TestFixtures.channel(id: "UC_\(idx)", title: "Creator \(idx)")
            let pastVideo = TestFixtures.video(id: "past_\(idx)", channelId: creator.channelId, title: "Ended Show \(idx)")
            let liveVideo = TestFixtures.video(id: "live_\(idx)", channelId: creator.channelId, title: "Live Show \(idx)")
            let nextVideo = TestFixtures.video(id: "next_\(idx)", channelId: creator.channelId, title: "Next Show \(idx)")

            slotsByTheme[theme.themeId] = [
                EnrichedEPGSlot(
                    slot: EPGSlot(themeId: theme.themeId, videoId: pastVideo.videoId, startTime: now - 1800, endTime: now - 600, curationScore: 0.5),
                    video: pastVideo,
                    channel: creator
                ),
                EnrichedEPGSlot(
                    slot: EPGSlot(themeId: theme.themeId, videoId: liveVideo.videoId, startTime: now - 300, endTime: now + 900, curationScore: 0.9),
                    video: liveVideo,
                    channel: creator
                ),
                EnrichedEPGSlot(
                    slot: EPGSlot(themeId: theme.themeId, videoId: nextVideo.videoId, startTime: now + 900, endTime: now + 1800, curationScore: 0.8),
                    video: nextVideo,
                    channel: creator
                )
            ]
        }

        // Add an inactive theme with channelNumber 1 that must be excluded
        var inactiveTheme = TestFixtures.theme(id: "theme-inactive", channelNumber: 1, name: "Hidden")
        inactiveTheme.isActive = false
        themes.append(inactiveTheme)
        let hiddenCreator = TestFixtures.channel(id: "UC_HIDDEN", title: "Hidden Creator")
        let hiddenVideo = TestFixtures.video(id: "hidden_vid", channelId: hiddenCreator.channelId, title: "Hidden Video")
        slotsByTheme[inactiveTheme.themeId] = [
            EnrichedEPGSlot(
                slot: EPGSlot(themeId: inactiveTheme.themeId, videoId: hiddenVideo.videoId, startTime: now - 100, endTime: now + 500, curationScore: 1.0),
                video: hiddenVideo,
                channel: hiddenCreator
            )
        ]

        let built = bridge.buildSnapshot(themes: themes, slotsByTheme: slotsByTheme, now: now)
        #expect(built.generatedAt == now)
        #expect(built.cards.count == TopShelfCacheBridge.maxCards)
        #expect(built.cards.count == 12)

        // Verify strict ascending channelNumber ordering (CH 02, CH 04, ..., CH 24) and live slot selection
        for (offset, card) in built.cards.enumerated() {
            let expectedNumber = (offset + 1) * 2
            #expect(card.channelNumber == expectedNumber)
            #expect(card.videoId == "live_\(offset + 1)")
            #expect(card.videoTitle == "Live Show \(offset + 1)")
            let expectedDeepLink = String(format: "tubeguide://tune/ch/%02d", expectedNumber)
            #expect(card.deepLinkURL?.absoluteString == expectedDeepLink)
            if let url = card.deepLinkURL {
                #expect(TubeGuideDeepLink.parse(url) == .tuneChannelNumber(expectedNumber))
            }
        }

        // Atomic write & reload round-trip
        try bridge.saveSnapshot(built)
        let reloaded = bridge.loadSnapshot()
        #expect(reloaded == built)

        // Clear removes snapshot file cleanly
        try bridge.clearSnapshot()
        #expect(bridge.loadSnapshot() == nil)
    }

    @Test("Returns nil gracefully when snapshot file is absent or corrupt")
    func missingOrCorruptSnapshotReturnsNil() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bridge = TopShelfCacheBridge(directoryURL: tempDir)
        #expect(bridge.loadSnapshot() == nil)

        let fileURL = try #require(bridge.snapshotFileURL)
        try Data("not-valid-json{{{".utf8).write(to: fileURL)
        #expect(bridge.loadSnapshot() == nil)
    }
}

// MARK: - Suite 4: TVCacheRecoveryCoordinator (Section 8.5 Cache Resilience)

@Suite("TVCacheRecoveryCoordinator (Section 8.5 Cache Resilience)")
struct TVCacheRecoveryCoordinatorTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-recovery-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("End-to-end eviction recovery restores CloudKit state, syncs subs/FEhistory, rebuilds EPG, updates TopShelf, and skips recovery on warm launch")
    func endToEndCacheEvictionRecoveryAndWarmLaunchSkip() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = 1_765_900_000
        let clock = FixedClock(nowUnix: now)
        let sharedTransport = InMemoryCloudSyncTransport(accountAvailable: true)

        // 1. Seed durable state from Device A (e.g., macOS) and push to shared CloudKit zone.
        let macStore = try SQLiteDatabaseStore(inMemory: true)
        let macSync = CloudSyncService(store: macStore, transport: sharedTransport, clock: clock)

        let techChannel = TestFixtures.channel(id: "UC_TECH", title: "Silicon Labs", isSubscribed: true)
        let spaceChannel = TestFixtures.channel(id: "UC_SPACE", title: "Orbital Weekly", isSubscribed: true)
        let blockedChannel = TestFixtures.channel(id: "UC_SPAM", title: "Spam Clicks", isSubscribed: false, isBlocked: true)
        try await macStore.upsertChannels([techChannel, spaceChannel, blockedChannel])

        let techTheme = TestFixtures.theme(id: "theme-tech", channelNumber: 4, name: "Tech & Hardware")
        let spaceTheme = TestFixtures.theme(id: "theme-space", channelNumber: 6, name: "Science & Space")
        try await macStore.upsertTheme(techTheme)
        try await macStore.upsertTheme(spaceTheme)
        try await macStore.assignChannel(techChannel.channelId, toTheme: techTheme.themeId)
        try await macStore.assignChannel(spaceChannel.channelId, toTheme: spaceTheme.themeId)

        let macSettings = CurationSettings(
            doNotReplayWatched: true,
            watchedThresholdPct: 20,
            audioNormalizationMode: .lateNightBoost,
            cloudKitSyncEnabled: true
        )
        try await macStore.saveCurationSettings(macSettings, updatedAt: now)
        try await macStore.upsertWatchHistory(
            WatchHistoryEntry(
                videoId: "vid_already_watched_cloud",
                watchedAt: now - 3600,
                progressSec: 600,
                percentWatched: 85,
                source: .local
            )
        )

        let pushStatus = try await macSync.pushLocalChanges()
        #expect(pushStatus.lastError == nil)

        // 2. Simulate Apple TV launching after tvOS purged Library/Caches (fresh empty SQLite DB).
        let tvStore = try SQLiteDatabaseStore(inMemory: true)
        let tvCloudSync = CloudSyncService(store: tvStore, transport: sharedTransport, clock: clock)
        let tvScheduler = EPGScheduler(
            store: tvStore,
            segmentProvider: EmptySegmentProvider(),
            prefetchSponsorBlockOnSchedule: false
        )
        let topShelfBridge = TopShelfCacheBridge(directoryURL: tempDir)

        let subSyncCounter = InvocationCounter()
        let historySyncCounter = InvocationCounter()

        let coordinator = TVCacheRecoveryCoordinator(
            store: tvStore,
            cloudSync: tvCloudSync,
            scheduler: tvScheduler,
            topShelfBridge: topShelfBridge,
            clock: clock,
            syncSubscriptions: {
                await subSyncCounter.increment()
                try await tvStore.upsertChannels([techChannel, spaceChannel])
                let videos: [Video] = [
                    // Already watched in CloudKit — must NOT be scheduled!
                    TestFixtures.video(id: "vid_already_watched_cloud", channelId: techChannel.channelId, title: "Cloud Watched Video", publishedAt: now - 7200, rawDurationSec: 900, fetchedAt: now),
                    // Already watched in FEhistory — must NOT be scheduled!
                    TestFixtures.video(id: "vid_watched_fehistory", channelId: techChannel.channelId, title: "FEHistory Watched Video", publishedAt: now - 7000, rawDurationSec: 900, fetchedAt: now),
                    // Blocked creator — must NOT be scheduled!
                    TestFixtures.video(id: "vid_from_blocked", channelId: blockedChannel.channelId, title: "Blocked Spam Video", publishedAt: now - 6000, rawDurationSec: 900, fetchedAt: now),
                    // Eligible unwatched videos for Tech & Space
                    TestFixtures.video(id: "vid_tech_fresh_1", channelId: techChannel.channelId, title: "M4 Silicon Architecture", publishedAt: now - 3600, rawDurationSec: 1200, fetchedAt: now),
                    TestFixtures.video(id: "vid_tech_fresh_2", channelId: techChannel.channelId, title: "RISC-V Deep Dive", publishedAt: now - 4000, rawDurationSec: 1500, fetchedAt: now),
                    TestFixtures.video(id: "vid_space_fresh_1", channelId: spaceChannel.channelId, title: "Europa Clipper Mission", publishedAt: now - 3000, rawDurationSec: 1800, fetchedAt: now),
                    TestFixtures.video(id: "vid_space_fresh_2", channelId: spaceChannel.channelId, title: "James Webb Infrared Tour", publishedAt: now - 3500, rawDurationSec: 1400, fetchedAt: now)
                ]
                try await tvStore.upsertVideos(videos)
                return videos.count
            },
            syncHistory: {
                await historySyncCounter.increment()
                let historyEntries = [
                    WatchHistoryEntry(
                        videoId: "vid_watched_fehistory",
                        watchedAt: now - 1800,
                        progressSec: 450,
                        percentWatched: 50,
                        source: .ytHistorySync
                    ),
                    WatchHistoryEntry(
                        videoId: "vid_other_watched_on_phone",
                        watchedAt: now - 900,
                        progressSec: 300,
                        percentWatched: 90,
                        source: .ytHistorySync
                    )
                ]
                try await tvStore.upsertWatchHistoryBatch(historyEntries)
                return historyEntries.count
            }
        )

        // 3. First launch: full eviction recovery must trigger.
        let report1 = try await coordinator.recoverIfNeeded(now: now)
        #expect(report1.wasCacheEvicted == true)
        #expect(report1.usedStarterThemeFallback == false)
        #expect(report1.restoredThemesCount == 2)
        #expect(report1.syncedHistoryCount == 2)
        #expect(report1.scheduledSlotsCount > 0)
        #expect(report1.topShelfCardsWritten == 2)
        #expect(await subSyncCounter.count == 1)
        #expect(await historySyncCounter.count == 1)
        #expect(await sharedTransport.pullCallCount() == 1)

        // Verify durable settings, blocklist, and watch history were restored.
        let restoredSettings = try await tvStore.fetchCurationSettings()
        #expect(restoredSettings.audioNormalizationMode == .lateNightBoost)
        #expect(restoredSettings.watchedThresholdPct == 20)
        let restoredBlocked = try await tvStore.fetchBlockedChannels()
        #expect(restoredBlocked.map(\.channelId) == [blockedChannel.channelId])

        // Verify scheduled slots excluded watched and blocked videos.
        let scheduledIds = try await tvStore.fetchScheduledVideoIds(from: now - 7200, to: now + 86400)
        #expect(!scheduledIds.contains("vid_already_watched_cloud"))
        #expect(!scheduledIds.contains("vid_watched_fehistory"))
        #expect(!scheduledIds.contains("vid_from_blocked"))
        #expect(scheduledIds.contains("vid_tech_fresh_1") || scheduledIds.contains("vid_tech_fresh_2"))
        #expect(scheduledIds.contains("vid_space_fresh_1") || scheduledIds.contains("vid_space_fresh_2"))

        // Verify Top Shelf snapshot was atomically written with valid channel order & deep links.
        let topShelf = try #require(topShelfBridge.loadSnapshot())
        #expect(topShelf.cards.count == 2)
        #expect(topShelf.cards[0].channelNumber == 4)
        #expect(topShelf.cards[0].deepLinkURL?.absoluteString == "tubeguide://tune/ch/04")
        #expect(topShelf.cards[1].channelNumber == 6)
        #expect(topShelf.cards[1].deepLinkURL?.absoluteString == "tubeguide://tune/ch/06")

        // 4. Second launch with populated cache must skip eviction recovery completely.
        clock.advance(by: 120)
        let report2 = try await coordinator.recoverIfNeeded(now: clock.nowUnix)
        #expect(report2.wasCacheEvicted == false)
        #expect(report2.restoredThemesCount == 2)
        #expect(report2.syncedHistoryCount == 0)
        #expect(report2.scheduledSlotsCount > 0)
        #expect(await subSyncCounter.count == 1)
        #expect(await historySyncCounter.count == 1)
        #expect(await sharedTransport.pullCallCount() == 1)
    }

    @Test("Falls back to built-in starter themes when both local cache and CloudKit are empty")
    func starterThemeFallbackWhenCloudIsEmpty() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = 1_765_900_000
        let clock = FixedClock(nowUnix: now)
        let emptyTransport = InMemoryCloudSyncTransport(accountAvailable: true)
        let tvStore = try SQLiteDatabaseStore(inMemory: true)
        let tvCloudSync = CloudSyncService(store: tvStore, transport: emptyTransport, clock: clock)
        let tvScheduler = EPGScheduler(
            store: tvStore,
            segmentProvider: EmptySegmentProvider(),
            prefetchSponsorBlockOnSchedule: false
        )

        let coordinator = TVCacheRecoveryCoordinator(
            store: tvStore,
            cloudSync: tvCloudSync,
            scheduler: tvScheduler,
            topShelfBridge: TopShelfCacheBridge(directoryURL: tempDir),
            clock: clock
        )

        let report = try await coordinator.recoverIfNeeded(now: now)
        #expect(report.wasCacheEvicted == true)
        #expect(report.usedStarterThemeFallback == true)
        #expect(report.restoredThemesCount >= 4)
        let themes = try await tvStore.fetchAllThemes()
        #expect(themes.count == report.restoredThemesCount)
    }

    @Test("TVCacheRecoveryMergeHelper preserves blocked channels, RSS metadata, enriched videos, allowReplay, and PausedWatchHistoryRegistry")
    func nonDestructiveMergePreservesRestoredState() {
        let existingBlocked = Channel(
            channelId: "UC_BLOCKED",
            title: "Blocked Creator",
            handle: "@blocked",
            thumbnailURL: "https://yt3.ggpht.com/old.jpg",
            isSubscribed: true,
            isBlocked: true,
            medianViews: 42_000,
            rssETag: "etag-1",
            rssLastModified: "Mon, 01 Jan 2026 00:00:00 GMT",
            lastPolledAt: 1_765_800_000
        )
        let incomingSub = Channel(
            channelId: "UC_BLOCKED",
            title: "Blocked Creator Updated",
            isSubscribed: true,
            isBlocked: false,
            medianViews: 0
        )
        let mergedChannels = TVCacheRecoveryMergeHelper.mergeSubscribedChannels(
            incoming: [incomingSub],
            existingById: [existingBlocked.channelId: existingBlocked]
        )
        #expect(mergedChannels.count == 1)
        #expect(mergedChannels[0].isBlocked == true)
        #expect(mergedChannels[0].medianViews == 42_000)
        #expect(mergedChannels[0].rssETag == "etag-1")
        #expect(mergedChannels[0].rssLastModified == "Mon, 01 Jan 2026 00:00:00 GMT")
        #expect(mergedChannels[0].lastPolledAt == 1_765_800_000)
        #expect(mergedChannels[0].title == "Blocked Creator Updated")

        let existingEnriched = Video(
            videoId: "vid_enriched",
            channelId: "UC_OK",
            title: "Old Title",
            publishedAt: 1_765_700_000,
            rawDurationSec: 1842,
            effectiveDurationSec: 1700,
            viewCount: 95_000,
            categoryId: "28",
            isShort: false,
            isDismissed: true,
            fetchedAt: 1_765_700_100
        )
        let rssStub = Video(
            videoId: "vid_enriched",
            channelId: "UC_OK",
            title: "New Title",
            publishedAt: 1_765_700_000,
            rawDurationSec: 900,
            effectiveDurationSec: 900,
            fetchedAt: 1_765_900_000
        )
        let shortStub = Video(
            videoId: "vid_short_new",
            channelId: "UC_OK",
            title: "Quick Tip #Shorts",
            publishedAt: 1_765_850_000,
            rawDurationSec: 900,
            effectiveDurationSec: 900,
            fetchedAt: 1_765_900_000
        )
        let mergedVideos = TVCacheRecoveryMergeHelper.mergeRSSStubVideos(
            incomingStubs: [rssStub, shortStub],
            existingById: [existingEnriched.videoId: existingEnriched]
        )
        #expect(mergedVideos[0].rawDurationSec == 1842)
        #expect(mergedVideos[0].effectiveDurationSec == 1700)
        #expect(mergedVideos[0].categoryId == "28")
        #expect(mergedVideos[0].isDismissed == true)
        #expect(mergedVideos[0].title == "New Title")
        #expect(mergedVideos[1].isShort == true)

        let existingHistory = WatchHistoryEntry(
            videoId: "vid_replay",
            watchedAt: 1_765_800_000,
            progressSec: 600,
            percentWatched: 85,
            allowReplay: true,
            source: .manual
        )
        let incomingHistory = [
            WatchHistoryEntry(videoId: "vid_replay", watchedAt: 1_765_900_000, progressSec: 100, percentWatched: 15, allowReplay: false, source: .ytHistorySync),
            WatchHistoryEntry(videoId: "vid_paused_ignored", watchedAt: 1_765_900_000, progressSec: 300, percentWatched: 100, allowReplay: false, source: .ytHistorySync)
        ]
        let mergedHistory = TVCacheRecoveryMergeHelper.mergeWatchHistoryEntries(
            incoming: incomingHistory,
            existingById: [existingHistory.videoId: existingHistory],
            pausedIgnoredVideoIds: ["vid_paused_ignored"]
        )
        #expect(mergedHistory.count == 1)
        #expect(mergedHistory[0].allowReplay == true)
        #expect(mergedHistory[0].progressSec == 600)
        #expect(mergedHistory[0].percentWatched == 85)
        #expect(mergedHistory[0].source == .manual)
    }

    @Test("TVCacheRecoveryCoordinator syncIncremental runs on warm cache and TopShelfCacheBridge filters expired cards")
    func incrementalSyncAndTopShelfExpiryFilter() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = 1_765_900_000
        let clock = FixedClock(nowUnix: now)
        let tvStore = try SQLiteDatabaseStore(inMemory: true)
        let theme = TestFixtures.theme(id: "t1", channelNumber: 2, name: "Tech")
        let channel = TestFixtures.channel(id: "UC1", title: "Tech Ch")
        let video = TestFixtures.video(id: "v1", channelId: "UC1", title: "Show 1", rawDurationSec: 1200)
        try await tvStore.upsertTheme(theme)
        try await tvStore.upsertChannel(channel)
        try await tvStore.assignChannel("UC1", toTheme: "t1")
        try await tvStore.upsertVideo(video)

        let subSyncCounter = InvocationCounter()
        let historySyncCounter = InvocationCounter()
        let coordinator = TVCacheRecoveryCoordinator(
            store: tvStore,
            scheduler: EPGScheduler(store: tvStore, segmentProvider: EmptySegmentProvider(), prefetchSponsorBlockOnSchedule: false),
            topShelfBridge: TopShelfCacheBridge(directoryURL: tempDir),
            clock: clock,
            syncSubscriptions: {
                await subSyncCounter.increment()
                return 1
            },
            syncHistory: {
                await historySyncCounter.increment()
                return 2
            }
        )

        let report = try await coordinator.syncIncremental(now: now)
        #expect(report.wasCacheEvicted == false)
        #expect(report.syncedHistoryCount == 2)
        #expect(await subSyncCounter.count == 1)
        #expect(await historySyncCounter.count == 1)

        // Verify TopShelfCacheBridge.activeCards filters ended cards & stale >24h snapshots
        let expiredCard = TopShelfChannelCard(
            themeId: "t1", channelNumber: 2, themeName: "Tech", themeColorHex: "#FFFFFF",
            videoId: "v_old", videoTitle: "Ended", creatorTitle: "Ch", thumbnailURL: nil,
            startTime: now - 3600, endTime: now - 10
        )
        let liveCard = TopShelfChannelCard(
            themeId: "t2", channelNumber: 4, themeName: "Sci", themeColorHex: "#FFFFFF",
            videoId: "v_live", videoTitle: "Airing", creatorTitle: "Ch", thumbnailURL: nil,
            startTime: now - 300, endTime: now + 600
        )
        let snapshot = TopShelfSnapshot(generatedAt: now, cards: [expiredCard, liveCard])
        #expect(TopShelfCacheBridge.activeCards(in: snapshot, at: now).map(\.videoId) == ["v_live"])
        #expect(TopShelfCacheBridge.activeCards(in: snapshot, at: now + 90_000).isEmpty)
    }
}
