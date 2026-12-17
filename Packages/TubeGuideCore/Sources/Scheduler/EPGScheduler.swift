import Foundation
import TubeGuideDomain

/// Deterministic EPG Curation, Rolling 24-Hour Slot Packing, and Instant Mid-Stream Repair Engine.
///
/// Implements Section 5 (7 hard candidate filters, `p_sub` pool split, dual-percentile view &
/// composite scoring, 2-slot creator cooldown, SponsorBlock-adjusted effective duration packing)
/// and Section 7.3 (mid-stream Skip, Dismiss, Hide Creator from Theme, Block Channel Globally,
/// Undo restoration, and Unplayable Video auto-replacement).
public actor EPGScheduler: EPGScheduling {
    public static let localSnoozedVideosSettingKey = "tubeguide_local_video_snoozes"
    public static let thirtyDaysSec: Int = 30 * 86_400
    /// In-memory session cooldown for `.once` skips so consecutive skips advance cleanly
    /// through distinct videos instead of ping-ponging between the top two candidates.
    public static let onceSkipCooldownSec: Int = 6 * 3600
    private static let maxUndoRecords: Int = 64

    private struct UndoRecord: Sendable {
        let expiresAt: Int
        let didMutateSlots: Bool
        let didDismissVideo: Bool
        let previousDismissedState: Bool
        let didWriteWatchHistory: Bool
        let previousWatchHistory: WatchHistoryEntry?
        let didWriteSnooze: Bool
        let previousSnoozeUntil: Int?
        let didWriteSessionSkip: Bool
        let previousSessionSkipUntil: Int?
        let didAddThemeExclusion: Bool
        let wasChannelPreviouslyBlocked: Bool

        init(
            expiresAt: Int,
            didMutateSlots: Bool,
            didDismissVideo: Bool = false,
            previousDismissedState: Bool = false,
            didWriteWatchHistory: Bool = false,
            previousWatchHistory: WatchHistoryEntry? = nil,
            didWriteSnooze: Bool = false,
            previousSnoozeUntil: Int? = nil,
            didWriteSessionSkip: Bool = false,
            previousSessionSkipUntil: Int? = nil,
            didAddThemeExclusion: Bool = false,
            wasChannelPreviouslyBlocked: Bool = false
        ) {
            self.expiresAt = expiresAt
            self.didMutateSlots = didMutateSlots
            self.didDismissVideo = didDismissVideo
            self.previousDismissedState = previousDismissedState
            self.didWriteWatchHistory = didWriteWatchHistory
            self.previousWatchHistory = previousWatchHistory
            self.didWriteSnooze = didWriteSnooze
            self.previousSnoozeUntil = previousSnoozeUntil
            self.didWriteSessionSkip = didWriteSessionSkip
            self.previousSessionSkipUntil = previousSessionSkipUntil
            self.didAddThemeExclusion = didAddThemeExclusion
            self.wasChannelPreviouslyBlocked = wasChannelPreviouslyBlocked
        }
    }

    private struct SharedScheduleSnapshot: Sendable {
        let settings: CurationSettings
        let allVideos: [Video]
        let videosById: [String: Video]
        let channelsById: [String: Channel]
        let watchHistoryByVideoId: [String: WatchHistoryEntry]
        let activeSnoozedVideoIds: Set<String>
    }

    private struct ThemeRepairTarget: Sendable {
        let theme: Theme
        let deleteFrom: Int
        let packStart: Int
        let preservedSlots: [EPGSlot]
        let startingSlotIndex: Int
    }

    private let store: any DatabaseStore
    private let segmentProvider: any SegmentProviding
    private let prefetchSponsorBlockOnSchedule: Bool
    private let candidateFilter: CandidateFilter
    private let scorer: CompositeScorer

    // FIFO async serialization gate preventing Swift 6 actor reentrancy across await points.
    private var isOperationActive: Bool = false
    private var pendingOperationWaiters: [CheckedContinuation<Void, Never>] = []

    // Bounded, expiry-pruned undo state & deduplication.
    private var undoRecords: [UUID: UndoRecord] = [:]
    private var undoRecordOrder: [UUID] = []
    private var appliedUndoActionIds: Set<UUID> = []
    private var appliedUndoActionOrder: [UUID] = []

    // Short-term in-memory cooldown for `.once` skips (cleared/restored on Undo).
    private var sessionSkippedUntilByVideoId: [String: Int] = [:]

    internal var storedUndoRecordCountForTesting: Int {
        undoRecords.count
    }

    public init(
        store: any DatabaseStore,
        segmentProvider: any SegmentProviding,
        prefetchSponsorBlockOnSchedule: Bool = true
    ) {
        self.store = store
        self.segmentProvider = segmentProvider
        self.prefetchSponsorBlockOnSchedule = prefetchSponsorBlockOnSchedule
        self.candidateFilter = CandidateFilter()
        self.scorer = CompositeScorer()
    }

    // MARK: - Actor Reentrancy Serialization Gate

    private func acquireMutationGate() async {
        if isOperationActive {
            await withCheckedContinuation { continuation in
                pendingOperationWaiters.append(continuation)
            }
        }
        isOperationActive = true
    }

    private func releaseMutationGate() {
        if !pendingOperationWaiters.isEmpty {
            let next = pendingOperationWaiters.removeFirst()
            next.resume()
        } else {
            isOperationActive = false
        }
    }

    // MARK: - Rolling Horizon & Rebuild

    public func ensureRollingSchedule(now: Int) async throws {
        try await ensureRollingSchedule(now: now, preservingActiveVideo: nil)
    }

    /// Ensures every active theme has a full 24-hour rolling horizon AND immediately evicts any
    /// upcoming slots that have become watched, dismissed, snoozed, or blocked—while optionally
    /// keeping the currently playing `(themeId, videoId)` slot and preceding eligible slots undisturbed.
    public func ensureRollingSchedule(
        now: Int,
        preservingActiveVideo: (themeId: String, videoId: String)?
    ) async throws {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        let pastCutoff = now - ConfigConstants.epgPastHorizonSec
        try await store.deleteSlotsBefore(timestamp: pastCutoff)

        let activeThemes = try await store.fetchActiveThemes()
        guard !activeThemes.isEmpty else { return }

        let shared = try await loadSharedSnapshot(now: now)
        let dedupWindowSec = ConfigConstants.scheduleDedupHours * 3600
        let allDedupSlots = try await store.fetchAllSlots(
            from: now - dedupWindowSec,
            to: now + dedupWindowSec
        )
        let dedupSlotsByTheme = Dictionary(grouping: allDedupSlots, by: \.themeId)
        var dedupCountsByVideoId: [String: Int] = [:]
        dedupCountsByVideoId.reserveCapacity(allDedupSlots.count)
        for slot in allDedupSlots {
            dedupCountsByVideoId[slot.videoId, default: 0] += 1
        }

        let horizonEnd = now + ConfigConstants.epgFutureHorizonSec

        for theme in activeThemes {
            let existingSlots = try await store.fetchSlots(
                forTheme: theme.themeId,
                from: Int.min,
                to: Int.max
            )

            // Evict any upcoming slots that have since become watched, dismissed, snoozed,
            // unavailable, or belong to a blocked/excluded channel—preserving any active slot
            // and all eligible slots preceding the first ineligible slot.
            let excludedChannelIds = try await store.fetchExcludedChannelIds(forTheme: theme.themeId)
            let upcomingSlots = existingSlots.filter { $0.endTime > now }

            let preservedActiveSlot: EPGSlot? = {
                guard let preserving = preservingActiveVideo,
                      preserving.themeId == theme.themeId else {
                    return nil
                }
                return upcomingSlots.first { $0.videoId == preserving.videoId }
            }()

            let firstIneligible = upcomingSlots.first { slot in
                if let preservedActiveSlot,
                   slot.videoId == preservedActiveSlot.videoId,
                   slot.startTime == preservedActiveSlot.startTime {
                    return false
                }
                return isSlotIneligible(
                    slot,
                    shared: shared,
                    excludedChannelIds: excludedChannelIds
                )
            }

            if let firstIneligible {
                let deleteFrom: Int
                if let preservedActiveSlot, firstIneligible.startTime < preservedActiveSlot.endTime {
                    deleteFrom = preservedActiveSlot.endTime
                } else {
                    deleteFrom = firstIneligible.startTime
                }
                let packStart = max(deleteFrom, now)
                let preserved = existingSlots.filter { $0.startTime < deleteFrom }
                let recentChannelIds = trailingChannelIds(
                    from: preserved,
                    videosById: shared.videosById
                )

                // Reference-counted dedup: release only the exact slots being replaced on this theme.
                for removedSlot in (dedupSlotsByTheme[theme.themeId] ?? []) where removedSlot.startTime >= deleteFrom {
                    if let count = dedupCountsByVideoId[removedSlot.videoId] {
                        if count <= 1 {
                            dedupCountsByVideoId.removeValue(forKey: removedSlot.videoId)
                        } else {
                            dedupCountsByVideoId[removedSlot.videoId] = count - 1
                        }
                    }
                }

                let extraExcluded: Set<String> = preservedActiveSlot.map { [$0.videoId] } ?? []
                let rebuiltSlots = try await packSlots(
                    for: theme,
                    shared: shared,
                    scheduledVideoIds: Set(dedupCountsByVideoId.keys),
                    extraExcludedVideoIds: extraExcluded,
                    recentChannelIds: recentChannelIds,
                    packStart: packStart,
                    horizonEnd: horizonEnd,
                    now: now,
                    startingSlotIndex: packStart > now ? preserved.count : 0
                )
                try await store.replaceSlots(
                    forTheme: theme.themeId,
                    fromStartTime: deleteFrom,
                    with: rebuiltSlots
                )
                for slot in rebuiltSlots {
                    dedupCountsByVideoId[slot.videoId, default: 0] += 1
                }
                continue
            }

            if let lastEnd = existingSlots.last?.endTime, lastEnd >= horizonEnd {
                continue
            }

            let packStart = max(existingSlots.last?.endTime ?? now, now)
            let recentChannelIds = trailingChannelIds(
                from: existingSlots,
                videosById: shared.videosById
            )

            let newSlots = try await packSlots(
                for: theme,
                shared: shared,
                scheduledVideoIds: Set(dedupCountsByVideoId.keys),
                extraExcludedVideoIds: [],
                recentChannelIds: recentChannelIds,
                packStart: packStart,
                horizonEnd: horizonEnd,
                now: now,
                startingSlotIndex: existingSlots.count
            )

            if !newSlots.isEmpty {
                try await store.replaceSlots(
                    forTheme: theme.themeId,
                    fromStartTime: packStart,
                    with: newSlots
                )
                for slot in newSlots {
                    dedupCountsByVideoId[slot.videoId, default: 0] += 1
                }
            }
        }
    }

    public func rebuildSchedule(now: Int) async throws {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        let pastCutoff = now - ConfigConstants.epgPastHorizonSec
        try await store.deleteSlotsBefore(timestamp: pastCutoff)

        let activeThemes = try await store.fetchActiveThemes()
        guard !activeThemes.isEmpty else { return }

        let shared = try await loadSharedSnapshot(now: now)
        var targets: [ThemeRepairTarget] = []
        targets.reserveCapacity(activeThemes.count)

        for theme in activeThemes {
            let existingSlots = try await store.fetchSlots(
                forTheme: theme.themeId,
                from: Int.min,
                to: Int.max
            )
            let replaced = existingSlots.filter { $0.endTime > now }
            let deleteFrom = replaced.map(\.startTime).min() ?? now
            let preserved = existingSlots.filter { $0.endTime <= now }
            targets.append(
                ThemeRepairTarget(
                    theme: theme,
                    deleteFrom: deleteFrom,
                    packStart: now,
                    preservedSlots: preserved,
                    startingSlotIndex: 0
                )
            )
        }

        try await executeRepairTargets(
            targets,
            shared: shared,
            extraExcludedVideoIds: [],
            now: now
        )
    }

    public func rebuildSchedule(forTheme themeId: String, now: Int) async throws {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let pastCutoff = now - ConfigConstants.epgPastHorizonSec
        try await store.deleteSlotsBefore(timestamp: pastCutoff)

        let existingSlots = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        )
        let replaced = existingSlots.filter { $0.endTime > now }
        let deleteFrom = replaced.map(\.startTime).min() ?? now

        guard theme.isActive else {
            try await store.replaceSlots(forTheme: themeId, fromStartTime: deleteFrom, with: [])
            return
        }

        let preserved = existingSlots.filter { $0.endTime <= now }
        let shared = try await loadSharedSnapshot(now: now)
        let target = ThemeRepairTarget(
            theme: theme,
            deleteFrom: deleteFrom,
            packStart: now,
            preservedSlots: preserved,
            startingSlotIndex: 0
        )

        try await executeRepairTargets(
            [target],
            shared: shared,
            extraExcludedVideoIds: [],
            now: now
        )
    }

    // MARK: - Mid-Stream Curation & Instant Repair (Section 7.3)

    public func skipCurrentVideo(
        themeId: String,
        videoId: String,
        watchedSec: Int,
        now: Int
    ) async throws -> CurationUndoAction {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let snapshot = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        )
        let priorVideo = try await store.fetchVideo(id: videoId)
        let priorWatchHistory = try await store.fetchWatchHistory(videoId: videoId)
        let expiresAt = now + ConfigConstants.curationActionUndoWindowSec

        let undoRecord: UndoRecord
        if watchedSec < ConfigConstants.quickSkipDismissThresholdSec {
            try await store.setVideoDismissed(videoId: videoId, isDismissed: true)
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                didDismissVideo: true,
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteWatchHistory: false,
                previousWatchHistory: priorWatchHistory
            )
        } else {
            let entry = WatchHistoryEntry(
                videoId: videoId,
                watchedAt: now,
                progressSec: watchedSec,
                percentWatched: 100,
                allowReplay: false,
                source: .local
            )
            try await store.upsertWatchHistory(entry)
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                didDismissVideo: false,
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteWatchHistory: true,
                previousWatchHistory: priorWatchHistory
            )
        }

        try await repairThemeForSkippedVideo(
            theme: theme,
            existingSlots: snapshot,
            videoId: videoId,
            now: now
        )

        let label = priorVideo.map { "Skipped \"\($0.title)\"" } ?? "Skipped video"
        let action = CurationUndoAction(
            kind: .skipVideo,
            message: label,
            themeId: themeId,
            channelId: priorVideo?.channelId,
            videoId: videoId,
            previousSlotsSnapshot: snapshot,
            createdAt: now,
            expiresAt: expiresAt
        )
        storeUndoRecord(undoRecord, for: action.id, now: now)
        return action
    }

    /// TubeGuide-only playback skip with explicit duration scope (`.once`, `.thirtyDays`, or `.forever`).
    /// Never writes to YouTube; affects only local TubeGuide scheduling.
    public func skipCurrentVideo(
        themeId: String,
        videoId: String,
        scope: VideoSkipScope,
        now: Int
    ) async throws -> CurationUndoAction {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let snapshot = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        )
        let priorVideo = try await store.fetchVideo(id: videoId)
        let titleSuffix = priorVideo.map { "\"\($0.title)\"" } ?? "video"
        let expiresAt = now + ConfigConstants.curationActionUndoWindowSec

        let undoRecord: UndoRecord
        let message: String
        switch scope {
        case .once:
            // Apply a short-term in-memory cooldown (6h) without marking watched or dismissing
            // so consecutive `.once` skips advance through distinct videos without ping-ponging.
            pruneExpiredSessionSkips(now: now)
            let previousSessionSkipUntil = sessionSkippedUntilByVideoId[videoId]
            sessionSkippedUntilByVideoId[videoId] = now + Self.onceSkipCooldownSec
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteSessionSkip: true,
                previousSessionSkipUntil: previousSessionSkipUntil
            )
            message = "Skipped \(titleSuffix) for now"

        case .thirtyDays:
            var snoozes = try await loadSnoozedVideosMap()
            let previousExpiry = snoozes[videoId]
            snoozes[videoId] = now + Self.thirtyDaysSec
            try await saveSnoozedVideosMap(snoozes, now: now)
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteSnooze: true,
                previousSnoozeUntil: previousExpiry
            )
            message = "Skipped \(titleSuffix) for 30 days in TubeGuide"

        case .forever:
            try await store.setVideoDismissed(videoId: videoId, isDismissed: true)
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                didDismissVideo: true,
                previousDismissedState: priorVideo?.isDismissed ?? false
            )
            message = "Skipped \(titleSuffix) forever in TubeGuide"
        }

        try await repairThemeForSkippedVideo(
            theme: theme,
            existingSlots: snapshot,
            videoId: videoId,
            now: now
        )

        let action = CurationUndoAction(
            kind: .skipVideo,
            message: message,
            themeId: themeId,
            channelId: priorVideo?.channelId,
            videoId: videoId,
            previousSlotsSnapshot: snapshot,
            createdAt: now,
            expiresAt: expiresAt
        )
        storeUndoRecord(undoRecord, for: action.id, now: now)
        return action
    }

    public func dismissVideo(
        themeId: String,
        videoId: String,
        now: Int
    ) async throws -> CurationUndoAction {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let snapshot = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        )
        let priorVideo = try await store.fetchVideo(id: videoId)
        let expiresAt = now + ConfigConstants.curationActionUndoWindowSec

        try await store.setVideoDismissed(videoId: videoId, isDismissed: true)

        try await repairThemeForSkippedVideo(
            theme: theme,
            existingSlots: snapshot,
            videoId: videoId,
            now: now
        )

        let label = priorVideo.map { "Dismissed \"\($0.title)\"" } ?? "Dismissed video"
        let action = CurationUndoAction(
            kind: .dismissVideo,
            message: label,
            themeId: themeId,
            channelId: priorVideo?.channelId,
            videoId: videoId,
            previousSlotsSnapshot: snapshot,
            createdAt: now,
            expiresAt: expiresAt
        )
        storeUndoRecord(
            UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                didDismissVideo: true,
                previousDismissedState: priorVideo?.isDismissed ?? false
            ),
            for: action.id,
            now: now
        )
        return action
    }

    public func hideCreatorFromTheme(
        themeId: String,
        channelId: String,
        currentVideoId: String?,
        now: Int
    ) async throws -> CurationUndoAction {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let snapshot = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        )
        let channel = try await store.fetchChannel(id: channelId)
        let previouslyExcluded = try await store.fetchExcludedChannelIds(forTheme: themeId)
        let didAddExclusion = !previouslyExcluded.contains(channelId)

        try await store.excludeChannel(channelId, fromTheme: themeId, excludedAt: now)

        let shared = try await loadSharedSnapshot(now: now)
        let affectedCurrentVideoId = resolveAffectedCurrentVideoId(
            currentVideoId,
            channelId: channelId,
            videosById: shared.videosById
        )

        let orderedSnapshot = snapshot.sorted { $0.startTime < $1.startTime }
        let firstAffected = orderedSnapshot.first { slot in
            guard slot.endTime > now else { return false }
            if shared.videosById[slot.videoId]?.channelId == channelId {
                return true
            }
            if let affectedCurrentVideoId, slot.videoId == affectedCurrentVideoId {
                return true
            }
            return false
        }

        let didMutateSlots: Bool
        if let firstAffected {
            let deleteFrom = firstAffected.startTime
            let preserved = orderedSnapshot.filter { $0.startTime < deleteFrom }
            let packStart = deleteFrom > now
                ? max(now, max(deleteFrom, preserved.last?.endTime ?? deleteFrom))
                : now
            let target = ThemeRepairTarget(
                theme: theme,
                deleteFrom: deleteFrom,
                packStart: packStart,
                preservedSlots: preserved,
                startingSlotIndex: packStart > now ? preserved.filter { $0.endTime > now }.count : 0
            )
            let extraExcluded: Set<String> = affectedCurrentVideoId.map { [$0] } ?? []
            try await executeRepairTargets(
                [target],
                shared: shared,
                extraExcludedVideoIds: extraExcluded,
                extraExcludedChannelIds: [channelId],
                now: now
            )
            didMutateSlots = true
        } else if let affectedCurrentVideoId {
            // If no matching slot was found in the snapshot (e.g., empty/stale schedule),
            // repair immediately from `now` when the active video belongs to this channel.
            try await repairThemeImmediatelyFromNow(
                theme: theme,
                existingSlots: orderedSnapshot,
                extraExcludedVideoIds: [affectedCurrentVideoId],
                extraExcludedChannelIds: [channelId],
                now: now
            )
            didMutateSlots = true
        } else {
            didMutateSlots = false
        }

        let creatorName = channel?.title ?? channelId
        let expiresAt = now + ConfigConstants.curationActionUndoWindowSec
        let action = CurationUndoAction(
            kind: .hideCreatorFromTheme,
            message: "Hidden \(creatorName) from \(theme.name)",
            themeId: themeId,
            channelId: channelId,
            videoId: affectedCurrentVideoId,
            previousSlotsSnapshot: didMutateSlots ? snapshot : [],
            createdAt: now,
            expiresAt: expiresAt
        )
        storeUndoRecord(
            UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: didMutateSlots,
                didAddThemeExclusion: didAddExclusion
            ),
            for: action.id,
            now: now
        )
        return action
    }

    public func blockChannelGlobally(
        channelId: String,
        activeThemeId: String?,
        currentVideoId: String?,
        now: Int
    ) async throws -> CurationUndoAction {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        let channel = try await store.fetchChannel(id: channelId)
        let wasPreviouslyBlocked = channel?.isBlocked ?? false
        let allThemes = try await store.fetchAllThemes()

        try await store.setChannelBlocked(channelId: channelId, isBlocked: true)

        let shared = try await loadSharedSnapshot(now: now)
        let affectedCurrentVideoId = resolveAffectedCurrentVideoId(
            currentVideoId,
            channelId: channelId,
            videosById: shared.videosById
        )

        var previousSlotsSnapshot: [EPGSlot] = []
        var targets: [ThemeRepairTarget] = []

        for theme in allThemes {
            let existingSlots = try await store.fetchSlots(
                forTheme: theme.themeId,
                from: Int.min,
                to: Int.max
            ).sorted { $0.startTime < $1.startTime }

            let firstAffected = existingSlots.first { slot in
                guard slot.endTime > now else { return false }
                if shared.videosById[slot.videoId]?.channelId == channelId {
                    return true
                }
                if theme.themeId == activeThemeId,
                   let affectedCurrentVideoId,
                   slot.videoId == affectedCurrentVideoId {
                    return true
                }
                return false
            }

            let mustRepairActiveFromNow = theme.themeId == activeThemeId && affectedCurrentVideoId != nil

            if mustRepairActiveFromNow {
                let replaced = existingSlots.filter { $0.endTime > now }
                let earliestStart = [firstAffected?.startTime, replaced.map { $0.startTime }.min()]
                    .compactMap { $0 }
                    .min() ?? now
                let preserved = existingSlots.filter { $0.startTime < earliestStart }
                previousSlotsSnapshot.append(contentsOf: existingSlots)
                targets.append(
                    ThemeRepairTarget(
                        theme: theme,
                        deleteFrom: earliestStart,
                        packStart: now,
                        preservedSlots: preserved,
                        startingSlotIndex: 0
                    )
                )
            } else if let firstAffected {
                previousSlotsSnapshot.append(contentsOf: existingSlots)
                let deleteFrom = firstAffected.startTime
                let preserved = existingSlots.filter { $0.startTime < deleteFrom }
                let packStart = deleteFrom > now
                    ? max(now, max(deleteFrom, preserved.last?.endTime ?? deleteFrom))
                    : now
                targets.append(
                    ThemeRepairTarget(
                        theme: theme,
                        deleteFrom: deleteFrom,
                        packStart: packStart,
                        preservedSlots: preserved,
                        startingSlotIndex: packStart > now ? preserved.filter { $0.endTime > now }.count : 0
                    )
                )
            }
        }

        let didMutateSlots = !targets.isEmpty
        if didMutateSlots {
            let extraExcluded: Set<String> = affectedCurrentVideoId.map { [$0] } ?? []
            try await executeRepairTargets(
                targets,
                shared: shared,
                extraExcludedVideoIds: extraExcluded,
                extraExcludedChannelIds: [channelId],
                now: now
            )
        }

        let creatorName = channel?.title ?? channelId
        let expiresAt = now + ConfigConstants.curationActionUndoWindowSec
        let action = CurationUndoAction(
            kind: .blockChannelGlobally,
            message: "Blocked \(creatorName) across all channels",
            themeId: activeThemeId,
            channelId: channelId,
            videoId: affectedCurrentVideoId,
            previousSlotsSnapshot: previousSlotsSnapshot,
            createdAt: now,
            expiresAt: expiresAt
        )
        storeUndoRecord(
            UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: didMutateSlots,
                wasChannelPreviouslyBlocked: wasPreviouslyBlocked
            ),
            for: action.id,
            now: now
        )
        return action
    }

    public func undoCurationAction(_ action: CurationUndoAction, now: Int) async throws {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        pruneExpiredUndoRecords(now: now)

        // Enforce undo window expiry and reject duplicate/replayed undo invocations.
        guard now < action.expiresAt else {
            removeUndoRecord(for: action.id)
            return
        }
        guard !appliedUndoActionIds.contains(action.id) else {
            return
        }

        let record = removeUndoRecord(for: action.id)

        switch action.kind {
        case .skipVideo:
            if let record {
                if let videoId = action.videoId {
                    if record.didDismissVideo {
                        try await store.setVideoDismissed(
                            videoId: videoId,
                            isDismissed: record.previousDismissedState
                        )
                    }
                    if record.didWriteWatchHistory {
                        if let previousEntry = record.previousWatchHistory {
                            try await store.upsertWatchHistory(previousEntry)
                        } else {
                            try await store.deleteWatchHistory(videoId: videoId)
                        }
                    }
                    if record.didWriteSnooze {
                        var snoozes = try await loadSnoozedVideosMap()
                        if let priorExpiry = record.previousSnoozeUntil {
                            snoozes[videoId] = priorExpiry
                        } else {
                            snoozes.removeValue(forKey: videoId)
                        }
                        try await saveSnoozedVideosMap(snoozes, now: now)
                    }
                    if record.didWriteSessionSkip {
                        if let priorExpiry = record.previousSessionSkipUntil {
                            sessionSkippedUntilByVideoId[videoId] = priorExpiry
                        } else {
                            sessionSkippedUntilByVideoId.removeValue(forKey: videoId)
                        }
                    }
                }
            } else if let videoId = action.videoId {
                // Stateless fallback (e.g., fresh EPGScheduler instance): clear any local session
                // cooldown only, and never destructively wipe pre-existing watch history,
                // unrelated 30-day snoozes, or dismissal state without an exact undo delta.
                sessionSkippedUntilByVideoId.removeValue(forKey: videoId)
            }

        case .dismissVideo:
            if let videoId = action.videoId {
                let targetDismissed = record?.previousDismissedState ?? false
                try await store.setVideoDismissed(videoId: videoId, isDismissed: targetDismissed)
            }

        case .hideCreatorFromTheme:
            if let themeId = action.themeId, let channelId = action.channelId {
                if record?.didAddThemeExclusion ?? true {
                    try await store.removeExcludedChannel(channelId, fromTheme: themeId)
                }
            }

        case .blockChannelGlobally:
            if let channelId = action.channelId {
                let targetBlocked = record?.wasChannelPreviouslyBlocked ?? false
                try await store.setChannelBlocked(channelId: channelId, isBlocked: targetBlocked)
            }
        }

        let shouldRestoreSlots = record?.didMutateSlots ?? !action.previousSlotsSnapshot.isEmpty
        if shouldRestoreSlots {
            let groupedByTheme = Dictionary(grouping: action.previousSlotsSnapshot, by: \.themeId)
            if !groupedByTheme.isEmpty {
                for themeId in groupedByTheme.keys.sorted() {
                    let sortedSlots = (groupedByTheme[themeId] ?? []).sorted { lhs, rhs in
                        lhs.startTime < rhs.startTime
                    }
                    try await store.replaceAllSlots(forTheme: themeId, with: sortedSlots)
                }
            } else if let record, record.didMutateSlots,
                      let themeId = action.themeId,
                      action.kind != .blockChannelGlobally {
                try await store.replaceAllSlots(forTheme: themeId, with: [])
            }
        }

        markUndoActionApplied(action.id)
    }

    public func replaceUnplayableVideo(
        themeId: String,
        videoId: String,
        now: Int
    ) async throws -> EPGSlot? {
        try Task.checkCancellation()
        await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let existingSlots = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        )

        try await store.setVideoUnavailable(videoId: videoId, isUnavailable: true)

        try await repairThemeImmediatelyFromNow(
            theme: theme,
            existingSlots: existingSlots,
            extraExcludedVideoIds: [videoId],
            now: now
        )

        let airingCandidates = try await store.fetchSlots(
            forTheme: themeId,
            from: now,
            to: now + 1
        )
        return airingCandidates.first { $0.isAiring(at: now) }
    }

    // MARK: - Internal Scheduling Pipeline

    private func repairThemeForSkippedVideo(
        theme: Theme,
        existingSlots: [EPGSlot],
        videoId: String,
        now: Int
    ) async throws {
        let activeAndFuture = existingSlots
            .filter { $0.endTime > now }
            .sorted { $0.startTime < $1.startTime }
        let targetSlot = activeAndFuture.first { $0.videoId == videoId }
        if let targetSlot,
           targetSlot.startTime > now,
           activeAndFuture.contains(where: { $0.startTime < targetSlot.startTime }) {
            try await repairThemeFromSlotStart(
                theme: theme,
                existingSlots: existingSlots,
                slotStartTime: targetSlot.startTime,
                extraExcludedVideoIds: [videoId],
                now: now
            )
        } else {
            try await repairThemeImmediatelyFromNow(
                theme: theme,
                existingSlots: existingSlots,
                extraExcludedVideoIds: [videoId],
                now: now
            )
        }
    }

    private func repairThemeFromSlotStart(
        theme: Theme,
        existingSlots: [EPGSlot],
        slotStartTime: Int,
        extraExcludedVideoIds: Set<String>,
        now: Int
    ) async throws {
        let preserved = existingSlots
            .filter { $0.startTime < slotStartTime }
            .sorted { $0.startTime < $1.startTime }
        let packStart = max(now, max(slotStartTime, preserved.last?.endTime ?? slotStartTime))
        let startingSlotIndex = preserved.filter { $0.endTime > now }.count
        let shared = try await loadSharedSnapshot(now: now)

        let target = ThemeRepairTarget(
            theme: theme,
            deleteFrom: slotStartTime,
            packStart: packStart,
            preservedSlots: preserved,
            startingSlotIndex: startingSlotIndex
        )

        try await executeRepairTargets(
            [target],
            shared: shared,
            extraExcludedVideoIds: extraExcludedVideoIds,
            now: now
        )
    }

    private func repairThemeImmediatelyFromNow(
        theme: Theme,
        existingSlots: [EPGSlot],
        extraExcludedVideoIds: Set<String>,
        extraExcludedChannelIds: Set<String> = [],
        now: Int
    ) async throws {
        let replaced = existingSlots.filter { $0.endTime > now }
        let deleteFrom = replaced.map(\.startTime).min() ?? now
        let preserved = existingSlots.filter { $0.endTime <= now }
        let shared = try await loadSharedSnapshot(now: now)

        let target = ThemeRepairTarget(
            theme: theme,
            deleteFrom: deleteFrom,
            packStart: now,
            preservedSlots: preserved,
            startingSlotIndex: 0
        )

        try await executeRepairTargets(
            [target],
            shared: shared,
            extraExcludedVideoIds: extraExcludedVideoIds,
            extraExcludedChannelIds: extraExcludedChannelIds,
            now: now
        )
    }

    private func executeRepairTargets(
        _ targets: [ThemeRepairTarget],
        shared: SharedScheduleSnapshot,
        extraExcludedVideoIds: Set<String>,
        extraExcludedChannelIds: Set<String> = [],
        now: Int
    ) async throws {
        guard !targets.isEmpty else { return }

        let dedupWindowSec = ConfigConstants.scheduleDedupHours * 3600
        let allDedupSlots = try await store.fetchAllSlots(
            from: now - dedupWindowSec,
            to: now + dedupWindowSec
        )

        let replacedCutoffsByTheme: [String: Int] = Dictionary(
            uniqueKeysWithValues: targets.map { ($0.theme.themeId, $0.deleteFrom) }
        )

        // Exclude slots that are actively being rebuilt/replaced from the 72h dedup set.
        var dedupVideoIds: Set<String> = []
        for slot in allDedupSlots {
            if let cutoff = replacedCutoffsByTheme[slot.themeId], slot.startTime >= cutoff {
                continue
            }
            dedupVideoIds.insert(slot.videoId)
        }

        let horizonEnd = now + ConfigConstants.epgFutureHorizonSec

        for target in targets {
            let recentChannelIds = trailingChannelIds(
                from: target.preservedSlots,
                videosById: shared.videosById
            )

            let newSlots = try await packSlots(
                for: target.theme,
                shared: shared,
                scheduledVideoIds: dedupVideoIds,
                extraExcludedVideoIds: extraExcludedVideoIds,
                extraExcludedChannelIds: extraExcludedChannelIds,
                recentChannelIds: recentChannelIds,
                packStart: target.packStart,
                horizonEnd: horizonEnd,
                now: now,
                startingSlotIndex: target.startingSlotIndex
            )

            try await store.replaceSlots(
                forTheme: target.theme.themeId,
                fromStartTime: target.deleteFrom,
                with: newSlots
            )

            for slot in newSlots {
                dedupVideoIds.insert(slot.videoId)
            }
        }
    }

    private func loadSharedSnapshot(now: Int) async throws -> SharedScheduleSnapshot {
        let settings = try await store.fetchCurationSettings()
        let allVideos = try await store.fetchAllVideos()
        let allChannels = try await store.fetchAllChannels()
        let allWatchHistory = try await store.fetchAllWatchHistory()
        let snoozes = try await loadSnoozedVideosMap()
        pruneExpiredSessionSkips(now: now)
        var activeSnoozed = Set(snoozes.compactMap { videoId, expiry in
            expiry > now ? videoId : nil
        })
        for (videoId, expiry) in sessionSkippedUntilByVideoId where expiry > now {
            activeSnoozed.insert(videoId)
        }

        return SharedScheduleSnapshot(
            settings: settings,
            allVideos: allVideos,
            videosById: Dictionary(uniqueKeysWithValues: allVideos.map { ($0.videoId, $0) }),
            channelsById: Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) }),
            watchHistoryByVideoId: Dictionary(uniqueKeysWithValues: allWatchHistory.map { ($0.videoId, $0) }),
            activeSnoozedVideoIds: activeSnoozed
        )
    }

    private func resolveAffectedCurrentVideoId(
        _ currentVideoId: String?,
        channelId: String,
        videosById: [String: Video]
    ) -> String? {
        guard let currentVideoId else { return nil }
        if let video = videosById[currentVideoId] {
            return video.channelId == channelId ? currentVideoId : nil
        }
        return currentVideoId
    }

    private func pruneExpiredSessionSkips(now: Int) {
        if !sessionSkippedUntilByVideoId.isEmpty {
            sessionSkippedUntilByVideoId = sessionSkippedUntilByVideoId.filter { $0.value > now }
        }
    }

    private func storeUndoRecord(_ record: UndoRecord, for actionId: UUID, now: Int) {
        pruneExpiredUndoRecords(now: now)
        if undoRecords[actionId] == nil {
            undoRecordOrder.append(actionId)
        }
        undoRecords[actionId] = record

        while undoRecords.count > Self.maxUndoRecords, !undoRecordOrder.isEmpty {
            let oldestId = undoRecordOrder.removeFirst()
            undoRecords.removeValue(forKey: oldestId)
        }
    }

    @discardableResult
    private func removeUndoRecord(for actionId: UUID) -> UndoRecord? {
        let removed = undoRecords.removeValue(forKey: actionId)
        if removed != nil {
            undoRecordOrder.removeAll { $0 == actionId }
        }
        return removed
    }

    private func pruneExpiredUndoRecords(now: Int) {
        guard !undoRecords.isEmpty else { return }
        undoRecordOrder.removeAll { id in
            guard let record = undoRecords[id] else { return true }
            if record.expiresAt <= now {
                undoRecords.removeValue(forKey: id)
                return true
            }
            return false
        }
    }

    private func markUndoActionApplied(_ actionId: UUID) {
        if appliedUndoActionIds.insert(actionId).inserted {
            appliedUndoActionOrder.append(actionId)
            while appliedUndoActionIds.count > Self.maxUndoRecords, !appliedUndoActionOrder.isEmpty {
                let oldestId = appliedUndoActionOrder.removeFirst()
                appliedUndoActionIds.remove(oldestId)
            }
        }
    }

    private func loadSnoozedVideosMap() async throws -> [String: Int] {
        guard let setting = try await store.fetchSetting(key: Self.localSnoozedVideosSettingKey),
              let data = setting.valueJSON.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return [:]
        }
        return map
    }

    private func saveSnoozedVideosMap(_ map: [String: Int], now: Int) async throws {
        // Prune expired snoozes to keep the local settings entry compact.
        let pruned = map.filter { $0.value > now }
        let data = try JSONEncoder().encode(pruned)
        guard let json = String(data: data, encoding: .utf8) else { return }
        try await store.saveSetting(
            key: Self.localSnoozedVideosSettingKey,
            valueJSON: json,
            updatedAt: now
        )
    }

    private func isSlotIneligible(
        _ slot: EPGSlot,
        shared: SharedScheduleSnapshot,
        excludedChannelIds: Set<String>
    ) -> Bool {
        if shared.activeSnoozedVideoIds.contains(slot.videoId) {
            return true
        }
        guard let video = shared.videosById[slot.videoId] else {
            return true
        }
        if video.isUnavailable || video.isDismissed || video.isLiveOrUpcoming {
            return true
        }
        if let channel = shared.channelsById[video.channelId], channel.isBlocked {
            return true
        }
        if excludedChannelIds.contains(video.channelId) {
            return true
        }
        if shared.settings.doNotReplayWatched,
           let watch = shared.watchHistoryByVideoId[slot.videoId],
           watch.isConsideredWatched(settings: shared.settings) {
            return true
        }
        return false
    }

    private func trailingChannelIds(
        from slots: [EPGSlot],
        videosById: [String: Video]
    ) -> [String] {
        let ordered = slots.sorted { $0.startTime < $1.startTime }
        return ordered
            .suffix(ConfigConstants.creatorCooldownSlots)
            .compactMap { videosById[$0.videoId]?.channelId }
    }

    private func packSlots(
        for theme: Theme,
        shared: SharedScheduleSnapshot,
        scheduledVideoIds: Set<String>,
        extraExcludedVideoIds: Set<String>,
        extraExcludedChannelIds: Set<String> = [],
        recentChannelIds initialRecentChannelIds: [String],
        packStart: Int,
        horizonEnd: Int,
        now: Int,
        startingSlotIndex: Int
    ) async throws -> [EPGSlot] {
        guard packStart < horizonEnd else { return [] }

        let themeChannelIds = try await store.fetchChannelIds(forTheme: theme.themeId)
        let excludedChannelIds = try await store.fetchExcludedChannelIds(forTheme: theme.themeId)
            .union(extraExcludedChannelIds)
        let keywordRules = try await store.fetchKeywordRules(forTheme: theme.themeId)

        let filterResult = candidateFilter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: shared.allVideos,
                channelsById: shared.channelsById,
                themeChannelIds: themeChannelIds,
                excludedChannelIds: excludedChannelIds,
                keywordRules: keywordRules,
                watchHistoryByVideoId: shared.watchHistoryByVideoId,
                scheduledVideoIds: scheduledVideoIds,
                settings: shared.settings,
                now: now,
                extraExcludedVideoIds: extraExcludedVideoIds.union(shared.activeSnoozedVideoIds)
            )
        )

        guard !filterResult.candidates.isEmpty else { return [] }

        // Step 2: Partition into P_sub and P_disc; when p_sub >= 1.0, strictly exclude P_disc.
        let pSubSetting = shared.settings.preferSubscribedRatio
        var remainingSub: [Video] = []
        var remainingDisc: [Video] = []

        for video in filterResult.candidates {
            let isSubscribed = shared.channelsById[video.channelId]?.isSubscribed ?? false
            if isSubscribed {
                remainingSub.append(video)
            } else if pSubSetting < 1.0 {
                remainingDisc.append(video)
            }
        }

        let eligiblePool = remainingSub + remainingDisc
        guard !eligiblePool.isEmpty else { return [] }

        // Step 3: Compute theme-wide base score components once over the eligible candidate pool.
        let baseComponents = scorer.computeBaseComponents(
            for: eligiblePool,
            channelsById: shared.channelsById,
            viewPriority: shared.settings.viewPriority,
            activeRecencyWindow: filterResult.effectiveRecencyWindow,
            now: now
        )

        let utcDateString = DeterministicPRNG.utcDateString(from: now)
        var recentChannelIds = initialRecentChannelIds
        var cursorTime = packStart
        var slotIndex = startingSlotIndex
        var packedSlots: [EPGSlot] = []

        while cursorTime < horizonEnd && (!remainingSub.isEmpty || !remainingDisc.isEmpty) {
            let allRemaining = remainingSub + remainingDisc
            let distinctCreators = Set(allRemaining.map(\.channelId)).count

            // Step 4a: Creator cooldown (2 preceding slots unless < 3 distinct creators remain).
            let cooldownChannels: Set<String>
            if shared.settings.dynamicCreatorVariety
                && distinctCreators >= ConfigConstants.creatorCooldownSlots + 1 {
                cooldownChannels = Set(recentChannelIds.suffix(ConfigConstants.creatorCooldownSlots))
            } else {
                cooldownChannels = []
            }

            // Step 2b: Deterministic p_sub pool selection for this slot.
            let preferSub: Bool
            if pSubSetting >= 1.0 {
                preferSub = true
            } else if pSubSetting <= 0.0 {
                preferSub = false
            } else {
                let draw = DeterministicPRNG.poolSplitDraw(
                    utcDateString: utcDateString,
                    themeId: theme.themeId,
                    slotIndex: slotIndex
                )
                preferSub = draw < pSubSetting
            }

            let primaryPool = preferSub ? remainingSub : remainingDisc
            let fallbackPool = preferSub ? remainingDisc : remainingSub

            guard let chosen = selectBestCandidate(
                primaryPool: primaryPool,
                fallbackPool: fallbackPool,
                cooldownChannels: cooldownChannels,
                baseComponents: baseComponents,
                utcDateString: utcDateString,
                themeId: theme.themeId,
                slotIndex: slotIndex
            ) else {
                break
            }

            // Remove selected video from its remaining pool.
            let chosenId = chosen.video.videoId
            if let idx = remainingSub.firstIndex(where: { $0.videoId == chosenId }) {
                remainingSub.remove(at: idx)
            } else if let idx = remainingDisc.firstIndex(where: { $0.videoId == chosenId }) {
                remainingDisc.remove(at: idx)
            }

            // Step 4b: SponsorBlock-adjusted effective slot duration.
            let effectiveDuration = try await resolveEffectiveDuration(
                for: chosen.video,
                settings: shared.settings
            )
            let safeDuration = max(1, effectiveDuration)
            let slotEnd = cursorTime + safeDuration

            packedSlots.append(
                EPGSlot(
                    themeId: theme.themeId,
                    videoId: chosenId,
                    startTime: cursorTime,
                    endTime: slotEnd,
                    curationScore: chosen.score
                )
            )

            recentChannelIds.append(chosen.video.channelId)
            cursorTime = slotEnd
            slotIndex += 1
        }

        return packedSlots
    }

    private func selectBestCandidate(
        primaryPool: [Video],
        fallbackPool: [Video],
        cooldownChannels: Set<String>,
        baseComponents: [String: VideoScoreComponents],
        utcDateString: String,
        themeId: String,
        slotIndex: Int
    ) -> ScoredCandidate? {
        func best(from pool: [Video]) -> ScoredCandidate? {
            guard !pool.isEmpty else { return nil }
            return scorer.applySlotJitter(
                to: pool,
                baseComponents: baseComponents,
                utcDateString: utcDateString,
                themeId: themeId,
                slotIndex: slotIndex
            ).first
        }

        if !cooldownChannels.isEmpty {
            let primaryEligible = primaryPool.filter { !cooldownChannels.contains($0.channelId) }
            if let candidate = best(from: primaryEligible) {
                return candidate
            }

            let fallbackEligible = fallbackPool.filter { !cooldownChannels.contains($0.channelId) }
            if let candidate = best(from: fallbackEligible) {
                return candidate
            }
        }

        if let candidate = best(from: primaryPool) {
            return candidate
        }
        return best(from: fallbackPool)
    }

    private func resolveEffectiveDuration(
        for video: Video,
        settings: CurationSettings
    ) async throws -> Int {
        guard settings.sponsorBlockEnabled else {
            let duration = segmentProvider.effectiveDuration(
                rawDurationSec: video.rawDurationSec,
                segments: [],
                autoSkipCategories: []
            )
            if duration != video.effectiveDurationSec {
                try await store.updateEffectiveDuration(
                    videoId: video.videoId,
                    effectiveDurationSec: duration
                )
            }
            return duration
        }

        var segments = try await store.fetchSegments(forVideo: video.videoId)

        if segments.isEmpty && prefetchSponsorBlockOnSchedule {
            let activeCategories = settings.activeSponsorBlockCategories
            if !activeCategories.isEmpty {
                do {
                    let fetched = try await segmentProvider.fetchSegments(
                        videoId: video.videoId,
                        categories: activeCategories
                    )
                    if !fetched.isEmpty {
                        try await store.replaceSegments(forVideo: video.videoId, segments: fetched)
                        segments = fetched
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Gracefully swallow SponsorBlock errors so offline scheduling never fails.
                }
            }
        }

        let effectiveDuration = segmentProvider.effectiveDuration(
            rawDurationSec: video.rawDurationSec,
            segments: segments,
            autoSkipCategories: settings.autoSkipCategories
        )

        if effectiveDuration != video.effectiveDurationSec {
            try await store.updateEffectiveDuration(
                videoId: video.videoId,
                effectiveDurationSec: effectiveDuration
            )
        }

        return effectiveDuration
    }
}
