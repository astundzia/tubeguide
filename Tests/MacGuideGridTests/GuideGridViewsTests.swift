import Foundation
import SwiftUI
import Testing
import TubeGuideDomain
import TubeGuideMacGuideGrid
import TubeGuideSharedUI
import TubeGuideTestSupport

// MARK: - Lightweight In-Memory Test Doubles

private actor StubDatabaseStore: DatabaseStore {
    var settings = CurationSettings()
    var channels: [Channel] = []
    var themes: [Theme] = []
    var videos: [Video] = []
    var slots: [EPGSlot] = []
    var segmentsByVideo: [String: [SponsorSegment]] = [:]
    var watchHistory: [String: WatchHistoryEntry] = [:]
    var stats: [SponsorBlockStat] = []

    func upsertChannel(_ channel: Channel) async throws {
        channels.removeAll { $0.channelId == channel.channelId }
        channels.append(channel)
    }

    func upsertChannels(_ channels: [Channel]) async throws {
        for ch in channels { try await upsertChannel(ch) }
    }

    func fetchChannel(id: String) async throws -> Channel? {
        channels.first { $0.channelId == id }
    }

    func fetchAllChannels() async throws -> [Channel] { channels }
    func fetchSubscribedChannels() async throws -> [Channel] { channels.filter(\.isSubscribed) }
    func fetchBlockedChannels() async throws -> [Channel] { channels.filter(\.isBlocked) }

    func setChannelBlocked(channelId: String, isBlocked: Bool) async throws {
        if let idx = channels.firstIndex(where: { $0.channelId == channelId }) {
            channels[idx].isBlocked = isBlocked
        }
    }

    func updateChannelRSSMetadata(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int) async throws {}
    func updateChannelMedianViews(channelId: String, medianViews: Int) async throws {}

    func upsertTheme(_ theme: Theme) async throws {
        themes.removeAll { $0.themeId == theme.themeId }
        themes.append(theme)
    }

    func deleteTheme(themeId: String) async throws {
        themes.removeAll { $0.themeId == themeId }
    }

    func fetchTheme(id: String) async throws -> Theme? {
        themes.first { $0.themeId == id }
    }

    func fetchAllThemes() async throws -> [Theme] { themes }
    func fetchActiveThemes() async throws -> [Theme] { themes.filter(\.isActive) }
    func assignChannel(_ channelId: String, toTheme themeId: String) async throws {}
    func removeChannel(_ channelId: String, fromTheme themeId: String) async throws {}
    func fetchChannelIds(forTheme themeId: String) async throws -> Set<String> { [] }
    func excludeChannel(_ channelId: String, fromTheme themeId: String, excludedAt: Int) async throws {}
    func removeExcludedChannel(_ channelId: String, fromTheme themeId: String) async throws {}
    func fetchExcludedChannelIds(forTheme themeId: String) async throws -> Set<String> { [] }
    func fetchAllThemeExclusions() async throws -> [ThemeExcludedChannel] { [] }
    func addKeywordRule(_ rule: ThemeKeywordRule) async throws -> ThemeKeywordRule { rule }
    func deleteKeywordRule(ruleId: Int64) async throws {}
    func fetchKeywordRules(forTheme themeId: String) async throws -> [ThemeKeywordRule] { [] }

    func upsertVideo(_ video: Video) async throws {
        videos.removeAll { $0.videoId == video.videoId }
        videos.append(video)
    }

    func upsertVideos(_ videos: [Video]) async throws {
        for v in videos { try await upsertVideo(v) }
    }

    func fetchVideo(id: String) async throws -> Video? {
        videos.first { $0.videoId == id }
    }

    func fetchVideos(ids: [String]) async throws -> [Video] {
        let idSet = Set(ids)
        return videos.filter { idSet.contains($0.videoId) }
    }

    func fetchAllVideos() async throws -> [Video] { videos }
    func fetchCandidateVideos() async throws -> [Video] { videos }
    func updateEffectiveDuration(videoId: String, effectiveDurationSec: Int) async throws {}
    func setVideoDismissed(videoId: String, isDismissed: Bool) async throws {}
    func setVideoUnavailable(videoId: String, isUnavailable: Bool) async throws {}

    func replaceSegments(forVideo videoId: String, segments: [SponsorSegment]) async throws {
        segmentsByVideo[videoId] = segments
    }

    func fetchSegments(forVideo videoId: String) async throws -> [SponsorSegment] {
        segmentsByVideo[videoId] ?? []
    }

    func fetchSegments(forVideos videoIds: [String]) async throws -> [String: [SponsorSegment]] {
        var result: [String: [SponsorSegment]] = [:]
        for id in videoIds {
            if let segs = segmentsByVideo[id] {
                result[id] = segs
            }
        }
        return result
    }

    func recordSponsorStat(_ stat: SponsorBlockStat) async throws {
        stats.append(stat)
    }

    func fetchSponsorStats() async throws -> [SponsorBlockStat] { stats }

    func totalTimeSavedSeconds() async throws -> Double {
        stats.reduce(0) { $0 + $1.savedSec }
    }

    func upsertWatchHistory(_ entry: WatchHistoryEntry) async throws {
        watchHistory[entry.videoId] = entry
    }

    func upsertWatchHistoryBatch(_ entries: [WatchHistoryEntry]) async throws {
        for e in entries { watchHistory[e.videoId] = e }
    }

    func fetchWatchHistory(videoId: String) async throws -> WatchHistoryEntry? {
        watchHistory[videoId]
    }

    func fetchAllWatchHistory() async throws -> [WatchHistoryEntry] {
        Array(watchHistory.values)
    }

    func deleteWatchHistory(videoId: String) async throws {
        watchHistory.removeValue(forKey: videoId)
    }

    func setAllowReplay(videoId: String, allowReplay: Bool) async throws {
        watchHistory[videoId]?.allowReplay = allowReplay
    }

    func replaceSlots(forTheme themeId: String, fromStartTime: Int, with slots: [EPGSlot]) async throws {
        self.slots.removeAll { $0.themeId == themeId && $0.startTime >= fromStartTime }
        self.slots.append(contentsOf: slots)
    }

    func replaceAllSlots(forTheme themeId: String, with slots: [EPGSlot]) async throws {
        self.slots.removeAll { $0.themeId == themeId }
        self.slots.append(contentsOf: slots)
    }

    func fetchSlots(forTheme themeId: String, from startTime: Int, to endTime: Int) async throws -> [EPGSlot] {
        slots.filter { $0.themeId == themeId && $0.endTime > startTime && $0.startTime < endTime }
    }

    func fetchAllSlots(from startTime: Int, to endTime: Int) async throws -> [EPGSlot] {
        slots.filter { $0.endTime > startTime && $0.startTime < endTime }
    }

    func fetchScheduledVideoIds(from startTime: Int, to endTime: Int) async throws -> Set<String> {
        Set(slots.filter { $0.endTime > startTime && $0.startTime < endTime }.map(\.videoId))
    }

    func deleteSlotsBefore(timestamp: Int) async throws {
        slots.removeAll { $0.endTime <= timestamp }
    }

    func saveSetting(key: String, valueJSON: String, updatedAt: Int) async throws {}
    func fetchSetting(key: String) async throws -> (valueJSON: String, updatedAt: Int)? { nil }
    func fetchCurationSettings() async throws -> CurationSettings { settings }
    func saveCurationSettings(_ settings: CurationSettings, updatedAt: Int) async throws {
        self.settings = settings
    }

    func fetchQuotaStatus(dateKey: String) async throws -> DailyQuotaStatus {
        DailyQuotaStatus(dateKey: dateKey)
    }

    func recordQuotaUsage(dateKey: String, units: Int, isSearch: Bool) async throws -> DailyQuotaStatus {
        DailyQuotaStatus(dateKey: dateKey, totalUnitsUsed: units, searchUnitsUsed: isSearch ? units : 0)
    }

    func fetchDiscoveryCache(queryKey: String) async throws -> DiscoveryCacheEntry? { nil }
    func saveDiscoveryCache(_ entry: DiscoveryCacheEntry) async throws {}
    func backupDatabase(to destinationURL: URL) async throws {}
}

