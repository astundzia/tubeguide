import Foundation
import Observation
import TubeGuideDomain

/// Snapshot of active channel queue health used to trigger immediate startup refreshes
/// when channels are empty or have less than the low-queue threshold (default: 3 hours) queued.
public struct ChannelQueueAudit: Sendable, Equatable {
    public let totalActiveChannelCount: Int
    public let emptyThemeIds: [String]
    public let lowContentThemeIds: [String]
    public let thresholdSec: Int

    public init(
        totalActiveChannelCount: Int,
        emptyThemeIds: [String],
        lowContentThemeIds: [String],
        thresholdSec: Int = ConfigConstants.epgLowQueueThresholdSec
    ) {
        self.totalActiveChannelCount = max(0, totalActiveChannelCount)
        self.emptyThemeIds = emptyThemeIds
        self.lowContentThemeIds = lowContentThemeIds
        self.thresholdSec = max(0, thresholdSec)
    }

    public var affectedThemeIds: [String] {
        emptyThemeIds + lowContentThemeIds
    }

    public var affectedCount: Int {
        affectedThemeIds.count
    }

    public var needsImmediateRefresh: Bool {
        !affectedThemeIds.isEmpty
    }

    public var footerRefreshPrefix: String {
        let noun = affectedCount == 1 ? "channel" : "channels"
        return "Actively refreshing \(affectedCount) \(noun)"
    }

    public var refreshingStatusMessage: String {
        let noun = affectedCount == 1 ? "channel" : "channels"
        if emptyThemeIds.count == affectedCount && affectedCount > 0 {
            return "Actively refreshing \(affectedCount) empty \(noun)…"
        }
        let hours = max(1, thresholdSec / 3600)
        return "Actively refreshing \(affectedCount) \(noun) (< \(hours)h queued)…"
    }
}

/// Shared main-actor ViewModel coordinating the Live EPG Guide, active playback selection,
/// numeric & surf channel tuning, mid-stream curation with undo, SponsorBlock skip logging,
/// watch-history telemetry, and audio normalization toggling.
@MainActor
@Observable
public final class GuideViewModel {
    private static let maxRecentSkipEvents = 50
    private static let maxTrackedVideoCacheEntries = 500
    private static let maxSafeSeconds = 86_400 * 365

    // MARK: - Observable State

    public var themes: [Theme] = []
    public var hasAnyActiveThemesInStore: Bool = false
    public var slotsByTheme: [String: [EnrichedEPGSlot]] = [:]
    public var activeThemeId: String?
    public var activeSlot: EnrichedEPGSlot?
    public var nextSlot: EnrichedEPGSlot?
    public var settings: CurationSettings = CurationSettings()
    public var telemetry: PlayerTelemetry = PlayerTelemetry() {
        didSet {
            latestTelemetrySnapshot = telemetry
        }
    }
    /// Coarse revision bumped on seek/pause/resume/video-switch (never at 1 Hz playback ticks)
    /// so the EPG timeline grid stays accurate without triggering 1 Hz full-grid SwiftUI rebuilds.
    public var timelineRevision: UInt64 = 0
    public var recentSkipEvents: [SponsorSkipEvent] = []
    public var totalTimeSavedSec: Double = 0
    public var activeUndoAction: CurationUndoAction?
    public var pendingSponsorPrompt: SponsorSegment?
    public var numericTuneBuffer: String = ""
    public var isFullScreen: Bool = false
    public var isMiniGuideVisible: Bool = false
    public var searchQuery: String = ""
    public var isLoading: Bool = false
    public var errorMessage: String?
    public var playbackRequestId: UUID = UUID()
    public var requestedStartSeconds: Double = 0
    public var preferLiveEdgeOnStart: Bool = true
    public var startedProgressByVideoId: [String: Double] = [:]
    public var playerVolume: Double = 1.0
    public var isPlayerMuted: Bool = false
    public var isCaptionsEnabled: Bool = false
    public var isUpdatingSubscription: Bool = false
    public var currentVideoRating: VideoRating = .none
    public var isUpdatingVideoRating: Bool = false

    // MARK: - Dependencies & Internal State

    @ObservationIgnored public var onActiveSponsorSegmentsUpdated: (@MainActor (String, [SponsorSegment]) -> Void)?

    @ObservationIgnored private let store: any DatabaseStore
    @ObservationIgnored private let scheduler: any EPGScheduling
    @ObservationIgnored private let segmentProvider: (any SegmentProviding)?
    @ObservationIgnored private let clock: any ClockProviding
    @ObservationIgnored private let autoTuneOnLoad: Bool
    @ObservationIgnored public let freezeUntunedTimelines: Bool
    @ObservationIgnored private var recordedWatchedVideoIds: Set<String> = []
    @ObservationIgnored private var pausedWatchIgnoredVideoIds: Set<String> = []
    @ObservationIgnored private var tuningGeneration: UInt64 = 0
    @ObservationIgnored private var snapshotGeneration: UInt64 = 0
    @ObservationIgnored private var pendingSurfThemeId: String?
    @ObservationIgnored private var restartedActiveVideoId: String?
    @ObservationIgnored private var restartedActiveDeadline: Int = 0
    @ObservationIgnored private var nonRetuningUndoActionId: UUID?
    @ObservationIgnored private var lastNonZeroPlayerVolume: Double = 0.75
    @ObservationIgnored private var latestTelemetrySnapshot: PlayerTelemetry = PlayerTelemetry()
    @ObservationIgnored private var videoRatingsById: [String: VideoRating] = [:]
    @ObservationIgnored private var pendingRatingMutation: (videoId: String, previous: VideoRating, target: VideoRating)?
    @ObservationIgnored private var earlyEndSkippedPlaybackRequestId: UUID?
    @ObservationIgnored private var lastPersistedProgressByVideo: [String: (sec: Int, savedAt: Int)] = [:]
    @ObservationIgnored private var activeLoadCount: Int = 0
    @ObservationIgnored private var activeSponsorFetchTask: Task<Void, Never>?
    @ObservationIgnored private var activeSponsorFetchVideoId: String?
    @ObservationIgnored private var activeSponsorFetchToken: UUID?
    @ObservationIgnored private var nextSponsorFetchTask: Task<Void, Never>?
    @ObservationIgnored private var nextSponsorFetchVideoId: String?
    @ObservationIgnored private var nextSponsorFetchToken: UUID?
    @ObservationIgnored private var recordedSponsorStatKeysByRequest: (requestId: UUID, keys: Set<String>)?
    @ObservationIgnored private var nextSponsorHydrationRevision: UInt64 = 0
    @ObservationIgnored private var sponsorHydrationByVideo: [String: (revision: UInt64, segments: [SponsorSegment])] = [:]
    @ObservationIgnored private var isRefreshingRollingSchedule: Bool = false
    @ObservationIgnored private var pendingRetuneIntent: PendingRetuneIntent?
    public private(set) var lastRollingScheduleRefreshAt: Int?
    @ObservationIgnored private var lastLowQueueRefreshAt: Int?

    private struct PendingRetuneIntent {
        let tuningGeneration: UInt64
        let preferredThemeId: String?
        let preferredVideoId: String?
        let tuneToLiveClock: Bool?
        let excludedVideoId: String?
    }

    public init(
        store: any DatabaseStore,
        scheduler: any EPGScheduling,
        segmentProvider: (any SegmentProviding)? = nil,
        clock: any ClockProviding = SystemClock(),
        autoTuneOnLoad: Bool = true,
        freezeUntunedTimelines: Bool? = nil
    ) {
        self.store = store
        self.scheduler = scheduler
        self.segmentProvider = segmentProvider
        self.clock = clock
        self.autoTuneOnLoad = autoTuneOnLoad
        self.freezeUntunedTimelines = freezeUntunedTimelines ?? !autoTuneOnLoad
    }

    // MARK: - Computed Properties

    public var activeTheme: Theme? {
        guard let activeThemeId else { return nil }
        return themes.first { $0.themeId == activeThemeId }
    }

    public var activeAudioMode: AudioNormalizationMode {
        settings.effectiveAudioMode(for: activeThemeId)
    }

    public var activeSpeechEnhancementMode: SpeechEnhancementMode {
        settings.speechEnhancementMode
    }

    public var isRecordingWatchHistory: Bool {
        settings.recordWatchHistory
    }

    public var nowUnix: Int {
        clock.nowUnix
    }

    /// O(1) start timestamp of `nextSlot` adjusted for the active video's live remaining time,
    /// avoiding allocating a full 24h `displaySlots(for:at:)` array every second in the Top Deck.
    public func liveNextSlotStartTime(at now: Int) -> Int? {
        guard let next = nextSlot else { return nil }
        guard let active = activeSlot else { return next.slot.startTime }
        let rem = remainingSeconds(for: active)
            ?? max(0, active.video.effectiveDurationSec > 0 ? active.video.effectiveDurationSec : active.slot.durationSec)
        return now + max(0, rem)
    }

    /// Live telemetry timestamp (more accurate than `telemetry.currentTimeSec` when sub-second updates are throttled).
    public var livePlaybackTimeSec: Double {
        if let activeId = activeSlot?.video.videoId,
           latestTelemetrySnapshot.videoId == activeId,
           latestTelemetrySnapshot.currentTimeSec.isFinite,
           latestTelemetrySnapshot.currentTimeSec > 0 {
            return latestTelemetrySnapshot.currentTimeSec
        }
        return telemetry.currentTimeSec
    }

    /// Non-observing read of the latest live playback time for `videoId` so parent views
    /// constructing the embedded player never subscribe to 1–4 Hz `@Observable` `telemetry` ticks.
    public func nonObservingLivePlaybackTimeSec(for videoId: String) -> Double? {
        guard latestTelemetrySnapshot.videoId == videoId,
              latestTelemetrySnapshot.currentTimeSec.isFinite,
              latestTelemetrySnapshot.currentTimeSec > 0 else {
            return nil
        }
        return latestTelemetrySnapshot.currentTimeSec
    }

