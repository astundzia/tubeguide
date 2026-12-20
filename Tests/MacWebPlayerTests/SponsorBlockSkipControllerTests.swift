import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacWebPlayer

@Suite("SponsorBlockSkipController Engine")
struct SponsorBlockSkipControllerTests {
    private func makeTelemetry(
        videoId: String = "vid_sb_01",
        time: Double,
        duration: Double = 600,
        isMuted: Bool = false,
        isUnavailable: Bool = false
    ) -> PlayerTelemetry {
        PlayerTelemetry(
            videoId: videoId,
            currentTimeSec: time,
            durationSec: duration,
            isPlaying: !isUnavailable,
            isMuted: isMuted,
            qualityLabel: "1080p",
            loudnessGainDb: 0,
            estimatedLUFS: -16.0,
            isUnavailable: isUnavailable
        )
    }

    // MARK: - Auto-Skip & 0.25s Tail Guard

    @Test("Auto-skip triggers inside [startSec, endSec - 0.25), respects 0.25s tail guard, and never double-skips")
    func autoSkipEntryTailGuardAndNoDoubleSkip() throws {
        let sponsor = SponsorSegment(
            segmentUUID: "seg-sponsor-1",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 30.0,
            endSec: 60.0
        )
        var controller = SponsorBlockSkipController(
            videoId: "vid_sb_01",
            segments: [sponsor],
            settings: CurationSettings()
        )

        // Before segment start -> no decision
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 29.75), now: 1000).isEmpty)

        // At exact tail guard boundary (60.0 - 0.25 = 59.75) -> must NOT skip
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 59.75), now: 1001).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 59.90), now: 1002).isEmpty)

        // Inside [30.0, 59.75) -> triggers auto-skip
        let decisions = controller.evaluate(telemetry: makeTelemetry(time: 30.5), now: 1003)
        #expect(decisions.count == 1)
        guard case .seekTo(let targetSec, let event) = try #require(decisions.first) else {
            Issue.record("Expected .seekTo decision")
            return
        }
        #expect(targetSec == 60.0)
        #expect(event.videoId == "vid_sb_01")
        #expect(event.segmentUUID == "seg-sponsor-1")
        #expect(event.category == .sponsor)
        #expect(event.startSec == 30.0)
        #expect(event.endSec == 60.0)
        #expect(abs(event.savedSec - 29.5) < 0.001)
        #expect(event.skippedAt == 1003)

        // Subsequent ticks still inside segment (before player finishes seek) must NOT double-skip
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 30.75), now: 1003.25).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 35.0), now: 1004.0).isEmpty)
    }

    @Test("Segment shorter than or equal to 0.25s tail guard never triggers skip loop")
    func subTailGuardSegmentIgnored() {
        let tinySegment = SponsorSegment(
            segmentUUID: "seg-tiny",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 10.0,
            endSec: 10.25
        )
        var controller = SponsorBlockSkipController(videoId: "vid_sb_01", segments: [tinySegment])
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 10.0), now: 100).isEmpty)
    }

    // MARK: - Mute Segments

    @Test("Mute action segment emits setMuted(true, segment) on enter and setMuted(false, nil) on exit")
    func muteSegmentEnterAndExit() {
        let muteSeg = SponsorSegment(
            segmentUUID: "seg-mute-1",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .mute,
            startSec: 100.0,
            endSec: 115.0
        )
        var controller = SponsorBlockSkipController(videoId: "vid_sb_01", segments: [muteSeg])

        #expect(controller.evaluate(telemetry: makeTelemetry(time: 99.5), now: 1000).isEmpty)

        let enterDecisions = controller.evaluate(telemetry: makeTelemetry(time: 100.0), now: 1001)
        #expect(enterDecisions == [.setMuted(true, segment: muteSeg)])

        // Staying inside mute segment does not emit redundant mute decisions
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 108.0), now: 1009).isEmpty)

        // Exiting mute segment unmutes with nil segment
        let exitDecisions = controller.evaluate(telemetry: makeTelemetry(time: 115.0), now: 1016)
        #expect(exitDecisions == [.setMuted(false, segment: nil)])

        // Staying outside does not emit redundant unmute decisions
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 116.0), now: 1017).isEmpty)
    }

    // MARK: - Prompt-to-Skip & Confirmation

    @Test("Prompt-to-skip emits promptSkip once per entry, clears on exit, and confirmPromptedSkip returns seekTo")
    func promptToSkipAndConfirm() throws {
        let musicSegment = SponsorSegment(
            segmentUUID: "seg-music-1",
            videoId: "vid_sb_01",
            category: .musicOfftopic,
            actionType: .skip,
            startSec: 50.0,
            endSec: 90.0
        )
        // Default settings map .musicOfftopic -> .promptToSkip
        var controller = SponsorBlockSkipController(
            videoId: "vid_sb_01",
            segments: [musicSegment],
            settings: CurationSettings()
        )

        #expect(controller.confirmPromptedSkip(now: 1000) == nil)

        // Enter prompted segment -> emits .promptSkip once
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 50.2), now: 1001) == [.promptSkip(musicSegment)])
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 52.0), now: 1003).isEmpty)

        // Leave without confirming -> emits .clearPrompt
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 90.5), now: 1041) == [.clearPrompt])
        #expect(controller.activePromptSegment == nil)

        // Re-enter and confirm skip -> emits .promptSkip, then confirmPromptedSkip returns .seekTo
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 55.0), now: 1050) == [.promptSkip(musicSegment)])
        let rawConfirm = controller.confirmPromptedSkip(now: 1051)
        let confirmDecision = try #require(rawConfirm)
        guard case .seekTo(let target, let event) = confirmDecision else {
            Issue.record("Expected .seekTo from confirmPromptedSkip")
            return
        }
        #expect(target == 90.0)
        #expect(event.segmentUUID == "seg-music-1")
        #expect(abs(event.savedSec - 35.0) < 0.001)

        // Already skipped -> does not prompt again even if tick arrives before seek finishes
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 56.0), now: 1052).isEmpty)
        #expect(controller.confirmPromptedSkip(now: 1053) == nil)
    }

    // MARK: - 10s Manual Scrub Grace Lock & Expiry

    @Test("Manual scrub activates 10s grace lock suppressing auto-skip for covered segment until expiry")
    func manualScrubGraceLockAndExpiry() throws {
        let seg1 = SponsorSegment(
            segmentUUID: "seg-1",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 40.0,
            endSec: 80.0
        )
        let seg2 = SponsorSegment(
            segmentUUID: "seg-2",
            videoId: "vid_sb_01",
            category: .selfpromo,
            actionType: .skip,
            startSec: 120.0,
            endSec: 140.0
        )
        var controller = SponsorBlockSkipController(videoId: "vid_sb_01", segments: [seg1, seg2])

        // User manually scrubs into seg1 at now = 1000.0 -> 10s grace lock until 1010.0
        controller.recordManualScrub(to: 45.0, now: 1000.0)

        // During grace lock [1000, 1010), seg1 must NOT auto-skip
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 46.0), now: 1001.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 54.0), now: 1009.9).isEmpty)

        // Unrelated seg2 is NOT locked by scrubbing into seg1
        let seg2Decision = controller.evaluate(telemetry: makeTelemetry(time: 125.0), now: 1005.0)
        guard case .seekTo(let seg2Target, let seg2Event) = try #require(seg2Decision.first) else {
            Issue.record("Expected unrelated segment seg2 to still auto-skip")
            return
        }
        #expect(seg2Target == 140.0)
        #expect(seg2Event.segmentUUID == "seg-2")

        // At now = 1010.0, grace lock expires -> seg1 auto-skips
        let afterExpiry = controller.evaluate(telemetry: makeTelemetry(time: 55.0), now: 1010.0)
        guard case .seekTo(let seg1Target, let seg1Event) = try #require(afterExpiry.first) else {
            Issue.record("Expected seg1 to auto-skip once grace lock expires")
            return
        }
        #expect(seg1Target == 80.0)
        #expect(seg1Event.segmentUUID == "seg-1")
    }

    // MARK: - Undo Last Skip

    @Test("undoLastSkip returns segment startSec and prevents immediate re-skip during 10s grace lock")
    func undoLastSkipPreventsImmediateReskip() throws {
        let seg = SponsorSegment(
            segmentUUID: "seg-undo",
            videoId: "vid_sb_01",
            category: .intro,
            actionType: .skip,
            startSec: 20.0,
            endSec: 50.0
        )
        var controller = SponsorBlockSkipController(videoId: "vid_sb_01", segments: [seg])

        // Nothing skipped yet -> nil
        #expect(controller.undoLastSkip(now: 100.0) == nil)

        // Auto-skip fires at t = 20.5
        let skipDecisions = controller.evaluate(telemetry: makeTelemetry(time: 20.5), now: 100.0)
        #expect(skipDecisions.count == 1)

        // Undo at now = 101.0 -> returns 20.0 and clears lastSkippedEvent
        let rawSeekBackTime = controller.undoLastSkip(now: 101.0)
        let seekBackTime = try #require(rawSeekBackTime)
        #expect(seekBackTime == 20.0)
        #expect(controller.undoLastSkip(now: 101.5) == nil)

        // Telemetry back at 20.0 .. 28.0 within 10s grace window must NOT immediately re-skip
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 20.0), now: 101.25).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 25.0), now: 106.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 29.0), now: 110.9).isEmpty)
    }

    // MARK: - Disabled SponsorBlock & Seekbar-Only / Off Rules

    @Test("Disabled SponsorBlock is a no-op for segments and clears any active mute/prompt while still detecting unplayable videos")
    func disabledSponsorBlockNoOp() {
        let sponsor = SponsorSegment(
            segmentUUID: "seg-s",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 10.0,
            endSec: 40.0
        )
        let muteSeg = SponsorSegment(
            segmentUUID: "seg-m",
            videoId: "vid_sb_01",
            category: .selfpromo,
            actionType: .mute,
            startSec: 50.0,
            endSec: 70.0
        )
        let promptSeg = SponsorSegment(
            segmentUUID: "seg-p",
            videoId: "vid_sb_01",
            category: .musicOfftopic,
            actionType: .skip,
            startSec: 50.0,
            endSec: 70.0
        )
        let seekbarOnlySeg = SponsorSegment(
            segmentUUID: "seg-seekbar",
            videoId: "vid_sb_01",
            category: .interaction,
            actionType: .skip,
            startSec: 80.0,
            endSec: 100.0
        )

        var disabledSettings = CurationSettings()
        disabledSettings.sponsorBlockEnabled = false

        var controller = SponsorBlockSkipController(
            videoId: "vid_sb_01",
            segments: [sponsor, muteSeg, promptSeg, seekbarOnlySeg],
            settings: disabledSettings
        )

        #expect(controller.evaluate(telemetry: makeTelemetry(time: 15.0), now: 100.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 55.0), now: 101.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 85.0), now: 102.0).isEmpty)

        // Enable SponsorBlock: seekbarOnly (.interaction) still produces no skip/mute/prompt
        controller.settings.sponsorBlockEnabled = true
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 85.0), now: 103.0).isEmpty)

        // Enter mute + prompt simultaneously, then disable SponsorBlock -> cleans up both
        let activeDecisions = controller.evaluate(telemetry: makeTelemetry(time: 55.0), now: 104.0)
        #expect(activeDecisions == [.setMuted(true, segment: muteSeg), .promptSkip(promptSeg)])

        controller.settings.sponsorBlockEnabled = false
        let cleanupDecisions = controller.evaluate(telemetry: makeTelemetry(time: 56.0), now: 105.0)
        #expect(cleanupDecisions == [.setMuted(false, segment: nil), .clearPrompt])

        // Unplayable detection still functions even while SponsorBlock is disabled
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 56.0, isUnavailable: true), now: 200.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 56.0, isUnavailable: true), now: 203.0) == [.confirmUnplayable(videoId: "vid_sb_01")])
    }

    // MARK: - 3s Continuous Unplayable Detection & Reset

    @Test("Continuous 3s isUnavailable confirms unplayable once, and resets if playback recovers before 3s")
    func unplayableContinuousDelayAndRecovery() {
        var controller = SponsorBlockSkipController(videoId: "vid_broken", segments: [])

        // Unavailable for 2.75s -> does not confirm yet
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_broken", time: 0, isUnavailable: true), now: 100.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_broken", time: 0, isUnavailable: true), now: 102.75).isEmpty)

        // Recovers at 102.9 -> resets timer
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_broken", time: 0.5, isUnavailable: false), now: 102.9).isEmpty)

        // Goes unavailable again at 103.0 -> must wait a full fresh 3.0s until 106.0
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_broken", time: 0.5, isUnavailable: true), now: 103.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_broken", time: 0.5, isUnavailable: true), now: 105.9).isEmpty)

        let confirmed = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_broken", time: 0.5, isUnavailable: true), now: 106.0)
        #expect(confirmed == [.confirmUnplayable(videoId: "vid_broken")])

        // Emits only once for the same unplayable episode
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_broken", time: 0.5, isUnavailable: true), now: 107.0).isEmpty)
    }

    @Test("reset(for:segments:) clears prior skips, prompts, locks, and unplayable timers for the next video")
    func resetClearsAllState() throws {
        let segA = SponsorSegment(
            segmentUUID: "seg-a",
            videoId: "vid_a",
            category: .sponsor,
            actionType: .skip,
            startSec: 10.0,
            endSec: 30.0
        )
        var controller = SponsorBlockSkipController(videoId: "vid_a", segments: [segA])
        _ = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_a", time: 12.0, isUnavailable: true), now: 100.0)
        #expect(controller.skippedSegmentUUIDs.contains("seg-a"))
        #expect(controller.lastSkippedEvent != nil)

        let segB = SponsorSegment(
            segmentUUID: "seg-b",
            videoId: "vid_b",
            category: .sponsor,
            actionType: .skip,
            startSec: 5.0,
            endSec: 25.0
        )
        controller.reset(for: "vid_b", segments: [segB])

        #expect(controller.videoId == "vid_b")
        #expect(controller.skippedSegmentUUIDs.isEmpty)
        #expect(controller.lastSkippedEvent == nil)
        #expect(controller.activePromptSegment == nil)
        #expect(controller.activeMuteSegment == nil)

        // Fresh video evaluates cleanly with no stale unplayable timer
        let decisions = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_b", time: 6.0, isUnavailable: true), now: 105.0)
        #expect(decisions.count == 1)
        guard case .seekTo(let target, let event) = try #require(decisions.first) else {
            Issue.record("Expected fresh .seekTo on new video without stale unplayable confirmation")
            return
        }
        #expect(target == 25.0)
        #expect(event.videoId == "vid_b")
    }

    // MARK: - Regression Tests (#44, #46, #78)

    @Test("Overlapping, nested, and contiguous auto-skip segments coalesce to furthest endSec without seeking backward")
    func overlappingAutoSkipSegmentsCoalesceWithoutBackwardSeek() throws {
        let segShorterEqualStart = SponsorSegment(
            segmentUUID: "seg-short-eq",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 30.0,
            endSec: 60.0
        )
        let segLongerEqualStart = SponsorSegment(
            segmentUUID: "seg-long-eq",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 30.0,
            endSec: 90.0
        )
        let segNestedLaterStart = SponsorSegment(
            segmentUUID: "seg-nested",
            videoId: "vid_sb_01",
            category: .selfpromo,
            actionType: .skip,
            startSec: 30.5,
            endSec: 65.0
        )
        let segContiguousTail = SponsorSegment(
            segmentUUID: "seg-tail",
            videoId: "vid_sb_01",
            category: .intro,
            actionType: .skip,
            startSec: 90.0,
            endSec: 110.0
        )

        var controller = SponsorBlockSkipController(
            videoId: "vid_sb_01",
            segments: [segShorterEqualStart, segNestedLaterStart, segLongerEqualStart, segContiguousTail]
        )

        // Single skip advances directly to transitive merged endSec (110.0) without double-counting savedSec.
        let decisions = controller.evaluate(telemetry: makeTelemetry(time: 30.0), now: 1000.0)
        #expect(decisions.count == 1)
        guard case .seekTo(let target, let event) = try #require(decisions.first) else {
            Issue.record("Expected coalesced .seekTo decision")
            return
        }
        #expect(target == 110.0)
        #expect(event.segmentUUID == "seg-long-eq")
        #expect(abs(event.savedSec - 80.0) < 0.001)
        #expect(controller.skippedSegmentUUIDs.contains("seg-long-eq"))
        #expect(controller.skippedSegmentUUIDs.contains("seg-short-eq"))
        #expect(controller.skippedSegmentUUIDs.contains("seg-nested"))
        #expect(controller.skippedSegmentUUIDs.contains("seg-tail"))

        // In-flight telemetry tick at 30.5 before MSE seek completes must NOT seek backward or emit a second skip.
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 30.5), now: 1000.25).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 62.0), now: 1000.50).isEmpty)
    }

    @Test("undoLastSkip prevents re-skipping a 30s sponsor segment after 10s and suppresses prompt re-trigger")
    func undoLastSkipLocksLongSegmentAndPromptForPlayback() throws {
        let longSponsor = SponsorSegment(
            segmentUUID: "seg-long-30s",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 20.0,
            endSec: 50.0
        )
        let promptSegment = SponsorSegment(
            segmentUUID: "seg-prompt-undo",
            videoId: "vid_sb_01",
            category: .musicOfftopic,
            actionType: .skip,
            startSec: 100.0,
            endSec: 140.0
        )
        var controller = SponsorBlockSkipController(
            videoId: "vid_sb_01",
            segments: [longSponsor, promptSegment]
        )

        // Auto-skip 30s sponsor segment and immediately undo.
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 20.2), now: 100.0).count == 1)
        #expect(controller.undoLastSkip(now: 101.0) == 20.0)

        // Playing through the full 30s segment (+10s, +20s, +29s, +40s later) must NEVER re-skip.
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 25.0), now: 106.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 32.0), now: 113.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 45.0), now: 126.0).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 49.0), now: 145.0).isEmpty)

        // Confirming and undoing a prompted segment must NOT immediately re-prompt on the next tick.
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 102.0), now: 200.0) == [.promptSkip(promptSegment)])
        #expect(controller.confirmPromptedSkip(now: 201.0) != nil)
        #expect(controller.undoLastSkip(now: 202.0) == 100.0)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 101.0), now: 202.25).isEmpty)
        #expect(controller.evaluate(telemetry: makeTelemetry(time: 120.0), now: 222.0).isEmpty)
    }

    @Test("Stale cross-video telemetry is ignored without mutating skip state")
    func staleCrossVideoTelemetryRejected() {
        let sponsor = SponsorSegment(
            segmentUUID: "seg-new-video",
            videoId: "vid_new",
            category: .sponsor,
            actionType: .skip,
            startSec: 10.0,
            endSec: 40.0
        )
        var controller = SponsorBlockSkipController(videoId: "vid_new", segments: [sponsor])

        // Telemetry belonging to a previously playing video must be ignored completely.
        let staleDecisions = controller.evaluate(
            telemetry: makeTelemetry(videoId: "vid_old", time: 15.0, isUnavailable: true),
            now: 100.0
        )
        #expect(staleDecisions.isEmpty)
        #expect(controller.skippedSegmentUUIDs.isEmpty)
        #expect(controller.lastSkippedEvent == nil)

        // Matching telemetry still evaluates normally.
        let validDecisions = controller.evaluate(
            telemetry: makeTelemetry(videoId: "vid_new", time: 15.0),
            now: 101.0
        )
        #expect(validDecisions.count == 1)
    }

    @Test("Mute segments preserve pre-existing user mute state and handle back-to-back mute segments cleanly")
    func muteSegmentsPreservePriorUserMuteState() {
        let muteA = SponsorSegment(
            segmentUUID: "seg-mute-a",
            videoId: "vid_sb_01",
            category: .sponsor,
            actionType: .mute,
            startSec: 50.0,
            endSec: 60.0
        )
        let muteB = SponsorSegment(
            segmentUUID: "seg-mute-b",
            videoId: "vid_sb_01",
            category: .selfpromo,
            actionType: .mute,
            startSec: 60.0,
            endSec: 70.0
        )

        // 1. User already muted before entering -> must NOT emit unmute on exit.
        var userMutedController = SponsorBlockSkipController(videoId: "vid_sb_01", segments: [muteA])
        #expect(userMutedController.evaluate(telemetry: makeTelemetry(time: 52.0, isMuted: true), now: 100.0).isEmpty)
        #expect(userMutedController.didInitiateMute == false)
        #expect(userMutedController.evaluate(telemetry: makeTelemetry(time: 61.0, isMuted: true), now: 109.0).isEmpty)

        // 2. Unmuted user entering adjacent mute segments -> stays TubeGuide-muted across handoff and unmutes on final exit.
        var autoMuteController = SponsorBlockSkipController(videoId: "vid_sb_01", segments: [muteA, muteB])
        #expect(autoMuteController.evaluate(telemetry: makeTelemetry(time: 52.0, isMuted: false), now: 200.0) == [.setMuted(true, segment: muteA)])
        #expect(autoMuteController.didInitiateMute == true)
        #expect(autoMuteController.evaluate(telemetry: makeTelemetry(time: 61.0, isMuted: true), now: 209.0) == [.setMuted(true, segment: muteB)])
        #expect(autoMuteController.didInitiateMute == true)
        #expect(autoMuteController.evaluate(telemetry: makeTelemetry(time: 71.0, isMuted: true), now: 219.0) == [.setMuted(false, segment: nil)])
        #expect(autoMuteController.didInitiateMute == false)

        // 3. User explicitly sets mute mid-segment -> exiting segment must NOT override user's mute state.
        var manualOverrideController = SponsorBlockSkipController(videoId: "vid_sb_01", segments: [muteA])
        #expect(manualOverrideController.evaluate(telemetry: makeTelemetry(time: 52.0, isMuted: false), now: 300.0) == [.setMuted(true, segment: muteA)])
        manualOverrideController.recordManualMute(isMuted: true)
        #expect(manualOverrideController.didInitiateMute == false)
        #expect(manualOverrideController.evaluate(telemetry: makeTelemetry(time: 61.0, isMuted: true), now: 309.0).isEmpty)
    }

    @Test("Resuming mid-video on a video with a 0:00 sponsor segment never yanks playback back to the intro end")
    func midVideoResumeProtectedFromZeroSecondSponsorSegment() {
        let introSponsor = SponsorSegment(
            segmentUUID: "seg-zero-intro",
            videoId: "vid_resume_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 0.0,
            endSec: 45.0
        )
        let midSponsor = SponsorSegment(
            segmentUUID: "seg-mid-350",
            videoId: "vid_resume_01",
            category: .sponsor,
            actionType: .skip,
            startSec: 350.0,
            endSec: 390.0
        )

        var controller = SponsorBlockSkipController()
        controller.reset(for: "vid_resume_01", segments: [introSponsor, midSponsor], expectedStartSeconds: 300.0)

        // Early t=0.2s telemetry before YouTube applies &t=300s MUST NOT skip to 45s!
        let earlyDecisions = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: "vid_resume_01", currentTimeSec: 0.2, durationSec: 900.0, isPlaying: false),
            now: 1000.0
        )
        #expect(earlyDecisions.isEmpty)

        // Once YouTube settles at 300s, subsequent mid-video sponsors work normally.
        let settledDecisions = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: "vid_resume_01", currentTimeSec: 300.0, durationSec: 900.0, isPlaying: true),
            now: 1001.0
        )
        #expect(settledDecisions.isEmpty)

        let midDecisions = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: "vid_resume_01", currentTimeSec: 351.0, durationSec: 900.0, isPlaying: true),
            now: 1052.0
        )
        guard case .seekTo(let target, _) = midDecisions.first else {
            Issue.record("Expected mid-video sponsor skip to 390s")
            return
        }
        #expect(target == 390.0)
    }

    @Test("Premature atDocumentEnd t=0 / duration=0 / isPlaying=false telemetry never burns 0:00 segments before player loads")
    func prematureDocumentEndTelemetryDoesNotBurnZeroSecondSegment() throws {
        let intro = SponsorSegment(
            segmentUUID: "seg-zero-intro",
            videoId: "vid_boot_01",
            category: .intro,
            actionType: .skip,
            startSec: 0.0,
            endSec: 25.0
        )
        var controller = SponsorBlockSkipController(videoId: "vid_boot_01", segments: [intro])

        // Premature atDocumentEnd telemetry before #movie_player mounts -> must NOT skip or burn UUID!
        let premature = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: "vid_boot_01", currentTimeSec: 0.0, durationSec: 0.0, isPlaying: false),
            now: 1000.0
        )
        #expect(premature.isEmpty)
        #expect(controller.skippedSegmentUUIDs.isEmpty)

        // Ad playback at t=5s must NOT burn main video's 0:00 segment either!
        let duringAd = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: "vid_boot_01", currentTimeSec: 5.0, durationSec: 15.0, isPlaying: true, isAdPlaying: true),
            now: 1001.0
        )
        #expect(duringAd.isEmpty)
        #expect(controller.skippedSegmentUUIDs.isEmpty)

        // Once real playback starts at 0.0s with valid duration -> skips cleanly!
        let realPlayback = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: "vid_boot_01", currentTimeSec: 0.0, durationSec: 600.0, isPlaying: true),
            now: 1002.0
        )
        guard case .seekTo(let target, let event) = try #require(realPlayback.first) else {
            Issue.record("Expected .seekTo once player is ready")
            return
        }
        #expect(target == 25.0)
        #expect(event.segmentUUID == "seg-zero-intro")
    }

    @Test("Failed or timed-out programmatic seek rolls back UUID for bounded retry up to 3 attempts")
    func failedAndTimedOutSeekRetriesBoundedly() throws {
        let sponsor = SponsorSegment(
            segmentUUID: "seg-retry-1",
            videoId: "vid_retry",
            category: .sponsor,
            actionType: .skip,
            startSec: 30.0,
            endSec: 80.0
        )
        var controller = SponsorBlockSkipController(videoId: "vid_retry", segments: [sponsor])

        // Attempt 1 fires and JS reports seekTo returned false
        let attempt1 = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_retry", time: 31.0), now: 100.0)
        #expect(attempt1.count == 1)
        controller.handlePendingSeekFailed(targetSeconds: 80.0)
        #expect(!controller.skippedSegmentUUIDs.contains("seg-retry-1"))

        // Attempt 2 fires immediately on next tick; simulate silent YouTube seek drop expiring after 2.0s
        let attempt2 = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_retry", time: 31.5), now: 100.25)
        #expect(attempt2.count == 1)
        // Before 2.0s timeout -> suppressed (still waiting)
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_retry", time: 32.5), now: 101.25).isEmpty)

        // At 2.0s timeout without reaching 80s -> rolls back & emits attempt 3!
        let attempt3 = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_retry", time: 33.5), now: 102.25)
        #expect(attempt3.count == 1)

        // After 3rd attempt also fails, UUID stays burned so we never enter an infinite seek loop!
        controller.handlePendingSeekFailed(targetSeconds: 80.0)
        #expect(controller.skippedSegmentUUIDs.contains("seg-retry-1"))
        #expect(controller.evaluate(telemetry: makeTelemetry(videoId: "vid_retry", time: 34.0), now: 103.0).isEmpty)
    }

    @Test("Late updateSegments after scrubbing back does not pre-mark earlier segments skipped, and reevaluateLastTelemetry skips immediately")
    func lateSegmentsAfterScrubBackAndImmediateReevaluate() throws {
        var controller = SponsorBlockSkipController()
        controller.reset(for: "vid_late", segments: [], expectedStartSeconds: 300.0)

        // Video settles at 300s, then user scrubs back to 35s (inside an uncached sponsor [30, 90])
        _ = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_late", time: 300.0), now: 1000.0)
        controller.recordManualScrub(to: 10.0, now: 1001.0)
        _ = controller.evaluate(telemetry: makeTelemetry(videoId: "vid_late", time: 35.0), now: 1020.0)

        // Segments finish downloading and arrive late while playhead is already at 35s!
        let lateSponsor = SponsorSegment(
            segmentUUID: "seg-late-30-90",
            videoId: "vid_late",
            category: .sponsor,
            actionType: .skip,
            startSec: 30.0,
            endSec: 90.0
        )
        controller.updateSegments([lateSponsor])
        #expect(!controller.skippedSegmentUUIDs.contains("seg-late-30-90"))

        // Immediate re-evaluation fires the skip right away without waiting for next JS poll.
        let decisions = controller.reevaluateLastTelemetry(now: 1020.1)
        guard case .seekTo(let target, let event) = try #require(decisions.first) else {
            Issue.record("Expected immediate .seekTo when late segments arrive mid-segment")
            return
        }
        #expect(target == 90.0)
        #expect(event.segmentUUID == "seg-late-30-90")
    }

    @Test("In-flight seek suppresses pre-seek mute/prompt, manual scrub clears pre-start suppression & stale telemetry, and adjacent mute re-mutes after user unmute")
    func inFlightSeekSuppressionPreStartClearAndAdjacentMuteHandoff() throws {
        var settings = CurationSettings()
        settings.sponsorBlockCategoryRules[.musicOfftopic] = .promptToSkip
        let intro = SponsorSegment(segmentUUID: "intro-0", videoId: "v_p3", category: .intro, actionType: .skip, startSec: 0.0, endSec: 20.0)
        let sponsor = SponsorSegment(segmentUUID: "sp-100", videoId: "v_p3", category: .sponsor, actionType: .skip, startSec: 100.0, endSec: 130.0)
        let overlapPrompt = SponsorSegment(segmentUUID: "pr-100", videoId: "v_p3", category: .musicOfftopic, actionType: .skip, startSec: 100.0, endSec: 115.0)
        let mute1 = SponsorSegment(segmentUUID: "m1", videoId: "v_p3", category: .sponsor, actionType: .mute, startSec: 200.0, endSec: 210.0)
        let mute2 = SponsorSegment(segmentUUID: "m2", videoId: "v_p3", category: .selfpromo, actionType: .mute, startSec: 210.0, endSec: 220.0)

        var controller = SponsorBlockSkipController(settings: settings)
        controller.reset(for: "v_p3", segments: [intro, sponsor, overlapPrompt, mute1, mute2], expectedStartSeconds: 90.0)

        // 1. Auto-skip at 101s emits .seekTo; next tick at 101.25s while pendingSeekTarget != nil MUST NOT flash overlapPrompt!
        let tick1 = controller.evaluate(telemetry: makeTelemetry(videoId: "v_p3", time: 101.0), now: 1000.0)
        #expect(tick1.count == 1)
        let tick2 = controller.evaluate(telemetry: makeTelemetry(videoId: "v_p3", time: 101.25), now: 1000.25)
        #expect(tick2.isEmpty)
        #expect(controller.activePromptSegment == nil)

        // 2. Manual scrub back to 5s clears pre-start suppression and invalidates stale lastEvaluatedTelemetry!
        controller.recordManualScrub(to: 5.0, now: 1005.0)
        #expect(controller.reevaluateLastTelemetry(now: 1005.1).isEmpty)
        // After 10s manual grace lock expires, intro [0, 20] becomes skippable again!
        let reEnabledIntro = controller.evaluate(telemetry: makeTelemetry(videoId: "v_p3", time: 6.0), now: 1016.0)
        #expect(reEnabledIntro.count == 1)

        // 3. Adjacent mute handoff: user manually unmutes during M1 -> entering M2 re-mutes cleanly!
        _ = controller.evaluate(telemetry: makeTelemetry(videoId: "v_p3", time: 201.0, isMuted: false), now: 1100.0)
        controller.recordManualMute(isMuted: false)
        let m2Decisions = controller.evaluate(telemetry: makeTelemetry(videoId: "v_p3", time: 211.0, isMuted: false), now: 1110.0)
        #expect(m2Decisions == [.setMuted(true, segment: mute2)])
    }
}
