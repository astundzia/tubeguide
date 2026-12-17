import Foundation
import TubeGuideCloudSync
import TubeGuideDomain

/// Narrow abstraction over `CloudSyncService.restoreFromRemote()` so `TVCacheRecoveryCoordinator`
/// can invoke full remote pulls on production `CloudSyncService` or test doubles cleanly.
public protocol CloudRestoreProviding: Sendable {
    func restoreFromRemote() async throws -> CloudSyncStatus
}

extension CloudSyncService: CloudRestoreProviding {}

/// Outcome report emitted by `TVCacheRecoveryCoordinator.recoverIfNeeded(now:)`.
public struct TVCacheRecoveryReport: Sendable, Equatable {
    public var wasCacheEvicted: Bool
    public var restoredThemesCount: Int
    public var syncedHistoryCount: Int
    public var scheduledSlotsCount: Int
    public var topShelfCardsWritten: Int
    public var cloudSyncStatus: CloudSyncStatus?
    public var usedStarterThemeFallback: Bool
    public var warningMessage: String?

    public init(
        wasCacheEvicted: Bool,
        restoredThemesCount: Int,
        syncedHistoryCount: Int,
        scheduledSlotsCount: Int,
        topShelfCardsWritten: Int = 0,
        cloudSyncStatus: CloudSyncStatus? = nil,
        usedStarterThemeFallback: Bool = false,
        warningMessage: String? = nil
    ) {
        self.wasCacheEvicted = wasCacheEvicted
        self.restoredThemesCount = restoredThemesCount
        self.syncedHistoryCount = syncedHistoryCount
        self.scheduledSlotsCount = scheduledSlotsCount
        self.topShelfCardsWritten = topShelfCardsWritten
        self.cloudSyncStatus = cloudSyncStatus
        self.usedStarterThemeFallback = usedStarterThemeFallback
        self.warningMessage = warningMessage
    }
}

