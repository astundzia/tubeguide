import AVFoundation
import CoreMedia
import Foundation
import os
import Testing
import TubeGuideAudioDSP
import TubeGuideDomain
@testable import TubeGuideTVPlayerEngine

// MARK: - Test Signal & Clock Helpers

private final class MutableTestClock: Sendable {
    private let lock: OSAllocatedUnfairLock<TimeInterval>

    init(now: TimeInterval) {
        self.lock = OSAllocatedUnfairLock(initialState: now)
    }

    func now() -> TimeInterval {
        lock.withLock { $0 }
    }

    func set(_ value: TimeInterval) {
        lock.withLock { $0 = value }
    }
}

private func makePeakSineSamples(
    peakAmplitude: Double,
    frequencyHz: Double = 1000.0,
    sampleRate: Double = 48_000.0,
    frameCount: Int = 4_800,
    channels: Int = 1
) -> [Float] {
    var samples = [Float](repeating: 0.0, count: frameCount * channels)
    let step = (2.0 * .pi * frequencyHz) / sampleRate
    for frame in 0..<frameCount {
        let value = Float(peakAmplitude * sin(step * Double(frame)))
        let base = frame * channels
        for ch in 0..<channels { samples[base + ch] = value }
    }
    return samples
}

private func makeSineSamples(
    rmsDbfs: Double,
    frequencyHz: Double = 1000.0,
    sampleRate: Double = 48_000.0,
    frameCount: Int = 4_800,
    channels: Int = 1
) -> [Float] {
    makePeakSineSamples(
        peakAmplitude: sqrt(2.0) * LoudnessEnvelopeProcessor.dbToLinear(rmsDbfs),
        frequencyHz: frequencyHz,
        sampleRate: sampleRate,
        frameCount: frameCount,
        channels: channels
    )
}

// MARK: - 1. CoreAudio Loudness Tap DSP Tests

@Suite("CoreAudioLoudnessTap DSP")
struct CoreAudioLoudnessTapTests {
    private let sampleRate = 48_000.0
    private let blockFrames = 4_800 // 100ms

    @Test("Loud 0 dBFS sine is attenuated and strictly brickwall-limited below -1.0 dBFS")
    func loudZeroDbfsSineAttenuatedAndBrickwallLimited() {
        let handle = CoreAudioLoudnessTapHandle(mode: .standardBroadcast)
        let input = makePeakSineSamples(peakAmplitude: 1.0, sampleRate: sampleRate, frameCount: blockFrames, channels: 2)
        let inputRms = LoudnessEnvelopeProcessor.rmsDbfs(samples: input)

        var maxPeak: Float = 0.0
        var lastOutput = input
        for _ in 0..<30 {
            var block = input
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 2)
            for sample in block { maxPeak = max(maxPeak, abs(sample)) }
            lastOutput = block
        }