private actor StubScheduler: EPGScheduling {
    func ensureRollingSchedule(now: Int) async throws {}
    func rebuildSchedule(now: Int) async throws {}
    func rebuildSchedule(forTheme themeId: String, now: Int) async throws {}

    func skipCurrentVideo(themeId: String, videoId: String, watchedSec: Int, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .skipVideo, message: "Skipped video", themeId: themeId, videoId: videoId, createdAt: now, expiresAt: now + 6)
    }

    func dismissVideo(themeId: String, videoId: String, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .dismissVideo, message: "Dismissed video", themeId: themeId, videoId: videoId, createdAt: now, expiresAt: now + 6)
    }

    func hideCreatorFromTheme(themeId: String, channelId: String, currentVideoId: String?, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .hideCreatorFromTheme, message: "Hidden creator", themeId: themeId, channelId: channelId, videoId: currentVideoId, createdAt: now, expiresAt: now + 6)
    }

    func blockChannelGlobally(channelId: String, activeThemeId: String?, currentVideoId: String?, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .blockChannelGlobally, message: "Blocked creator", themeId: activeThemeId, channelId: channelId, videoId: currentVideoId, createdAt: now, expiresAt: now + 6)
    }

    func undoCurationAction(_ action: CurationUndoAction, now: Int) async throws {}
    func replaceUnplayableVideo(themeId: String, videoId: String, now: Int) async throws -> EPGSlot? { nil }
}

