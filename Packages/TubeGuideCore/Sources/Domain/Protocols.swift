import Foundation

// MARK: - Deterministic Clock

public protocol ClockProviding: Sendable {
    var nowUnix: Int { get }
    var nowDate: Date { get }
}

public struct SystemClock: ClockProviding {
    public init() {}
    public var nowUnix: Int { Int(Date().timeIntervalSince1970) }
    public var nowDate: Date { Date() }
}

// MARK: - Persistence Repositories

public protocol ChannelRepository: Sendable {
    func upsertChannel(_ channel: Channel) async throws
    func upsertChannels(_ channels: [Channel]) async throws
    func fetchChannel(id: String) async throws -> Channel?
    func fetchAllChannels() async throws -> [Channel]
    func fetchSubscribedChannels() async throws -> [Channel]
    func fetchBlockedChannels() async throws -> [Channel]
    func setChannelBlocked(channelId: String, isBlocked: Bool) async throws
    func updateChannelRSSMetadata(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int) async throws
    func updateChannelMedianViews(channelId: String, medianViews: Int) async throws
}

public protocol ThemeRepository: Sendable {
    func upsertTheme(_ theme: Theme) async throws
    func deleteTheme(themeId: String) async throws
    func fetchTheme(id: String) async throws -> Theme?
    func fetchAllThemes() async throws -> [Theme]
    func fetchActiveThemes() async throws -> [Theme]
    func assignChannel(_ channelId: String, toTheme themeId: String) async throws
    func removeChannel(_ channelId: String, fromTheme themeId: String) async throws
    func fetchChannelIds(forTheme themeId: String) async throws -> Set<String>
    func excludeChannel(_ channelId: String, fromTheme themeId: String, excludedAt: Int) async throws
    func removeExcludedChannel(_ channelId: String, fromTheme themeId: String) async throws
    func fetchExcludedChannelIds(forTheme themeId: String) async throws -> Set<String>
    func fetchAllThemeExclusions() async throws -> [ThemeExcludedChannel]
    func addKeywordRule(_ rule: ThemeKeywordRule) async throws -> ThemeKeywordRule
    func deleteKeywordRule(ruleId: Int64) async throws
    func fetchKeywordRules(forTheme themeId: String) async throws -> [ThemeKeywordRule]
}

public protocol VideoRepository: Sendable {
    func upsertVideo(_ video: Video) async throws
    func upsertVideos(_ videos: [Video]) async throws
    func fetchVideo(id: String) async throws -> Video?
    func fetchVideos(ids: [String]) async throws -> [Video]
    func fetchAllVideos() async throws -> [Video]
    func countVideos() async throws -> Int
    func fetchCandidateVideos() async throws -> [Video]
    func updateEffectiveDuration(videoId: String, effectiveDurationSec: Int) async throws
    func setVideoDismissed(videoId: String, isDismissed: Bool) async throws
    func setVideoUnavailable(videoId: String, isUnavailable: Bool) async throws
}

public extension VideoRepository {
    func countVideos() async throws -> Int {
        try await fetchAllVideos().count
    }
}

public protocol SponsorSegmentRepository: Sendable {
    func replaceSegments(forVideo videoId: String, segments: [SponsorSegment]) async throws
    func fetchSegments(forVideo videoId: String) async throws -> [SponsorSegment]
    func fetchSegments(forVideos videoIds: [String]) async throws -> [String: [SponsorSegment]]
    func recordSponsorStat(_ stat: SponsorBlockStat) async throws
    func fetchSponsorStats() async throws -> [SponsorBlockStat]
    func totalTimeSavedSeconds() async throws -> Double
}

public protocol WatchHistoryRepository: Sendable {
    func upsertWatchHistory(_ entry: WatchHistoryEntry) async throws
    func upsertWatchHistoryBatch(_ entries: [WatchHistoryEntry]) async throws
    func fetchWatchHistory(videoId: String) async throws -> WatchHistoryEntry?
    func fetchWatchHistory(videoIds: [String]) async throws -> [String: WatchHistoryEntry]
    func fetchRecentWatchHistory(limit: Int) async throws -> [WatchHistoryEntry]
    func fetchAllWatchHistory() async throws -> [WatchHistoryEntry]
    func deleteWatchHistory(videoId: String) async throws
    func setAllowReplay(videoId: String, allowReplay: Bool) async throws
}

public extension WatchHistoryRepository {
    func fetchWatchHistory(videoIds: [String]) async throws -> [String: WatchHistoryEntry] {
        guard !videoIds.isEmpty else { return [:] }
        let idSet = Set(videoIds)
        let all = try await fetchAllWatchHistory()
        var result: [String: WatchHistoryEntry] = [:]
        result.reserveCapacity(min(idSet.count, all.count))
        for entry in all where idSet.contains(entry.videoId) {
            result[entry.videoId] = entry
        }
        return result
    }

    func fetchRecentWatchHistory(limit: Int) async throws -> [WatchHistoryEntry] {
        guard limit > 0 else { return [] }
        let sorted = try await fetchAllWatchHistory().sorted { lhs, rhs in
            if lhs.watchedAt != rhs.watchedAt {
                return lhs.watchedAt > rhs.watchedAt
            }
            return lhs.videoId < rhs.videoId
        }
        if sorted.count <= limit {
            return sorted
        }
        return Array(sorted.prefix(limit))
    }
}

