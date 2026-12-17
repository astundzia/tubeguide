import Foundation
import Testing
import TubeGuideAudioDSP
import TubeGuideDomain

@Suite("LoudnessEnvelopeProcessor DSP Math")
struct LoudnessEnvelopeProcessorTests {
    private let processor = LoudnessEnvelopeProcessor()

    // MARK: - Stage 1 Pre-Gain Tests

    @Test("Pre-gain boosts quiet -24 LUFS video toward target in Standard and Night modes")
    func preGainQuietVideo() {
        let standardGain = processor.initialPreGainDb(contentLoudnessDb: -24.0, mode: .standardBroadcast)
        #expect(abs(standardGain - 8.0) < 1e-9)

        let nightGain = processor.initialPreGainDb(contentLoudnessDb: -24.0, mode: .lateNightBoost)
        #expect(abs(nightGain - 10.0) < 1e-9)
    }

    @Test("Pre-gain attenuates loud -6 LUFS video across all active modes")
    func preGainLoudVideo() {
        let standardGain = processor.initialPreGainDb(contentLoudnessDb: -6.0, mode: .standardBroadcast)
        #expect(abs(standardGain - (-10.0)) < 1e-9)

        let nightGain = processor.initialPreGainDb(contentLoudnessDb: -6.0, mode: .lateNightBoost)
        #expect(abs(nightGain - (-8.0)) < 1e-9)

        let attenuateOnlyGain = processor.initialPreGainDb(contentLoudnessDb: -6.0, mode: .attenuateOnly)
        #expect(abs(attenuateOnlyGain - (-10.0)) < 1e-9)
    }

    @Test("Pre-gain clamps extreme values to [-18, +12] dB")
    func preGainExtremeClamping() {
        let veryQuiet = processor.initialPreGainDb(contentLoudnessDb: -42.0, mode: .standardBroadcast)
        #expect(abs(veryQuiet - 12.0) < 1e-9)

        let veryLoud = processor.initialPreGainDb(contentLoudnessDb: 6.0, mode: .standardBroadcast)
        #expect(abs(veryLoud - (-18.0)) < 1e-9)

        let veryLoudAttenuate = processor.initialPreGainDb(contentLoudnessDb: 6.0, mode: .attenuateOnly)
        #expect(abs(veryLoudAttenuate - (-18.0)) < 1e-9)
    }

    @Test("Pre-gain returns 0 dB for missing telemetry, non-finite inputs, .off mode, and quiet .attenuateOnly")
    func preGainEdgeCases() {
        #expect(processor.initialPreGainDb(contentLoudnessDb: nil, mode: .standardBroadcast) == 0.0)
        #expect(processor.initialPreGainDb(contentLoudnessDb: .nan, mode: .standardBroadcast) == 0.0)
        #expect(processor.initialPreGainDb(contentLoudnessDb: .infinity, mode: .standardBroadcast) == 0.0)

        #expect(processor.initialPreGainDb(contentLoudnessDb: -24.0, mode: .off) == 0.0)
        #expect(processor.initialPreGainDb(contentLoudnessDb: -6.0, mode: .off) == 0.0)

        // Attenuate-only MUST NEVER boost quiet content
        let quietAttenuate = processor.initialPreGainDb(contentLoudnessDb: -24.0, mode: .attenuateOnly)
        #expect(quietAttenuate == 0.0)
        #expect(quietAttenuate <= 0.0)
    }

    @Test("YouTube relative loudness offset converts accurately relative to -14 LUFS")
    func youtubeRelativeLoudnessConversion() {
        #expect(abs(processor.contentLoudnessLUFS(fromYouTubeRelativeDb: -10.0) - (-24.0)) < 1e-9)
        #expect(abs(processor.contentLoudnessLUFS(fromYouTubeRelativeDb: 8.0) - (-6.0)) < 1e-9)
        #expect(abs(processor.contentLoudnessLUFS(fromYouTubeRelativeDb: 0.0) - (-14.0)) < 1e-9)
    }

    // MARK: - Stage 2 AGC Step Math Tests

    @Test("AGC noise gate freezes upward gain below -50 dBFS so silence never boosts hiss")
    func agcNoiseGateFreezesUpwardGain() {
        let fromZero = processor.stepAGC(
            currentGainDb: 0.0,
            momentaryRmsDbfs: -60.0,
            shortTermRmsDbfs: -60.0,
            deltaTimeSec: 2.0,
            mode: .standardBroadcast
        )
        #expect(fromZero == 0.0)

        // Existing boost held flat during silent pause
        let heldDuringPause = processor.stepAGC(
            currentGainDb: 5.5,
            momentaryRmsDbfs: -52.0,
            shortTermRmsDbfs: -55.0,
            deltaTimeSec: 5.0,
            mode: .standardBroadcast
        )
        #expect(abs(heldDuringPause - 5.5) < 1e-9)

        // Brief momentary silence while short-term still holds quiet speech also freezes upward boost
        let pauseAfterQuietSpeech = processor.stepAGC(
            currentGainDb: 4.0,
            momentaryRmsDbfs: -55.0,
            shortTermRmsDbfs: -30.0,
            deltaTimeSec: 1.0,
            mode: .standardBroadcast
        )
        #expect(abs(pauseAfterQuietSpeech - 4.0) < 1e-9)
    }

