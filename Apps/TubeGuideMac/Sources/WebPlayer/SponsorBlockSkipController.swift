import Foundation
import TubeGuideDomain

/// Action emitted by `SponsorBlockSkipController` in response to live `PlayerTelemetry` or user confirmation.
public enum SponsorBlockDecision: Sendable, Equatable {
    case seekTo(seconds: Double, event: SponsorSkipEvent)
    case setMuted(Bool, segment: SponsorSegment?)
    case promptSkip(SponsorSegment)
    case clearPrompt
    case confirmUnplayable(videoId: String)
}

/// Pure-Swift, deterministic SponsorBlock skip/mute/prompt & unplayable-video decision engine.
public struct SponsorBlockSkipController: Sendable, Equatable {
    /// Tail guard (`0.25s`) preventing seek loops when landing right near a segment boundary.
    public static let skipTailGuardSec: Double = 0.25
    /// Upper bound on waiting for an async programmatic skip seek to settle before allowing retry/new skips.
    public static let pendingSeekTimeoutSec: TimeInterval = 2.0
    /// Maximum bounded seek attempts per segment before giving up to prevent infinite seek loops.
    public static let maxSkipAttemptsPerSegment: Int = 3

    public private(set) var videoId: String
    public private(set) var segments: [SponsorSegment]
    public var settings: CurationSettings
    public let manualSeekGraceSec: TimeInterval
    public let unplayableDelaySec: TimeInterval

    public private(set) var lastSkippedEvent: SponsorSkipEvent?
    public private(set) var activePromptSegment: SponsorSegment?
    public private(set) var activeMuteSegment: SponsorSegment?
    /// Whether TubeGuide initiated the current SponsorBlock mute (vs the player already being user-muted).
    public private(set) var didInitiateMute: Bool = false
    private var isUserManuallyMuted: Bool = false
    private var hasExplicitManualMuteState: Bool = false
    public private(set) var skippedSegmentUUIDs: Set<String> = []
    public private(set) var lastObservedTimeSec: Double?
    public private(set) var expectedStartSeconds: Double = 0

    private var hasSettledInitialStart: Bool = true
    private var initialStartSettleDeadline: TimeInterval = 0
    private var preStartSuppressedUUIDs: Set<String> = []
    private var lastObservedDurationSec: Double = 0
    private var lastSkippedSegmentUUIDs: Set<String> = []
    private var graceLockExpiries: [String: TimeInterval] = [:]
    private var pendingSeekTarget: Double?
    private var pendingSeekExpiresAt: TimeInterval = 0
    private var pendingSeekSegmentUUIDs: Set<String> = []
    private var nextSeekToken: UInt64 = 0
    public private(set) var activePendingSeekToken: UInt64 = 0
    private var skipAttemptCounts: [String: Int] = [:]
    private var hasUserScrubbedSinceReset: Bool = false
    private var lastEvaluatedTelemetry: PlayerTelemetry?
    private var unavailableSince: TimeInterval?
    private var confirmedUnplayableVideoId: String?

    public init(
        videoId: String = "",
        segments: [SponsorSegment] = [],
        settings: CurationSettings = CurationSettings(),
        manualSeekGraceSec: TimeInterval = Double(ConfigConstants.sponsorBlockManualSeekGraceSec),
        unplayableDelaySec: TimeInterval = Double(ConfigConstants.unplayableAutoReplaceDelaySec)
    ) {
        self.videoId = videoId
        self.segments = Self.sortedSegments(segments)
        self.settings = settings
        self.manualSeekGraceSec = manualSeekGraceSec
        self.unplayableDelaySec = unplayableDelaySec
    }

