#if os(macOS)
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import os
import TubeGuideDomain

// MARK: - Native Audio Engine Status

/// Live lifecycle status for the macOS CoreAudio Process Tap studio DSP engine.
public enum MacAudioEngineStatus: Sendable, Equatable {
    case idle
    case waitingForAudioProcess
    case active
    case permissionRequired(String)
    case unavailable(String)

    public var displayLabel: String {
        switch self {
        case .idle:
            return "Standby (native player audio)"
        case .waitingForAudioProcess:
            return "Waiting for YouTube playback…"
        case .active:
            return "Active (CoreAudio Studio DSP)"
        case .permissionRequired:
            return "System Audio Recording permission needed"
        case .unavailable(let reason):
            return "Unavailable: \(reason)"
        }
    }

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }
}

/// Snapshot published by `MacAudioProcessTapEngine` for UI badges and Settings diagnostics.
public struct MacAudioEngineSnapshot: Sendable, Equatable {
    public var status: MacAudioEngineStatus
    public var audioMode: AudioNormalizationMode
    public var speechEnhancementMode: SpeechEnhancementMode
    public var gainDb: Double
    public var estimatedLUFS: Double
    public var isSoundIsolationUnitLoaded: Bool
    public var isSpeechEQLoaded: Bool
    public var hasReceivedSignal: Bool

    public init(
        status: MacAudioEngineStatus = .idle,
        audioMode: AudioNormalizationMode = .off,
        speechEnhancementMode: SpeechEnhancementMode = .off,
        gainDb: Double = 0.0,
        estimatedLUFS: Double = ConfigConstants.audioNormTargetLUFS,
        isSoundIsolationUnitLoaded: Bool = false,
        isSpeechEQLoaded: Bool = false,
        hasReceivedSignal: Bool = false
    ) {
        self.status = status
        self.audioMode = audioMode
        self.speechEnhancementMode = speechEnhancementMode
        self.gainDb = gainDb
        self.estimatedLUFS = estimatedLUFS
        self.isSoundIsolationUnitLoaded = isSoundIsolationUnitLoaded
        self.isSpeechEQLoaded = isSpeechEQLoaded
        self.hasReceivedSignal = hasReceivedSignal
    }
}

// MARK: - Zero-Allocation Rolling Energy Ring

private struct MacEnergyRing {
    struct Entry {
        var meanSquare: Double
        var durationSec: Double
    }

    private static let resyncIntervalBlocks: Int = 2000

    let buffer: UnsafeMutableBufferPointer<Entry>
    var head: Int = 0
    var count: Int = 0
    var totalDurationSec: Double = 0.0
    var weightedEnergySum: Double = 0.0
    var resyncCounter: Int = 0

    init(capacity: Int) {
        let ptr = UnsafeMutableBufferPointer<Entry>.allocate(capacity: capacity)
        ptr.initialize(repeating: Entry(meanSquare: 0.0, durationSec: 0.0))
        self.buffer = ptr
    }

    mutating func deallocate() {
        buffer.deallocate()
    }

    mutating func reset() {
        head = 0
        count = 0
        totalDurationSec = 0.0
        weightedEnergySum = 0.0
        resyncCounter = 0
    }

    mutating func push(meanSquare: Double, durationSec: Double, windowLimitSec: Double) {
        let capacity = buffer.count
        guard capacity > 0, durationSec > 0.0 else { return }

        if count == capacity {
            let evicted = buffer[head]
            totalDurationSec = max(0.0, totalDurationSec - evicted.durationSec)
            weightedEnergySum = max(0.0, weightedEnergySum - (evicted.meanSquare * evicted.durationSec))
            head = (head + 1) % capacity
            count -= 1
        }

        let tail = (head + count) % capacity
        buffer[tail] = Entry(meanSquare: meanSquare, durationSec: durationSec)
        count += 1
        totalDurationSec += durationSec
        weightedEnergySum += meanSquare * durationSec

        while count > 1 {
            let oldest = buffer[head]
            if (totalDurationSec - oldest.durationSec) >= windowLimitSec {
                totalDurationSec = max(0.0, totalDurationSec - oldest.durationSec)
                weightedEnergySum = max(0.0, weightedEnergySum - (oldest.meanSquare * oldest.durationSec))
                head = (head + 1) % capacity
                count -= 1
            } else {
                break
            }
        }

        resyncCounter += 1
        if resyncCounter >= Self.resyncIntervalBlocks {
            resyncCounter = 0
            var durationAcc = 0.0
            var energyAcc = 0.0
            for offset in 0..<count {
                let entry = buffer[(head + offset) % capacity]
                durationAcc += entry.durationSec
                energyAcc += entry.meanSquare * entry.durationSec
            }
            totalDurationSec = durationAcc
            weightedEnergySum = energyAcc
        }
    }

    func rmsDbfs() -> Double {
        guard totalDurationSec > 0.0 else { return LoudnessEnvelopeProcessor.silenceFloorDbfs }
        let meanSq = max(0.0, weightedEnergySum / totalDurationSec)
        return LoudnessEnvelopeProcessor.linearToDb(sqrt(meanSq))
    }
}

// MARK: - C AudioUnit Render Callback Bridge

private final class AURenderInputBridge {
    var sourceLeft: UnsafePointer<Float>?
    var sourceRight: UnsafePointer<Float>?
    var sourceFrames: UInt32 = 0
}

private let macStudioAUInputCallback: AURenderCallback = {
    inRefCon, _, _, _, inNumberFrames, ioData in
    guard let ioData else { return noErr }
    let bridge = Unmanaged<AURenderInputBridge>.fromOpaque(inRefCon).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    let frames = Int(inNumberFrames)
    let copyFrames = min(frames, Int(bridge.sourceFrames))

    for ch in 0..<abl.count {
        guard let dstRaw = abl[ch].mData else { continue }
        let dst = dstRaw.assumingMemoryBound(to: Float.self)
        let src: UnsafePointer<Float>? = (ch == 0) ? bridge.sourceLeft : (bridge.sourceRight ?? bridge.sourceLeft)
        if let src, copyFrames > 0 {
            dst.update(from: src, count: copyFrames)
        }
        if copyFrames < frames {
            dst.advanced(by: copyFrames).initialize(repeating: 0.0, count: frames - copyFrames)
        }
        abl[ch].mDataByteSize = UInt32(frames * MemoryLayout<Float>.size)
    }
    return noErr
}

// MARK: - Real-Time macOS Studio Audio Processor