    @Test("AGC caps upward makeup gain at +12 dB ceiling on very quiet -40 dBFS audio")
    func agcCapsAtPlus12DbCeiling() {
        var gain = 0.0
        for _ in 0..<40 {
            gain = processor.stepAGC(
                currentGainDb: gain,
                momentaryRmsDbfs: -40.0,
                shortTermRmsDbfs: -40.0,
                deltaTimeSec: 0.5,
                mode: .standardBroadcast
            )
            #expect(gain <= ConfigConstants.audioNormMaxMakeupGainDb + 1e-9)
        }
        #expect(abs(gain - 12.0) < 1e-9)
    }

    @Test("AGC limits upward and downward slew rate to 1.5 dB/sec")
    func agcSlewRateLimiting() {
        // Upward slew over 1 second: 0 -> +1.5 dB (even though target is +12 dB)
        let upOneSec = processor.stepAGC(
            currentGainDb: 0.0,
            momentaryRmsDbfs: -36.0,
            shortTermRmsDbfs: -36.0,
            deltaTimeSec: 1.0,
            mode: .standardBroadcast
        )
        #expect(abs(upOneSec - 1.5) < 1e-9)

        // Upward slew over 0.2 seconds: 0 -> +0.3 dB
        let up200ms = processor.stepAGC(
            currentGainDb: 0.0,
            momentaryRmsDbfs: -36.0,
            shortTermRmsDbfs: -36.0,
            deltaTimeSec: 0.2,
            mode: .standardBroadcast
        )
        #expect(abs(up200ms - 0.3) < 1e-9)

        // Downward slew over 1 second on loud -4 dBFS burst: 0 -> -1.5 dB
        let downOneSec = processor.stepAGC(
            currentGainDb: 0.0,
            momentaryRmsDbfs: -4.0,
            shortTermRmsDbfs: -4.0,
            deltaTimeSec: 1.0,
            mode: .standardBroadcast
        )
        #expect(abs(downOneSec - (-1.5)) < 1e-9)

        // Exact convergence without overshoot when delta < maxStep
        let exactSettle = processor.stepAGC(
            currentGainDb: 3.6,
            momentaryRmsDbfs: -20.0,
            shortTermRmsDbfs: -20.0,
            deltaTimeSec: 1.0,
            mode: .standardBroadcast
        )
        #expect(abs(exactSettle - 4.0) < 1e-9)
    }

    @Test("Late Night Boost targets -14 LUFS (+2 dB louder than Standard Broadcast)")
    func agcLateNightBoostTarget() {
        var standardGain = 0.0
        var nightGain = 0.0

        for _ in 0..<20 {
            standardGain = processor.stepAGC(
                currentGainDb: standardGain,
                momentaryRmsDbfs: -22.0,
                shortTermRmsDbfs: -22.0,
                deltaTimeSec: 0.5,
                mode: .standardBroadcast
            )
            nightGain = processor.stepAGC(
                currentGainDb: nightGain,
                momentaryRmsDbfs: -22.0,
                shortTermRmsDbfs: -22.0,
                deltaTimeSec: 0.5,
                mode: .lateNightBoost
            )
        }

        #expect(abs(standardGain - 6.0) < 1e-9)
        #expect(abs(nightGain - 8.0) < 1e-9)
        #expect(abs((nightGain - standardGain) - 2.0) < 1e-9)
    }

    @Test("Attenuate Only never boosts quiet audio but attenuates loud audio smoothly")
    func agcAttenuateOnlyMode() {
        let quietGain = processor.stepAGC(
            currentGainDb: 0.0,
            momentaryRmsDbfs: -30.0,
            shortTermRmsDbfs: -30.0,
            deltaTimeSec: 2.0,
            mode: .attenuateOnly
        )
        #expect(quietGain == 0.0)

        let loudStep = processor.stepAGC(
            currentGainDb: 0.0,
            momentaryRmsDbfs: -6.0,
            shortTermRmsDbfs: -6.0,
            deltaTimeSec: 2.0,
            mode: .attenuateOnly
        )
        #expect(abs(loudStep - (-3.0)) < 1e-9)

        // Switching from positive boost into .attenuateOnly immediately enforces <= 0 dB invariant
        let clampedAfterModeSwitch = processor.stepAGC(
            currentGainDb: 6.0,
            momentaryRmsDbfs: -60.0,
            shortTermRmsDbfs: -60.0,
            deltaTimeSec: 0.5,
            mode: .attenuateOnly
        )
        #expect(clampedAfterModeSwitch <= 0.0)
    }