    /// Resets per-video tracking state when switching to a new video.
    /// When `expectedStartSeconds > 1`, segments ending before `expectedStartSeconds` are pre-marked
    /// skipped and evaluation waits for initial resume seek to settle so a 0:00 sponsor segment
    /// cannot yank a resumed video back to the beginning.
    public mutating func reset(
        for videoId: String,
        segments: [SponsorSegment],
        expectedStartSeconds: Double = 0
    ) {
        let safeStart = (expectedStartSeconds.isFinite && expectedStartSeconds > 0) ? expectedStartSeconds : 0
        self.videoId = videoId
        self.segments = Self.sortedSegments(segments)
        self.lastSkippedEvent = nil
        self.lastSkippedSegmentUUIDs.removeAll()
        self.activePromptSegment = nil
        self.activeMuteSegment = nil
        self.didInitiateMute = false
        self.skippedSegmentUUIDs.removeAll()
        self.preStartSuppressedUUIDs.removeAll()
        self.graceLockExpiries.removeAll()
        self.pendingSeekTarget = nil
        self.pendingSeekExpiresAt = 0
        self.pendingSeekSegmentUUIDs.removeAll()
        self.activePendingSeekToken = 0
        self.skipAttemptCounts.removeAll()
        self.hasUserScrubbedSinceReset = false
        self.lastEvaluatedTelemetry = nil
        self.unavailableSince = nil
        self.confirmedUnplayableVideoId = nil
        self.lastObservedTimeSec = nil
        self.lastObservedDurationSec = 0
        self.expectedStartSeconds = safeStart
        if safeStart > 1.0 {
            self.hasSettledInitialStart = false
            self.initialStartSettleDeadline = 0
            for segment in self.segments where segment.endSec <= safeStart - Self.skipTailGuardSec {
                self.preStartSuppressedUUIDs.insert(segment.segmentUUID)
            }
        } else {
            self.hasSettledInitialStart = true
            self.initialStartSettleDeadline = 0
        }
    }

    /// Resets transient mute/prompt/seek state after a WebContent process crash reload
    /// while preserving skipped UUIDs and arming `expectedStartSeconds`.
    public mutating func resetTransientPlaybackStateForReload(expectedStartSeconds: Double) {
        let safeStart = (expectedStartSeconds.isFinite && expectedStartSeconds > 0) ? expectedStartSeconds : 0
        self.activePromptSegment = nil
        self.activeMuteSegment = nil
        self.didInitiateMute = false
        self.pendingSeekTarget = nil
        self.pendingSeekExpiresAt = 0
        self.pendingSeekSegmentUUIDs.removeAll()
        self.activePendingSeekToken = 0
        self.hasUserScrubbedSinceReset = false
        self.lastEvaluatedTelemetry = nil
        self.expectedStartSeconds = safeStart
        if safeStart > 1.0 {
            self.hasSettledInitialStart = false
            self.initialStartSettleDeadline = 0
            for segment in self.segments where segment.endSec <= safeStart - Self.skipTailGuardSec {
                self.preStartSuppressedUUIDs.insert(segment.segmentUUID)
            }
        }
    }

    /// Replaces the segment list for the current video without clearing playback timers or grace locks.
    /// Pre-suppresses earlier segments only while the initial resume start is still active (never after
    /// the viewer has manually scrubbed back to an earlier timestamp).
    public mutating func updateSegments(_ segments: [SponsorSegment]) {
        self.segments = Self.sortedSegments(segments)
        let shouldPreSuppressBeforeStart = expectedStartSeconds > 1.0
            && (!hasSettledInitialStart
                || (!hasUserScrubbedSinceReset
                    && (lastObservedTimeSec ?? expectedStartSeconds) >= expectedStartSeconds - 5.0))
        if shouldPreSuppressBeforeStart {
            for segment in self.segments where segment.endSec <= expectedStartSeconds - Self.skipTailGuardSec {
                self.preStartSuppressedUUIDs.insert(segment.segmentUUID)
            }
        }
    }

    /// Re-evaluates the latest valid telemetry snapshot immediately after segments or settings change.
    public mutating func reevaluateLastTelemetry(now: TimeInterval) -> [SponsorBlockDecision] {
        guard let telemetry = lastEvaluatedTelemetry else { return [] }
        return evaluate(telemetry: telemetry, now: now)
    }

    /// Rolls back an in-flight programmatic skip ONLY when `token` matches `activePendingSeekToken`.
    public mutating func handlePendingSeekFailed(token: UInt64) {
        guard token != 0, activePendingSeekToken == token, pendingSeekTarget != nil else { return }
        rollbackPendingSeekUUIDsForRetry()
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        pendingSeekSegmentUUIDs.removeAll()
        activePendingSeekToken = 0
    }

    /// Rolls back an in-flight programmatic skip if the player reported that `seekTo` failed
    /// (e.g. player/video element not ready yet), allowing bounded retry on the next ready tick.
    public mutating func handlePendingSeekFailed(targetSeconds: Double) {
        guard let target = pendingSeekTarget, abs(target - targetSeconds) <= 0.5 else { return }
        handlePendingSeekFailed(token: activePendingSeekToken)
    }

