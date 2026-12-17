#if os(macOS)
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
        #expect(processor.isSoundIsolationAvailable == true)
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
        #expect(processor.isSoundIsolationAvailable == true)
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
}
#endif
