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
    func insertChannelsIfAbsent(_ channels: [Channel]) async throws
    func fetchChannel(id: String) async throws -> Channel?
    func fetchAllChannels() async throws -> [Channel]
    func fetchSubscribedChannels() async throws -> [Channel]
    func fetchAllThemeAssignedChannels() async throws -> [Channel]
    func fetchBlockedChannels() async throws -> [Channel]
    func setChannelBlocked(channelId: String, isBlocked: Bool) async throws
    func updateChannelRSSMetadata(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int) async throws
    func updateChannelRSSMetadataBatch(_ updates: [(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int)]) async throws
    func updateChannelMedianViews(channelId: String, medianViews: Int) async throws
}

public extension ChannelRepository {
    func updateChannelRSSMetadataBatch(_ updates: [(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int)]) async throws {
        for item in updates {
            try await updateChannelRSSMetadata(
                channelId: item.channelId,
                etag: item.etag,
                lastModified: item.lastModified,
                lastPolledAt: item.lastPolledAt
            )
        }
    }
    func insertChannelsIfAbsent(_ channels: [Channel]) async throws {
        guard !channels.isEmpty else { return }
        let existingIds = Set((try await fetchAllChannels()).map(\.channelId))
        let absent = channels.filter { !existingIds.contains($0.channelId) }
        if !absent.isEmpty {
            try await upsertChannels(absent)
        }
    }

    func fetchAllThemeAssignedChannels() async throws -> [Channel] {
        []
    }
}

public protocol ThemeRepository: Sendable {
    func upsertTheme(_ theme: Theme) async throws
    func applyThemeUpsertsAtomically(parkedThemes: [Theme], finalThemes: [Theme]) async throws
    func deleteTheme(themeId: String) async throws
    func fetchTheme(id: String) async throws -> Theme?
    func fetchAllThemes() async throws -> [Theme]
    func fetchActiveThemes() async throws -> [Theme]
    func assignChannel(_ channelId: String, toTheme themeId: String) async throws
    func assignChannels(_ pairs: [(channelId: String, themeId: String)]) async throws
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

public extension ThemeRepository {
    func applyThemeUpsertsAtomically(parkedThemes: [Theme], finalThemes: [Theme]) async throws {
        for parked in parkedThemes {
            try await upsertTheme(parked)
        }
        for theme in finalThemes {
            try await upsertTheme(theme)
        }
    }

    func assignChannels(_ pairs: [(channelId: String, themeId: String)]) async throws {
        for pair in pairs {
            try await assignChannel(pair.channelId, toTheme: pair.themeId)
        }
    }
}

public protocol VideoRepository: Sendable {
    func upsertVideo(_ video: Video) async throws
    func upsertVideos(_ videos: [Video]) async throws
    func insertVideosIfAbsent(_ videos: [Video]) async throws
    func updateVideoDiscoveryThemeIfNil(videoIds: [String], themeId: String) async throws
    func fetchVideo(id: String) async throws -> Video?
    func fetchVideos(ids: [String]) async throws -> [Video]
    func fetchAllVideos() async throws -> [Video]
    func countVideos() async throws -> Int
    func fetchCandidateVideos() async throws -> [Video]
    func updateEffectiveDuration(videoId: String, effectiveDurationSec: Int) async throws
    func updateEffectiveDurationsBatch(_ updates: [(videoId: String, effectiveDurationSec: Int)]) async throws
    func setVideoDismissed(videoId: String, isDismissed: Bool) async throws
    func setVideoUnavailable(videoId: String, isUnavailable: Bool) async throws
}

public extension VideoRepository {
    func updateEffectiveDurationsBatch(_ updates: [(videoId: String, effectiveDurationSec: Int)]) async throws {
        for item in updates {
            try await updateEffectiveDuration(videoId: item.videoId, effectiveDurationSec: item.effectiveDurationSec)
        }
    }
    func countVideos() async throws -> Int {
        try await fetchAllVideos().count
    }