    /// Evaluates live player telemetry at monotonic/epoch timestamp `now` and returns all resulting decisions.
    public mutating func evaluate(
        telemetry: PlayerTelemetry,
        now: TimeInterval
    ) -> [SponsorBlockDecision] {
        var decisions: [SponsorBlockDecision] = []

        if videoId.isEmpty && !telemetry.videoId.isEmpty {
            videoId = telemetry.videoId
        }
        // Reject stale cross-video telemetry from a previously loaded video.
        if !videoId.isEmpty && !telemetry.videoId.isEmpty && telemetry.videoId != videoId {
            return []
        }
        let effectiveVideoId = telemetry.videoId.isEmpty ? videoId : telemetry.videoId

        // 1. Unplayable video continuous delay evaluation (independent of SponsorBlock toggle).
        if telemetry.isUnavailable {
            if unavailableSince == nil {
                unavailableSince = now
            }
            if let start = unavailableSince,
               (now - start) >= unplayableDelaySec,
               confirmedUnplayableVideoId != effectiveVideoId
            {
                confirmedUnplayableVideoId = effectiveVideoId
                decisions.append(.confirmUnplayable(videoId: effectiveVideoId))
            }
        } else {
            unavailableSince = nil
            confirmedUnplayableVideoId = nil
        }

        // Prune expired manual-scrub / undo grace locks only when non-empty.
        if !graceLockExpiries.isEmpty {
            graceLockExpiries = graceLockExpiries.filter { $0.value > now }
        }

        let currentTime = telemetry.currentTimeSec
        guard currentTime.isFinite, currentTime >= 0 else {
            return decisions
        }
        // Never evaluate or burn SponsorBlock segments while a YouTube ad is playing or
        // before the player has loaded metadata/started playing (e.g. premature atDocumentEnd t=0).
        guard !telemetry.isAdPlaying else {
            return decisions
        }
        guard telemetry.durationSec > 0 || telemetry.isPlaying else {
            return decisions
        }
        if telemetry.durationSec.isFinite && telemetry.durationSec > 0 {
            lastObservedDurationSec = telemetry.durationSec
        }

        // Wait for initial `&t=Ns` resume seek to settle before running SponsorBlock evaluation
        // so early `t=0` ticks on a video with a 0:00 sponsor segment never yank playback back.
        if !hasSettledInitialStart && expectedStartSeconds > 1.0 {
            if initialStartSettleDeadline == 0 {
                initialStartSettleDeadline = now + 6.0
            }
            if currentTime >= expectedStartSeconds - 5.0 || now >= initialStartSettleDeadline {
                hasSettledInitialStart = true
            } else {
                return decisions
            }
        }

        lastObservedTimeSec = currentTime
        lastEvaluatedTelemetry = telemetry

        // Confirm or time out any in-flight skip seek; if it timed out without reaching the target,
        // roll back eligible UUIDs so the segment can retry (up to `maxSkipAttemptsPerSegment`).
        if let target = pendingSeekTarget {
            if currentTime >= target - Self.skipTailGuardSec {
                pendingSeekTarget = nil
                pendingSeekExpiresAt = 0
                pendingSeekSegmentUUIDs.removeAll()
                activePendingSeekToken = 0
            } else if now >= pendingSeekExpiresAt {
                rollbackPendingSeekUUIDsForRetry()
                pendingSeekTarget = nil
                pendingSeekExpiresAt = 0
                pendingSeekSegmentUUIDs.removeAll()
                activePendingSeekToken = 0
            }
        }

        // 2. If SponsorBlock is disabled, clear any active mute/prompt and perform no skip/prompt actions.
        guard settings.sponsorBlockEnabled else {
            pendingSeekTarget = nil
            pendingSeekExpiresAt = 0
            pendingSeekSegmentUUIDs.removeAll()
            activePendingSeekToken = 0
            if activeMuteSegment != nil {
                let shouldRestoreUnmute = didInitiateMute
                activeMuteSegment = nil
                didInitiateMute = false
                if shouldRestoreUnmute {
                    decisions.append(.setMuted(false, segment: nil))
                }
            }
            if activePromptSegment != nil {
                activePromptSegment = nil
                decisions.append(.clearPrompt)
            }
            return decisions
        }

        // 3. Auto-skip evaluation for `.skip` action segments in `.autoSkip` categories,
        //    coalescing overlapping/contiguous ranges so playback always jumps to the furthest endSec.
        var didEmitAutoSkip = false
        if let coalesced = matchingCoalescedAutoSkip(at: currentTime, now: now) {
            let primary = coalesced.primary
            let clampedMergedEnd = (lastObservedDurationSec > 0 && coalesced.mergedEnd > lastObservedDurationSec)
                ? lastObservedDurationSec
                : coalesced.mergedEnd
            let mergedEnd = max(currentTime, clampedMergedEnd)
            let subsumedUUIDs = coalesced.subsumedUUIDs

            if let inFlightTarget = pendingSeekTarget, mergedEnd <= inFlightTarget {
                skippedSegmentUUIDs.formUnion(subsumedUUIDs)
                pendingSeekSegmentUUIDs.formUnion(subsumedUUIDs)
            } else if mergedEnd > currentTime {
                skippedSegmentUUIDs.formUnion(subsumedUUIDs)
                for uuid in subsumedUUIDs {
                    skipAttemptCounts[uuid, default: 0] += 1
                }
                let savedSec = max(0, mergedEnd - max(currentTime, primary.startSec))
                let event = SponsorSkipEvent(
                    videoId: effectiveVideoId.isEmpty ? primary.videoId : effectiveVideoId,
                    segmentUUID: primary.segmentUUID,
                    category: primary.category,
                    startSec: primary.startSec,
                    endSec: mergedEnd,
                    savedSec: savedSec,
                    skippedAt: Int(now)
                )
                lastSkippedEvent = event
                lastSkippedSegmentUUIDs = subsumedUUIDs
                pendingSeekTarget = mergedEnd
                pendingSeekExpiresAt = now + Self.pendingSeekTimeoutSec
                pendingSeekSegmentUUIDs.formUnion(subsumedUUIDs)
                nextSeekToken &+= 1
                activePendingSeekToken = nextSeekToken
                didEmitAutoSkip = true

                if let activePrompt = activePromptSegment,
                   subsumedUUIDs.contains(activePrompt.segmentUUID) || activePrompt.endSec <= mergedEnd
                {
                    activePromptSegment = nil
                    decisions.append(.clearPrompt)
                }
                if activeMuteSegment != nil {
                    let shouldRestoreUnmute = didInitiateMute && !isUserManuallyMuted
                    activeMuteSegment = nil
                    didInitiateMute = false
                    if shouldRestoreUnmute {
                        decisions.append(.setMuted(false, segment: nil))
                    }
                }
                decisions.append(.seekTo(seconds: mergedEnd, event: event))
            }
        }

        // Do not emit stale pre-seek mute/prompt decisions while an auto-skip seek is in flight.
        guard !didEmitAutoSkip && pendingSeekTarget == nil else {
            return decisions
        }

        // 4. Mute segment enter / exit evaluation (`actionType == .mute`), preserving user mute state.
        let effectiveUserMuted = hasExplicitManualMuteState ? isUserManuallyMuted : (telemetry.isMuted || isUserManuallyMuted)
        let matchingMute = matchingMuteSegment(at: currentTime, now: now)
        if let muteSegment = matchingMute {
            if activeMuteSegment == nil {
                activeMuteSegment = muteSegment
                if !effectiveUserMuted {
                    didInitiateMute = true
                    decisions.append(.setMuted(true, segment: muteSegment))
                } else {
                    didInitiateMute = false
                }
            } else if activeMuteSegment?.segmentUUID != muteSegment.segmentUUID {
                activeMuteSegment = muteSegment
                if didInitiateMute || !effectiveUserMuted {
                    didInitiateMute = true
                    decisions.append(.setMuted(true, segment: muteSegment))
                }
            }
        } else if activeMuteSegment != nil {
            let shouldRestoreUnmute = didInitiateMute && !isUserManuallyMuted
            activeMuteSegment = nil
            didInitiateMute = false
            if shouldRestoreUnmute {
                decisions.append(.setMuted(false, segment: nil))
            }
        }

        // 5. Prompt-to-skip enter / exit evaluation.
        let matchingPrompt = matchingPromptSegment(at: currentTime, now: now)
        if let promptSegment = matchingPrompt {
            if activePromptSegment?.segmentUUID != promptSegment.segmentUUID {
                activePromptSegment = promptSegment
                decisions.append(.promptSkip(promptSegment))
            }
        } else if activePromptSegment != nil {
            activePromptSegment = nil
            decisions.append(.clearPrompt)
        }

        return decisions
    }

