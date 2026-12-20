#if os(macOS)
import CoreAudio
import Foundation
import JavaScriptCore
import Testing
@testable import TubeGuideAudioDSP
@testable import TubeGuideDomain

@Suite("MacStudioAudioProcessor & Native CoreAudio DSP")
struct MacStudioAudioProcessorTests {

    private func makeSine(frequencyHz: Double, amplitude: Float, frames: Int, sampleRate: Double = 48_000.0) -> [Float] {
        (0..<frames).map { i in
            amplitude * Float(sin(2.0 * Double.pi * frequencyHz * Double(i) / sampleRate))
        }
    }

    private func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let sumSq = samples.reduce(0.0) { acc, s in acc + Double(s) * Double(s) }
        return sqrt(sumSq / Double(samples.count))
    }

    @Test("All Apple Audio Units (AUSoundIsolation, AUNBandEQ, AUDynamicsProcessor, AUPeakLimiter) load on macOS")
    func appleAudioUnitsInstantiateCleanly() {
        let processor = MacStudioAudioProcessor(sampleRate: 48_000.0)
        #if arch(arm64)
        #expect(processor.isSoundIsolationAvailable == true)
        #endif
        #expect(processor.isSpeechEQAvailable == true)
        #expect(processor.isDynamicsAvailable == true)
        #expect(processor.isPeakLimiterAvailable == true)
    }

    @Test("Master volume slider scales output cleanly and mute silences output")
    func volumeAndMuteControl() {
        let processor = MacStudioAudioProcessor(sampleRate: 48_000.0)
        processor.setAudioMode(.off)
        processor.setSpeechEnhancementMode(.off)
        processor.setMuted(false)

        let input = makeSine(frequencyHz: 1_000.0, amplitude: 0.4, frames: 4_800)

        // Warm up at 100% volume
        processor.setVolume(1.0)
        _ = processor.processBuffers(left: input, right: input)
        let fullOut = processor.processBuffers(left: input, right: input)
        let fullRMS = rms(fullOut.left)
        #expect(fullRMS > 0.25)

        // Drop to 25% volume -> ~-12 dB attenuation
        processor.setVolume(0.25)
        _ = processor.processBuffers(left: input, right: input)
        let quarterOut = processor.processBuffers(left: input, right: input)
        let quarterRMS = rms(quarterOut.left)
        let ratio = quarterRMS / max(1e-9, fullRMS)
        #expect(ratio > 0.20 && ratio < 0.30)

        // Mute -> silence
        processor.setMuted(true)
        _ = processor.processBuffers(left: input, right: input)
        let mutedOut = processor.processBuffers(left: input, right: input)
        #expect(rms(mutedOut.left) < 0.001)
    }

    @Test("Standard Broadcast normalization boosts quiet audio and brickwall limiter prevents clipping")
    func normalizationBoostAndBrickwallSafety() {
        let processor = MacStudioAudioProcessor(sampleRate: 48_000.0)
        processor.setAudioMode(.standardBroadcast)
        processor.setSpeechEnhancementMode(.off)
        processor.setVolume(1.0)
        processor.setMuted(false)

        // Quiet -32 dBFS signal (~0.035 amplitude): run 3 seconds in 100ms chunks so 1.5 dB/s AGC ramps up
        let quietChunk = makeSine(frequencyHz: 440.0, amplitude: 0.035, frames: 4_800)
        var lastQuietOut: [Float] = []
        for _ in 0..<35 {
            lastQuietOut = processor.processBuffers(left: quietChunk, right: quietChunk).left
        }
        let quietInputRMS = rms(quietChunk)
        let quietOutputRMS = rms(lastQuietOut)
        let telemetry = processor.currentTelemetry()

        #expect(telemetry.hasReceivedSignal == true)
        #expect(telemetry.telemetry.gainDb > 2.0)
        #expect(quietOutputRMS > quietInputRMS * 1.4)

        // Sudden loud burst (0.98 peak) while gain is boosted must stay safely under -1.0 dBFS ceiling (~0.892)
        let loudBurst = makeSine(frequencyHz: 1_000.0, amplitude: 0.98, frames: 4_800)
        let limitedOut = processor.processBuffers(left: loudBurst, right: loudBurst)
        let maxPeak = limitedOut.left.map { abs($0) }.max() ?? 0
        #expect(limitedOut.left.allSatisfy { $0.isFinite })
        #expect(maxPeak <= 0.90)
    }

    @Test("Dialogue Clarity & Voice Clean modes process noisy speech-band audio with finite non-clipping output")
    func speechEnhancementModesRenderCleanly() {
        let processor = MacStudioAudioProcessor(sampleRate: 48_000.0)
        processor.setAudioMode(.standardBroadcast)
        processor.setVolume(1.0)
        processor.setMuted(false)

        // Build a synthetic speech-like harmonic + low HVAC rumble (55 Hz) test buffer
        let frames = 4_800
        let sampleRate = 48_000.0
        let composite: [Float] = (0..<frames).map { i in
            let t = Double(i) / sampleRate
            let rumble = 0.15 * sin(2.0 * Double.pi * 55.0 * t)
            let fundamental = 0.08 * sin(2.0 * Double.pi * 180.0 * t)
            let formant1 = 0.06 * sin(2.0 * Double.pi * 700.0 * t)
            let formant2 = 0.05 * sin(2.0 * Double.pi * 2_400.0 * t)
            return Float(rumble + fundamental + formant1 + formant2)
        }

        for mode in [SpeechEnhancementMode.voiceIsolation, .dialogueClarity] {
            processor.setSpeechEnhancementMode(mode)
            var outL: [Float] = []
            for _ in 0..<8 {
                outL = processor.processBuffers(left: composite, right: composite).left
            }
            #expect(outL.count == frames)
            #expect(outL.allSatisfy { $0.isFinite })
            let maxPeak = outL.map { abs($0) }.max() ?? 0
            #expect(maxPeak <= 0.90)
        }
    }

    @Test("WebAudioDSPProvider parses YouTube's DRC cont.-16.9dB stats format and exposes contentLoudnessDb")
    func parsesYouTubeDRCStatsFormat() throws {
        let provider = WebAudioDSPProvider()
        let script = provider.makeInjectionJavaScript(mode: .off)
        let ctx = try #require(JSContext())
        ctx.evaluateScript("""
            var window = this;
            var document = {
              getElementById: function(id) {
                if (id === 'movie_player') {
                  return {
                    getVideoData: function() { return { video_id: 'drcTest123' }; },
                    getStatsForNerds: function() { return { volume: '100%/100% DRC (cont.-16.9dB tgt.-14.0dB)' }; }
                  };
                }
                return null;
              },
              querySelector: function() { return null; },
              addEventListener: function() {}
            };
        """)
        ctx.evaluateScript(script)
        ctx.evaluateScript("window.__tubeguideAudio.pollYouTubeTelemetry();")
        let contentDb = ctx.evaluateScript("window.__tubeguideAudio.getContentLoudnessDb()")?.toDouble()
        let telDb = ctx.evaluateScript("window.__tubeguideAudio.getTelemetry().contentLoudnessDb")?.toDouble()
        #expect(contentDb != nil)
        #expect(abs((contentDb ?? 0) - (-30.9)) < 0.05)
        #expect(abs((telDb ?? 0) - (-30.9)) < 0.05)
    }

    @Test("Full neural DSP chain processes 44.1 kHz DAC sample rate with finite audible non-clipping audio")
    func processes44100HzUSBOutputCleanly() {
        let processor = MacStudioAudioProcessor(sampleRate: 44_100.0, tapInputBufferOffset: 1)
        #if arch(arm64)
        #expect(processor.isSoundIsolationAvailable == true)
        #endif
        #expect(processor.isSpeechEQAvailable == true)
        #expect(processor.isDynamicsAvailable == true)
        #expect(processor.isPeakLimiterAvailable == true)

        processor.setAudioMode(.standardBroadcast)
        processor.setSpeechEnhancementMode(.dialogueClarity)
        processor.setVolume(1.0)
        processor.setMuted(false)

        let frames = 4_410
        let sampleRate = 44_100.0
        let input: [Float] = (0..<frames).map { i in
            let t = Double(i) / sampleRate
            let speech = 0.08 * sin(2.0 * Double.pi * 900.0 * t)
            let hum = 0.04 * sin(2.0 * Double.pi * 60.0 * t)
            return Float(speech + hum)
        }

        var lastOut = (left: [Float](), right: [Float]())
        for _ in 0..<8 {
            lastOut = processor.processBuffers(left: input, right: input)
        }

        let maxPeak = lastOut.left.map { abs($0) }.max() ?? 0
        #expect(lastOut.left.count == frames)
        #expect(lastOut.left.allSatisfy { $0.isFinite })
        #expect(lastOut.right.allSatisfy { $0.isFinite })
        #expect(maxPeak > 0.001)
        #expect(maxPeak <= 0.95)
    }

    @Test("filterWebKitAudioProcesses strictly excludes ownerPID even when responsiblePID == ownerPID")
    func processFilterExcludesOwnerPIDAndNonWebKit() {
        let ownerPID: pid_t = 6330
        let candidates = [
            // TubeGuide itself — MUST NEVER be tapped/muted even though resp == ownerPID!
            AudioProcessCandidate(objectID: 100, pid: ownerPID, responsiblePID: ownerPID, bundleID: "com.astundzia.tubeguide", isRunningOutput: true),
            // TubeGuide's WebKit GPU helper — MUST be matched!
            AudioProcessCandidate(objectID: 101, pid: 6336, responsiblePID: ownerPID, bundleID: "com.apple.WebKit.GPU", isRunningOutput: true),
            // TubeGuide's WebKit Networking helper — MUST NOT be matched!
            AudioProcessCandidate(objectID: 102, pid: 6335, responsiblePID: ownerPID, bundleID: "com.apple.WebKit.Networking", isRunningOutput: false),
            // Safari's WebKit GPU helper (different responsiblePID) — MUST NOT be matched!
            AudioProcessCandidate(objectID: 103, pid: 9001, responsiblePID: 9000, bundleID: "com.apple.WebKit.GPU", isRunningOutput: true)
        ]

        let matched = MacAudioProcessTapEngine.filterWebKitAudioProcesses(
            candidates: candidates,
            ownerPID: ownerPID,
            ownerResponsiblePID: ownerPID
        )
        #expect(matched.map(\.objectID) == [101])
        #expect(!matched.contains { $0.pid == ownerPID })
    }

    @Test("processAudioBufferLists handles interleaved stereo, mic-buffer offset skipping, out-of-range offset, and truncated byte size")
    func audioBufferListFormatsAndBoundsSafety() {
        let frames = 256
        let proc = MacStudioAudioProcessor(
            sampleRate: 44_100.0,
            tapInputBufferOffset: 1,
            initialAudioMode: .off,
            initialSpeechMode: .off,
            initialVolume: 1.0,
            initialMuted: false,
            initialOutputEnabled: true
        )

        // Input ABL has 2 buffers:
        // [0] = live hardware mic with loud 0.9 DC (MUST be skipped!)
        // [1] = interleaved stereo tap with 0.25 Left, -0.25 Right
        var micBuf = [Float](repeating: 0.9, count: frames)
        var tapInterleaved = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            tapInterleaved[i * 2] = 0.25
            tapInterleaved[i * 2 + 1] = -0.25
        }
        var outMain = [Float](repeating: 0.77, count: frames * 2)
        var outExtra = [Float](repeating: 0.88, count: frames * 2)

        let inABL = AudioBufferList.allocate(maximumBuffers: 2)
        let outABL = AudioBufferList.allocate(maximumBuffers: 2)
        defer {
            free(inABL.unsafeMutablePointer)
            free(outABL.unsafeMutablePointer)
        }

        micBuf.withUnsafeMutableBufferPointer { micPtr in
            tapInterleaved.withUnsafeMutableBufferPointer { tapPtr in
                outMain.withUnsafeMutableBufferPointer { out0Ptr in
                    outExtra.withUnsafeMutableBufferPointer { out1Ptr in
                        inABL[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: UnsafeMutableRawPointer(micPtr.baseAddress))
                        inABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: UnsafeMutableRawPointer(tapPtr.baseAddress))
                        outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: UnsafeMutableRawPointer(out0Ptr.baseAddress))
                        outABL[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: UnsafeMutableRawPointer(out1Ptr.baseAddress))

                        proc.processAudioBufferLists(inputList: inABL.unsafePointer, outputList: outABL.unsafeMutablePointer)
                    }
                }
            }
        }

        // Output buffer 0 must carry the tap (+0.25 / -0.25), NOT the mic (0.9), and buffer 1 must be zeroed!
        #expect(abs(outMain[0] - 0.25) < 0.01)
        #expect(abs(outMain[1] - (-0.25)) < 0.01)
        #expect(outExtra.allSatisfy { $0 == 0.0 })

        // Out-of-range offset (only 1 input buffer when tapInputBufferOffset == 1) MUST output silence (NEVER wrap to mic buffer 0!)
        let smallInABL = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(smallInABL.unsafeMutablePointer) }
        micBuf.withUnsafeMutableBufferPointer { micPtr in
            outMain.withUnsafeMutableBufferPointer { out0Ptr in
                smallInABL[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: UnsafeMutableRawPointer(micPtr.baseAddress))
                outABL[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: UnsafeMutableRawPointer(out0Ptr.baseAddress))
                proc.processAudioBufferLists(inputList: smallInABL.unsafePointer, outputList: outABL.unsafeMutablePointer)
            }
        }
        #expect(outMain.allSatisfy { $0 == 0.0 })
    }

    @Test("NaN/Inf inputs are sanitized before AUSoundIsolation, startup muted has zero blast, and Late Night Boost exceeds Standard Broadcast")
    func nanSanitizationZeroBlastAndLoudnessOrdering() {
        // 1. Muted/probe startup has exact 0.0 output on sample 0 while still detecting real input signal
        let probeProc = MacStudioAudioProcessor(
            sampleRate: 48_000.0,
            initialAudioMode: .standardBroadcast,
            initialSpeechMode: .dialogueClarity,
            initialVolume: 0.8,
            initialMuted: false,
            initialOutputEnabled: false
        )
        let tone = makeSine(frequencyHz: 800.0, amplitude: 0.15, frames: 512)
        for _ in 0..<6 {
            let out = probeProc.processBuffers(left: tone, right: tone)
            #expect(out.left.allSatisfy { $0 == 0.0 })
        }
        let snap = probeProc.currentMeasuredSnapshot()
        #expect(snap.hasReceivedSignal == true)
        #expect(snap.consecutiveAudibleInputBlocks >= 5)

        // 2. NaN & +Inf injection does not black out AUSoundIsolation or wedge processor
        probeProc.setOutputEnabled(true)
        var dirty = tone
        dirty[10] = .nan
        dirty[20] = .infinity
        dirty[30] = -.infinity
        let afterDirty = probeProc.processBuffers(left: dirty, right: dirty)
        #expect(afterDirty.left.allSatisfy { $0.isFinite })
        var cleanAfter: [Float] = []
        for _ in 0..<12 {
            cleanAfter = probeProc.processBuffers(left: tone, right: tone).left
        }
        #expect(cleanAfter.allSatisfy { $0.isFinite })
        #expect(rms(cleanAfter) > 0.01)

        // 3. Late Night Boost (-14 LUFS) renders louder than Standard Broadcast (-16 LUFS) on speech-like audio
        // Input at -20 dBFS sits above AUDynamicsProcessor's -28 dB threshold and settles within 8s at 1.5 dB/sec slew.
        let stdProc = MacStudioAudioProcessor(sampleRate: 48_000.0, initialAudioMode: .standardBroadcast, initialSpeechMode: .off)
        let nightProc = MacStudioAudioProcessor(sampleRate: 48_000.0, initialAudioMode: .lateNightBoost, initialSpeechMode: .off)
        let speechChunk = makeSine(frequencyHz: 440.0, amplitude: 0.14, frames: 4_800)
        var stdOut: [Float] = []
        var nightOut: [Float] = []
        for _ in 0..<85 {
            stdOut = stdProc.processBuffers(left: speechChunk, right: speechChunk).left
            nightOut = nightProc.processBuffers(left: speechChunk, right: speechChunk).left
        }
        #expect(rms(nightOut) > rms(stdOut) * 1.15)
    }

    @Test("maxBoostDb strictly caps upward normalization gain to prevent vocal over-amplification")
    func maxBoostCapLimitsUpwardGain() {
        let proc = MacStudioAudioProcessor(
            sampleRate: 48_000.0,
            initialAudioMode: .standardBroadcast,
            initialSpeechMode: .off,
            initialMaxBoostDb: 4.0
        )
        proc.setContentLoudnessDb(-32.0)
        let veryQuiet = makeSine(frequencyHz: 440.0, amplitude: 0.02, frames: 4_800)
        for _ in 0..<80 {
            _ = proc.processBuffers(left: veryQuiet, right: veryQuiet)
        }
        let telemetry = proc.currentTelemetry().telemetry
        #expect(telemetry.gainDb <= 4.05)
        #expect(telemetry.gainDb >= 3.0)
    }

    @Test("Wait-free IOProcControlBox safely coordinates teardown ownership with in-flight RT callbacks")
    func waitFreeIOProcControlBoxLifecycle() {
        let proc = MacStudioAudioProcessor(sampleRate: 48_000.0, initialAudioMode: .off, initialSpeechMode: .off)

        // Case 1: Idle teardown with ioProcDestroyed == true -> teardown owns release immediately.
        let box1 = IOProcControlBox(processor: proc)
        #expect(box1.enterIOProc() == true)
        #expect(box1.inFlightCount() == 1)
        #expect(box1.leaveIOProc() == false)
        #expect(box1.inFlightCount() == 0)
        #expect(box1.completeTeardownAndClaimRelease(ioProcDestroyed: true) == true)
        #expect(box1.enterIOProc() == false)

        // Case 2: Overrunning callback during teardown -> teardown transfers release to final leaveIOProc().
        let box2 = IOProcControlBox(processor: proc)
        #expect(box2.enterIOProc() == true)
        #expect(box2.enterIOProc() == true)
        #expect(box2.inFlightCount() == 2)
        #expect(box2.completeTeardownAndClaimRelease(ioProcDestroyed: true) == false)
        #expect(box2.enterIOProc() == false)
        #expect(box2.leaveIOProc() == false) // still 1 in flight
        #expect(box2.leaveIOProc() == true)  // final callback claims release!

        // Case 3: HAL failed to destroy IOProc -> NEVER release the box (neither teardown nor leaveIOProc).
        let box3 = IOProcControlBox(processor: proc)
        #expect(box3.enterIOProc() == true)
        #expect(box3.completeTeardownAndClaimRelease(ioProcDestroyed: false) == false)
        #expect(box3.leaveIOProc() == false)
    }

    @Test("Phase 1 probe isolates AGC gain, scales audible peak threshold by volume, and 8 kHz clamps EQ below Nyquist")
    func probeIsolationVolumeScaledThresholdAndNyquistSafety() {
        // 1. Phase 1 unmuted probe (outputEnabled == false) must NOT accumulate AGC boost on quiet signal
        let probeProc = MacStudioAudioProcessor(
            sampleRate: 48_000.0,
            initialAudioMode: .standardBroadcast,
            initialSpeechMode: .off,
            initialVolume: 0.15,
            initialMuted: false,
            initialOutputEnabled: false
        )
        // Low-volume input: amplitude 1.2e-4 (< base 2.5e-4, but > volume-scaled floor at 15% volume!)
        let quietLowVol = makeSine(frequencyHz: 440.0, amplitude: 1.2e-4, frames: 4_800)
        for _ in 0..<25 {
            _ = probeProc.processBuffers(left: quietLowVol, right: quietLowVol)
        }
        let snap = probeProc.currentMeasuredSnapshot()
        #expect(snap.hasReceivedSignal == true)
        #expect(snap.consecutiveAudibleInputBlocks >= MacStudioAudioProcessor.requiredAudibleBlocksForLock)
        #expect(abs(snap.telemetry.gainDb) < 0.05)

        // Promoting to Phase 2 resets AGC cleanly and begins normal tracking
        probeProc.setOutputEnabled(true)
        let firstActive = probeProc.processBuffers(left: quietLowVol, right: quietLowVol)
        #expect(firstActive.left.allSatisfy { $0.isFinite })

        // 2. 8 kHz Bluetooth HFP sample rate clamps AUNBandEQ Band 3 below Nyquist with finite output
        let hfpProc = MacStudioAudioProcessor(
            sampleRate: 8_000.0,
            initialAudioMode: .standardBroadcast,
            initialSpeechMode: .dialogueClarity
        )
        let hfpTone = makeSine(frequencyHz: 1_000.0, amplitude: 0.2, frames: 800, sampleRate: 8_000.0)
        var out: [Float] = []
        for _ in 0..<5 {
            out = hfpProc.processBuffers(left: hfpTone, right: hfpTone).left
        }
        #expect(out.count == 800)
        #expect(out.allSatisfy { $0.isFinite })

        // 3. Device key format stays consistent across setup failure & circuit breaker checks
        #expect(MacAudioProcessTapEngine.deviceKey(deviceID: 42, uid: "BuiltInSpeaker") == "42:BuiltInSpeaker")
    }
}
#endif