/// Implements Section 8.5 **tvOS Cache Resilience**: detects when tvOS has purged the ephemeral
/// `Library/Caches` SQLite database, restores durable user state from CloudKit (falling back to
/// starter themes when cloud is empty), runs quota-free subscription & `FEhistory` sync closures,
/// rebuilds the rolling 24-hour EPG schedule, and updates the App Group Top Shelf snapshot.
public actor TVCacheRecoveryCoordinator {
    public typealias SubscriptionSyncClosure = @Sendable () async throws -> Int
    public typealias HistorySyncClosure = @Sendable () async throws -> Int
    public typealias StarterThemeSeederClosure = @Sendable (any DatabaseStore, Int) async throws -> [Theme]

    private let store: any DatabaseStore
    private let cloudSync: (any CloudRestoreProviding)?
    private let scheduler: any EPGScheduling
    private let topShelfBridge: TopShelfCacheBridge
    private let clock: any ClockProviding
    private let syncSubscriptions: SubscriptionSyncClosure?
    private let syncHistory: HistorySyncClosure?
    private let seedStarterThemes: StarterThemeSeederClosure

    private var lastReport: TVCacheRecoveryReport?

    public init(
        store: any DatabaseStore,
        cloudSync: (any CloudRestoreProviding)? = nil,
        scheduler: any EPGScheduling,
        topShelfBridge: TopShelfCacheBridge = TopShelfCacheBridge(),
        clock: any ClockProviding = SystemClock(),
        syncSubscriptions: SubscriptionSyncClosure? = nil,
        syncHistory: HistorySyncClosure? = nil,
        seedStarterThemes: StarterThemeSeederClosure? = nil
    ) {
        self.store = store
        self.cloudSync = cloudSync
        self.scheduler = scheduler
        self.topShelfBridge = topShelfBridge
        self.clock = clock
        self.syncSubscriptions = syncSubscriptions
        self.syncHistory = syncHistory
        self.seedStarterThemes = seedStarterThemes ?? Self.defaultSeedStarterThemes
    }

    public func latestReport() -> TVCacheRecoveryReport? {
        lastReport
    }

    /// Inspects the local SQLite cache and executes full eviction recovery only when
    /// themes or cached videos have been purged (`themes.isEmpty || videos.isEmpty`).
    @discardableResult
    public func recoverIfNeeded(now: Int? = nil) async throws -> TVCacheRecoveryReport {
        let timestamp = now ?? clock.nowUnix
        let existingThemes = try await store.fetchAllThemes()
        let existingVideos = try await store.fetchAllVideos()
        let wasEvicted = existingThemes.isEmpty || existingVideos.isEmpty

        if !wasEvicted {
            try await scheduler.ensureRollingSchedule(now: timestamp)
            let (slotsCount, cardsWritten, warning) = try await publishTopShelfAndCountSlots(now: timestamp)
            let report = TVCacheRecoveryReport(
                wasCacheEvicted: false,
                restoredThemesCount: existingThemes.count,
                syncedHistoryCount: 0,
                scheduledSlotsCount: slotsCount,
                topShelfCardsWritten: cardsWritten,
                cloudSyncStatus: nil,
                usedStarterThemeFallback: false,
                warningMessage: warning
            )
            lastReport = report
            return report
        }

        // Cache was purged by tvOS: restore durable state from CloudKit first.
        var warning: String?
        var cloudStatus: CloudSyncStatus?

        if let cloudSync {
            do {
                cloudStatus = try await cloudSync.restoreFromRemote()
            } catch {
                warning = Self.appendWarning(
                    warning,
                    "iCloud restore unavailable: \(error.localizedDescription)"
                )
            }
        }

        // Fall back to starter themes when cloud storage holds no themes yet.
        var usedStarterFallback = false
        var restoredThemes = try await store.fetchAllThemes()
        if restoredThemes.isEmpty {
            restoredThemes = try await seedStarterThemes(store, timestamp)
            usedStarterFallback = true
        }

        // Quota-free subscription + video ingestion sync (e.g. InnerTube FEsubscriptions + RSS).
        if let syncSubscriptions {
            do {
                _ = try await syncSubscriptions()
            } catch {
                warning = Self.appendWarning(
                    warning,
                    "Subscription sync failed: \(error.localizedDescription)"
                )
            }
        }

        // Quota-free watch history sync (e.g. InnerTube FEhistory).
        var syncedHistoryCount = 0
        if let syncHistory {
            do {
                syncedHistoryCount = try await syncHistory()
            } catch {
                warning = Self.appendWarning(
                    warning,
                    "Watch history sync failed: \(error.localizedDescription)"
                )
            }
        }

        // Rebuild the rolling 24-hour EPG schedule with restored themes, settings, and watch ledger.
        try await scheduler.rebuildSchedule(now: timestamp)

        let (slotsCount, cardsWritten, topShelfWarning) = try await publishTopShelfAndCountSlots(now: timestamp)
        if let topShelfWarning {
            warning = Self.appendWarning(warning, topShelfWarning)
        }

        let finalThemesCount = try await store.fetchAllThemes().count
        let report = TVCacheRecoveryReport(
            wasCacheEvicted: true,
            restoredThemesCount: finalThemesCount,
            syncedHistoryCount: syncedHistoryCount,
            scheduledSlotsCount: slotsCount,
            topShelfCardsWritten: cardsWritten,
            cloudSyncStatus: cloudStatus,
            usedStarterThemeFallback: usedStarterFallback,
            warningMessage: warning
        )
        lastReport = report
        return report
    }

    /// Recomputes and writes the latest `ON NOW` Top Shelf snapshot directly from SQLite.
    @discardableResult
    public func refreshTopShelfSnapshot(now: Int? = nil) async throws -> TopShelfSnapshot {
        let timestamp = now ?? clock.nowUnix
        let (themes, slotsByTheme) = try await loadEnrichedGuideWindow(now: timestamp)
        let snapshot = topShelfBridge.buildSnapshot(
            themes: themes,
            slotsByTheme: slotsByTheme,
            now: timestamp
        )
        try topShelfBridge.saveSnapshot(snapshot)
        return snapshot
    }

    // MARK: - Internal Helpers

    private func publishTopShelfAndCountSlots(
        now: Int
    ) async throws -> (slotsCount: Int, cardsWritten: Int, warning: String?) {
        let (themes, slotsByTheme) = try await loadEnrichedGuideWindow(now: now)
        let totalSlots = slotsByTheme.values.reduce(0) { $0 + $1.count }
        let snapshot = topShelfBridge.buildSnapshot(
            themes: themes,
            slotsByTheme: slotsByTheme,
            now: now
        )

        do {
            try topShelfBridge.saveSnapshot(snapshot)
            return (totalSlots, snapshot.cards.count, nil)
        } catch {
            return (totalSlots, 0, "Top Shelf cache update skipped: \(error.localizedDescription)")
        }
    }

    private func loadEnrichedGuideWindow(
        now: Int
    ) async throws -> (themes: [Theme], slotsByTheme: [String: [EnrichedEPGSlot]]) {
        let themes = try await store.fetchActiveThemes()
        let windowStart = now - ConfigConstants.epgPastHorizonSec
        let windowEnd = now + ConfigConstants.epgFutureHorizonSec
        let rawSlots = try await store.fetchAllSlots(from: windowStart, to: windowEnd)

        guard !rawSlots.isEmpty else {
            return (themes, [:])
        }

        let uniqueVideoIds = Array(Set(rawSlots.map(\.videoId)))
        let videos = try await store.fetchVideos(ids: uniqueVideoIds)
        let videosById = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })

        let allChannels = try await store.fetchAllChannels()
        let channelsById = Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) })

        let segmentsByVideoId = try await store.fetchSegments(forVideos: uniqueVideoIds)

        var grouped: [String: [EnrichedEPGSlot]] = [:]
        for slot in rawSlots {
            guard let video = videosById[slot.videoId] else { continue }
            let channel = channelsById[video.channelId]
                ?? Channel(channelId: video.channelId, title: video.channelId)
            let enriched = EnrichedEPGSlot(
                slot: slot,
                video: video,
                channel: channel,
                segments: segmentsByVideoId[video.videoId] ?? []
            )
            grouped[slot.themeId, default: []].append(enriched)
        }

        for themeId in grouped.keys {
            grouped[themeId]?.sort { $0.slot.startTime < $1.slot.startTime }
        }

        return (themes, grouped)
    }

    private static func appendWarning(_ existing: String?, _ addition: String) -> String {
        if let existing, !existing.isEmpty {
            return "\(existing); \(addition)"
        }
        return addition
    }

    /// Minimal built-in starter lineup used when both local cache and CloudKit are empty.
    private static func defaultSeedStarterThemes(
        in store: any DatabaseStore,
        now: Int
    ) async throws -> [Theme] {
        let starterThemes: [Theme] = [
            Theme(
                themeId: "starter-all-subscriptions",
                channelNumber: 2,
                name: "All Subscriptions",
                colorHex: "#3B82F6",
                iconName: "tv",
                isActive: true,
                minDurationSec: 120,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [],
                sortOrder: 2
            ),
            Theme(
                themeId: "starter-tech-hardware",
                channelNumber: 4,
                name: "Tech & Hardware",
                colorHex: "#00CEC9",
                iconName: "cpu",
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: ["tech hardware review deep dive"],
                sortOrder: 4
            ),
            Theme(
                themeId: "starter-science-space",
                channelNumber: 6,
                name: "Science & Space",
                colorHex: "#74B9FF",
                iconName: "atom",
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: ["science space documentary explainer"],
                sortOrder: 6
            ),
            Theme(
                themeId: "starter-docs-essays",
                channelNumber: 8,
                name: "Documentaries & Essays",
                colorHex: "#2ECC71",
                iconName: "book.closed",
                isActive: true,
                minDurationSec: 300,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: ["video essay documentary history"],
                sortOrder: 8
            )
        ]

        for theme in starterThemes {
            try await store.upsertTheme(theme)
        }
        return try await store.fetchAllThemes()
    }
}