    func insertVideosIfAbsent(_ videos: [Video]) async throws {
        guard !videos.isEmpty else { return }
        let existingIds = Set((try await fetchVideos(ids: videos.map(\.videoId))).map(\.videoId))
        let absent = videos.filter { !existingIds.contains($0.videoId) }
        if !absent.isEmpty {
            try await upsertVideos(absent)
        }
    }

    func updateVideoDiscoveryThemeIfNil(videoIds: [String], themeId: String) async throws {
        guard !videoIds.isEmpty else { return }
        let existing = try await fetchVideos(ids: videoIds)
        var toUpdate: [Video] = []
        for var video in existing where video.discoveryThemeId == nil && !video.isUnavailable {
            video.discoveryThemeId = themeId
            toUpdate.append(video)
        }
        if !toUpdate.isEmpty {
            try await upsertVideos(toUpdate)
        }
    }
}

public protocol SponsorSegmentRepository: Sendable {
    func replaceSegments(forVideo videoId: String, segments: [SponsorSegment]) async throws
    func replaceSegments(
        forVideo videoId: String,
        segments: [SponsorSegment],
        fetchedAt: Int,
        queriedAllCategories: Bool
    ) async throws
    func fetchSegments(forVideo videoId: String) async throws -> [SponsorSegment]
    func fetchSegments(forVideos videoIds: [String]) async throws -> [String: [SponsorSegment]]
    func recordSponsorFetchMetadata(_ metadata: SponsorSegmentFetchMetadata) async throws
    func fetchSponsorFetchMetadata(forVideo videoId: String) async throws -> SponsorSegmentFetchMetadata?
    func fetchSponsorFetchMetadata(forVideos videoIds: [String]) async throws -> [String: SponsorSegmentFetchMetadata]
    func recordSponsorStat(_ stat: SponsorBlockStat) async throws
    func fetchSponsorStats() async throws -> [SponsorBlockStat]
    func totalTimeSavedSeconds() async throws -> Double
}

public extension SponsorSegmentRepository {
    func replaceSegments(
        forVideo videoId: String,
        segments: [SponsorSegment],
        fetchedAt: Int,
        queriedAllCategories: Bool
    ) async throws {
        try await replaceSegments(forVideo: videoId, segments: segments)
        try await recordSponsorFetchMetadata(
            SponsorSegmentFetchMetadata(
                videoId: videoId,
                fetchedAt: fetchedAt,
                segmentCount: segments.count,
                queriedAllCategories: queriedAllCategories
            )
        )
    }

    func recordSponsorFetchMetadata(_ metadata: SponsorSegmentFetchMetadata) async throws {}

    func fetchSponsorFetchMetadata(forVideo videoId: String) async throws -> SponsorSegmentFetchMetadata? {
        nil
    }

    func fetchSponsorFetchMetadata(forVideos videoIds: [String]) async throws -> [String: SponsorSegmentFetchMetadata] {
        [:]
    }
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
    @discardableResult
    func updateSetting(
        key: String,
        now: Int,
        transform: @Sendable (String?) throws -> String?
    ) async throws -> String?
    func fetchCurationSettings() async throws -> CurationSettings
    func saveCurationSettings(_ settings: CurationSettings, updatedAt: Int) async throws
    @discardableResult
    func updateCurationSettings(
        now: Int,
        transform: @Sendable (CurationSettings) throws -> CurationSettings
    ) async throws -> CurationSettings
}

public extension SettingsRepository {
    @discardableResult
    func updateSetting(
        key: String,
        now: Int,
        transform: @Sendable (String?) throws -> String?
    ) async throws -> String? {
        let existing = try await fetchSetting(key: key)?.valueJSON
        if let updated = try transform(existing) {
            try await saveSetting(key: key, valueJSON: updated, updatedAt: now)
            return updated
        }
        return existing
    }