    /// Activates the manual-scrub grace lock (`manualSeekGraceSec`) for every segment covering `timeSec`.
    public mutating func recordManualScrub(to timeSec: Double, now: TimeInterval) {
        guard timeSec.isFinite, timeSec >= 0 else { return }
        hasUserScrubbedSinceReset = true
        hasSettledInitialStart = true
        preStartSuppressedUUIDs.removeAll()
        lastEvaluatedTelemetry = nil
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        pendingSeekSegmentUUIDs.removeAll()
        activePendingSeekToken = 0
        let expiry = now + manualSeekGraceSec
        for segment in segments where segment.startSec <= timeSec && timeSec < segment.endSec {
            graceLockExpiries[segment.segmentUUID] = max(graceLockExpiries[segment.segmentUUID] ?? 0, expiry)
        }
    }

    /// Records an explicit user mute/unmute command so exiting a SponsorBlock mute segment
    /// will not overwrite the user's chosen mute state.
    public mutating func recordManualMute(isMuted: Bool) {
        hasExplicitManualMuteState = true
        isUserManuallyMuted = isMuted
        didInitiateMute = false
    }

    /// Confirms the currently active `.promptSkip` segment, returning a `.seekTo` decision if one is active.
    public mutating func confirmPromptedSkip(now: TimeInterval) -> SponsorBlockDecision? {
        guard let segment = activePromptSegment else {
            return nil
        }

        activePromptSegment = nil
        skippedSegmentUUIDs.insert(segment.segmentUUID)

        let effectiveVideoId = videoId.isEmpty ? segment.videoId : videoId
        let referenceTime = max(lastObservedTimeSec ?? segment.startSec, segment.startSec)
        let effectiveEnd = (lastObservedDurationSec > 0 && segment.endSec > lastObservedDurationSec)
            ? lastObservedDurationSec
            : segment.endSec
        let savedSec = max(0, effectiveEnd - referenceTime)

        let event = SponsorSkipEvent(
            videoId: effectiveVideoId,
            segmentUUID: segment.segmentUUID,
            category: segment.category,
            startSec: segment.startSec,
            endSec: effectiveEnd,
            savedSec: savedSec,
            skippedAt: Int(now)
        )
        lastSkippedEvent = event
        lastSkippedSegmentUUIDs = [segment.segmentUUID]
        skipAttemptCounts[segment.segmentUUID, default: 0] += 1
        pendingSeekTarget = effectiveEnd
        pendingSeekExpiresAt = now + Self.pendingSeekTimeoutSec
        pendingSeekSegmentUUIDs = [segment.segmentUUID]
        nextSeekToken &+= 1
        activePendingSeekToken = nextSeekToken
        return .seekTo(seconds: effectiveEnd, event: event)
    }