    public var searchResults: [EnrichedEPGSlot] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }

        var matches: [EnrichedEPGSlot] = []

        for theme in themes {
            guard let themeSlots = slotsByTheme[theme.themeId], !themeSlots.isEmpty else { continue }
            let themeMatches = theme.name.localizedCaseInsensitiveContains(query)
                || theme.formattedChannelNumber.localizedCaseInsensitiveContains(query)

            if themeMatches {
                matches.append(contentsOf: themeSlots)
                continue
            }

            for enriched in themeSlots {
                let videoMatches = enriched.video.title.localizedCaseInsensitiveContains(query)
                    || enriched.video.tags.contains { $0.localizedCaseInsensitiveContains(query) }

                let channelMatches = enriched.channel.title.localizedCaseInsensitiveContains(query)
                    || (enriched.channel.handle?.localizedCaseInsensitiveContains(query) ?? false)

                if videoMatches || channelMatches {
                    matches.append(enriched)
                }
            }
        }

        return matches.sorted { lhs, rhs in
            if lhs.slot.startTime != rhs.slot.startTime {
                return lhs.slot.startTime < rhs.slot.startTime
            }
            if lhs.slot.themeId != rhs.slot.themeId {
                return lhs.slot.themeId < rhs.slot.themeId
            }
            return lhs.video.videoId < rhs.video.videoId
        }
    }

    // MARK: - Guide Loading & Rebuilding

    /// Reference-counted loading guard so concurrent sync/load operations never turn off the
    /// spinner prematurely while another load/sync task is still active.
    public func beginExternalLoading() {
        activeLoadCount += 1
        if !isLoading {
            isLoading = true
        }
    }

    public func endExternalLoading() {
        activeLoadCount = max(0, activeLoadCount - 1)
        if activeLoadCount == 0 && isLoading {
            isLoading = false
        }
    }

    public func loadGuide(ensureSchedule: Bool = true) async {
        beginExternalLoading()
        errorMessage = nil
        defer { endExternalLoading() }

        let startTuningGeneration = tuningGeneration

        do {
            let now = clock.nowUnix
            if ensureSchedule {
                let preserving = activeSlot.map { (themeId: $0.slot.themeId, videoId: $0.video.videoId) }
                try await scheduler.ensureRollingSchedule(now: now, preservingActiveVideo: preserving)
                lastRollingScheduleRefreshAt = now
            }
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: autoTuneOnLoad && activeSlot == nil && tuningGeneration == startTuningGeneration,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: startTuningGeneration
            )
            if ensureSchedule && !themesNeedingQueueTopUp(at: now).isEmpty {
                lastLowQueueRefreshAt = now
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func rebuildGuide() async {
        beginExternalLoading()
        errorMessage = nil
        defer { endExternalLoading() }

        let startTuningGeneration = bumpTuningGeneration()

        do {
            let now = clock.nowUnix
            try await scheduler.rebuildSchedule(now: now)
            lastRollingScheduleRefreshAt = now
            lastLowQueueRefreshAt = nil
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: autoTuneOnLoad || activeThemeId != nil,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: startTuningGeneration
            )
            if !themesNeedingQueueTopUp(at: now).isEmpty {
                lastLowQueueRefreshAt = now
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Regenerates every active channel with a completely fresh lineup of videos, preferring
    /// unseen videos over the previous upcoming schedule and shuffling with `seed` (or random).
    public func regenerateGuide(seed: UInt64? = nil) async {
        beginExternalLoading()
        errorMessage = nil
        defer { endExternalLoading() }

        let startTuningGeneration = bumpTuningGeneration()

        do {
            let now = clock.nowUnix
            try await scheduler.regenerateSchedule(now: now, seed: seed)
            lastRollingScheduleRefreshAt = now
            lastLowQueueRefreshAt = nil
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: autoTuneOnLoad || activeThemeId != nil,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: startTuningGeneration
            )
            if !themesNeedingQueueTopUp(at: now).isEmpty {
                lastLowQueueRefreshAt = now
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Regenerates a single channel's 24-hour lineup with fresh videos without disrupting
    /// playback on any other channel.
    public func regenerateChannel(themeId: String, seed: UInt64? = nil) async {
        beginExternalLoading()
        errorMessage = nil
        defer { endExternalLoading() }

        let isActiveChannel = activeThemeId == themeId
        let startTuningGeneration = isActiveChannel ? bumpTuningGeneration() : tuningGeneration

        do {
            let now = clock.nowUnix
            try await scheduler.regenerateSchedule(forTheme: themeId, now: now, seed: seed)
            if isActiveChannel {
                lastRollingScheduleRefreshAt = now
            }
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: isActiveChannel,
                preferredThemeId: activeThemeId,
                preferredVideoId: nil,
                tuneToLiveClock: isActiveChannel ? false : nil,
                expectedTuningGeneration: startTuningGeneration
            )
            if !themesNeedingQueueTopUp(at: now).isEmpty {
                lastLowQueueRefreshAt = now
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Remaining future scheduled queue duration (in seconds) for `themeId` relative to `now`.
    public func remainingQueueSeconds(for themeId: String, at now: Int? = nil) -> Int {
        let refNow = now ?? clock.nowUnix
        guard let slots = slotsByTheme[themeId], !slots.isEmpty,
              let maxEnd = slots.map(\.slot.endTime).max() else {
            return 0
        }
        return max(0, maxEnd - refNow)
    }

    /// Active theme IDs whose remaining queued schedule is at or below `thresholdSec` (default: 3 hours).
    /// Exempts Watch Later because a finite user playlist cannot be topped up via discovery.
    public func themesNeedingQueueTopUp(
        at now: Int? = nil,
        thresholdSec: Int = ConfigConstants.epgLowQueueThresholdSec
    ) -> [String] {
        let refNow = now ?? clock.nowUnix
        return themes.compactMap { theme in
            guard theme.themeId != SpecialThemeIDs.watchLater else { return nil }
            return remainingQueueSeconds(for: theme.themeId, at: refNow) <= thresholdSec ? theme.themeId : nil
        }
    }

    /// Audits active channels into empty (`<= 0s` queued) vs. low-content (`< thresholdSec` queued).
    /// Exempts Watch Later because a finite user playlist naturally has < 3 hours queued.
    public func auditChannelQueues(
        at now: Int? = nil,
        thresholdSec: Int = ConfigConstants.epgLowQueueThresholdSec
    ) -> ChannelQueueAudit {
        let refNow = now ?? clock.nowUnix
        var emptyIds: [String] = []
        var lowIds: [String] = []
        for theme in themes {
            guard theme.themeId != SpecialThemeIDs.watchLater else { continue }
            let remaining = remainingQueueSeconds(for: theme.themeId, at: refNow)
            if remaining <= 0 {
                emptyIds.append(theme.themeId)
            } else if remaining < thresholdSec {
                lowIds.append(theme.themeId)
            }
        }
        return ChannelQueueAudit(
            totalActiveChannelCount: themes.count,
            emptyThemeIds: emptyIds,
            lowContentThemeIds: lowIds,
            thresholdSec: thresholdSec
        )
    }

    /// Returns `true` when either the 30-minute periodic guide refresh interval has elapsed OR
    /// any active channel has < 3 hours of queued videos left (bounded by low-queue cooldown).
    public func shouldRefreshRollingSchedule(at now: Int? = nil) -> Bool {
        guard !themes.isEmpty || hasAnyActiveThemesInStore else { return false }
        let refNow = now ?? clock.nowUnix
        if let lastFull = lastRollingScheduleRefreshAt {
            if refNow < lastFull || (refNow - lastFull) >= ConfigConstants.epgAutoRefreshIntervalSec {
                return true
            }
        } else {
            return true
        }
        if !themesNeedingQueueTopUp(at: refNow).isEmpty {
            guard let lastLow = lastLowQueueRefreshAt else { return true }
            return refNow < lastLow || (refNow - lastLow) >= ConfigConstants.epgLowQueueRefreshCooldownSec
        }
        return false
    }

    /// Auto-refreshes and repopulates the rolling 24-hour TV guide when due (every 30 minutes,
    /// or faster when any active channel has < 3 hours of queue remaining) without interrupting playback.
    @discardableResult
    public func refreshRollingScheduleIfNeeded(force: Bool = false) async -> Bool {
        guard (!themes.isEmpty || hasAnyActiveThemesInStore), !isRefreshingRollingSchedule else { return false }
        let now = clock.nowUnix
        guard force || shouldRefreshRollingSchedule(at: now) else {
            return false
        }

        isRefreshingRollingSchedule = true
        defer { isRefreshingRollingSchedule = false }

        let startTuningGeneration = tuningGeneration
        let preserving = activeSlot.map { (themeId: $0.slot.themeId, videoId: $0.video.videoId) }

        do {
            try await scheduler.ensureRollingSchedule(now: now, preservingActiveVideo: preserving)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: false,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: startTuningGeneration
            )
            lastRollingScheduleRefreshAt = now
            lastLowQueueRefreshAt = themesNeedingQueueTopUp(at: now).isEmpty ? nil : now
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Channel Tuning & Slot Selection

    /// Returns the actual playback seconds remaining for a video if we have started playing it
    /// (currently tuned or paused mid-video), or `nil` if the video has not been started yet.
    public func remainingSeconds(for slot: EnrichedEPGSlot) -> Int? {
        let videoId = slot.video.videoId
        let isCurrentlyTuned = activeSlot?.video.videoId == videoId
            && activeSlot?.slot.themeId == slot.slot.themeId

        let safeRequested = Self.safeNonNegativeDouble(requestedStartSeconds)
        let safeSaved = startedProgressByVideoId[videoId].map(Self.safeNonNegativeDouble) ?? 0

        let elapsed: Double
        if isCurrentlyTuned {
            if telemetry.videoId == videoId && telemetry.currentTimeSec.isFinite && telemetry.currentTimeSec > 0 {
                elapsed = telemetry.currentTimeSec
            } else {
                elapsed = max(safeRequested, safeSaved)
            }
        } else if safeSaved > 0 {
            elapsed = safeSaved
        } else {
            return nil
        }

        // Only treat as "started" when actively tuned OR elapsed > 0.
        if !isCurrentlyTuned && elapsed <= 0 {
            return nil
        }

        let totalDuration: Double
        if isCurrentlyTuned && telemetry.videoId == videoId && telemetry.durationSec.isFinite && telemetry.durationSec > 0 {
            totalDuration = telemetry.durationSec
        } else if slot.video.rawDurationSec > 0 {
            totalDuration = Double(slot.video.rawDurationSec)
        } else {
            totalDuration = Double(max(1, slot.slot.durationSec))
        }

        return Self.safeClampedSeconds(totalDuration - elapsed, roundingRule: .toNearestOrAwayFromZero)
    }

    /// Returns elapsed playback fraction (`0.0...1.0`) for a started video, or `nil` if unstarted.
    public func progressFraction(for slot: EnrichedEPGSlot) -> Double? {
        guard let remaining = remainingSeconds(for: slot) else { return nil }
        let videoId = slot.video.videoId
        let isCurrentlyTuned = activeSlot?.video.videoId == videoId
            && activeSlot?.slot.themeId == slot.slot.themeId
        let totalDuration: Double
        if isCurrentlyTuned && telemetry.videoId == videoId && telemetry.durationSec.isFinite && telemetry.durationSec > 0 {
            totalDuration = telemetry.durationSec
        } else if slot.video.rawDurationSec > 0 {
            totalDuration = Double(slot.video.rawDurationSec)
        } else {
            totalDuration = Double(max(1, slot.slot.durationSec))
        }
        guard totalDuration.isFinite, totalDuration > 0 else { return nil }
        let elapsed = max(0, totalDuration - Double(remaining))
        return min(1.0, max(0.0, elapsed / totalDuration))
    }

    /// Returns remaining playback seconds for a non-active started video without reading
    /// 1 Hz live `telemetry` (prevents non-active timeline cells from re-rendering every second).
    public func nonActiveRemainingSeconds(for slot: EnrichedEPGSlot) -> Int? {
        let videoId = slot.video.videoId
        let safeSaved = startedProgressByVideoId[videoId].map(Self.safeNonNegativeDouble) ?? 0
        guard safeSaved > 0 else { return nil }
        let totalDuration = slot.video.rawDurationSec > 0
            ? Double(slot.video.rawDurationSec)
            : Double(max(1, slot.slot.durationSec))
        return Self.safeClampedSeconds(totalDuration - safeSaved, roundingRule: .toNearestOrAwayFromZero)
    }

    /// Returns elapsed fraction (`0.0...1.0`) for a non-active started video without observing 1 Hz `telemetry`.
    public func nonActiveProgressFraction(for slot: EnrichedEPGSlot) -> Double? {
        guard let remaining = nonActiveRemainingSeconds(for: slot) else { return nil }
        let totalDuration = slot.video.rawDurationSec > 0
            ? Double(slot.video.rawDurationSec)
            : Double(max(1, slot.slot.durationSec))
        guard totalDuration.isFinite, totalDuration > 0 else { return nil }
        let elapsed = max(0, totalDuration - Double(remaining))
        return min(1.0, max(0.0, elapsed / totalDuration))
    }

    private func snapshotRemainingSeconds(for slot: EnrichedEPGSlot) -> Int? {
        let videoId = slot.video.videoId
        let isCurrentlyTuned = activeSlot?.video.videoId == videoId
            && activeSlot?.slot.themeId == slot.slot.themeId

        let safeRequested = Self.safeNonNegativeDouble(requestedStartSeconds)
        let safeSaved = startedProgressByVideoId[videoId].map(Self.safeNonNegativeDouble) ?? 0
        let snap = latestTelemetrySnapshot

        let elapsed: Double
        if isCurrentlyTuned {
            if snap.videoId == videoId && snap.currentTimeSec.isFinite && snap.currentTimeSec > 0 {
                elapsed = snap.currentTimeSec
            } else {
                elapsed = max(safeRequested, safeSaved)
            }
        } else if safeSaved > 0 {
            elapsed = safeSaved
        } else {
            return nil
        }

        if !isCurrentlyTuned && elapsed <= 0 {
            return nil
        }

        let totalDuration: Double
        if isCurrentlyTuned && snap.videoId == videoId && snap.durationSec.isFinite && snap.durationSec > 0 {
            totalDuration = snap.durationSec
        } else if slot.video.rawDurationSec > 0 {
            totalDuration = Double(slot.video.rawDurationSec)
        } else {
            totalDuration = Double(max(1, slot.slot.durationSec))
        }

        return Self.safeClampedSeconds(totalDuration - elapsed, roundingRule: .toNearestOrAwayFromZero)
    }

    /// Returns the timeline slots to display for `themeId` at `now`.
    /// - For the **tuned channel**, if the active video has started playing, its timeline cell
    ///   ends at `now + actualRemainingSeconds` and all subsequent slots pack contiguously from
    ///   that real end time (so scrubbing, pausing, or SponsorBlock skips keep the timeline accurate).
    /// - For **untuned channels** (when `freezeUntunedTimelines` is enabled), the timeline stays
    ///   frozen at `NOW` (showing `0:00` if never started, or the paused remaining time if started).
    public func displaySlots(for themeId: String, at now: Int) -> [EnrichedEPGSlot] {
        _ = timelineRevision
        let raw = slotsByTheme[themeId] ?? []
        guard !raw.isEmpty else { return [] }

        // 1. Active tuned channel: reflect exact live remaining playback time when started.
        // Never fall through to the untuned/frozen branch when `themeId == activeThemeId`.
        if themeId == activeThemeId {
            guard let active = activeSlot,
                  let activeIdx = raw.firstIndex(where: { $0.video.videoId == active.video.videoId }) else {
                return raw
            }
            let safeRequested = Self.safeNonNegativeDouble(requestedStartSeconds)
            let safeSaved = startedProgressByVideoId[active.video.videoId].map(Self.safeNonNegativeDouble) ?? 0
            let snap = latestTelemetrySnapshot
            let liveElapsed: Double = {
                if snap.videoId == active.video.videoId && snap.currentTimeSec.isFinite && snap.currentTimeSec > 0 {
                    return snap.currentTimeSec
                }
                return max(safeRequested, safeSaved)
            }()
            let shouldReanchorRestarted = restartedActiveVideoId == active.video.videoId
                && active.slot.endTime <= now
            if (liveElapsed > 0 || shouldReanchorRestarted), let rem = snapshotRemainingSeconds(for: active) {
                return buildRemainingTimeline(
                    from: raw,
                    anchorIndex: activeIdx,
                    elapsedSec: Self.safeClampedSeconds(liveElapsed, roundingRule: .down),
                    remainingSec: max(1, rem),
                    at: now
                )
            }
            return raw
        }

        // 2. Untuned channel: freeze timeline at NOW (0:00 for unstarted, remaining time if previously started).
        guard freezeUntunedTimelines, let first = raw.first else {
            return raw
        }

        if let savedElapsed = startedProgressByVideoId[first.video.videoId],
           savedElapsed.isFinite,
           savedElapsed > 0,
           let rem = snapshotRemainingSeconds(for: first) {
            return buildRemainingTimeline(
                from: raw,
                anchorIndex: 0,
                elapsedSec: Self.safeClampedSeconds(savedElapsed, roundingRule: .down),
                remainingSec: max(1, rem),
                at: now
            )
        }

        let delta = now - first.slot.startTime
        guard delta != 0 else { return raw }
        return raw.map { item in
            let shifted = EPGSlot(
                slotId: item.slot.slotId,
                themeId: item.slot.themeId,
                videoId: item.slot.videoId,
                startTime: item.slot.startTime + delta,
                endTime: item.slot.endTime + delta,
                curationScore: item.slot.curationScore
            )
            return EnrichedEPGSlot(
                slot: shifted,
                video: item.video,
                channel: item.channel,
                segments: item.segments,
                provenanceBadge: item.provenanceBadge,
                provenanceDetail: item.provenanceDetail,
                provenanceStyle: item.provenanceStyle
            )
        }
    }

    private func buildRemainingTimeline(
        from raw: [EnrichedEPGSlot],
        anchorIndex: Int,
        elapsedSec: Int,
        remainingSec: Int,
        at now: Int
    ) -> [EnrichedEPGSlot] {
        guard raw.indices.contains(anchorIndex) else { return raw }
        var result: [EnrichedEPGSlot] = []
        result.reserveCapacity(raw.count)

        let anchorItem = raw[anchorIndex]
        let anchorStart = now - max(0, elapsedSec)
        let anchorEnd = now + max(1, remainingSec)

        // Include only prefix slots strictly preceding `anchorStart` (clipping or dropping
        // any slot that extends into or past `anchorStart`) so emitted slots never overlap.
        if anchorIndex > 0 {
            for item in raw[0..<anchorIndex] {
                guard item.slot.startTime < anchorStart else { continue }
                if item.slot.endTime <= anchorStart {
                    result.append(item)
                } else {
                    let clipped = EPGSlot(
                        slotId: item.slot.slotId,
                        themeId: item.slot.themeId,
                        videoId: item.slot.videoId,
                        startTime: item.slot.startTime,
                        endTime: anchorStart,
                        curationScore: item.slot.curationScore
                    )
                    result.append(
                        EnrichedEPGSlot(
                            slot: clipped,
                            video: item.video,
                            channel: item.channel,
                            segments: item.segments,
                            provenanceBadge: item.provenanceBadge,
                            provenanceDetail: item.provenanceDetail,
                            provenanceStyle: item.provenanceStyle
                        )
                    )
                }
            }
        }

        let anchoredSlot = EPGSlot(
            slotId: anchorItem.slot.slotId,
            themeId: anchorItem.slot.themeId,
            videoId: anchorItem.slot.videoId,
            startTime: anchorStart,
            endTime: anchorEnd,
            curationScore: anchorItem.slot.curationScore
        )
        result.append(
            EnrichedEPGSlot(
                slot: anchoredSlot,
                video: anchorItem.video,
                channel: anchorItem.channel,
                segments: anchorItem.segments,
                provenanceBadge: anchorItem.provenanceBadge,
                provenanceDetail: anchorItem.provenanceDetail,
                provenanceStyle: anchorItem.provenanceStyle
            )
        )

        var cursor = anchorEnd
        if anchorIndex + 1 < raw.count {
            for item in raw[(anchorIndex + 1)...] {
                let dur = max(
                    ConfigConstants.minEffectiveDurationSec,
                    item.slot.durationSec > 0 ? item.slot.durationSec : item.video.effectiveDurationSec
                )
                let shifted = EPGSlot(
                    slotId: item.slot.slotId,
                    themeId: item.slot.themeId,
                    videoId: item.slot.videoId,
                    startTime: cursor,
                    endTime: cursor + dur,
                    curationScore: item.slot.curationScore
                )
                result.append(
                    EnrichedEPGSlot(
                        slot: shifted,
                        video: item.video,
                        channel: item.channel,
                        segments: item.segments,
                        provenanceBadge: item.provenanceBadge,
                        provenanceDetail: item.provenanceDetail,
                        provenanceStyle: item.provenanceStyle
                    )
                )
                cursor += dur
            }
        }
        return result
    }

    private func recordCurrentActiveProgressBeforeSwitching() {
        guard let current = activeSlot else { return }
        let videoId = current.video.videoId
        let elapsed: Double
        if latestTelemetrySnapshot.videoId == videoId,
           latestTelemetrySnapshot.currentTimeSec.isFinite,
           latestTelemetrySnapshot.currentTimeSec > 0 {
            elapsed = latestTelemetrySnapshot.currentTimeSec
        } else if telemetry.videoId == videoId,
                  telemetry.currentTimeSec.isFinite,
                  telemetry.currentTimeSec > 0 {
            elapsed = telemetry.currentTimeSec
        } else if requestedStartSeconds.isFinite && requestedStartSeconds > 0 {
            elapsed = requestedStartSeconds
        } else {
            return
        }
        let duration: Double = {
            if latestTelemetrySnapshot.videoId == videoId,
               latestTelemetrySnapshot.durationSec.isFinite,
               latestTelemetrySnapshot.durationSec > 0 {
                return latestTelemetrySnapshot.durationSec
            }
            if telemetry.videoId == videoId && telemetry.durationSec.isFinite && telemetry.durationSec > 0 {
                return telemetry.durationSec
            }
            return Double(max(0, current.video.rawDurationSec))
        }()
        if duration > 0 && elapsed >= max(0, duration - 5) {
            startedProgressByVideoId.removeValue(forKey: videoId)
        } else {
            startedProgressByVideoId[videoId] = elapsed
            if startedProgressByVideoId.count > Self.maxTrackedVideoCacheEntries {
                pruneVideoTrackingCaches()
            }
        }
    }

    private func clampedSavedProgress(for slot: EnrichedEPGSlot) -> Double {
        guard !slot.video.isLiveOrUpcoming,
              let saved = startedProgressByVideoId[slot.video.videoId],
              saved.isFinite,
              saved > 0 else {
            return 0
        }
        let rawDuration = slot.video.rawDurationSec > 0
            ? slot.video.rawDurationSec
            : slot.slot.durationSec
        let maxOffset = Double(max(0, rawDuration - 1))
        guard maxOffset > 0 else { return 0 }
        return min(saved, maxOffset)
    }

    /// Computes a guaranteed `> now` EPG `endTime` when anchoring/resuming a video at `savedElapsedSec`.
    /// Prevents SponsorBlock-shortened `effectiveDurationSec` from yielding `endTime <= now` when
    /// resuming near the end of a sponsored video (which would evict the active slot from the EPG).
    private static func resumedPlayableEndTime(
        for video: Video,
        fallbackDurationSec: Int,
        savedElapsedSec: Int,
        now: Int
    ) -> Int {
        let clampedElapsed = max(0, savedElapsedSec)
        let effectiveDur = max(
            ConfigConstants.minEffectiveDurationSec,
            video.effectiveDurationSec > 0 ? video.effectiveDurationSec : fallbackDurationSec
        )
        let headStart = now - clampedElapsed
        let nominalEnd = headStart + effectiveDur
        if clampedElapsed == 0 || nominalEnd > now {
            return max(now + 1, nominalEnd)
        }
        let rawDur = video.rawDurationSec > 0 ? video.rawDurationSec : max(effectiveDur, fallbackDurationSec)
        let remainingRaw = max(1, rawDur - clampedElapsed)
        return now + remainingRaw
    }

    private func anchorUntunedThemeToNow(
        _ themeId: String,
        at now: Int,
        savedElapsedSec: Int = 0,
        anchorIndex: Int = 0,
        expectedTuningGeneration: UInt64? = nil
    ) async -> [EnrichedEPGSlot] {
        let raw = (slotsByTheme[themeId] ?? []).sorted { $0.slot.startTime < $1.slot.startTime }
        guard !raw.isEmpty else { return [] }
        let safeAnchorIdx = min(max(0, anchorIndex), raw.count - 1)
        let anchorItem = raw[safeAnchorIdx]
        let clampedElapsed = max(0, savedElapsedSec)
        let anchorStart = now - clampedElapsed
        let anchorEnd = Self.resumedPlayableEndTime(
            for: anchorItem.video,
            fallbackDurationSec: anchorItem.slot.durationSec,
            savedElapsedSec: clampedElapsed,
            now: now
        )

        if safeAnchorIdx == 0,
           anchorItem.slot.startTime == anchorStart,
           anchorItem.slot.endTime == anchorEnd,
           anchorItem.slot.endTime > now {
            return raw
        }

        // Repack prefix backward strictly before `anchorStart`, anchor `safeAnchorIdx` at
        // `[anchorStart, anchorEnd]` (guaranteed `endTime > now`), and repack suffix contiguously after.
        var repacked = [EnrichedEPGSlot]()
        repacked.reserveCapacity(raw.count)

        if safeAnchorIdx > 0 {
            var prefixSlots: [EnrichedEPGSlot] = []
            prefixSlots.reserveCapacity(safeAnchorIdx)
            var backCursor = anchorStart
            for idx in stride(from: safeAnchorIdx - 1, through: 0, by: -1) {
                let item = raw[idx]
                let dur = max(
                    ConfigConstants.minEffectiveDurationSec,
                    item.slot.durationSec > 0 ? item.slot.durationSec : item.video.effectiveDurationSec
                )
                let end = backCursor
                let start = end - dur
                backCursor = start
                let slot = EPGSlot(
                    slotId: nil,
                    themeId: item.slot.themeId,
                    videoId: item.slot.videoId,
                    startTime: start,
                    endTime: end,
                    curationScore: item.slot.curationScore
                )
                prefixSlots.append(
                    EnrichedEPGSlot(
                        slot: slot,
                        video: item.video,
                        channel: item.channel,
                        segments: item.segments,
                        provenanceBadge: item.provenanceBadge,
                        provenanceDetail: item.provenanceDetail,
                        provenanceStyle: item.provenanceStyle
                    )
                )
            }
            repacked.append(contentsOf: prefixSlots.reversed())
        }

        let anchoredSlot = EPGSlot(
            slotId: nil,
            themeId: anchorItem.slot.themeId,
            videoId: anchorItem.slot.videoId,
            startTime: anchorStart,
            endTime: anchorEnd,
            curationScore: anchorItem.slot.curationScore
        )
        repacked.append(
            EnrichedEPGSlot(
                slot: anchoredSlot,
                video: anchorItem.video,
                channel: anchorItem.channel,
                segments: anchorItem.segments,
                provenanceBadge: anchorItem.provenanceBadge,
                provenanceDetail: anchorItem.provenanceDetail,
                provenanceStyle: anchorItem.provenanceStyle
            )
        )

        var forwardCursor = anchorEnd
        if safeAnchorIdx + 1 < raw.count {
            for idx in (safeAnchorIdx + 1)..<raw.count {
                let item = raw[idx]
                let dur = max(
                    ConfigConstants.minEffectiveDurationSec,
                    item.slot.durationSec > 0 ? item.slot.durationSec : item.video.effectiveDurationSec
                )
                let slot = EPGSlot(
                    slotId: nil,
                    themeId: item.slot.themeId,
                    videoId: item.slot.videoId,
                    startTime: forwardCursor,
                    endTime: forwardCursor + dur,
                    curationScore: item.slot.curationScore
                )
                forwardCursor += dur
                repacked.append(
                    EnrichedEPGSlot(
                        slot: slot,
                        video: item.video,
                        channel: item.channel,
                        segments: item.segments,
                        provenanceBadge: item.provenanceBadge,
                        provenanceDetail: item.provenanceDetail,
                        provenanceStyle: item.provenanceStyle
                    )
                )
            }
        }

        if let expectedTuningGeneration, tuningGeneration != expectedTuningGeneration {
            return raw
        }

        do {
            try await persistThemeSlotsPreservingPast(
                themeId: themeId,
                activeAndFutureSlots: repacked.map(\.slot),
                now: now
            )
            if let expectedTuningGeneration, tuningGeneration != expectedTuningGeneration {
                return slotsByTheme[themeId] ?? raw
            }
            slotsByTheme[themeId] = repacked
            return repacked
        } catch {
            errorMessage = error.localizedDescription
            return raw
        }
    }

    private func resolvePersistedResumeSeconds(for slot: EnrichedEPGSlot) async -> Double {
        guard settings.resumePartiallyWatchedVideos,
              !slot.video.isLiveOrUpcoming,
              restartedActiveVideoId != slot.video.videoId else {
            return 0
        }
        let rawDuration = slot.video.rawDurationSec > 0 ? slot.video.rawDurationSec : slot.slot.durationSec
        let inMemory = clampedSavedProgress(for: slot)
        if inMemory >= 5 {
            return inMemory
        }
        if let storedSec = await PlaybackResumeStore.positionSeconds(for: slot.video.videoId, in: store),
           storedSec >= 5,
           (rawDuration <= 0 || storedSec < max(5, rawDuration - 12)) {
            let resumed = Double(storedSec)
            startedProgressByVideoId[slot.video.videoId] = resumed
            return resumed
        }
        guard let entry = try? await store.fetchWatchHistory(videoId: slot.video.videoId),
              entry.progressSec >= 5,
              entry.percentWatched < 95 else {
            return 0
        }
        if rawDuration > 0 && entry.progressSec >= max(5, rawDuration - 12) {
            return 0
        }
        let resumed = Double(entry.progressSec)
        startedProgressByVideoId[slot.video.videoId] = resumed
        return resumed
    }

    /// Persists the currently active unfinished video's playback position to both
    /// `last_playback_session` (for restoring the exact TV Guide position on app relaunch)
    /// and `PlaybackResumeStore` (for resuming previously started videos even months later
    /// without prematurely mutating `watch_history`).
    public func persistCurrentPlaybackCheckpoint(force: Bool = false) async {
        guard let current = activeSlot, !current.video.isLiveOrUpcoming else { return }
        let videoId = current.video.videoId
        let themeId = current.slot.themeId
        let liveTime: Double = {
            if latestTelemetrySnapshot.videoId == videoId,
               latestTelemetrySnapshot.currentTimeSec.isFinite,
               latestTelemetrySnapshot.currentTimeSec > 0 {
                return latestTelemetrySnapshot.currentTimeSec
            }
            if telemetry.videoId == videoId,
               telemetry.currentTimeSec.isFinite,
               telemetry.currentTimeSec > 0 {
                return telemetry.currentTimeSec
            }
            return startedProgressByVideoId[videoId] ?? 0
        }()
        let safeDur: Double = {
            if latestTelemetrySnapshot.videoId == videoId,
               latestTelemetrySnapshot.durationSec.isFinite,
               latestTelemetrySnapshot.durationSec > 0 {
                return latestTelemetrySnapshot.durationSec
            }
            return Double(max(0, current.video.rawDurationSec))
        }()
        guard liveTime >= 5 else { return }
        if safeDur > 0 && liveTime >= max(5, safeDur - 12) {
            return
        }

        let secInt = Self.safeClampedSeconds(liveTime, roundingRule: .towardZero)
        let now = clock.nowUnix
        if !force, let last = lastPersistedProgressByVideo[videoId],
           abs(last.sec - secInt) < 10 && (now - last.savedAt) < 10 {
            return
        }
        lastPersistedProgressByVideo[videoId] = (sec: secInt, savedAt: now)
        if lastPersistedProgressByVideo.count > Self.maxTrackedVideoCacheEntries {
            pruneVideoTrackingCaches()
        }
        startedProgressByVideoId[videoId] = liveTime

        let session = LastPlaybackSession(
            themeId: themeId,
            videoId: videoId,
            positionSec: liveTime,
            durationSec: safeDur,
            savedAt: now
        )
        await LastPlaybackSession.save(session, in: store)

        if settings.recordWatchHistory {
            await PlaybackResumeStore.save(
                videoId: videoId,
                positionSec: secInt,
                durationSec: Self.safeClampedSeconds(safeDur, roundingRule: .towardZero),
                now: now,
                in: store
            )
        }
    }

    /// Restores the last unfinished mid-video session on app launch, putting the TV Guide
    /// back onto that channel with that video pinned at the front and resuming at its exact position.
    @discardableResult
    public func restoreLastPlaybackSessionIfNeeded() async -> Bool {
        guard settings.resumePartiallyWatchedVideos, activeSlot == nil else { return false }
        let startTuningGeneration = tuningGeneration
        guard let session = await LastPlaybackSession.load(from: store) else { return false }
        guard activeSlot == nil, tuningGeneration == startTuningGeneration else { return false }
        guard session.positionSec >= 5 else { return false }
        if session.durationSec > 0 && session.positionSec >= max(5, session.durationSec - 12) {
            await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
            return false
        }
        // Support restoring an unfinished Watch Later session even if Watch Later was hidden due to 0 future slots.
        var restoredHiddenWatchLater: Theme?
        if !themes.contains(where: { $0.themeId == session.themeId }) {
            if session.themeId == SpecialThemeIDs.watchLater,
               let wlTheme = try? await store.fetchTheme(id: SpecialThemeIDs.watchLater),
               wlTheme.isActive {
                restoredHiddenWatchLater = wlTheme
            } else {
                return false
            }
        }
        guard let video = try? await store.fetchVideo(id: session.videoId),
              !video.isDismissed,
              !video.isUnavailable,
              !video.isLiveOrUpcoming else {
            await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
            return false
        }
        guard let channel = try? await store.fetchChannel(id: video.channelId),
              !channel.isBlocked else {
            await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
            return false
        }
        let excludedInTheme = (try? await store.fetchExcludedChannelIds(forTheme: session.themeId)) ?? []
        if excludedInTheme.contains(video.channelId) {
            await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
            return false
        }
        // Only skip restoring if the video was actually completed (>= 95%), NOT merely because it
        // crossed the 15% / 60s local watch-history threshold earlier during this unfinished session.
        if let history = try? await store.fetchWatchHistory(videoId: session.videoId),
           history.percentWatched >= 95 && !history.allowReplay {
            await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
            return false
        }
        guard activeSlot == nil, tuningGeneration == startTuningGeneration else { return false }

        let generation = bumpTuningGeneration()
        let now = clock.nowUnix
        let savedElapsedInt = Self.safeClampedSeconds(session.positionSec, roundingRule: .towardZero)
        let effectiveDuration = max(
            ConfigConstants.minEffectiveDurationSec,
            video.effectiveDurationSec > 0 ? video.effectiveDurationSec : max(video.rawDurationSec, savedElapsedInt + 60)
        )
        let clampedResume = Double(min(savedElapsedInt, max(0, (video.rawDurationSec > 0 ? video.rawDurationSec : effectiveDuration) - 5)))
        guard clampedResume >= 5 else { return false }

        let existingSlots = (slotsByTheme[session.themeId] ?? []).sorted { $0.slot.startTime < $1.slot.startTime }
        let segments = (try? await store.fetchSegments(forVideo: session.videoId)) ?? []
        guard activeSlot == nil, tuningGeneration == generation else { return false }

        // Place the unfinished video at index 0 anchored at `now - clampedResume`, guaranteeing
        // `headEnd > now` even on SponsorBlock-shortened videos so the EPG never evicts it.
        let remainingWithoutSelf = existingSlots.filter { $0.video.videoId != session.videoId }
        let headStart = now - Int(clampedResume)
        let headEnd = Self.resumedPlayableEndTime(
            for: video,
            fallbackDurationSec: effectiveDuration,
            savedElapsedSec: Int(clampedResume),
            now: now
        )
        let headSlot = EPGSlot(
            slotId: nil,
            themeId: session.themeId,
            videoId: session.videoId,
            startTime: headStart,
            endTime: headEnd,
            curationScore: existingSlots.first(where: { $0.video.videoId == session.videoId })?.slot.curationScore ?? 1.0
        )
        let existingHead = existingSlots.first(where: { $0.video.videoId == session.videoId })
        let headEnriched = EnrichedEPGSlot(
            slot: headSlot,
            video: video,
            channel: channel,
            segments: segments,
            provenanceBadge: existingHead?.provenanceBadge,
            provenanceDetail: existingHead?.provenanceDetail,
            provenanceStyle: existingHead?.provenanceStyle
        )

        var cursor = max(now + 1, headEnd)
        var repacked: [EnrichedEPGSlot] = [headEnriched]
        repacked.reserveCapacity(remainingWithoutSelf.count + 1)
        for item in remainingWithoutSelf {
            let dur = max(
                ConfigConstants.minEffectiveDurationSec,
                item.slot.durationSec > 0 ? item.slot.durationSec : item.video.effectiveDurationSec
            )
            let shifted = EPGSlot(
                slotId: nil,
                themeId: session.themeId,
                videoId: item.video.videoId,
                startTime: cursor,
                endTime: cursor + dur,
                curationScore: item.slot.curationScore
            )
            cursor += dur
            repacked.append(EnrichedEPGSlot(
                slot: shifted,
                video: item.video,
                channel: item.channel,
                segments: item.segments,
                provenanceBadge: item.provenanceBadge,
                provenanceDetail: item.provenanceDetail,
                provenanceStyle: item.provenanceStyle
            ))
        }

        do {
            try await persistThemeSlotsPreservingPast(
                themeId: session.themeId,
                activeAndFutureSlots: repacked.map(\.slot),
                now: now
            )
        } catch {
            return false
        }
        guard tuningGeneration == generation else { return false }

        if let restoredHiddenWatchLater, !themes.contains(where: { $0.themeId == restoredHiddenWatchLater.themeId }) {
            var nextThemes = themes
            nextThemes.append(restoredHiddenWatchLater)
            nextThemes.sort { lhs, rhs in
                if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
                return lhs.channelNumber < rhs.channelNumber
            }
            themes = nextThemes
        }
        slotsByTheme[session.themeId] = repacked
        activeThemeId = session.themeId
        startedProgressByVideoId[session.videoId] = clampedResume
        preferLiveEdgeOnStart = false
        activateSlot(headEnriched, in: repacked, startSeconds: clampedResume, applyAutoFullScreen: false)
        return true
    }

    public func selectTheme(_ themeId: String, tuneToLiveClock: Bool? = nil) async {
        guard themes.contains(where: { $0.themeId == themeId }) else { return }
        let generation = bumpTuningGeneration()
        pendingSurfThemeId = themeId
        let wasUntuned = (activeThemeId != themeId)
        if wasUntuned {
            await persistCurrentPlaybackCheckpoint(force: true)
            guard tuningGeneration == generation else { return }
            recordCurrentActiveProgressBeforeSwitching()
        }
        let now = clock.nowUnix

        let themeSlots: [EnrichedEPGSlot]
        if freezeUntunedTimelines && wasUntuned {
            let initialFirst = (slotsByTheme[themeId] ?? [])
                .sorted { $0.slot.startTime < $1.slot.startTime }
                .first
            let persistedResume: Double
            if let initialFirst {
                persistedResume = await resolvePersistedResumeSeconds(for: initialFirst)
                guard tuningGeneration == generation else { return }
            } else {
                persistedResume = 0
            }
            let savedSec = Self.safeClampedSeconds(persistedResume, roundingRule: .down)
            themeSlots = await anchorUntunedThemeToNow(
                themeId,
                at: now,
                savedElapsedSec: savedSec,
                expectedTuningGeneration: generation
            )
            guard tuningGeneration == generation else { return }
        } else {
            themeSlots = slotsByTheme[themeId] ?? []
        }

        let targetSlot = (freezeUntunedTimelines && wasUntuned)
            ? themeSlots.first
            : resolveLiveOrUpcomingSlot(in: themeSlots, at: now)

        let useLiveClock: Bool
        if freezeUntunedTimelines && wasUntuned {
            useLiveClock = false
        } else {
            useLiveClock = tuneToLiveClock ?? (settings.channelTuningMode == .syncToLiveClock)
        }

        if let targetSlot {
            let persistedResume = await resolvePersistedResumeSeconds(for: targetSlot)
            guard tuningGeneration == generation else { return }
            let startSec: Double = persistedResume >= 5
                ? persistedResume
                : computeStartSeconds(for: targetSlot, at: now, useLiveClock: useLiveClock)
            activeThemeId = themeId
            pendingSurfThemeId = nil
            preferLiveEdgeOnStart = true
            activateSlot(targetSlot, in: themeSlots, startSeconds: startSec, applyAutoFullScreen: false)
        } else {
            activeThemeId = themeId
            pendingSurfThemeId = nil
            clearActivePlaybackState()
        }
    }

    public func surfChannel(delta: Int) async {
        guard !themes.isEmpty else { return }
        let baseThemeId = pendingSurfThemeId ?? activeThemeId
        if delta == 0 {
            if baseThemeId == nil, let first = themes.first {
                await selectTheme(first.themeId)
            }
            return
        }

        let count = themes.count
        let targetIndex: Int
        if let baseThemeId, let currentIndex = themes.firstIndex(where: { $0.themeId == baseThemeId }) {
            targetIndex = ((currentIndex + delta) % count + count) % count
        } else {
            targetIndex = delta > 0 ? 0 : count - 1
        }

        await selectTheme(themes[targetIndex].themeId)
    }

    public func appendNumericDigit(_ digit: Character) async {
        guard digit.isASCII, digit.isNumber else { return }
        if numericTuneBuffer.count >= 2 {
            numericTuneBuffer = ""
        }
        numericTuneBuffer.append(digit)
        if numericTuneBuffer.count == 2 {
            await commitNumericBuffer()
        }
    }

    public func commitNumericBuffer() async {
        let buffer = numericTuneBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        numericTuneBuffer = ""
        guard !buffer.isEmpty, let channelNumber = Int(buffer) else { return }
        if let matched = themes.first(where: { $0.channelNumber == channelNumber }) {
            await selectTheme(matched.themeId)
        }
    }

    public func selectSlot(_ slot: EnrichedEPGSlot, startFromBeginning: Bool = false) async {
        let generation = bumpTuningGeneration()
        let themeId = slot.slot.themeId
        pendingSurfThemeId = themeId
        let wasUntuned = (activeThemeId != themeId)
        if wasUntuned || activeSlot?.video.videoId != slot.video.videoId {
            await persistCurrentPlaybackCheckpoint(force: true)
            guard tuningGeneration == generation else { return }
            recordCurrentActiveProgressBeforeSwitching()
        }
        let now = clock.nowUnix

        let themeSlots: [EnrichedEPGSlot]
        let resolvedSlot: EnrichedEPGSlot
        if freezeUntunedTimelines && wasUntuned {
            themeSlots = await anchorUntunedThemeToNow(
                themeId,
                at: now,
                expectedTuningGeneration: generation
            )
            guard tuningGeneration == generation else { return }
            resolvedSlot = themeSlots.first(where: { $0.video.videoId == slot.video.videoId }) ?? slot
        } else {
            themeSlots = slotsByTheme[themeId] ?? []
            resolvedSlot = slot
        }

        let useLiveClock = !(freezeUntunedTimelines && wasUntuned)
            && !startFromBeginning
            && settings.channelTuningMode == .syncToLiveClock
        let startSec: Double
        if !startFromBeginning {
            let persistedResume = await resolvePersistedResumeSeconds(for: resolvedSlot)
            guard tuningGeneration == generation else { return }
            startSec = persistedResume >= 5
                ? persistedResume
                : computeStartSeconds(for: resolvedSlot, at: now, useLiveClock: useLiveClock)
        } else {
            startSec = 0
        }
        activeThemeId = themeId
        pendingSurfThemeId = nil
        preferLiveEdgeOnStart = !startFromBeginning
        activateSlot(resolvedSlot, in: themeSlots, startSeconds: startSec, applyAutoFullScreen: true)
    }

    /// Swaps the clicked EPG program cell into the active `NOW` slot on its channel (moving the
    /// displaced current video into the clicked cell's position without gaps or overlaps) and
    /// immediately begins playback of the clicked video.
    public func swapAndPlaySlot(_ clickedSlot: EnrichedEPGSlot) async {
        let generation = bumpTuningGeneration()
        let themeId = clickedSlot.slot.themeId
        pendingSurfThemeId = themeId
        let wasUntuned = (activeThemeId != themeId)
        if wasUntuned || activeSlot?.video.videoId != clickedSlot.video.videoId {
            await persistCurrentPlaybackCheckpoint(force: true)
            guard tuningGeneration == generation else { return }
            recordCurrentActiveProgressBeforeSwitching()
        }
        let now = clock.nowUnix

        let themeSlots: [EnrichedEPGSlot]
        if freezeUntunedTimelines && wasUntuned {
            let initialFirst = (slotsByTheme[themeId] ?? [])
                .sorted { $0.slot.startTime < $1.slot.startTime }
                .first
            let savedSec: Int
            if let initialFirst, initialFirst.video.videoId == clickedSlot.video.videoId {
                let resumed = await resolvePersistedResumeSeconds(for: initialFirst)
                guard tuningGeneration == generation else { return }
                savedSec = Self.safeClampedSeconds(resumed, roundingRule: .down)
            } else {
                savedSec = 0
            }
            themeSlots = await anchorUntunedThemeToNow(
                themeId,
                at: now,
                savedElapsedSec: savedSec,
                expectedTuningGeneration: generation
            )
            guard tuningGeneration == generation else { return }
        } else {
            themeSlots = (slotsByTheme[themeId] ?? []).sorted { $0.slot.startTime < $1.slot.startTime }
        }

        guard let clickedIndex = themeSlots.firstIndex(where: { $0.id == clickedSlot.id })
            ?? themeSlots.firstIndex(where: { $0.slot.slotId != nil && $0.slot.slotId == clickedSlot.slot.slotId })
            ?? themeSlots.firstIndex(where: { $0.video.videoId == clickedSlot.video.videoId }) else {
            await selectSlot(clickedSlot, startFromBeginning: true)
            return
        }

        // If already playing this exact video on this theme, keep playback uninterrupted.
        if activeSlot?.video.videoId == clickedSlot.video.videoId
            && activeSlot?.slot.themeId == themeId {
            activeThemeId = themeId
            pendingSurfThemeId = nil
            return
        }

        // Identify the current NOW slot on this channel to swap with.
        let currentIndex: Int
        if freezeUntunedTimelines && wasUntuned {
            currentIndex = 0
        } else if let active = activeSlot,
                  active.slot.themeId == themeId,
                  let activeIdx = themeSlots.firstIndex(where: { $0.video.videoId == active.video.videoId }) {
            currentIndex = activeIdx
        } else {
            currentIndex = themeSlots.firstIndex(where: { $0.slot.isAiring(at: now) })
                ?? themeSlots.firstIndex(where: { $0.slot.endTime > now })
                ?? 0
        }

        if clickedIndex == currentIndex {
            // Already in the NOW slot: resume saved/persisted progress if enabled, or start cleanly.
            let target = themeSlots[clickedIndex]
            let persistedResume = await resolvePersistedResumeSeconds(for: target)
            guard tuningGeneration == generation else { return }
            let startSec: Double
            if persistedResume >= 5 {
                startSec = persistedResume
            } else if freezeUntunedTimelines && wasUntuned {
                startSec = computeStartSeconds(for: target, at: now, useLiveClock: false)
            } else {
                let useLiveClock = settings.channelTuningMode == .syncToLiveClock
                startSec = computeStartSeconds(for: target, at: now, useLiveClock: useLiveClock)
            }
            activeThemeId = themeId
            pendingSurfThemeId = nil
            preferLiveEdgeOnStart = true
            activateSlot(target, in: themeSlots, startSeconds: startSec, applyAutoFullScreen: true)
            return
        }

        // Move or swap the clicked video into the active NOW position, resolve any saved resume
        // offset first, then repack prefix/anchor/suffix contiguously with zero overlaps and
        // persist via `persistThemeSlotsPreservingPast` so SQLite and memory stay 100% in sync.
        var reordered = themeSlots
        let targetInsertIndex: Int
        if clickedIndex > currentIndex {
            reordered.swapAt(currentIndex, clickedIndex)
            targetInsertIndex = currentIndex
        } else {
            let clickedItem = reordered.remove(at: clickedIndex)
            let adjustedCurrent = max(0, currentIndex - 1)
            reordered.insert(clickedItem, at: adjustedCurrent)
            targetInsertIndex = adjustedCurrent
        }

        let targetBeforeRepack = reordered[min(targetInsertIndex, reordered.count - 1)]
        let swappedResume = await resolvePersistedResumeSeconds(for: targetBeforeRepack)
        guard tuningGeneration == generation else { return }
        let savedElapsedInt = swappedResume >= 5
            ? Self.safeClampedSeconds(swappedResume, roundingRule: .towardZero)
            : 0

        let anchorStart = now - savedElapsedInt
        let anchorEnd = Self.resumedPlayableEndTime(
            for: targetBeforeRepack.video,
            fallbackDurationSec: targetBeforeRepack.slot.durationSec,
            savedElapsedSec: savedElapsedInt,
            now: now
        )

        var fullUpdatedThemeSlots: [EnrichedEPGSlot] = []
        fullUpdatedThemeSlots.reserveCapacity(reordered.count)

        if targetInsertIndex > 0 {
            var prefixSlots: [EnrichedEPGSlot] = []
            prefixSlots.reserveCapacity(targetInsertIndex)
            var backCursor = anchorStart
            for idx in stride(from: targetInsertIndex - 1, through: 0, by: -1) {
                let item = reordered[idx]
                let dur = max(
                    ConfigConstants.minEffectiveDurationSec,
                    item.video.effectiveDurationSec > 0 ? item.video.effectiveDurationSec : item.slot.durationSec
                )
                let end = min(item.slot.endTime, backCursor)
                let start = end - dur
                backCursor = start
                let slot = EPGSlot(
                    slotId: nil,
                    themeId: themeId,
                    videoId: item.video.videoId,
                    startTime: start,
                    endTime: end,
                    curationScore: item.slot.curationScore
                )
                prefixSlots.append(
                    EnrichedEPGSlot(
                        slot: slot,
                        video: item.video,
                        channel: item.channel,
                        segments: item.segments,
                        provenanceBadge: item.provenanceBadge,
                        provenanceDetail: item.provenanceDetail,
                        provenanceStyle: item.provenanceStyle
                    )
                )
            }
            fullUpdatedThemeSlots.append(contentsOf: prefixSlots.reversed())
        }

        let anchoredSlot = EPGSlot(
            slotId: nil,
            themeId: themeId,
            videoId: targetBeforeRepack.video.videoId,
            startTime: anchorStart,
            endTime: anchorEnd,
            curationScore: targetBeforeRepack.slot.curationScore
        )
        let finalTarget = EnrichedEPGSlot(
            slot: anchoredSlot,
            video: targetBeforeRepack.video,
            channel: targetBeforeRepack.channel,
            segments: targetBeforeRepack.segments,
            provenanceBadge: targetBeforeRepack.provenanceBadge,
            provenanceDetail: targetBeforeRepack.provenanceDetail,
            provenanceStyle: targetBeforeRepack.provenanceStyle
        )
        fullUpdatedThemeSlots.append(finalTarget)

        var cursor = anchorEnd
        if targetInsertIndex + 1 < reordered.count {
            for idx in (targetInsertIndex + 1)..<reordered.count {
                let item = reordered[idx]
                let duration = max(
                    ConfigConstants.minEffectiveDurationSec,
                    item.video.effectiveDurationSec > 0 ? item.video.effectiveDurationSec : item.slot.durationSec
                )
                let newSlot = EPGSlot(
                    slotId: nil,
                    themeId: themeId,
                    videoId: item.video.videoId,
                    startTime: cursor,
                    endTime: cursor + duration,
                    curationScore: item.slot.curationScore
                )
                fullUpdatedThemeSlots.append(
                    EnrichedEPGSlot(
                        slot: newSlot,
                        video: item.video,
                        channel: item.channel,
                        segments: item.segments,
                        provenanceBadge: item.provenanceBadge,
                        provenanceDetail: item.provenanceDetail,
                        provenanceStyle: item.provenanceStyle
                    )
                )
                cursor += duration
            }
        }

        do {
            try await persistThemeSlotsPreservingPast(
                themeId: themeId,
                activeAndFutureSlots: fullUpdatedThemeSlots.map(\.slot),
                now: now
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        guard tuningGeneration == generation else { return }

        slotsByTheme[themeId] = fullUpdatedThemeSlots
        activeThemeId = themeId
        pendingSurfThemeId = nil
        preferLiveEdgeOnStart = true
        activateSlot(finalTarget, in: fullUpdatedThemeSlots, startSeconds: swappedResume, applyAutoFullScreen: true)
    }

    public func restartCurrentVideoFromBeginning() {
        guard let current = activeSlot else { return }
        let videoId = current.video.videoId
        let now = clock.nowUnix
        startedProgressByVideoId.removeValue(forKey: videoId)
        lastPersistedProgressByVideo.removeValue(forKey: videoId)
        if !current.video.isLiveOrUpcoming {
            restartedActiveVideoId = videoId
            restartedActiveDeadline = now + 4
        } else {
            restartedActiveVideoId = nil
            restartedActiveDeadline = 0
        }
        requestedStartSeconds = 0
        preferLiveEdgeOnStart = false
        playbackRequestId = UUID()
        pendingSponsorPrompt = nil
        telemetry.currentTimeSec = 0
        latestTelemetrySnapshot.currentTimeSec = 0
        recordedSponsorStatKeysByRequest = nil
        let storeRef = store
        Task {
            await PlaybackResumeStore.remove(videoId: videoId, now: now, in: storeRef)
            await LastPlaybackSession.clear(in: storeRef, now: now)
        }
    }

    /// Untunes the active channel so the user can browse the Live Guide while untuned channels
    /// simply stay frozen at their current position without marking any video as watched.
    public func untuneChannel() {
        _ = bumpTuningGeneration()
        let hadSlot = activeSlot
        let now = clock.nowUnix
        recordCurrentActiveProgressBeforeSwitching()
        if let activeId = hadSlot?.video.videoId {
            lastPersistedProgressByVideo.removeValue(forKey: activeId)
        }
        activeThemeId = nil
        pendingSurfThemeId = nil
        clearActivePlaybackState()
        // Explicit untune clears last-session auto-resume (while partial watch_history remains if enabled).
        let storeRef = store
        if hadSlot != nil {
            Task {
                await LastPlaybackSession.clear(in: storeRef, now: now)
            }
        }
    }

    // MARK: - Mid-Stream Curation & Undo (Section 7.3)

    public func skipCurrentVideo() async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = slot.slot.themeId
        let watchedSec: Int
        if telemetry.videoId == slot.video.videoId {
            watchedSec = Self.safeClampedSeconds(telemetry.currentTimeSec, roundingRule: .towardZero)
        } else {
            watchedSec = 0
        }

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let action = try await scheduler.skipCurrentVideo(
                themeId: themeId,
                videoId: slot.video.videoId,
                watchedSec: watchedSec,
                now: now
            )
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: slot.video.videoId)
            lastPersistedProgressByVideo.removeValue(forKey: slot.video.videoId)
            await PlaybackResumeStore.remove(videoId: slot.video.videoId, now: now, in: store)
            await LastPlaybackSession.clear(in: store, now: now)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: slot.video.videoId
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Skips the currently playing video strictly within TubeGuide using the chosen duration
    /// (`.once`, `.thirtyDays`, or `.forever`) and immediately advances to the next video.
    public func skipCurrentVideo(scope: VideoSkipScope) async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = slot.slot.themeId

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let action = try await scheduler.skipCurrentVideo(
                themeId: themeId,
                videoId: slot.video.videoId,
                scope: scope,
                now: now
            )
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: slot.video.videoId)
            lastPersistedProgressByVideo.removeValue(forKey: slot.video.videoId)
            await PlaybackResumeStore.remove(videoId: slot.video.videoId, now: now, in: store)
            await LastPlaybackSession.clear(in: store, now: now)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: slot.video.videoId
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Skips any scheduled slot (currently playing or upcoming in the timeline) strictly within
    /// TubeGuide using the chosen duration (`.once`, `.thirtyDays`, or `.forever`).
    /// Only retunes active playback if `slot` is the currently playing video.
    public func skipSlot(_ slot: EnrichedEPGSlot, scope: VideoSkipScope) async {
        let isSkippingActiveVideo = (activeSlot?.video.videoId == slot.video.videoId
            && activeSlot?.slot.themeId == slot.slot.themeId)

        if isSkippingActiveVideo {
            await skipCurrentVideo(scope: scope)
            return
        }

        let startTuningGeneration = tuningGeneration
        errorMessage = nil
        do {
            let now = clock.nowUnix
            let action = try await scheduler.skipCurrentVideo(
                themeId: slot.slot.themeId,
                videoId: slot.video.videoId,
                scope: scope,
                now: now
            )
            nonRetuningUndoActionId = action.id
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: slot.video.videoId)
            lastPersistedProgressByVideo.removeValue(forKey: slot.video.videoId)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: false,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: startTuningGeneration
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Marks the currently playing video as watched (`100%`) in TubeGuide's watch history
    /// and immediately advances playback to the next scheduled video on this channel.
    public func markCurrentVideoAsWatched() async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = slot.slot.themeId
        let videoId = slot.video.videoId

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let watchedSec = max(
                ConfigConstants.quickSkipDismissThresholdSec,
                max(
                    Self.safeClampedSeconds(telemetry.videoId == videoId ? telemetry.currentTimeSec : 0, roundingRule: .towardZero),
                    max(0, slot.video.rawDurationSec)
                )
            )
            let action = try await scheduler.skipCurrentVideo(
                themeId: themeId,
                videoId: videoId,
                watchedSec: watchedSec,
                now: now
            )
            recordedWatchedVideoIds.insert(videoId)
            if pausedWatchIgnoredVideoIds.remove(videoId) != nil {
                await PausedWatchHistoryRegistry.remove(videoId: videoId, in: store, now: now)
            }
            if recordedWatchedVideoIds.count > Self.maxTrackedVideoCacheEntries {
                pruneVideoTrackingCaches()
            }
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: videoId)
            lastPersistedProgressByVideo.removeValue(forKey: videoId)
            await PlaybackResumeStore.remove(videoId: videoId, now: now, in: store)
            await LastPlaybackSession.clear(in: store, now: now)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: videoId
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Marks any scheduled slot (active or upcoming in the timeline) as watched (`100%`)
    /// and repairs that channel's schedule without interrupting playback on other slots.
    public func markSlotAsWatched(_ slot: EnrichedEPGSlot) async {
        let isMarkingActiveVideo = (activeSlot?.video.videoId == slot.video.videoId
            && activeSlot?.slot.themeId == slot.slot.themeId)

        if isMarkingActiveVideo {
            await markCurrentVideoAsWatched()
            return
        }

        let startTuningGeneration = tuningGeneration
        let videoId = slot.video.videoId
        errorMessage = nil
        do {
            let now = clock.nowUnix
            let watchedSec = max(
                ConfigConstants.quickSkipDismissThresholdSec,
                max(0, slot.video.rawDurationSec)
            )
            let action = try await scheduler.skipCurrentVideo(
                themeId: slot.slot.themeId,
                videoId: videoId,
                watchedSec: watchedSec,
                now: now
            )
            recordedWatchedVideoIds.insert(videoId)
            if pausedWatchIgnoredVideoIds.remove(videoId) != nil {
                await PausedWatchHistoryRegistry.remove(videoId: videoId, in: store, now: now)
            }
            if recordedWatchedVideoIds.count > Self.maxTrackedVideoCacheEntries {
                pruneVideoTrackingCaches()
            }
            nonRetuningUndoActionId = action.id
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: videoId)
            lastPersistedProgressByVideo.removeValue(forKey: videoId)
            await PlaybackResumeStore.remove(videoId: videoId, now: now, in: store)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: false,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: startTuningGeneration
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Enables or pauses automatic watch history recording (`Record Watch History` / `Don't Record Watch History`).
    public func setRecordWatchHistory(_ enabled: Bool) async {
        errorMessage = nil
        do {
            let latest = try await store.updateCurationSettings(now: clock.nowUnix) { settings in
                var updated = settings
                updated.recordWatchHistory = enabled
                return updated
            }
            self.settings = latest
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleRecordWatchHistory() async {
        await setRecordWatchHistory(!settings.recordWatchHistory)
    }

    public func dismissCurrentVideo() async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = slot.slot.themeId

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let action = try await scheduler.dismissVideo(
                themeId: themeId,
                videoId: slot.video.videoId,
                now: now
            )
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: slot.video.videoId)
            lastPersistedProgressByVideo.removeValue(forKey: slot.video.videoId)
            await PlaybackResumeStore.remove(videoId: slot.video.videoId, now: now, in: store)
            await LastPlaybackSession.clear(in: store, now: now)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: slot.video.videoId
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func hideCurrentCreatorFromTheme() async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = slot.slot.themeId

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let action = try await scheduler.hideCreatorFromTheme(
                themeId: themeId,
                channelId: slot.video.channelId,
                currentVideoId: slot.video.videoId,
                now: now
            )
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: slot.video.videoId)
            lastPersistedProgressByVideo.removeValue(forKey: slot.video.videoId)
            await LastPlaybackSession.clear(in: store, now: now)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: slot.video.videoId
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func blockCurrentChannelGlobally() async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = slot.slot.themeId

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let action = try await scheduler.blockChannelGlobally(
                channelId: slot.video.channelId,
                activeThemeId: themeId,
                currentVideoId: slot.video.videoId,
                now: now
            )
            activeUndoAction = action
            startedProgressByVideoId.removeValue(forKey: slot.video.videoId)
            lastPersistedProgressByVideo.removeValue(forKey: slot.video.videoId)
            await LastPlaybackSession.clear(in: store, now: now)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: slot.video.videoId
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func undoLastCurationAction() async {
        guard let action = activeUndoAction else { return }
        let shouldRetune = (nonRetuningUndoActionId != action.id)
        let generation = shouldRetune ? bumpTuningGeneration() : tuningGeneration

        errorMessage = nil
        do {
            let now = clock.nowUnix
            try await scheduler.undoCurationAction(action, now: now)
            activeUndoAction = nil
            if nonRetuningUndoActionId == action.id {
                nonRetuningUndoActionId = nil
            }
            if let videoId = action.videoId {
                recordedWatchedVideoIds.remove(videoId)
            }
            if shouldRetune {
                try await reloadGuideSnapshot(
                    now: now,
                    forceRetune: tuningGeneration == generation,
                    preferredThemeId: tuningGeneration == generation ? (action.themeId ?? activeThemeId) : nil,
                    preferredVideoId: tuningGeneration == generation ? action.videoId : nil,
                    tuneToLiveClock: nil,
                    expectedTuningGeneration: generation
                )
            } else {
                try await reloadGuideSnapshot(
                    now: now,
                    forceRetune: false,
                    preferredThemeId: nil,
                    preferredVideoId: nil,
                    tuneToLiveClock: nil,
                    expectedTuningGeneration: generation
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func clearExpiredUndoAction() {
        guard let action = activeUndoAction else { return }
        if clock.nowUnix >= action.expiresAt {
            activeUndoAction = nil
        }
    }

    // MARK: - Audio, Telemetry, SponsorBlock & Playback Lifecycle

    public var effectivePlayerVolume: Double {
        isPlayerMuted ? 0.0 : playerVolume
    }

    public func setPlayerVolume(_ volume: Double) {
        guard volume.isFinite else { return }
        let clamped = min(1.0, max(0.0, volume))
        playerVolume = clamped
        if clamped > 0.001 {
            lastNonZeroPlayerVolume = clamped
            if isPlayerMuted {
                isPlayerMuted = false
            }
        }
    }

    public func setPlayerMuted(_ muted: Bool) {
        isPlayerMuted = muted
        if !muted && playerVolume <= 0.001 {
            playerVolume = max(0.1, lastNonZeroPlayerVolume)
        }
    }

    public func togglePlayerMute() {
        if isPlayerMuted || playerVolume <= 0.001 {
            setPlayerMuted(false)
        } else {
            setPlayerMuted(true)
        }
    }

    public func cycleAudioNormalizationMode() async {
        errorMessage = nil
        let targetThemeId = activeThemeId
        do {
            let latest = try await store.updateCurationSettings(now: clock.nowUnix) { settings in
                var updated = settings
                let nextMode = updated.effectiveAudioMode(for: targetThemeId).nextQuickToggle
                if let targetThemeId, updated.perThemeAudioOverrides[targetThemeId] != nil {
                    updated.perThemeAudioOverrides[targetThemeId] = nextMode
                } else {
                    updated.audioNormalizationMode = nextMode
                }
                return updated
            }
            self.settings = latest
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func cycleSpeechEnhancementMode() async {
        let nextMode = settings.speechEnhancementMode.nextToggle
        await setSpeechEnhancementMode(nextMode)
    }

    public func setSpeechEnhancementMode(_ mode: SpeechEnhancementMode) async {
        errorMessage = nil
        do {
            let latest = try await store.updateCurationSettings(now: clock.nowUnix) { settings in
                var updated = settings
                updated.speechEnhancementMode = mode
                return updated
            }
            self.settings = latest
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func setCaptionsEnabledLocally(_ enabled: Bool) {
        if isCaptionsEnabled != enabled {
            isCaptionsEnabled = enabled
        }
    }

    /// Updates local subscription state for the given `channelId` (and `"All Subscriptions"` membership),
    /// returning the updated `Channel` on success.
    @discardableResult
    public func setChannelSubscribed(_ channelId: String, subscribed: Bool) async -> Channel? {
        let trimmed = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        errorMessage = nil
        isUpdatingSubscription = true
        defer { isUpdatingSubscription = false }

        do {
            var target: Channel
            if let existing = try await store.fetchChannel(id: trimmed) {
                target = existing
            } else if let active = activeSlot?.channel, active.channelId == trimmed {
                target = active
            } else {
                return nil
            }

            target.isSubscribed = subscribed
            try await store.upsertChannel(target)

            if (try? await store.fetchTheme(id: StarterThemesCatalog.allSubscriptionsThemeId)) != nil {
                if subscribed {
                    try? await store.assignChannel(trimmed, toTheme: StarterThemesCatalog.allSubscriptionsThemeId)
                } else {
                    try? await store.removeChannel(trimmed, fromTheme: StarterThemesCatalog.allSubscriptionsThemeId)
                }
            }

            // Update live in-memory slots immediately so UI badges stay in sync without reloading the guide.
            if let current = activeSlot, current.channel.channelId == trimmed {
                activeSlot = EnrichedEPGSlot(
                    slot: current.slot,
                    video: current.video,
                    channel: target,
                    segments: current.segments,
                    provenanceBadge: current.provenanceBadge,
                    provenanceDetail: current.provenanceDetail,
                    provenanceStyle: current.provenanceStyle
                )
            }
            if let upcoming = nextSlot, upcoming.channel.channelId == trimmed {
                nextSlot = EnrichedEPGSlot(
                    slot: upcoming.slot,
                    video: upcoming.video,
                    channel: target,
                    segments: upcoming.segments,
                    provenanceBadge: upcoming.provenanceBadge,
                    provenanceDetail: upcoming.provenanceDetail,
                    provenanceStyle: upcoming.provenanceStyle
                )
            }
            var updatedMap = slotsByTheme
            var didMutateMap = false
            for (themeKey, list) in slotsByTheme {
                if list.contains(where: { $0.channel.channelId == trimmed }) {
                    updatedMap[themeKey] = list.map { item in
                        guard item.channel.channelId == trimmed else { return item }
                        return EnrichedEPGSlot(
                            slot: item.slot,
                            video: item.video,
                            channel: target,
                            segments: item.segments,
                            provenanceBadge: item.provenanceBadge,
                            provenanceDetail: item.provenanceDetail,
                            provenanceStyle: item.provenanceStyle
                        )
                    }
                    didMutateMap = true
                }
            }
            if didMutateMap {
                slotsByTheme = updatedMap
            }
            return target
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Toggles subscription status for the currently playing channel locally and returns `(channelId, newSubscribedState)`.
    public func toggleCurrentChannelSubscription() async -> (channelId: String, subscribed: Bool)? {
        guard let channel = activeSlot?.channel else { return nil }
        let nextSubscribed = !channel.isSubscribed
        guard let updated = await setChannelSubscribed(channel.channelId, subscribed: nextSubscribed) else {
            return nil
        }
        return (updated.channelId, updated.isSubscribed)
    }

    /// Optimistically applies a Thumbs Up / Thumbs Down toggle for the currently playing video
    /// and returns `(videoId, targetRating)` to dispatch to the YouTube bridge.
    /// Tapping the already-active rating clears it back to `.none`.
    public func beginToggleCurrentVideoRating(_ requested: VideoRating) -> (videoId: String, rating: VideoRating)? {
        guard let videoId = activeSlot?.video.videoId, !videoId.isEmpty else { return nil }
        let previous = currentVideoRating
        let nextRating: VideoRating = (previous == requested) ? .none : requested
        pendingRatingMutation = (videoId: videoId, previous: previous, target: nextRating)
        currentVideoRating = nextRating
        isUpdatingVideoRating = true
        videoRatingsById[videoId] = nextRating
        if videoRatingsById.count > Self.maxTrackedVideoCacheEntries {
            pruneVideoTrackingCaches()
        }
        return (videoId, nextRating)
    }

    /// Completes an in-flight Thumbs Up / Thumbs Down sync with YouTube, reverting on failure.
    public func finishVideoRatingResult(videoId: String, rating: VideoRating, ok: Bool) {
        let matchingPending = pendingRatingMutation?.videoId == videoId
            && pendingRatingMutation?.target == rating
        if matchingPending {
            let previous = pendingRatingMutation?.previous ?? .none
            pendingRatingMutation = nil
            isUpdatingVideoRating = false
            if !ok {
                videoRatingsById[videoId] = previous
                if activeSlot?.video.videoId == videoId {
                    currentVideoRating = previous
                }
                return
            }
        } else if pendingRatingMutation?.videoId == videoId {
            isUpdatingVideoRating = false
        }

        if ok {
            videoRatingsById[videoId] = rating
            if activeSlot?.video.videoId == videoId {
                currentVideoRating = rating
            }
        }
    }

    /// True while a user-initiated "Restart from 0:00" for `videoId` is waiting for playback to settle near 0s.
    public func isRestartPending(for videoId: String) -> Bool {
        !videoId.isEmpty && restartedActiveVideoId == videoId
    }

    @discardableResult
    public func handleTelemetry(_ telemetry: PlayerTelemetry) async -> Bool {
        let isActiveVideo = activeSlot?.video.videoId == telemetry.videoId
        if isActiveVideo, restartedActiveVideoId == telemetry.videoId {
            let restartTimedOut = (restartedActiveDeadline > 0 && clock.nowUnix >= restartedActiveDeadline)
            let isLiveVideo = activeSlot?.video.isLiveOrUpcoming == true
            if (telemetry.currentTimeSec.isFinite && telemetry.currentTimeSec <= 2.0)
                || restartTimedOut
                || isLiveVideo {
                restartedActiveVideoId = nil
                restartedActiveDeadline = 0
            } else {
                // Ignore stale pre-restart ticks from before `seekTo(0)` / reload settles.
                return false
            }
        }
        let previous = self.latestTelemetrySnapshot
        let didScrubOrJump = previous.videoId == telemetry.videoId
            && previous.currentTimeSec.isFinite
            && telemetry.currentTimeSec.isFinite
            && abs(telemetry.currentTimeSec - previous.currentTimeSec) >= 3.0
        let didChangePlayOrVideo = previous.videoId != telemetry.videoId
            || previous.isPlaying != telemetry.isPlaying
        let didStartFromZero = previous.videoId == telemetry.videoId
            && previous.currentTimeSec <= 0
            && telemetry.currentTimeSec > 0

        if isActiveVideo || activeSlot == nil {
            self.latestTelemetrySnapshot = telemetry
            if Self.hasMeaningfulTelemetryChange(from: self.telemetry, to: telemetry) {
                self.telemetry = telemetry
            }
            if self.isCaptionsEnabled != telemetry.isCaptionsEnabled {
                self.isCaptionsEnabled = telemetry.isCaptionsEnabled
            }
        }

        if !telemetry.videoId.isEmpty,
           activeSlot?.video.videoId == telemetry.videoId,
           pendingRatingMutation?.videoId != telemetry.videoId {
            if telemetry.videoRating != .none || videoRatingsById[telemetry.videoId] == nil {
                if self.currentVideoRating != telemetry.videoRating {
                    self.currentVideoRating = telemetry.videoRating
                }
                if telemetry.videoRating != .none {
                    videoRatingsById[telemetry.videoId] = telemetry.videoRating
                    if videoRatingsById.count > Self.maxTrackedVideoCacheEntries {
                        pruneVideoTrackingCaches()
                    }
                }
            }
        }

        if didScrubOrJump || didChangePlayOrVideo || didStartFromZero {
            timelineRevision &+= 1
        }

        // Avoid 4 Hz `@Observable` dictionary churn while actively playing; only clear stale
        // progress on explicit EOF, or persist paused position when paused mid-video.
        // Do NOT wipe `startedProgressByVideoId` on premature `t=0` ticks before initial resume seek settles!
        if !telemetry.videoId.isEmpty, let currentActive = activeSlot, currentActive.video.videoId == telemetry.videoId {
            let safeTime = Self.safeNonNegativeDouble(telemetry.currentTimeSec)
            let safeDur: Double = {
                if telemetry.durationSec.isFinite && telemetry.durationSec > 0 {
                    return telemetry.durationSec
                }
                return Double(max(0, currentActive.video.rawDurationSec))
            }()

            if safeDur > 0 && safeTime >= max(0, safeDur - 5) {
                if startedProgressByVideoId[telemetry.videoId] != nil {
                    startedProgressByVideoId.removeValue(forKey: telemetry.videoId)
                }
            } else if !telemetry.isPlaying && safeTime >= 5 {
                let previousSaved = startedProgressByVideoId[telemetry.videoId] ?? -10
                if abs(previousSaved - safeTime) >= 1.0 {
                    startedProgressByVideoId[telemetry.videoId] = safeTime
                    if startedProgressByVideoId.count > Self.maxTrackedVideoCacheEntries {
                        pruneVideoTrackingCaches()
                    }
                    await persistCurrentPlaybackCheckpoint(force: true)
                }
            }
        }

        // Only record watch history / end-screen skip when actively playing a tuned video.
        guard telemetry.isPlaying else { return false }
        let videoId = telemetry.videoId
        guard !videoId.isEmpty else { return false }
        if !autoTuneOnLoad {
            guard activeSlot?.video.videoId == videoId else { return false }
        }
        guard telemetry.currentTimeSec.isFinite, telemetry.currentTimeSec > 0 else { return false }

        // Periodic durable checkpoint (~every 10s) for the currently active video so reopening
        // after a crash/close resumes mid-video.
        if isActiveVideo {
            await persistCurrentPlaybackCheckpoint(force: false)
        }

        // Optional early end-screen skip: jump cleanly to the next video during the final few
        // hundred milliseconds before YouTube's end-screen appears, while guaranteeing the video
        // is marked 100% watched. Requires exact live `telemetry.durationSec` (never integer
        // `rawDurationSec`, which can differ by 1-2s and accidentally trim the end of the video).
        if settings.skipEndScreenEnabled,
           let currentActive = activeSlot,
           currentActive.video.videoId == videoId,
           !currentActive.video.isLiveOrUpcoming,
           earlyEndSkippedPlaybackRequestId != playbackRequestId,
           telemetry.durationSec.isFinite,
           telemetry.durationSec > 0 {
            let effectiveDur = telemetry.durationSec
            let clampedLeadMs = min(
                CurationSettings.maxSkipEndScreenLeadMs,
                max(CurationSettings.minSkipEndScreenLeadMs, settings.skipEndScreenLeadMs)
            )
            let leadSec = Double(clampedLeadMs) / 1000.0
            if effectiveDur >= leadSec + 2.0, telemetry.currentTimeSec >= (effectiveDur - leadSec) {
                let triggeredRequestId = playbackRequestId
                let triggeredGeneration = tuningGeneration
                earlyEndSkippedPlaybackRequestId = triggeredRequestId
                if settings.recordWatchHistory {
                    recordedWatchedVideoIds.insert(videoId)
                    let existing = try? await store.fetchWatchHistory(videoId: videoId)
                    let watchedEntry = WatchHistoryEntry(
                        videoId: videoId,
                        watchedAt: clock.nowUnix,
                        progressSec: Self.safeClampedSeconds(effectiveDur, roundingRule: .towardZero),
                        percentWatched: 100,
                        allowReplay: existing?.allowReplay ?? false,
                        source: .local
                    )
                    try? await store.upsertWatchHistory(watchedEntry)
                    if pausedWatchIgnoredVideoIds.remove(videoId) != nil {
                        pausedWatchIgnoredVideoIds = await PausedWatchHistoryRegistry.remove(
                            videoId: videoId,
                            in: store,
                            now: clock.nowUnix,
                            preserving: pausedWatchIgnoredVideoIds
                        )
                    }
                } else {
                    pausedWatchIgnoredVideoIds.insert(videoId)
                    pausedWatchIgnoredVideoIds = await PausedWatchHistoryRegistry.add(
                        videoId: videoId,
                        in: store,
                        now: clock.nowUnix,
                        preserving: pausedWatchIgnoredVideoIds
                    )
                }
                startedProgressByVideoId.removeValue(forKey: videoId)
                lastPersistedProgressByVideo.removeValue(forKey: videoId)
                await PlaybackResumeStore.remove(videoId: videoId, now: clock.nowUnix, in: store)
                guard tuningGeneration == triggeredGeneration,
                      playbackRequestId == triggeredRequestId,
                      activeSlot?.video.videoId == videoId else {
                    return false
                }
                await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
                guard tuningGeneration == triggeredGeneration,
                      playbackRequestId == triggeredRequestId,
                      activeSlot?.video.videoId == videoId else {
                    return false
                }
                let beforeSlotId = activeSlot?.video.videoId
                await handleVideoEnded(
                    expectedVideoId: videoId,
                    expectedPlaybackRequestId: triggeredRequestId,
                    isFromEarlyEndSkip: true
                )
                return activeSlot?.video.videoId != beforeSlotId || playbackRequestId != triggeredRequestId
            }
        }

        // When "Don't Record Watch History" is active, ignore unattended/background plays
        // locally AND remember their IDs so YouTube /feed/history sync won't pull them back in later.
        if !settings.recordWatchHistory {
            if pausedWatchIgnoredVideoIds.insert(videoId).inserted {
                pausedWatchIgnoredVideoIds = await PausedWatchHistoryRegistry.add(
                    videoId: videoId,
                    in: store,
                    now: clock.nowUnix,
                    preserving: pausedWatchIgnoredVideoIds
                )
            }
            return false
        }

        guard !recordedWatchedVideoIds.contains(videoId) else { return false }

        let safeProgressSec = Self.safeClampedSeconds(telemetry.currentTimeSec, roundingRule: .towardZero)
        let safePercent = Self.safePercentWatched(
            currentTimeSec: telemetry.currentTimeSec,
            durationSec: telemetry.durationSec
        )
        let candidateEntry = WatchHistoryEntry(
            videoId: videoId,
            watchedAt: clock.nowUnix,
            progressSec: safeProgressSec,
            percentWatched: safePercent,
            allowReplay: false,
            source: .local
        )
        guard candidateEntry.isConsideredWatched(settings: settings) else { return false }

        // Insert before awaiting to prevent duplicate writes from rapid 4 Hz telemetry ticks.
        recordedWatchedVideoIds.insert(videoId)
        if recordedWatchedVideoIds.count > Self.maxTrackedVideoCacheEntries {
            pruneVideoTrackingCaches()
        }

        do {
            let existing = try await store.fetchWatchHistory(videoId: videoId)
            let entry = WatchHistoryEntry(
                videoId: videoId,
                watchedAt: clock.nowUnix,
                progressSec: safeProgressSec,
                percentWatched: safePercent,
                allowReplay: existing?.allowReplay ?? false,
                source: .local
            )
            try await store.upsertWatchHistory(entry)
            if pausedWatchIgnoredVideoIds.remove(videoId) != nil {
                pausedWatchIgnoredVideoIds = await PausedWatchHistoryRegistry.remove(
                    videoId: videoId,
                    in: store,
                    now: clock.nowUnix,
                    preserving: pausedWatchIgnoredVideoIds
                )
            }
        } catch {
            recordedWatchedVideoIds.remove(videoId)
            errorMessage = error.localizedDescription
        }
        return false
    }

    public func recordSponsorSkip(_ event: SponsorSkipEvent) async {
        // Always clear matching prompt UI BEFORE dedup early-return so retried prompted skips
        // never leave `pendingSponsorPrompt` permanently stuck on screen.
        if pendingSponsorPrompt?.segmentUUID == event.segmentUUID {
            pendingSponsorPrompt = nil
        }

        let dedupKey = "\(event.videoId)|\(event.segmentUUID)"
        if let existing = recordedSponsorStatKeysByRequest, existing.requestId == playbackRequestId {
            guard !existing.keys.contains(dedupKey) else { return }
            var updated = existing.keys
            updated.insert(dedupKey)
            recordedSponsorStatKeysByRequest = (playbackRequestId, updated)
        } else {
            recordedSponsorStatKeysByRequest = (playbackRequestId, [dedupKey])
        }

        recentSkipEvents.insert(event, at: 0)
        if recentSkipEvents.count > Self.maxRecentSkipEvents {
            recentSkipEvents.removeLast(recentSkipEvents.count - Self.maxRecentSkipEvents)
        }

        errorMessage = nil
        do {
            let stat = SponsorBlockStat(
                videoId: event.videoId,
                segmentUUID: event.segmentUUID,
                category: event.category,
                savedSec: event.savedSec,
                skippedAt: event.skippedAt
            )
            try await store.recordSponsorStat(stat)
            totalTimeSavedSec = try await store.totalTimeSavedSeconds()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Updates `settings` in place and immediately triggers an on-demand SponsorBlock lookup
    /// for the currently playing video (and up-next slot) if SponsorBlock is enabled.
    public func applyUpdatedSettings(_ newSettings: CurationSettings) {
        if self.settings != newSettings {
            self.settings = newSettings
        }
        if newSettings.sponsorBlockEnabled {
            ensureSponsorSegmentsForActivePlayback()
        }
    }

    /// Immediately updates SponsorBlock segments (and optional effective duration) in place for
    /// `activeSlot`, `nextSlot`, and `slotsByTheme` without triggering a full guide reload.
    public func applySponsorSegments(
        _ segments: [SponsorSegment],
        forVideoId videoId: String,
        effectiveDurationSec: Int? = nil
    ) {
        guard !videoId.isEmpty else { return }
        let sorted = Self.sortedSponsorSegments(segments)
        nextSponsorHydrationRevision &+= 1
        sponsorHydrationByVideo[videoId] = (revision: nextSponsorHydrationRevision, segments: sorted)
        if sponsorHydrationByVideo.count > Self.maxTrackedVideoCacheEntries {
            pruneVideoTrackingCaches()
        }

        var activeChanged = false
        if let current = activeSlot, current.video.videoId == videoId {
            var updatedVideo = current.video
            if let effectiveDurationSec {
                updatedVideo.effectiveDurationSec = effectiveDurationSec
            }
            if current.segments != sorted || current.video.effectiveDurationSec != updatedVideo.effectiveDurationSec {
                activeSlot = EnrichedEPGSlot(
                    slot: current.slot,
                    video: updatedVideo,
                    channel: current.channel,
                    segments: sorted,
                    provenanceBadge: current.provenanceBadge,
                    provenanceDetail: current.provenanceDetail,
                    provenanceStyle: current.provenanceStyle
                )
                activeChanged = true
            }
        }

        if let upcoming = nextSlot, upcoming.video.videoId == videoId {
            var updatedVideo = upcoming.video
            if let effectiveDurationSec {
                updatedVideo.effectiveDurationSec = effectiveDurationSec
            }
            if upcoming.segments != sorted || upcoming.video.effectiveDurationSec != updatedVideo.effectiveDurationSec {
                nextSlot = EnrichedEPGSlot(
                    slot: upcoming.slot,
                    video: updatedVideo,
                    channel: upcoming.channel,
                    segments: sorted,
                    provenanceBadge: upcoming.provenanceBadge,
                    provenanceDetail: upcoming.provenanceDetail,
                    provenanceStyle: upcoming.provenanceStyle
                )
            }
        }

        for (themeId, slots) in slotsByTheme {
            guard slots.contains(where: { $0.video.videoId == videoId }) else { continue }
            var mutated = false
            let updatedSlots = slots.map { entry -> EnrichedEPGSlot in
                guard entry.video.videoId == videoId else { return entry }
                var updatedVideo = entry.video
                if let effectiveDurationSec {
                    updatedVideo.effectiveDurationSec = effectiveDurationSec
                }
                if entry.segments == sorted && entry.video.effectiveDurationSec == updatedVideo.effectiveDurationSec {
                    return entry
                }
                mutated = true
                return EnrichedEPGSlot(
                    slot: entry.slot,
                    video: updatedVideo,
                    channel: entry.channel,
                    segments: sorted,
                    provenanceBadge: entry.provenanceBadge,
                    provenanceDetail: entry.provenanceDetail,
                    provenanceStyle: entry.provenanceStyle
                )
            }
            if mutated {
                slotsByTheme[themeId] = updatedSlots
            }
        }

        if activeChanged {
            onActiveSponsorSegmentsUpdated?(videoId, sorted)
        }
    }

    /// Triggers an immediate, high-priority, cancellable on-demand SponsorBlock lookup for the
    /// currently playing video (`activeSlot`) and prefetches `nextSlot` in parallel.
    public func ensureSponsorSegmentsForActivePlayback(force: Bool = false) {
        guard settings.sponsorBlockEnabled, let segmentProvider else { return }

        if let currentActive = activeSlot {
            let activeVideo = currentActive.video
            if force || activeSponsorFetchVideoId != activeVideo.videoId || activeSponsorFetchTask == nil {
                activeSponsorFetchTask?.cancel()
                let token = UUID()
                activeSponsorFetchVideoId = activeVideo.videoId
                activeSponsorFetchToken = token
                activeSponsorFetchTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.activeSponsorFetchToken == token {
                            self.activeSponsorFetchTask = nil
                            self.activeSponsorFetchVideoId = nil
                            self.activeSponsorFetchToken = nil
                        }
                    }
                    await self.hydrateSponsorSegmentsIfNeeded(
                        for: activeVideo,
                        provider: segmentProvider,
                        force: force
                    )
                }
            }
        }

        if let upcoming = nextSlot, upcoming.video.videoId != activeSlot?.video.videoId {
            let nextVideo = upcoming.video
            if force || nextSponsorFetchVideoId != nextVideo.videoId || nextSponsorFetchTask == nil {
                nextSponsorFetchTask?.cancel()
                let token = UUID()
                nextSponsorFetchVideoId = nextVideo.videoId
                nextSponsorFetchToken = token
                nextSponsorFetchTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if self.nextSponsorFetchToken == token {
                            self.nextSponsorFetchTask = nil
                            self.nextSponsorFetchVideoId = nil
                            self.nextSponsorFetchToken = nil
                        }
                    }
                    await self.hydrateSponsorSegmentsIfNeeded(
                        for: nextVideo,
                        provider: segmentProvider,
                        force: force
                    )
                }
            }
        } else {
            nextSponsorFetchTask?.cancel()
            nextSponsorFetchTask = nil
            nextSponsorFetchVideoId = nil
            nextSponsorFetchToken = nil
        }
    }

    /// Awaits any in-flight on-demand SponsorBlock fetches for active/next playback (used in tests).
    public func waitForPendingSponsorFetches() async {
        await activeSponsorFetchTask?.value
        await nextSponsorFetchTask?.value
    }

    private func hydrateSponsorSegmentsIfNeeded(
        for video: Video,
        provider: any SegmentProviding,
        force: Bool
    ) async {
        guard !Task.isCancelled else { return }
        let cachedSegments = (try? await store.fetchSegments(forVideo: video.videoId)) ?? []
        let metadata = try? await store.fetchSponsorFetchMetadata(forVideo: video.videoId)
        guard !Task.isCancelled else { return }

        let now = clock.nowUnix
        if !force && !SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: video.publishedAt,
            cachedSegments: cachedSegments,
            metadata: metadata,
            now: now
        ) {
            if !cachedSegments.isEmpty {
                applySponsorSegments(cachedSegments, forVideoId: video.videoId)
            }
            return
        }

        // Apply non-empty cached segments immediately before awaiting a network TTL refresh
        // so active playback never waits up to ~15s with empty segments while refreshing.
        if !cachedSegments.isEmpty {
            applySponsorSegments(cachedSegments, forVideoId: video.videoId)
        }

        do {
            let fetched = try await provider.fetchSegments(
                videoId: video.videoId,
                categories: SponsorCategory.allCases
            )
            guard !Task.isCancelled else { return }
            let fetchedNow = clock.nowUnix
            try? await store.replaceSegments(
                forVideo: video.videoId,
                segments: fetched,
                fetchedAt: fetchedNow,
                queriedAllCategories: true
            )
            let effective = provider.effectiveDuration(
                rawDurationSec: video.rawDurationSec,
                segments: fetched,
                autoSkipCategories: settings.autoSkipCategories
            )
            if effective != video.effectiveDurationSec {
                try? await store.updateEffectiveDuration(
                    videoId: video.videoId,
                    effectiveDurationSec: effective
                )
            }
            guard !Task.isCancelled else { return }
            applySponsorSegments(fetched, forVideoId: video.videoId, effectiveDurationSec: effective)
        } catch {
            // Non-blocking SponsorBlock lookup never interrupts playback; cached segments remain active.
            if !cachedSegments.isEmpty && !Task.isCancelled {
                applySponsorSegments(cachedSegments, forVideoId: video.videoId)
            }
        }
    }

    private static func sortedSponsorSegments(_ segments: [SponsorSegment]) -> [SponsorSegment] {
        segments.sorted { lhs, rhs in
            if lhs.startSec != rhs.startSec { return lhs.startSec < rhs.startSec }
            if lhs.endSec != rhs.endSec { return lhs.endSec > rhs.endSec }
            return lhs.segmentUUID < rhs.segmentUUID
        }
    }

    public func handleVideoEnded(
        expectedVideoId: String? = nil,
        expectedPlaybackRequestId: UUID? = nil,
        isFromEarlyEndSkip: Bool = false
    ) async {
        guard settings.continuousPlay else { return }
        if !isFromEarlyEndSkip, earlyEndSkippedPlaybackRequestId == playbackRequestId {
            return
        }
        if let expectedVideoId,
           let currentVideoId = activeSlot?.video.videoId,
           currentVideoId != expectedVideoId {
            return
        }
        if let expectedPlaybackRequestId,
           playbackRequestId != expectedPlaybackRequestId {
            return
        }
        guard let themeId = activeSlot?.slot.themeId ?? activeThemeId else { return }
        let endedVideoId = activeSlot?.video.videoId
        let endedChannelId = activeSlot?.channel.channelId
        let generation = bumpTuningGeneration()

        if let endedVideoId {
            if let endedChannelId, settings.recordWatchHistory {
                try? await store.recordVideoInteraction(
                    VideoInteractionSignal(
                        videoId: endedVideoId,
                        channelId: endedChannelId,
                        kind: .finish,
                        recordedAt: clock.nowUnix
                    )
                )
            }
            startedProgressByVideoId.removeValue(forKey: endedVideoId)
            lastPersistedProgressByVideo.removeValue(forKey: endedVideoId)
            await PlaybackResumeStore.remove(videoId: endedVideoId, now: clock.nowUnix, in: store)
            guard tuningGeneration == generation else { return }
        }
        await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
        guard tuningGeneration == generation else { return }

        let themeSlots = slotsByTheme[themeId] ?? []
        let targetNext: EnrichedEPGSlot? = {
            if let upcoming = nextSlot {
                return upcoming
            }
            if let current = activeSlot {
                return findNextSlot(after: current, in: themeSlots)
            }
            return nil
        }()

        if let targetNext {
            let now = clock.nowUnix
            let nextResume = await resolvePersistedResumeSeconds(for: targetNext)
            guard tuningGeneration == generation else { return }
            let nextResumeInt = Int(nextResume.rounded(.towardZero))
            let advancedSlots: [EnrichedEPGSlot]
            if let nextIdx = themeSlots.firstIndex(where: {
                $0.video.videoId == targetNext.video.videoId && $0.slot.startTime == targetNext.slot.startTime
            }) ?? themeSlots.firstIndex(where: { $0.video.videoId == targetNext.video.videoId }) {
                let remainingSlice = Array(themeSlots[nextIdx...])
                var finishedSlots = themeSlots[..<nextIdx].map(\.slot)
                if let endedSlot = activeSlot?.slot,
                   endedSlot.themeId == themeId,
                   !finishedSlots.contains(where: { $0.videoId == endedSlot.videoId }) {
                    finishedSlots.append(endedSlot)
                }
                var cursor = now - nextResumeInt
                advancedSlots = remainingSlice.enumerated().map { idx, item in
                    let dur = max(
                        ConfigConstants.minEffectiveDurationSec,
                        item.slot.durationSec > 0 ? item.slot.durationSec : item.video.effectiveDurationSec
                    )
                    let start = (idx == 0) ? cursor : max(now + 1, cursor)
                    let end = (idx == 0)
                        ? Self.resumedPlayableEndTime(
                            for: item.video,
                            fallbackDurationSec: dur,
                            savedElapsedSec: nextResumeInt,
                            now: now
                        )
                        : (start + dur)
                    let repacked = EPGSlot(
                        slotId: nil,
                        themeId: themeId,
                        videoId: item.video.videoId,
                        startTime: start,
                        endTime: end,
                        curationScore: item.slot.curationScore
                    )
                    cursor = repacked.endTime
                    return EnrichedEPGSlot(
                        slot: repacked,
                        video: item.video,
                        channel: item.channel,
                        segments: item.segments,
                        provenanceBadge: item.provenanceBadge,
                        provenanceDetail: item.provenanceDetail,
                        provenanceStyle: item.provenanceStyle
                    )
                }
                do {
                    try await persistThemeSlotsPreservingPast(
                        themeId: themeId,
                        activeAndFutureSlots: advancedSlots.map(\.slot),
                        extraFinishedSlots: finishedSlots,
                        now: now
                    )
                } catch {
                    errorMessage = error.localizedDescription
                }
                guard tuningGeneration == generation else { return }
                slotsByTheme[themeId] = advancedSlots
                if let firstAdvanced = advancedSlots.first {
                    activeThemeId = themeId
                    activateSlot(firstAdvanced, in: advancedSlots, startSeconds: nextResume, applyAutoFullScreen: false)
                    if nextSlot == nil || shouldRefreshRollingSchedule(at: now) {
                        await refreshRollingScheduleIfNeeded(force: nextSlot == nil)
                    }
                    return
                }
            }

            activeThemeId = themeId
            activateSlot(targetNext, in: themeSlots, startSeconds: nextResume, applyAutoFullScreen: false)
            if nextSlot == nil || shouldRefreshRollingSchedule(at: now) {
                await refreshRollingScheduleIfNeeded(force: nextSlot == nil)
            }
            return
        }

        // Horizon exhausted in current snapshot: clip ended slot into past, ensure schedule, and advance.
        do {
            let now = clock.nowUnix
            if let endedSlot = activeSlot?.slot, endedSlot.themeId == themeId {
                try? await persistThemeSlotsPreservingPast(
                    themeId: themeId,
                    activeAndFutureSlots: [],
                    extraFinishedSlots: [endedSlot],
                    now: now
                )
            }
            guard tuningGeneration == generation else { return }
            try await scheduler.ensureRollingSchedule(now: now, preservingActiveVideo: nil)
            lastRollingScheduleRefreshAt = now
            guard tuningGeneration == generation else { return }
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: true,
                preferredThemeId: themeId,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: endedVideoId
            )
            lastLowQueueRefreshAt = themesNeedingQueueTopUp(at: now).isEmpty ? nil : now
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func handleUnplayableVideo(videoId: String) async {
        // Ignore stale unplayable callbacks for videos that are no longer actively tuned.
        guard let currentSlot = activeSlot, currentSlot.video.videoId == videoId else { return }
        let themeId = currentSlot.slot.themeId
        let generation = bumpTuningGeneration()

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let replacement = try await scheduler.replaceUnplayableVideo(
                themeId: themeId,
                videoId: videoId,
                now: now
            )
            startedProgressByVideoId.removeValue(forKey: videoId)
            lastPersistedProgressByVideo.removeValue(forKey: videoId)
            await PlaybackResumeStore.remove(videoId: videoId, now: now, in: store)
            await LastPlaybackSession.clear(in: store, now: now)
            guard tuningGeneration == generation else { return }
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: true,
                preferredThemeId: themeId,
                preferredVideoId: replacement?.videoId,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation,
                excludedVideoId: videoId
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func markVideoWatched(videoId: String, watched: Bool) async {
        errorMessage = nil
        do {
            if watched {
                let progressSec: Int
                if telemetry.videoId == videoId {
                    progressSec = Self.safeClampedSeconds(telemetry.currentTimeSec, roundingRule: .towardZero)
                } else if activeSlot?.video.videoId == videoId {
                    progressSec = max(0, activeSlot?.video.rawDurationSec ?? 0)
                } else {
                    progressSec = max(0, (try await store.fetchVideo(id: videoId))?.rawDurationSec ?? 0)
                }

                let entry = WatchHistoryEntry(
                    videoId: videoId,
                    watchedAt: clock.nowUnix,
                    progressSec: progressSec,
                    percentWatched: 100,
                    allowReplay: false,
                    source: .manual
                )
                try await store.upsertWatchHistory(entry)
                recordedWatchedVideoIds.insert(videoId)
                startedProgressByVideoId.removeValue(forKey: videoId)
                await PlaybackResumeStore.remove(videoId: videoId, now: clock.nowUnix, in: store)
                if pausedWatchIgnoredVideoIds.remove(videoId) != nil {
                    await PausedWatchHistoryRegistry.remove(videoId: videoId, in: store, now: clock.nowUnix)
                }
                if recordedWatchedVideoIds.count > Self.maxTrackedVideoCacheEntries {
                    pruneVideoTrackingCaches()
                }
            } else {
                try await store.deleteWatchHistory(videoId: videoId)
                recordedWatchedVideoIds.remove(videoId)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func setAllowReplay(videoId: String, allowReplay: Bool) async {
        errorMessage = nil
        do {
            try await store.setAllowReplay(videoId: videoId, allowReplay: allowReplay)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Internal Helpers

    /// Persists `activeAndFutureSlots` for `themeId` while retaining recent past slots (including
    /// any just-finished slots clipped to `endTime <= min(now, firstNewStart)`) in SQLite so
    /// creator-variety cooldowns always remember the just-played creator when the next video is
    /// immediately blocked, hidden, or dismissed.
    private func persistThemeSlotsPreservingPast(
        themeId: String,
        activeAndFutureSlots: [EPGSlot],
        extraFinishedSlots: [EPGSlot] = [],
        now: Int
    ) async throws {
        let retentionHorizon = max(
            ConfigConstants.epgPastHorizonSec,
            ConfigConstants.scheduleDedupHours * 3600
        )
        let pastCutoff = now - retentionHorizon
        let firstNewStart = activeAndFutureSlots.map(\.startTime).min() ?? now
        let maxPastEnd = min(now, firstNewStart)

        // Propagate SQLite read failures rather than swallowing them and wiping history via replaceAllSlots.
        let existingDBSlots = try await store.fetchSlots(
            forTheme: themeId,
            from: pastCutoff,
            to: Int.max
        )

        var rawPast: [EPGSlot] = []
        let futureVideoIds = Set(activeAndFutureSlots.map(\.videoId))
        let finishedVideoIds = Set(extraFinishedSlots.map(\.videoId))

        for slot in existingDBSlots where slot.endTime > pastCutoff && slot.endTime <= now {
            if futureVideoIds.contains(slot.videoId) || finishedVideoIds.contains(slot.videoId) {
                continue
            }
            rawPast.append(slot)
        }

        for slot in extraFinishedSlots where !futureVideoIds.contains(slot.videoId) {
            rawPast.append(slot)
        }

        // Deduplicate by videoId keeping the newest startTime, then pack strictly before `maxPastEnd`
        // with unique `startTime` values so `UNIQUE(theme_id, start_time)` never collides.
        var dedupByVideo: [String: EPGSlot] = [:]
        for slot in rawPast {
            if let existing = dedupByVideo[slot.videoId], existing.startTime >= slot.startTime {
                continue
            }
            dedupByVideo[slot.videoId] = slot
        }

        let orderedDescending = dedupByVideo.values.sorted { lhs, rhs in
            if lhs.endTime != rhs.endTime { return lhs.endTime > rhs.endTime }
            if lhs.startTime != rhs.startTime { return lhs.startTime > rhs.startTime }
            return lhs.videoId > rhs.videoId
        }

        var usedStartTimes = Set(activeAndFutureSlots.map(\.startTime))
        var upperBoundEnd = maxPastEnd
        var retainedPast: [EPGSlot] = []
        retainedPast.reserveCapacity(orderedDescending.count)

        for slot in orderedDescending {
            let clippedEnd = min(slot.endTime, upperBoundEnd)
            let originalDur = max(1, slot.endTime - slot.startTime)
            var clippedStart = min(slot.startTime, clippedEnd - 1)
            if clippedEnd - clippedStart > originalDur {
                clippedStart = clippedEnd - originalDur
            }
            while usedStartTimes.contains(clippedStart) {
                clippedStart -= 1
            }
            let finalEnd = max(clippedStart + 1, clippedEnd)
            usedStartTimes.insert(clippedStart)
            upperBoundEnd = clippedStart
            retainedPast.append(
                EPGSlot(
                    slotId: nil,
                    themeId: themeId,
                    videoId: slot.videoId,
                    startTime: clippedStart,
                    endTime: finalEnd,
                    curationScore: slot.curationScore
                )
            )
        }

        retainedPast.reverse()

        let combinedSlots = retainedPast + activeAndFutureSlots
        let handledByScheduler = try await scheduler.persistThemeSlotsPreservingPast(
            themeId: themeId,
            newSlots: activeAndFutureSlots,
            now: now
        )
        if !handledByScheduler {
            try await store.replaceAllSlots(
                forTheme: themeId,
                with: combinedSlots
            )
        }
    }

    private func reloadGuideSnapshot(
        now: Int,
        forceRetune: Bool,
        preferredThemeId: String?,
        preferredVideoId: String?,
        tuneToLiveClock: Bool?,
        expectedTuningGeneration: UInt64? = nil,
        excludedVideoId: String? = nil
    ) async throws {
        if forceRetune {
            let intentGen = expectedTuningGeneration ?? tuningGeneration
            pendingRetuneIntent = PendingRetuneIntent(
                tuningGeneration: intentGen,
                preferredThemeId: preferredThemeId,
                preferredVideoId: preferredVideoId,
                tuneToLiveClock: tuneToLiveClock,
                excludedVideoId: excludedVideoId
            )
        }

        snapshotGeneration &+= 1
        let mySnapshotGen = snapshotGeneration
        let preReadHydrationRevision = nextSponsorHydrationRevision

        let loadedSettings = try await store.fetchCurationSettings()
        let loadedPausedIgnoredIds = await PausedWatchHistoryRegistry.loadSet(from: store)
        let activeThemes = try await store.fetchActiveThemes()
        let timeSaved = try await store.totalTimeSavedSeconds()

        // Show active and future slots (`endTime > now`) only so past programs on untuned channels
        // scroll cleanly off the live timeline without ever being marked watched.
        let windowStart = now
        let windowEnd = now + ConfigConstants.epgFutureHorizonSec
        let rawSlots = try await store.fetchAllSlots(from: windowStart, to: windowEnd)

        let activeThemeIds = Set(activeThemes.map(\.themeId))
        let relevantSlots = rawSlots.filter { activeThemeIds.contains($0.themeId) && $0.endTime > now }

        let uniqueVideoIds = Array(Set(relevantSlots.map(\.videoId)))
        let videos = try await store.fetchVideos(ids: uniqueVideoIds)
        let videosById = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })

        let allChannels = try await store.fetchAllChannels()
        let channelsById = Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) })

        let allExclusions = (try? await store.fetchAllThemeExclusions()) ?? []
        var excludedChannelIdsByTheme: [String: Set<String>] = [:]
        for exclusion in allExclusions {
            excludedChannelIdsByTheme[exclusion.themeId, default: []].insert(exclusion.channelId)
        }

        let segmentsByVideoId = try await store.fetchSegments(forVideos: uniqueVideoIds)
        let signalCutoff = now - ConfigConstants.feedSignalRetentionSec
        let feedSignalsByVideoId = (try? await store.fetchFeedSignals(forVideos: uniqueVideoIds, since: signalCutoff)) ?? [:]
        let smartAssignments = (try? await store.fetchAllSmartThemeAssignments()) ?? []
        var smartAssignmentByKey: [String: SmartThemeAssignment] = [:]
        smartAssignmentByKey.reserveCapacity(smartAssignments.count)
        for assignment in smartAssignments {
            // Suppress Gemini-backed provenance badges when Gemini Decisions or auto-routing is OFF.
            if !loadedSettings.autoRouteFeedVideosToThemes { continue }
            if assignment.source.isGeminiBacked && !loadedSettings.geminiDecisionsEnabled { continue }
            smartAssignmentByKey["\(assignment.themeId)|\(assignment.videoId)"] = assignment
        }

        guard snapshotGeneration == mySnapshotGen else { return }

        var grouped: [String: [EnrichedEPGSlot]] = Dictionary(
            uniqueKeysWithValues: activeThemes.map { ($0.themeId, []) }
        )

        for slot in relevantSlots {
            guard let video = videosById[slot.videoId],
                  let channel = channelsById[video.channelId],
                  !channel.isBlocked,
                  !video.isDismissed,
                  !video.isUnavailable,
                  !(excludedChannelIdsByTheme[slot.themeId]?.contains(channel.channelId) ?? false)
            else {
                continue
            }
            let segments: [SponsorSegment]
            if let hydrated = sponsorHydrationByVideo[slot.videoId],
               hydrated.revision > preReadHydrationRevision {
                segments = hydrated.segments
            } else {
                segments = segmentsByVideoId[slot.videoId] ?? []
            }
            let provenance = Self.resolveProvenanceDetail(
                video: video,
                themeId: slot.themeId,
                feedSignals: feedSignalsByVideoId[slot.videoId] ?? [],
                smartAssignment: smartAssignmentByKey["\(slot.themeId)|\(slot.videoId)"],
                now: now
            )
            let enriched = EnrichedEPGSlot(
                slot: slot,
                video: video,
                channel: channel,
                segments: segments,
                provenanceBadge: provenance.badge,
                provenanceDetail: provenance.detail,
                provenanceStyle: provenance.style
            )
            grouped[slot.themeId, default: []].append(enriched)
        }

        for themeId in grouped.keys {
            grouped[themeId]?.sort { lhs, rhs in
                if lhs.slot.startTime != rhs.slot.startTime {
                    return lhs.slot.startTime < rhs.slot.startTime
                }
                return lhs.video.videoId < rhs.video.videoId
            }
        }

        if self.settings != loadedSettings { self.settings = loadedSettings }
        // Replace paused-ignored IDs from durable registry (preserving current active video if paused)
        // so pruned or WatchHistoryView-cleared entries never stay pinned in memory forever.
        var refreshedPausedIds = loadedPausedIgnoredIds
        if !loadedSettings.recordWatchHistory,
           let activeVid = activeSlot?.video.videoId,
           self.pausedWatchIgnoredVideoIds.contains(activeVid) {
            refreshedPausedIds.insert(activeVid)
        }
        self.pausedWatchIgnoredVideoIds = refreshedPausedIds
        // Hide the smart Watch Later channel whenever it has no upcoming slots—EXCEPT while
        // the user is actively watching a paused Watch Later item during a background refresh.
        self.hasAnyActiveThemesInStore = !activeThemes.isEmpty
        let activeWatchLaterRetained = !forceRetune
            && activeSlot?.slot.themeId == SpecialThemeIDs.watchLater
            && activeSlot.map { slot in
                let vid = videosById[slot.video.videoId] ?? slot.video
                let ch = channelsById[slot.channel.channelId] ?? slot.channel
                return !vid.isDismissed && !vid.isUnavailable && !ch.isBlocked
            } == true
        let visibleThemes = activeThemes.filter { theme in
            if theme.themeId == SpecialThemeIDs.watchLater {
                return !(grouped[theme.themeId] ?? []).isEmpty || activeWatchLaterRetained
            }
            return true
        }
        let visibleThemeIds = Set(visibleThemes.map(\.themeId))
        if self.themes != visibleThemes { self.themes = visibleThemes }
        self.slotsByTheme = grouped
        if self.totalTimeSavedSec != timeSaved { self.totalTimeSavedSec = timeSaved }
        pruneVideoTrackingCaches()

        // Carry forward any forced-retune intent from a snapshot superseded during await if its
        // tuning generation is still current (prevents passive refreshes from cancelling skip/block retunes).
        var resolvedForceRetune = forceRetune
        var resolvedPreferredThemeId = preferredThemeId
        var resolvedPreferredVideoId = preferredVideoId
        var resolvedTuneToLiveClock = tuneToLiveClock
        var resolvedExcludedVideoId = excludedVideoId
        let tuningChangedDuringAwait: Bool

        if let pending = pendingRetuneIntent, pending.tuningGeneration == tuningGeneration {
            resolvedForceRetune = true
            resolvedPreferredThemeId = pending.preferredThemeId
            resolvedPreferredVideoId = pending.preferredVideoId
            resolvedTuneToLiveClock = pending.tuneToLiveClock
            resolvedExcludedVideoId = pending.excludedVideoId
            pendingRetuneIntent = nil
            tuningChangedDuringAwait = false
        } else {
            if let pending = pendingRetuneIntent, pending.tuningGeneration != tuningGeneration {
                pendingRetuneIntent = nil
            }
            tuningChangedDuringAwait = expectedTuningGeneration.map { $0 != tuningGeneration } ?? false
        }

        // Reconcile activeThemeId: never revert a newer user tune/untune performed mid-await.
        let resolvedThemeId: String?
        if tuningChangedDuringAwait {
            if let liveThemeId = activeThemeId, visibleThemeIds.contains(liveThemeId) {
                resolvedThemeId = liveThemeId
            } else {
                resolvedThemeId = nil
            }
        } else if let resolvedPreferredThemeId, visibleThemeIds.contains(resolvedPreferredThemeId) {
            resolvedThemeId = resolvedPreferredThemeId
        } else if let currentThemeId = activeThemeId, visibleThemeIds.contains(currentThemeId) {
            resolvedThemeId = currentThemeId
        } else if autoTuneOnLoad {
            resolvedThemeId = visibleThemes.first?.themeId
        } else {
            resolvedThemeId = nil
        }
        self.activeThemeId = resolvedThemeId

        guard let resolvedThemeId else {
            clearActivePlaybackState()
            return
        }

        let themeSlots = grouped[resolvedThemeId] ?? []
        let effectiveForceRetune = resolvedForceRetune && !tuningChangedDuringAwait

        // If not forcing a retune and the currently active slot still belongs to this theme,
        // refresh its enriched metadata in place without disrupting playback (even if `startTime`
        // shifted or the user paused past `endTime`, as long as it wasn't dismissed/unavailable/blocked).
        var activeSlotInvalidated = false
        if !effectiveForceRetune,
           let currentSlot = activeSlot,
           currentSlot.slot.themeId == resolvedThemeId {
            if let refreshed = themeSlots.first(where: {
                $0.video.videoId == currentSlot.video.videoId && $0.slot.startTime == currentSlot.slot.startTime
            }) ?? themeSlots.first(where: {
                $0.video.videoId == currentSlot.video.videoId
            }) {
                self.activeSlot = refreshed
                self.nextSlot = findNextSlot(after: refreshed, in: themeSlots)
                if refreshed.segments != currentSlot.segments {
                    onActiveSponsorSegmentsUpdated?(refreshed.video.videoId, refreshed.segments)
                }
                ensureSponsorSegmentsForActivePlayback()
                return
            }

            let preAwaitTuningGen = tuningGeneration
            let freshVideo: Video?
            if let cached = videosById[currentSlot.video.videoId] {
                freshVideo = cached
            } else {
                freshVideo = try? await store.fetchVideo(id: currentSlot.video.videoId)
            }
            guard snapshotGeneration == mySnapshotGen,
                  tuningGeneration == preAwaitTuningGen,
                  activeSlot?.video.videoId == currentSlot.video.videoId
            else {
                return
            }
            let freshChannel = freshVideo.flatMap { channelsById[$0.channelId] } ?? currentSlot.channel
            let isHiddenInTheme = excludedChannelIdsByTheme[resolvedThemeId]?.contains(freshChannel.channelId) ?? false
            if let freshVideo,
               !freshVideo.isDismissed,
               !freshVideo.isUnavailable,
               !freshChannel.isBlocked,
               !isHiddenInTheme {
                let freshSegments: [SponsorSegment]
                if let hydrated = sponsorHydrationByVideo[freshVideo.videoId],
                   hydrated.revision > preReadHydrationRevision {
                    freshSegments = hydrated.segments
                } else if let mapped = segmentsByVideoId[freshVideo.videoId] {
                    freshSegments = mapped
                } else {
                    freshSegments = (try? await store.fetchSegments(forVideo: freshVideo.videoId)) ?? currentSlot.segments
                    guard snapshotGeneration == mySnapshotGen,
                          tuningGeneration == preAwaitTuningGen,
                          activeSlot?.video.videoId == currentSlot.video.videoId
                    else {
                        return
                    }
                }
                let preserved = EnrichedEPGSlot(
                    slot: currentSlot.slot,
                    video: freshVideo,
                    channel: freshChannel,
                    segments: freshSegments,
                    provenanceBadge: currentSlot.provenanceBadge,
                    provenanceDetail: currentSlot.provenanceDetail,
                    provenanceStyle: currentSlot.provenanceStyle
                )
                self.activeSlot = preserved
                self.nextSlot = findNextSlot(after: preserved, in: themeSlots) ?? themeSlots.first
                if freshSegments != currentSlot.segments {
                    onActiveSponsorSegmentsUpdated?(freshVideo.videoId, freshSegments)
                }
                ensureSponsorSegmentsForActivePlayback()
                return
            } else {
                // Active video was dismissed, unavailable, blocked, or excluded from this theme:
                // NEVER leave it playing even if `tuningChangedDuringAwait` is true!
                activeSlotInvalidated = true
            }
        }

        if tuningChangedDuringAwait && !activeSlotInvalidated {
            // User already switched channels while this background refresh was in flight;
            // do not interrupt or retune their current player session.
            return
        }

        let candidateSlots: [EnrichedEPGSlot]
        if let resolvedExcludedVideoId {
            let filtered = themeSlots.filter { $0.video.videoId != resolvedExcludedVideoId }
            candidateSlots = filtered.isEmpty ? themeSlots : filtered
        } else {
            candidateSlots = themeSlots
        }

        let useLiveClock = resolvedTuneToLiveClock ?? (loadedSettings.channelTuningMode == .syncToLiveClock)
        let targetSlot: EnrichedEPGSlot?
        if let resolvedPreferredVideoId,
           let preferredMatch = candidateSlots.first(where: { $0.video.videoId == resolvedPreferredVideoId && $0.slot.isAiring(at: now) })
            ?? candidateSlots.first(where: { $0.video.videoId == resolvedPreferredVideoId }) {
            targetSlot = preferredMatch
        } else {
            targetSlot = resolveLiveOrUpcomingSlot(in: candidateSlots, at: now)
        }

        if let targetSlot {
            let startSec = computeStartSeconds(for: targetSlot, at: now, useLiveClock: useLiveClock)
            activateSlot(targetSlot, in: themeSlots, startSeconds: startSec, applyAutoFullScreen: false)
        } else {
            clearActivePlaybackState()
        }
    }

    private func bumpTuningGeneration() -> UInt64 {
        tuningGeneration &+= 1
        pendingRetuneIntent = nil
        return tuningGeneration
    }

    /// Clears all in-memory guide, theme, slot, undo, and playback state on sign-out so a
    /// subsequent account sign-in never flashes or reuses the previous user's guide state.
    public func resetForSignOut() {
        _ = bumpTuningGeneration()
        snapshotGeneration &+= 1
        pendingSurfThemeId = nil
        themes = []
        slotsByTheme = [:]
        activeThemeId = nil
        activeUndoAction = nil
        isFullScreen = false
        errorMessage = nil
        startedProgressByVideoId.removeAll()
        lastPersistedProgressByVideo.removeAll()
        sponsorHydrationByVideo.removeAll()
        recordedWatchedVideoIds.removeAll()
        pausedWatchIgnoredVideoIds.removeAll()
        clearActivePlaybackState()
    }

    private func clearActivePlaybackState() {
        activeSponsorFetchTask?.cancel()
        activeSponsorFetchTask = nil
        activeSponsorFetchVideoId = nil
        activeSponsorFetchToken = nil
        nextSponsorFetchTask?.cancel()
        nextSponsorFetchTask = nil
        nextSponsorFetchVideoId = nil
        nextSponsorFetchToken = nil
        recordedSponsorStatKeysByRequest = nil
        activeSlot = nil
        nextSlot = nil
        pendingSponsorPrompt = nil
        isFullScreen = false
        requestedStartSeconds = 0
        playbackRequestId = UUID()
        telemetry = PlayerTelemetry()
        restartedActiveVideoId = nil
        restartedActiveDeadline = 0
        currentVideoRating = .none
        isUpdatingVideoRating = false
        pendingRatingMutation = nil
    }

    private func pruneVideoTrackingCaches() {
        let scheduledIds = Set(slotsByTheme.values.flatMap { $0.map(\.video.videoId) })
        let activeId = activeSlot?.video.videoId

        if startedProgressByVideoId.count > Self.maxTrackedVideoCacheEntries {
            startedProgressByVideoId = startedProgressByVideoId.filter { key, _ in
                scheduledIds.contains(key) || key == activeId
            }
            if startedProgressByVideoId.count > Self.maxTrackedVideoCacheEntries {
                let overflow = startedProgressByVideoId.count - Self.maxTrackedVideoCacheEntries
                for key in startedProgressByVideoId.keys.sorted().prefix(overflow) where key != activeId {
                    startedProgressByVideoId.removeValue(forKey: key)
                }
            }
        }
        if lastPersistedProgressByVideo.count > Self.maxTrackedVideoCacheEntries {
            lastPersistedProgressByVideo = lastPersistedProgressByVideo.filter { key, _ in
                scheduledIds.contains(key) || key == activeId
            }
            if lastPersistedProgressByVideo.count > Self.maxTrackedVideoCacheEntries {
                let overflow = lastPersistedProgressByVideo.count - Self.maxTrackedVideoCacheEntries
                for key in lastPersistedProgressByVideo.keys.sorted().prefix(overflow) where key != activeId {
                    lastPersistedProgressByVideo.removeValue(forKey: key)
                }
            }
        }
        if sponsorHydrationByVideo.count > Self.maxTrackedVideoCacheEntries {
            sponsorHydrationByVideo = sponsorHydrationByVideo.filter { key, _ in
                scheduledIds.contains(key) || key == activeId
            }
            if sponsorHydrationByVideo.count > Self.maxTrackedVideoCacheEntries {
                let overflow = sponsorHydrationByVideo.count - Self.maxTrackedVideoCacheEntries
                for key in sponsorHydrationByVideo.keys.sorted().prefix(overflow) where key != activeId {
                    sponsorHydrationByVideo.removeValue(forKey: key)
                }
            }
        }
        if videoRatingsById.count > Self.maxTrackedVideoCacheEntries {
            videoRatingsById = videoRatingsById.filter { key, _ in
                scheduledIds.contains(key) || key == activeId
            }
            if videoRatingsById.count > Self.maxTrackedVideoCacheEntries {
                let overflow = videoRatingsById.count - Self.maxTrackedVideoCacheEntries
                for key in videoRatingsById.keys.sorted().prefix(overflow) where key != activeId {
                    videoRatingsById.removeValue(forKey: key)
                }
            }
        }

        if recordedWatchedVideoIds.count > Self.maxTrackedVideoCacheEntries {
            recordedWatchedVideoIds = recordedWatchedVideoIds.filter { id in
                scheduledIds.contains(id) || id == activeId
            }
            if recordedWatchedVideoIds.count > Self.maxTrackedVideoCacheEntries {
                let overflow = recordedWatchedVideoIds.count - Self.maxTrackedVideoCacheEntries
                for key in recordedWatchedVideoIds.sorted().prefix(overflow) where key != activeId {
                    recordedWatchedVideoIds.remove(key)
                }
            }
        }
    }

    private static func safeNonNegativeDouble(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return min(value, Double(maxSafeSeconds))
    }

    private static func safeClampedSeconds(
        _ value: Double,
        roundingRule: FloatingPointRoundingRule = .towardZero
    ) -> Int {
        guard value.isFinite, value > 0 else { return 0 }
        let clamped = min(value, Double(maxSafeSeconds))
        return max(0, Int(clamped.rounded(roundingRule)))
    }

    private static func safePercentWatched(currentTimeSec: Double, durationSec: Double) -> Int {
        guard currentTimeSec.isFinite, durationSec.isFinite, durationSec > 0, currentTimeSec > 0 else {
            return 0
        }
        let ratio = min(1.0, max(0.0, currentTimeSec / durationSec))
        return min(100, max(0, Int(ratio * 100.0)))
    }

    private static func hasMeaningfulTelemetryChange(
        from old: PlayerTelemetry,
        to new: PlayerTelemetry
    ) -> Bool {
        if old.videoId != new.videoId
            || old.isPlaying != new.isPlaying
            || old.isMuted != new.isMuted
            || old.isCaptionsEnabled != new.isCaptionsEnabled
            || old.videoRating != new.videoRating
            || old.qualityLabel != new.qualityLabel
            || old.isUnavailable != new.isUnavailable {
            return true
        }
        if (old.currentTimeSec.isFinite && old.currentTimeSec > 0)
            != (new.currentTimeSec.isFinite && new.currentTimeSec > 0) {
            return true
        }
        if safeClampedSeconds(old.currentTimeSec, roundingRule: .down)
            != safeClampedSeconds(new.currentTimeSec, roundingRule: .down) {
            return true
        }
        if safeClampedSeconds(old.durationSec, roundingRule: .down)
            != safeClampedSeconds(new.durationSec, roundingRule: .down) {
            return true
        }
        // Quantize audio meter changes (0.5 dB gain / 1 LUFS) to avoid 4 Hz SwiftUI churn on micro-jitter.
        let oldGain = old.loudnessGainDb.isFinite ? (old.loudnessGainDb * 2.0).rounded() : 0
        let newGain = new.loudnessGainDb.isFinite ? (new.loudnessGainDb * 2.0).rounded() : 0
        if oldGain != newGain {
            return true
        }
        let oldLUFS = old.estimatedLUFS.isFinite ? old.estimatedLUFS.rounded() : 0
        let newLUFS = new.estimatedLUFS.isFinite ? new.estimatedLUFS.rounded() : 0
        return oldLUFS != newLUFS
    }

    private func resolveLiveOrUpcomingSlot(in slots: [EnrichedEPGSlot], at now: Int) -> EnrichedEPGSlot? {
        if let airing = slots.first(where: { $0.slot.isAiring(at: now) }) {
            return airing
        }
        if let upcoming = slots.first(where: { $0.slot.endTime > now }) {
            return upcoming
        }
        return slots.last
    }

    private func findNextSlot(after slot: EnrichedEPGSlot, in slots: [EnrichedEPGSlot]) -> EnrichedEPGSlot? {
        if let idx = slots.firstIndex(where: {
            $0.slot.startTime == slot.slot.startTime && $0.video.videoId == slot.video.videoId
        }) {
            let nextIdx = idx + 1
            if nextIdx < slots.count {
                return slots[nextIdx]
            }
            return nil
        }
        return slots.first(where: { $0.slot.startTime >= slot.slot.endTime })
    }

    private func computeStartSeconds(
        for slot: EnrichedEPGSlot,
        at now: Int,
        useLiveClock: Bool
    ) -> Double {
        // LIVE broadcasts always start at the latest live edge rather than a stale &t= offset.
        if slot.video.isLiveOrUpcoming {
            return 0
        }
        guard useLiveClock, slot.slot.isAiring(at: now) else {
            return 0
        }
        let elapsed = Double(max(0, now - slot.slot.startTime))
        let maxOffset = Double(max(0, slot.video.rawDurationSec - 1))
        return min(elapsed, maxOffset)
    }

    private func activateSlot(
        _ slot: EnrichedEPGSlot,
        in themeSlots: [EnrichedEPGSlot],
        startSeconds: Double,
        applyAutoFullScreen: Bool
    ) {
        let safeStart = Self.safeNonNegativeDouble(startSeconds)
        activeThemeId = slot.slot.themeId
        activeSlot = slot
        nextSlot = findNextSlot(after: slot, in: themeSlots)
        pendingSponsorPrompt = nil
        restartedActiveVideoId = nil
        restartedActiveDeadline = 0
        requestedStartSeconds = safeStart
        playbackRequestId = UUID()
        pendingRatingMutation = nil
        isUpdatingVideoRating = false
        let cachedRating = videoRatingsById[slot.video.videoId] ?? .none
        currentVideoRating = cachedRating
        telemetry = PlayerTelemetry(
            videoId: slot.video.videoId,
            currentTimeSec: safeStart,
            durationSec: Double(max(0, slot.video.rawDurationSec)),
            videoRating: cachedRating
        )
        if applyAutoFullScreen && settings.launchFullScreenOnSelect {
            isFullScreen = true
        }
        ensureSponsorSegmentsForActivePlayback()
    }

    /// Computes a concise, human-readable provenance badge and tooltip explaining why a video
    /// appeared in this channel's schedule (e.g., `For You`, `Watch Later`, `Tag Feed`, `Gemini • 92%`, `Smart Match`, `New`).
    public static func resolveProvenance(
        video: Video,
        themeId: String,
        feedSignals: [FeedSignal],
        smartAssignment: SmartThemeAssignment?,
        now: Int
    ) -> (badge: String?, detail: String?) {
        let resolved = resolveProvenanceDetail(
            video: video,
            themeId: themeId,
            feedSignals: feedSignals,
            smartAssignment: smartAssignment,
            now: now
        )
        return (resolved.badge, resolved.detail)
    }

    /// Full provenance resolver including visual `SlotProvenanceStyle` for Gemini, Tag Feed, Feed Signal, and Recent Upload badges.
    public static func resolveProvenanceDetail(
        video: Video,
        themeId: String,
        feedSignals: [FeedSignal],
        smartAssignment: SmartThemeAssignment?,
        now: Int
    ) -> (badge: String?, detail: String?, style: SlotProvenanceStyle?) {
        let bestSignal = feedSignals
            .filter { $0.source != .likedVideos }
            .max { lhs, rhs in
                if lhs.source.badgePriority != rhs.source.badgePriority {
                    return lhs.source.badgePriority < rhs.source.badgePriority
                }
                return lhs.rank > rhs.rank
            }

        let feedDetail: String? = bestSignal.map { signal in
            switch signal.source {
            case .watchLater:
                return "Saved in your YouTube Watch Later playlist"
            case .homeFeed:
                return "Recommended on your YouTube Home feed"
            case .homeTopicChip:
                if let label = signal.topicLabel, !label.isEmpty {
                    return "From your YouTube Home \"\(label)\" topic feed"
                }
                return "From your YouTube Home topic feed"
            case .channelTag:
                if let label = signal.topicLabel, !label.isEmpty {
                    return "Pulled from channel tag \"\(label)\""
                }
                return "Pulled from channel topic tag feed"
            case .relatedUpNext:
                return "Recommended in YouTube Up Next from a video you watched"
            case .subscriptionsFeed:
                return "From your YouTube Subscriptions feed"
            case .likedVideos:
                return "From your YouTube Liked Videos"
            }
        }

        if let smartAssignment,
           !SpecialThemeIDs.isDedicatedFeedChannel(themeId),
           smartAssignment.source.isGeminiBacked {
            let pct = Int((smartAssignment.confidence * 100.0).rounded())
            let badge = "Gemini • \(pct)%"
            let modelSuffix = smartAssignment.modelName.map { " (\($0))" } ?? ""
            let scoreLabel = smartAssignment.source == .hybrid ? "hybrid score" : "match"
            let geminiLine = "Routed by Gemini Decisions (\(pct)% \(scoreLabel)\(modelSuffix))"
            let combinedDetail = feedDetail.map { "\($0) • \(geminiLine)" } ?? geminiLine
            return (badge, combinedDetail, .geminiDecision)
        }

        if let bestSignal, let feedDetail {
            let style: SlotProvenanceStyle = bestSignal.source == .channelTag ? .tagFeed : .feedSignal
            if let smartAssignment, !SpecialThemeIDs.isDedicatedFeedChannel(themeId) {
                return (bestSignal.source.shortBadge, "\(feedDetail) • \(smartAssignment.reason)", style)
            }
            return (bestSignal.source.shortBadge, feedDetail, style)
        }

        if let smartAssignment, !SpecialThemeIDs.isDedicatedFeedChannel(themeId) {
            return ("Smart Match", smartAssignment.reason, .localSmartMatch)
        }

        return (nil, nil, nil)
    }
}
