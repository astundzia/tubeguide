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
    /// Upper bound on waiting for an async programmatic skip seek to settle before allowing new skips.
    public static let pendingSeekTimeoutSec: TimeInterval = 2.0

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
    public private(set) var skippedSegmentUUIDs: Set<String> = []
    public private(set) var lastObservedTimeSec: Double?

    private var lastSkippedSegmentUUIDs: Set<String> = []
    private var graceLockExpiries: [String: TimeInterval] = [:]
    private var pendingSeekTarget: Double?
    private var pendingSeekExpiresAt: TimeInterval = 0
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
    public mutating func reset(for videoId: String, segments: [SponsorSegment]) {
        self.videoId = videoId
        self.segments = Self.sortedSegments(segments)
        self.lastSkippedEvent = nil
        self.lastSkippedSegmentUUIDs.removeAll()
        self.activePromptSegment = nil
        self.activeMuteSegment = nil
        self.didInitiateMute = false
        self.skippedSegmentUUIDs.removeAll()
        self.graceLockExpiries.removeAll()
        self.pendingSeekTarget = nil
        self.pendingSeekExpiresAt = 0
        self.unavailableSince = nil
        self.confirmedUnplayableVideoId = nil
        self.lastObservedTimeSec = nil
    }

    /// Replaces the segment list for the current video without clearing playback timers or grace locks.
    public mutating func updateSegments(_ segments: [SponsorSegment]) {
        self.segments = Self.sortedSegments(segments)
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

        // Prune expired manual-scrub / undo grace locks.
        graceLockExpiries = graceLockExpiries.filter { $0.value > now }

        let currentTime = telemetry.currentTimeSec
        lastObservedTimeSec = currentTime

        // Clear any in-flight skip seek ceiling once telemetry reaches the target or expires.
        if let target = pendingSeekTarget,
           currentTime >= target - Self.skipTailGuardSec || now >= pendingSeekExpiresAt
        {
            pendingSeekTarget = nil
            pendingSeekExpiresAt = 0
        }

        // 2. If SponsorBlock is disabled, clear any active mute/prompt and perform no skip/prompt actions.
        guard settings.sponsorBlockEnabled else {
            pendingSeekTarget = nil
            pendingSeekExpiresAt = 0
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
        if let coalesced = matchingCoalescedAutoSkip(at: currentTime, now: now) {
            let primary = coalesced.primary
            let mergedEnd = coalesced.mergedEnd
            let subsumedUUIDs = coalesced.subsumedUUIDs

            if let inFlightTarget = pendingSeekTarget, mergedEnd <= inFlightTarget {
                skippedSegmentUUIDs.formUnion(subsumedUUIDs)
            } else {
                skippedSegmentUUIDs.formUnion(subsumedUUIDs)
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

                if let activePrompt = activePromptSegment,
                   subsumedUUIDs.contains(activePrompt.segmentUUID)
                {
                    activePromptSegment = nil
                    decisions.append(.clearPrompt)
                }
                decisions.append(.seekTo(seconds: mergedEnd, event: event))
            }
        }

        // 4. Mute segment enter / exit evaluation (`actionType == .mute`), preserving user mute state.
        let matchingMute = matchingMuteSegment(at: currentTime, now: now)
        if let muteSegment = matchingMute {
            if activeMuteSegment == nil {
                activeMuteSegment = muteSegment
                if !(telemetry.isMuted || isUserManuallyMuted) {
                    didInitiateMute = true
                    decisions.append(.setMuted(true, segment: muteSegment))
                } else {
                    didInitiateMute = false
                }
            } else if activeMuteSegment?.segmentUUID != muteSegment.segmentUUID {
                activeMuteSegment = muteSegment
                if didInitiateMute {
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
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        let expiry = now + manualSeekGraceSec
        for segment in segments where segment.startSec <= timeSec && timeSec < segment.endSec {
            graceLockExpiries[segment.segmentUUID] = max(graceLockExpiries[segment.segmentUUID] ?? 0, expiry)
        }
    }

    /// Records an explicit user mute/unmute command so exiting a SponsorBlock mute segment
    /// will not overwrite the user's chosen mute state.
    public mutating func recordManualMute(isMuted: Bool) {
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
        let savedSec = max(0, segment.endSec - referenceTime)

        let event = SponsorSkipEvent(
            videoId: effectiveVideoId,
            segmentUUID: segment.segmentUUID,
            category: segment.category,
            startSec: segment.startSec,
            endSec: segment.endSec,
            savedSec: savedSec,
            skippedAt: Int(now)
        )
        lastSkippedEvent = event
        lastSkippedSegmentUUIDs = [segment.segmentUUID]
        pendingSeekTarget = segment.endSec
        pendingSeekExpiresAt = now + Self.pendingSeekTimeoutSec
        return .seekTo(seconds: segment.endSec, event: event)
    }

    /// Undoes the most recent skip, returning its `startSec`, keeping the undone segment locked
    /// for the rest of this playback, and extending the grace lock across its full duration + 5s.
    public mutating func undoLastSkip(now: TimeInterval) -> Double? {
        guard let event = lastSkippedEvent else {
            return nil
        }
        let undoneUUIDs = lastSkippedSegmentUUIDs.union([event.segmentUUID])
        lastSkippedEvent = nil
        lastSkippedSegmentUUIDs.removeAll()
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0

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
                      !isGraceLocked(segment.segmentUUID, at: now),
                      segment.endSec > segment.startSec,
                      segment.startSec <= mergedEnd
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