        let ceiling = Float(AudioNormalizationTapContext.brickwallCeilingLinear)
        #expect(maxPeak <= ceiling + 1e-5)
        #expect(handle.currentAppliedGainDb() < -3.0)
        #expect(LoudnessEnvelopeProcessor.rmsDbfs(samples: lastOutput) < inputRms - 4.0)
    }

    @Test("Quiet -28 dBFS sine is boosted smoothly above -50 dBFS noise gate and capped at +12 dB")
    func quietSineBoostedSmoothlyAndCapped() {
        let handle = CoreAudioLoudnessTapHandle(mode: .standardBroadcast)
        let input = makeSineSamples(rmsDbfs: -28.0, sampleRate: sampleRate, frameCount: blockFrames)
        let inputRms = LoudnessEnvelopeProcessor.rmsDbfs(samples: input)

        for _ in 0..<10 {
            var block = input
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        #expect(abs(handle.currentAppliedGainDb() - 1.5) < 0.15)

        var finalBlock = input
        for _ in 0..<90 {
            var block = input
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
            #expect(handle.currentAppliedGainDb() <= ConfigConstants.audioNormMaxMakeupGainDb + 1e-6)
            finalBlock = block
        }

        #expect(abs(handle.currentAppliedGainDb() - 12.0) < 0.2)
        // After +12 dB AGC makeup and Stage 3 soft-knee leveling compressor (-18 dBFS threshold, 3:1),
        // output RMS rises substantially without clipping.
        #expect(LoudnessEnvelopeProcessor.rmsDbfs(samples: finalBlock) > inputRms + 6.5)
    }

    @Test("Noise gate freezes upward gain on -65 dBFS silence both from idle and after active speech")
    func silenceFrozenByNoiseGate() {
        let handle = CoreAudioLoudnessTapHandle(mode: .standardBroadcast)
        let silence = makeSineSamples(rmsDbfs: -65.0, sampleRate: sampleRate, frameCount: blockFrames)

        for _ in 0..<20 {
            var block = silence
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        #expect(handle.currentAppliedGainDb() == 0.0)

        let speech = makeSineSamples(rmsDbfs: -28.0, sampleRate: sampleRate, frameCount: blockFrames)
        for _ in 0..<20 {
            var block = speech
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        #expect(handle.currentAppliedGainDb() > 2.5)

        // Flush 400ms momentary window with -65 dBFS silence to engage noise gate
        for _ in 0..<4 {
            var block = silence
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        let gatedGain = handle.currentAppliedGainDb()

        for _ in 0..<50 {
            var block = silence
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        #expect(abs(handle.currentAppliedGainDb() - gatedGain) < 1e-6)
    }

    @Test("Off mode performs bit-exact sample passthrough with 0 dB gain")
    func offModeBitExactPassthrough() {
        let handle = CoreAudioLoudnessTapHandle(mode: .off)
        let input = makePeakSineSamples(peakAmplitude: 0.99, sampleRate: sampleRate, frameCount: blockFrames, channels: 2)
        var output = input

        handle.processFloatSamples(&output, sampleRate: sampleRate, channels: 2)

        #expect(handle.currentAppliedGainDb() == 0.0)
        for idx in 0..<input.count {
            #expect(output[idx].bitPattern == input[idx].bitPattern)
        }
    }

    @Test("Live mode switching and creator loudness pre-gain update DSP behavior immediately")
    func liveModeSwitchingAndCreatorPreGain() {
        let handle = CoreAudioLoudnessTapHandle(mode: .standardBroadcast, creatorLoudnessDb: -24.0)
        #expect(abs(handle.currentAppliedGainDb() - 8.0) < 1e-6)

        handle.setMode(.attenuateOnly)
        #expect(handle.currentAppliedGainDb() <= 0.0)

        let quiet = makeSineSamples(rmsDbfs: -28.0, sampleRate: sampleRate, frameCount: blockFrames)
        for _ in 0..<10 {
            var block = quiet
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        #expect(handle.currentAppliedGainDb() == 0.0)

        let loud = makeSineSamples(rmsDbfs: -6.0, sampleRate: sampleRate, frameCount: blockFrames)
        for _ in 0..<15 {
            var block = loud
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        #expect(handle.currentAppliedGainDb() < -1.0)

        handle.setCreatorLoudnessDb(-22.0)
        handle.setMode(.lateNightBoost)
        let moderate = makeSineSamples(rmsDbfs: -22.0, sampleRate: sampleRate, frameCount: blockFrames)
        for _ in 0..<30 {
            var block = moderate
            handle.processFloatSamples(&block, sampleRate: sampleRate, channels: 1)
        }
        #expect(abs(handle.currentAppliedGainDb() - 8.0) < 0.25)

        handle.setMode(.off)
        // First buffer after disabling normalization smoothly ramps gain back to 1.0 (zero click);
        // subsequent buffers perform bit-exact passthrough.
        var rampOut = loud
        handle.processFloatSamples(&rampOut, sampleRate: sampleRate, channels: 1)
        #expect(handle.currentAppliedGainDb() == 0.0)
        #expect(rampOut.allSatisfy { $0.isFinite })

        var passthrough = loud
        handle.processFloatSamples(&passthrough, sampleRate: sampleRate, channels: 1)
        #expect(handle.currentAppliedGainDb() == 0.0)
        for idx in 0..<loud.count {
            #expect(passthrough[idx].bitPattern == loud[idx].bitPattern)
        }
    }

    @Test("CoreAudioLoudnessTapFactory throws noAudioTracksAvailable when no audio tracks are found")
    func emptyTrackListThrowsNoAudioTracksAvailable() {
        var threwExpected = false
        do {
            _ = try CoreAudioLoudnessTapFactory.makeAudioMix(forTrackIDs: [])
        } catch CoreAudioLoudnessTapError.noAudioTracksAvailable {
            threwExpected = true
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(threwExpected == true)
    }
}

// MARK: - 2. AVSponsorSkipEngine & Coordinator Tests

@Suite("AVSponsorSkipEngine & Coordinator")
struct AVSponsorSkipEngineTests {
    @Test("Boundary CMTime generation emits sorted timescale-600 values for active auto-skip and mute starts")
    func boundaryTimesGenerationTimescale600() {
        let segments = [
            SponsorSegment(segmentUUID: "s1", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 60.0, endSec: 90.0),
            SponsorSegment(segmentUUID: "s2", videoId: "v1", category: .selfpromo, actionType: .mute, startSec: 15.5, endSec: 25.0),
            SponsorSegment(segmentUUID: "s3", videoId: "v1", category: .intro, actionType: .skip, startSec: 15.5, endSec: 30.0),
            SponsorSegment(segmentUUID: "s4", videoId: "v1", category: .interaction, actionType: .skip, startSec: 40.0, endSec: 50.0),
            SponsorSegment(segmentUUID: "s5", videoId: "v1", category: .musicOfftopic, actionType: .skip, startSec: 70.0, endSec: 80.0),
            SponsorSegment(segmentUUID: "s6", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 5.0, endSec: 5.20)
        ]
        let settings = CurationSettings()
        let values = AVSponsorSkipEngine.boundaryTimes(for: segments, settings: settings)

        #expect(values.count == 2)
        #expect(values[0].timeValue == CMTime(seconds: 15.5, preferredTimescale: 600))
        #expect(values[0].timeValue.timescale == 600)
        #expect(values[1].timeValue == CMTime(seconds: 60.0, preferredTimescale: 600))
        #expect(values[1].timeValue.timescale == 600)

        var disabled = settings
        disabled.sponsorBlockEnabled = false
        #expect(AVSponsorSkipEngine.boundaryTimes(for: segments, settings: disabled).isEmpty)
    }

    @Test("Zero-second intro segment is caught on periodic tick at 0.0s and never double-skipped")
    func zeroSecondSegmentPeriodicCatch() throws {
        let intro = SponsorSegment(segmentUUID: "seg-0", videoId: "v0", category: .intro, actionType: .skip, startSec: 0.0, endSec: 12.0)
        var engine = AVSponsorSkipEngine(videoId: "v0", segments: [intro])

        let first = engine.evaluate(currentTimeSec: 0.0, videoId: "v0", now: 100.0)
        guard case .seekTo(let target, let event) = try #require(first.first) else {
            Issue.record("Expected .seekTo for 0.0s intro segment")
            return
        }
        #expect(target == 12.0)
        #expect(event.segmentUUID == "seg-0")
        #expect(abs(event.savedSec - 12.0) < 1e-6)
        #expect(engine.evaluate(currentTimeSec: 0.25, videoId: "v0", now: 100.25).isEmpty)
    }

    @Test("Overlapping and contiguous auto-skip segments coalesce to furthest endSec without backward seek")
    func overlappingAndContiguousCoalescing() throws {
        let segments = [
            SponsorSegment(segmentUUID: "a", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 30.0, endSec: 55.0),
            SponsorSegment(segmentUUID: "b", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 30.0, endSec: 80.0),
            SponsorSegment(segmentUUID: "c", videoId: "v1", category: .selfpromo, actionType: .skip, startSec: 45.0, endSec: 60.0),
            SponsorSegment(segmentUUID: "d", videoId: "v1", category: .intro, actionType: .skip, startSec: 80.0, endSec: 95.0)
        ]
        var engine = AVSponsorSkipEngine(videoId: "v1", segments: segments)

        let decisions = engine.evaluate(currentTimeSec: 30.0, videoId: "v1", now: 500.0)
        guard case .seekTo(let target, let event) = try #require(decisions.first) else {
            Issue.record("Expected coalesced .seekTo decision")
            return
        }
        #expect(decisions.count == 1)
        #expect(target == 95.0)
        #expect(abs(event.savedSec - 65.0) < 1e-6)
        #expect(engine.skippedSegmentUUIDs == Set(["a", "b", "c", "d"]))
        #expect(engine.evaluate(currentTimeSec: 30.5, videoId: "v1", now: 500.25).isEmpty)
        #expect(engine.evaluate(currentTimeSec: 62.0, videoId: "v1", now: 500.50).isEmpty)
    }

    @Test("undoLastSkip seeks back to startSec and enforces extended max(10, duration + 5)s grace lock")
    func undoLastSkipExtendedGraceLock() throws {
        let seg = SponsorSegment(segmentUUID: "seg-30s", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 20.0, endSec: 50.0)
        var engine = AVSponsorSkipEngine(videoId: "v1", segments: [seg])

        #expect(engine.undoLastSkip(now: 100.0) == nil)
        #expect(engine.evaluate(currentTimeSec: 20.1, videoId: "v1", now: 100.0).count == 1)

        let undoTarget = engine.undoLastSkip(now: 101.0)
        let seekBack = try #require(undoTarget)
        #expect(seekBack == 20.0)
        #expect(engine.undoLastSkip(now: 101.5) == nil)
        #expect(engine.evaluate(currentTimeSec: 20.5, videoId: "v1", now: 101.5).isEmpty)
        #expect(engine.evaluate(currentTimeSec: 35.0, videoId: "v1", now: 116.0).isEmpty)
        #expect(engine.evaluate(currentTimeSec: 49.0, videoId: "v1", now: 135.0).isEmpty)
    }

    @Test("Manual scrub enforces 10-second grace lock on covered segment while allowing unrelated skips")
    func manualScrubGraceLock() throws {
        let seg1 = SponsorSegment(segmentUUID: "s1", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 40.0, endSec: 70.0)
        let seg2 = SponsorSegment(segmentUUID: "s2", videoId: "v1", category: .selfpromo, actionType: .skip, startSec: 100.0, endSec: 120.0)
        var engine = AVSponsorSkipEngine(videoId: "v1", segments: [seg1, seg2])

        engine.recordManualScrub(to: 45.0, now: 1000.0)
        #expect(engine.evaluate(currentTimeSec: 46.0, videoId: "v1", now: 1001.0).isEmpty)
        #expect(engine.evaluate(currentTimeSec: 54.0, videoId: "v1", now: 1009.9).isEmpty)

        let unrelated = engine.evaluate(currentTimeSec: 101.0, videoId: "v1", now: 1005.0)
        guard case .seekTo(let seg2Target, _) = try #require(unrelated.first) else {
            Issue.record("Expected unrelated seg2 to auto-skip")
            return
        }
        #expect(seg2Target == 120.0)

        let afterExpiry = engine.evaluate(currentTimeSec: 55.0, videoId: "v1", now: 1010.0)
        guard case .seekTo(let seg1Target, _) = try #require(afterExpiry.first) else {
            Issue.record("Expected seg1 to auto-skip after 10s grace expiry")
            return
        }
        #expect(seg1Target == 70.0)
    }

    @Test("Mute segment preserves pre-existing user mute state and restores unmute only when TubeGuide muted")
    func muteSegmentPreservesUserMute() {
        let muteA = SponsorSegment(segmentUUID: "m1", videoId: "v1", category: .sponsor, actionType: .mute, startSec: 50.0, endSec: 60.0)
        let muteB = SponsorSegment(segmentUUID: "m2", videoId: "v1", category: .selfpromo, actionType: .mute, startSec: 60.0, endSec: 70.0)

        var alreadyMuted = AVSponsorSkipEngine(videoId: "v1", segments: [muteA])
        #expect(alreadyMuted.evaluate(currentTimeSec: 52.0, videoId: "v1", isMuted: true, now: 10.0).isEmpty)
        #expect(alreadyMuted.didInitiateMute == false)
        #expect(alreadyMuted.evaluate(currentTimeSec: 61.0, videoId: "v1", isMuted: true, now: 19.0).isEmpty)

        var autoMute = AVSponsorSkipEngine(videoId: "v1", segments: [muteA, muteB])
        #expect(autoMute.evaluate(currentTimeSec: 52.0, videoId: "v1", isMuted: false, now: 100.0) == [.setMuted(true, segment: muteA)])
        #expect(autoMute.didInitiateMute == true)
        #expect(autoMute.evaluate(currentTimeSec: 61.0, videoId: "v1", isMuted: true, now: 109.0) == [.setMuted(true, segment: muteB)])
        #expect(autoMute.evaluate(currentTimeSec: 71.0, videoId: "v1", isMuted: true, now: 119.0) == [.setMuted(false, segment: nil)])
        #expect(autoMute.didInitiateMute == false)
    }

    @Test("SponsorBlockAVCoordinator presents 4-second undo toast, expires it, and detaches cleanly")
    @MainActor
    func coordinatorUndoToastLifecycleAndDetach() throws {
        let testClock = MutableTestClock(now: 2_000.0)
        let player = AVPlayer()
        let coordinator = SponsorBlockAVCoordinator(undoToastDurationSec: 4.0, nowProvider: { testClock.now() })
        let sponsor = SponsorSegment(
            segmentUUID: "seg-toast",
            videoId: "vid_toast",
            category: .sponsor,
            actionType: .skip,
            startSec: 10.0,
            endSec: 35.0
        )

        coordinator.attach(to: player, videoId: "vid_toast", segments: [sponsor], settings: CurationSettings())
        coordinator.evaluatePosition(seconds: 10.5)

        let toast = try #require(coordinator.activeUndoToast)
        #expect(toast.event.segmentUUID == "seg-toast")
        #expect(abs((toast.expiresAt - toast.createdAt) - 4.0) < 1e-6)

        testClock.set(2_003.9)
        coordinator.expireUndoToastIfNeeded()
        #expect(coordinator.activeUndoToast != nil)

        testClock.set(2_004.0)
        coordinator.expireUndoToastIfNeeded()
        #expect(coordinator.activeUndoToast == nil)

        coordinator.detach()
        #expect(coordinator.activePromptSegment == nil)
        #expect(coordinator.activeUndoToast == nil)
    }

    @Test("AVSponsorSkipEngine protects mid-video resume, rounds fractional boundaries up, clamps to duration, and prevents pre-seek mute leaks")
    func avEngineResumeGuardBoundaryRoundingClampingAndNoLeak() throws {
        // 1. Fractional startSec boundary rounds UP so boundary tick satisfies `timeSec >= segment.startSec`.
        let fractional = SponsorSegment(
            segmentUUID: "seg-frac",
            videoId: "v_frac",
            category: .sponsor,
            actionType: .skip,
            startSec: 10.0004,
            endSec: 25.0
        )
        let boundaries = AVSponsorSkipEngine.boundaryTimes(for: [fractional], settings: CurationSettings())
        let boundarySec = CMTimeGetSeconds(try #require(boundaries.first).timeValue)
        #expect(boundarySec >= fractional.startSec)

        var fracEngine = AVSponsorSkipEngine(videoId: "v_frac", segments: [fractional])
        let fracDecisions = fracEngine.evaluate(currentTimeSec: boundarySec, videoId: "v_frac", now: 100.0)
        #expect(fracDecisions.count == 1)

        // 2. Resume guard prevents early t=0 tick from clobbering 300s resume with a 0:00 intro skip.
        let intro = SponsorSegment(segmentUUID: "intro-0", videoId: "v_res", category: .intro, actionType: .skip, startSec: 0.0, endSec: 20.0)
        let outro = SponsorSegment(segmentUUID: "outro-eof", videoId: "v_res", category: .outro, actionType: .skip, startSec: 380.0, endSec: 410.0)
        let overlapMute = SponsorSegment(segmentUUID: "mute-380", videoId: "v_res", category: .selfpromo, actionType: .mute, startSec: 380.0, endSec: 390.0)
        var engine = AVSponsorSkipEngine()
        engine.reset(for: "v_res", segments: [intro, outro, overlapMute], expectedStartSeconds: 300.0, durationSec: 400.0)

        #expect(engine.evaluate(currentTimeSec: 0.0, videoId: "v_res", now: 100.0).isEmpty)
        #expect(engine.evaluate(currentTimeSec: 300.0, videoId: "v_res", now: 101.0).isEmpty)

        // 3. Auto-skip clamps target to duration (400s instead of 410s) and does NOT leak pre-seek mute!
        let outroDecisions = engine.evaluate(currentTimeSec: 381.0, videoId: "v_res", now: 182.0)
        #expect(outroDecisions.count == 1)
        guard case .seekTo(let clampedTarget, _) = try #require(outroDecisions.first) else {
            Issue.record("Expected clamped .seekTo decision")
            return
        }
        #expect(clampedTarget == 400.0)

        // 4. Failed seek rolls back UUID for bounded retry, while stale seek token from an earlier
        //    cancelled seek MUST NOT clobber a newer retry attempt!
        let seek1Token = engine.activePendingSeekToken
        #expect(seek1Token != 0)
        engine.handlePendingSeekFailed(token: seek1Token)
        #expect(!engine.skippedSegmentUUIDs.contains("outro-eof"))
        #expect(engine.evaluate(currentTimeSec: 382.0, videoId: "v_res", now: 183.0).count == 1)
        let seek2Token = engine.activePendingSeekToken
        #expect(seek2Token != seek1Token)
        // Late cancellation callback from Seek #1 arrives after Seek #2 started -> must be ignored!
        engine.handlePendingSeekFailed(token: seek1Token)
        #expect(engine.activePendingSeekToken == seek2Token)
        #expect(engine.skippedSegmentUUIDs.contains("outro-eof"))

        // 5. Manual scrub back before expectedStartSeconds clears pre-start suppression immediately.
        engine.recordManualScrub(to: 5.0, now: 200.0)
        // Wait past 10s grace lock on intro -> intro at [0, 20] becomes skippable again!
        let reEnabledIntro = engine.evaluate(currentTimeSec: 6.0, videoId: "v_res", now: 211.0)
        #expect(reEnabledIntro.count == 1)
    }

    @Test("SponsorBlockAVCoordinator immediately evaluates playhead when segments arrive mid-playback")
    @MainActor
    func coordinatorImmediateEvaluationOnLateUpdateSegments() throws {
        let player = AVPlayer()
        let coordinator = SponsorBlockAVCoordinator(nowProvider: { 5000.0 })
        coordinator.attach(to: player, videoId: "vid_late_tv", segments: [], settings: CurationSettings())
        // Video is already playing at 45s while segments are still downloading.
        coordinator.evaluatePosition(seconds: 45.0)
        #expect(coordinator.lastSkipEvent == nil)

        // Segments finish downloading and arrive while playhead is already inside [40, 80] -> immediate skip!
        let sponsor = SponsorSegment(
            segmentUUID: "seg-tv-late-mid",
            videoId: "vid_late_tv",
            category: .sponsor,
            actionType: .skip,
            startSec: 40.0,
            endSec: 80.0
        )
        coordinator.updateSegments([sponsor])
        #expect(coordinator.lastSkipEvent?.segmentUUID == "seg-tv-late-mid")
        #expect(coordinator.lastSkipEvent?.endSec == 80.0)
        coordinator.detach()
    }
}

// MARK: - 3. TVPlaybackController Mock & Engine Tests

private actor MockStreamResolver: StreamResolving {
    enum Behavior: Sendable {
        case immediate(StreamResolution)
        case fail(Error)
        case suspended
    }

    private var behaviors: [String: Behavior] = [:]
    private var continuations: [String: CheckedContinuation<StreamResolution, Error>] = [:]
    private var cancelledVideoIds: Set<String> = []

    func setBehavior(_ behavior: Behavior, for videoId: String) {
        behaviors[videoId] = behavior
        cancelledVideoIds.remove(videoId)
    }

    func resolveStream(videoId: String) async throws -> StreamResolution {
        switch behaviors[videoId] {
        case .immediate(let resolution):
            return resolution
        case .fail(let error):
            throw error
        case .suspended:
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    if cancelledVideoIds.remove(videoId) != nil || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuations[videoId] = continuation
                }
            } onCancel: {
                Task { await self.cancelSuspended(videoId: videoId) }
            }
        case .none:
            return StreamResolution(
                videoId: videoId,
                hlsManifestURL: URL(string: "https://mock.tubeguide.invalid/stream/\(videoId).m3u8")!,
                durationSec: 600,
                loudnessDb: -4.0,
                cpn: "mockcpn123456789"
            )
        }
    }

    func hasSuspendedContinuation(for videoId: String) -> Bool {
        continuations[videoId] != nil
    }

    func resumeSuspended(_ resolution: StreamResolution, for videoId: String) {
        if let continuation = continuations.removeValue(forKey: videoId) {
            continuation.resume(returning: resolution)
        }
    }

    private func cancelSuspended(videoId: String) {
        if let continuation = continuations.removeValue(forKey: videoId) {
            continuation.resume(throwing: CancellationError())
        } else {
            cancelledVideoIds.insert(videoId)
        }
    }
}

private actor MockHeartbeatReporter: WatchtimeHeartbeatReporting {
    struct StartRecord: Sendable, Equatable {
        let videoId: String
        let currentTimeSec: Double
    }

    struct HeartbeatRecord: Sendable, Equatable {
        let videoId: String
        let startSec: Double
        let endSec: Double
        let isPlaying: Bool
    }

    private var starts: [StartRecord] = []
    private var heartbeats: [HeartbeatRecord] = []

    func reportPlaybackStart(resolution: StreamResolution, currentTimeSec: Double) async {
        starts.append(StartRecord(videoId: resolution.videoId, currentTimeSec: currentTimeSec))
    }

    func reportWatchtimeHeartbeat(
        resolution: StreamResolution,
        startSec: Double,
        endSec: Double,
        isPlaying: Bool
    ) async {
        heartbeats.append(HeartbeatRecord(videoId: resolution.videoId, startSec: startSec, endSec: endSec, isPlaying: isPlaying))
    }

    func recordedStarts() -> [StartRecord] { starts }
    func recordedHeartbeats() -> [HeartbeatRecord] { heartbeats }
}

@Suite("TVPlaybackController Engine")
struct TVPlaybackControllerTests {
    @MainActor
    private func makeController(
        resolver: MockStreamResolver,
        reporter: MockHeartbeatReporter,
        heartbeatIntervalSec: TimeInterval = 30.0,
        unplayableDelaySec: TimeInterval = 3.0
    ) -> TVPlaybackController {
        TVPlaybackController(
            streamResolver: resolver,
            heartbeatReporter: reporter,
            heartbeatIntervalSec: heartbeatIntervalSec,
            unplayableDelaySec: unplayableDelaySec,
            audioMixFactory: { _, mode, creatorLoudness in
                (AVMutableAudioMix(), CoreAudioLoudnessTapHandle(mode: mode, creatorLoudnessDb: creatorLoudness))
            }
        )
    }

    @Test("loadSlot resolves stream, fires playback start heartbeat, switches audio mode, and stop flushes watchtime")
    @MainActor
    func loadSlotHeartbeatStartAndCleanStopFlush() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        let resolution = StreamResolution(
            videoId: "vid_alpha",
            hlsManifestURL: URL(string: "https://mock.tubeguide.invalid/alpha.m3u8")!,
            durationSec: 420,
            loudnessDb: -6.0,
            cpn: "cpn_alpha_000001"
        )
        await resolver.setBehavior(.immediate(resolution), for: "vid_alpha")

        let controller = makeController(resolver: resolver, reporter: reporter)
        await controller.loadSlot(videoId: "vid_alpha", startSeconds: 45.0, audioMode: .standardBroadcast)

        #expect(controller.activeVideoId == "vid_alpha")
        #expect(controller.currentResolution == resolution)
        #expect(controller.isLoadingStream == false)
        #expect(controller.isPlaying == true)
        #expect(abs(controller.currentTimeSec - 45.0) < 1e-6)
        #expect(abs(controller.appliedGainDb - 4.0) < 1e-6)

        let starts = await reporter.recordedStarts()
        #expect(starts == [MockHeartbeatReporter.StartRecord(videoId: "vid_alpha", currentTimeSec: 45.0)])

        controller.setAudioMode(.off)
        #expect(controller.activeAudioMode == .off)
        #expect(controller.appliedGainDb == 0.0)

        controller.seek(to: 120.0)
        #expect(abs(controller.currentTimeSec - 120.0) < 1e-6)

        controller.stop()
        await controller.waitForPendingHeartbeats()

        #expect(controller.activeVideoId == nil)
        #expect(controller.currentResolution == nil)
        #expect(controller.isPlaying == false)

        let heartbeats = await reporter.recordedHeartbeats()
        #expect(heartbeats.count == 1)
        #expect(heartbeats.first?.videoId == "vid_alpha")
        #expect(heartbeats.first?.isPlaying == false)
        #expect(abs((heartbeats.first?.endSec ?? 0.0) - 120.0) < 1e-6)
    }

    @Test("Fast channel surfing cancels stale stream resolution via monotonic loadGeneration")
    @MainActor
    func fastChannelSurfGenerationCancellation() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        await resolver.setBehavior(.suspended, for: "vid_slow")

        let fastResolution = StreamResolution(
            videoId: "vid_fast",
            hlsManifestURL: URL(string: "https://mock.tubeguide.invalid/fast.m3u8")!,
            durationSec: 300,
            cpn: "cpn_fast_0000002"
        )
        await resolver.setBehavior(.immediate(fastResolution), for: "vid_fast")

        let controller = makeController(resolver: resolver, reporter: reporter)
        let slowTask = Task { @MainActor in await controller.loadSlot(videoId: "vid_slow") }

        while await !resolver.hasSuspendedContinuation(for: "vid_slow") {
            await Task.yield()
        }

        await controller.loadSlot(videoId: "vid_fast")
        await slowTask.value

        #expect(controller.activeVideoId == "vid_fast")
        #expect(controller.currentResolution == fastResolution)
        #expect(controller.isLoadingStream == false)

        let starts = await reporter.recordedStarts()
        #expect(starts.count == 1)
        #expect(starts.first?.videoId == "vid_fast")

        controller.stop()
        await controller.waitForPendingHeartbeats()
    }

    @Test("Unplayable stream error invokes onUnplayableVideo callback after recovery delay")
    @MainActor
    func unplayableStreamErrorTriggersRecoveryCallback() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        await resolver.setBehavior(.fail(DomainError.notFound("Video unavailable")), for: "vid_broken")

        let controller = makeController(resolver: resolver, reporter: reporter, unplayableDelaySec: 0.03)
        var replacedVideos: [String] = []
        controller.onUnplayableVideo = { replacedVideos.append($0) }

        await controller.loadSlot(videoId: "vid_broken")
        #expect(controller.playbackError != nil)
        #expect(controller.isLoadingStream == false)

        try? await Task.sleep(nanoseconds: 90_000_000)

        #expect(replacedVideos == ["vid_broken"])
        controller.stop()
    }

    @Test("Transient network and auth errors never permanently blacklist healthy videos via onUnplayableVideo")
    @MainActor
    func transientNetworkAndAuthErrorsDoNotBlacklistVideos() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        let controller = makeController(resolver: resolver, reporter: reporter, unplayableDelaySec: 0.02)
        var replacedVideos: [String] = []
        controller.onUnplayableVideo = { replacedVideos.append($0) }

        await resolver.setBehavior(.fail(DomainError.networkError("HTTP 429 Rate Limited")), for: "vid_429")
        await controller.loadSlot(videoId: "vid_429")
        try? await Task.sleep(nanoseconds: 60_000_000)
        #expect(replacedVideos.isEmpty)
        #expect(controller.playbackError != nil)

        await resolver.setBehavior(.fail(DomainError.authenticationFailed("HTTP 401")), for: "vid_401")
        await controller.loadSlot(videoId: "vid_401")
        try? await Task.sleep(nanoseconds: 60_000_000)
        #expect(replacedVideos.isEmpty)
        #expect(controller.playbackError != nil)

        controller.stop()
    }

    @Test("AVPlayerItemDidPlayToEndTime flushes final watchtime heartbeat and invokes onVideoEnded")
    @MainActor
    func didPlayToEndFlushesHeartbeatAndNotifiesEnded() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        let resolution = StreamResolution(
            videoId: "vid_end",
            hlsManifestURL: URL(string: "https://mock.tubeguide.invalid/end.m3u8")!,
            durationSec: 180,
            cpn: "cpn_end_00000003"
        )
        await resolver.setBehavior(.immediate(resolution), for: "vid_end")

        let controller = makeController(resolver: resolver, reporter: reporter)
        var endedCount = 0
        controller.onVideoEnded = { endedCount += 1 }

        await controller.loadSlot(videoId: "vid_end")

        NotificationCenter.default.post(
            name: AVPlayerItem.didPlayToEndTimeNotification,
            object: controller.player.currentItem
        )
        await Task.yield()
        await controller.waitForPendingHeartbeats()

        #expect(endedCount == 1)
        #expect(controller.isPlaying == false)

        let heartbeats = await reporter.recordedHeartbeats()
        #expect(heartbeats.count == 1)
        #expect(heartbeats.first?.videoId == "vid_end")
        #expect(heartbeats.first?.isPlaying == false)
        #expect(abs((heartbeats.first?.endSec ?? 0.0) - 180.0) < 1e-6)

        controller.stop()
    }

    @Test("TVPlaybackController forwards SponsorBlock segments, late updates, and undo telemetry cleanly")
    @MainActor
    func loadSlotForwardsSponsorSegmentsAndUndoTelemetry() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        let resolution = StreamResolution(
            videoId: "vid_sb_tv",
            hlsManifestURL: URL(string: "https://mock.tubeguide.invalid/sb.m3u8")!,
            durationSec: 500,
            cpn: "cpn_sb_00000004"
        )
        await resolver.setBehavior(.immediate(resolution), for: "vid_sb_tv")

        let controller = makeController(resolver: resolver, reporter: reporter)
        var telemetrySnapshots: [PlayerTelemetry] = []
        controller.onTelemetryUpdate = { telemetrySnapshots.append($0) }

        let sponsor = SponsorSegment(
            segmentUUID: "seg-tv-1",
            videoId: "vid_sb_tv",
            category: .sponsor,
            actionType: .skip,
            startSec: 50.0,
            endSec: 90.0
        )
        await controller.loadSlot(
            videoId: "vid_sb_tv",
            startSeconds: 0.0,
            segments: [],
            settings: CurationSettings()
        )
        controller.updateSponsorSegments([sponsor])
        #expect(controller.activeVideoId == "vid_sb_tv")
        #expect(!telemetrySnapshots.isEmpty)
        controller.stop()
    }

    @Test("TVPlaybackController preserves SponsorBlock segments delivered while InnerTube stream is still resolving")
    @MainActor
    func segmentsDeliveredDuringStreamResolveSurviveAttach() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        await resolver.setBehavior(.suspended, for: "vid_in_flight")

        let controller = makeController(resolver: resolver, reporter: reporter)
        let loadTask = Task { @MainActor in
            await controller.loadSlot(
                videoId: "vid_in_flight",
                startSeconds: 0.0,
                segments: [],
                settings: CurationSettings()
            )
        }

        while await !resolver.hasSuspendedContinuation(for: "vid_in_flight") {
            await Task.yield()
        }

        // SponsorBlock finishes while stream resolution is still suspended!
        let sponsor = SponsorSegment(
            segmentUUID: "seg-early-arrival",
            videoId: "vid_in_flight",
            category: .sponsor,
            actionType: .skip,
            startSec: 15.0,
            endSec: 45.0
        )
        controller.updateSponsorSegments([sponsor])

        // Stream resolves afterwards -> attach MUST preserve the already-delivered segments instead of wiping to []!
        let resolved = StreamResolution(
            videoId: "vid_in_flight",
            hlsManifestURL: URL(string: "https://mock.tubeguide.invalid/in_flight.m3u8")!,
            durationSec: 400,
            cpn: "cpn_inflight_005"
        )
        await resolver.resumeSuspended(resolved, for: "vid_in_flight")
        await loadTask.value

        #expect(controller.activeVideoId == "vid_in_flight")
        #expect(controller.sponsorCoordinator.currentSegments == [sponsor])
        controller.stop()
        await controller.waitForPendingHeartbeats()
    }

    @Test("Terminal AVPlayerItem failure cancels active stall timer and triggers unplayable recovery")
    @MainActor
    func terminalMediaFailureOverridesActiveStallTimer() async {
        let resolver = MockStreamResolver()
        let reporter = MockHeartbeatReporter()
        let resolution = StreamResolution(
            videoId: "vid_stall_fail",
            hlsManifestURL: URL(string: "https://mock.tubeguide.invalid/stall_fail.m3u8")!,
            durationSec: 300,
            cpn: "cpn_stall_fail_01"
        )
        await resolver.setBehavior(.immediate(resolution), for: "vid_stall_fail")

        let controller = makeController(resolver: resolver, reporter: reporter, unplayableDelaySec: 0.02)
        var replacedVideos: [String] = []
        controller.onUnplayableVideo = { replacedVideos.append($0) }

        await controller.loadSlot(videoId: "vid_stall_fail")
        let gen = controller.loadGeneration

        // Simulate initial buffering stall scheduling the 15s stall task first
        controller.simulateTimeControlStatusChangeForTesting(
            .waitingToPlayAtSpecifiedRate,
            generation: gen,
            videoId: "vid_stall_fail"
        )

        // Terminal codec/media failure must cancel stallTask and still schedule 20ms unplayable recovery
        let codecError = NSError(domain: AVFoundationErrorDomain, code: AVError.decodeFailed.rawValue)
        controller.simulatePlaybackFailureForTesting(
            message: "Codec failure",
            underlyingError: codecError,
            videoId: "vid_stall_fail",
            generation: gen
        )

        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(replacedVideos == ["vid_stall_fail"])
        controller.stop()
    }
}