// MARK: - View Construction Sanity Checks

@Suite("GuideGrid SwiftUI Views")
@MainActor
struct GuideGridViewsTests {
    private func makePopulatedGuideViewModel(now: Int = 1_765_900_800) -> GuideViewModel {
        let store = StubDatabaseStore()
        let scheduler = StubScheduler()
        let clock = FixedClock(nowUnix: now)
        let vm = GuideViewModel(store: store, scheduler: scheduler, clock: clock)

        let tech = TestFixtures.theme(id: "theme-tech", channelNumber: 2, name: "Tech & Hardware", colorHex: "#3B82F6")
        let science = TestFixtures.theme(id: "theme-sci", channelNumber: 4, name: "Science & Space", colorHex: "#10B981")

        let creator = TestFixtures.channel(id: "UC_SILICON", title: "Silicon Lab")
        let video1 = TestFixtures.video(
            id: "vid_airing",
            channelId: creator.channelId,
            title: "Inside Modern GPU Schedulers",
            rawDurationSec: 1800,
            effectiveDurationSec: 1710
        )
        let video2 = TestFixtures.video(
            id: "vid_next",
            channelId: creator.channelId,
            title: "RISC-V Out-of-Order Execution",
            rawDurationSec: 1500,
            effectiveDurationSec: 1500
        )

        let segment = SponsorSegment(
            segmentUUID: "seg-1",
            videoId: video1.videoId,
            category: .sponsor,
            actionType: .skip,
            startSec: 120,
            endSec: 210
        )

        let slot1 = EnrichedEPGSlot(
            slot: EPGSlot(slotId: 1, themeId: tech.themeId, videoId: video1.videoId, startTime: now - 300, endTime: now + 1410, curationScore: 0.91),
            video: video1,
            channel: creator,
            segments: [segment]
        )
        let slot2 = EnrichedEPGSlot(
            slot: EPGSlot(slotId: 2, themeId: tech.themeId, videoId: video2.videoId, startTime: now + 1410, endTime: now + 2910, curationScore: 0.87),
            video: video2,
            channel: creator
        )

        vm.themes = [tech, science]
        vm.slotsByTheme = [
            tech.themeId: [slot1, slot2],
            science.themeId: []
        ]
        vm.activeThemeId = tech.themeId
        vm.activeSlot = slot1
        vm.nextSlot = slot2
        vm.totalTimeSavedSec = 765
        vm.telemetry = PlayerTelemetry(
            videoId: video1.videoId,
            currentTimeSec: 300,
            durationSec: 1800,
            isPlaying: true,
            loudnessGainDb: 4.2,
            estimatedLUFS: -16.0
        )
        vm.recentSkipEvents = [
            SponsorSkipEvent(
                videoId: video1.videoId,
                segmentUUID: segment.segmentUUID,
                category: .sponsor,
                startSec: 120,
                endSec: 210,
                savedSec: 90,
                skippedAt: now - 100
            )
        ]

        return vm
    }

