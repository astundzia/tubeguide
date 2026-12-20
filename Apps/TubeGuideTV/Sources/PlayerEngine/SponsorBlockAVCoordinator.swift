import AVFoundation
import CoreMedia
import Foundation
import Observation
import os
import TubeGuideDomain

/// Ephemeral 4-second tvOS HUD toast displayed after SponsorBlock auto-skips a segment.
public struct SponsorSkipUndoToast: Sendable, Equatable, Identifiable {
    public static let defaultDurationSec: TimeInterval = 4.0

    public let id: UUID
    public let event: SponsorSkipEvent
    public let message: String
    public let createdAt: TimeInterval
    public let expiresAt: TimeInterval

    public init(
        id: UUID = UUID(),
        event: SponsorSkipEvent,
        message: String? = nil,
        createdAt: TimeInterval,
        durationSec: TimeInterval = SponsorSkipUndoToast.defaultDurationSec
    ) {
        self.id = id
        self.event = event
        self.message = message ?? "Skipped \(event.category.displayName) • Press Back to Undo"
        self.createdAt = createdAt
        self.expiresAt = createdAt + max(0.0, durationSec)
    }

    public func isExpired(at now: TimeInterval) -> Bool { now >= expiresAt }
    public func remainingSeconds(at now: TimeInterval) -> TimeInterval { max(0.0, expiresAt - now) }
}

/// Deterministic decision emitted by `AVSponsorSkipEngine` for native `AVPlayer` playback.
public enum AVSponsorDecision: Sendable, Equatable {
    case seekTo(seconds: Double, event: SponsorSkipEvent)
    case setMuted(Bool, segment: SponsorSegment?)
    case promptSkip(SponsorSegment)
    case clearPrompt
}

/// Pure, deterministically testable SponsorBlock state machine for native `AVPlayer` playback.
public struct AVSponsorSkipEngine: Sendable, Equatable {
    public static let boundaryTimescale: CMTimeScale = 600
    public static let periodicIntervalSec: Double = 0.25
    public static let skipTailGuardSec: Double = 0.25
    public static let pendingSeekTimeoutSec: TimeInterval = 2.0
    public static let maxSkipAttemptsPerSegment: Int = 3
    public static let undoToastDurationSec: TimeInterval = SponsorSkipUndoToast.defaultDurationSec

    public private(set) var videoId: String
    public private(set) var segments: [SponsorSegment]
    public var settings: CurationSettings
    public let manualSeekGraceSec: TimeInterval

    public private(set) var lastSkippedEvent: SponsorSkipEvent?
    public private(set) var activePromptSegment: SponsorSegment?
    public private(set) var activeMuteSegment: SponsorSegment?
    /// True only when TubeGuide muted the player (false when the viewer had already muted).
    public private(set) var didInitiateMute: Bool = false
    private var isUserManuallyMuted: Bool = false
    public private(set) var skippedSegmentUUIDs: Set<String> = []
    public private(set) var lastObservedTimeSec: Double?
    public private(set) var expectedStartSeconds: Double = 0
    public private(set) var durationSec: Double = 0

    private var hasSettledInitialStart: Bool = true
    private var initialStartSettleDeadline: TimeInterval = 0
    private var preStartSuppressedUUIDs: Set<String> = []
    private var lastSkippedSegmentUUIDs: Set<String> = []
    private var graceLockExpiries: [String: TimeInterval] = [:]
    private var pendingSeekTarget: Double?
    private var pendingSeekExpiresAt: TimeInterval = 0
    private var pendingSeekSegmentUUIDs: Set<String> = []
    private var nextSeekToken: UInt64 = 0
    public private(set) var activePendingSeekToken: UInt64 = 0
    private var skipAttemptCounts: [String: Int] = [:]
    private var hasUserScrubbedSinceReset: Bool = false

    public init(
        videoId: String = "",
        segments: [SponsorSegment] = [],
        settings: CurationSettings = CurationSettings(),
        manualSeekGraceSec: TimeInterval = Double(ConfigConstants.sponsorBlockManualSeekGraceSec)
    ) {
        self.videoId = videoId
        self.segments = Self.sortedSegments(segments)
        self.settings = settings
        self.manualSeekGraceSec = manualSeekGraceSec
    }

