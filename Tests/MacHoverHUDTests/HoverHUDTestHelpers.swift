import Foundation
import TubeGuideDomain
import TubeGuideSharedUI
import TubeGuideTestSupport

/// Minimal in-memory `DatabaseStore` stub for offline `MacHoverHUDTests` (avoids needing SQLite target).
actor StubDatabaseStore: DatabaseStore {
    var settings = CurationSettings()
    var themes: [Theme] = []
    var channels: [Channel] = []
    var videos: [Video] = []
    var slots: [EPGSlot] = []
    var segmentsByVideo: [String: [SponsorSegment]] = [:]
    var watchHistory: [String: WatchHistoryEntry] = [:]

    func upsertChannel(_ channel: Channel) async throws {
        channels.removeAll { $0.channelId == channel.channelId }
        channels.append(channel)
    }

    func upsertChannels(_ channels: [Channel]) async throws {
        for channel in channels { try await upsertChannel(channel) }
    }

    func fetchChannel(id: String) async throws -> Channel? {
        channels.first { $0.channelId == id }
    }

    func fetchAllChannels() async throws -> [Channel] { channels }
    func fetchSubscribedChannels() async throws -> [Channel] { channels.filter(\.isSubscribed) }
    func fetchBlockedChannels() async throws -> [Channel] { channels.filter(\.isBlocked) }
    func setChannelBlocked(channelId: String, isBlocked: Bool) async throws {}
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
        for video in videos { try await upsertVideo(video) }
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
        Dictionary(uniqueKeysWithValues: videoIds.map { ($0, segmentsByVideo[$0] ?? []) })
    }

    func recordSponsorStat(_ stat: SponsorBlockStat) async throws {}
    func fetchSponsorStats() async throws -> [SponsorBlockStat] { [] }
    func totalTimeSavedSeconds() async throws -> Double { 0 }

    func upsertWatchHistory(_ entry: WatchHistoryEntry) async throws {
        watchHistory[entry.videoId] = entry
    }

    func upsertWatchHistoryBatch(_ entries: [WatchHistoryEntry]) async throws {
        for entry in entries { watchHistory[entry.videoId] = entry }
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
        if var existing = watchHistory[videoId] {
            existing.allowReplay = allowReplay
            watchHistory[videoId] = existing
        }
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

/// Minimal `EPGScheduling` stub for offline view construction tests.
struct StubScheduler: EPGScheduling {
    func ensureRollingSchedule(now: Int) async throws {}
    func rebuildSchedule(now: Int) async throws {}
    func rebuildSchedule(forTheme themeId: String, now: Int) async throws {}

    func skipCurrentVideo(themeId: String, videoId: String, watchedSec: Int, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(
            kind: .skipVideo,
            message: "Skipped video",
            themeId: themeId,
            videoId: videoId,
            createdAt: now,
            expiresAt: now + ConfigConstants.curationActionUndoWindowSec
        )
    }

    func dismissVideo(themeId: String, videoId: String, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(
            kind: .dismissVideo,
            message: "Marked video as Not Interested",
            themeId: themeId,
            videoId: videoId,
            createdAt: now,
            expiresAt: now + ConfigConstants.curationActionUndoWindowSec
        )
    }

    func hideCreatorFromTheme(themeId: String, channelId: String, currentVideoId: String?, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(
            kind: .hideCreatorFromTheme,
            message: "Hid creator from channel",
            themeId: themeId,
            channelId: channelId,
            videoId: currentVideoId,
            createdAt: now,
            expiresAt: now + ConfigConstants.curationActionUndoWindowSec
        )
    }

    func blockChannelGlobally(channelId: String, activeThemeId: String?, currentVideoId: String?, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(
            kind: .blockChannelGlobally,
            message: "Blocked creator across all channels",
            themeId: activeThemeId,
            channelId: channelId,
            videoId: currentVideoId,
            createdAt: now,
            expiresAt: now + ConfigConstants.curationActionUndoWindowSec
        )
    }

    func undoCurationAction(_ action: CurationUndoAction, now: Int) async throws {}
    func replaceUnplayableVideo(themeId: String, videoId: String, now: Int) async throws -> EPGSlot? { nil }
}

@MainActor
enum HoverHUDTestFactory {
    static func makeThemes(count: Int) -> [Theme] {
        (0..<count).map { index in
            TestFixtures.theme(
                id: "theme-\(index + 1)",
                channelNumber: (index + 1) * 2,
                name: "Channel \(index + 1)"
            )
        }
    }

    static func makeEnrichedSlot(
        themeId: String,
        videoId: String,
        title: String,
        creator: String = "Veritasium",
        startTime: Int = 1_765_900_000,
        durationSec: Int = 900,
        segments: [SponsorSegment] = []
    ) -> EnrichedEPGSlot {
        let channel = TestFixtures.channel(id: "UC_\(videoId)", title: creator)
        let video = TestFixtures.video(
            id: videoId,
            channelId: channel.channelId,
            title: title,
            rawDurationSec: durationSec
        )
        let slot = EPGSlot(
            slotId: Int64(startTime),
            themeId: themeId,
            videoId: videoId,
            startTime: startTime,
            endTime: startTime + durationSec,
            curationScore: 0.85
        )
        return EnrichedEPGSlot(slot: slot, video: video, channel: channel, segments: segments)
    }

    static func makePopulatedGuideViewModel(
        themeCount: Int = 6,
        nowUnix: Int = 1_765_900_300
    ) -> GuideViewModel {
        let clock = FixedClock(nowUnix: nowUnix)
        let vm = GuideViewModel(store: StubDatabaseStore(), scheduler: StubScheduler(), clock: clock)
        let themes = makeThemes(count: themeCount)
        vm.themes = themes

        var slotsByTheme: [String: [EnrichedEPGSlot]] = [:]
        for theme in themes {
            let current = makeEnrichedSlot(
                themeId: theme.themeId,
                videoId: "vid_\(theme.themeId)_1",
                title: "Airing on \(theme.name)",
                creator: "Creator \(theme.channelNumber)",
                startTime: nowUnix - 300,
                durationSec: 1200,
                segments: [
                    SponsorSegment(
                        segmentUUID: "seg-\(theme.themeId)",
                        videoId: "vid_\(theme.themeId)_1",
                        category: .sponsor,
                        startSec: 120,
                        endSec: 180
                    )
                ]
            )
            let next = makeEnrichedSlot(
                themeId: theme.themeId,
                videoId: "vid_\(theme.themeId)_2",
                title: "Next on \(theme.name)",
                creator: "Creator \(theme.channelNumber)B",
                startTime: nowUnix + 900,
                durationSec: 900
            )
            slotsByTheme[theme.themeId] = [current, next]
        }

        vm.slotsByTheme = slotsByTheme
        if let firstTheme = themes.first {
            vm.activeThemeId = firstTheme.themeId
            vm.activeSlot = slotsByTheme[firstTheme.themeId]?.first
            vm.nextSlot = slotsByTheme[firstTheme.themeId]?.dropFirst().first
            vm.telemetry = PlayerTelemetry(
                videoId: vm.activeSlot?.video.videoId ?? "",
                currentTimeSec: 300,
                durationSec: 1200,
                isPlaying: true,
                qualityLabel: "1080p Premium",
                loudnessGainDb: 4.2,
                estimatedLUFS: -16.0
            )
        }
        return vm
    }
}