/// Real-time, zero-allocation stereo studio audio processor combining:
/// 1. Apple on-device neural `AUSoundIsolation` (`aufx`/`vois`/`appl`) for background noise/hum/reverb removal.
/// 2. 5-band `AUNBandEQ` Speech Restoration EQ (HPF rumble cut, room-mud notch, vocal presence + consonant air, hiss LPF).
/// 3. 3-stage Broadcast Loudness Normalization (YouTube pre-gain + 400ms/3000ms RMS AGC + `AUDynamicsProcessor` + `-1.0 dB` `AUPeakLimiter`).
/// 4. Post-limiter smooth master volume & mute gain ramp.
///
/// Designed for both live CoreAudio Process Tap IOProcs and deterministic offline unit testing.
public final class MacStudioAudioProcessor: @unchecked Sendable {
    public static let maxSupportedFrames: Int = 4096

    // Apple AUSoundIsolation component subtype ('vois') & parameter IDs (verified via auval)
    private static let soundIsolationSubType: OSType = 0x766F6973 // 'vois'
    private static let soundIsolationWetDryParam: AudioUnitParameterID = 0 // -100...100 (%)
    private static let soundIsolationSoundTypeParam: AudioUnitParameterID = 1 // 0...1 (1.0 = Voice)
    private static let brickwallCeilingLinear: Float = Float(LoudnessEnvelopeProcessor.dbToLinear(-1.0)) // ~0.89125

    public let sampleRate: Double
    public let isSoundIsolationAvailable: Bool
    public let isSpeechEQAvailable: Bool
    public let isDynamicsAvailable: Bool
    public let isPeakLimiterAvailable: Bool

    private struct DesiredConfig {
        var audioMode: AudioNormalizationMode = .standardBroadcast
        var speechMode: SpeechEnhancementMode = .off
        var contentLoudnessDb: Double? = nil
        var volume: Float = 1.0
        var isMuted: Bool = false
        var resetGeneration: UInt64 = 0
    }

    private struct MeasuredTelemetry {
        var gainDb: Double = 0.0
        var estimatedLUFS: Double = ConfigConstants.audioNormTargetLUFS
        var audioMode: AudioNormalizationMode = .standardBroadcast
        var speechMode: SpeechEnhancementMode = .off
        var hasReceivedSignal: Bool = false
        var lastInputPeak: Float = 0.0
    }

    private let configLock = OSAllocatedUnfairLock(initialState: DesiredConfig())
    private let telemetryLock = OSAllocatedUnfairLock(initialState: MeasuredTelemetry())
    private let tapInputBufferOffset: Int

    // AudioUnits owned strictly by the render thread (except init/deinit)
    private var soundIsolationUnit: AudioUnit?
    private var speechEQUnit: AudioUnit?
    private var dynamicsUnit: AudioUnit?
    private var peakLimiterUnit: AudioUnit?
    private let inputBridge = AURenderInputBridge()

    // Pre-allocated ping-pong stereo non-interleaved buffers
    private let pingLeft: UnsafeMutablePointer<Float>
    private let pingRight: UnsafeMutablePointer<Float>
    private let pongLeft: UnsafeMutablePointer<Float>
    private let pongRight: UnsafeMutablePointer<Float>

    // Render-thread-only cached state
    private var appliedAudioMode: AudioNormalizationMode = .off
    private var appliedSpeechMode: SpeechEnhancementMode = .off
    private var appliedResetGeneration: UInt64 = 0
    private var appliedContentLoudnessDb: Double? = nil
    private var sampleTimeCursor: Float64 = 0.0
    private var preGainDb: Double = 0.0
    private var agcGainDb: Double = 0.0
    private var smoothedLinearGain: Float = 1.0
    private var smoothedMasterVolume: Float = 1.0
    private var momentaryRing: MacEnergyRing
    private var shortTermRing: MacEnergyRing
    private var hasReceivedSignalRender: Bool = false