    /// Computes sorted, deduplicated timescale-600 `CMTime` boundary values (`[NSValue]`)
    /// for all active auto-skip and mute segment start boundaries.
    public static func boundaryTimes(
        for segments: [SponsorSegment],
        settings: CurationSettings
    ) -> [NSValue] {
        guard settings.sponsorBlockEnabled, !segments.isEmpty else { return [] }

        var seenTicks = Set<CMTimeValue>()
        var times: [CMTime] = []

        for segment in segments {
            guard segment.startSec.isFinite, segment.endSec.isFinite,
                  segment.startSec >= 0.0, segment.endSec > segment.startSec
            else { continue }

            guard (settings.sponsorBlockCategoryRules[segment.category] ?? .off) == .autoSkip else { continue }
            switch segment.actionType {
            case .skip:
                guard (segment.endSec - Self.skipTailGuardSec) > segment.startSec else { continue }
            case .mute:
                break
            case .full, .poi:
                continue
            }

            // Round up to the next timescale-600 tick so CMTimeGetSeconds(cmTime) >= segment.startSec
            // and the boundary callback never fires slightly before `isWithinSkipEntryWindow`.
            let scaledTicks = ceil(segment.startSec * Double(Self.boundaryTimescale))
            guard scaledTicks.isFinite, scaledTicks >= 0, scaledTicks < Double(CMTimeValue.max) else { continue }
            let cmTime = CMTime(value: CMTimeValue(scaledTicks), timescale: Self.boundaryTimescale)
            if cmTime.isValid, cmTime.isNumeric, seenTicks.insert(cmTime.value).inserted {
                times.append(cmTime)
            }
        }

        times.sort { $0.value < $1.value }
        return times.map { NSValue(time: $0) }
    }

    public func boundaryTimes() -> [NSValue] {
        Self.boundaryTimes(for: segments, settings: settings)
    }