    @discardableResult
    func updateCurationSettings(
        now: Int,
        transform: @Sendable (CurationSettings) throws -> CurationSettings
    ) async throws -> CurationSettings {
        let current = try await fetchCurationSettings()
        let updated = try transform(current)
        try await saveCurationSettings(updated, updatedAt: now)
        return updated
    }
}

public protocol QuotaRepository: Sendable {
    func fetchQuotaStatus(dateKey: String) async throws -> DailyQuotaStatus
    func recordQuotaUsage(dateKey: String, units: Int, isSearch: Bool) async throws -> DailyQuotaStatus
    func fetchDiscoveryCache(queryKey: String) async throws -> DiscoveryCacheEntry?
    func saveDiscoveryCache(_ entry: DiscoveryCacheEntry) async throws
}

public protocol FeedSignalRepository: Sendable {
    func upsertFeedSignals(_ signals: [FeedSignal]) async throws
    func fetchFeedSignals(forVideos videoIds: [String]) async throws -> [String: [FeedSignal]]
    func fetchFeedSignals(forVideos videoIds: [String], since cutoffUnix: Int?) async throws -> [String: [FeedSignal]]
    func fetchAllFeedSignals(since cutoffUnix: Int?) async throws -> [FeedSignal]
    func fetchFeedVideoIds(sources: [VideoFeedSource], since cutoffUnix: Int?) async throws -> Set<String>
    func replaceWatchLaterSignals(_ signals: [FeedSignal]) async throws
    func pruneFeedSignals(olderThan cutoffUnix: Int) async throws

    func upsertSmartThemeAssignments(_ assignments: [SmartThemeAssignment]) async throws
    func insertSmartThemeAssignmentsIfAbsent(_ assignments: [SmartThemeAssignment]) async throws
    func replaceSmartThemeAssignments(
        forThemeIds themeIds: [String],
        replacingOnlySource: SmartThemeAssignmentSource?,
        preservingGeminiBacked: Bool,
        with assignments: [SmartThemeAssignment],
        pruneOlderThan cutoffUnix: Int?
    ) async throws
    func fetchSmartThemeAssignments(forTheme themeId: String) async throws -> [SmartThemeAssignment]
    func fetchAllSmartThemeAssignments() async throws -> [SmartThemeAssignment]
    func deleteSmartThemeAssignments(forTheme themeId: String) async throws
    func deleteSmartThemeAssignments(forTheme themeId: String, source: SmartThemeAssignmentSource) async throws
    func pruneSmartThemeAssignments(olderThan cutoffUnix: Int) async throws

    func recordVideoInteraction(_ interaction: VideoInteractionSignal) async throws
    func recordVideoInteractions(_ interactions: [VideoInteractionSignal]) async throws
    func deleteVideoInteraction(videoId: String, kind: VideoInteractionKind) async throws
    func fetchVideoInteractions(since cutoffUnix: Int?) async throws -> [VideoInteractionSignal]
}

public extension FeedSignalRepository {
    func deleteVideoInteraction(videoId: String, kind: VideoInteractionKind) async throws {
        _ = (videoId, kind)
    }
}

public protocol GeminiDecisionRepository: Sendable {
    func fetchGeminiRoutingCache(
        videoIds: [String],
        themeId: String,
        themeProfileHash: String,
        model: String,
        usedThumbnail: Bool
    ) async throws -> [String: GeminiRoutingCacheEntry]

    func fetchGeminiRoutingCache(
        forVideos videoIds: [String],
        model: String,
        usedThumbnail: Bool?
    ) async throws -> [GeminiRoutingCacheEntry]

    func upsertGeminiRoutingCache(_ entries: [GeminiRoutingCacheEntry]) async throws

    func deleteGeminiRoutingCache(
        forTheme themeId: String,
        keepingProfileHash: String?
    ) async throws

    @discardableResult
    func deleteAllGeminiRoutingCache() async throws -> Int

    func countGeminiRoutingCacheEntries() async throws -> Int

    @discardableResult
    func pruneGeminiRoutingCache(
        positiveCutoffUnix: Int,
        negativeCutoffUnix: Int,
        maxRows: Int?
    ) async throws -> Int

    func fetchGeminiDailyUsage(dateKey: String) async throws -> GeminiDailyUsage

