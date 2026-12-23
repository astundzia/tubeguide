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
    /// Wide jitter amplitude used exclusively during explicit fresh-lineup regeneration so
    /// repeated shuffles explore the entire eligible pool instead of repeating top scores.
    public static let regenerationJitterAmplitude: Double = 1.0
    private static let maxUndoRecords: Int = 64
    private static let maxDisplacedCreatorsPerTheme: Int = 16
    /// Retain aired `epg_schedule` rows for at least 72h so Rule 6 cross-theme deduplication
    /// sees the full dedup window while UI/cooldown queries stay bounded to `epgPastHorizonSec`.
    private static let slotRetentionHorizonSec: Int = max(
        ConfigConstants.epgPastHorizonSec,
        ConfigConstants.scheduleDedupHours * 3600
    )

    private struct DisplacedCreatorEntry: Sendable {
        let channelId: String
        let displacedAt: Int
    }

    private struct RecentChannelEntry: Sendable {
        let channelId: String
        let isPositionalTimelineSlot: Bool
    }

    private struct UndoRecord: Sendable {
        let expiresAt: Int
        let didMutateSlots: Bool
        let mutatedThemeIds: [String]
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
        let didUpdateShowLessLevel: Bool
        let previousShowLessLevel: Int
        let didWriteShowLessInteraction: Bool
        let previousDisplacedCreatorsByTheme: [String: [DisplacedCreatorEntry]]

        init(
            expiresAt: Int,
            didMutateSlots: Bool,
            mutatedThemeIds: [String] = [],
            didDismissVideo: Bool = false,
            previousDismissedState: Bool = false,
            didWriteWatchHistory: Bool = false,
            previousWatchHistory: WatchHistoryEntry? = nil,
            didWriteSnooze: Bool = false,
            previousSnoozeUntil: Int? = nil,
            didWriteSessionSkip: Bool = false,
            previousSessionSkipUntil: Int? = nil,
            didAddThemeExclusion: Bool = false,
            wasChannelPreviouslyBlocked: Bool = false,
            didUpdateShowLessLevel: Bool = false,
            previousShowLessLevel: Int = 0,
            didWriteShowLessInteraction: Bool = false,
            previousDisplacedCreatorsByTheme: [String: [DisplacedCreatorEntry]] = [:]
        ) {
            self.expiresAt = expiresAt
            self.didMutateSlots = didMutateSlots
            self.mutatedThemeIds = mutatedThemeIds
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
            self.didUpdateShowLessLevel = didUpdateShowLessLevel
            self.previousShowLessLevel = previousShowLessLevel
            self.didWriteShowLessInteraction = didWriteShowLessInteraction
            self.previousDisplacedCreatorsByTheme = previousDisplacedCreatorsByTheme
        }
    }

    private struct SharedScheduleSnapshot: Sendable {
        let settings: CurationSettings
        let candidateVideos: [Video]
        var videosById: [String: Video]
        let channelsById: [String: Channel]
        let watchHistoryByVideoId: [String: WatchHistoryEntry]
        let recentLocalWatchEvents: [(watchedAt: Int, videoId: String)]
        let activeSnoozedVideoIds: Set<String>
        let feedSignalsByVideoId: [String: [FeedSignal]]
        let smartAssignedVideoIdsByTheme: [String: Set<String>]
        let personalizationProfile: PersonalizationProfile
        let watchedTodayVideos: [Video]
        let geminiStoryVerdictsByPair: [String: Bool]
        let syntheticFlaggedVideoIds: Set<String>
    }

    private struct ThemeRepairTarget: Sendable {
        let theme: Theme
        let deleteFrom: Int
        let packStart: Int
        let preservedSlots: [EPGSlot]
        let startingSlotIndex: Int
        let extraRecentChannelIds: [String]

        init(
            theme: Theme,
            deleteFrom: Int,
            packStart: Int,
            preservedSlots: [EPGSlot],
            startingSlotIndex: Int,
            extraRecentChannelIds: [String] = []
        ) {
            self.theme = theme
            self.deleteFrom = deleteFrom
            self.packStart = packStart
            self.preservedSlots = preservedSlots
            self.startingSlotIndex = startingSlotIndex
            self.extraRecentChannelIds = extraRecentChannelIds
        }
    }

    private struct PreSortedCandidate {
        let video: Video
        let baseScore: Double
    }

    private struct RegenerationOptions: Sendable {
        let seed: UInt64
        let preferredExcludedVideoIds: Set<String>
        let shuffleJitterAmplitude: Double
    }

    private let store: any DatabaseStore
    private let segmentProvider: any SegmentProviding
    private let prefetchSponsorBlockOnSchedule: Bool
    private let candidateFilter: CandidateFilter
    private let scorer: CompositeScorer
    private let personalizationEngine: PersonalizationEngine

    // FIFO async serialization gate preventing Swift 6 actor reentrancy across await points.
    private var isOperationActive: Bool = false
    private var pendingOperationWaiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    // Bounded, expiry-pruned undo state & deduplication.
    private var undoRecords: [UUID: UndoRecord] = [:]
    private var undoRecordOrder: [UUID] = []
    private var appliedUndoActionIds: Set<UUID> = []
    private var appliedUndoActionOrder: [UUID] = []

    // Short-term in-memory cooldown for `.once` skips (cleared/restored on Undo).
    private var sessionSkippedUntilByVideoId: [String: Int] = [:]

    // Bounded per-theme ring buffer of recently skipped/dismissed/replaced airing creators
    // so consecutive skips never ping-pong between two creators (restored cleanly on Undo).
    private var recentlyDisplacedCreatorsByTheme: [String: [DisplacedCreatorEntry]] = [:]

    // Monotonic counter mixed into random regeneration seeds so rapid consecutive calls differ.
    private var regenerationCounter: UInt64 = 0

    internal var storedUndoRecordCountForTesting: Int {
        undoRecords.count
    }

    public init(
        store: any DatabaseStore,
        segmentProvider: any SegmentProviding,
        prefetchSponsorBlockOnSchedule: Bool = false
    ) {
        self.store = store
        self.segmentProvider = segmentProvider
        self.prefetchSponsorBlockOnSchedule = prefetchSponsorBlockOnSchedule
        self.candidateFilter = CandidateFilter()
        self.scorer = CompositeScorer()
        self.personalizationEngine = PersonalizationEngine()
    }

    // MARK: - Actor Reentrancy Serialization Gate

    private func acquireMutationGate() async throws {
        try Task.checkCancellation()
        if !isOperationActive {
            isOperationActive = true
            return
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !isOperationActive {
                    isOperationActive = true
                    continuation.resume()
                    return
                }
                pendingOperationWaiters.append((id: waiterId, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelMutationWaiter(id: waiterId) }
        }
    }

    private func cancelMutationWaiter(id: UUID) {
        if let idx = pendingOperationWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = pendingOperationWaiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseMutationGate() {
        if !pendingOperationWaiters.isEmpty {
            let next = pendingOperationWaiters.removeFirst()
            next.continuation.resume()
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
        try await prefetchMissingSponsorSegmentsOutsideGate(now: now)
        try await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        let retentionCutoff = now - Self.slotRetentionHorizonSec
        try await store.deleteSlotsBefore(timestamp: retentionCutoff)

        let activeThemes = try await store.fetchActiveThemes()
        guard !activeThemes.isEmpty else { return }

        var shared = try await loadSharedSnapshot(now: now)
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
            try Task.checkCancellation()

            let existingSlots = try await store.fetchSlots(
                forTheme: theme.themeId,
                from: Int.min,
                to: Int.max
            ).sorted { $0.startTime < $1.startTime }

            try await ensureVideosLoaded(existingSlots.map(\.videoId), into: &shared)

            // Evict any upcoming slots that have since become watched, dismissed, snoozed,
            // unavailable, or belong to a blocked/excluded channel—preserving any active slot
            // and all eligible slots preceding the first ineligible slot.
            // Soft same-day duplicate story conflicts are checked separately so small channels
            // that fell back to Tier 3 never enter an infinite evict-and-repack thrash loop.
            let excludedChannelIds = try await store.fetchExcludedChannelIds(forTheme: theme.themeId)
            let themeChannelIds = try await store.fetchChannelIds(forTheme: theme.themeId)
            let upcomingSlots = existingSlots.filter { $0.endTime > now }

            let activePreservedVideoId: String? = (preservingActiveVideo?.themeId == theme.themeId)
                ? preservingActiveVideo?.videoId
                : nil

            let preservedActiveSlot: EPGSlot? = {
                guard let videoId = activePreservedVideoId else { return nil }
                return upcomingSlots.first { $0.videoId == videoId }
            }()

            var firstHardIneligible: EPGSlot?
            var firstSoftStoryConflict: EPGSlot?
            let checkSameDayStories = shared.settings.avoidDuplicateStoriesSameDay
                && theme.themeId != SpecialThemeIDs.watchLater
            var runningSameDayIndex = SameDayStoryMatcher.SameDayStoryIndex(
                initialVideos: checkSameDayStories ? shared.watchedTodayVideos : [],
                geminiVerdictsByPair: checkSameDayStories ? shared.geminiStoryVerdictsByPair : [:]
            )

            for slot in upcomingSlots {
                let isPreservedActive = preservedActiveSlot.map {
                    slot.videoId == $0.videoId && slot.startTime == $0.startTime
                } ?? false
                if isPreservedActive {
                    if checkSameDayStories, slot.startTime < now + 86_400, let v = shared.videosById[slot.videoId] {
                        runningSameDayIndex.insert(v)
                    }
                    continue
                }
                if isSlotHardIneligible(
                    slot,
                    theme: theme,
                    themeChannelIds: themeChannelIds,
                    shared: shared,
                    excludedChannelIds: excludedChannelIds
                ) {
                    firstHardIneligible = slot
                    break
                }
                if checkSameDayStories,
                   slot.startTime < now + 86_400,
                   let v = shared.videosById[slot.videoId] {
                    if firstSoftStoryConflict == nil && runningSameDayIndex.hasConflict(with: v) {
                        firstSoftStoryConflict = slot
                    } else {
                        runningSameDayIndex.insert(v)
                    }
                }
            }

            let isSoftStoryEviction = (firstHardIneligible == nil && firstSoftStoryConflict != nil)
            let firstIneligible = firstHardIneligible ?? firstSoftStoryConflict

            if let firstIneligible {
                let deleteFrom = firstIneligible.startTime
                let preservedBeforeDelete = existingSlots.filter { $0.startTime < deleteFrom }
                let maxPreservedBeforeEnd = preservedBeforeDelete.map(\.endTime).max() ?? deleteFrom
                let packStart: Int
                let keptPreservedActiveSlot: Bool
                let reinsertPreservedActiveSlot: Bool

                if let preservedActiveSlot {
                    if firstIneligible.startTime >= preservedActiveSlot.endTime {
                        packStart = max(now, max(deleteFrom, maxPreservedBeforeEnd))
                        keptPreservedActiveSlot = true
                        reinsertPreservedActiveSlot = false
                    } else if firstIneligible.startTime > preservedActiveSlot.startTime {
                        packStart = max(now, max(preservedActiveSlot.endTime, maxPreservedBeforeEnd))
                        keptPreservedActiveSlot = true
                        reinsertPreservedActiveSlot = false
                    } else if preservedActiveSlot.isAiring(at: now) {
                        packStart = max(now, max(preservedActiveSlot.endTime, maxPreservedBeforeEnd))
                        keptPreservedActiveSlot = true
                        reinsertPreservedActiveSlot = true
                    } else {
                        packStart = max(now, max(deleteFrom, maxPreservedBeforeEnd))
                        keptPreservedActiveSlot = false
                        reinsertPreservedActiveSlot = false
                    }
                } else {
                    packStart = max(now, max(deleteFrom, maxPreservedBeforeEnd))
                    keptPreservedActiveSlot = false
                    reinsertPreservedActiveSlot = false
                }

                let preservedForCooldown: [EPGSlot]
                if reinsertPreservedActiveSlot, let preservedActiveSlot {
                    preservedForCooldown = preservedBeforeDelete + [preservedActiveSlot]
                } else {
                    preservedForCooldown = preservedBeforeDelete
                }

                // Snapshot displaced state before soft conflict check so we never mutate state if Tier 3 would re-pick a duplicate.
                var extraRecent = packStart <= now + 60
                    ? recentDisplacedCreatorIds(forTheme: theme.themeId, now: now)
                    : []
                if !isSoftStoryEviction,
                   !keptPreservedActiveSlot,
                   firstIneligible.isAiring(at: now),
                   let evictedChannelId = shared.videosById[firstIneligible.videoId]?.channelId,
                   !extraRecent.contains(evictedChannelId) {
                    extraRecent.append(evictedChannelId)
                }
                let recentChannelEntries = recentChannelEntriesForPacking(
                    preservedSlots: preservedForCooldown,
                    extraRecentChannelIds: extraRecent,
                    shared: shared,
                    packStart: packStart,
                    now: now
                )

                // Compute temporary dedup set for packing without mutating global counts yet (in case soft eviction aborts).
                var tempDedupCounts = dedupCountsByVideoId
                for removedSlot in (dedupSlotsByTheme[theme.themeId] ?? []) where removedSlot.startTime >= deleteFrom {
                    if let count = tempDedupCounts[removedSlot.videoId] {
                        if count <= 1 {
                            tempDedupCounts.removeValue(forKey: removedSlot.videoId)
                        } else {
                            tempDedupCounts[removedSlot.videoId] = count - 1
                        }
                    }
                }
                if reinsertPreservedActiveSlot, let preservedActiveSlot {
                    tempDedupCounts[preservedActiveSlot.videoId, default: 0] += 1
                }

                var extraExcluded: Set<String> = []
                if let activePreservedVideoId {
                    extraExcluded.insert(activePreservedVideoId)
                }
                let preservedSameDayVideos = preservedForCooldown
                    .filter { $0.endTime > now - 86_400 }
                    .compactMap { shared.videosById[$0.videoId] }
                let rebuiltSlots = try await packSlots(
                    for: theme,
                    shared: shared,
                    scheduledVideoIds: Set(tempDedupCounts.keys),
                    extraExcludedVideoIds: extraExcluded,
                    recentChannelEntries: recentChannelEntries,
                    preservedSameDayVideos: preservedSameDayVideos,
                    packStart: packStart,
                    horizonEnd: horizonEnd,
                    now: now,
                    startingSlotIndex: packStart > now ? preservedForCooldown.count : 0
                )

                // For soft same-day story conflicts, only commit eviction if packing actually resolved the conflict
                // with a non-conflicting replacement (preventing infinite Tier 3 eviction loops on small channels!).
                if isSoftStoryEviction {
                    let conflictIndex = SameDayStoryMatcher.SameDayStoryIndex(
                        initialVideos: shared.watchedTodayVideos + preservedSameDayVideos,
                        geminiVerdictsByPair: shared.geminiStoryVerdictsByPair
                    )
                    let replacementVideo = rebuiltSlots.first.flatMap { shared.videosById[$0.videoId] }
                    let resolvedConflict: Bool
                    if let replacementVideo {
                        resolvedConflict = replacementVideo.videoId != firstIneligible.videoId
                            && !conflictIndex.hasConflict(with: replacementVideo)
                    } else {
                        resolvedConflict = false
                    }
                    if !resolvedConflict {
                        // No non-conflicting alternative exists; leave existing schedule untouched and check horizon top-up below.
                        let maxExistingEnd = existingSlots.map(\.endTime).max()
                        if let lastEnd = maxExistingEnd, lastEnd >= horizonEnd {
                            continue
                        }
                        let topUpStart = max(maxExistingEnd ?? now, now)
                        let topUpRecent = recentChannelEntriesForPacking(
                            preservedSlots: existingSlots,
                            extraRecentChannelIds: topUpStart <= now + 60 ? recentDisplacedCreatorIds(forTheme: theme.themeId, now: now) : [],
                            shared: shared,
                            packStart: topUpStart,
                            now: now
                        )
                        let topUpSameDay = existingSlots
                            .filter { $0.endTime > now - 86_400 }
                            .compactMap { shared.videosById[$0.videoId] }
                        let newTopUpSlots = try await packSlots(
                            for: theme,
                            shared: shared,
                            scheduledVideoIds: Set(dedupCountsByVideoId.keys),
                            extraExcludedVideoIds: extraExcluded,
                            recentChannelEntries: topUpRecent,
                            preservedSameDayVideos: topUpSameDay,
                            packStart: topUpStart,
                            horizonEnd: horizonEnd,
                            now: now,
                            startingSlotIndex: existingSlots.count
                        )
                        if !newTopUpSlots.isEmpty {
                            try await store.replaceSlots(
                                forTheme: theme.themeId,
                                fromStartTime: topUpStart,
                                with: newTopUpSlots
                            )
                            for slot in newTopUpSlots {
                                dedupCountsByVideoId[slot.videoId, default: 0] += 1
                            }
                        }
                        continue
                    }
                }

                // Commit eviction & update displaced/dedup tracking.
                if !isSoftStoryEviction,
                   !keptPreservedActiveSlot,
                   firstIneligible.isAiring(at: now),
                   let evictedChannelId = shared.videosById[firstIneligible.videoId]?.channelId {
                    recordDisplacedCreator(evictedChannelId, themeId: theme.themeId, now: now)
                }
                dedupCountsByVideoId = tempDedupCounts

                let slotsToPersist: [EPGSlot]
                if reinsertPreservedActiveSlot, let preservedActiveSlot {
                    slotsToPersist = [preservedActiveSlot] + rebuiltSlots
                } else {
                    slotsToPersist = rebuiltSlots
                }
                try await store.replaceSlots(
                    forTheme: theme.themeId,
                    fromStartTime: deleteFrom,
                    with: slotsToPersist
                )
                for slot in rebuiltSlots {
                    dedupCountsByVideoId[slot.videoId, default: 0] += 1
                }
                continue
            }

            let maxExistingEnd = existingSlots.map(\.endTime).max()
            if let lastEnd = maxExistingEnd, lastEnd >= horizonEnd {
                continue
            }

            let packStart = max(maxExistingEnd ?? now, now)
            let extraRecent = packStart <= now + 60
                ? recentDisplacedCreatorIds(forTheme: theme.themeId, now: now)
                : []
            let recentChannelEntries = recentChannelEntriesForPacking(
                preservedSlots: existingSlots,
                extraRecentChannelIds: extraRecent,
                shared: shared,
                packStart: packStart,
                now: now
            )

            // Exclude actively playing video if it has expired off `upcomingSlots` (e.g., paused playback).
            var topUpExtraExcluded: Set<String> = []
            if let activePreservedVideoId, preservedActiveSlot == nil {
                topUpExtraExcluded.insert(activePreservedVideoId)
            }
            let preservedSameDayVideos = existingSlots
                .filter { $0.endTime > now - 86_400 }
                .compactMap { shared.videosById[$0.videoId] }
            let newSlots = try await packSlots(
                for: theme,
                shared: shared,
                scheduledVideoIds: Set(dedupCountsByVideoId.keys),
                extraExcludedVideoIds: topUpExtraExcluded,
                recentChannelEntries: recentChannelEntries,
                preservedSameDayVideos: preservedSameDayVideos,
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
        try await prefetchMissingSponsorSegmentsOutsideGate(now: now)
        try await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        let retentionCutoff = now - Self.slotRetentionHorizonSec
        try await store.deleteSlotsBefore(timestamp: retentionCutoff)

        let activeThemes = try await store.fetchActiveThemes()
        guard !activeThemes.isEmpty else { return }

        var shared = try await loadSharedSnapshot(now: now)
        var targets: [ThemeRepairTarget] = []
        targets.reserveCapacity(activeThemes.count)

        for theme in activeThemes {
            try Task.checkCancellation()

            let existingSlots = try await store.fetchSlots(
                forTheme: theme.themeId,
                from: Int.min,
                to: Int.max
            ).sorted { $0.startTime < $1.startTime }
            try await ensureVideosLoaded(existingSlots.map(\.videoId), into: &shared)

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
        try await prefetchMissingSponsorSegmentsOutsideGate(now: now)
        try await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let retentionCutoff = now - Self.slotRetentionHorizonSec
        try await store.deleteSlotsBefore(timestamp: retentionCutoff)

        let existingSlots = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        ).sorted { $0.startTime < $1.startTime }
        let replaced = existingSlots.filter { $0.endTime > now }
        let deleteFrom = replaced.map(\.startTime).min() ?? now

        guard theme.isActive else {
            try await store.replaceSlots(forTheme: themeId, fromStartTime: deleteFrom, with: [])
            return
        }

        let preserved = existingSlots.filter { $0.endTime <= now }
        var shared = try await loadSharedSnapshot(now: now)
        try await ensureVideosLoaded(existingSlots.map(\.videoId), into: &shared)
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

    /// Regenerates all active channels with a completely fresh lineup of videos, preferring
    /// unseen candidates not present in the previous upcoming schedule and shuffling with
    /// `seed` (or a fresh random seed when `nil`). Falls back gracefully to reshuffled prior
    /// videos only for remaining hours when a channel lacks 24h of brand-new candidates.
    public func regenerateSchedule(now: Int, seed: UInt64? = nil) async throws {
        try await prefetchMissingSponsorSegmentsOutsideGate(now: now)
        try await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        let retentionCutoff = now - Self.slotRetentionHorizonSec
        try await store.deleteSlotsBefore(timestamp: retentionCutoff)

        let activeThemes = try await store.fetchActiveThemes()
        guard !activeThemes.isEmpty else { return }

        var shared = try await loadSharedSnapshot(now: now)
        var targets: [ThemeRepairTarget] = []
        targets.reserveCapacity(activeThemes.count)
        var previouslyScheduledVideoIds: Set<String> = []

        for theme in activeThemes {
            try Task.checkCancellation()

            let existingSlots = try await store.fetchSlots(
                forTheme: theme.themeId,
                from: Int.min,
                to: Int.max
            ).sorted { $0.startTime < $1.startTime }
            try await ensureVideosLoaded(existingSlots.map(\.videoId), into: &shared)

            let replaced = existingSlots.filter { $0.endTime > now }
            for slot in replaced {
                previouslyScheduledVideoIds.insert(slot.videoId)
            }
            recentlyDisplacedCreatorsByTheme.removeValue(forKey: theme.themeId)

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

        let regeneration = RegenerationOptions(
            seed: seed ?? nextRegenerationSeed(now: now),
            preferredExcludedVideoIds: previouslyScheduledVideoIds,
            shuffleJitterAmplitude: Self.regenerationJitterAmplitude
        )
        try await executeRepairTargets(
            targets,
            shared: shared,
            extraExcludedVideoIds: [],
            now: now,
            regeneration: regeneration
        )
    }

    /// Regenerates a single theme's lineup with a completely fresh list of videos while leaving
    /// all other channels untouched.
    public func regenerateSchedule(forTheme themeId: String, now: Int, seed: UInt64? = nil) async throws {
        try await prefetchMissingSponsorSegmentsOutsideGate(now: now)
        try await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        guard let theme = try await store.fetchTheme(id: themeId) else {
            throw DomainError.notFound("Theme '\(themeId)' not found.")
        }

        let retentionCutoff = now - Self.slotRetentionHorizonSec
        try await store.deleteSlotsBefore(timestamp: retentionCutoff)

        let existingSlots = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        ).sorted { $0.startTime < $1.startTime }
        let replaced = existingSlots.filter { $0.endTime > now }
        let deleteFrom = replaced.map(\.startTime).min() ?? now

        guard theme.isActive else {
            try await store.replaceSlots(forTheme: themeId, fromStartTime: deleteFrom, with: [])
            return
        }

        let previouslyScheduledVideoIds = Set(replaced.map(\.videoId))
        recentlyDisplacedCreatorsByTheme.removeValue(forKey: themeId)

        let preserved = existingSlots.filter { $0.endTime <= now }
        var shared = try await loadSharedSnapshot(now: now)
        try await ensureVideosLoaded(existingSlots.map(\.videoId), into: &shared)
        let target = ThemeRepairTarget(
            theme: theme,
            deleteFrom: deleteFrom,
            packStart: now,
            preservedSlots: preserved,
            startingSlotIndex: 0
        )

        let regeneration = RegenerationOptions(
            seed: seed ?? nextRegenerationSeed(now: now),
            preferredExcludedVideoIds: previouslyScheduledVideoIds,
            shuffleJitterAmplitude: Self.regenerationJitterAmplitude
        )
        try await executeRepairTargets(
            [target],
            shared: shared,
            extraExcludedVideoIds: [],
            now: now,
            regeneration: regeneration
        )
    }

    private func nextRegenerationSeed(now: Int) -> UInt64 {
        regenerationCounter &+= 1
        var prng = DeterministicPRNG(
            seed: UInt64(bitPattern: Int64(now)) ^ regenerationCounter ^ UInt64.random(in: 1...UInt64.max)
        )
        let generated = prng.nextUInt64()
        return generated == 0 ? regenerationCounter : generated
    }

    // MARK: - Mid-Stream Curation & Instant Repair (Section 7.3)

    public func skipCurrentVideo(
        themeId: String,
        videoId: String,
        watchedSec: Int,
        now: Int
    ) async throws -> CurationUndoAction {
        try await acquireMutationGate()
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
        let previousDisplaced = [themeId: recentlyDisplacedCreatorsByTheme[themeId] ?? []]
        let expiresAt = now + ConfigConstants.curationActionUndoWindowSec

        let undoRecord: UndoRecord
        if watchedSec < ConfigConstants.quickSkipDismissThresholdSec {
            try await store.setVideoDismissed(videoId: videoId, isDismissed: true)
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                mutatedThemeIds: [themeId],
                didDismissVideo: true,
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteWatchHistory: false,
                previousWatchHistory: priorWatchHistory,
                previousDisplacedCreatorsByTheme: previousDisplaced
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
                mutatedThemeIds: [themeId],
                didDismissVideo: false,
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteWatchHistory: true,
                previousWatchHistory: priorWatchHistory,
                previousDisplacedCreatorsByTheme: previousDisplaced
            )
        }

        do {
            try await repairThemeForSkippedVideo(
                theme: theme,
                existingSlots: snapshot,
                videoId: videoId,
                now: now
            )
        } catch {
            restoreDisplacedCreators(previousDisplaced)
            if undoRecord.didDismissVideo {
                try? await store.setVideoDismissed(videoId: videoId, isDismissed: undoRecord.previousDismissedState)
            }
            if undoRecord.didWriteWatchHistory {
                if let prior = undoRecord.previousWatchHistory {
                    try? await store.upsertWatchHistory(prior)
                } else {
                    try? await store.deleteWatchHistory(videoId: videoId)
                }
            }
            throw error
        }

        let label = priorVideo.map { "Skipped \"\($0.title)\"" } ?? "Skipped video"
        if watchedSec < ConfigConstants.quickSkipDismissThresholdSec, let channelId = priorVideo?.channelId {
            try? await store.recordVideoInteraction(
                VideoInteractionSignal(
                    videoId: videoId,
                    channelId: channelId,
                    kind: .quickSkip,
                    recordedAt: now
                )
            )
        }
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
        try await acquireMutationGate()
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
        let previousDisplaced = [themeId: recentlyDisplacedCreatorsByTheme[themeId] ?? []]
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
                mutatedThemeIds: [themeId],
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteSessionSkip: true,
                previousSessionSkipUntil: previousSessionSkipUntil,
                previousDisplacedCreatorsByTheme: previousDisplaced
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
                mutatedThemeIds: [themeId],
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteSnooze: true,
                previousSnoozeUntil: previousExpiry,
                previousDisplacedCreatorsByTheme: previousDisplaced
            )
            message = "Skipped \(titleSuffix) for 30 days in TubeGuide"

        case .forever:
            try await store.setVideoDismissed(videoId: videoId, isDismissed: true)
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                mutatedThemeIds: [themeId],
                didDismissVideo: true,
                previousDismissedState: priorVideo?.isDismissed ?? false,
                previousDisplacedCreatorsByTheme: previousDisplaced
            )
            message = "Skipped \(titleSuffix) forever in TubeGuide"

        case .showLessFromChannel:
            var snoozes = try await loadSnoozedVideosMap()
            let previousExpiry = snoozes[videoId]
            snoozes[videoId] = now + Self.thirtyDaysSec
            try await saveSnoozedVideosMap(snoozes, now: now)

            var didUpdateShowLess = false
            var previousShowLessLevel = 0
            var newShowLessLevel = 1
            var creatorName = "this channel"
            if let channelId = priorVideo?.channelId {
                if let ch = try? await store.fetchChannel(id: channelId) {
                    creatorName = ch.title
                }
                let currentSettings = try await store.fetchCurationSettings()
                previousShowLessLevel = currentSettings.showLessLevel(for: channelId)
                let targetShowLessLevel = min(ConfigConstants.showLessMaxLevel, previousShowLessLevel + 1)
                newShowLessLevel = targetShowLessLevel
                _ = try await store.updateCurationSettings(now: now) { current in
                    var updated = current
                    updated.channelShowLessLevels[channelId] = targetShowLessLevel
                    return updated
                }
                didUpdateShowLess = true
                try? await store.recordVideoInteraction(
                    VideoInteractionSignal(
                        videoId: videoId,
                        channelId: channelId,
                        kind: .showLess,
                        recordedAt: now
                    )
                )
            }
            undoRecord = UndoRecord(
                expiresAt: expiresAt,
                didMutateSlots: true,
                mutatedThemeIds: [themeId],
                previousDismissedState: priorVideo?.isDismissed ?? false,
                didWriteSnooze: true,
                previousSnoozeUntil: previousExpiry,
                didUpdateShowLessLevel: didUpdateShowLess,
                previousShowLessLevel: previousShowLessLevel,
                didWriteShowLessInteraction: didUpdateShowLess,
                previousDisplacedCreatorsByTheme: previousDisplaced
            )
            let levelTag = newShowLessLevel > 1 ? " (\(newShowLessLevel)×)" : ""
            message = "Skipped \(titleSuffix) — showing less from \(creatorName)\(levelTag)"
        }

        do {
            try await repairThemeForSkippedVideo(
                theme: theme,
                existingSlots: snapshot,
                videoId: videoId,
                now: now
            )
        } catch {
            restoreDisplacedCreators(previousDisplaced)
            if undoRecord.didWriteSessionSkip {
                if let prior = undoRecord.previousSessionSkipUntil {
                    sessionSkippedUntilByVideoId[videoId] = prior
                } else {
                    sessionSkippedUntilByVideoId.removeValue(forKey: videoId)
                }
            }
            if undoRecord.didWriteSnooze {
                if var snoozes = try? await loadSnoozedVideosMap() {
                    if let prior = undoRecord.previousSnoozeUntil {
                        snoozes[videoId] = prior
                    } else {
                        snoozes.removeValue(forKey: videoId)
                    }
                    try? await saveSnoozedVideosMap(snoozes, now: now)
                }
            }
            if undoRecord.didDismissVideo {
                try? await store.setVideoDismissed(videoId: videoId, isDismissed: undoRecord.previousDismissedState)
            }
            if undoRecord.didUpdateShowLessLevel, let channelId = priorVideo?.channelId {
                _ = try? await store.updateCurationSettings(now: now) { current in
                    var updated = current
                    if undoRecord.previousShowLessLevel > 0 {
                        updated.channelShowLessLevels[channelId] = undoRecord.previousShowLessLevel
                    } else {
                        updated.channelShowLessLevels.removeValue(forKey: channelId)
                    }
                    return updated
                }
            }
            if undoRecord.didWriteShowLessInteraction {
                try? await store.deleteVideoInteraction(videoId: videoId, kind: .showLess)
            }
            throw error
        }

        if let channelId = priorVideo?.channelId, scope != .showLessFromChannel {
            let interactionKind: VideoInteractionKind
            switch scope {
            case .once: interactionKind = .quickSkip
            case .thirtyDays: interactionKind = .snooze
            case .forever: interactionKind = .dismiss
            case .showLessFromChannel: interactionKind = .showLess
            }
            try? await store.recordVideoInteraction(
                VideoInteractionSignal(
                    videoId: videoId,
                    channelId: channelId,
                    kind: interactionKind,
                    recordedAt: now
                )
            )
        }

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
        try await acquireMutationGate()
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
        let previousDismissed = priorVideo?.isDismissed ?? false
        let previousDisplaced = [themeId: recentlyDisplacedCreatorsByTheme[themeId] ?? []]
        let expiresAt = now + ConfigConstants.curationActionUndoWindowSec

        try await store.setVideoDismissed(videoId: videoId, isDismissed: true)

        do {
            try await repairThemeForSkippedVideo(
                theme: theme,
                existingSlots: snapshot,
                videoId: videoId,
                now: now
            )
        } catch {
            restoreDisplacedCreators(previousDisplaced)
            try? await store.setVideoDismissed(videoId: videoId, isDismissed: previousDismissed)
            throw error
        }

        if let channelId = priorVideo?.channelId {
            try? await store.recordVideoInteraction(
                VideoInteractionSignal(
                    videoId: videoId,
                    channelId: channelId,
                    kind: .dismiss,
                    recordedAt: now
                )
            )
        }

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
                mutatedThemeIds: [themeId],
                didDismissVideo: true,
                previousDismissedState: previousDismissed,
                previousDisplacedCreatorsByTheme: previousDisplaced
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
        try await acquireMutationGate()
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
        let previousDisplaced = [themeId: recentlyDisplacedCreatorsByTheme[themeId] ?? []]

        try await store.excludeChannel(channelId, fromTheme: themeId, excludedAt: now)

        let affectedCurrentVideoId: String?
        let didMutateSlots: Bool
        do {
            var shared = try await loadSharedSnapshot(now: now)
            var videoIdsToLoad = snapshot.map(\.videoId)
            if let currentVideoId {
                videoIdsToLoad.append(currentVideoId)
            }
            try await ensureVideosLoaded(videoIdsToLoad, into: &shared)
            affectedCurrentVideoId = resolveAffectedCurrentVideoId(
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

            if let firstAffected {
                let deleteFrom = firstAffected.startTime
                let preserved = orderedSnapshot.filter { $0.startTime < deleteFrom }
                let maxPreservedEnd = preserved.map(\.endTime).max() ?? deleteFrom
                let packStart = max(now, max(deleteFrom, maxPreservedEnd))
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
                // Reuse already-loaded `shared` snapshot instead of calling `loadSharedSnapshot` a second time.
                let preserved = orderedSnapshot.filter { $0.startTime < now }
                let target = ThemeRepairTarget(
                    theme: theme,
                    deleteFrom: now,
                    packStart: now,
                    preservedSlots: preserved,
                    startingSlotIndex: 0
                )
                try await executeRepairTargets(
                    [target],
                    shared: shared,
                    extraExcludedVideoIds: [affectedCurrentVideoId],
                    extraExcludedChannelIds: [channelId],
                    now: now
                )
                didMutateSlots = true
            } else {
                didMutateSlots = false
            }
        } catch {
            restoreDisplacedCreators(previousDisplaced)
            if didAddExclusion {
                try? await store.removeExcludedChannel(channelId, fromTheme: themeId)
            }
            throw error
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
                mutatedThemeIds: didMutateSlots ? [themeId] : [],
                didAddThemeExclusion: didAddExclusion,
                previousDisplacedCreatorsByTheme: previousDisplaced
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
        try await acquireMutationGate()
        defer { releaseMutationGate() }
        try Task.checkCancellation()

        let channel = try await store.fetchChannel(id: channelId)
        let wasPreviouslyBlocked = channel?.isBlocked ?? false
        let allThemes = try await store.fetchAllThemes()

        try await store.setChannelBlocked(channelId: channelId, isBlocked: true)

        var previousSlotsSnapshot: [EPGSlot] = []
        var mutatedThemeIds: [String] = []
        let affectedCurrentVideoId: String?
        let didMutateSlots: Bool

        do {
            var shared = try await loadSharedSnapshot(now: now)
            if let currentVideoId {
                try await ensureVideosLoaded([currentVideoId], into: &shared)
            }
            affectedCurrentVideoId = resolveAffectedCurrentVideoId(
                currentVideoId,
                channelId: channelId,
                videosById: shared.videosById
            )

            var targets: [ThemeRepairTarget] = []

            for theme in allThemes {
                try Task.checkCancellation()

                let existingSlots = try await store.fetchSlots(
                    forTheme: theme.themeId,
                    from: Int.min,
                    to: Int.max
                ).sorted { $0.startTime < $1.startTime }

                try await ensureVideosLoaded(existingSlots.map(\.videoId), into: &shared)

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
                    let displacedPrecedingChannelIds: [String] = {
                        guard let affectedStart = firstAffected?.startTime else { return [] }
                        return replaced
                            .filter { $0.startTime < affectedStart }
                            .sorted { $0.startTime < $1.startTime }
                            .compactMap { shared.videosById[$0.videoId]?.channelId }
                    }()
                    previousSlotsSnapshot.append(contentsOf: existingSlots)
                    mutatedThemeIds.append(theme.themeId)
                    targets.append(
                        ThemeRepairTarget(
                            theme: theme,
                            deleteFrom: earliestStart,
                            packStart: now,
                            preservedSlots: preserved,
                            startingSlotIndex: 0,
                            extraRecentChannelIds: displacedPrecedingChannelIds
                        )
                    )
                } else if let firstAffected {
                    previousSlotsSnapshot.append(contentsOf: existingSlots)
                    mutatedThemeIds.append(theme.themeId)
                    let deleteFrom = firstAffected.startTime
                    let preserved = existingSlots.filter { $0.startTime < deleteFrom }
                    let maxPreservedEnd = preserved.map(\.endTime).max() ?? deleteFrom
                    let packStart = max(now, max(deleteFrom, maxPreservedEnd))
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

            didMutateSlots = !targets.isEmpty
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
        } catch {
            if !wasPreviouslyBlocked {
                try? await store.setChannelBlocked(channelId: channelId, isBlocked: false)
            }
            if !mutatedThemeIds.isEmpty {
                let grouped = Dictionary(grouping: previousSlotsSnapshot, by: \.themeId)
                for themeId in mutatedThemeIds {
                    let priorSlots = (grouped[themeId] ?? []).sorted { $0.startTime < $1.startTime }
                    try? await store.replaceAllSlots(forTheme: themeId, with: priorSlots)
                }
            }
            throw error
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
                mutatedThemeIds: mutatedThemeIds,
                wasChannelPreviouslyBlocked: wasPreviouslyBlocked
            ),
            for: action.id,
            now: now
        )
        return action
    }

    public func undoCurationAction(_ action: CurationUndoAction, now: Int) async throws {
        try await acquireMutationGate()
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

        // Retain the UndoRecord until all store writes succeed so retries after a transient error
        // or cancellation still have the exact metadata delta.
        let record = undoRecords[action.id]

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
                    if record.didWriteShowLessInteraction {
                        try? await store.deleteVideoInteraction(videoId: videoId, kind: .showLess)
                    }
                }
                if record.didUpdateShowLessLevel, let channelId = action.channelId {
                    _ = try await store.updateCurationSettings(now: now) { current in
                        var updated = current
                        if record.previousShowLessLevel > 0 {
                            updated.channelShowLessLevels[channelId] = record.previousShowLessLevel
                        } else {
                            updated.channelShowLessLevels.removeValue(forKey: channelId)
                        }
                        return updated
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
            let themeIdsToRestore: [String]
            if let record, !record.mutatedThemeIds.isEmpty {
                themeIdsToRestore = Array(Set(record.mutatedThemeIds).union(groupedByTheme.keys)).sorted()
            } else if !groupedByTheme.isEmpty {
                themeIdsToRestore = groupedByTheme.keys.sorted()
            } else if let record, record.didMutateSlots, let themeId = action.themeId {
                themeIdsToRestore = [themeId]
            } else {
                themeIdsToRestore = []
            }
            for themeId in themeIdsToRestore {
                let sortedSlots = (groupedByTheme[themeId] ?? []).sorted { lhs, rhs in
                    lhs.startTime < rhs.startTime
                }
                try await store.replaceAllSlots(forTheme: themeId, with: sortedSlots)
            }
        }

        if let record, !record.previousDisplacedCreatorsByTheme.isEmpty {
            restoreDisplacedCreators(record.previousDisplacedCreatorsByTheme)
        }
        removeUndoRecord(for: action.id)
        markUndoActionApplied(action.id)
    }

    public func replaceUnplayableVideo(
        themeId: String,
        videoId: String,
        now: Int
    ) async throws -> EPGSlot? {
        try await acquireMutationGate()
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
        let priorVideo = try await store.fetchVideo(id: videoId)
        let previousUnavailable = priorVideo?.isUnavailable ?? false
        let previousDisplaced = [themeId: recentlyDisplacedCreatorsByTheme[themeId] ?? []]

        try await store.setVideoUnavailable(videoId: videoId, isUnavailable: true)

        do {
            try await repairThemeImmediatelyFromNow(
                theme: theme,
                existingSlots: existingSlots,
                extraExcludedVideoIds: [videoId],
                now: now
            )
        } catch {
            restoreDisplacedCreators(previousDisplaced)
            try? await store.setVideoUnavailable(videoId: videoId, isUnavailable: previousUnavailable)
            throw error
        }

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
        guard theme.isActive else {
            try await store.replaceSlots(forTheme: theme.themeId, fromStartTime: slotStartTime, with: [])
            return
        }

        let preserved = existingSlots
            .filter { $0.startTime < slotStartTime }
            .sorted { $0.startTime < $1.startTime }
        let maxPreservedEnd = preserved.map(\.endTime).max() ?? slotStartTime
        let packStart = max(now, max(slotStartTime, maxPreservedEnd))
        let startingSlotIndex = preserved.filter { $0.endTime > now }.count
        var shared = try await loadSharedSnapshot(now: now)
        try await ensureVideosLoaded(existingSlots.map(\.videoId), into: &shared)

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
        let ordered = existingSlots.sorted { $0.startTime < $1.startTime }
        let replaced = ordered.filter { $0.endTime > now }
        let deleteFrom = replaced.map(\.startTime).min() ?? now

        guard theme.isActive else {
            try await store.replaceSlots(forTheme: theme.themeId, fromStartTime: deleteFrom, with: [])
            return
        }

        let preserved = ordered.filter { $0.endTime <= now }
        var shared = try await loadSharedSnapshot(now: now)
        try await ensureVideosLoaded(ordered.map(\.videoId), into: &shared)
        try await ensureVideosLoaded(extraExcludedVideoIds, into: &shared)

        // Record the replaced airing slot's channelId in the per-theme ring buffer so consecutive
        // skips, dismissals, or unplayable replacements never ping-pong between two creators.
        let replacedAiringChannelId: String? = {
            if let airingSlot = replaced.first(where: { $0.isAiring(at: now) }),
               let channelId = shared.videosById[airingSlot.videoId]?.channelId {
                return channelId
            }
            if extraExcludedVideoIds.count == 1,
               let skippedId = extraExcludedVideoIds.first,
               let channelId = shared.videosById[skippedId]?.channelId {
                return channelId
            }
            return nil
        }()
        if let replacedAiringChannelId {
            recordDisplacedCreator(replacedAiringChannelId, themeId: theme.themeId, now: now)
        }
        let displacedRecent = recentDisplacedCreatorIds(forTheme: theme.themeId, now: now)

        let target = ThemeRepairTarget(
            theme: theme,
            deleteFrom: deleteFrom,
            packStart: now,
            preservedSlots: preserved,
            startingSlotIndex: 0,
            extraRecentChannelIds: displacedRecent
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
        now: Int,
        regeneration: RegenerationOptions? = nil
    ) async throws {
        guard !targets.isEmpty else { return }

        let hasActiveTargets = targets.contains { $0.theme.isActive }
        var dedupVideoIds: Set<String> = []

        if hasActiveTargets {
            let dedupWindowSec = ConfigConstants.scheduleDedupHours * 3600
            let allDedupSlots = try await store.fetchAllSlots(
                from: now - dedupWindowSec,
                to: now + dedupWindowSec
            )

            let replacedCutoffsByTheme: [String: Int] = Dictionary(
                uniqueKeysWithValues: targets.map { ($0.theme.themeId, $0.deleteFrom) }
            )

            // Exclude slots that are actively being rebuilt/replaced from the 72h dedup set.
            for slot in allDedupSlots {
                if let cutoff = replacedCutoffsByTheme[slot.themeId], slot.startTime >= cutoff {
                    continue
                }
                dedupVideoIds.insert(slot.videoId)
            }
        }

        let horizonEnd = now + ConfigConstants.epgFutureHorizonSec
        var plannedWrites: [(themeId: String, deleteFrom: Int, slots: [EPGSlot])] = []
        plannedWrites.reserveCapacity(targets.count)

        // Compute all theme schedules before mutating SQLite so mid-computation cancellation
        // never leaves partially rewritten themes persisted on disk.
        for target in targets {
            try Task.checkCancellation()

            guard target.theme.isActive else {
                plannedWrites.append((themeId: target.theme.themeId, deleteFrom: target.deleteFrom, slots: []))
                continue
            }

            let recentChannelEntries = recentChannelEntriesForPacking(
                preservedSlots: target.preservedSlots,
                extraRecentChannelIds: target.extraRecentChannelIds,
                shared: shared,
                packStart: target.packStart,
                now: now
            )

            let preservedSameDayVideos = target.preservedSlots
                .filter { $0.endTime > now - 86_400 }
                .compactMap { shared.videosById[$0.videoId] }

            let newSlots = try await packSlots(
                for: target.theme,
                shared: shared,
                scheduledVideoIds: dedupVideoIds,
                extraExcludedVideoIds: extraExcludedVideoIds,
                extraExcludedChannelIds: extraExcludedChannelIds,
                recentChannelEntries: recentChannelEntries,
                preservedSameDayVideos: preservedSameDayVideos,
                packStart: target.packStart,
                horizonEnd: horizonEnd,
                now: now,
                startingSlotIndex: target.startingSlotIndex,
                regeneration: regeneration
            )

            plannedWrites.append((themeId: target.theme.themeId, deleteFrom: target.deleteFrom, slots: newSlots))
            for slot in newSlots {
                dedupVideoIds.insert(slot.videoId)
            }
        }

        // Check cancellation once BEFORE committing planned multi-theme writes so partial writes cannot break 72h dedup.
        try Task.checkCancellation()
        for write in plannedWrites {
            try await store.replaceSlots(
                forTheme: write.themeId,
                fromStartTime: write.deleteFrom,
                with: write.slots
            )
        }
    }

    /// Persists user-initiated timeline adjustments (`GuideViewModel` tuning, swapping, or auto-advance)
    /// under `EPGScheduler`'s serialized mutation gate so they never race with `ensureRollingSchedule` / `rebuildSchedule`.
    @discardableResult
    public func persistThemeSlotsPreservingPast(
        themeId: String,
        newSlots: [EPGSlot],
        now: Int
    ) async throws -> Bool {
        try await acquireMutationGate()
        defer { releaseMutationGate() }

        let existing = try await store.fetchSlots(
            forTheme: themeId,
            from: Int.min,
            to: Int.max
        )
        let sortedNew = newSlots.sorted { $0.startTime < $1.startTime }
        let cutoffStart = sortedNew.first?.startTime ?? now
        let pastRetentionCutoff = now - ConfigConstants.epgPastHorizonSec

        var merged: [EPGSlot] = []
        merged.reserveCapacity(existing.count + sortedNew.count)
        for slot in existing where slot.startTime < cutoffStart && slot.endTime >= pastRetentionCutoff {
            var clipped = slot
            if clipped.endTime > cutoffStart {
                clipped.endTime = cutoffStart
            }
            if clipped.endTime > clipped.startTime {
                merged.append(clipped)
            }
        }
        merged.append(contentsOf: sortedNew)
        merged.sort { $0.startTime < $1.startTime }
        try await store.replaceAllSlots(forTheme: themeId, with: merged)
        return true
    }

    private func loadSharedSnapshot(now: Int) async throws -> SharedScheduleSnapshot {
        let settings = try await store.fetchCurationSettings()
        let candidateVideos = try await store.fetchCandidateVideos()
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

        var videosById = Dictionary(uniqueKeysWithValues: candidateVideos.map { ($0.videoId, $0) })
        let recentWatchCutoff = now - ConfigConstants.epgPastHorizonSec
        var recentLocalWatchEvents: [(watchedAt: Int, videoId: String)] = []
        var missingWatchedIds: Set<String> = []
        let sortedWatchForAffinity = allWatchHistory.sorted { $0.watchedAt > $1.watchedAt }
        for (idx, entry) in sortedWatchForAffinity.enumerated() {
            if idx < 600, videosById[entry.videoId] == nil {
                missingWatchedIds.insert(entry.videoId)
            }
            guard (entry.source == .local || entry.source == .tvos),
                  entry.watchedAt >= recentWatchCutoff,
                  entry.watchedAt <= now + 60 else {
                continue
            }
            recentLocalWatchEvents.append((watchedAt: entry.watchedAt, videoId: entry.videoId))
            if videosById[entry.videoId] == nil {
                missingWatchedIds.insert(entry.videoId)
            }
        }
        recentLocalWatchEvents.sort { lhs, rhs in
            if lhs.watchedAt != rhs.watchedAt { return lhs.watchedAt < rhs.watchedAt }
            return lhs.videoId < rhs.videoId
        }
        if !missingWatchedIds.isEmpty {
            let fetchedWatched = try await store.fetchVideos(ids: Array(missingWatchedIds))
            for video in fetchedWatched {
                videosById[video.videoId] = video
            }
        }

        let signalCutoff = now - ConfigConstants.feedSignalRetentionSec
        let feedSignals = (try? await store.fetchAllFeedSignals(since: signalCutoff)) ?? []
        let smartAssignments = (try? await store.fetchAllSmartThemeAssignments()) ?? []
        let interactions = (try? await store.fetchVideoInteractions(since: now - 180 * 86_400)) ?? []

        var smartAssignedVideoIdsByTheme: [String: Set<String>] = [:]
        if settings.autoRouteFeedVideosToThemes {
            let hybridThreshold = GeminiRoutingThresholds(
                primaryMinProbability: settings.geminiMinProbability
            ).hybridMinBlendedConfidence
            for assignment in smartAssignments {
                let passesThreshold: Bool
                switch assignment.source {
                case .localHeuristic:
                    passesThreshold = assignment.confidence >= ConfigConstants.smartThemeMinConfidence
                case .geminiDecisions:
                    passesThreshold = settings.geminiDecisionsEnabled
                        && assignment.confidence >= settings.geminiMinProbability
                case .hybrid:
                    // When Gemini is turned OFF, exclude all Gemini-backed assignments cleanly.
                    passesThreshold = settings.geminiDecisionsEnabled
                        && assignment.confidence >= hybridThreshold
                }
                if passesThreshold {
                    smartAssignedVideoIdsByTheme[assignment.themeId, default: []].insert(assignment.videoId)
                }
            }
        }

        let personalizationProfile = personalizationEngine.buildProfile(
            watchHistory: allWatchHistory,
            videosById: videosById,
            feedSignals: feedSignals,
            interactions: interactions,
            now: now
        )

        var watchedTodayVideos: [Video] = []
        var geminiStoryVerdictsByPair: [String: Bool] = [:]
        if settings.avoidDuplicateStoriesSameDay {
            let todayCutoff = now - 86_400
            var seenTodayIds: Set<String> = []
            for entry in sortedWatchForAffinity {
                guard entry.watchedAt >= todayCutoff, entry.watchedAt <= now + 60 else { continue }
                guard entry.isConsideredWatched(settings: settings) else { continue }
                if seenTodayIds.insert(entry.videoId).inserted, let video = videosById[entry.videoId] {
                    watchedTodayVideos.append(video)
                    if watchedTodayVideos.count >= 40 { break }
                }
            }

            if settings.geminiDecisionsEnabled {
                // Single indexed range scan on `(model, evaluated_at)` instead of 50 chunked 800-param OR queries!
                let pairCutoff = now - GeminiStoryDeduplicator.pairCacheRetentionSec
                let cachedPairs = (try? await store.fetchRecentGeminiStoryPairs(
                    model: settings.geminiDecisionsModel,
                    since: pairCutoff
                )) ?? []
                for entry in cachedPairs {
                    if let authoritative = SameDayStoryMatcher.authoritativeVerdict(for: entry) {
                        geminiStoryVerdictsByPair[entry.canonicalPairKey] = authoritative
                    }
                }
            }
        }

        var syntheticFlaggedVideoIds: Set<String> = []
        if settings.filterSyntheticAndFakeStories && settings.geminiDecisionsEnabled {
            syntheticFlaggedVideoIds = (try? await store.fetchGeminiSyntheticFlaggedVideoIds(
                belowAuthenticityProb: ConfigConstants.geminiMinAuthenticityProbability,
                model: settings.geminiDecisionsModel,
                since: now - ConfigConstants.geminiCacheNegativeTTLSec
            )) ?? []
        }

        return SharedScheduleSnapshot(
            settings: settings,
            candidateVideos: candidateVideos,
            videosById: videosById,
            channelsById: Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) }),
            watchHistoryByVideoId: Dictionary(uniqueKeysWithValues: allWatchHistory.map { ($0.videoId, $0) }),
            recentLocalWatchEvents: recentLocalWatchEvents,
            activeSnoozedVideoIds: activeSnoozed,
            feedSignalsByVideoId: personalizationProfile.feedSignalsByVideoId,
            smartAssignedVideoIdsByTheme: smartAssignedVideoIdsByTheme,
            personalizationProfile: personalizationProfile,
            watchedTodayVideos: watchedTodayVideos,
            geminiStoryVerdictsByPair: geminiStoryVerdictsByPair,
            syntheticFlaggedVideoIds: syntheticFlaggedVideoIds
        )
    }

    private func ensureVideosLoaded<S: Sequence>(
        _ videoIds: S,
        into shared: inout SharedScheduleSnapshot
    ) async throws where S.Element == String {
        var missingIds: Set<String> = []
        for videoId in videoIds where shared.videosById[videoId] == nil {
            missingIds.insert(videoId)
        }
        guard !missingIds.isEmpty else { return }

        let fetched = try await store.fetchVideos(ids: Array(missingIds))
        for video in fetched {
            shared.videosById[video.videoId] = video
        }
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

    private func recordDisplacedCreator(_ channelId: String, themeId: String, now: Int) {
        let cutoff = now - ConfigConstants.epgPastHorizonSec
        var entries = (recentlyDisplacedCreatorsByTheme[themeId] ?? []).filter { $0.displacedAt >= cutoff }
        if entries.last?.channelId != channelId {
            entries.append(DisplacedCreatorEntry(channelId: channelId, displacedAt: now))
        } else if !entries.isEmpty {
            entries[entries.count - 1] = DisplacedCreatorEntry(channelId: channelId, displacedAt: now)
        }
        if entries.count > Self.maxDisplacedCreatorsPerTheme {
            entries.removeFirst(entries.count - Self.maxDisplacedCreatorsPerTheme)
        }
        recentlyDisplacedCreatorsByTheme[themeId] = entries
    }

    private func recentDisplacedCreatorIds(forTheme themeId: String, now: Int) -> [String] {
        let cutoff = now - ConfigConstants.epgPastHorizonSec
        let pruned = (recentlyDisplacedCreatorsByTheme[themeId] ?? []).filter { $0.displacedAt >= cutoff }
        if pruned.isEmpty {
            recentlyDisplacedCreatorsByTheme.removeValue(forKey: themeId)
            return []
        }
        recentlyDisplacedCreatorsByTheme[themeId] = pruned
        return pruned.map(\.channelId)
    }

    private func restoreDisplacedCreators(_ snapshot: [String: [DisplacedCreatorEntry]]) {
        for (themeId, entries) in snapshot {
            if entries.isEmpty {
                recentlyDisplacedCreatorsByTheme.removeValue(forKey: themeId)
            } else {
                recentlyDisplacedCreatorsByTheme[themeId] = entries
            }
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

    private func isSlotHardIneligible(
        _ slot: EPGSlot,
        theme: Theme,
        themeChannelIds: Set<String>,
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
        if shared.settings.avoidLivestreamsAndReplays,
           slot.themeId != SpecialThemeIDs.watchLater,
           LivestreamFilter.isLivestreamOrReplay(video: video) {
            return true
        }
        let channel = shared.channelsById[video.channelId]
        if channel?.isBlocked == true {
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
        if slot.themeId != SpecialThemeIDs.watchLater,
           shared.settings.preferredVideoLanguage != .any,
           !VideoLanguageFilter.matches(video: video, preferredLanguage: shared.settings.preferredVideoLanguage) {
            return true
        }
        // Mirror CandidateFilter Rule 4c identically: pass `theme:` and exempt Watch Later, subscribed, & assigned creators.
        if shared.settings.filterSyntheticAndFakeStories,
           slot.themeId != SpecialThemeIDs.watchLater,
           channel?.isSubscribed != true,
           !themeChannelIds.contains(video.channelId) {
            if shared.syntheticFlaggedVideoIds.contains(video.videoId)
                || SyntheticStoryFilter.isLikelySyntheticOrFakeStory(
                    video: video,
                    channelTitle: channel?.title,
                    theme: theme
                ) {
                return true
            }
        }
        return false
    }

    /// Builds chronological trailing channel entries immediately preceding `packStart`, merging:
    /// 1. Preceding preserved EPG slots on this theme within `epgPastHorizonSec` (kept positionally so
    ///    exhausted creators remain true slot-distance spacers),
    /// 2. Pre-sorted recent local watch history (`source == .local || .tvos`) within `epgPastHorizonSec`
    ///    when packing near live `now` (`packStart <= now + 60`), and
    /// 3. Explicit `extraRecentChannelIds` (e.g., recently skipped/dismissed/replaced airing creators).
    private func recentChannelEntriesForPacking(
        preservedSlots: [EPGSlot],
        extraRecentChannelIds: [String],
        shared: SharedScheduleSnapshot,
        packStart: Int,
        now: Int
    ) -> [RecentChannelEntry] {
        var entries: [(timestamp: Int, order: Int, channelId: String, isPositional: Bool)] = []
        var nextOrder = 0

        let cooldownCutoff = now - ConfigConstants.epgPastHorizonSec
        let orderedPreserved = preservedSlots
            .filter { $0.endTime > cooldownCutoff }
            .sorted { $0.startTime < $1.startTime }
        for slot in orderedPreserved {
            guard let channelId = shared.videosById[slot.videoId]?.channelId else { continue }
            entries.append((timestamp: slot.endTime, order: nextOrder, channelId: channelId, isPositional: true))
            nextOrder += 1
        }

        if packStart <= now + 60 {
            for event in shared.recentLocalWatchEvents {
                guard let channelId = shared.videosById[event.videoId]?.channelId else { continue }
                entries.append((timestamp: event.watchedAt, order: nextOrder, channelId: channelId, isPositional: false))
                nextOrder += 1
            }
        }

        let extraTimestamp = max(now, packStart) + 1
        for channelId in extraRecentChannelIds {
            entries.append((timestamp: extraTimestamp, order: nextOrder, channelId: channelId, isPositional: false))
            nextOrder += 1
        }

        entries.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return lhs.order < rhs.order
        }

        return entries.map { RecentChannelEntry(channelId: $0.channelId, isPositionalTimelineSlot: $0.isPositional) }
    }

    private func packSlots(
        for theme: Theme,
        shared: SharedScheduleSnapshot,
        scheduledVideoIds: Set<String>,
        extraExcludedVideoIds: Set<String>,
        extraExcludedChannelIds: Set<String> = [],
        recentChannelEntries: [RecentChannelEntry],
        preservedSameDayVideos: [Video] = [],
        packStart: Int,
        horizonEnd: Int,
        now: Int,
        startingSlotIndex: Int,
        regeneration: RegenerationOptions? = nil
    ) async throws -> [EPGSlot] {
        guard packStart < horizonEnd else { return [] }

        guard let regen = regeneration else {
            return try await packSlotsSinglePass(
                for: theme,
                shared: shared,
                scheduledVideoIds: scheduledVideoIds,
                extraExcludedVideoIds: extraExcludedVideoIds,
                extraExcludedChannelIds: extraExcludedChannelIds,
                recentChannelEntries: recentChannelEntries,
                preservedSameDayVideos: preservedSameDayVideos,
                packStart: packStart,
                horizonEnd: horizonEnd,
                now: now,
                startingSlotIndex: startingSlotIndex,
                regenerationSeed: nil,
                jitterAmplitude: DeterministicPRNG.defaultJitterAmplitude
            ).slots
        }

        // Pass 1: Strictly prefer brand-new videos not present in the previous schedule.
        let pass1 = try await packSlotsSinglePass(
            for: theme,
            shared: shared,
            scheduledVideoIds: scheduledVideoIds,
            extraExcludedVideoIds: extraExcludedVideoIds.union(regen.preferredExcludedVideoIds),
            extraExcludedChannelIds: extraExcludedChannelIds,
            recentChannelEntries: recentChannelEntries,
            preservedSameDayVideos: preservedSameDayVideos,
            packStart: packStart,
            horizonEnd: horizonEnd,
            now: now,
            startingSlotIndex: startingSlotIndex,
            regenerationSeed: regen.seed,
            jitterAmplitude: regen.shuffleJitterAmplitude
        )

        // Pass 2: Only if Pass 1 could not fill the full 24h horizon, backfill remaining hours
        // with reshuffled prior videos so small channels never end up sparse or empty.
        guard pass1.endCursor < horizonEnd, !regen.preferredExcludedVideoIds.isEmpty else {
            return pass1.slots
        }

        let pass1Picked = Set(pass1.slots.map(\.videoId))
        let pass2RecentEntries: [RecentChannelEntry] = pass1.trailingChannelIds.isEmpty
            ? recentChannelEntries
            : pass1.trailingChannelIds.map { RecentChannelEntry(channelId: $0, isPositionalTimelineSlot: true) }
        let pass1Videos = pass1.slots.compactMap { shared.videosById[$0.videoId] }

        let pass2 = try await packSlotsSinglePass(
            for: theme,
            shared: shared,
            scheduledVideoIds: scheduledVideoIds.union(pass1Picked),
            extraExcludedVideoIds: extraExcludedVideoIds,
            extraExcludedChannelIds: extraExcludedChannelIds,
            recentChannelEntries: pass2RecentEntries,
            preservedSameDayVideos: preservedSameDayVideos + pass1Videos,
            packStart: pass1.endCursor,
            horizonEnd: horizonEnd,
            now: now,
            startingSlotIndex: pass1.nextSlotIndex,
            regenerationSeed: regen.seed ^ 0xA5A5_5A5A_F0F0_0F0F,
            jitterAmplitude: regen.shuffleJitterAmplitude
        )
        return pass1.slots + pass2.slots
    }

    private func packSlotsSinglePass(
        for theme: Theme,
        shared: SharedScheduleSnapshot,
        scheduledVideoIds: Set<String>,
        extraExcludedVideoIds: Set<String>,
        extraExcludedChannelIds: Set<String> = [],
        recentChannelEntries: [RecentChannelEntry],
        preservedSameDayVideos: [Video] = [],
        packStart: Int,
        horizonEnd: Int,
        now: Int,
        startingSlotIndex: Int,
        regenerationSeed: UInt64?,
        jitterAmplitude: Double
    ) async throws -> (slots: [EPGSlot], endCursor: Int, nextSlotIndex: Int, trailingChannelIds: [String]) {
        guard packStart < horizonEnd else {
            return (slots: [], endCursor: packStart, nextSlotIndex: startingSlotIndex, trailingChannelIds: [])
        }

        let themeChannelIds = try await store.fetchChannelIds(forTheme: theme.themeId)
        let excludedChannelIds = try await store.fetchExcludedChannelIds(forTheme: theme.themeId)
            .union(extraExcludedChannelIds)
        let keywordRules = try await store.fetchKeywordRules(forTheme: theme.themeId)

        let filterResult = candidateFilter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: shared.candidateVideos,
                channelsById: shared.channelsById,
                themeChannelIds: themeChannelIds,
                excludedChannelIds: excludedChannelIds,
                keywordRules: keywordRules,
                watchHistoryByVideoId: shared.watchHistoryByVideoId,
                scheduledVideoIds: scheduledVideoIds,
                settings: shared.settings,
                now: now,
                extraExcludedVideoIds: extraExcludedVideoIds.union(shared.activeSnoozedVideoIds),
                feedSignalsByVideoId: shared.feedSignalsByVideoId,
                smartAssignedVideoIds: shared.smartAssignedVideoIdsByTheme[theme.themeId] ?? [],
                syntheticFlaggedVideoIds: shared.syntheticFlaggedVideoIds
            )
        )

        guard !filterResult.candidates.isEmpty else {
            return (slots: [], endCursor: packStart, nextSlotIndex: startingSlotIndex, trailingChannelIds: [])
        }

        // Step 2: Partition into P_sub and P_disc; when p_sub >= 1.0 on regular channels,
        // strictly exclude P_disc. Dedicated smart feed channels (For You & Watch Later)
        // evaluate all feed-qualified candidates in a unified pool ranked by personalization.
        let isDedicatedFeedChannel = SpecialThemeIDs.isDedicatedFeedChannel(theme.themeId)
        let pSubSetting = isDedicatedFeedChannel ? 1.0 : shared.settings.preferSubscribedRatio
        var subVideos: [Video] = []
        var discVideos: [Video] = []

        if isDedicatedFeedChannel {
            subVideos = filterResult.candidates
        } else {
            for video in filterResult.candidates {
                let isSubscribed = shared.channelsById[video.channelId]?.isSubscribed ?? false
                if isSubscribed {
                    subVideos.append(video)
                } else if pSubSetting < 1.0 {
                    discVideos.append(video)
                }
            }
        }

        let eligiblePool: [Video]
        if discVideos.isEmpty {
            eligiblePool = subVideos
        } else if subVideos.isEmpty {
            eligiblePool = discVideos
        } else {
            eligiblePool = subVideos + discVideos
        }
        guard !eligiblePool.isEmpty else {
            return (slots: [], endCursor: packStart, nextSlotIndex: startingSlotIndex, trailingChannelIds: [])
        }

        // Step 3: Compute theme-wide base score components once over the eligible candidate pool.
        let baseComponents = scorer.computeBaseComponents(
            for: eligiblePool,
            channelsById: shared.channelsById,
            viewPriority: shared.settings.viewPriority,
            activeRecencyWindow: filterResult.effectiveRecencyWindow,
            now: now,
            personalization: shared.personalizationProfile,
            personalizationStrength: shared.settings.personalizationStrength,
            channelShowLessLevels: shared.settings.channelShowLessLevels
        )

        func makePreSortedPool(_ videos: [Video]) -> [PreSortedCandidate] {
            var pool: [PreSortedCandidate] = []
            pool.reserveCapacity(videos.count)
            for video in videos {
                guard let components = baseComponents[video.videoId] else { continue }
                pool.append(PreSortedCandidate(video: video, baseScore: components.baseScore))
            }
            pool.sort { lhs, rhs in
                if lhs.baseScore != rhs.baseScore {
                    return lhs.baseScore > rhs.baseScore
                }
                if lhs.video.publishedAt != rhs.video.publishedAt {
                    return lhs.video.publishedAt > rhs.video.publishedAt
                }
                return lhs.video.videoId < rhs.video.videoId
            }
            return pool
        }

        let subPool = makePreSortedPool(subVideos)
        let discPool = makePreSortedPool(discVideos)
        guard !subPool.isEmpty || !discPool.isEmpty else {
            return (slots: [], endCursor: packStart, nextSlotIndex: startingSlotIndex, trailingChannelIds: [])
        }

        var subConsumed = Array(repeating: false, count: subPool.count)
        var discConsumed = Array(repeating: false, count: discPool.count)
        var remainingSubCount = subPool.count
        var remainingDiscCount = discPool.count
        var remainingSubByChannel: [String: Int] = [:]
        remainingSubByChannel.reserveCapacity(subPool.count)
        for entry in subPool {
            remainingSubByChannel[entry.video.channelId, default: 0] += 1
        }
        var remainingDiscByChannel: [String: Int] = [:]
        remainingDiscByChannel.reserveCapacity(discPool.count)
        for entry in discPool {
            remainingDiscByChannel[entry.video.channelId, default: 0] += 1
        }
        var firstUnconsumedSub = 0
        var firstUnconsumedDisc = 0

        // Batch-fetch SponsorBlock segments for top candidates once per theme from local SQLite
        // instead of issuing N+1 per-slot queries or network I/O under the mutation gate.
        var cachedSegmentsByVideo: [String: [SponsorSegment]] = [:]
        var fetchedSegmentVideoIds: Set<String> = []
        if shared.settings.sponsorBlockEnabled {
            let batchLimit = 128
            var initialIds: [String] = []
            initialIds.reserveCapacity(min(subPool.count, batchLimit) + min(discPool.count, batchLimit))
            for entry in subPool.prefix(batchLimit) {
                initialIds.append(entry.video.videoId)
            }
            for entry in discPool.prefix(batchLimit) {
                initialIds.append(entry.video.videoId)
            }
            if !initialIds.isEmpty {
                cachedSegmentsByVideo = try await store.fetchSegments(forVideos: initialIds)
                fetchedSegmentVideoIds = Set(initialIds)
            }
        }

        let utcDateString = DeterministicPRNG.utcDateString(from: now)
        // Preserve positional timeline slots from `preservedSlots` even if a creator is exhausted
        // (so real intervening slot distance is never collapsed), while filtering displaced/evicted
        // extras to eligible creators so blocked/exhausted extras cannot steal cooldown slots.
        let eligibleChannelIds = Set(eligiblePool.map(\.channelId))
        var recentChannelIds: [String] = []
        recentChannelIds.reserveCapacity(recentChannelEntries.count)
        for entry in recentChannelEntries {
            if entry.isPositionalTimelineSlot {
                recentChannelIds.append(entry.channelId)
            } else if eligibleChannelIds.contains(entry.channelId),
                      recentChannelIds.last != entry.channelId {
                recentChannelIds.append(entry.channelId)
            }
        }
        var cursorTime = packStart
        var slotIndex = startingSlotIndex
        var packedSlots: [EPGSlot] = []

        // Track videos already watched or scheduled today on this channel via an O(tokens) inverted index
        // so different creators' videos covering the exact same crime story / event are not repeated on the same day.
        let avoidSameDayStories = shared.settings.avoidDuplicateStoriesSameDay
            && theme.themeId != SpecialThemeIDs.watchLater
        var sameDayStoryIndex: SameDayStoryMatcher.SameDayStoryIndex
        if avoidSameDayStories {
            var initialVideos: [Video] = []
            var seenStoryVidIds: Set<String> = []
            for v in shared.watchedTodayVideos + preservedSameDayVideos {
                if seenStoryVidIds.insert(v.videoId).inserted {
                    initialVideos.append(v)
                }
            }
            sameDayStoryIndex = SameDayStoryMatcher.SameDayStoryIndex(
                initialVideos: initialVideos,
                geminiVerdictsByPair: shared.geminiStoryVerdictsByPair
            )
        } else {
            sameDayStoryIndex = SameDayStoryMatcher.SameDayStoryIndex()
        }
        var pendingDurationUpdates: [(videoId: String, effectiveDurationSec: Int)] = []

        while cursorTime < horizonEnd && (remainingSubCount > 0 || remainingDiscCount > 0) {
            try Task.checkCancellation()

            let slotPrefix = DeterministicPRNG.slotSeedPrefix(
                utcDateString: utcDateString,
                themeId: theme.themeId,
                slotIndex: slotIndex,
                regenerationSeed: regenerationSeed
            )
            let jitterPrefix = DeterministicPRNG.jitterSeedPrefix(fromSlotPrefix: slotPrefix)

            // Step 2b: Deterministic p_sub pool selection for this slot.
            let preferSub: Bool
            if pSubSetting >= 1.0 {
                preferSub = true
            } else if pSubSetting <= 0.0 {
                preferSub = false
            } else {
                var poolPRNG = DeterministicPRNG(seed: slotPrefix)
                preferSub = poolPRNG.nextUnitDouble() < pSubSetting
            }

            let chosen: (isSub: Bool, index: Int, video: Video, score: Double)?
            if preferSub {
                chosen = selectBestCandidate(
                    primaryPool: subPool,
                    primaryConsumed: subConsumed,
                    primaryStartIndex: firstUnconsumedSub,
                    primaryRemainingTotal: remainingSubCount,
                    primaryRemainingByChannel: remainingSubByChannel,
                    primaryIsSub: true,
                    fallbackPool: discPool,
                    fallbackConsumed: discConsumed,
                    fallbackStartIndex: firstUnconsumedDisc,
                    fallbackRemainingTotal: remainingDiscCount,
                    fallbackRemainingByChannel: remainingDiscByChannel,
                    recentChannelIds: recentChannelIds,
                    dynamicCreatorVariety: shared.settings.dynamicCreatorVariety,
                    channelShowLessLevels: shared.settings.channelShowLessLevels,
                    avoidStoryConflicts: avoidSameDayStories,
                    sameDayStoryIndex: sameDayStoryIndex,
                    jitterPrefix: jitterPrefix,
                    jitterAmplitude: jitterAmplitude
                )
            } else {
                chosen = selectBestCandidate(
                    primaryPool: discPool,
                    primaryConsumed: discConsumed,
                    primaryStartIndex: firstUnconsumedDisc,
                    primaryRemainingTotal: remainingDiscCount,
                    primaryRemainingByChannel: remainingDiscByChannel,
                    primaryIsSub: false,
                    fallbackPool: subPool,
                    fallbackConsumed: subConsumed,
                    fallbackStartIndex: firstUnconsumedSub,
                    fallbackRemainingTotal: remainingSubCount,
                    fallbackRemainingByChannel: remainingSubByChannel,
                    recentChannelIds: recentChannelIds,
                    dynamicCreatorVariety: shared.settings.dynamicCreatorVariety,
                    channelShowLessLevels: shared.settings.channelShowLessLevels,
                    avoidStoryConflicts: avoidSameDayStories,
                    sameDayStoryIndex: sameDayStoryIndex,
                    jitterPrefix: jitterPrefix,
                    jitterAmplitude: jitterAmplitude
                )
            }

            guard let chosen else {
                break
            }

            // Mark selected candidate consumed in O(1) without shifting pool arrays.
            if chosen.isSub {
                subConsumed[chosen.index] = true
                remainingSubCount -= 1
                let chId = chosen.video.channelId
                if let count = remainingSubByChannel[chId], count > 1 {
                    remainingSubByChannel[chId] = count - 1
                } else {
                    remainingSubByChannel.removeValue(forKey: chId)
                }
                while firstUnconsumedSub < subPool.count && subConsumed[firstUnconsumedSub] {
                    firstUnconsumedSub += 1
                }
            } else {
                discConsumed[chosen.index] = true
                remainingDiscCount -= 1
                let chId = chosen.video.channelId
                if let count = remainingDiscByChannel[chId], count > 1 {
                    remainingDiscByChannel[chId] = count - 1
                } else {
                    remainingDiscByChannel.removeValue(forKey: chId)
                }
                while firstUnconsumedDisc < discPool.count && discConsumed[firstUnconsumedDisc] {
                    firstUnconsumedDisc += 1
                }
            }

            // Step 4b: SponsorBlock-adjusted effective slot duration (batched SQLite duration writes at end of pass).
            let effectiveDuration = try await resolveEffectiveDuration(
                for: chosen.video,
                settings: shared.settings,
                cachedSegmentsByVideo: &cachedSegmentsByVideo,
                fetchedSegmentVideoIds: &fetchedSegmentVideoIds,
                pendingDurationUpdates: &pendingDurationUpdates
            )
            let safeDuration = max(1, effectiveDuration)
            let slotEnd = cursorTime + safeDuration

            packedSlots.append(
                EPGSlot(
                    themeId: theme.themeId,
                    videoId: chosen.video.videoId,
                    startTime: cursorTime,
                    endTime: slotEnd,
                    curationScore: chosen.score
                )
            )

            recentChannelIds.append(chosen.video.channelId)
            if avoidSameDayStories {
                sameDayStoryIndex.insert(chosen.video)
            }
            cursorTime = slotEnd
            slotIndex += 1
        }

        if !pendingDurationUpdates.isEmpty {
            try await store.updateEffectiveDurationsBatch(pendingDurationUpdates)
        }

        return (
            slots: packedSlots,
            endCursor: cursorTime,
            nextSlotIndex: slotIndex,
            trailingChannelIds: Array(recentChannelIds.suffix(max(1, max(ConfigConstants.creatorCooldownSlots, ConfigConstants.showLessMaxCooldownSlots))))
        )
    }

    private func selectBestCandidate(
        primaryPool: [PreSortedCandidate],
        primaryConsumed: [Bool],
        primaryStartIndex: Int,
        primaryRemainingTotal: Int,
        primaryRemainingByChannel: [String: Int],
        primaryIsSub: Bool,
        fallbackPool: [PreSortedCandidate],
        fallbackConsumed: [Bool],
        fallbackStartIndex: Int,
        fallbackRemainingTotal: Int,
        fallbackRemainingByChannel: [String: Int],
        recentChannelIds: [String],
        dynamicCreatorVariety: Bool,
        channelShowLessLevels: [String: Int] = [:],
        avoidStoryConflicts: Bool = false,
        sameDayStoryIndex: SameDayStoryMatcher.SameDayStoryIndex = SameDayStoryMatcher.SameDayStoryIndex(),
        jitterPrefix: UInt64,
        jitterAmplitude: Double = DeterministicPRNG.defaultJitterAmplitude
    ) -> (isSub: Bool, index: Int, video: Video, score: Double)? {
        let amplitude = jitterAmplitude
        let shouldCheckStories = avoidStoryConflicts && !sameDayStoryIndex.isEmpty

        func hasEligibleCandidate(
            remainingTotal: Int,
            remainingByChannel: [String: Int],
            excludedUniqueChannels: [String]
        ) -> Bool {
            guard remainingTotal > 0 else { return false }
            if excludedUniqueChannels.isEmpty { return true }
            var excludedCount = 0
            for ch in excludedUniqueChannels {
                excludedCount += remainingByChannel[ch] ?? 0
            }
            return excludedCount < remainingTotal
        }

        func scanBest(
            in pool: [PreSortedCandidate],
            consumed: [Bool],
            startIndex: Int,
            remainingTotal: Int,
            remainingByChannel: [String: Int],
            isSub: Bool,
            excludedUniqueChannels: [String],
            avoidSameStory: Bool
        ) -> (isSub: Bool, index: Int, video: Video, score: Double)? {
            guard startIndex < pool.count,
                  hasEligibleCandidate(
                    remainingTotal: remainingTotal,
                    remainingByChannel: remainingByChannel,
                    excludedUniqueChannels: excludedUniqueChannels
                  ) else {
                return nil
            }
            var bestIndex = -1
            var bestScore = -Double.infinity
            var bestPublishedAt = Int.min
            var bestVideoId = ""

            for idx in startIndex..<pool.count {
                if consumed[idx] { continue }
                let candidate = pool[idx]
                // Bounded-jitter early exit: pool is pre-sorted by baseScore DESC, so once
                // candidate.baseScore + amplitude < bestScore, no subsequent entry can beat bestScore.
                if bestIndex >= 0 && candidate.baseScore + amplitude < bestScore {
                    break
                }
                if !excludedUniqueChannels.isEmpty && excludedUniqueChannels.contains(candidate.video.channelId) {
                    continue
                }

                // Score-first gating: compute jitter and check if candidate beats bestScore BEFORE
                // running same-day story conflict checks (~200x reduction on large regeneration pools!).
                let jitter = DeterministicPRNG.jitter(
                    fromJitterPrefix: jitterPrefix,
                    videoId: candidate.video.videoId,
                    amplitude: amplitude
                )
                let score = candidate.baseScore + jitter
                let isBetter: Bool
                if bestIndex < 0 {
                    isBetter = true
                } else if score != bestScore {
                    isBetter = score > bestScore
                } else if candidate.video.publishedAt != bestPublishedAt {
                    isBetter = candidate.video.publishedAt > bestPublishedAt
                } else {
                    isBetter = candidate.video.videoId < bestVideoId
                }

                guard isBetter else { continue }
                if avoidSameStory && sameDayStoryIndex.hasConflict(with: candidate.video) {
                    continue
                }

                bestIndex = idx
                bestScore = score
                bestPublishedAt = candidate.video.publishedAt
                bestVideoId = candidate.video.videoId
            }

            guard bestIndex >= 0 else { return nil }
            return (isSub: isSub, index: bestIndex, video: pool[bestIndex].video, score: bestScore)
        }

        if (dynamicCreatorVariety || !channelShowLessLevels.isEmpty) && !recentChannelIds.isEmpty {
            // Tier 1: Exclude creators present in the trailing `ConfigConstants.creatorCooldownSlots` (2)
            // positional slots AND any "Show Less" creators within their extended cooldown window (6 / 10 / 14 slots).
            var tier1Excluded: [String] = []
            if dynamicCreatorVariety {
                let cooldownLimit = ConfigConstants.creatorCooldownSlots
                if cooldownLimit > 0 {
                    tier1Excluded.reserveCapacity(cooldownLimit)
                    for channelId in recentChannelIds.suffix(cooldownLimit) {
                        if !tier1Excluded.contains(channelId) {
                            tier1Excluded.append(channelId)
                        }
                    }
                }
            }
            if !channelShowLessLevels.isEmpty {
                let totalRecent = recentChannelIds.count
                let maxWindow = min(totalRecent, ConfigConstants.showLessMaxCooldownSlots)
                if maxWindow > 0 {
                    for distanceBack in 1...maxWindow {
                        let chId = recentChannelIds[totalRecent - distanceBack]
                        let level = channelShowLessLevels[chId] ?? 0
                        if level > 0,
                           distanceBack <= ConfigConstants.showLessCooldownSlots(forLevel: level),
                           !tier1Excluded.contains(chId) {
                            tier1Excluded.append(chId)
                        }
                    }
                }
            }

            if !tier1Excluded.isEmpty {
                if let hit = scanBest(
                    in: primaryPool,
                    consumed: primaryConsumed,
                    startIndex: primaryStartIndex,
                    remainingTotal: primaryRemainingTotal,
                    remainingByChannel: primaryRemainingByChannel,
                    isSub: primaryIsSub,
                    excludedUniqueChannels: tier1Excluded,
                    avoidSameStory: shouldCheckStories
                ) {
                    return hit
                }
                if let hit = scanBest(
                    in: fallbackPool,
                    consumed: fallbackConsumed,
                    startIndex: fallbackStartIndex,
                    remainingTotal: fallbackRemainingTotal,
                    remainingByChannel: fallbackRemainingByChannel,
                    isSub: !primaryIsSub,
                    excludedUniqueChannels: tier1Excluded,
                    avoidSameStory: shouldCheckStories
                ) {
                    return hit
                }
            }

            // Tier 2: Strict 1-slot non-adjacency guard — exclude immediately preceding channel
            // `recentChannelIds.last` (primaryPool, then fallbackPool) while avoiding duplicate stories.
            if dynamicCreatorVariety, tier1Excluded.count > 1, let lastChannel = recentChannelIds.last {
                let tier2Excluded = [lastChannel]
                if let hit = scanBest(
                    in: primaryPool,
                    consumed: primaryConsumed,
                    startIndex: primaryStartIndex,
                    remainingTotal: primaryRemainingTotal,
                    remainingByChannel: primaryRemainingByChannel,
                    isSub: primaryIsSub,
                    excludedUniqueChannels: tier2Excluded,
                    avoidSameStory: shouldCheckStories
                ) {
                    return hit
                }
                if let hit = scanBest(
                    in: fallbackPool,
                    consumed: fallbackConsumed,
                    startIndex: fallbackStartIndex,
                    remainingTotal: fallbackRemainingTotal,
                    remainingByChannel: fallbackRemainingByChannel,
                    isSub: !primaryIsSub,
                    excludedUniqueChannels: tier2Excluded,
                    avoidSameStory: shouldCheckStories
                ) {
                    return hit
                }
            } else if dynamicCreatorVariety, tier1Excluded.isEmpty, let lastChannel = recentChannelIds.last {
                let tier2Excluded = [lastChannel]
                if let hit = scanBest(
                    in: primaryPool,
                    consumed: primaryConsumed,
                    startIndex: primaryStartIndex,
                    remainingTotal: primaryRemainingTotal,
                    remainingByChannel: primaryRemainingByChannel,
                    isSub: primaryIsSub,
                    excludedUniqueChannels: tier2Excluded,
                    avoidSameStory: shouldCheckStories
                ) {
                    return hit
                }
                if let hit = scanBest(
                    in: fallbackPool,
                    consumed: fallbackConsumed,
                    startIndex: fallbackStartIndex,
                    remainingTotal: fallbackRemainingTotal,
                    remainingByChannel: fallbackRemainingByChannel,
                    isSub: !primaryIsSub,
                    excludedUniqueChannels: tier2Excluded,
                    avoidSameStory: shouldCheckStories
                ) {
                    return hit
                }
            }
        }

        // Tier 2b: Same-day story deduplication pass without creator-cooldown exclusion (also runs when
        // dynamicCreatorVariety is off or recentChannelIds is empty) so distinct stories always win
        // before falling back to a duplicate story on tiny channels.
        if shouldCheckStories {
            if let hit = scanBest(
                in: primaryPool,
                consumed: primaryConsumed,
                startIndex: primaryStartIndex,
                remainingTotal: primaryRemainingTotal,
                remainingByChannel: primaryRemainingByChannel,
                isSub: primaryIsSub,
                excludedUniqueChannels: [],
                avoidSameStory: true
            ) {
                return hit
            }
            if let hit = scanBest(
                in: fallbackPool,
                consumed: fallbackConsumed,
                startIndex: fallbackStartIndex,
                remainingTotal: fallbackRemainingTotal,
                remainingByChannel: fallbackRemainingByChannel,
                isSub: !primaryIsSub,
                excludedUniqueChannels: [],
                avoidSameStory: true
            ) {
                return hit
            }
        }

        // Tier 3: Unconstrained fallback (ONLY when no non-duplicate / non-cooldown candidate remains).
        if let hit = scanBest(
            in: primaryPool,
            consumed: primaryConsumed,
            startIndex: primaryStartIndex,
            remainingTotal: primaryRemainingTotal,
            remainingByChannel: primaryRemainingByChannel,
            isSub: primaryIsSub,
            excludedUniqueChannels: [],
            avoidSameStory: false
        ) {
            return hit
        }
        return scanBest(
            in: fallbackPool,
            consumed: fallbackConsumed,
            startIndex: fallbackStartIndex,
            remainingTotal: fallbackRemainingTotal,
            remainingByChannel: fallbackRemainingByChannel,
            isSub: !primaryIsSub,
            excludedUniqueChannels: [],
            avoidSameStory: false
        )
    }

    /// Pre-fetches missing or TTL-stale SponsorBlock segments BEFORE acquiring the mutation gate
    /// so network I/O never blocks concurrent skips, curations, or undo operations.
    private func prefetchMissingSponsorSegmentsOutsideGate(now: Int) async throws {
        guard prefetchSponsorBlockOnSchedule else { return }
        try Task.checkCancellation()
        let settings = try await store.fetchCurationSettings()
        guard settings.sponsorBlockEnabled, !settings.activeSponsorBlockCategories.isEmpty else {
            return
        }
        let candidates = try await store.fetchCandidateVideos()
        guard !candidates.isEmpty else { return }
        let ids = candidates.map(\.videoId)
        let cachedSegments = try await store.fetchSegments(forVideos: ids)
        let cachedMetadata = try await store.fetchSponsorFetchMetadata(forVideos: ids)

        for video in candidates {
            try Task.checkCancellation()
            let segments = cachedSegments[video.videoId] ?? []
            let shouldFetch: Bool
            if let metadata = cachedMetadata[video.videoId] {
                shouldFetch = SponsorBlockCachePolicy.shouldFetch(
                    videoPublishedAt: video.publishedAt,
                    cachedSegments: segments,
                    metadata: metadata,
                    now: now
                )
            } else {
                shouldFetch = segments.isEmpty
            }
            guard shouldFetch else { continue }
            do {
                let fetched = try await segmentProvider.fetchSegments(
                    videoId: video.videoId,
                    categories: SponsorCategory.allCases
                )
                try await store.replaceSegments(
                    forVideo: video.videoId,
                    segments: fetched,
                    fetchedAt: now,
                    queriedAllCategories: true
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Gracefully swallow SponsorBlock errors so offline scheduling never fails.
            }
        }
    }

    private func resolveEffectiveDuration(
        for video: Video,
        settings: CurationSettings,
        cachedSegmentsByVideo: inout [String: [SponsorSegment]],
        fetchedSegmentVideoIds: inout Set<String>,
        pendingDurationUpdates: inout [(videoId: String, effectiveDurationSec: Int)]
    ) async throws -> Int {
        guard settings.sponsorBlockEnabled else {
            let duration = segmentProvider.effectiveDuration(
                rawDurationSec: video.rawDurationSec,
                segments: [],
                autoSkipCategories: []
            )
            if duration != video.effectiveDurationSec {
                pendingDurationUpdates.append((videoId: video.videoId, effectiveDurationSec: duration))
            }
            return duration
        }

        let segments: [SponsorSegment]
        if fetchedSegmentVideoIds.contains(video.videoId) {
            segments = cachedSegmentsByVideo[video.videoId] ?? []
        } else {
            segments = try await store.fetchSegments(forVideo: video.videoId)
            cachedSegmentsByVideo[video.videoId] = segments
            fetchedSegmentVideoIds.insert(video.videoId)
        }

        let effectiveDuration = segmentProvider.effectiveDuration(
            rawDurationSec: video.rawDurationSec,
            segments: segments,
            autoSkipCategories: settings.autoSkipCategories
        )

        if effectiveDuration != video.effectiveDurationSec {
            pendingDurationUpdates.append((videoId: video.videoId, effectiveDurationSec: effectiveDuration))
        }

        return effectiveDuration
    }
}
