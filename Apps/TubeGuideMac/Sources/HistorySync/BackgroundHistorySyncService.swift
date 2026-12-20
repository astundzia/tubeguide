import Foundation
import TubeGuideDomain

/// Snapshot of the background YouTube `/feed/history` sync service's runtime state.
public struct HistorySyncStatus: Sendable, Codable, Equatable {
    public var isRunning: Bool
    public var lastSyncAt: Int?
    public var lastSyncedCount: Int
    public var lastError: String?

    public init(
        isRunning: Bool = false,
        lastSyncAt: Int? = nil,
        lastSyncedCount: Int = 0,
        lastError: String? = nil
    ) {
        self.isRunning = isRunning
        self.lastSyncAt = lastSyncAt
        self.lastSyncedCount = lastSyncedCount
        self.lastError = lastError
    }
}

/// Periodically loads YouTube's `/feed/history` page via `HistoryPageLoading`,
/// parses `ytInitialData` watch progress, merges non-destructively with local
/// `watch_history` rows, and persists updates into SQLite.
public actor BackgroundHistorySyncService: SessionHistorySyncing {
    private let store: any DatabaseStore
    private let pageLoader: any HistoryPageLoading
    private let clock: any ClockProviding
    private let parser: YouTubeInitialDataParser
    public let pollIntervalSec: Int
    private let sleepInterval: @Sendable (Int) async throws -> Void
    private var onHistorySynced: (@Sendable (Int) async -> Void)?

    private var periodicTask: Task<Void, Never>?
    private var periodicTaskToken: UUID?
    private var inFlightSyncTask: Task<Int, Error>?
    private var inFlightSyncToken: UUID?
    private var syncWaiters: [UUID: CheckedContinuation<Int, any Error>] = [:]
    private var lastSyncAt: Int?
    private var lastSyncedCount: Int = 0
    private var lastError: String?

    public init(
        store: any DatabaseStore,
        pageLoader: any HistoryPageLoading,
        clock: any ClockProviding = SystemClock(),
        pollIntervalSec: Int = ConfigConstants.historySyncIntervalSec,
        onHistorySynced: (@Sendable (Int) async -> Void)? = nil
    ) {
        self.store = store
        self.pageLoader = pageLoader
        self.clock = clock
        self.parser = YouTubeInitialDataParser()
        self.pollIntervalSec = max(1, pollIntervalSec)
        self.sleepInterval = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
        self.onHistorySynced = onHistorySynced
    }

    public func setOnHistorySynced(_ handler: (@Sendable (Int) async -> Void)?) {
        self.onHistorySynced = handler
    }

    internal init(
        store: any DatabaseStore,
        pageLoader: any HistoryPageLoading,
        clock: any ClockProviding = SystemClock(),
        pollIntervalSec: Int = ConfigConstants.historySyncIntervalSec,
        parser: YouTubeInitialDataParser = YouTubeInitialDataParser(),
        sleepInterval: @escaping @Sendable (Int) async throws -> Void
    ) {
        self.store = store
        self.pageLoader = pageLoader
        self.clock = clock
        self.parser = parser
        self.pollIntervalSec = max(1, pollIntervalSec)
        self.sleepInterval = sleepInterval
    }

    deinit {
        periodicTask?.cancel()
        inFlightSyncTask?.cancel()
    }

    /// Performs a single immediate sync of YouTube's `/feed/history` into `watch_history`.
    /// Concurrent callers are coalesced onto a single in-flight scrape & persistence task.
    /// Returns the number of deduplicated history entries synced and persisted.
    @discardableResult
    public func syncWatchHistoryNow() async throws -> Int {
        try await syncWatchHistoryNow(allowWhilePaused: false)
    }

    @discardableResult
    public func syncWatchHistoryNow(allowWhilePaused: Bool) async throws -> Int {
        try Task.checkCancellation()

        if !allowWhilePaused {
            let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
            guard settings.recordWatchHistory else {
                return 0
            }
        }

        let token: UUID
        if let existingToken = inFlightSyncToken, inFlightSyncTask != nil {
            token = existingToken
        } else {
            let newToken = UUID()
            inFlightSyncToken = newToken
            let newTask = Task<Int, Error> {
                do {
                    let count = try await self.performSyncWatchHistoryNow(
                        allowWhilePaused: allowWhilePaused
                    )
                    self.completeSyncWaiters(token: newToken, result: .success(count))
                    return count
                } catch {
                    self.completeSyncWaiters(token: newToken, result: .failure(error))
                    throw error
                }
            }
            inFlightSyncTask = newTask
            token = newToken
        }

        let waiterId = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if inFlightSyncToken == token && syncWaiters.isEmpty {
                        let task = inFlightSyncTask
                        inFlightSyncTask = nil
                        inFlightSyncToken = nil
                        task?.cancel()
                    }
                    return
                }
                guard inFlightSyncToken == token, inFlightSyncTask != nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                syncWaiters[waiterId] = continuation
            }
        } onCancel: {
            Task {
                await self.cancelSyncWaiter(waiterId: waiterId, token: token)
            }
        }
    }

    private func performSyncWatchHistoryNow(
        allowWhilePaused: Bool
    ) async throws -> Int {
        do {
            try Task.checkCancellation()
            if !allowWhilePaused {
                let preSettings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
                guard preSettings.recordWatchHistory else {
                    return 0
                }
            }

            let payload = try await pageLoader.loadHistoryPageHTML()
            try Task.checkCancellation()

            // Re-check `recordWatchHistory` after async page load so toggling off mid-scrape
            // never persists scraped YouTube history into SQLite.
            if !allowWhilePaused {
                let postSettings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
                guard postSettings.recordWatchHistory else {
                    return 0
                }
            }

            let syncedAt = clock.nowUnix
            let parsedItems = try parser.parseHistoryItems(from: payload, syncedAt: syncedAt)

            let existingHistoryRows = try await store.fetchAllWatchHistory()
            let existingHistoryByVideoId = Dictionary(
                uniqueKeysWithValues: existingHistoryRows.map { ($0.videoId, $0) }
            )
            let pausedIgnoredVideoIds = await PausedWatchHistoryRegistry.loadSet(from: store)

            var mergedBatch: [WatchHistoryEntry] = []
            mergedBatch.reserveCapacity(parsedItems.count)
            var changedBatch: [WatchHistoryEntry] = []
            changedBatch.reserveCapacity(parsedItems.count)

            for item in parsedItems {
                try Task.checkCancellation()
                // Unconditionally skip videos played while "Don't Record Watch History" was active
                // even if an earlier partial or allowReplay row already existed.
                if pausedIgnoredVideoIds.contains(item.entry.videoId) {
                    continue
                }
                let existing = existingHistoryByVideoId[item.entry.videoId]
                let merged = Self.merge(incoming: item.entry, existing: existing)
                mergedBatch.append(merged)
                if existing == nil
                    || merged.percentWatched != existing?.percentWatched
                    || merged.progressSec != existing?.progressSec
                    || merged.source != existing?.source
                {
                    changedBatch.append(merged)
                }
            }

            if !changedBatch.isEmpty {
                try await store.upsertWatchHistoryBatch(changedBatch)
            }

            // Non-destructively cache titles & creators scraped from /feed/history (0 API quota)
            // with `rawDurationSec: 0` (matching GoogleTakeoutImporter) so YouTubeDataAPIClient
            // enrichment and channel medianViews are never poisoned by unenriched history stubs.
            let itemsWithTitles = parsedItems.filter {
                ($0.title?.isEmpty == false) && !pausedIgnoredVideoIds.contains($0.entry.videoId)
            }
            if !itemsWithTitles.isEmpty {
                let candidateIds = Array(Set(itemsWithTitles.map(\.entry.videoId)))
                let existingVideos = try await store.fetchVideos(ids: candidateIds)
                var knownVideoIds = Set(existingVideos.map(\.videoId))

                var channelsToInsert: [Channel] = []
                var queuedChannelIds: Set<String> = []
                var videosToInsert: [Video] = []

                for item in itemsWithTitles {
                    guard !knownVideoIds.contains(item.entry.videoId) else { continue }
                    guard let title = item.title, !title.isEmpty else { continue }
                    knownVideoIds.insert(item.entry.videoId)

                    let chTitle: String
                    if let rawChannelTitle = item.channelTitle, !rawChannelTitle.isEmpty {
                        chTitle = rawChannelTitle
                    } else {
                        chTitle = "YouTube Creator"
                    }
                    let chId: String
                    if let rawChannelId = item.channelId, !rawChannelId.isEmpty {
                        chId = rawChannelId
                    } else {
                        chId = "history-ch-\(Self.slugify(chTitle))"
                    }

                    if queuedChannelIds.insert(chId).inserted {
                        channelsToInsert.append(
                            Channel(channelId: chId, title: chTitle, isSubscribed: false)
                        )
                    }
                    videosToInsert.append(
                        Video(
                            videoId: item.entry.videoId,
                            channelId: chId,
                            title: title,
                            publishedAt: syncedAt,
                            rawDurationSec: 0,
                            effectiveDurationSec: 0,
                            fetchedAt: syncedAt
                        )
                    )
                }

                if !channelsToInsert.isEmpty {
                    try await store.insertChannelsIfAbsent(channelsToInsert)
                }
                if !videosToInsert.isEmpty {
                    try await store.insertVideosIfAbsent(videosToInsert)
                }
            }

            lastSyncAt = syncedAt
            lastSyncedCount = mergedBatch.count
            lastError = nil
            if let onHistorySynced, !changedBatch.isEmpty {
                await onHistorySynced(changedBatch.count)
            }
            return mergedBatch.count
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Starts periodic background watch-history synchronization, running an immediate sync
    /// on start and repeating every `pollIntervalSec` seconds until `stopPeriodicSync()` is called.
    public func startPeriodicSync() {
        guard periodicTask == nil else { return }

        let token = UUID()
        periodicTaskToken = token
        let interval = pollIntervalSec
        let sleepFn = sleepInterval

        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                // Scope strong `self` strictly to the sync step so deinit is never blocked across sleep.
                let shouldContinue: Bool = await {
                    guard let service = self else { return false }
                    if await service.shouldRunPeriodicSync() {
                        do {
                            _ = try await service.syncWatchHistoryNow()
                        } catch is CancellationError {
                            return false
                        } catch {
                            // syncWatchHistoryNow() already recorded lastError; keep polling.
                        }
                    }
                    return true
                }()

                guard shouldContinue, !Task.isCancelled else { break }
                do {
                    try await sleepFn(interval)
                } catch {
                    break
                }
            }
            await self?.clearPeriodicTaskIfMatching(token)
        }
    }

    /// Stops periodic background synchronization and cancels any sleeping poll loop.
    public func stopPeriodicSync() {
        periodicTaskToken = nil
        periodicTask?.cancel()
        periodicTask = nil
    }

    /// Returns the current operational status snapshot of this sync service.
    public func status() -> HistorySyncStatus {
        let running = periodicTask != nil && !(periodicTask?.isCancelled ?? true)
        return HistorySyncStatus(
            isRunning: running,
            lastSyncAt: lastSyncAt,
            lastSyncedCount: lastSyncedCount,
            lastError: lastError
        )
    }

    // MARK: - Internal Helpers

    private func shouldRunPeriodicSync() async -> Bool {
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        return settings.recordWatchHistory
    }

    private func clearPeriodicTaskIfMatching(_ token: UUID) {
        if periodicTaskToken == token {
            periodicTaskToken = nil
            periodicTask = nil
        }
    }

    private func completeSyncWaiters(token: UUID, result: Result<Int, any Error>) {
        guard inFlightSyncToken == token else { return }
        inFlightSyncTask = nil
        inFlightSyncToken = nil
        let waiters = Array(syncWaiters.values)
        syncWaiters.removeAll()
        for continuation in waiters {
            continuation.resume(with: result)
        }
    }

    private func cancelSyncWaiter(waiterId: UUID, token: UUID) {
        guard inFlightSyncToken == token else { return }
        if let continuation = syncWaiters.removeValue(forKey: waiterId) {
            continuation.resume(throwing: CancellationError())
        }
        if syncWaiters.isEmpty {
            let task = inFlightSyncTask
            inFlightSyncTask = nil
            inFlightSyncToken = nil
            task?.cancel()
        }
    }

    private static func slugify(_ text: String) -> String {
        let lower = text.lowercased()
        let allowed = lower.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsed = String(allowed).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "unknown" : String(collapsed.prefix(48))
    }

    /// Merges an incoming `/feed/history` entry with an existing `watch_history` row:
    /// - Always preserves `allowReplay == true`
    /// - Never downgrades `percentWatched` or `progressSec`
    /// - Preserves `.manual` source unconditionally
    /// - Preserves `.local` source when local progress is higher than or equal to incoming progress
    /// - Otherwise records `.ytHistorySync`
    internal static func merge(
        incoming: WatchHistoryEntry,
        existing: WatchHistoryEntry?
    ) -> WatchHistoryEntry {
        guard let existing else {
            return incoming
        }

        let mergedAllowReplay = existing.allowReplay || incoming.allowReplay
        let mergedPercent = max(existing.percentWatched, incoming.percentWatched)
        let mergedProgressSec = max(existing.progressSec, incoming.progressSec)
        let incomingImprovedProgress =
            incoming.percentWatched > existing.percentWatched ||
            incoming.progressSec > existing.progressSec

        let mergedSource: WatchHistorySource
        switch existing.source {
        case .manual:
            mergedSource = .manual
        case .local:
            let localIsHigherOrEqual =
                existing.percentWatched > incoming.percentWatched ||
                (existing.percentWatched == incoming.percentWatched && existing.progressSec >= incoming.progressSec)
            mergedSource = localIsHigherOrEqual ? .local : .ytHistorySync
        case .ytHistorySync, .takeout, .tvos:
            mergedSource = .ytHistorySync
        }

        let mergedWatchedAt: Int
        if incomingImprovedProgress || (existing.source == .takeout && mergedSource == .ytHistorySync) {
            mergedWatchedAt = max(existing.watchedAt, incoming.watchedAt)
        } else {
            mergedWatchedAt = existing.watchedAt
        }

        return WatchHistoryEntry(
            videoId: incoming.videoId,
            watchedAt: mergedWatchedAt,
            progressSec: mergedProgressSec,
            percentWatched: mergedPercent,
            allowReplay: mergedAllowReplay,
            source: mergedSource
        )
    }
}