    @discardableResult
    func recordGeminiUsage(
        dateKey: String,
        requestDelta: Int,
        candidatesDelta: Int,
        inputTokensDelta: Int,
        cachedTokensDelta: Int,
        cacheHitsDelta: Int,
        errorsDelta: Int,
        estimatedCostUSDDelta: Double,
        updatedAt: Int
    ) async throws -> GeminiDailyUsage

    func fetchRecentGeminiUsage(limitDays: Int) async throws -> [GeminiDailyUsage]
    func pruneGeminiUsageLedger(beforeDateKey cutoffDateKey: String) async throws

    func fetchGeminiStoryPairs(
        forVideoIds videoIds: [String],
        model: String
    ) async throws -> [GeminiStoryPairEntry]
    func fetchRecentGeminiStoryPairs(
        model: String,
        since cutoffUnix: Int
    ) async throws -> [GeminiStoryPairEntry]
    func upsertGeminiStoryPairs(_ entries: [GeminiStoryPairEntry]) async throws
    func pruneGeminiStoryPairs(olderThan cutoffUnix: Int) async throws

    func fetchGeminiSyntheticFlaggedVideoIds(
        belowAuthenticityProb threshold: Double,
        model: String
    ) async throws -> Set<String>
    func fetchGeminiSyntheticFlaggedVideoIds(
        belowAuthenticityProb threshold: Double,
        model: String,
        since cutoffUnix: Int?
    ) async throws -> Set<String>
}

public protocol DatabaseStore:
    ChannelRepository,
    ThemeRepository,
    VideoRepository,
    SponsorSegmentRepository,
    WatchHistoryRepository,
    ScheduleRepository,
    SettingsRepository,
    QuotaRepository,
    FeedSignalRepository,
    GeminiDecisionRepository
{
    func backupDatabase(to destinationURL: URL) async throws
    func recordSyncDirtyTimestamp(recordName: String, mutatedAt: Int) async throws
    func fetchSyncDirtyTimestamps() async throws -> [String: Int]
    func clearSyncDirtyTimestamps(recordNames: [String]) async throws
}

public extension DatabaseStore {
    func recordSyncDirtyTimestamp(recordName: String, mutatedAt: Int) async throws {
        _ = recordName
        _ = mutatedAt
    }

    func fetchSyncDirtyTimestamps() async throws -> [String: Int] {
        [:]
    }

    func clearSyncDirtyTimestamps(recordNames: [String]) async throws {
        _ = recordNames
    }

    func upsertFeedSignals(_ signals: [FeedSignal]) async throws { _ = signals }
    func fetchFeedSignals(forVideos videoIds: [String]) async throws -> [String: [FeedSignal]] { _ = videoIds; return [:] }
    func fetchFeedSignals(forVideos videoIds: [String], since cutoffUnix: Int?) async throws -> [String: [FeedSignal]] {
        let all = try await fetchFeedSignals(forVideos: videoIds)
        guard let cutoffUnix else { return all }
        var filtered: [String: [FeedSignal]] = [:]
        filtered.reserveCapacity(all.count)
        for (vid, list) in all {
            let valid = list.filter { $0.seenAt >= cutoffUnix }
            if !valid.isEmpty {
                filtered[vid] = valid
            }
        }
        return filtered
    }
    func fetchAllFeedSignals(since cutoffUnix: Int?) async throws -> [FeedSignal] { _ = cutoffUnix; return [] }
    func fetchFeedVideoIds(sources: [VideoFeedSource], since cutoffUnix: Int?) async throws -> Set<String> {
        _ = sources
        _ = cutoffUnix
        return []
    }
    func replaceWatchLaterSignals(_ signals: [FeedSignal]) async throws { _ = signals }
    func pruneFeedSignals(olderThan cutoffUnix: Int) async throws { _ = cutoffUnix }