    @Test("Off mode immediately bypasses to 0 dB")
    func agcOffModeBypasses() {
        let gain = processor.stepAGC(
            currentGainDb: 7.5,
            momentaryRmsDbfs: -28.0,
            shortTermRmsDbfs: -28.0,
            deltaTimeSec: 0.1,
            mode: .off
        )
        #expect(gain == 0.0)
    }

    @Test("Sudden momentary loud surge pulls gain downward immediately despite quiet short-term history")
    func agcReactsToMomentarySurge() {
        let next = processor.stepAGC(
            currentGainDb: 4.0,
            momentaryRmsDbfs: -6.0,
            shortTermRmsDbfs: -24.0,
            deltaTimeSec: 1.0,
            mode: .standardBroadcast
        )
        #expect(abs(next - 2.5) < 1e-9)
    }

    // MARK: - RMS dBFS Math Tests

    @Test("rmsDbfs computes exact dBFS for full-scale sine, scaled sine, square wave, and silence")
    func rmsDbfsSineAndSilenceBuffers() {
        let sampleRate = 48_000.0
        let sampleCount = 4_800 // exact integer cycles of 1 kHz (100 cycles)
        let fullScaleSine = (0..<sampleCount).map { idx -> Float in
            Float(sin(2.0 * .pi * 1000.0 * Double(idx) / sampleRate))
        }
        let fullScaleSineDbfs = processor.rmsDbfs(samples: fullScaleSine)
        // Theoretical RMS of full-scale sine is 1/sqrt(2) -> -3.0103 dBFS
        #expect(abs(fullScaleSineDbfs - (-3.0103)) < 0.01)

        // -20 dB scaled sine -> -23.0103 dBFS
        let quietScale = Float(processor.dbToLinear(-20.0))
        let quietSine = fullScaleSine.map { $0 * quietScale }
        let quietSineDbfs = processor.rmsDbfs(samples: quietSine)
        #expect(abs(quietSineDbfs - (-23.0103)) < 0.01)

        // Full-scale +/-1 square wave -> 0.0 dBFS
        let squareWave: [Float] = (0..<512).map { $0.isMultiple(of: 2) ? 1.0 : -1.0 }
        #expect(abs(processor.rmsDbfs(samples: squareWave) - 0.0) < 1e-6)

        // Silence buffer and empty buffer sit well below -50 dBFS noise gate
        let silence = [Float](repeating: 0.0, count: 2048)
        let silenceDbfs = processor.rmsDbfs(samples: silence)
        #expect(silenceDbfs.isFinite)
        #expect(silenceDbfs < ConfigConstants.audioNormNoiseGateDbfs)
        #expect(silenceDbfs == LoudnessEnvelopeProcessor.silenceFloorDbfs)
        #expect(processor.rmsDbfs(samples: []) == LoudnessEnvelopeProcessor.silenceFloorDbfs)
    }

    @Test("RollingLoudnessTracker converges on -16 LUFS from quiet sine blocks and freezes on silence")
    func rollingTrackerEndToEndSimulation() {
        let sampleRate = 48_000.0
        let blockSize = 4_800 // 100ms per block
        // Peak amplitude giving RMS = -24 dBFS (amplitude = sqrt(2) * 10^(-24/20))
        let amp = Float(sqrt(2.0) * processor.dbToLinear(-24.0))
        let quietBlock = (0..<blockSize).map { idx -> Float in
            amp * Float(sin(2.0 * .pi * 440.0 * Double(idx) / sampleRate))
        }
        let silenceBlock = [Float](repeating: 0.0, count: blockSize)

        var tracker = RollingLoudnessTracker(mode: .standardBroadcast)
        // Run 8 seconds of -24 dBFS audio (80 blocks * 100ms) -> target +8 dB gain
        for _ in 0..<80 {
            tracker.processBlock(samples: quietBlock, sampleRate: sampleRate)
        }
        #expect(abs(tracker.currentGainDb - 8.0) < 0.25)
        #expect(abs(tracker.estimatedLUFS - (-16.0)) < 0.25)

        // Flush the 400ms momentary window with silence (4 blocks * 100ms) so the noise gate engages
        for _ in 0..<4 {
            tracker.processBlock(samples: silenceBlock, sampleRate: sampleRate)
        }
        #expect(tracker.momentaryRmsDbfs < ConfigConstants.audioNormNoiseGateDbfs)
        let gainOnceGated = tracker.currentGainDb

        // Feed 5 more seconds of silence (7.5 dB of slew budget): noise gate must keep gain completely frozen
        for _ in 0..<50 {
            tracker.processBlock(samples: silenceBlock, sampleRate: sampleRate)
        }
        #expect(abs(tracker.currentGainDb - gainOnceGated) < 1e-9)
        #expect(tracker.currentGainDb < ConfigConstants.audioNormMaxMakeupGainDb)
    }
}