    public mutating func reset(
        for videoId: String,
        segments: [SponsorSegment],
        expectedStartSeconds: Double = 0,
        durationSec: Double = 0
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
        self.lastObservedTimeSec = nil
        self.expectedStartSeconds = safeStart
        self.durationSec = (durationSec.isFinite && durationSec > 0) ? durationSec : 0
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

    public mutating func updateDuration(_ durationSec: Double) {
        guard durationSec.isFinite, durationSec > 0 else { return }
        self.durationSec = durationSec
    }

    /// Rolls back the active pending seek ONLY when `token` matches `activePendingSeekToken`,
    /// eliminating self-cancelling retry storms when an older AVPlayer.seek completion fires late.
    public mutating func handlePendingSeekFailed(token: UInt64) {
        guard token != 0, activePendingSeekToken == token, pendingSeekTarget != nil else { return }
        rollbackPendingSeekUUIDsForRetry()
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        pendingSeekSegmentUUIDs.removeAll()
        activePendingSeekToken = 0
    }

    public mutating func handlePendingSeekFailed(targetSeconds: Double) {
        guard let target = pendingSeekTarget, abs(target - targetSeconds) <= 0.5 else { return }
        handlePendingSeekFailed(token: activePendingSeekToken)
    }

    /// Evaluates current playback position at `now` and returns all resulting native player decisions.
    public mutating func evaluate(
        currentTimeSec: Double,
        videoId: String,
        isMuted: Bool = false,
        now: TimeInterval
    ) -> [AVSponsorDecision] {
        guard currentTimeSec.isFinite, currentTimeSec >= 0.0 else { return [] }
        if self.videoId.isEmpty && !videoId.isEmpty { self.videoId = videoId }
        if !self.videoId.isEmpty && !videoId.isEmpty && videoId != self.videoId { return [] }
        let effectiveVideoId = videoId.isEmpty ? self.videoId : videoId

        if !graceLockExpiries.isEmpty {
            graceLockExpiries = graceLockExpiries.filter { $0.value > now }
        }

        // Wait for initial resume/live-clock seek to settle so early t=0 ticks never yank playback
        // back to the end of a 0:00 intro/sponsor segment.
        if !hasSettledInitialStart && expectedStartSeconds > 1.0 {
            if initialStartSettleDeadline == 0 {
                initialStartSettleDeadline = now + 6.0
            }
            if currentTimeSec >= expectedStartSeconds - 5.0 || now >= initialStartSettleDeadline {
                hasSettledInitialStart = true
            } else {
                return []
            }
        }

        lastObservedTimeSec = currentTimeSec

        if let target = pendingSeekTarget {
            if currentTimeSec >= (target - Self.skipTailGuardSec) {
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

        var decisions: [AVSponsorDecision] = []
        guard settings.sponsorBlockEnabled else {
            clearDisabledState(into: &decisions)
            return decisions
        }

        let didEmitAutoSkip = evaluateAutoSkip(
            at: currentTimeSec,
            videoId: effectiveVideoId,
            now: now,
            decisions: &decisions
        )
        guard !didEmitAutoSkip && pendingSeekTarget == nil else {
            return decisions
        }
        evaluateMute(at: currentTimeSec, isMuted: isMuted, now: now, decisions: &decisions)
        evaluatePrompt(at: currentTimeSec, now: now, decisions: &decisions)
        return decisions
    }

    /// Enforces the 10-second manual-scrub grace lock for every segment covering `timeSec`.
    public mutating func recordManualScrub(to timeSec: Double, now: TimeInterval) {
        guard timeSec.isFinite, timeSec >= 0.0 else { return }
        hasUserScrubbedSinceReset = true
        hasSettledInitialStart = true
        preStartSuppressedUUIDs.removeAll()
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        pendingSeekSegmentUUIDs.removeAll()
        activePendingSeekToken = 0
        let expiry = now + manualSeekGraceSec
        for segment in segments where segment.startSec <= timeSec && timeSec < segment.endSec {
            graceLockExpiries[segment.segmentUUID] = max(graceLockExpiries[segment.segmentUUID] ?? 0.0, expiry)
        }
    }

    /// Records explicit viewer mute/unmute so mute-segment exit will not override user choice.
    public mutating func recordManualMute(isMuted: Bool) {
        isUserManuallyMuted = isMuted
        didInitiateMute = false
    }

    /// Confirms the currently active `.promptSkip` segment and returns the `.seekTo` decision.
    public mutating func confirmPromptedSkip(now: TimeInterval) -> AVSponsorDecision? {
        guard let segment = activePromptSegment else { return nil }
        activePromptSegment = nil
        skippedSegmentUUIDs.insert(segment.segmentUUID)
        skipAttemptCounts[segment.segmentUUID, default: 0] += 1

        let effectiveVideoId = videoId.isEmpty ? segment.videoId : videoId
        let referenceTime = max(lastObservedTimeSec ?? segment.startSec, segment.startSec)
        let effectiveEnd = (durationSec > 0.0 && segment.endSec > durationSec)
            ? durationSec
            : segment.endSec
        let event = SponsorSkipEvent(
            videoId: effectiveVideoId,
            segmentUUID: segment.segmentUUID,
            category: segment.category,
            startSec: segment.startSec,
            endSec: effectiveEnd,
            savedSec: max(0.0, effectiveEnd - referenceTime),
            skippedAt: Int(now)
        )
        lastSkippedEvent = event
        lastSkippedSegmentUUIDs = [segment.segmentUUID]
        pendingSeekTarget = effectiveEnd
        pendingSeekExpiresAt = now + Self.pendingSeekTimeoutSec
        pendingSeekSegmentUUIDs = [segment.segmentUUID]
        nextSeekToken &+= 1
        activePendingSeekToken = nextSeekToken
        return .seekTo(seconds: effectiveEnd, event: event)
    }

    /// Undoes the most recent skip, returning `startSec` and locking the segment
    /// (plus overlapping segments) for `max(10.0, segmentDuration + 5.0)` seconds.
    public mutating func undoLastSkip(now: TimeInterval) -> Double? {
        guard let event = lastSkippedEvent else { return nil }

        let undoneUUIDs = lastSkippedSegmentUUIDs.union([event.segmentUUID])
        hasUserScrubbedSinceReset = true
        hasSettledInitialStart = true
        preStartSuppressedUUIDs.removeAll()
        lastSkippedEvent = nil
        lastSkippedSegmentUUIDs.removeAll()
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        pendingSeekSegmentUUIDs.removeAll()
        activePendingSeekToken = 0
        skippedSegmentUUIDs.formUnion(undoneUUIDs)

        let segmentDuration = max(0.0, event.endSec - event.startSec)
        let expiry = now + max(manualSeekGraceSec, segmentDuration + 5.0)
        for uuid in undoneUUIDs {
            graceLockExpiries[uuid] = max(graceLockExpiries[uuid] ?? 0.0, expiry)
        }
        for segment in segments where segment.startSec < event.endSec && segment.endSec > event.startSec {
            graceLockExpiries[segment.segmentUUID] = max(graceLockExpiries[segment.segmentUUID] ?? 0.0, expiry)
        }
        return event.startSec
    }
}

private extension AVSponsorSkipEngine {
    struct CoalescedAutoSkip {
        let primary: SponsorSegment
        let mergedEnd: Double
        let subsumedUUIDs: Set<String>
    }

    mutating func rollbackPendingSeekUUIDsForRetry() {
        for uuid in pendingSeekSegmentUUIDs {
            if (skipAttemptCounts[uuid] ?? 0) < Self.maxSkipAttemptsPerSegment {
                skippedSegmentUUIDs.remove(uuid)
            }
        }
    }

    mutating func clearDisabledState(into decisions: inout [AVSponsorDecision]) {
        pendingSeekTarget = nil
        pendingSeekExpiresAt = 0
        pendingSeekSegmentUUIDs.removeAll()
        activePendingSeekToken = 0
        if activeMuteSegment != nil {
            let shouldUnmute = didInitiateMute && !isUserManuallyMuted
            activeMuteSegment = nil
            didInitiateMute = false
            if shouldUnmute { decisions.append(.setMuted(false, segment: nil)) }
        }
        if activePromptSegment != nil {
            activePromptSegment = nil
            decisions.append(.clearPrompt)
        }
    }

    @discardableResult
    mutating func evaluateAutoSkip(
        at currentTimeSec: Double,
        videoId: String,
        now: TimeInterval,
        decisions: inout [AVSponsorDecision]
    ) -> Bool {
        guard let coalesced = matchingCoalescedAutoSkip(at: currentTimeSec, now: now) else { return false }
        let primary = coalesced.primary
        let clampedMergedEnd = (durationSec > 0.0 && coalesced.mergedEnd > durationSec)
            ? durationSec
            : coalesced.mergedEnd
        let mergedEnd = clampedMergedEnd
        let subsumedUUIDs = coalesced.subsumedUUIDs

        if let inFlightTarget = pendingSeekTarget, mergedEnd <= inFlightTarget {
            skippedSegmentUUIDs.formUnion(subsumedUUIDs)
            pendingSeekSegmentUUIDs.formUnion(subsumedUUIDs)
            return false
        }
        guard mergedEnd > currentTimeSec else { return false }

        skippedSegmentUUIDs.formUnion(subsumedUUIDs)
        for uuid in subsumedUUIDs {
            skipAttemptCounts[uuid, default: 0] += 1
        }
        let savedSec = max(0.0, mergedEnd - max(currentTimeSec, primary.startSec))
        let event = SponsorSkipEvent(
            videoId: videoId.isEmpty ? primary.videoId : videoId,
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

        if let activePrompt = activePromptSegment,
           subsumedUUIDs.contains(activePrompt.segmentUUID) || activePrompt.endSec <= mergedEnd
        {
            activePromptSegment = nil
            decisions.append(.clearPrompt)
        }
        if activeMuteSegment != nil {
            let shouldUnmute = didInitiateMute && !isUserManuallyMuted
            activeMuteSegment = nil
            didInitiateMute = false
            if shouldUnmute { decisions.append(.setMuted(false, segment: nil)) }
        }
        decisions.append(.seekTo(seconds: mergedEnd, event: event))
        return true
    }

    mutating func evaluateMute(
        at currentTimeSec: Double,
        isMuted: Bool,
        now: TimeInterval,
        decisions: inout [AVSponsorDecision]
    ) {
        if let muteSegment = matchingMuteSegment(at: currentTimeSec, now: now) {
            if activeMuteSegment == nil {
                activeMuteSegment = muteSegment
                if !(isMuted || isUserManuallyMuted) {
                    didInitiateMute = true
                    decisions.append(.setMuted(true, segment: muteSegment))
                } else {
                    didInitiateMute = false
                }
            } else if activeMuteSegment?.segmentUUID != muteSegment.segmentUUID {
                activeMuteSegment = muteSegment
                if didInitiateMute || !(isMuted || isUserManuallyMuted) {
                    didInitiateMute = true
                    decisions.append(.setMuted(true, segment: muteSegment))
                }
            }
        } else if activeMuteSegment != nil {
            let shouldUnmute = didInitiateMute && !isUserManuallyMuted
            activeMuteSegment = nil
            didInitiateMute = false
            if shouldUnmute { decisions.append(.setMuted(false, segment: nil)) }
        }
    }

    mutating func evaluatePrompt(
        at currentTimeSec: Double,
        now: TimeInterval,
        decisions: inout [AVSponsorDecision]
    ) {
        if let promptSegment = matchingPromptSegment(at: currentTimeSec, now: now) {
            if activePromptSegment?.segmentUUID != promptSegment.segmentUUID {
                activePromptSegment = promptSegment
                decisions.append(.promptSkip(promptSegment))
            }
        } else if activePromptSegment != nil {
            activePromptSegment = nil
            decisions.append(.clearPrompt)
        }
    }

    func behavior(for category: SponsorCategory) -> SponsorCategoryBehavior {
        settings.sponsorBlockCategoryRules[category] ?? .off
    }

    func isGraceLocked(_ segmentUUID: String, at now: TimeInterval) -> Bool {
        guard let expiry = graceLockExpiries[segmentUUID] else { return false }
        return now < expiry
    }

    func isWithinSkipEntryWindow(_ timeSec: Double, segment: SponsorSegment) -> Bool {
        let guardedEnd = segment.endSec - Self.skipTailGuardSec
        return guardedEnd > segment.startSec && timeSec >= segment.startSec && timeSec < guardedEnd
    }

    func matchingCoalescedAutoSkip(at timeSec: Double, now: TimeInterval) -> CoalescedAutoSkip? {
        guard let primary = segments.first(where: { seg in
            seg.actionType == .skip && behavior(for: seg.category) == .autoSkip
                && !skippedSegmentUUIDs.contains(seg.segmentUUID)
                && !preStartSuppressedUUIDs.contains(seg.segmentUUID)
                && !isGraceLocked(seg.segmentUUID, at: now)
                && isWithinSkipEntryWindow(timeSec, segment: seg)
        }) else {
            return nil
        }

        var mergedEnd = primary.endSec
        var subsumed: Set<String> = [primary.segmentUUID]
        var expanded = true

        while expanded {
            expanded = false
            for seg in segments {
                guard !subsumed.contains(seg.segmentUUID),
                      seg.actionType == .skip,
                      behavior(for: seg.category) == .autoSkip,
                      !skippedSegmentUUIDs.contains(seg.segmentUUID),
                      !preStartSuppressedUUIDs.contains(seg.segmentUUID),
                      !isGraceLocked(seg.segmentUUID, at: now),
                      seg.endSec > seg.startSec,
                      seg.startSec <= mergedEnd + Self.skipTailGuardSec,
                      (seg.endSec - Self.skipTailGuardSec) > seg.startSec,
                      seg.endSec > timeSec,
                      seg.startSec >= primary.startSec || seg.endSec > (timeSec + Self.skipTailGuardSec)
                else { continue }

                subsumed.insert(seg.segmentUUID)
                if seg.endSec > mergedEnd {
                    mergedEnd = seg.endSec
                    expanded = true
                }
            }
        }
        return CoalescedAutoSkip(primary: primary, mergedEnd: mergedEnd, subsumedUUIDs: subsumed)
    }

    func matchingMuteSegment(at timeSec: Double, now: TimeInterval) -> SponsorSegment? {
        segments.first { seg in
            seg.actionType == .mute && behavior(for: seg.category) == .autoSkip
                && !isGraceLocked(seg.segmentUUID, at: now)
                && timeSec >= seg.startSec && timeSec < seg.endSec
        }
    }

    func matchingPromptSegment(at timeSec: Double, now: TimeInterval) -> SponsorSegment? {
        segments.first { seg in
            seg.actionType == .skip && behavior(for: seg.category) == .promptToSkip
                && !skippedSegmentUUIDs.contains(seg.segmentUUID)
                && !preStartSuppressedUUIDs.contains(seg.segmentUUID)
                && !isGraceLocked(seg.segmentUUID, at: now)
                && isWithinSkipEntryWindow(timeSec, segment: seg)
        }
    }

    static func sortedSegments(_ segments: [SponsorSegment]) -> [SponsorSegment] {
        segments.sorted { lhs, rhs in
            if lhs.startSec != rhs.startSec { return lhs.startSec < rhs.startSec }
            if lhs.endSec != rhs.endSec { return lhs.endSec > rhs.endSec }
            return lhs.segmentUUID < rhs.segmentUUID
        }
    }
}

/// Thread-safe observer/task holder enabling leak-free synchronous cleanup in `nonisolated deinit`.
private final class SponsorObserverCleanupBox: @unchecked Sendable {
    private struct State {
        var player: AVPlayer?
        var boundaryObserver: Any?
        var periodicObserver: Any?
        var toastExpiryTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    func setObservers(player: AVPlayer, boundary: Any?, periodic: Any?) {
        let old = lock.withLockUnchecked { state -> (AVPlayer?, Any?, Any?) in
            let prev = (state.player, state.boundaryObserver, state.periodicObserver)
            state.player = player
            state.boundaryObserver = boundary
            state.periodicObserver = periodic
            return prev
        }
        Self.remove(player: old.0, boundary: old.1, periodic: old.2)
    }

    func replaceBoundaryObserver(_ boundary: Any?, for player: AVPlayer) {
        let old = lock.withLockUnchecked { state -> (AVPlayer?, Any?) in
            let prev = (state.player, state.boundaryObserver)
            state.player = player
            state.boundaryObserver = boundary
            return prev
        }
        if let prevPlayer = old.0, let prevBoundary = old.1 {
            prevPlayer.removeTimeObserver(prevBoundary)
        }
    }

    func setToastExpiryTask(_ task: Task<Void, Never>?) {
        let oldTask = lock.withLockUnchecked { state -> Task<Void, Never>? in
            let prev = state.toastExpiryTask
            state.toastExpiryTask = task
            return prev
        }
        oldTask?.cancel()
    }

    func cleanupAll() {
        let old = lock.withLockUnchecked { state -> (AVPlayer?, Any?, Any?, Task<Void, Never>?) in
            let prev = (state.player, state.boundaryObserver, state.periodicObserver, state.toastExpiryTask)
            state.player = nil
            state.boundaryObserver = nil
            state.periodicObserver = nil
            state.toastExpiryTask = nil
            return prev
        }
        old.3?.cancel()
        Self.remove(player: old.0, boundary: old.1, periodic: old.2)
    }

    private static func remove(player: AVPlayer?, boundary: Any?, periodic: Any?) {
        guard let player else { return }
        if let boundary { player.removeTimeObserver(boundary) }
        if let periodic { player.removeTimeObserver(periodic) }
    }
}

/// Dual-observer native `AVPlayer` SponsorBlock coordinator combining timescale-600
/// boundary observers with a `0.25s` periodic observer, zero-tolerance frame-accurate seeks,
/// mute-segment restoration, and an auto-expiring 4-second Undo toast.
@MainActor
@Observable
public final class SponsorBlockAVCoordinator {
    public private(set) var activeUndoToast: SponsorSkipUndoToast?
    public private(set) var activePromptSegment: SponsorSegment?
    public private(set) var activeMuteSegment: SponsorSegment?
    public private(set) var lastSkipEvent: SponsorSkipEvent?

    public var currentSegments: [SponsorSegment] {
        engine.segments
    }

    @ObservationIgnored public var onSkipEvent: (@MainActor (SponsorSkipEvent) -> Void)?
    @ObservationIgnored public var onPeriodicTimeUpdate: (@MainActor (Double) -> Void)?
    @ObservationIgnored public var onPromptChanged: (@MainActor (SponsorSegment?) -> Void)?
    @ObservationIgnored public var onUndoToastChanged: (@MainActor (SponsorSkipUndoToast?) -> Void)?

    @ObservationIgnored private var engine: AVSponsorSkipEngine
    @ObservationIgnored private let clock: @Sendable () -> TimeInterval
    @ObservationIgnored private let undoToastDurationSec: TimeInterval
    @ObservationIgnored private weak var attachedPlayer: AVPlayer?
    @ObservationIgnored private let cleanupBox = SponsorObserverCleanupBox()

    public init(
        settings: CurationSettings = CurationSettings(),
        undoToastDurationSec: TimeInterval = AVSponsorSkipEngine.undoToastDurationSec,
        nowProvider: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.engine = AVSponsorSkipEngine(settings: settings)
        self.undoToastDurationSec = undoToastDurationSec
        self.clock = nowProvider
    }

    deinit {
        cleanupBox.cleanupAll()
    }

    /// Attaches both boundary (timescale 600) and periodic (`0.25s` @ timescale 600) observers to `player`.
    public func attach(
        to player: AVPlayer,
        videoId: String,
        segments: [SponsorSegment],
        settings: CurationSettings,
        expectedStartSeconds: Double = 0,
        durationSec: Double = 0
    ) {
        detach()
        engine.settings = settings
        engine.reset(
            for: videoId,
            segments: segments,
            expectedStartSeconds: expectedStartSeconds,
            durationSec: durationSec
        )
        attachedPlayer = player

        let boundaryTimes = engine.boundaryTimes()
        let boundaryObserver: Any? = boundaryTimes.isEmpty ? nil : player.addBoundaryTimeObserver(
            forTimes: boundaryTimes,
            queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated { self?.handleBoundaryTick() }
        }

        let periodicInterval = CMTime(
            seconds: AVSponsorSkipEngine.periodicIntervalSec,
            preferredTimescale: AVSponsorSkipEngine.boundaryTimescale
        )
        let periodicObserver = player.addPeriodicTimeObserver(
            forInterval: periodicInterval,
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.handlePeriodicTick(time: time) }
        }

        cleanupBox.setObservers(player: player, boundary: boundaryObserver, periodic: periodicObserver)
    }

    public func updateSegments(_ segments: [SponsorSegment]) {
        engine.updateSegments(segments)
        refreshBoundaryObserver()
        evaluateCurrentPositionIfReady()
    }

    public func updateDuration(_ durationSec: Double) {
        engine.updateDuration(durationSec)
    }

    public func updateSettings(_ settings: CurationSettings) {
        engine.settings = settings
        refreshBoundaryObserver()
        evaluateCurrentPositionIfReady()
    }

    /// Evaluates the player's current playhead immediately if ready (used when segments arrive mid-playback,
    /// settings change, or `AVPlayerItem` transitions to `.readyToPlay`).
    public func evaluateCurrentPositionIfReady() {
        guard let player = attachedPlayer else { return }
        if let item = player.currentItem, item.status != .readyToPlay {
            return
        }
        let time = player.currentTime()
        let resolvedSec: Double?
        if time.isValid, time.isNumeric {
            let sec = CMTimeGetSeconds(time)
            resolvedSec = (sec.isFinite && sec >= 0.0) ? sec : engine.lastObservedTimeSec
        } else {
            resolvedSec = engine.lastObservedTimeSec
        }
        guard let resolvedSec else { return }
        evaluatePosition(seconds: resolvedSec)
    }

    /// Cleanly removes both boundary and periodic `AVPlayer` observers and restores SponsorBlock-initiated mute.
    public func detach() {
        if engine.didInitiateMute, let player = attachedPlayer {
            player.isMuted = false
        }
        cleanupBox.cleanupAll()
        attachedPlayer = nil

        if activeUndoToast != nil {
            activeUndoToast = nil
            onUndoToastChanged?(nil)
        }
        if activePromptSegment != nil {
            activePromptSegment = nil
            onPromptChanged?(nil)
        }
        activeMuteSegment = nil
        lastSkipEvent = nil
    }

    @discardableResult
    public func confirmPromptedSkip() -> SponsorSkipEvent? {
        let now = clock()
        guard let decision = engine.confirmPromptedSkip(now: now) else { return nil }
        activePromptSegment = nil
        onPromptChanged?(nil)
        apply(decisions: [decision], now: now)
        if case .seekTo(_, let event) = decision { return event }
        return nil
    }

    @discardableResult
    public func undoLastSkip() -> Double? {
        let now = clock()
        guard let startSec = engine.undoLastSkip(now: now) else { return nil }
        dismissUndoToast()
        if let player = attachedPlayer {
            let target = CMTime(seconds: startSec, preferredTimescale: AVSponsorSkipEngine.boundaryTimescale)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        return startSec
    }

    public func recordManualScrub(to seconds: Double) {
        engine.recordManualScrub(to: seconds, now: clock())
    }

    public func recordManualMute(isMuted: Bool) {
        engine.recordManualMute(isMuted: isMuted)
    }

    public func dismissUndoToast() {
        cleanupBox.setToastExpiryTask(nil)
        if activeUndoToast != nil {
            activeUndoToast = nil
            onUndoToastChanged?(nil)
        }
    }

    public func expireUndoToastIfNeeded(now: TimeInterval? = nil) {
        if let toast = activeUndoToast, toast.isExpired(at: now ?? clock()) {
            dismissUndoToast()
        }
    }

    public func evaluatePosition(seconds: Double) {
        guard let player = attachedPlayer, seconds.isFinite, seconds >= 0.0 else { return }
        if let item = player.currentItem, item.status != .readyToPlay {
            return
        }
        let now = clock()
        expireUndoToastIfNeeded(now: now)
        let decisions = engine.evaluate(
            currentTimeSec: seconds,
            videoId: engine.videoId,
            isMuted: player.isMuted,
            now: now
        )
        apply(decisions: decisions, now: now)
    }

    private func handleBoundaryTick() {
        guard let player = attachedPlayer else { return }
        let time = player.currentTime()
        guard time.isValid, time.isNumeric else { return }
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite, seconds >= 0.0 else { return }
        evaluatePosition(seconds: seconds)
    }

    private func handlePeriodicTick(time: CMTime) {
        guard time.isValid, time.isNumeric else { return }
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite, seconds >= 0.0 else { return }
        onPeriodicTimeUpdate?(seconds)
        evaluatePosition(seconds: seconds)
    }

    private func apply(decisions: [AVSponsorDecision], now: TimeInterval) {
        guard let player = attachedPlayer else { return }
        for decision in decisions {
            switch decision {
            case .seekTo(let targetSec, let event):
                let target = CMTime(seconds: targetSec, preferredTimescale: AVSponsorSkipEngine.boundaryTimescale)
                let hadItem = (player.currentItem != nil)
                let expectedVideoId = engine.videoId
                let seekToken = engine.activePendingSeekToken
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                    guard !finished, hadItem else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.engine.videoId == expectedVideoId else { return }
                        self.engine.handlePendingSeekFailed(token: seekToken)
                    }
                }
                lastSkipEvent = event
                showUndoToast(for: event, now: now)
                onSkipEvent?(event)
            case .setMuted(let muted, let segment):
                player.isMuted = muted
                activeMuteSegment = segment
            case .promptSkip(let segment):
                activePromptSegment = segment
                onPromptChanged?(segment)
            case .clearPrompt:
                activePromptSegment = nil
                onPromptChanged?(nil)
            }
        }
    }

    private func showUndoToast(for event: SponsorSkipEvent, now: TimeInterval) {
        let toast = SponsorSkipUndoToast(event: event, createdAt: now, durationSec: undoToastDurationSec)
        activeUndoToast = toast
        onUndoToastChanged?(toast)

        let duration = undoToastDurationSec
        let toastId = toast.id
        let expiryTask = Task { @MainActor [weak self] in
            if duration > 0.0 {
                try? await Task.sleep(nanoseconds: UInt64((duration * 1_000_000_000.0).rounded()))
            }
            guard !Task.isCancelled, self?.activeUndoToast?.id == toastId else { return }
            self?.dismissUndoToast()
        }
        cleanupBox.setToastExpiryTask(expiryTask)
    }

    private func refreshBoundaryObserver() {
        guard let player = attachedPlayer else { return }
        let boundaryTimes = engine.boundaryTimes()
        let observer: Any? = boundaryTimes.isEmpty ? nil : player.addBoundaryTimeObserver(
            forTimes: boundaryTimes,
            queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated { self?.handleBoundaryTick() }
        }
        cleanupBox.replaceBoundaryObserver(observer, for: player)
    }
}