    func upsertSmartThemeAssignments(_ assignments: [SmartThemeAssignment]) async throws { _ = assignments }
    func insertSmartThemeAssignmentsIfAbsent(_ assignments: [SmartThemeAssignment]) async throws {
        guard !assignments.isEmpty else { return }
        let existing = try await fetchAllSmartThemeAssignments()
        let existingKeys = Set(existing.map { "\($0.videoId):\($0.themeId)" })
        let absent = assignments.filter { !existingKeys.contains("\($0.videoId):\($0.themeId)") }
        if !absent.isEmpty {
            try await upsertSmartThemeAssignments(absent)
        }
    }
    func replaceSmartThemeAssignments(
        forThemeIds themeIds: [String],
        replacingOnlySource: SmartThemeAssignmentSource?,
        preservingGeminiBacked: Bool,
        with assignments: [SmartThemeAssignment],
        pruneOlderThan cutoffUnix: Int?
    ) async throws {
        for themeId in themeIds {
            if let source = replacingOnlySource {
                try await deleteSmartThemeAssignments(forTheme: themeId, source: source)
            } else {
                try await deleteSmartThemeAssignments(forTheme: themeId)
            }
        }
        let filtered: [SmartThemeAssignment]
        if preservingGeminiBacked {
            let existing = try await fetchAllSmartThemeAssignments()
            let protectedKeys = Set(existing.filter { $0.source.isGeminiBacked }.map { "\($0.videoId):\($0.themeId)" })
            filtered = assignments.filter { !protectedKeys.contains("\($0.videoId):\($0.themeId)") }
        } else {
            filtered = assignments
        }
        if !filtered.isEmpty {
            try await upsertSmartThemeAssignments(filtered)
        }
        if let cutoffUnix {
            try await pruneSmartThemeAssignments(olderThan: cutoffUnix)
        }
    }
    func fetchSmartThemeAssignments(forTheme themeId: String) async throws -> [SmartThemeAssignment] { _ = themeId; return [] }
    func fetchAllSmartThemeAssignments() async throws -> [SmartThemeAssignment] { [] }
    func deleteSmartThemeAssignments(forTheme themeId: String) async throws { _ = themeId }
    func deleteSmartThemeAssignments(forTheme themeId: String, source: SmartThemeAssignmentSource) async throws {
        _ = themeId
        _ = source
    }
    func pruneSmartThemeAssignments(olderThan cutoffUnix: Int) async throws { _ = cutoffUnix }

    func recordVideoInteraction(_ interaction: VideoInteractionSignal) async throws { _ = interaction }
    func recordVideoInteractions(_ interactions: [VideoInteractionSignal]) async throws { _ = interactions }
    func fetchVideoInteractions(since cutoffUnix: Int?) async throws -> [VideoInteractionSignal] { _ = cutoffUnix; return [] }

    func fetchGeminiRoutingCache(
        videoIds: [String],
        themeId: String,
        themeProfileHash: String,
        model: String,
        usedThumbnail: Bool
    ) async throws -> [String: GeminiRoutingCacheEntry] {
        _ = (videoIds, themeId, themeProfileHash, model, usedThumbnail)
        return [:]
    }

    func fetchGeminiRoutingCache(
        forVideos videoIds: [String],
        model: String,
        usedThumbnail: Bool?
    ) async throws -> [GeminiRoutingCacheEntry] {
        _ = (videoIds, model, usedThumbnail)
        return []
    }

    func upsertGeminiRoutingCache(_ entries: [GeminiRoutingCacheEntry]) async throws { _ = entries }

    func deleteGeminiRoutingCache(
        forTheme themeId: String,
        keepingProfileHash: String?
    ) async throws {
        _ = (themeId, keepingProfileHash)
    }

    @discardableResult
    func deleteAllGeminiRoutingCache() async throws -> Int { 0 }

    func countGeminiRoutingCacheEntries() async throws -> Int { 0 }

    @discardableResult
    func pruneGeminiRoutingCache(
        positiveCutoffUnix: Int,
        negativeCutoffUnix: Int,
        maxRows: Int?
    ) async throws -> Int {
        _ = (positiveCutoffUnix, negativeCutoffUnix, maxRows)
        return 0
    }

