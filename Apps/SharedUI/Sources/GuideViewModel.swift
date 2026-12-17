import Foundation
import Observation
import TubeGuideDomain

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

    @ObservationIgnored private let store: any DatabaseStore
    @ObservationIgnored private let scheduler: any EPGScheduling
    @ObservationIgnored private let clock: any ClockProviding
    @ObservationIgnored private let autoTuneOnLoad: Bool
    @ObservationIgnored public let freezeUntunedTimelines: Bool
    @ObservationIgnored private var recordedWatchedVideoIds: Set<String> = []
    @ObservationIgnored private var pausedWatchIgnoredVideoIds: Set<String> = []
    @ObservationIgnored private var tuningGeneration: UInt64 = 0
    @ObservationIgnored private var snapshotGeneration: UInt64 = 0
    @ObservationIgnored private var restartedActiveVideoId: String?
    @ObservationIgnored private var nonRetuningUndoActionId: UUID?
    @ObservationIgnored private var lastNonZeroPlayerVolume: Double = 0.75
    @ObservationIgnored private var latestTelemetrySnapshot: PlayerTelemetry = PlayerTelemetry()
    @ObservationIgnored private var videoRatingsById: [String: VideoRating] = [:]
    @ObservationIgnored private var pendingRatingMutation: (videoId: String, previous: VideoRating, target: VideoRating)?
    @ObservationIgnored private var earlyEndSkippedPlaybackRequestId: UUID?
    @ObservationIgnored private var lastPersistedProgressByVideo: [String: (sec: Int, savedAt: Int)] = [:]
    @ObservationIgnored private var activeLoadCount: Int = 0

    public init(
        store: any DatabaseStore,
        scheduler: any EPGScheduling,
        clock: any ClockProviding = SystemClock(),
        autoTuneOnLoad: Bool = true,
        freezeUntunedTimelines: Bool? = nil
    ) {
        self.store = store
        self.scheduler = scheduler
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

    public func loadGuide(ensureSchedule: Bool = true) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let startTuningGeneration = tuningGeneration

        do {
            let now = clock.nowUnix
            if ensureSchedule {
                try await scheduler.ensureRollingSchedule(now: now)
            }
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: autoTuneOnLoad && activeSlot == nil && tuningGeneration == startTuningGeneration,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: startTuningGeneration
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func rebuildGuide() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        let startTuningGeneration = bumpTuningGeneration()

        do {
            let now = clock.nowUnix
            try await scheduler.rebuildSchedule(now: now)
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: autoTuneOnLoad || activeThemeId != nil,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: startTuningGeneration
            )
        } catch {
            errorMessage = error.localizedDescription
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
                segments: item.segments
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
                            segments: item.segments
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
                segments: anchorItem.segments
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
                        segments: item.segments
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
        if telemetry.videoId == videoId && telemetry.currentTimeSec.isFinite {
            elapsed = telemetry.currentTimeSec
        } else if requestedStartSeconds.isFinite && requestedStartSeconds > 0 {
            elapsed = requestedStartSeconds
        } else {
            return
        }
        let duration: Double = {
            if telemetry.videoId == videoId && telemetry.durationSec.isFinite && telemetry.durationSec > 0 {
                return telemetry.durationSec
            }
            return Double(max(0, current.video.rawDurationSec))
        }()
        if elapsed <= 0 || (duration > 0 && elapsed >= max(0, duration - 5)) {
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

    private func anchorUntunedThemeToNow(
        _ themeId: String,
        at now: Int,
        savedElapsedSec: Int = 0
    ) async -> [EnrichedEPGSlot] {
        let raw = (slotsByTheme[themeId] ?? []).sorted { $0.slot.startTime < $1.slot.startTime }
        guard let first = raw.first else { return [] }
        let desiredFirstStart = now - max(0, savedElapsedSec)
        let delta = desiredFirstStart - first.slot.startTime
        guard delta != 0 else { return raw }

        let shiftedEnriched = raw.map { item -> EnrichedEPGSlot in
            let shifted = EPGSlot(
                slotId: nil,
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
                segments: item.segments
            )
        }

        do {
            try await store.replaceAllSlots(
                forTheme: themeId,
                with: shiftedEnriched.map(\.slot)
            )
            slotsByTheme[themeId] = shiftedEnriched
            return shiftedEnriched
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
        let themeId = activeThemeId ?? current.slot.themeId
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
        guard activeSlot == nil else { return false }
        guard let session = await LastPlaybackSession.load(from: store) else { return false }
        guard session.positionSec >= 5 else { return false }
        if session.durationSec > 0 && session.positionSec >= max(5, session.durationSec - 12) {
            await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
            return false
        }
        guard themes.contains(where: { $0.themeId == session.themeId }) else { return false }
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
        // Only skip restoring if the video was actually completed (>= 95%), NOT merely because it
        // crossed the 15% / 60s local watch-history threshold earlier during this unfinished session.
        if let history = try? await store.fetchWatchHistory(videoId: session.videoId),
           history.percentWatched >= 95 && !history.allowReplay {
            await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
            return false
        }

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

        // Place the unfinished video at index 0 anchored at `now - clampedResume`, with remaining
        // channel slots packed contiguously behind it so the TV Guide reflects exact time remaining.
        let remainingWithoutSelf = existingSlots.filter { $0.video.videoId != session.videoId }
        let headStart = now - Int(clampedResume)
        let headEnd = headStart + effectiveDuration
        let headSlot = EPGSlot(
            slotId: nil,
            themeId: session.themeId,
            videoId: session.videoId,
            startTime: headStart,
            endTime: headEnd,
            curationScore: existingSlots.first(where: { $0.video.videoId == session.videoId })?.slot.curationScore ?? 1.0
        )
        let headEnriched = EnrichedEPGSlot(
            slot: headSlot,
            video: video,
            channel: channel,
            segments: segments
        )

        var cursor = max(now, headEnd)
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
                segments: item.segments
            ))
        }

        do {
            try await store.replaceAllSlots(forTheme: session.themeId, with: repacked.map(\.slot))
        } catch {
            return false
        }
        guard tuningGeneration == generation else { return false }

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
        let wasUntuned = (activeThemeId != themeId)
        if wasUntuned {
            await persistCurrentPlaybackCheckpoint(force: true)
            guard tuningGeneration == generation else { return }
            recordCurrentActiveProgressBeforeSwitching()
        }
        activeThemeId = themeId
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
            themeSlots = await anchorUntunedThemeToNow(themeId, at: now, savedElapsedSec: savedSec)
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
            let startSec: Double
            let persistedResume = await resolvePersistedResumeSeconds(for: targetSlot)
            guard tuningGeneration == generation else { return }
            if persistedResume >= 5 {
                startSec = persistedResume
            } else if freezeUntunedTimelines && wasUntuned {
                startSec = computeStartSeconds(for: targetSlot, at: now, useLiveClock: useLiveClock)
            } else {
                startSec = computeStartSeconds(for: targetSlot, at: now, useLiveClock: useLiveClock)
            }
            preferLiveEdgeOnStart = true
            activateSlot(targetSlot, in: themeSlots, startSeconds: startSec, applyAutoFullScreen: false)
        } else {
            clearActivePlaybackState()
        }
    }

    public func surfChannel(delta: Int) async {
        guard !themes.isEmpty else { return }
        if delta == 0 {
            if activeThemeId == nil, let first = themes.first {
                await selectTheme(first.themeId)
            }
            return
        }

        let count = themes.count
        let targetIndex: Int
        if let activeThemeId, let currentIndex = themes.firstIndex(where: { $0.themeId == activeThemeId }) {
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
        let wasUntuned = (activeThemeId != themeId)
        if wasUntuned || activeSlot?.video.videoId != slot.video.videoId {
            recordCurrentActiveProgressBeforeSwitching()
        }
        let now = clock.nowUnix
        activeThemeId = themeId

        let themeSlots: [EnrichedEPGSlot]
        let resolvedSlot: EnrichedEPGSlot
        if freezeUntunedTimelines && wasUntuned {
            themeSlots = await anchorUntunedThemeToNow(themeId, at: now)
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
        preferLiveEdgeOnStart = !startFromBeginning
        activateSlot(resolvedSlot, in: themeSlots, startSeconds: startSec, applyAutoFullScreen: true)
    }

    /// Swaps the clicked EPG program cell into the active `NOW` slot on its channel (moving the
    /// displaced current video into the clicked cell's position without gaps or overlaps) and
    /// immediately begins playback of the clicked video.
    public func swapAndPlaySlot(_ clickedSlot: EnrichedEPGSlot) async {
        let generation = bumpTuningGeneration()
        let themeId = clickedSlot.slot.themeId
        let wasUntuned = (activeThemeId != themeId)
        if wasUntuned || activeSlot?.video.videoId != clickedSlot.video.videoId {
            await persistCurrentPlaybackCheckpoint(force: true)
            guard tuningGeneration == generation else { return }
            recordCurrentActiveProgressBeforeSwitching()
        }
        let now = clock.nowUnix
        activeThemeId = themeId

        let themeSlots: [EnrichedEPGSlot]
        if freezeUntunedTimelines && wasUntuned {
            let initialFirst = (slotsByTheme[themeId] ?? [])
                .sorted { $0.slot.startTime < $1.slot.startTime }
                .first
            let savedSec: Int
            if let initialFirst, initialFirst.video.videoId == clickedSlot.video.videoId {
                savedSec = Self.safeClampedSeconds(clampedSavedProgress(for: initialFirst), roundingRule: .down)
            } else {
                savedSec = 0
            }
            themeSlots = await anchorUntunedThemeToNow(themeId, at: now, savedElapsedSec: savedSec)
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
            preferLiveEdgeOnStart = true
            activateSlot(target, in: themeSlots, startSeconds: startSec, applyAutoFullScreen: true)
            return
        }

        // Move or swap the clicked video into the active NOW position, then re-pack contiguous
        // start/end timestamps from `now` so the EPG timeline stays gap-free and overlap-free.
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

        let preservedPrefix = Array(reordered.prefix(targetInsertIndex))
        let repackedSuffix = Array(reordered.dropFirst(targetInsertIndex))

        let deleteFrom = min(now, repackedSuffix.map(\.slot.startTime).min() ?? now)
        var cursor = now

        var updatedPersistedSlots: [EPGSlot] = []
        var updatedEnrichedSuffix: [EnrichedEPGSlot] = []
        updatedPersistedSlots.reserveCapacity(repackedSuffix.count)
        updatedEnrichedSuffix.reserveCapacity(repackedSuffix.count)

        for item in repackedSuffix {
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
            updatedPersistedSlots.append(newSlot)
            updatedEnrichedSuffix.append(
                EnrichedEPGSlot(
                    slot: newSlot,
                    video: item.video,
                    channel: item.channel,
                    segments: item.segments
                )
            )
            cursor += duration
        }

        do {
            try await store.replaceSlots(
                forTheme: themeId,
                fromStartTime: deleteFrom,
                with: updatedPersistedSlots
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        guard tuningGeneration == generation else { return }

        let fullUpdatedThemeSlots = preservedPrefix + updatedEnrichedSuffix
        slotsByTheme[themeId] = fullUpdatedThemeSlots

        let swappedTarget = fullUpdatedThemeSlots[min(targetInsertIndex, fullUpdatedThemeSlots.count - 1)]
        let swappedResume = await resolvePersistedResumeSeconds(for: swappedTarget)
        guard tuningGeneration == generation else { return }
        if swappedResume >= 5 {
            _ = await anchorUntunedThemeToNow(themeId, at: now, savedElapsedSec: Int(swappedResume))
            guard tuningGeneration == generation else { return }
        }
        let finalSlots = slotsByTheme[themeId] ?? fullUpdatedThemeSlots
        let finalTarget = finalSlots.first(where: { $0.video.videoId == swappedTarget.video.videoId }) ?? swappedTarget
        preferLiveEdgeOnStart = true
        activateSlot(finalTarget, in: finalSlots, startSeconds: swappedResume, applyAutoFullScreen: true)
    }

    public func restartCurrentVideoFromBeginning() {
        guard let current = activeSlot else { return }
        startedProgressByVideoId.removeValue(forKey: current.video.videoId)
        restartedActiveVideoId = current.video.videoId
        requestedStartSeconds = 0
        preferLiveEdgeOnStart = false
        playbackRequestId = UUID()
        pendingSponsorPrompt = nil
        telemetry.currentTimeSec = 0
        let videoId = current.video.videoId
        let storeRef = store
        let now = clock.nowUnix
        Task {
            await PlaybackResumeStore.remove(videoId: videoId, now: now, in: storeRef)
        }
    }

    /// Untunes the active channel so the user can browse the Live Guide while untuned channels
    /// simply stay frozen at their current position without marking any video as watched.
    public func untuneChannel() {
        _ = bumpTuningGeneration()
        let hadSlot = activeSlot
        let now = clock.nowUnix
        recordCurrentActiveProgressBeforeSwitching()
        activeThemeId = nil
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
        let themeId = activeThemeId ?? slot.slot.themeId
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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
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
        let themeId = activeThemeId ?? slot.slot.themeId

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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: false,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: nil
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
        let themeId = activeThemeId ?? slot.slot.themeId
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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: false,
                preferredThemeId: nil,
                preferredVideoId: nil,
                tuneToLiveClock: nil,
                expectedTuningGeneration: nil
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Enables or pauses automatic watch history recording (`Record Watch History` / `Don't Record Watch History`).
    public func setRecordWatchHistory(_ enabled: Bool) async {
        errorMessage = nil
        do {
            var latest = try await store.fetchCurationSettings()
            latest.recordWatchHistory = enabled
            try await store.saveCurationSettings(latest, updatedAt: clock.nowUnix)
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
        let themeId = activeThemeId ?? slot.slot.themeId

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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func hideCurrentCreatorFromTheme() async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = activeThemeId ?? slot.slot.themeId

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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func blockCurrentChannelGlobally() async {
        guard let slot = activeSlot else { return }
        let generation = bumpTuningGeneration()
        let themeId = activeThemeId ?? slot.slot.themeId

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
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: tuningGeneration == generation,
                preferredThemeId: tuningGeneration == generation ? themeId : nil,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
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
                    expectedTuningGeneration: nil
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
        do {
            var latest = try await store.fetchCurationSettings()
            let nextMode = latest.effectiveAudioMode(for: activeThemeId).nextQuickToggle
            if let activeThemeId, latest.perThemeAudioOverrides[activeThemeId] != nil {
                latest.perThemeAudioOverrides[activeThemeId] = nextMode
            } else {
                latest.audioNormalizationMode = nextMode
            }
            try await store.saveCurationSettings(latest, updatedAt: clock.nowUnix)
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
            var latest = try await store.fetchCurationSettings()
            latest.speechEnhancementMode = mode
            try await store.saveCurationSettings(latest, updatedAt: clock.nowUnix)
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
                    segments: current.segments
                )
            }
            if let upcoming = nextSlot, upcoming.channel.channelId == trimmed {
                nextSlot = EnrichedEPGSlot(
                    slot: upcoming.slot,
                    video: upcoming.video,
                    channel: target,
                    segments: upcoming.segments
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
                            segments: item.segments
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

    public func handleTelemetry(_ telemetry: PlayerTelemetry) async {
        let isActiveVideo = activeSlot?.video.videoId == telemetry.videoId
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
        guard telemetry.isPlaying else { return }
        let videoId = telemetry.videoId
        guard !videoId.isEmpty else { return }
        if !autoTuneOnLoad {
            guard activeSlot?.video.videoId == videoId else { return }
        }
        guard telemetry.currentTimeSec.isFinite, telemetry.currentTimeSec > 0 else { return }

        // Periodic durable checkpoint (~every 10s) for the currently active video so reopening
        // after a crash/close resumes mid-video.
        if isActiveVideo {
            await persistCurrentPlaybackCheckpoint(force: false)
        }

        // Optional early end-screen skip: jump cleanly to the next video right before YouTube's
        // "Recommended for you" endscreen appears, while guaranteeing the video is marked 100% watched.
        if settings.skipEndScreenEnabled,
           let currentActive = activeSlot,
           currentActive.video.videoId == videoId,
           !currentActive.video.isLiveOrUpcoming,
           earlyEndSkippedPlaybackRequestId != playbackRequestId {
            let effectiveDur = (telemetry.durationSec.isFinite && telemetry.durationSec > 0)
                ? telemetry.durationSec
                : Double(max(0, currentActive.video.rawDurationSec))
            let leadSec = Double(min(30, max(1, settings.skipEndScreenLeadSeconds)))
            if effectiveDur >= leadSec + 12.0, telemetry.currentTimeSec >= (effectiveDur - leadSec) {
                earlyEndSkippedPlaybackRequestId = playbackRequestId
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
                        let updated = await PausedWatchHistoryRegistry.remove(videoId: videoId, in: store, now: clock.nowUnix)
                        pausedWatchIgnoredVideoIds = updated
                    }
                } else {
                    let updated = await PausedWatchHistoryRegistry.add(videoId: videoId, in: store, now: clock.nowUnix)
                    pausedWatchIgnoredVideoIds = updated
                }
                startedProgressByVideoId.removeValue(forKey: videoId)
                await PlaybackResumeStore.remove(videoId: videoId, now: clock.nowUnix, in: store)
                await LastPlaybackSession.clear(in: store, now: clock.nowUnix)
                await handleVideoEnded()
                return
            }
        }

        // When "Don't Record Watch History" is active, ignore unattended/background plays
        // locally AND remember their IDs so YouTube /feed/history sync won't pull them back in later.
        if !settings.recordWatchHistory {
            if pausedWatchIgnoredVideoIds.insert(videoId).inserted {
                let updated = await PausedWatchHistoryRegistry.add(videoId: videoId, in: store, now: clock.nowUnix)
                if !updated.isEmpty {
                    pausedWatchIgnoredVideoIds = updated
                }
            }
            return
        }

        guard !recordedWatchedVideoIds.contains(videoId) else { return }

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
        guard candidateEntry.isConsideredWatched(settings: settings) else { return }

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
                let updated = await PausedWatchHistoryRegistry.remove(videoId: videoId, in: store, now: clock.nowUnix)
                pausedWatchIgnoredVideoIds = updated
            }
        } catch {
            recordedWatchedVideoIds.remove(videoId)
            errorMessage = error.localizedDescription
        }
    }

    public func recordSponsorSkip(_ event: SponsorSkipEvent) async {
        recentSkipEvents.insert(event, at: 0)
        if recentSkipEvents.count > Self.maxRecentSkipEvents {
            recentSkipEvents.removeLast(recentSkipEvents.count - Self.maxRecentSkipEvents)
        }

        if pendingSponsorPrompt?.segmentUUID == event.segmentUUID {
            pendingSponsorPrompt = nil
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

    public func handleVideoEnded() async {
        guard settings.continuousPlay else { return }
        guard let themeId = activeThemeId ?? activeSlot?.slot.themeId else { return }
        let generation = bumpTuningGeneration()

        if let endedVideoId = activeSlot?.video.videoId {
            startedProgressByVideoId.removeValue(forKey: endedVideoId)
            await PlaybackResumeStore.remove(videoId: endedVideoId, now: clock.nowUnix, in: store)
        }
        await LastPlaybackSession.clear(in: store, now: clock.nowUnix)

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
                var cursor = now - nextResumeInt
                advancedSlots = remainingSlice.enumerated().map { idx, item in
                    let dur = max(
                        ConfigConstants.minEffectiveDurationSec,
                        item.slot.durationSec > 0 ? item.slot.durationSec : item.video.effectiveDurationSec
                    )
                    let start = (idx == 0) ? cursor : max(now, cursor)
                    let repacked = EPGSlot(
                        slotId: nil,
                        themeId: themeId,
                        videoId: item.video.videoId,
                        startTime: start,
                        endTime: start + dur,
                        curationScore: item.slot.curationScore
                    )
                    cursor = repacked.endTime
                    return EnrichedEPGSlot(
                        slot: repacked,
                        video: item.video,
                        channel: item.channel,
                        segments: item.segments
                    )
                }
                do {
                    try await store.replaceAllSlots(forTheme: themeId, with: advancedSlots.map(\.slot))
                } catch {
                    errorMessage = error.localizedDescription
                }
                guard tuningGeneration == generation else { return }
                slotsByTheme[themeId] = advancedSlots
                if let firstAdvanced = advancedSlots.first {
                    activateSlot(firstAdvanced, in: advancedSlots, startSeconds: nextResume, applyAutoFullScreen: false)
                    return
                }
            }

            activateSlot(targetNext, in: themeSlots, startSeconds: nextResume, applyAutoFullScreen: false)
            return
        }

        // Horizon exhausted in current snapshot: ensure schedule and look for next slot.
        do {
            let now = clock.nowUnix
            try await scheduler.ensureRollingSchedule(now: now)
            guard tuningGeneration == generation else { return }
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: true,
                preferredThemeId: themeId,
                preferredVideoId: nil,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func handleUnplayableVideo(videoId: String) async {
        // Ignore stale unplayable callbacks for videos that are no longer actively tuned.
        guard activeSlot?.video.videoId == videoId else { return }
        guard let themeId = activeThemeId ?? activeSlot?.slot.themeId else { return }
        let generation = tuningGeneration

        errorMessage = nil
        do {
            let now = clock.nowUnix
            let replacement = try await scheduler.replaceUnplayableVideo(
                themeId: themeId,
                videoId: videoId,
                now: now
            )
            startedProgressByVideoId.removeValue(forKey: videoId)
            guard tuningGeneration == generation else { return }
            try await reloadGuideSnapshot(
                now: now,
                forceRetune: true,
                preferredThemeId: themeId,
                preferredVideoId: replacement?.videoId,
                tuneToLiveClock: false,
                expectedTuningGeneration: generation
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

    private func reloadGuideSnapshot(
        now: Int,
        forceRetune: Bool,
        preferredThemeId: String?,
        preferredVideoId: String?,
        tuneToLiveClock: Bool?,
        expectedTuningGeneration: UInt64? = nil
    ) async throws {
        snapshotGeneration &+= 1
        let mySnapshotGen = snapshotGeneration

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
            let segments = segmentsByVideoId[slot.videoId] ?? []
            let enriched = EnrichedEPGSlot(
                slot: slot,
                video: video,
                channel: channel,
                segments: segments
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
        self.pausedWatchIgnoredVideoIds.formUnion(loadedPausedIgnoredIds)
        if self.themes != activeThemes { self.themes = activeThemes }
        self.slotsByTheme = grouped
        if self.totalTimeSavedSec != timeSaved { self.totalTimeSavedSec = timeSaved }
        pruneVideoTrackingCaches()

        let tuningChangedDuringAwait = expectedTuningGeneration.map { $0 != tuningGeneration } ?? false

        // Reconcile activeThemeId: never revert a newer user tune/untune performed mid-await.
        let resolvedThemeId: String?
        if tuningChangedDuringAwait {
            if let liveThemeId = activeThemeId, activeThemeIds.contains(liveThemeId) {
                resolvedThemeId = liveThemeId
            } else {
                resolvedThemeId = nil
            }
        } else if let preferredThemeId, activeThemeIds.contains(preferredThemeId) {
            resolvedThemeId = preferredThemeId
        } else if let currentThemeId = activeThemeId, activeThemeIds.contains(currentThemeId) {
            resolvedThemeId = currentThemeId
        } else if autoTuneOnLoad {
            resolvedThemeId = activeThemes.first?.themeId
        } else {
            resolvedThemeId = nil
        }
        self.activeThemeId = resolvedThemeId

        guard let resolvedThemeId else {
            clearActivePlaybackState()
            return
        }

        let themeSlots = grouped[resolvedThemeId] ?? []
        let effectiveForceRetune = forceRetune && !tuningChangedDuringAwait

        // If not forcing a retune and the currently active slot still belongs to this theme,
        // refresh its enriched metadata in place without disrupting playback (even if `startTime`
        // shifted or the user paused past `endTime`, as long as it wasn't dismissed/unavailable/blocked).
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
                return
            }

            let freshVideo: Video?
            if let cached = videosById[currentSlot.video.videoId] {
                freshVideo = cached
            } else {
                freshVideo = try? await store.fetchVideo(id: currentSlot.video.videoId)
            }
            guard snapshotGeneration == mySnapshotGen else { return }
            let freshChannel = freshVideo.flatMap { channelsById[$0.channelId] } ?? currentSlot.channel
            let isHiddenInTheme = excludedChannelIdsByTheme[resolvedThemeId]?.contains(freshChannel.channelId) ?? false
            if let freshVideo,
               !freshVideo.isDismissed,
               !freshVideo.isUnavailable,
               !freshChannel.isBlocked,
               !isHiddenInTheme {
                let freshSegments = segmentsByVideoId[freshVideo.videoId] ?? currentSlot.segments
                let preserved = EnrichedEPGSlot(
                    slot: currentSlot.slot,
                    video: freshVideo,
                    channel: freshChannel,
                    segments: freshSegments
                )
                self.activeSlot = preserved
                self.nextSlot = findNextSlot(after: preserved, in: themeSlots) ?? themeSlots.first
                return
            }
        }

        if tuningChangedDuringAwait {
            // User already switched channels while this background refresh was in flight;
            // do not interrupt or retune their current player session.
            return
        }

        let useLiveClock = tuneToLiveClock ?? (loadedSettings.channelTuningMode == .syncToLiveClock)
        let targetSlot: EnrichedEPGSlot?
        if let preferredVideoId,
           let preferredMatch = themeSlots.first(where: { $0.video.videoId == preferredVideoId && $0.slot.isAiring(at: now) })
            ?? themeSlots.first(where: { $0.video.videoId == preferredVideoId }) {
            targetSlot = preferredMatch
        } else {
            targetSlot = resolveLiveOrUpcomingSlot(in: themeSlots, at: now)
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
        return tuningGeneration
    }

    private func clearActivePlaybackState() {
        activeSlot = nil
        nextSlot = nil
        pendingSponsorPrompt = nil
        requestedStartSeconds = 0
        playbackRequestId = UUID()
        telemetry = PlayerTelemetry()
        restartedActiveVideoId = nil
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
        activeSlot = slot
        nextSlot = findNextSlot(after: slot, in: themeSlots)
        pendingSponsorPrompt = nil
        restartedActiveVideoId = nil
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
    }
}