    public init(sampleRate: Double = 48_000.0, tapInputBufferOffset: Int = 0) {
        let safeRate = (sampleRate.isFinite && sampleRate >= 8_000.0) ? sampleRate : 48_000.0
        self.sampleRate = safeRate
        self.tapInputBufferOffset = max(0, tapInputBufferOffset)

        self.pingLeft = .allocate(capacity: Self.maxSupportedFrames)
        self.pingRight = .allocate(capacity: Self.maxSupportedFrames)
        self.pongLeft = .allocate(capacity: Self.maxSupportedFrames)
        self.pongRight = .allocate(capacity: Self.maxSupportedFrames)
        self.pingLeft.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.pingRight.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.pongLeft.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.pongRight.initialize(repeating: 0, count: Self.maxSupportedFrames)

        self.momentaryRing = MacEnergyRing(capacity: 512)
        self.shortTermRing = MacEnergyRing(capacity: 2048)

        let bridgeRefCon = Unmanaged.passUnretained(inputBridge).toOpaque()

        self.soundIsolationUnit = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: Self.soundIsolationSubType,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: bridgeRefCon
        )
        self.speechEQUnit = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: kAudioUnitSubType_NBandEQ,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: bridgeRefCon,
            beforeInitialize: { unit in
                var bandCount: UInt32 = 5
                AudioUnitSetProperty(
                    unit,
                    kAUNBandEQProperty_NumberOfBands,
                    kAudioUnitScope_Global,
                    0,
                    &bandCount,
                    UInt32(MemoryLayout<UInt32>.size)
                )
            }
        )
        self.dynamicsUnit = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: kAudioUnitSubType_DynamicsProcessor,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: bridgeRefCon
        )
        self.peakLimiterUnit = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: kAudioUnitSubType_PeakLimiter,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: bridgeRefCon
        )

        self.isSoundIsolationAvailable = self.soundIsolationUnit != nil
        self.isSpeechEQAvailable = self.speechEQUnit != nil
        self.isDynamicsAvailable = self.dynamicsUnit != nil
        self.isPeakLimiterAvailable = self.peakLimiterUnit != nil

        // Apply initial default AU parameters cleanly on init.
        configureSoundIsolation(for: .off)
        configureSpeechEQ(for: .off)
        configureDynamics(audioMode: .standardBroadcast, speechMode: .off)
        configurePeakLimiter()
    }

    deinit {
        Self.disposeAudioUnit(&soundIsolationUnit)
        Self.disposeAudioUnit(&speechEQUnit)
        Self.disposeAudioUnit(&dynamicsUnit)
        Self.disposeAudioUnit(&peakLimiterUnit)
        momentaryRing.deallocate()
        shortTermRing.deallocate()
        pingLeft.deallocate()
        pingRight.deallocate()
        pongLeft.deallocate()
        pongRight.deallocate()
    }

    // MARK: - Thread-Safe Control API (Called from Main/App Thread)

    public func setAudioMode(_ mode: AudioNormalizationMode) {
        configLock.withLock { $0.audioMode = mode }
    }

    public func setSpeechEnhancementMode(_ mode: SpeechEnhancementMode) {
        configLock.withLock { $0.speechMode = mode }
    }

    public func setContentLoudnessDb(_ contentLoudnessDb: Double?) {
        configLock.withLock {
            if let value = contentLoudnessDb, value.isFinite {
                $0.contentLoudnessDb = value
            } else {
                $0.contentLoudnessDb = nil
            }
        }
    }

    public func setVolume(_ volume: Double) {
        let clamped = volume.isFinite ? Float(min(1.0, max(0.0, volume))) : 1.0
        configLock.withLock { $0.volume = clamped }
    }

    public func setMuted(_ muted: Bool) {
        configLock.withLock { $0.isMuted = muted }
    }

    public func resetForNewVideo() {
        configLock.withLock {
            $0.contentLoudnessDb = nil
            $0.resetGeneration &+= 1
        }
    }

    public func currentTelemetry() -> (telemetry: AudioDSPTelemetry, hasReceivedSignal: Bool, lastInputPeak: Float) {
        let snap = telemetryLock.withLock { $0 }
        return (
            AudioDSPTelemetry(
                gainDb: snap.gainDb,
                estimatedLUFS: snap.estimatedLUFS,
                mode: snap.audioMode
            ),
            snap.hasReceivedSignal,
            snap.lastInputPeak
        )
    }

    // MARK: - Real-Time Stereo Buffer Processing

    /// Processes a stereo non-interleaved `Float32` buffer in-place (or from separate input -> output buffers).
    /// Safe for invocation directly on a real-time CoreAudio IOProc thread (zero heap allocations).
    public func processStereo(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }

        var offset = 0
        while offset < frameCount {
            let chunk = min(frameCount - offset, Self.maxSupportedFrames)
            processChunk(
                inputLeft: inputLeft.advanced(by: offset),
                inputRight: inputRight.advanced(by: offset),
                outputLeft: outputLeft.advanced(by: offset),
                outputRight: outputRight.advanced(by: offset),
                frameCount: chunk
            )
            offset += chunk
        }
    }

    /// Convenience helper for deterministic offline unit testing with Swift arrays.
    public func processBuffers(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
        let count = min(left.count, right.count)
        guard count > 0 else { return ([], []) }
        var outL = [Float](repeating: 0, count: count)
        var outR = [Float](repeating: 0, count: count)
        left.withUnsafeBufferPointer { inL in
            right.withUnsafeBufferPointer { inR in
                outL.withUnsafeMutableBufferPointer { dstL in
                    outR.withUnsafeMutableBufferPointer { dstR in
                        guard let baseInL = inL.baseAddress,
                              let baseInR = inR.baseAddress,
                              let baseOutL = dstL.baseAddress,
                              let baseOutR = dstR.baseAddress else { return }
                        processStereo(
                            inputLeft: baseInL,
                            inputRight: baseInR,
                            outputLeft: baseOutL,
                            outputRight: baseOutR,
                            frameCount: count
                        )
                    }
                }
            }
        }
        return (outL, outR)
    }

    /// Processes directly from CoreAudio `AudioBufferList`s (handles both interleaved and non-interleaved formats).
    internal func processAudioBufferLists(
        inputList: UnsafePointer<AudioBufferList>?,
        outputList: UnsafeMutablePointer<AudioBufferList>?
    ) {
        guard let outputList else { return }
        let outABL = UnsafeMutableAudioBufferListPointer(outputList)
        guard !outABL.isEmpty else { return }

        let firstOut = outABL[0]
        let outChannelsPerBuf = max(1, Int(firstOut.mNumberChannels))
        let totalOutFrames = Int(firstOut.mDataByteSize) / (MemoryLayout<Float>.size * outChannelsPerBuf)
        guard totalOutFrames > 0 else { return }

        guard let inputList else {
            zeroOutput(outABL)
            return
        }
        let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputList))
        let inStart = tapInputBufferOffset < inABL.count ? tapInputBufferOffset : 0
        let inCount = inABL.count - inStart
        guard inCount > 0 else {
            zeroOutput(outABL)
            return
        }

        // Fast-path chunk loop (zero allocations). Read from `inStart` (skipping any hardware
        // subdevice mic buffers on headsets/Studio Displays so we only process the Process Tap).
        let inInterleaved = (inCount == 1 && inABL[inStart].mNumberChannels >= 2)
        let inMono = (inCount == 1 && inABL[inStart].mNumberChannels == 1)
        let outInterleaved = (outABL.count == 1 && outABL[0].mNumberChannels >= 2)
        let outMono = (outABL.count == 1 && outABL[0].mNumberChannels == 1)

        var frameOffset = 0
        while frameOffset < totalOutFrames {
            let chunk = min(totalOutFrames - frameOffset, Self.maxSupportedFrames)

            // 1. Copy/deinterleave input into `pingLeft`/`pingRight`
            if inInterleaved, let raw = inABL[inStart].mData {
                let src = raw.assumingMemoryBound(to: Float.self)
                let stride = Int(inABL[inStart].mNumberChannels)
                for i in 0..<chunk {
                    let base = (frameOffset + i) * stride
                    pingLeft[i] = src[base]
                    pingRight[i] = src[base + 1]
                }
            } else if inMono, let raw = inABL[inStart].mData {
                let src = raw.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                pingLeft.update(from: src, count: chunk)
                pingRight.update(from: src, count: chunk)
            } else if inCount >= 2,
                      let rawL = inABL[inStart].mData,
                      let rawR = inABL[inStart + 1].mData {
                let srcL = rawL.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                let srcR = rawR.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                pingLeft.update(from: srcL, count: chunk)
                pingRight.update(from: srcR, count: chunk)
            } else {
                pingLeft.initialize(repeating: 0, count: chunk)
                pingRight.initialize(repeating: 0, count: chunk)
            }

            // 2. Run full studio chain writing into `pongLeft`/`pongRight`
            processChunk(
                inputLeft: pingLeft,
                inputRight: pingRight,
                outputLeft: pongLeft,
                outputRight: pongRight,
                frameCount: chunk
            )

            // 3. Copy/interleave output to CoreAudio output buffers
            if outInterleaved, let raw = outABL[0].mData {
                let dst = raw.assumingMemoryBound(to: Float.self)
                let stride = Int(outABL[0].mNumberChannels)
                for i in 0..<chunk {
                    let base = (frameOffset + i) * stride
                    dst[base] = pongLeft[i]
                    dst[base + 1] = pongRight[i]
                    if stride > 2 {
                        for extra in 2..<stride {
                            dst[base + extra] = 0.0
                        }
                    }
                }
            } else if outMono, let raw = outABL[0].mData {
                let dst = raw.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                for i in 0..<chunk {
                    dst[i] = 0.5 * (pongLeft[i] + pongRight[i])
                }
            } else {
                if let rawL = outABL[0].mData {
                    let dstL = rawL.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                    dstL.update(from: pongLeft, count: chunk)
                }
                if outABL.count >= 2, let rawR = outABL[1].mData {
                    let dstR = rawR.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                    dstR.update(from: pongRight, count: chunk)
                }
                if outABL.count > 2 {
                    for extra in 2..<outABL.count {
                        if let rawExtra = outABL[extra].mData {
                            rawExtra.assumingMemoryBound(to: Float.self)
                                .advanced(by: frameOffset)
                                .initialize(repeating: 0.0, count: chunk)
                        }
                    }
                }
            }

            frameOffset += chunk
        }
    }

    // MARK: - Core Per-Chunk Pipeline (Zero Allocations)

    private func processChunk(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        let cfg = configLock.withLock { $0 }

        // Handle resets & mode reconfigurations safely on the render thread.
        if cfg.resetGeneration != appliedResetGeneration {
            appliedResetGeneration = cfg.resetGeneration
            appliedContentLoudnessDb = nil
            preGainDb = 0.0
            agcGainDb = 0.0
            momentaryRing.reset()
            shortTermRing.reset()
            if let unit = soundIsolationUnit { AudioUnitReset(unit, kAudioUnitScope_Global, 0) }
            if let unit = speechEQUnit { AudioUnitReset(unit, kAudioUnitScope_Global, 0) }
            if let unit = dynamicsUnit { AudioUnitReset(unit, kAudioUnitScope_Global, 0) }
            if let unit = peakLimiterUnit { AudioUnitReset(unit, kAudioUnitScope_Global, 0) }
        }

        let audioModeChanged = cfg.audioMode != appliedAudioMode
        let speechModeChanged = cfg.speechMode != appliedSpeechMode
        if speechModeChanged {
            appliedSpeechMode = cfg.speechMode
            configureSoundIsolation(for: cfg.speechMode)
            configureSpeechEQ(for: cfg.speechMode)
        }
        if audioModeChanged || speechModeChanged {
            appliedAudioMode = cfg.audioMode
            configureDynamics(audioMode: cfg.audioMode, speechMode: cfg.speechMode)
            let profile = AudioDSPProfile.profile(for: cfg.audioMode)
            if !profile.enabled {
                preGainDb = 0.0
                agcGainDb = 0.0
            } else {
                let upper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0
                preGainDb = min(upper, max(profile.minGainDb, preGainDb))
                let agcUpper = profile.allowBoost ? (upper - preGainDb) : min(0.0, upper - preGainDb)
                agcGainDb = min(agcUpper, max(profile.minGainDb - preGainDb, agcGainDb))
            }
        }

        if cfg.contentLoudnessDb != appliedContentLoudnessDb {
            appliedContentLoudnessDb = cfg.contentLoudnessDb
            preGainDb = LoudnessEnvelopeProcessor.initialPreGainDb(
                contentLoudnessDb: cfg.contentLoudnessDb,
                mode: cfg.audioMode
            )
            agcGainDb = 0.0
        }

        // Measure raw input peak (used to detect real signal vs. TCC-denied silence)
        var rawPeak: Float = 0.0
        for i in 0..<frameCount {
            let al = abs(inputLeft[i])
            let ar = abs(inputRight[i])
            if al.isFinite && al > rawPeak { rawPeak = al }
            if ar.isFinite && ar > rawPeak { rawPeak = ar }
        }
        if rawPeak > 1e-6 {
            hasReceivedSignalRender = true
        }

        // Copy input into stage working buffer (`curL`/`curR`)
        // Note: `inputLeft`/`inputRight` may already alias `pingLeft`/`pingRight`!
        var curL: UnsafeMutablePointer<Float> = pingLeft
        var curR: UnsafeMutablePointer<Float> = pingRight
        var altL: UnsafeMutablePointer<Float> = pongLeft
        var altR: UnsafeMutablePointer<Float> = pongRight

        if inputLeft != UnsafePointer(pingLeft) {
            curL.update(from: inputLeft, count: frameCount)
        }
        if inputRight != UnsafePointer(pingRight) {
            curR.update(from: inputRight, count: frameCount)
        }

        // Stage A: Apple On-Device Neural AUSoundIsolation (when speech enhancement active)
        if cfg.speechMode != .off, let isoUnit = soundIsolationUnit {
            if renderAudioUnit(
                isoUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        // Stage B: 5-Band Speech Restoration Parametric EQ (when speech enhancement active)
        if cfg.speechMode != .off, let eqUnit = speechEQUnit {
            if renderAudioUnit(
                eqUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        // Stage C1 + C2: Real-Time 3-Stage Loudness Normalization (Pre-Gain + 400ms/3000ms RMS AGC)
        let profile = AudioDSPProfile.profile(for: cfg.audioMode)
        var reportedGainDb = 0.0
        var reportedLUFS = profile.targetLUFS

        if profile.enabled {
            let preLinear = Float(LoudnessEnvelopeProcessor.dbToLinear(preGainDb))
            var sumSq: Double = 0.0
            for i in 0..<frameCount {
                let sl = curL[i] * preLinear
                let sr = curR[i] * preLinear
                let safeL = sl.isFinite ? sl : 0.0
                let safeR = sr.isFinite ? sr : 0.0
                curL[i] = safeL
                curR[i] = safeR
                sumSq += Double(safeL * safeL) + Double(safeR * safeR)
            }

            let meanSq = sumSq / Double(frameCount * 2)
            let dt = Double(frameCount) / sampleRate
            let momentaryLimit = Double(profile.momentaryWindowMs) / 1000.0
            let shortTermLimit = Double(profile.shortTermWindowMs) / 1000.0

            momentaryRing.push(meanSquare: meanSq, durationSec: dt, windowLimitSec: momentaryLimit)
            shortTermRing.push(meanSquare: meanSq, durationSec: dt, windowLimitSec: shortTermLimit)

            let momentaryDbfs = momentaryRing.rmsDbfs()
            let shortTermDbfs = shortTermRing.rmsDbfs()

            let totalUpper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0
            let agcUpper = profile.allowBoost ? (totalUpper - preGainDb) : min(0.0, totalUpper - preGainDb)
            let agcLower = profile.minGainDb - preGainDb

            let stepped = LoudnessEnvelopeProcessor.stepAGC(
                currentGainDb: agcGainDb,
                momentaryRmsDbfs: momentaryDbfs,
                shortTermRmsDbfs: shortTermDbfs,
                deltaTimeSec: dt,
                mode: cfg.audioMode
            )
            agcGainDb = min(agcUpper, max(agcLower, stepped))

            let targetAgcLinear = Float(LoudnessEnvelopeProcessor.dbToLinear(agcGainDb))
            let smoothAlpha = Float(1.0 - exp(-1.0 / max(1.0, sampleRate * 0.015)))

            for i in 0..<frameCount {
                smoothedLinearGain += (targetAgcLinear - smoothedLinearGain) * smoothAlpha
                curL[i] *= smoothedLinearGain
                curR[i] *= smoothedLinearGain
            }

            reportedGainDb = preGainDb + agcGainDb
            let activeRms = max(momentaryDbfs, shortTermDbfs)
            reportedLUFS = LoudnessEnvelopeProcessor.estimatedOutputLUFS(
                inputRmsDbfs: activeRms,
                appliedGainDb: agcGainDb,
                fallbackLUFS: profile.targetLUFS
            )
        } else {
            smoothedLinearGain = 1.0
        }

        // Stage C3: Dynamics Leveler (`AUDynamicsProcessor`) + Brickwall Safety Limiter (`AUPeakLimiter`)
        let needsDynamics = profile.levelingCompressor.enabled || cfg.speechMode == .dialogueClarity
        if needsDynamics, let dynUnit = dynamicsUnit {
            if renderAudioUnit(
                dynUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        let needsLimiter = profile.brickwallLimiter.enabled || cfg.speechMode != .off
        if needsLimiter, let limUnit = peakLimiterUnit {
            if renderAudioUnit(
                limUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        // Stage D: Brickwall safety clamp (-1.0 dBFS when limiting) + Post-Limiter Smooth Master Volume & Mute
        let targetVolume: Float = cfg.isMuted ? 0.0 : cfg.volume
        let volAlpha = Float(1.0 - exp(-1.0 / max(1.0, sampleRate * 0.012)))
        let ceiling = Self.brickwallCeilingLinear

        for i in 0..<frameCount {
            smoothedMasterVolume += (targetVolume - smoothedMasterVolume) * volAlpha
            var sL = curL[i].isFinite ? curL[i] : 0.0
            var sR = curR[i].isFinite ? curR[i] : 0.0
            if needsLimiter {
                if sL > ceiling { sL = ceiling } else if sL < -ceiling { sL = -ceiling }
                if sR > ceiling { sR = ceiling } else if sR < -ceiling { sR = -ceiling }
            }
            outputLeft[i] = sL * smoothedMasterVolume
            outputRight[i] = sR * smoothedMasterVolume
        }

        sampleTimeCursor += Float64(frameCount)

        // Publish telemetry wait-free on the real-time audio thread so IOProc never blocks.
        let finalGainDb = reportedGainDb
        let finalLUFS = reportedLUFS
        let finalPeak = rawPeak
        let finalReceived = hasReceivedSignalRender
        telemetryLock.withLockIfAvailable { state in
            state.gainDb = finalGainDb
            state.estimatedLUFS = finalLUFS
            state.audioMode = cfg.audioMode
            state.speechMode = cfg.speechMode
            state.hasReceivedSignal = finalReceived
            state.lastInputPeak = finalPeak
        }
    }

    // MARK: - AudioUnit Configuration & Rendering Helpers

    private func renderAudioUnit(
        _ unit: AudioUnit,
        inL: UnsafePointer<Float>,
        inR: UnsafePointer<Float>,
        outL: UnsafeMutablePointer<Float>,
        outR: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Bool {
        inputBridge.sourceLeft = inL
        inputBridge.sourceRight = inR
        inputBridge.sourceFrames = UInt32(frameCount)

        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = sampleTimeCursor
        timestamp.mFlags = .sampleTimeValid

        var flags = AudioUnitRenderActionFlags()
        let byteSize = UInt32(frameCount * MemoryLayout<Float>.size)

        // Stack-allocated 2-buffer AudioBufferList (zero heap allocation!)
        var bufferListStorage = (
            mNumberBuffers: UInt32(2),
            buf0: AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(outL)),
            buf1: AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(outR))
        )

        let status: OSStatus = withUnsafeMutablePointer(to: &bufferListStorage) { rawPtr in
            rawPtr.withMemoryRebound(to: AudioBufferList.self, capacity: 1) { ablPtr in
                AudioUnitRender(unit, &flags, &timestamp, 0, UInt32(frameCount), ablPtr)
            }
        }
        return status == noErr
    }

    private func configureSoundIsolation(for mode: SpeechEnhancementMode) {
        guard let unit = soundIsolationUnit else { return }
        AudioUnitSetParameter(unit, Self.soundIsolationWetDryParam, kAudioUnitScope_Global, 0, mode.soundIsolationWetDryPercent, 0)
        AudioUnitSetParameter(unit, Self.soundIsolationSoundTypeParam, kAudioUnitScope_Global, 0, 1.0, 0)
    }

    private func configureSpeechEQ(for mode: SpeechEnhancementMode) {
        guard let unit = speechEQUnit else { return }

        struct BandSpec {
            let filterType: Float // kAUNBandEQFilterType_*
            let frequencyHz: Float
            let gainDb: Float
            let bandwidthOct: Float
            let bypassed: Float // 0.0 = active, 1.0 = bypassed
        }

        let bands: [BandSpec]
        let globalGainDb: Float

        switch mode {
        case .off:
            globalGainDb = 0.0
            bands = [
                BandSpec(filterType: Float(kAUNBandEQFilterType_2ndOrderButterworthHighPass), frequencyHz: 80, gainDb: 0, bandwidthOct: 0.7, bypassed: 1),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 280, gainDb: 0, bandwidthOct: 1.2, bypassed: 1),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 2600, gainDb: 0, bandwidthOct: 1.1, bypassed: 1),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 5800, gainDb: 0, bandwidthOct: 0.9, bypassed: 1),
                BandSpec(filterType: Float(kAUNBandEQFilterType_2ndOrderButterworthLowPass), frequencyHz: 14000, gainDb: 0, bandwidthOct: 0.7, bypassed: 1)
            ]
        case .voiceIsolation:
            globalGainDb = 0.5
            bands = [
                BandSpec(filterType: Float(kAUNBandEQFilterType_2ndOrderButterworthHighPass), frequencyHz: 75, gainDb: 0, bandwidthOct: 0.7, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 260, gainDb: -1.5, bandwidthOct: 1.2, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 2500, gainDb: 2.0, bandwidthOct: 1.2, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 5500, gainDb: 1.0, bandwidthOct: 1.0, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_2ndOrderButterworthLowPass), frequencyHz: 15000, gainDb: 0, bandwidthOct: 0.7, bypassed: 0)
            ]
        case .dialogueClarity:
            // Tuned specifically for distant ceiling/room microphones (police interrogations,
            // bodycams, lectures): kills HVAC rumble & barrel resonance, restores vocal formants
            // and consonant clarity, and rolls off preamp hiss.
            globalGainDb = 1.5
            bands = [
                BandSpec(filterType: Float(kAUNBandEQFilterType_2ndOrderButterworthHighPass), frequencyHz: 90, gainDb: 0, bandwidthOct: 0.7, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 280, gainDb: -3.5, bandwidthOct: 1.2, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 2600, gainDb: 4.5, bandwidthOct: 1.1, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_Parametric), frequencyHz: 5800, gainDb: 2.8, bandwidthOct: 0.9, bypassed: 0),
                BandSpec(filterType: Float(kAUNBandEQFilterType_2ndOrderButterworthLowPass), frequencyHz: 11000, gainDb: 0, bandwidthOct: 0.7, bypassed: 0)
            ]
        }

        AudioUnitSetParameter(unit, kAUNBandEQParam_GlobalGain, kAudioUnitScope_Global, 0, globalGainDb, 0)
        for (idx, band) in bands.enumerated() {
            let offset = AudioUnitParameterID(idx)
            AudioUnitSetParameter(unit, kAUNBandEQParam_FilterType + offset, kAudioUnitScope_Global, 0, band.filterType, 0)
            AudioUnitSetParameter(unit, kAUNBandEQParam_Frequency + offset, kAudioUnitScope_Global, 0, band.frequencyHz, 0)
            AudioUnitSetParameter(unit, kAUNBandEQParam_Gain + offset, kAudioUnitScope_Global, 0, band.gainDb, 0)
            AudioUnitSetParameter(unit, kAUNBandEQParam_Bandwidth + offset, kAudioUnitScope_Global, 0, band.bandwidthOct, 0)
            AudioUnitSetParameter(unit, kAUNBandEQParam_BypassBand + offset, kAudioUnitScope_Global, 0, band.bypassed, 0)
        }
    }

    private func configureDynamics(audioMode: AudioNormalizationMode, speechMode: SpeechEnhancementMode) {
        guard let unit = dynamicsUnit else { return }
        let profile = AudioDSPProfile.profile(for: audioMode)

        let thresholdDb: Float
        let headRoomDb: Float
        let attackSec: Float
        let releaseSec: Float
        let masterGainDb: Float

        if speechMode == .dialogueClarity {
            // Pull quiet whispered interrogation speech up while clamping shouting & table slams.
            thresholdDb = (audioMode == .lateNightBoost) ? -28.0 : -26.0
            headRoomDb = 8.0
            attackSec = 0.005
            releaseSec = 0.180
            masterGainDb = (audioMode == .off) ? 5.0 : 2.5
        } else if profile.levelingCompressor.enabled {
            thresholdDb = Float(profile.levelingCompressor.threshold)
            // Tighter headroom yields higher effective compression ratio in AUDynamicsProcessor.
            headRoomDb = (audioMode == .lateNightBoost) ? 7.0 : 10.0
            attackSec = Float(max(0.001, profile.levelingCompressor.attack))
            releaseSec = Float(max(0.020, profile.levelingCompressor.release))
            masterGainDb = 0.0
        } else {
            thresholdDb = 0.0
            headRoomDb = 40.0
            attackSec = 0.010
            releaseSec = 0.250
            masterGainDb = 0.0
        }

        AudioUnitSetParameter(unit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, thresholdDb, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, headRoomDb, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, 1.0, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, attackSec, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, releaseSec, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, masterGainDb, 0)
    }

    private func configurePeakLimiter() {
        guard let unit = peakLimiterUnit else { return }
        AudioUnitSetParameter(unit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.001, 0)
        AudioUnitSetParameter(unit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.080, 0)
        AudioUnitSetParameter(unit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 0.0, 0)
    }

    private func zeroOutput(_ outABL: UnsafeMutableAudioBufferListPointer) {
        for i in 0..<outABL.count {
            if let data = outABL[i].mData, outABL[i].mDataByteSize > 0 {
                memset(data, 0, Int(outABL[i].mDataByteSize))
            }
        }
    }

    private static func createConfiguredAudioUnit(
        type: OSType,
        subType: OSType,
        sampleRate: Double,
        maxFrames: UInt32,
        inputRefCon: UnsafeMutableRawPointer,
        beforeInitialize: ((AudioUnit) -> Void)? = nil
    ) -> AudioUnit? {
        var desc = AudioComponentDescription(
            componentType: type,
            componentSubType: subType,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            return nil
        }

        var unit: AudioUnit?
        guard AudioComponentInstanceNew(component, &unit) == noErr, let au = unit else {
            return nil
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: 2,
            mBitsPerChannel: UInt32(MemoryLayout<Float>.size * 8),
            mReserved: 0
        )

        var maxFramesCopy = maxFrames
        _ = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFramesCopy,
            UInt32(MemoryLayout<UInt32>.size)
        )

        let inFmtStatus = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        let outFmtStatus = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Output,
            0,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard inFmtStatus == noErr, outFmtStatus == noErr else {
            AudioComponentInstanceDispose(au)
            return nil
        }

        var callbackStruct = AURenderCallbackStruct(
            inputProc: macStudioAUInputCallback,
            inputProcRefCon: inputRefCon
        )
        let cbStatus = AudioUnitSetProperty(
            au,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr else {
            AudioComponentInstanceDispose(au)
            return nil
        }

        beforeInitialize?(au)

        guard AudioUnitInitialize(au) == noErr else {
            AudioComponentInstanceDispose(au)
            return nil
        }

        return au
    }

    private static func disposeAudioUnit(_ unit: inout AudioUnit?) {
        guard let au = unit else { return }
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
    }
}

// MARK: - CoreAudio Real-Time C IOProc Callback

/// Lock-free C real-time CoreAudio IOProc callback.
/// Note: We intentionally use `AudioDeviceCreateIOProcID` (C callback) rather than
/// `AudioDeviceCreateIOProcIDWithBlock(..., nil)` because macOS drops block IOProc invocations
/// silently when a nil dispatch queue is supplied.
private let macStudioCoreAudioIOProc: AudioDeviceIOProc = {
    _, _, inInputData, _, outOutputData, _, inClientData in
    guard let inClientData else { return noErr }
    let processor = Unmanaged<MacStudioAudioProcessor>.fromOpaque(inClientData).takeUnretainedValue()
    processor.processAudioBufferLists(inputList: inInputData, outputList: outOutputData)
    return noErr
}

// MARK: - CoreAudio Process Tap Engine (macOS 14.2+)

/// Manages a private CoreAudio Process Tap (`AudioHardwareCreateProcessTap`) capturing ONLY
/// TubeGuide's own audio processes (including its `com.apple.WebKit.GPU` helper process via
/// macOS process responsibility attribution) and routing them through `MacStudioAudioProcessor`.
///
/// Automatically activates only while playback is tuned AND either Loudness Normalization or
/// AI Speech Enhancement is enabled, cleanly releasing the tap when untuned, disabled, or quitting.
@MainActor
public final class MacAudioProcessTapEngine {
    public private(set) var snapshot: MacAudioEngineSnapshot = MacAudioEngineSnapshot()
    public var onSnapshotChanged: (@MainActor (MacAudioEngineSnapshot) -> Void)?

    private var desiredPlaybackActive: Bool = false
    private var desiredVideoPlaying: Bool = false
    private var desiredAudioMode: AudioNormalizationMode = .standardBroadcast
    private var desiredSpeechMode: SpeechEnhancementMode = .off
    private var desiredVolume: Double = 1.0
    private var desiredMuted: Bool = false
    private var desiredContentLoudnessDb: Double? = nil

    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var ioProcProcessorRef: Unmanaged<MacStudioAudioProcessor>?
    private var processor: MacStudioAudioProcessor?
    private var tappedProcessIDs: Set<AudioObjectID> = []
    private var tappedOutputDeviceUID: String?

    private var monitorTask: Task<Void, Never>?
    private var tapStartedAt: Date?
    private var isPermissionBlocked: Bool = false

    public init() {}

    /// Updates playback/tuning activity and desired DSP settings, starting or stopping the
    /// CoreAudio Process Tap as needed.
    public func configure(
        isPlaybackActive: Bool,
        isVideoPlaying: Bool? = nil,
        audioMode: AudioNormalizationMode,
        speechEnhancementMode: SpeechEnhancementMode,
        volume: Double,
        isMuted: Bool
    ) {
        self.desiredPlaybackActive = isPlaybackActive
        if let isVideoPlaying {
            self.desiredVideoPlaying = isVideoPlaying
        }
        let modeChanged = (audioMode != desiredAudioMode || speechEnhancementMode != desiredSpeechMode)
        self.desiredAudioMode = audioMode
        self.desiredSpeechMode = speechEnhancementMode
        self.desiredVolume = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        self.desiredMuted = isMuted

        if modeChanged && (audioMode != .off || speechEnhancementMode != .off) {
            // Allow retrying if the user toggles a DSP mode after granting macOS permission.
            self.isPermissionBlocked = false
        }

        processor?.setAudioMode(audioMode)
        processor?.setSpeechEnhancementMode(speechEnhancementMode)
        processor?.setVolume(self.desiredVolume)
        processor?.setMuted(isMuted)

        reconcileTapState()
    }

    public func setVideoPlaying(_ playing: Bool) {
        guard desiredVideoPlaying != playing else { return }
        desiredVideoPlaying = playing
    }

    public func updateContentLoudnessDb(_ contentLoudnessDb: Double?) {
        desiredContentLoudnessDb = contentLoudnessDb
        processor?.setContentLoudnessDb(contentLoudnessDb)
    }

    public func setVolume(_ volume: Double) {
        desiredVolume = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        processor?.setVolume(desiredVolume)
    }

    public func setMuted(_ muted: Bool) {
        desiredMuted = muted
        processor?.setMuted(muted)
    }

    public func resetForNewVideo() {
        desiredContentLoudnessDb = nil
        processor?.resetForNewVideo()
    }

    public func retryAfterPermissionGrant() {
        isPermissionBlocked = false
        reconcileTapState()
    }

    public func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        teardownTap()
        publishSnapshot(
            status: .idle,
            gainDb: 0.0,
            estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
            hasReceivedSignal: false
        )
    }

    /// True ONLY when the CoreAudio tap is running and actively receiving audio from TubeGuide's
    /// WebKit GPU process (so `WKWebView` should keep `<video>.volume = 1.0` while our post-limiter
    /// master volume controls output level).
    public var isActivelyProcessingAudio: Bool {
        snapshot.status.isActive && snapshot.hasReceivedSignal
    }

    // MARK: - Reconciliation & Lifecycle

    private var needsDSPProcessing: Bool {
        desiredPlaybackActive && (desiredAudioMode != .off || desiredSpeechMode != .off)
    }

    private func reconcileTapState() {
        guard needsDSPProcessing else {
            monitorTask?.cancel()
            monitorTask = nil
            teardownTap()
            publishSnapshot(
                status: .idle,
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        if isPermissionBlocked {
            teardownTap()
            publishSnapshot(
                status: .permissionRequired(
                    "Allow TubeGuide in System Settings → Privacy & Security → Screen & System Audio Recording (System Audio Recording Only), then retry."
                ),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        guard #available(macOS 14.2, *) else {
            publishSnapshot(
                status: .unavailable("macOS 14.2 or newer is required for native studio audio processing."),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        ensureMonitorLoop()
        attemptStartOrRefreshTapIfNeeded()
    }

    private func ensureMonitorLoop() {
        guard monitorTask == nil else { return }
        monitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let intervalNs: UInt64 = (self?.snapshot.hasReceivedSignal == true)
                    ? 1_000_000_000 // 1 Hz lightweight monitor once active & locked on
                    : 500_000_000   // 2 Hz fast attach while waiting for WebKit.GPU
                try? await Task.sleep(nanoseconds: intervalNs)
                guard let self, !Task.isCancelled else { break }
                self.pollMonitorTick()
            }
        }
    }

    private func pollMonitorTick() {
        guard needsDSPProcessing, !isPermissionBlocked else {
            reconcileTapState()
            return
        }

        if #available(macOS 14.2, *) {
            attemptStartOrRefreshTapIfNeeded()
        }

        guard let proc = processor else { return }
        let measured = proc.currentTelemetry()

        // Guard against macOS TCC "Don't Allow" returning silent zeros while the tap looks started:
        // If playback is actively playing, unmuted, volume > 2%, and we STILL received zero audio
        // after 4.0 seconds, release the tap and fall back cleanly to native player audio!
        if !measured.hasReceivedSignal,
           desiredVideoPlaying,
           !desiredMuted,
           desiredVolume > 0.02,
           let started = tapStartedAt,
           Date().timeIntervalSince(started) > 4.0 {
            isPermissionBlocked = true
            teardownTap()
            publishSnapshot(
                status: .permissionRequired(
                    "macOS blocked audio tap capture. Enable TubeGuide under Privacy & Security → System Audio Recording Only, then click Retry."
                ),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        publishSnapshot(
            status: .active,
            gainDb: measured.telemetry.gainDb,
            estimatedLUFS: measured.telemetry.estimatedLUFS,
            hasReceivedSignal: measured.hasReceivedSignal
        )
    }

    @available(macOS 14.2, *)
    private func attemptStartOrRefreshTapIfNeeded() {
        let currentProcesses = Self.discoverTubeGuideAudioProcessObjects()
        let currentOutputUID = Self.defaultOutputDeviceUID()

        guard !currentProcesses.isEmpty else {
            if aggregateDeviceID == AudioObjectID(kAudioObjectUnknown) {
                publishSnapshot(
                    status: .waitingForAudioProcess,
                    gainDb: 0.0,
                    estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                    hasReceivedSignal: false
                )
            }
            return
        }

        guard let outputUID = currentOutputUID, !outputUID.isEmpty else {
            publishSnapshot(
                status: .unavailable("No default audio output device found."),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        let processSet = Set(currentProcesses)
        let alreadyRunningSame = (aggregateDeviceID != AudioObjectID(kAudioObjectUnknown))
            && (processSet == tappedProcessIDs)
            && (outputUID == tappedOutputDeviceUID)

        if alreadyRunningSame {
            return
        }

        // Rebuild tap cleanly when WebKit spawns a new GPU helper process or user changes output device.
        teardownTap()

        let tapDesc = CATapDescription(stereoMixdownOfProcesses: currentProcesses)
        tapDesc.name = "TubeGuide Studio Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
            if tapStatus == OSStatus(kAudioHardwareNotRunningError) || tapStatus == -66748 {
                isPermissionBlocked = true
                publishSnapshot(
                    status: .permissionRequired(
                        "Grant System Audio Recording permission to enable macOS loudness normalization & AI speech restoration."
                    ),
                    gainDb: 0.0,
                    estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                    hasReceivedSignal: false
                )
            } else {
                publishSnapshot(
                    status: .unavailable("CoreAudio tap failed (OSStatus \(tapStatus))."),
                    gainDb: 0.0,
                    estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                    hasReceivedSignal: false
                )
            }
            return
        }

        guard let tapUID = Self.stringProperty(objectID: newTapID, selector: kAudioTapPropertyUID), !tapUID.isEmpty else {
            AudioHardwareDestroyProcessTap(newTapID)
            publishSnapshot(
                status: .unavailable("Could not read CoreAudio tap UID."),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TubeGuide Studio Audio Engine",
            kAudioAggregateDeviceUIDKey: "com.astundzia.tubeguide.studio-agg.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUID
                ]
            ]
        ]

        var newAggID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(newTapID)
            publishSnapshot(
                status: .unavailable("Could not create CoreAudio aggregate device (OSStatus \(aggStatus))."),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        let nominalRate = Self.nominalSampleRate(deviceID: newAggID) ?? 48_000.0
        let subDeviceInputBuffers = Self.defaultOutputInputBufferCount()
        let newProcessor = MacStudioAudioProcessor(
            sampleRate: nominalRate,
            tapInputBufferOffset: subDeviceInputBuffers
        )
        newProcessor.setAudioMode(desiredAudioMode)
        newProcessor.setSpeechEnhancementMode(desiredSpeechMode)
        newProcessor.setContentLoudnessDb(desiredContentLoudnessDb)
        newProcessor.setVolume(desiredVolume)
        newProcessor.setMuted(desiredMuted)

        let retainedRef = Unmanaged.passRetained(newProcessor)
        var newIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcID(
            newAggID,
            macStudioCoreAudioIOProc,
            retainedRef.toOpaque(),
            &newIOProcID
        )
        guard ioStatus == noErr, let validIOProc = newIOProcID else {
            retainedRef.release()
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            publishSnapshot(
                status: .unavailable("Could not create CoreAudio IOProc (OSStatus \(ioStatus))."),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        let startStatus = AudioDeviceStart(newAggID, validIOProc)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(newAggID, validIOProc)
            retainedRef.release()
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            publishSnapshot(
                status: .unavailable("Could not start CoreAudio studio device (OSStatus \(startStatus))."),
                gainDb: 0.0,
                estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
                hasReceivedSignal: false
            )
            return
        }

        self.tapID = newTapID
        self.aggregateDeviceID = newAggID
        self.ioProcID = validIOProc
        self.ioProcProcessorRef = retainedRef
        self.processor = newProcessor
        self.tappedProcessIDs = processSet
        self.tappedOutputDeviceUID = outputUID
        self.tapStartedAt = Date()

        publishSnapshot(
            status: .active,
            gainDb: 0.0,
            estimatedLUFS: AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS,
            hasReceivedSignal: false
        )
    }

    private func teardownTap() {
        if let procID = ioProcID, aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil
        ioProcProcessorRef?.release()
        ioProcProcessorRef = nil

        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != AudioObjectID(kAudioObjectUnknown) {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }

        processor = nil
        tappedProcessIDs.removeAll()
        tappedOutputDeviceUID = nil
        tapStartedAt = nil
    }

    private func publishSnapshot(
        status: MacAudioEngineStatus,
        gainDb: Double,
        estimatedLUFS: Double,
        hasReceivedSignal: Bool
    ) {
        let next = MacAudioEngineSnapshot(
            status: status,
            audioMode: desiredAudioMode,
            speechEnhancementMode: desiredSpeechMode,
            gainDb: gainDb,
            estimatedLUFS: estimatedLUFS,
            isSoundIsolationUnitLoaded: processor?.isSoundIsolationAvailable ?? false,
            isSpeechEQLoaded: processor?.isSpeechEQAvailable ?? false,
            hasReceivedSignal: hasReceivedSignal
        )
        if next != snapshot {
            snapshot = next
            onSnapshotChanged?(next)
        }
    }

    // MARK: - CoreAudio Process Discovery & Property Helpers

    private typealias ResponsibilityFn = @convention(c) (pid_t) -> pid_t

    private nonisolated static let lookupResponsiblePID: ResponsibilityFn? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let sym = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(sym, to: ResponsibilityFn.self)
    }()

    /// Returns all CoreAudio `AudioObjectID`s belonging to TubeGuide or its attributed helper
    /// processes (specifically `com.apple.WebKit.GPU` spawned on TubeGuide's behalf).
    public nonisolated static func discoverTubeGuideAudioProcessObjects(
        ownerPID: pid_t = getpid()
    ) -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &byteSize) == noErr,
              byteSize > 0 else {
            return []
        }

        let count = Int(byteSize) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &byteSize, &objects) == noErr else {
            return []
        }

        var matched: [AudioObjectID] = []
        for objID in objects {
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid) == noErr, pid > 0 else {
                continue
            }

            if pid == ownerPID {
                matched.append(objID)
                continue
            }
            if let respFn = lookupResponsiblePID, respFn(pid) == ownerPID {
                matched.append(objID)
            }
        }
        return matched
    }

    private nonisolated static func defaultOutputDeviceUID() -> String? {
        guard let deviceID = defaultOutputDeviceID() else { return nil }
        return stringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    private nonisolated static func defaultOutputDeviceID() -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    /// Returns how many input `AudioBuffer`s the default output hardware device itself exposes
    /// (0 for pure DACs/speakers, >= 1 for combined headsets/displays with microphones) so the
    /// aggregate device IOProc skips subdevice mic buffers and reads strictly from the Process Tap.
    private nonisolated static func defaultOutputInputBufferCount() -> Int {
        guard let deviceID = defaultOutputDeviceID() else { return 0 }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &byteSize) == noErr,
              byteSize >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(byteSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &byteSize, raw) == noErr else {
            return 0
        }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.count
    }

    private nonisolated static func nominalSampleRate(deviceID: AudioObjectID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr,
              rate.isFinite, rate >= 8_000.0 else {
            return nil
        }
        return rate
    }

    private nonisolated static func stringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedString: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &unmanagedString)
        guard status == noErr, let cfStr = unmanagedString?.takeRetainedValue() else {
            return nil
        }
        return cfStr as String
    }
}
#endif