    func fetchGeminiDailyUsage(dateKey: String) async throws -> GeminiDailyUsage {
        GeminiDailyUsage(dateKey: dateKey)
    }

    @discardableResult
    func recordGeminiUsage(
        dateKey: String,
        requestDelta: Int,
        candidatesDelta: Int,
        inputTokensDelta: Int,
        cachedTokensDelta: Int,
        cacheHitsDelta: Int,
        errorsDelta: Int,
        estimatedCostUSDDelta: Double,
        updatedAt: Int
    ) async throws -> GeminiDailyUsage {
        _ = (requestDelta, candidatesDelta, inputTokensDelta, cachedTokensDelta, cacheHitsDelta, errorsDelta, estimatedCostUSDDelta, updatedAt)
        return GeminiDailyUsage(dateKey: dateKey)
    }

    @discardableResult
    func recordGeminiUsage(
        dateKey: String,
        requestDelta: Int,
        candidatesDelta: Int,
        inputTokensDelta: Int,
        cachedTokensDelta: Int,
        cacheHitsDelta: Int,
        errorsDelta: Int,
        updatedAt: Int
    ) async throws -> GeminiDailyUsage {
        try await recordGeminiUsage(
            dateKey: dateKey,
            requestDelta: requestDelta,
            candidatesDelta: candidatesDelta,
            inputTokensDelta: inputTokensDelta,
            cachedTokensDelta: cachedTokensDelta,
            cacheHitsDelta: cacheHitsDelta,
            errorsDelta: errorsDelta,
            estimatedCostUSDDelta: 0.0,
            updatedAt: updatedAt
        )
    }

    func fetchRecentGeminiUsage(limitDays: Int) async throws -> [GeminiDailyUsage] {
        _ = limitDays
        return []
    }

    func pruneGeminiUsageLedger(beforeDateKey cutoffDateKey: String) async throws {
        _ = cutoffDateKey
    }

    func fetchGeminiStoryPairs(
        forVideoIds videoIds: [String],
        model: String
    ) async throws -> [GeminiStoryPairEntry] {
        _ = (videoIds, model)
        return []
    }

    func fetchRecentGeminiStoryPairs(
        model: String,
        since cutoffUnix: Int
    ) async throws -> [GeminiStoryPairEntry] {
        _ = (model, cutoffUnix)
        return []
    }

    func upsertGeminiStoryPairs(_ entries: [GeminiStoryPairEntry]) async throws {
        _ = entries
    }

    func pruneGeminiStoryPairs(olderThan cutoffUnix: Int) async throws {
        _ = cutoffUnix
    }

    func fetchGeminiSyntheticFlaggedVideoIds(
        belowAuthenticityProb threshold: Double,
        model: String
    ) async throws -> Set<String> {
        try await fetchGeminiSyntheticFlaggedVideoIds(
            belowAuthenticityProb: threshold,
            model: model,
            since: nil
        )
    }

    func fetchGeminiSyntheticFlaggedVideoIds(
        belowAuthenticityProb threshold: Double,
        model: String,
        since cutoffUnix: Int?
    ) async throws -> Set<String> {
        _ = (threshold, model, cutoffUnix)
        return []
    }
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

public protocol GeminiAPIKeyStoring: Sendable {
    func loadAPIKey() throws -> String?
    func saveAPIKey(_ apiKey: String) throws
    func deleteAPIKey() throws
    func hasAPIKey() -> Bool
    func maskedAPIKeySummary() -> String?
    func activeStorageSourceLabel() -> String
}

public protocol GeminiDecisionsClienting: Sendable {
    func isConfigured() async -> Bool
    func evaluate(_ request: GeminiDecisionRequest) async throws -> GeminiDecisionResponse
    func validateAPIKey(_ candidateKey: String, model: String) async throws -> GeminiDecisionUsage
    func currentUsageStatus() async throws -> GeminiDailyUsage
    func circuitBreakerState() async -> GeminiCircuitBreakerSnapshot
    func resetCircuitBreaker() async
}

public struct FetchedVideoThumbnail: Sendable, Equatable {
    public var data: Data
    public var mimeType: String