public protocol ScheduleRepository: Sendable {
    func replaceSlots(forTheme themeId: String, fromStartTime: Int, with slots: [EPGSlot]) async throws
    func replaceAllSlots(forTheme themeId: String, with slots: [EPGSlot]) async throws
    func fetchSlots(forTheme themeId: String, from startTime: Int, to endTime: Int) async throws -> [EPGSlot]
    func fetchAllSlots(from startTime: Int, to endTime: Int) async throws -> [EPGSlot]
    func fetchScheduledVideoIds(from startTime: Int, to endTime: Int) async throws -> Set<String>
    func deleteSlotsBefore(timestamp: Int) async throws
}

public protocol SettingsRepository: Sendable {
    func saveSetting(key: String, valueJSON: String, updatedAt: Int) async throws
    func fetchSetting(key: String) async throws -> (valueJSON: String, updatedAt: Int)?
    func fetchCurationSettings() async throws -> CurationSettings
    func saveCurationSettings(_ settings: CurationSettings, updatedAt: Int) async throws
}

public protocol QuotaRepository: Sendable {
    func fetchQuotaStatus(dateKey: String) async throws -> DailyQuotaStatus
    func recordQuotaUsage(dateKey: String, units: Int, isSearch: Bool) async throws -> DailyQuotaStatus
    func fetchDiscoveryCache(queryKey: String) async throws -> DiscoveryCacheEntry?
    func saveDiscoveryCache(_ entry: DiscoveryCacheEntry) async throws
}

public protocol DatabaseStore:
    ChannelRepository,
    ThemeRepository,
    VideoRepository,
    SponsorSegmentRepository,
    WatchHistoryRepository,
    ScheduleRepository,
    SettingsRepository,
    QuotaRepository
{
    func backupDatabase(to destinationURL: URL) async throws
}

// MARK: - Core Services

public protocol SegmentProviding: Sendable {
    func fetchSegments(videoId: String, categories: [SponsorCategory]) async throws -> [SponsorSegment]
    func mergeOverlappingIntervals(segments: [SponsorSegment], autoSkipCategories: Set<SponsorCategory>) -> [TimeIntervalRange]
    func effectiveDuration(rawDurationSec: Int, segments: [SponsorSegment], autoSkipCategories: Set<SponsorCategory>) -> Int
}

public protocol CredentialStoring: Sendable {
    func saveData(_ data: Data, forKey key: String) throws
    func loadData(forKey key: String) throws -> Data?
    func deleteData(forKey key: String) throws
}

public protocol AuthProviding: Sendable {
    func currentTokens() async throws -> OAuthTokenSet?
    func validAccessToken() async throws -> String
    func signOut() async throws
    func isSignedIn() async -> Bool
}

public protocol RSSFeedPolling: Sendable {
    func pollChannels(_ channels: [Channel]) async -> [RSSPollResult]
}

public protocol YouTubeDataAPIClienting: Sendable {
    func syncSubscriptions() async throws -> [Channel]
    func enrichVideos(videoIds: [String]) async throws -> [Video]
    func discoverVideos(forTheme theme: Theme, preferSubscribedRatio: Double) async throws -> [Video]
    func currentQuotaStatus() async throws -> DailyQuotaStatus
}

public protocol EPGScheduling: Sendable {
    func ensureRollingSchedule(now: Int) async throws
    func rebuildSchedule(now: Int) async throws
    func rebuildSchedule(forTheme themeId: String, now: Int) async throws
    func skipCurrentVideo(themeId: String, videoId: String, watchedSec: Int, now: Int) async throws -> CurationUndoAction
    func skipCurrentVideo(themeId: String, videoId: String, scope: VideoSkipScope, now: Int) async throws -> CurationUndoAction
    func dismissVideo(themeId: String, videoId: String, now: Int) async throws -> CurationUndoAction
    func hideCreatorFromTheme(themeId: String, channelId: String, currentVideoId: String?, now: Int) async throws -> CurationUndoAction
    func blockChannelGlobally(channelId: String, activeThemeId: String?, currentVideoId: String?, now: Int) async throws -> CurationUndoAction
    func undoCurationAction(_ action: CurationUndoAction, now: Int) async throws
    func replaceUnplayableVideo(themeId: String, videoId: String, now: Int) async throws -> EPGSlot?
}

public extension EPGScheduling {
    func skipCurrentVideo(
        themeId: String,
        videoId: String,
        scope: VideoSkipScope,
        now: Int
    ) async throws -> CurationUndoAction {
        switch scope {
        case .forever:
            return try await dismissVideo(themeId: themeId, videoId: videoId, now: now)
        case .once, .thirtyDays:
            return try await skipCurrentVideo(themeId: themeId, videoId: videoId, watchedSec: 0, now: now)
        }
    }
}

public protocol CloudSyncing: Sendable {
    func syncStatus() async -> CloudSyncStatus
    func pushLocalChanges() async throws -> CloudSyncStatus
    func pullRemoteChanges() async throws -> CloudSyncStatus
    func syncNow() async throws -> CloudSyncStatus
}

public protocol AudioDSPProviding: Sendable {
    func makeInjectionJavaScript(mode: AudioNormalizationMode) -> String
    func makeModeUpdateJavaScript(mode: AudioNormalizationMode) -> String
}

public protocol HistoryImporting: Sendable {
    func importTakeoutJSON(from url: URL) async throws -> TakeoutImportSummary
    func importTakeoutJSON(data: Data) async throws -> TakeoutImportSummary
}

public protocol SessionHistorySyncing: Sendable {
    func syncWatchHistoryNow() async throws -> Int
}