    /// Undoes the most recent skip, returning its `startSec`, keeping the undone segment locked
    /// for the rest of this playback, and extending the grace lock across its full duration + 5s.
    public mutating func undoLastSkip(now: TimeInterval) -> Double? {
        guard let event = lastSkippedEvent else {
            return nil
        }
        let undoneUUIDs = lastSkippedSegmentUUIDs.union([event.segmentUUID])
        hasUserScrubbedSinceReset = true
        hasSettledInitialStart = true
        preStartSuppressedUUIDs.removeAll()
        lastEvaluatedTelemetry = nil
        lastSkippedEvent = nil
        lastSkippedSegmentUUIDs.removeAll()
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        pendingSeekSegmentUUIDs.removeAll()
        activePendingSeekToken = 0

        skippedSegmentUUIDs.formUnion(undoneUUIDs)

        let segmentDuration = max(0, event.endSec - event.startSec)
        let graceDuration = max(manualSeekGraceSec, segmentDuration + 5.0)
        let expiry = now + graceDuration

        for uuid in undoneUUIDs {
            graceLockExpiries[uuid] = max(graceLockExpiries[uuid] ?? 0, expiry)
        }

        for segment in segments where segment.startSec < event.endSec && segment.endSec > event.startSec {
            graceLockExpiries[segment.segmentUUID] = max(graceLockExpiries[segment.segmentUUID] ?? 0, expiry)
        }
        return event.startSec
    }

    // MARK: - Private Helpers

    private mutating func rollbackPendingSeekUUIDsForRetry() {
        for uuid in pendingSeekSegmentUUIDs {
            if (skipAttemptCounts[uuid] ?? 0) < Self.maxSkipAttemptsPerSegment {
                skippedSegmentUUIDs.remove(uuid)
            }
        }
    }