    public init(data: Data, mimeType: String = "image/jpeg") {
        self.data = data
        self.mimeType = mimeType
    }
}

public protocol VideoThumbnailFetching: Sendable {
    func fetchJPEGData(for thumbnailURL: String) async -> Data?
    func fetchThumbnail(for thumbnailURL: String) async -> FetchedVideoThumbnail?
}

public extension VideoThumbnailFetching {
    func fetchThumbnail(for thumbnailURL: String) async -> FetchedVideoThumbnail? {
        guard let data = await fetchJPEGData(for: thumbnailURL) else { return nil }
        return FetchedVideoThumbnail(data: data, mimeType: "image/jpeg")
    }
}

public protocol AuthProviding: Sendable {
    func currentTokens() async throws -> OAuthTokenSet?
    func validAccessToken() async throws -> String
    func forceRefreshAccessToken(ifMatching failedAccessToken: String?) async throws -> String
    func signOut() async throws
    func isSignedIn() async -> Bool
}

public extension AuthProviding {
    func forceRefreshAccessToken(ifMatching failedAccessToken: String?) async throws -> String {
        _ = failedAccessToken
        return try await validAccessToken()
    }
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
    func ensureRollingSchedule(now: Int, preservingActiveVideo: (themeId: String, videoId: String)?) async throws
    func rebuildSchedule(now: Int) async throws
    func rebuildSchedule(forTheme themeId: String, now: Int) async throws
    func regenerateSchedule(now: Int, seed: UInt64?) async throws
    func regenerateSchedule(forTheme themeId: String, now: Int, seed: UInt64?) async throws
    func skipCurrentVideo(themeId: String, videoId: String, watchedSec: Int, now: Int) async throws -> CurationUndoAction
    func skipCurrentVideo(themeId: String, videoId: String, scope: VideoSkipScope, now: Int) async throws -> CurationUndoAction
    func dismissVideo(themeId: String, videoId: String, now: Int) async throws -> CurationUndoAction
    func hideCreatorFromTheme(themeId: String, channelId: String, currentVideoId: String?, now: Int) async throws -> CurationUndoAction
    func blockChannelGlobally(channelId: String, activeThemeId: String?, currentVideoId: String?, now: Int) async throws -> CurationUndoAction
    func undoCurationAction(_ action: CurationUndoAction, now: Int) async throws
    func replaceUnplayableVideo(themeId: String, videoId: String, now: Int) async throws -> EPGSlot?
    @discardableResult
    func persistThemeSlotsPreservingPast(themeId: String, newSlots: [EPGSlot], now: Int) async throws -> Bool
}

public extension EPGScheduling {
    @discardableResult
    func persistThemeSlotsPreservingPast(themeId: String, newSlots: [EPGSlot], now: Int) async throws -> Bool {
        _ = (themeId, newSlots, now)
        return false
    }
    func ensureRollingSchedule(
        now: Int,
        preservingActiveVideo: (themeId: String, videoId: String)?
    ) async throws {
        try await ensureRollingSchedule(now: now)
    }

    func regenerateSchedule(now: Int, seed: UInt64?) async throws {
        _ = seed
        try await rebuildSchedule(now: now)
    }

    func regenerateSchedule(forTheme themeId: String, now: Int, seed: UInt64?) async throws {
        _ = seed
        try await rebuildSchedule(forTheme: themeId, now: now)
    }

    func regenerateSchedule(now: Int) async throws {
        try await regenerateSchedule(now: now, seed: nil)
    }

    func regenerateSchedule(forTheme themeId: String, now: Int) async throws {
        try await regenerateSchedule(forTheme: themeId, now: now, seed: nil)
    }

    func skipCurrentVideo(
        themeId: String,
        videoId: String,
        scope: VideoSkipScope,
        now: Int
    ) async throws -> CurationUndoAction {
        switch scope {
        case .forever:
            return try await dismissVideo(themeId: themeId, videoId: videoId, now: now)
        case .once, .thirtyDays, .showLessFromChannel:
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