    @Test("MainWindowChromeView constructs cleanly across all destinations, auth states, and search popover")
    func mainWindowChromeViewConstruction() {
        let vm = makePopulatedGuideViewModel()
        vm.searchQuery = "GPU"
        var currentDestination: AppDestination = .liveGuide
        let destinationBinding = Binding<AppDestination>(
            get: { currentDestination },
            set: { currentDestination = $0 }
        )

        var fullScreenToggled = false
        let chrome = MainWindowChromeView(
            guideViewModel: vm,
            selectedDestination: destinationBinding,
            isPremiumSignedIn: true,
            accountEmail: "viewer@example.com",
            syncStatus: CloudSyncStatus(isEnabled: true, accountAvailable: true, lastSyncedAt: 1_765_900_800),
            onToggleFullScreen: { fullScreenToggled = true },
            liveGuide: { Text("Live Guide Slot") },
            themes: { Text("Themes Slot") },
            stats: { Text("Stats Slot") },
            history: { Text("History Slot") },
            settings: { Text("Settings Slot") },
            airPlayBadge: { Image(systemName: "airplayvideo") }
        )

        #expect(chrome.isPremiumSignedIn == true)
        #expect(chrome.accountEmail == "viewer@example.com")
        #expect(vm.searchResults.count == 1)

        // Evaluate body across every AppDestination to verify generic tab routing compiles & instantiates cleanly
        for destination in AppDestination.allCases {
            currentDestination = destination
            _ = chrome.body
        }

        chrome.onToggleFullScreen?()
        #expect(fullScreenToggled == true)

        // Signed-out variant sanity check
        let signedOutChrome = MainWindowChromeView(
            guideViewModel: vm,
            selectedDestination: destinationBinding,
            isPremiumSignedIn: false,
            accountEmail: nil,
            liveGuide: { EmptyView() },
            themes: { EmptyView() },
            stats: { EmptyView() },
            history: { EmptyView() },
            settings: { EmptyView() },
            airPlayBadge: { EmptyView() }
        )
        #expect(signedOutChrome.isPremiumSignedIn == false)
        _ = signedOutChrome.body
    }

    @Test("LiveGuideSplitDeckView constructs cleanly with populated schedule, OSD pill, and empty state")
    func liveGuideSplitDeckViewConstruction() {
        let vm = makePopulatedGuideViewModel()
        vm.numericTuneBuffer = "04"

        var seekedSeconds: Double?
        var capturedAction: EPGSlotContextAction?

        let splitDeck = LiveGuideSplitDeckView(
            guideViewModel: vm,
            timeZone: TimeZone(secondsFromGMT: 0)!,
            onSeek: { seekedSeconds = $0 },
            onSlotAction: { action, _ in capturedAction = action }
        ) {
            Color.black
        }

        #expect(splitDeck.guideViewModel.activeSlot?.video.videoId == "vid_airing")
        #expect(splitDeck.guideViewModel.numericTuneBuffer == "04")
        _ = splitDeck.body

        splitDeck.onSeek(420)
        #expect(seekedSeconds == 420)

        if let active = vm.activeSlot {
            splitDeck.onSlotAction?(.hideCreatorFromTheme, active)
            #expect(capturedAction == .hideCreatorFromTheme)
        }

        // Empty state sanity check
        let emptyVM = GuideViewModel(
            store: StubDatabaseStore(),
            scheduler: StubScheduler(),
            clock: FixedClock(nowUnix: 1_765_900_800)
        )
        let emptyDeck = LiveGuideSplitDeckView(guideViewModel: emptyVM) {
            Text("Empty Player")
        }
        #expect(emptyDeck.guideViewModel.themes.isEmpty)
        _ = emptyDeck.body
    }

    @Test("ProgramHoverDelayController defaults to 1.0s dwell, cancels early exit, and ignores stale exit after switching cells")
    func programHoverDelayControllerBehavior() async {
        #expect(ProgramHoverDelayController.defaultHoverDelaySec == 1.0)

        let vm = makePopulatedGuideViewModel()
        guard let theme = vm.themes.first,
              let slots = vm.slotsByTheme[theme.themeId],
              slots.count >= 2 else {
            Issue.record("Expected populated guide slots")
            return
        }
        let slotA = slots[0]
        let slotB = slots[1]

        let controller = ProgramHoverDelayController(hoverDelaySec: 0.25)

        // 1. Brief hover followed by early exit must NEVER reveal the popover.
        controller.beginHover(slot: slotA, theme: theme, cellFrame: CGRect(x: 10, y: 10, width: 120, height: 60))
        #expect(controller.activePreview == nil)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(controller.activePreview == nil)
        controller.endHover(for: slotA)
        try? await Task.sleep(for: .milliseconds(240))
        #expect(controller.activePreview == nil)

        // 2. Switching from slotA to slotB with out-of-order endHover(slotA) must still reveal slotB after dwell.
        controller.beginHover(slot: slotA, theme: theme, cellFrame: CGRect(x: 10, y: 10, width: 120, height: 60))
        controller.beginHover(slot: slotB, theme: theme, cellFrame: CGRect(x: 140, y: 10, width: 120, height: 60))
        controller.endHover(for: slotA)
        #expect(controller.activePreview == nil)

        let deadline = ContinuousClock.now + .milliseconds(3000)
        while controller.activePreview == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.activePreview?.slot.video.videoId == slotB.video.videoId)

        // 3. cancelAll hides the popover immediately.
        controller.cancelAll()
        #expect(controller.activePreview == nil)
    }
}