    private struct CoalescedAutoSkip {
        let primary: SponsorSegment
        let mergedEnd: Double
        let subsumedUUIDs: Set<String>
    }

    private func behavior(for category: SponsorCategory) -> SponsorCategoryBehavior {
        settings.sponsorBlockCategoryRules[category] ?? .off
    }

    private func isGraceLocked(_ segmentUUID: String, at now: TimeInterval) -> Bool {
        guard let expiry = graceLockExpiries[segmentUUID] else { return false }
        return now < expiry
    }

    private func isWithinSkipEntryWindow(_ timeSec: Double, segment: SponsorSegment) -> Bool {
        let guardedEnd = segment.endSec - Self.skipTailGuardSec
        guard guardedEnd > segment.startSec else { return false }
        return timeSec >= segment.startSec && timeSec < guardedEnd
    }

    private func matchingAutoSkipSegment(at timeSec: Double, now: TimeInterval) -> SponsorSegment? {
        segments.first { segment in
            segment.actionType == .skip
                && behavior(for: segment.category) == .autoSkip
                && !skippedSegmentUUIDs.contains(segment.segmentUUID)
                && !preStartSuppressedUUIDs.contains(segment.segmentUUID)
                && !isGraceLocked(segment.segmentUUID, at: now)
                && isWithinSkipEntryWindow(timeSec, segment: segment)
        }
    }

    private func matchingCoalescedAutoSkip(at timeSec: Double, now: TimeInterval) -> CoalescedAutoSkip? {
        guard let primary = matchingAutoSkipSegment(at: timeSec, now: now) else {
            return nil
        }

        var mergedEnd = primary.endSec
        var subsumedUUIDs: Set<String> = [primary.segmentUUID]

        var expanded = true
        while expanded {
            expanded = false
            for segment in segments {
                guard !subsumedUUIDs.contains(segment.segmentUUID),
                      segment.actionType == .skip,
                      behavior(for: segment.category) == .autoSkip,
                      !skippedSegmentUUIDs.contains(segment.segmentUUID),
                      !preStartSuppressedUUIDs.contains(segment.segmentUUID),
                      !isGraceLocked(segment.segmentUUID, at: now),
                      segment.endSec > segment.startSec,
                      segment.startSec <= mergedEnd + Self.skipTailGuardSec
                else {
                    continue
                }
                let guardedEnd = segment.endSec - Self.skipTailGuardSec
                guard guardedEnd > segment.startSec, segment.endSec > timeSec else {
                    continue
                }
                guard segment.startSec >= primary.startSec || segment.endSec > timeSec + Self.skipTailGuardSec else {
                    continue
                }
                subsumedUUIDs.insert(segment.segmentUUID)
                if segment.endSec > mergedEnd {
                    mergedEnd = segment.endSec
                    expanded = true
                }
            }
        }

        return CoalescedAutoSkip(primary: primary, mergedEnd: mergedEnd, subsumedUUIDs: subsumedUUIDs)
    }

    private func matchingMuteSegment(at timeSec: Double, now: TimeInterval) -> SponsorSegment? {
        segments.first { segment in
            segment.actionType == .mute
                && behavior(for: segment.category) == .autoSkip
                && !isGraceLocked(segment.segmentUUID, at: now)
                && timeSec >= segment.startSec
                && timeSec < segment.endSec
        }
    }

    private func matchingPromptSegment(at timeSec: Double, now: TimeInterval) -> SponsorSegment? {
        segments.first { segment in
            segment.actionType == .skip
                && behavior(for: segment.category) == .promptToSkip
                && !skippedSegmentUUIDs.contains(segment.segmentUUID)
                && !preStartSuppressedUUIDs.contains(segment.segmentUUID)
                && !isGraceLocked(segment.segmentUUID, at: now)
                && isWithinSkipEntryWindow(timeSec, segment: segment)
        }
    }

    private static func sortedSegments(_ segments: [SponsorSegment]) -> [SponsorSegment] {
        segments.sorted { lhs, rhs in
            if lhs.startSec != rhs.startSec {
                return lhs.startSec < rhs.startSec
            }
            if lhs.endSec != rhs.endSec {
                return lhs.endSec > rhs.endSec
            }
            return lhs.segmentUUID < rhs.segmentUUID
        }
    }
}
