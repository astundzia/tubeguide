#if os(macOS)
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import os
import Security
import TubeGuideAtomics
import TubeGuideDomain

// MARK: - Native Audio Engine Status

/// Live lifecycle status for the macOS CoreAudio Process Tap studio DSP engine.
public enum MacAudioEngineStatus: Sendable, Equatable {
    case idle
    case waitingForAudioProcess
    case probingSignal
    case active
    case permissionRequired(String)
    case unavailable(String)

    public var displayLabel: String {
        switch self {
        case .idle:
            return "Standby (native player audio)"
        case .waitingForAudioProcess:
            return "Waiting for YouTube playback…"
        case .probingSignal:
            return "Verifying macOS audio capture…"
        case .active:
            return "Active (CoreAudio Studio DSP)"
        case .permissionRequired:
            return "System Audio Recording permission needed"
        case .unavailable(let reason):
            return "Unavailable: \(reason)"
        }
    }

    public var detailMessage: String? {
        switch self {
        case .permissionRequired(let message):
            return message
        case .unavailable(let reason):
            return reason
        default:
            return nil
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
    public var tappedProcessCount: Int
    public var tappedProcessPIDs: [pid_t]
    public var sampleRate: Double
    public var outputDeviceName: String?
    public var tapInputBufferOffset: Int
    public var ioProcCallbackCount: UInt64
    public var lastInputPeakDbfs: Double
    public var lastOutputPeakDbfs: Double
    public var lastOSStatus: OSStatus
    public var isAdHocSigned: Bool

    public init(
        status: MacAudioEngineStatus = .idle,
        audioMode: AudioNormalizationMode = .off,
        speechEnhancementMode: SpeechEnhancementMode = .off,
        gainDb: Double = 0.0,
        estimatedLUFS: Double = ConfigConstants.audioNormTargetLUFS,
        isSoundIsolationUnitLoaded: Bool = false,
        isSpeechEQLoaded: Bool = false,
        hasReceivedSignal: Bool = false,
        tappedProcessCount: Int = 0,
        tappedProcessPIDs: [pid_t] = [],
        sampleRate: Double = 0.0,
        outputDeviceName: String? = nil,
        tapInputBufferOffset: Int = 0,
        ioProcCallbackCount: UInt64 = 0,
        lastInputPeakDbfs: Double = LoudnessEnvelopeProcessor.silenceFloorDbfs,
        lastOutputPeakDbfs: Double = LoudnessEnvelopeProcessor.silenceFloorDbfs,
        lastOSStatus: OSStatus = noErr,
        isAdHocSigned: Bool = false
    ) {
        self.status = status
        self.audioMode = audioMode
        self.speechEnhancementMode = speechEnhancementMode
        self.gainDb = gainDb
        self.estimatedLUFS = estimatedLUFS
        self.isSoundIsolationUnitLoaded = isSoundIsolationUnitLoaded
        self.isSpeechEQLoaded = isSpeechEQLoaded
        self.hasReceivedSignal = hasReceivedSignal
        self.tappedProcessCount = tappedProcessCount
        self.tappedProcessPIDs = tappedProcessPIDs
        self.sampleRate = sampleRate
        self.outputDeviceName = outputDeviceName
        self.tapInputBufferOffset = tapInputBufferOffset
        self.ioProcCallbackCount = ioProcCallbackCount
        self.lastInputPeakDbfs = lastInputPeakDbfs
        self.lastOutputPeakDbfs = lastOutputPeakDbfs
        self.lastOSStatus = lastOSStatus
        self.isAdHocSigned = isAdHocSigned
    }
}

// MARK: - Process Discovery Candidate (Pure Testable Filtering)

/// Metadata for a single CoreAudio process object inspected during WebKit audio process discovery.
public struct AudioProcessCandidate: Sendable, Equatable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let responsiblePID: pid_t?
    public let bundleID: String?
    public let isRunningOutput: Bool

    public init(
        objectID: AudioObjectID,
        pid: pid_t,
        responsiblePID: pid_t?,
        bundleID: String?,
        isRunningOutput: Bool = false
    ) {
        self.objectID = objectID
        self.pid = pid
        self.responsiblePID = responsiblePID
        self.bundleID = bundleID
        self.isRunningOutput = isRunningOutput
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
        guard capacity > 0,
              durationSec.isFinite, durationSec > 0.0,
              meanSquare.isFinite, meanSquare >= 0.0 else { return }

        let safeMeanSq = min(meanSquare, 256.0)

        if count == capacity {
            let evicted = buffer[head]
            totalDurationSec = max(0.0, totalDurationSec - evicted.durationSec)
            weightedEnergySum = max(0.0, weightedEnergySum - (evicted.meanSquare * evicted.durationSec))
            head = (head + 1) % capacity
            count -= 1
        }

        let tail = (head + count) % capacity
        buffer[tail] = Entry(meanSquare: safeMeanSq, durationSec: durationSec)
        count += 1
        totalDurationSec += durationSec
        weightedEnergySum += safeMeanSq * durationSec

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
        if resyncCounter >= Self.resyncIntervalBlocks || !weightedEnergySum.isFinite || !totalDurationSec.isFinite {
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
        guard totalDurationSec > 0.0, weightedEnergySum.isFinite else {
            return LoudnessEnvelopeProcessor.silenceFloorDbfs
        }
        let meanSq = max(0.0, weightedEnergySum / totalDurationSec)
        return LoudnessEnvelopeProcessor.linearToDb(sqrt(meanSq))
    }
}

// MARK: - Zero-ARC POD AudioUnit Render Callback Bridge

private struct AURenderInputState {
    var sourceLeft: UnsafePointer<Float>? = nil
    var sourceRight: UnsafePointer<Float>? = nil
    var sourceFrames: UInt32 = 0
    var consumedFrames: UInt32 = 0
    var zeroScratchLeft: UnsafeMutablePointer<Float>? = nil
    var zeroScratchRight: UnsafeMutablePointer<Float>? = nil
    var zeroScratchCapacity: UInt32 = 0
}

private let macStudioAUInputCallback: AURenderCallback = {
    inRefCon, _, _, _, inNumberFrames, ioData in
    guard let ioData else { return noErr }
    let state = inRefCon.assumingMemoryBound(to: AURenderInputState.self)
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    let frames = Int(inNumberFrames)
    let consumed = Int(state.pointee.consumedFrames)
    let totalSource = Int(state.pointee.sourceFrames)
    let remaining = max(0, totalSource - consumed)
    let copyFrames = min(frames, remaining)

    for ch in 0..<abl.count {
        let srcBase: UnsafePointer<Float>? = (ch == 0)
            ? state.pointee.sourceLeft
            : (state.pointee.sourceRight ?? state.pointee.sourceLeft)
        let requestedBytes = frames * MemoryLayout<Float>.size

        if let dstRaw = abl[ch].mData {
            let maxDstBytes = Int(abl[ch].mDataByteSize)
            let safeFrames = maxDstBytes > 0
                ? min(frames, maxDstBytes / MemoryLayout<Float>.size)
                : frames
            let safeCopy = min(copyFrames, safeFrames)
            let dst = dstRaw.assumingMemoryBound(to: Float.self)
            if let srcBase, safeCopy > 0 {
                dst.update(from: srcBase.advanced(by: consumed), count: safeCopy)
                if safeCopy < safeFrames {
                    dst.advanced(by: safeCopy).initialize(repeating: 0.0, count: safeFrames - safeCopy)
                }
            } else if safeFrames > 0 {
                dst.initialize(repeating: 0.0, count: safeFrames)
            }
            abl[ch].mDataByteSize = UInt32(safeFrames * MemoryLayout<Float>.size)
        } else {
            // Pull-model zero-copy fallback when an AU asks the callback to supply mData.
            if let srcBase, copyFrames == frames {
                abl[ch].mData = UnsafeMutableRawPointer(mutating: srcBase.advanced(by: consumed))
                abl[ch].mDataByteSize = UInt32(requestedBytes)
            } else if let scratch = (ch == 0 ? state.pointee.zeroScratchLeft : state.pointee.zeroScratchRight),
                      frames <= Int(state.pointee.zeroScratchCapacity) {
                memset(scratch, 0, requestedBytes)
                abl[ch].mData = UnsafeMutableRawPointer(scratch)
                abl[ch].mDataByteSize = UInt32(requestedBytes)
            } else {
                abl[ch].mDataByteSize = 0
            }
        }
    }

    state.pointee.consumedFrames = UInt32(min(totalSource, consumed + copyFrames))
    return noErr
}

// MARK: - Real-Time macOS Studio Audio Processor

/// Real-time, zero-allocation stereo studio audio processor combining:
/// 1. Apple on-device neural `AUSoundIsolation` (`aufx`/`vois`/`appl`) for background noise/hum/reverb removal.
/// 2. 5-band `AUNBandEQ` Speech Restoration EQ (HPF rumble cut, room-mud notch, vocal presence + consonant air, hiss LPF).
/// 3. `AUDynamicsProcessor` leveling compressor positioned *before* RMS metering so AGC converges true output loudness to target LUFS.
/// 4. 3-stage Broadcast Loudness Normalization (YouTube pre-gain + 400ms/3000ms RMS AGC + `+1 dB` pre-gained `AUPeakLimiter` scaled to `-1.0 dBFS` for 0% THD).
/// 5. Post-limiter smooth master volume, mute ramp, and unmuted-TCC-probe output gate.
///
/// Designed for both live CoreAudio Process Tap IOProcs and deterministic offline unit testing.
public final class MacStudioAudioProcessor: @unchecked Sendable {
    public static let maxSupportedFrames: Int = 4096
    /// Sustained peak threshold (~ -72 dBFS) used to confirm genuine audio vs. digital zeros or dither noise.
    public static let audibleSignalPeakThreshold: Float = 2.5e-4
    /// Consecutive audible blocks required before promoting an unmuted TCC probe to `.mutedWhenTapped`.
    public static let requiredAudibleBlocksForLock: UInt32 = 5

    // Apple AUSoundIsolation component subtype ('vois') & parameter IDs (verified via auval)
    private static let soundIsolationSubType: OSType = 0x766F6973 // 'vois'
    private static let soundIsolationWetDryParam: AudioUnitParameterID = 0 // -100...100 (%)
    private static let soundIsolationSoundTypeParam: AudioUnitParameterID = 1 // 0...1 (1.0 = Voice)
    private static let brickwallCeilingLinear: Float = Float(LoudnessEnvelopeProcessor.dbToLinear(-1.0)) // ~0.89125
    private static let inputSanitizeCeiling: Float = 16.0 // +24 dBFS safety clamp before AUs

    public let sampleRate: Double
    public let isSoundIsolationAvailable: Bool
    public let isSpeechEQAvailable: Bool
    public let isDynamicsAvailable: Bool
    public let isPeakLimiterAvailable: Bool
    public let effectiveMaxFrames: Int

    private struct DesiredConfig {
        var audioMode: AudioNormalizationMode = .standardBroadcast
        var speechMode: SpeechEnhancementMode = .off
        var contentLoudnessDb: Double? = nil
        var maxBoostDb: Double = 6.0
        var volume: Float = 1.0
        var isMuted: Bool = false
        var outputEnabled: Bool = true
        var resetGeneration: UInt64 = 0
    }

    public struct MeasuredSnapshot: Sendable, Equatable {
        public var telemetry: AudioDSPTelemetry
        public var hasReceivedSignal: Bool
        public var consecutiveAudibleInputBlocks: UInt32
        public var lastInputPeak: Float
        public var lastOutputPeak: Float
        public var ioProcCallbackCount: UInt64
    }

    private struct MeasuredTelemetry {
        var gainDb: Double = 0.0
        var estimatedLUFS: Double = ConfigConstants.audioNormTargetLUFS
        var audioMode: AudioNormalizationMode = .standardBroadcast
        var speechMode: SpeechEnhancementMode = .off
        var hasReceivedSignal: Bool = false
        var consecutiveAudibleInputBlocks: UInt32 = 0
        var lastInputPeak: Float = 0.0
        var lastOutputPeak: Float = 0.0
        var ioProcCallbackCount: UInt64 = 0
    }

    private let configLock: OSAllocatedUnfairLock<DesiredConfig>
    private let telemetryLock = OSAllocatedUnfairLock(initialState: MeasuredTelemetry())
    private let tapInputBufferOffset: Int
    private let smoothGainAlpha: Float
    private let smoothVolumeAlpha: Float

    // AudioUnits owned strictly by the render thread (except init/deinit)
    private var soundIsolationUnit: AudioUnit?
    private var speechEQUnit: AudioUnit?
    private var dynamicsUnit: AudioUnit?
    private var peakLimiterUnit: AudioUnit?

    // Zero-ARC POD callback state & C-ABI-compliant 2-buffer AudioBufferList
    private let inputStatePtr: UnsafeMutablePointer<AURenderInputState>
    private let zeroScratchLeft: UnsafeMutablePointer<Float>
    private let zeroScratchRight: UnsafeMutablePointer<Float>
    private let renderABL: UnsafeMutableAudioBufferListPointer

    // Pre-allocated ping-pong stereo non-interleaved buffers
    private let pingLeft: UnsafeMutablePointer<Float>
    private let pingRight: UnsafeMutablePointer<Float>
    private let pongLeft: UnsafeMutablePointer<Float>
    private let pongRight: UnsafeMutablePointer<Float>

    // Render-thread-only cached state (never accessed from non-RT threads after init)
    private var cachedConfig: DesiredConfig
    private var appliedAudioMode: AudioNormalizationMode
    private var appliedSpeechMode: SpeechEnhancementMode
    private var appliedMaxBoostDb: Double
    private var appliedResetGeneration: UInt64 = 0
    private var appliedContentLoudnessDb: Double? = nil
    private var hasAppliedInitialVideoPreGain: Bool = false
    private var wasSpeechActive: Bool
    private var wasDynamicsActive: Bool
    private var wasLimiterActive: Bool
    private var wasOutputEnabledRender: Bool
    private var sampleTimeCursor: Float64 = 0.0
    private var preGainDb: Double = 0.0
    private var agcGainDb: Double = 0.0
    private var smoothedLinearGain: Float = 1.0
    private var smoothedMasterVolume: Float = 1.0
    private var hasInitializedMasterVolume: Bool = false
    private var consecutiveSilentChunks: UInt32 = 0
    private var momentaryRing: MacEnergyRing
    private var shortTermRing: MacEnergyRing
    private var hasReceivedSignalRender: Bool = false
    private var consecutiveAudibleInputBlocksRender: UInt32 = 0
    private var ioProcCallbackCountRender: UInt64 = 0

    public init(
        sampleRate: Double = 48_000.0,
        tapInputBufferOffset: Int = 0,
        initialAudioMode: AudioNormalizationMode = .standardBroadcast,
        initialSpeechMode: SpeechEnhancementMode = .off,
        initialMaxBoostDb: Double = 6.0,
        initialVolume: Double = 1.0,
        initialMuted: Bool = false,
        initialOutputEnabled: Bool = true
    ) {
        let safeRate = (sampleRate.isFinite && sampleRate >= 8_000.0) ? sampleRate : 48_000.0
        self.sampleRate = safeRate
        self.tapInputBufferOffset = max(0, tapInputBufferOffset)
        self.smoothGainAlpha = Float(1.0 - exp(-1.0 / max(1.0, safeRate * 0.015)))
        self.smoothVolumeAlpha = Float(1.0 - exp(-1.0 / max(1.0, safeRate * 0.012)))

        let clampedVol = initialVolume.isFinite ? Float(min(1.0, max(0.0, initialVolume))) : 1.0
        let clampedMaxBoost = initialMaxBoostDb.isFinite
            ? min(ConfigConstants.audioNormMaxMakeupGainDb, max(0.0, initialMaxBoostDb))
            : 6.0
        let initCfg = DesiredConfig(
            audioMode: initialAudioMode,
            speechMode: initialSpeechMode,
            contentLoudnessDb: nil,
            maxBoostDb: clampedMaxBoost,
            volume: clampedVol,
            isMuted: initialMuted,
            outputEnabled: initialOutputEnabled,
            resetGeneration: 0
        )
        self.configLock = OSAllocatedUnfairLock(initialState: initCfg)
        self.cachedConfig = initCfg
        self.appliedAudioMode = initialAudioMode
        self.appliedSpeechMode = initialSpeechMode
        self.appliedMaxBoostDb = clampedMaxBoost
        let initProfile = AudioDSPProfile.profile(for: initialAudioMode)
        self.wasSpeechActive = initialSpeechMode != .off
        self.wasDynamicsActive = initProfile.levelingCompressor.enabled || initialSpeechMode == .dialogueClarity
        self.wasLimiterActive = initProfile.brickwallLimiter.enabled || initialSpeechMode != .off
        self.wasOutputEnabledRender = initialOutputEnabled

        self.pingLeft = .allocate(capacity: Self.maxSupportedFrames)
        self.pingRight = .allocate(capacity: Self.maxSupportedFrames)
        self.pongLeft = .allocate(capacity: Self.maxSupportedFrames)
        self.pongRight = .allocate(capacity: Self.maxSupportedFrames)
        self.zeroScratchLeft = .allocate(capacity: Self.maxSupportedFrames)
        self.zeroScratchRight = .allocate(capacity: Self.maxSupportedFrames)
        self.pingLeft.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.pingRight.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.pongLeft.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.pongRight.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.zeroScratchLeft.initialize(repeating: 0, count: Self.maxSupportedFrames)
        self.zeroScratchRight.initialize(repeating: 0, count: Self.maxSupportedFrames)

        self.inputStatePtr = .allocate(capacity: 1)
        self.inputStatePtr.initialize(to: AURenderInputState(
            sourceLeft: nil,
            sourceRight: nil,
            sourceFrames: 0,
            consumedFrames: 0,
            zeroScratchLeft: self.zeroScratchLeft,
            zeroScratchRight: self.zeroScratchRight,
            zeroScratchCapacity: UInt32(Self.maxSupportedFrames)
        ))

        self.renderABL = AudioBufferList.allocate(maximumBuffers: 2)
        self.renderABL[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        self.renderABL[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)

        self.momentaryRing = MacEnergyRing(capacity: 512)
        self.shortTermRing = MacEnergyRing(capacity: 2048)

        let refCon = UnsafeMutableRawPointer(self.inputStatePtr)

        let isoResult = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: Self.soundIsolationSubType,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: refCon
        )
        let eqResult = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: kAudioUnitSubType_NBandEQ,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: refCon,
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
        let dynResult = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: kAudioUnitSubType_DynamicsProcessor,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: refCon
        )
        let limResult = Self.createConfiguredAudioUnit(
            type: kAudioUnitType_Effect,
            subType: kAudioUnitSubType_PeakLimiter,
            sampleRate: safeRate,
            maxFrames: UInt32(Self.maxSupportedFrames),
            inputRefCon: refCon
        )

        self.soundIsolationUnit = isoResult.unit
        self.speechEQUnit = eqResult.unit
        self.dynamicsUnit = dynResult.unit
        self.peakLimiterUnit = limResult.unit

        let unitCaps = [isoResult.effectiveMaxFrames, eqResult.effectiveMaxFrames, dynResult.effectiveMaxFrames, limResult.effectiveMaxFrames]
            .compactMap { $0 }
            .filter { $0 > 0 }
        let minCap = unitCaps.min().map(Int.init) ?? Self.maxSupportedFrames
        self.effectiveMaxFrames = max(64, min(Self.maxSupportedFrames, minCap))

        self.isSoundIsolationAvailable = self.soundIsolationUnit != nil
        self.isSpeechEQAvailable = self.speechEQUnit != nil
        self.isDynamicsAvailable = self.dynamicsUnit != nil
        self.isPeakLimiterAvailable = self.peakLimiterUnit != nil

        // Apply initial AU parameters once on init so frame 0 needs zero RT reconfiguration.
        configureSoundIsolation(for: initialSpeechMode)
        initializeSpeechEQFilterTypes()
        configureSpeechEQ(for: initialSpeechMode, audioMode: initialAudioMode)
        configureDynamics(audioMode: initialAudioMode, speechMode: initialSpeechMode)
        configurePeakLimiter()
    }

    deinit {
        // Dispose all AudioUnits FIRST before freeing POD input state & buffers.
        Self.disposeAudioUnit(&soundIsolationUnit)
        Self.disposeAudioUnit(&speechEQUnit)
        Self.disposeAudioUnit(&dynamicsUnit)
        Self.disposeAudioUnit(&peakLimiterUnit)
        inputStatePtr.deinitialize(count: 1)
        inputStatePtr.deallocate()
        free(renderABL.unsafeMutablePointer)
        momentaryRing.deallocate()
        shortTermRing.deallocate()
        zeroScratchLeft.deallocate()
        zeroScratchRight.deallocate()
        pingLeft.deallocate()
        pingRight.deallocate()
        pongLeft.deallocate()
        pongRight.deallocate()
    }

    // MARK: - Thread-Safe Control API (Called from Main/App Thread)

    public func updateConfig(
        audioMode: AudioNormalizationMode,
        speechMode: SpeechEnhancementMode,
        maxBoostDb: Double? = nil,
        volume: Double,
        isMuted: Bool,
        outputEnabled: Bool? = nil
    ) {
        let clamped = volume.isFinite ? Float(min(1.0, max(0.0, volume))) : 1.0
        configLock.withLock { state in
            state.audioMode = audioMode
            state.speechMode = speechMode
            if let maxBoostDb, maxBoostDb.isFinite {
                state.maxBoostDb = min(ConfigConstants.audioNormMaxMakeupGainDb, max(0.0, maxBoostDb))
            }
            state.volume = clamped
            state.isMuted = isMuted
            if let outputEnabled {
                state.outputEnabled = outputEnabled
            }
        }
    }

    public func setMaxBoostDb(_ maxBoostDb: Double) {
        let clamped = maxBoostDb.isFinite
            ? min(ConfigConstants.audioNormMaxMakeupGainDb, max(0.0, maxBoostDb))
            : 6.0
        configLock.withLock { $0.maxBoostDb = clamped }
    }

    public func setAudioMode(_ mode: AudioNormalizationMode) {
        configLock.withLock { $0.audioMode = mode }
    }

    public func setSpeechEnhancementMode(_ mode: SpeechEnhancementMode) {
        configLock.withLock { $0.speechMode = mode }
    }

    public func setContentLoudnessDb(_ contentLoudnessDb: Double?) {
        let normalized: Double? = {
            if let value = contentLoudnessDb, value.isFinite {
                return value
            }
            return nil
        }()
        configLock.withLock { $0.contentLoudnessDb = normalized }
    }

    public func setVolume(_ volume: Double) {
        let clamped = volume.isFinite ? Float(min(1.0, max(0.0, volume))) : 1.0
        configLock.withLock { $0.volume = clamped }
    }

    public func setMuted(_ muted: Bool) {
        configLock.withLock { $0.isMuted = muted }
    }

    public func setOutputEnabled(_ enabled: Bool) {
        configLock.withLock { $0.outputEnabled = enabled }
    }

    public func resetForNewVideo() {
        configLock.withLock {
            $0.contentLoudnessDb = nil
            $0.resetGeneration &+= 1
        }
    }

    public func currentTelemetry() -> (telemetry: AudioDSPTelemetry, hasReceivedSignal: Bool, lastInputPeak: Float) {
        let snap = currentMeasuredSnapshot()
        return (snap.telemetry, snap.hasReceivedSignal, snap.lastInputPeak)
    }

    public func currentMeasuredSnapshot() -> MeasuredSnapshot {
        let snap = telemetryLock.withLock { $0 }
        return MeasuredSnapshot(
            telemetry: AudioDSPTelemetry(
                gainDb: snap.gainDb,
                estimatedLUFS: snap.estimatedLUFS,
                mode: snap.audioMode
            ),
            hasReceivedSignal: snap.hasReceivedSignal,
            consecutiveAudibleInputBlocks: snap.consecutiveAudibleInputBlocks,
            lastInputPeak: snap.lastInputPeak,
            lastOutputPeak: snap.lastOutputPeak,
            ioProcCallbackCount: snap.ioProcCallbackCount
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
        if let latest = configLock.withLockIfAvailable({ $0 }) {
            cachedConfig = latest
        }

        var offset = 0
        while offset < frameCount {
            let chunk = min(frameCount - offset, effectiveMaxFrames)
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

    /// Processes directly from CoreAudio `AudioBufferList`s (handles both interleaved and non-interleaved formats,
    /// multi-stream interfaces, strict per-buffer `mDataByteSize` bounds checking, and subdevice mic skipping).
    internal func processAudioBufferLists(
        inputList: UnsafePointer<AudioBufferList>?,
        outputList: UnsafeMutablePointer<AudioBufferList>?
    ) {
        ioProcCallbackCountRender &+= 1
        if let latest = configLock.withLockIfAvailable({ $0 }) {
            cachedConfig = latest
        }

        guard let outputList else { return }
        let outABL = UnsafeMutableAudioBufferListPointer(outputList)
        guard !outABL.isEmpty else { return }

        // Locate the first active output buffer (skipping disabled/0-byte streams).
        var primaryOutIdx: Int? = nil
        for i in 0..<outABL.count {
            if outABL[i].mData != nil && outABL[i].mNumberChannels > 0 && outABL[i].mDataByteSize > 0 {
                primaryOutIdx = i
                break
            }
        }
        guard let outIdx = primaryOutIdx else { return }

        let primaryOut = outABL[outIdx]
        let outChannelsPerBuf = Int(primaryOut.mNumberChannels)
        let totalOutFrames = Int(primaryOut.mDataByteSize) / (MemoryLayout<Float>.size * outChannelsPerBuf)
        guard totalOutFrames > 0 else { return }

        guard let inputList else {
            zeroOutput(outABL)
            publishSilentIOCallbackTelemetry()
            return
        }
        let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputList))
        // NEVER wrap tapInputBufferOffset back to 0: on duplex headsets/interfaces buffer 0 is the live mic!
        guard tapInputBufferOffset < inABL.count else {
            zeroOutput(outABL)
            publishSilentIOCallbackTelemetry()
            return
        }
        let inStart = tapInputBufferOffset
        let inCount = inABL.count - inStart

        // Determine interleaving strictly from each buffer's mNumberChannels (NOT abl.count == 1).
        let inPrimaryChannels = Int(inABL[inStart].mNumberChannels)
        let inInterleaved = (inPrimaryChannels >= 2)
        let inNonInterleavedStereo = (!inInterleaved && inCount >= 2 && inPrimaryChannels == 1 && Int(inABL[inStart + 1].mNumberChannels) == 1)
        let inMono = (!inInterleaved && !inNonInterleavedStereo && inPrimaryChannels == 1)

        let outInterleaved = (outChannelsPerBuf >= 2)
        let secondaryOutIdx: Int? = {
            guard !outInterleaved else { return nil }
            for i in (outIdx + 1)..<outABL.count {
                if outABL[i].mData != nil && outABL[i].mNumberChannels == 1 && outABL[i].mDataByteSize > 0 {
                    return i
                }
            }
            return nil
        }()

        // Zero any unused output buffers once before the chunk loop.
        for i in 0..<outABL.count {
            if i == outIdx || i == secondaryOutIdx { continue }
            if let raw = outABL[i].mData, outABL[i].mDataByteSize > 0 {
                memset(raw, 0, Int(outABL[i].mDataByteSize))
            }
        }

        // Compute strict available input frame capacities from each input buffer's mDataByteSize.
        let inFramesPrimary: Int = {
            guard inPrimaryChannels > 0, inABL[inStart].mData != nil else { return 0 }
            return Int(inABL[inStart].mDataByteSize) / (MemoryLayout<Float>.size * inPrimaryChannels)
        }()
        let inFramesRight: Int = {
            guard inNonInterleavedStereo, inABL[inStart + 1].mData != nil else { return 0 }
            return Int(inABL[inStart + 1].mDataByteSize) / MemoryLayout<Float>.size
        }()

        let outFramesRightCap: Int = {
            guard let rIdx = secondaryOutIdx, outABL[rIdx].mData != nil else { return 0 }
            return Int(outABL[rIdx].mDataByteSize) / MemoryLayout<Float>.size
        }()

        var frameOffset = 0
        while frameOffset < totalOutFrames {
            let chunk = min(totalOutFrames - frameOffset, effectiveMaxFrames)

            // 1. Copy/deinterleave bounds-checked input into `pingLeft`/`pingRight`
            if inInterleaved, let raw = inABL[inStart].mData {
                let avail = max(0, min(chunk, inFramesPrimary - frameOffset))
                let src = raw.assumingMemoryBound(to: Float.self)
                let stride = inPrimaryChannels
                for i in 0..<avail {
                    let base = (frameOffset + i) * stride
                    pingLeft[i] = src[base]
                    pingRight[i] = src[base + 1]
                }
                if avail < chunk {
                    pingLeft.advanced(by: avail).initialize(repeating: 0, count: chunk - avail)
                    pingRight.advanced(by: avail).initialize(repeating: 0, count: chunk - avail)
                }
            } else if inMono, let raw = inABL[inStart].mData {
                let avail = max(0, min(chunk, inFramesPrimary - frameOffset))
                if avail > 0 {
                    let src = raw.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                    pingLeft.update(from: src, count: avail)
                    pingRight.update(from: src, count: avail)
                }
                if avail < chunk {
                    pingLeft.advanced(by: avail).initialize(repeating: 0, count: chunk - avail)
                    pingRight.advanced(by: avail).initialize(repeating: 0, count: chunk - avail)
                }
            } else if inNonInterleavedStereo {
                let availL = (inABL[inStart].mData != nil) ? max(0, min(chunk, inFramesPrimary - frameOffset)) : 0
                let availR = (inABL[inStart + 1].mData != nil) ? max(0, min(chunk, inFramesRight - frameOffset)) : 0
                if let rawL = inABL[inStart].mData, availL > 0 {
                    let srcL = rawL.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                    pingLeft.update(from: srcL, count: availL)
                }
                if availL < chunk {
                    pingLeft.advanced(by: availL).initialize(repeating: 0, count: chunk - availL)
                }
                if let rawR = inABL[inStart + 1].mData, availR > 0 {
                    let srcR = rawR.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                    pingRight.update(from: srcR, count: availR)
                    if availR < chunk {
                        pingRight.advanced(by: availR).initialize(repeating: 0, count: chunk - availR)
                    }
                } else {
                    // Right buffer absent/empty: mirror Left instead of muting both channels.
                    pingRight.update(from: pingLeft, count: chunk)
                }
            } else {
                pingLeft.initialize(repeating: 0, count: chunk)
                pingRight.initialize(repeating: 0, count: chunk)
            }

            // 2. Run full studio DSP chain writing into `pongLeft`/`pongRight`
            processChunk(
                inputLeft: pingLeft,
                inputRight: pingRight,
                outputLeft: pongLeft,
                outputRight: pongRight,
                frameCount: chunk
            )

            // 3. Copy/interleave bounds-checked output to CoreAudio output buffers
            if outInterleaved, let raw = outABL[outIdx].mData {
                let dst = raw.assumingMemoryBound(to: Float.self)
                let stride = outChannelsPerBuf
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
            } else if let rIdx = secondaryOutIdx {
                if let rawL = outABL[outIdx].mData {
                    let dstL = rawL.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                    dstL.update(from: pongLeft, count: chunk)
                }
                if let rawR = outABL[rIdx].mData {
                    let writeR = max(0, min(chunk, outFramesRightCap - frameOffset))
                    if writeR > 0 {
                        let dstR = rawR.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                        dstR.update(from: pongRight, count: writeR)
                    }
                }
            } else if let rawMono = outABL[outIdx].mData {
                let dst = rawMono.assumingMemoryBound(to: Float.self).advanced(by: frameOffset)
                for i in 0..<chunk {
                    dst[i] = 0.5 * (pongLeft[i] + pongRight[i])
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
        let cfg = cachedConfig

        // Handle video-change resets safely on the render thread (fast Swift state reset;
        // AUs naturally settle in milliseconds without blocking AudioUnitReset on every switch).
        if cfg.resetGeneration != appliedResetGeneration {
            appliedResetGeneration = cfg.resetGeneration
            appliedContentLoudnessDb = nil
            hasAppliedInitialVideoPreGain = false
            preGainDb = 0.0
            agcGainDb = 0.0
            momentaryRing.reset()
            shortTermRing.reset()
        }

        let audioModeChanged = cfg.audioMode != appliedAudioMode
        let speechModeChanged = cfg.speechMode != appliedSpeechMode
        let maxBoostChanged = abs(cfg.maxBoostDb - appliedMaxBoostDb) > 0.01
        let profile = AudioDSPProfile.profile(for: cfg.audioMode)
        let speechActive = cfg.speechMode != .off
        let needsDynamics = profile.levelingCompressor.enabled || cfg.speechMode == .dialogueClarity
        let needsLimiter = profile.brickwallLimiter.enabled || speechActive
        let effectiveMaxBoost = profile.allowBoost ? min(profile.maxMakeupGainDb, cfg.maxBoostDb) : 0.0

        if speechModeChanged || audioModeChanged {
            if speechModeChanged {
                appliedSpeechMode = cfg.speechMode
                configureSoundIsolation(for: cfg.speechMode)
                wasSpeechActive = speechActive
            }
            configureSpeechEQ(for: cfg.speechMode, audioMode: cfg.audioMode)
            appliedAudioMode = cfg.audioMode
            configureDynamics(audioMode: cfg.audioMode, speechMode: cfg.speechMode)
            wasDynamicsActive = needsDynamics
            wasLimiterActive = needsLimiter

            if !profile.enabled {
                preGainDb = 0.0
                agcGainDb = 0.0
            }
        }
        if maxBoostChanged {
            appliedMaxBoostDb = cfg.maxBoostDb
        }

        // Recompute Stage 1 pre-gain whenever contentLoudnessDb, audioMode, or maxBoostDb changed.
        if audioModeChanged || maxBoostChanged || cfg.contentLoudnessDb != appliedContentLoudnessDb {
            appliedContentLoudnessDb = cfg.contentLoudnessDb
            let nextPreGain = LoudnessEnvelopeProcessor.initialPreGainDb(
                contentLoudnessDb: cfg.contentLoudnessDb,
                mode: cfg.audioMode,
                maxBoostDb: cfg.maxBoostDb
            )
            if !hasAppliedInitialVideoPreGain && cfg.contentLoudnessDb != nil {
                // First loudness telemetry for a newly loaded video: apply Stage 1 pre-gain cleanly
                // (smoothed over 15ms by `smoothedLinearGain`) rather than cancelling it out with AGC.
                hasAppliedInitialVideoPreGain = true
                preGainDb = nextPreGain
                agcGainDb = 0.0
            } else if abs(nextPreGain - preGainDb) > 0.05 {
                let totalBefore = min(effectiveMaxBoost, max(profile.minGainDb, preGainDb + agcGainDb))
                preGainDb = nextPreGain
                let agcUpper = profile.allowBoost ? (effectiveMaxBoost - preGainDb) : min(0.0, effectiveMaxBoost - preGainDb)
                let agcLower = profile.minGainDb - preGainDb
                agcGainDb = min(max(agcLower, agcUpper), max(min(agcLower, agcUpper), totalBefore - preGainDb))
            } else {
                preGainDb = nextPreGain
            }
        }

        // 1. Copy, sanitize, clamp input samples ONCE before ANY AudioUnit runs, and measure raw peak.
        // Prevents NaN/Inf from poisoning AUSoundIsolation (128ms blackout) or AUNBandEQ.
        var curL: UnsafeMutablePointer<Float> = pingLeft
        var curR: UnsafeMutablePointer<Float> = pingRight
        var altL: UnsafeMutablePointer<Float> = pongLeft
        var altR: UnsafeMutablePointer<Float> = pongRight

        var rawPeak: Float = 0.0
        let inCap = Self.inputSanitizeCeiling
        for i in 0..<frameCount {
            var sL = inputLeft[i]
            var sR = inputRight[i]
            if !sL.isFinite { sL = 0.0 }
            else if sL > inCap { sL = inCap }
            else if sL < -inCap { sL = -inCap }
            if !sR.isFinite { sR = 0.0 }
            else if sR > inCap { sR = inCap }
            else if sR < -inCap { sR = -inCap }
            curL[i] = sL
            curR[i] = sR
            let al = abs(sL)
            let ar = abs(sR)
            if al > rawPeak { rawPeak = al }
            if ar > rawPeak { rawPeak = ar }
        }

        let effectivePeakThreshold: Float = cfg.outputEnabled
            ? Self.audibleSignalPeakThreshold
            : max(2.0e-5, Self.audibleSignalPeakThreshold * max(0.05, cfg.volume))
        if rawPeak > effectivePeakThreshold {
            consecutiveSilentChunks = 0
            consecutiveAudibleInputBlocksRender = min(UInt32.max - 1, consecutiveAudibleInputBlocksRender + 1)
            if consecutiveAudibleInputBlocksRender >= Self.requiredAudibleBlocksForLock {
                hasReceivedSignalRender = true
            }
        } else {
            consecutiveAudibleInputBlocksRender = 0
            consecutiveSilentChunks = min(UInt32.max - 1, consecutiveSilentChunks + 1)
        }

        // When transitioning from Phase 1 unmuted probing (`outputEnabled == false`, where WebKit
        // attenuates the tapped stream by `desiredVolume`) to Phase 2 active playback (`outputEnabled == true`),
        // reset AGC and loudness rings so probe-attenuated levels never cause a promotion volume surge/dip.
        if cfg.outputEnabled != wasOutputEnabledRender {
            wasOutputEnabledRender = cfg.outputEnabled
            if cfg.outputEnabled {
                momentaryRing.reset()
                shortTermRing.reset()
                agcGainDb = 0.0
                let initialTotal = min(effectiveMaxBoost, max(profile.minGainDb, preGainDb))
                smoothedLinearGain = profile.enabled ? Float(LoudnessEnvelopeProcessor.dbToLinear(initialTotal)) : 1.0
            }
        }

        // Silence fast-path: once input has been digital zero for ~250ms and output is already muted/zero,
        // skip all 4 AudioUnits (including neural AUSoundIsolation) so paused/muted playback burns ~0% CPU.
        if rawPeak == 0.0 && consecutiveSilentChunks >= 20 {
            let targetVolume: Float = (!cfg.outputEnabled || cfg.isMuted) ? 0.0 : cfg.volume
            if !hasInitializedMasterVolume {
                smoothedMasterVolume = targetVolume
                hasInitializedMasterVolume = true
            } else {
                smoothedMasterVolume = targetVolume
            }
            memset(outputLeft, 0, frameCount * MemoryLayout<Float>.size)
            memset(outputRight, 0, frameCount * MemoryLayout<Float>.size)
            sampleTimeCursor += Float64(frameCount)
            let finalReceived = hasReceivedSignalRender
            let finalCallbacks = ioProcCallbackCountRender
            telemetryLock.withLockIfAvailable { state in
                state.audioMode = cfg.audioMode
                state.speechMode = cfg.speechMode
                state.hasReceivedSignal = finalReceived
                state.consecutiveAudibleInputBlocks = 0
                state.lastInputPeak = 0.0
                state.lastOutputPeak = 0.0
                state.ioProcCallbackCount = finalCallbacks
            }
            return
        }

        // 2. Stage A: Apple On-Device Neural AUSoundIsolation (when speech enhancement active)
        if speechActive, let isoUnit = soundIsolationUnit {
            if renderAudioUnit(
                isoUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                sanitizeStageOutput(left: altL, right: altR, frameCount: frameCount)
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        // 3. Stage B: 5-Band Speech Restoration Parametric EQ (when speech enhancement active)
        if speechActive, let eqUnit = speechEQUnit {
            if renderAudioUnit(
                eqUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                sanitizeStageOutput(left: altL, right: altR, frameCount: frameCount)
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        // 4. Stage C1: Pre-Gain + ITU-R BS.1770 Stereo-Summed RMS AGC (capped by user's `maxBoostDb`)
        // Running AGC BEFORE gentle dynamics leveling prevents AUDynamicsProcessor from squashing
        // normal -14 LUFS dialogue and tricking AGC into over-amplifying room noise.
        var reportedGainDb = 0.0
        var reportedLUFS = profile.targetLUFS

        if profile.enabled && cfg.outputEnabled {
            // Measure stereo energy sum in Double precision (BS.1770: -0.691 + 10*log10(meanSqL + meanSqR)).
            // Avoids the -2.32 dB stereo channel-averaging under-read that caused over-amplification.
            var sumSqL: Double = 0.0
            var sumSqR: Double = 0.0
            for i in 0..<frameCount {
                let dL = Double(curL[i])
                let dR = Double(curR[i])
                sumSqL += dL * dL
                sumSqR += dR * dR
            }

            let invFrames = 1.0 / Double(frameCount)
            // BS.1770 scale factor: 10^(-0.691 / 10) ≈ 0.8529 applied to stereo energy sum (zL + zR)
            let bs1770Energy = 0.8529037 * ((sumSqL + sumSqR) * invFrames)
            let frameDbfs = bs1770Energy > 1e-12
                ? max(LoudnessEnvelopeProcessor.silenceFloorDbfs, 10.0 * log10(bs1770Energy))
                : LoudnessEnvelopeProcessor.silenceFloorDbfs
            let dt = Double(frameCount) / sampleRate
            let momentaryLimit = Double(profile.momentaryWindowMs) / 1000.0
            let shortTermLimit = Double(profile.shortTermWindowMs) / 1000.0

            momentaryRing.push(meanSquare: bs1770Energy, durationSec: dt, windowLimitSec: momentaryLimit)
            // Gate out deep silence (< -46 dBFS) from the 3s short-term window so natural speech pauses
            // never pull short-term loudness artificially downward and cause over-boosting.
            if frameDbfs >= -46.0 {
                shortTermRing.push(meanSquare: bs1770Energy, durationSec: dt, windowLimitSec: shortTermLimit)
            }

            let rawMomentaryDbfs = momentaryRing.rmsDbfs()
            let rawShortTermDbfs = shortTermRing.rmsDbfs()

            let agcUpper = profile.allowBoost ? (effectiveMaxBoost - preGainDb) : min(0.0, effectiveMaxBoost - preGainDb)
            let agcLower = profile.minGainDb - preGainDb

            // Noise gate checks raw pre-gain momentary level so +preGainDb never lifts room hiss above gate.
            if rawMomentaryDbfs < profile.noiseGateDbfs {
                agcGainDb = min(max(agcLower, agcUpper), max(min(agcLower, agcUpper), agcGainDb))
            } else {
                let virtualMomentary = rawMomentaryDbfs + preGainDb
                let virtualShortTerm = (rawShortTermDbfs >= profile.noiseGateDbfs)
                    ? (rawShortTermDbfs + preGainDb)
                    : virtualMomentary
                agcGainDb = LoudnessEnvelopeProcessor.stepAGC(
                    currentGainDb: agcGainDb,
                    momentaryRmsDbfs: virtualMomentary,
                    shortTermRmsDbfs: virtualShortTerm,
                    deltaTimeSec: dt,
                    mode: cfg.audioMode,
                    minGainDb: agcLower,
                    maxGainDb: agcUpper,
                    upwardSlewDbPerSec: 1.0,
                    downwardSlewDbPerSec: 6.0,
                    deadbandDb: 0.6
                )
            }

            let totalGainDb = min(effectiveMaxBoost, max(profile.minGainDb, preGainDb + agcGainDb))
            let targetLinear = Float(LoudnessEnvelopeProcessor.dbToLinear(totalGainDb))
            let smoothAlpha = smoothGainAlpha

            for i in 0..<frameCount {
                smoothedLinearGain += (targetLinear - smoothedLinearGain) * smoothAlpha
                curL[i] *= smoothedLinearGain
                curR[i] *= smoothedLinearGain
            }

            reportedGainDb = totalGainDb
            let activeRawRms = max(rawMomentaryDbfs, rawShortTermDbfs)
            reportedLUFS = LoudnessEnvelopeProcessor.estimatedOutputLUFS(
                inputRmsDbfs: activeRawRms,
                appliedGainDb: totalGainDb,
                fallbackLUFS: profile.targetLUFS
            )
        } else {
            let smoothAlpha = smoothGainAlpha
            for i in 0..<frameCount {
                smoothedLinearGain += (1.0 - smoothedLinearGain) * smoothAlpha
                curL[i] *= smoothedLinearGain
                curR[i] *= smoothedLinearGain
            }
        }

        // 5. Stage C2: Gentle Post-AGC Leveling Dynamics (`AUDynamicsProcessor`)
        // Transparent threshold (-14 dB Standard / -18 dB Night) with 14 dB headroom preserves
        // natural vocal dynamics while gently catching loud peaks above dialogue level.
        if needsDynamics, let dynUnit = dynamicsUnit {
            if renderAudioUnit(
                dynUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                sanitizeStageOutput(left: altL, right: altR, frameCount: frameCount)
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        // 6. Stage C3: Brickwall Safety Limiter (`AUPeakLimiter` at +1 dB pre-gain, then scaled by -1 dB)
        // Maps -1.0 dBFS onto AUPeakLimiter's 0.0 dBFS lookahead ceiling for 0% THD and zero hard-clipping.
        if needsLimiter, let limUnit = peakLimiterUnit {
            if renderAudioUnit(
                limUnit,
                inL: curL,
                inR: curR,
                outL: altL,
                outR: altR,
                frameCount: frameCount
            ) {
                sanitizeStageOutput(left: altL, right: altR, frameCount: frameCount)
                let ceilingScale = Self.brickwallCeilingLinear
                for i in 0..<frameCount {
                    altL[i] *= ceilingScale
                    altR[i] *= ceilingScale
                }
                swap(&curL, &altL)
                swap(&curR, &altR)
            }
        }

        // 7. Stage D: Emergency -1.0 dBFS safety clamp + Smooth Master Volume / Mute / Probe Gate
        let targetVolume: Float = (!cfg.outputEnabled || cfg.isMuted) ? 0.0 : cfg.volume
        if !hasInitializedMasterVolume {
            smoothedMasterVolume = targetVolume
            hasInitializedMasterVolume = true
        }
        let volAlpha = smoothVolumeAlpha
        let ceiling = Self.brickwallCeilingLinear
        var outputPeak: Float = 0.0

        for i in 0..<frameCount {
            smoothedMasterVolume += (targetVolume - smoothedMasterVolume) * volAlpha
            var sL = curL[i].isFinite ? curL[i] : 0.0
            var sR = curR[i].isFinite ? curR[i] : 0.0
            if needsLimiter {
                if sL > ceiling { sL = ceiling } else if sL < -ceiling { sL = -ceiling }
                if sR > ceiling { sR = ceiling } else if sR < -ceiling { sR = -ceiling }
            }
            let outLVal = sL * smoothedMasterVolume
            let outRVal = sR * smoothedMasterVolume
            outputLeft[i] = outLVal
            outputRight[i] = outRVal
            let aL = abs(outLVal)
            let aR = abs(outRVal)
            if aL > outputPeak { outputPeak = aL }
            if aR > outputPeak { outputPeak = aR }
        }

        sampleTimeCursor += Float64(frameCount)

        // Publish telemetry wait-free on the real-time audio thread so IOProc never blocks.
        let finalGainDb = reportedGainDb
        let finalLUFS = reportedLUFS
        let finalInputPeak = rawPeak
        let finalOutputPeak = outputPeak
        let finalReceived = hasReceivedSignalRender
        let finalConsecutive = consecutiveAudibleInputBlocksRender
        let finalCallbacks = ioProcCallbackCountRender
        telemetryLock.withLockIfAvailable { state in
            state.gainDb = finalGainDb
            state.estimatedLUFS = finalLUFS
            state.audioMode = cfg.audioMode
            state.speechMode = cfg.speechMode
            state.hasReceivedSignal = finalReceived
            state.consecutiveAudibleInputBlocks = finalConsecutive
            state.lastInputPeak = finalInputPeak
            state.lastOutputPeak = finalOutputPeak
            state.ioProcCallbackCount = finalCallbacks
        }
    }

    private func publishSilentIOCallbackTelemetry() {
        let callbacks = ioProcCallbackCountRender
        consecutiveAudibleInputBlocksRender = 0
        telemetryLock.withLockIfAvailable { state in
            state.lastInputPeak = 0.0
            state.lastOutputPeak = 0.0
            state.consecutiveAudibleInputBlocks = 0
            state.ioProcCallbackCount = callbacks
        }
    }

    private func sanitizeStageOutput(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        let cap = Self.inputSanitizeCeiling
        for i in 0..<frameCount {
            var sL = left[i]
            var sR = right[i]
            if !sL.isFinite { sL = 0.0 }
            else if sL > cap { sL = cap }
            else if sL < -cap { sL = -cap }
            if !sR.isFinite { sR = 0.0 }
            else if sR > cap { sR = cap }
            else if sR < -cap { sR = -cap }
            left[i] = sL
            right[i] = sR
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
        inputStatePtr.pointee.sourceLeft = inL
        inputStatePtr.pointee.sourceRight = inR
        inputStatePtr.pointee.sourceFrames = UInt32(frameCount)
        inputStatePtr.pointee.consumedFrames = 0
        defer {
            inputStatePtr.pointee.sourceLeft = nil
            inputStatePtr.pointee.sourceRight = nil
            inputStatePtr.pointee.sourceFrames = 0
            inputStatePtr.pointee.consumedFrames = 0
        }

        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = sampleTimeCursor
        timestamp.mFlags = .sampleTimeValid

        var flags = AudioUnitRenderActionFlags()
        let byteSize = UInt32(frameCount * MemoryLayout<Float>.size)

        renderABL[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(outL))
        renderABL[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: UnsafeMutableRawPointer(outR))

        let status = AudioUnitRender(unit, &flags, &timestamp, 0, UInt32(frameCount), renderABL.unsafeMutablePointer)
        guard status == noErr else { return false }

        if flags.contains(.unitRenderAction_OutputIsSilence) {
            outL.initialize(repeating: 0.0, count: frameCount)
            outR.initialize(repeating: 0.0, count: frameCount)
            return true
        }

        // Respect CoreAudio contract in case an AU redirected mData to an internal buffer.
        if let retL = renderABL[0].mData, retL != UnsafeMutableRawPointer(outL) {
            let countL = min(frameCount, Int(renderABL[0].mDataByteSize) / MemoryLayout<Float>.size)
            if countL > 0 {
                outL.update(from: retL.assumingMemoryBound(to: Float.self), count: countL)
            }
            if countL < frameCount {
                outL.advanced(by: countL).initialize(repeating: 0.0, count: frameCount - countL)
            }
        }
        if let retR = renderABL[1].mData, retR != UnsafeMutableRawPointer(outR) {
            let countR = min(frameCount, Int(renderABL[1].mDataByteSize) / MemoryLayout<Float>.size)
            if countR > 0 {
                outR.update(from: retR.assumingMemoryBound(to: Float.self), count: countR)
            }
            if countR < frameCount {
                outR.advanced(by: countR).initialize(repeating: 0.0, count: frameCount - countR)
            }
        }
        return true
    }

    private func configureSoundIsolation(for mode: SpeechEnhancementMode) {
        guard let unit = soundIsolationUnit else { return }
        AudioUnitSetParameter(unit, Self.soundIsolationWetDryParam, kAudioUnitScope_Global, 0, mode.soundIsolationWetDryPercent, 0)
        // Parameter 1 ("Sound to Isolate"): 1.0 = Apple's default real-time "Voice" model.
        // Avoid 0.0 ("High Quality Voice") in live playback because its async CoreML warmup drops
        // output to ~0 for hundreds of milliseconds on cold start and lacks ANE support on Intel Macs.
        AudioUnitSetParameter(unit, Self.soundIsolationSoundTypeParam, kAudioUnitScope_Global, 0, 1.0, 0)
    }

    /// Sets AUNBandEQ filter types ONCE at init (off the RT thread; `FilterType` is a meta-parameter).
    private func initializeSpeechEQFilterTypes() {
        guard let unit = speechEQUnit else { return }
        let hpf = Float(kAUNBandEQFilterType_2ndOrderButterworthHighPass)
        let para = Float(kAUNBandEQFilterType_Parametric)
        let lpf = Float(kAUNBandEQFilterType_2ndOrderButterworthLowPass)
        AudioUnitSetParameter(unit, kAUNBandEQParam_FilterType + 0, kAudioUnitScope_Global, 0, hpf, 0)
        AudioUnitSetParameter(unit, kAUNBandEQParam_FilterType + 1, kAudioUnitScope_Global, 0, para, 0)
        AudioUnitSetParameter(unit, kAUNBandEQParam_FilterType + 2, kAudioUnitScope_Global, 0, para, 0)
        AudioUnitSetParameter(unit, kAUNBandEQParam_FilterType + 3, kAudioUnitScope_Global, 0, para, 0)
        AudioUnitSetParameter(unit, kAUNBandEQParam_FilterType + 4, kAudioUnitScope_Global, 0, lpf, 0)
    }

    /// Zero-allocation 5-band speech restoration EQ configuration (safe on real-time HAL thread).
    private func configureSpeechEQ(for mode: SpeechEnhancementMode, audioMode: AudioNormalizationMode) {
        guard let unit = speechEQUnit else { return }
        let maxLPF = Float(min(15_000.0, sampleRate * 0.44))

        switch mode {
        case .off:
            AudioUnitSetParameter(unit, kAUNBandEQParam_GlobalGain, kAudioUnitScope_Global, 0, 0.0, 0)
            applyEQBand(unit, index: 0, freq: 80, gain: 0, bw: 0.7, bypassed: 1)
            applyEQBand(unit, index: 1, freq: 280, gain: 0, bw: 0.8, bypassed: 1)
            applyEQBand(unit, index: 2, freq: 2600, gain: 0, bw: 1.1, bypassed: 1)
            applyEQBand(unit, index: 3, freq: 5800, gain: 0, bw: 0.9, bypassed: 1)
            applyEQBand(unit, index: 4, freq: min(14_000, maxLPF), gain: 0, bw: 0.7, bypassed: 1)

        case .voiceIsolation:
            AudioUnitSetParameter(unit, kAUNBandEQParam_GlobalGain, kAudioUnitScope_Global, 0, 0.0, 0)
            applyEQBand(unit, index: 0, freq: 75, gain: 0, bw: 0.7, bypassed: 0)
            applyEQBand(unit, index: 1, freq: 250, gain: -1.0, bw: 0.9, bypassed: 0)
            applyEQBand(unit, index: 2, freq: 2500, gain: 1.5, bw: 1.2, bypassed: 0)
            applyEQBand(unit, index: 3, freq: 5500, gain: 0.6, bw: 1.0, bypassed: 0)
            applyEQBand(unit, index: 4, freq: maxLPF, gain: 0, bw: 0.7, bypassed: 0)

        case .dialogueClarity:
            // Tuned for distant/noisy room microphones without scooping vocal warmth or harsh sibilance.
            let eqGlobal: Float = (audioMode == .off) ? 0.8 : 0.0
            AudioUnitSetParameter(unit, kAUNBandEQParam_GlobalGain, kAudioUnitScope_Global, 0, eqGlobal, 0)
            applyEQBand(unit, index: 0, freq: 85, gain: 0, bw: 0.7, bypassed: 0)
            applyEQBand(unit, index: 1, freq: 270, gain: -1.8, bw: 0.8, bypassed: 0)
            applyEQBand(unit, index: 2, freq: 2600, gain: 2.2, bw: 1.1, bypassed: 0)
            applyEQBand(unit, index: 3, freq: 5800, gain: 1.0, bw: 0.9, bypassed: 0)
            applyEQBand(unit, index: 4, freq: min(11_500, maxLPF), gain: 0, bw: 0.7, bypassed: 0)
        }
    }

    @inline(__always)
    private func applyEQBand(
        _ unit: AudioUnit,
        index: AudioUnitParameterID,
        freq: Float,
        gain: Float,
        bw: Float,
        bypassed: Float
    ) {
        let safeMaxFreq = Float(max(500.0, sampleRate * 0.44))
        let clampedFreq = min(safeMaxFreq, max(20.0, freq))
        AudioUnitSetParameter(unit, kAUNBandEQParam_Frequency + index, kAudioUnitScope_Global, 0, clampedFreq, 0)
        AudioUnitSetParameter(unit, kAUNBandEQParam_Gain + index, kAudioUnitScope_Global, 0, gain, 0)
        AudioUnitSetParameter(unit, kAUNBandEQParam_Bandwidth + index, kAudioUnitScope_Global, 0, bw, 0)
        AudioUnitSetParameter(unit, kAUNBandEQParam_BypassBand + index, kAudioUnitScope_Global, 0, bypassed, 0)
    }

    private func configureDynamics(audioMode: AudioNormalizationMode, speechMode: SpeechEnhancementMode) {
        guard let unit = dynamicsUnit else { return }
        let profile = AudioDSPProfile.profile(for: audioMode)

        let thresholdDb: Float
        let headRoomDb: Float
        let attackSec: Float
        let releaseSec: Float
        let masterGainDb: Float

        // Stage C2 runs AFTER RMS AGC: keep transparent thresholds & wide 14 dB headroom so normal
        // speech is never squashed or pumped while loud peaks get gentle broadcast control.
        if speechMode == .dialogueClarity {
            thresholdDb = (audioMode == .lateNightBoost) ? -20.0 : -18.0
            headRoomDb = 14.0
            attackSec = 0.014
            releaseSec = 0.180
            masterGainDb = (audioMode == .off) ? 2.5 : 0.0
        } else if profile.levelingCompressor.enabled {
            thresholdDb = (audioMode == .lateNightBoost) ? -18.0 : -14.0
            headRoomDb = 14.0
            attackSec = (audioMode == .lateNightBoost) ? 0.015 : 0.025
            releaseSec = (audioMode == .lateNightBoost) ? 0.180 : 0.220
            masterGainDb = 0.0
        } else {
            thresholdDb = 0.0
            headRoomDb = 40.0
            attackSec = 0.020
            releaseSec = 0.250
            masterGainDb = 0.0
        }

        AudioUnitSetParameter(unit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, thresholdDb, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, headRoomDb, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, 1.0, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ExpansionThreshold, kAudioUnitScope_Global, 0, -120.0, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, attackSec, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, releaseSec, 0)
        AudioUnitSetParameter(unit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, masterGainDb, 0)
    }

    private func configurePeakLimiter() {
        guard let unit = peakLimiterUnit else { return }
        // 5ms smooth lookahead avoids low-frequency voice intermodulation distortion while still
        // catching true peaks cleanly ahead of the -1.0 dBFS ceiling.
        AudioUnitSetParameter(unit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.005, 0)
        // Runtime AU maximum for AUPeakLimiter decay is 0.040 s (verified via auval).
        AudioUnitSetParameter(unit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.040, 0)
        // +1.0 dB pre-gain maps -1.0 dBFS onto AUPeakLimiter's 0.0 dBFS lookahead ceiling;
        // Stage C3 then multiplies output by -1.0 dB (0.89125) for 0% THD clean limiting.
        AudioUnitSetParameter(unit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 1.0, 0)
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
    ) -> (unit: AudioUnit?, effectiveMaxFrames: UInt32?) {
        var desc = AudioComponentDescription(
            componentType: type,
            componentSubType: subType,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            return (nil, nil)
        }

        var unit: AudioUnit?
        guard AudioComponentInstanceNew(component, &unit) == noErr, let au = unit else {
            return (nil, nil)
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
            return (nil, nil)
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
            return (nil, nil)
        }

        beforeInitialize?(au)

        guard AudioUnitInitialize(au) == noErr else {
            AudioComponentInstanceDispose(au)
            return (nil, nil)
        }

        var effectiveFrames: UInt32 = maxFrames
        var efSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioUnitGetProperty(
            au,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &effectiveFrames,
            &efSize
        ) != noErr || effectiveFrames == 0 {
            effectiveFrames = maxFrames
        }

        return (au, effectiveFrames)
    }

    private static func disposeAudioUnit(_ unit: inout AudioUnit?) {
        guard let au = unit else { return }
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
    }
}

// MARK: - Wait-Free Real-Time IOProc Lifecycle Box & C Callback

/// Wait-free C11-atomic lifecycle guard protecting `MacStudioAudioProcessor` against concurrent
/// `teardownTap()` vs. in-flight CoreAudio HAL callbacks without ever acquiring a lock on the
/// real-time audio thread. Transfers `Unmanaged.release()` ownership cleanly to whichever of
/// teardown or the final `leaveIOProc()` observes `(ioProcDestroyed && inFlightCount == 0)`.
internal final class IOProcControlBox: @unchecked Sendable {
    private static let stoppingBit: UInt64 = 1 << 63
    private static let ioProcDestroyedBit: UInt64 = 1 << 62
    private static let countMask: UInt64 = 0xFFFF_FFFF

    let processor: MacStudioAudioProcessor
    private let statePtr: UnsafeMutablePointer<TGAtomicUInt64>

    init(processor: MacStudioAudioProcessor) {
        self.processor = processor
        self.statePtr = .allocate(capacity: 1)
        tg_atomic_u64_init(self.statePtr, 0)
    }

    deinit {
        statePtr.deallocate()
    }

    @inline(__always)
    func enterIOProc() -> Bool {
        var expected = tg_atomic_u64_load(statePtr)
        while true {
            if (expected & Self.stoppingBit) != 0 {
                return false
            }
            let count = expected & Self.countMask
            guard count < Self.countMask else { return false }
            let desired = (expected & ~Self.countMask) | (count + 1)
            if tg_atomic_u64_cas(statePtr, &expected, desired) {
                return true
            }
        }
    }

    /// Decrements in-flight count wait-free on the real-time thread.
    /// Returns `true` iff teardown already destroyed the IOProc AND this callback was the final
    /// in-flight execution, meaning the caller must schedule `Unmanaged.release()` off the RT thread.
    @inline(__always)
    func leaveIOProc() -> Bool {
        var expected = tg_atomic_u64_load(statePtr)
        while true {
            let count = expected & Self.countMask
            let nextCount = count > 0 ? (count - 1) : 0
            let desired = (expected & ~Self.countMask) | nextCount
            if tg_atomic_u64_cas(statePtr, &expected, desired) {
                return (desired & Self.ioProcDestroyedBit) != 0 && nextCount == 0
            }
        }
    }

    func markStopping() {
        var expected = tg_atomic_u64_load(statePtr)
        while true {
            let desired = expected | Self.stoppingBit
            if expected == desired || tg_atomic_u64_cas(statePtr, &expected, desired) {
                return
            }
        }
    }

    func inFlightCount() -> UInt32 {
        UInt32(tg_atomic_u64_load(statePtr) & Self.countMask)
    }

    @discardableResult
    func markStoppingAndDrain(maxWaitMs: Int = 80) -> Bool {
        markStopping()
        if inFlightCount() == 0 { return true }
        let deadline = Date().addingTimeInterval(Double(max(0, maxWaitMs)) / 1000.0)
        while Date() < deadline {
            if inFlightCount() == 0 { return true }
            usleep(500)
        }
        return inFlightCount() == 0
    }

    /// Completes teardown atomically. Returns `true` iff `ioProcDestroyed == true` AND no RT
    /// callback is in flight (caller now owns releasing `Unmanaged<IOProcControlBox>`).
    /// When `ioProcDestroyed == false`, returns `false` so the box is never freed while the HAL
    /// may still invoke the callback; when `ioProcDestroyed == true` and callbacks are still
    /// draining, transfers release ownership to the final `leaveIOProc()`.
    func completeTeardownAndClaimRelease(ioProcDestroyed: Bool) -> Bool {
        var expected = tg_atomic_u64_load(statePtr)
        let extraBits = ioProcDestroyed ? (Self.stoppingBit | Self.ioProcDestroyedBit) : Self.stoppingBit
        while true {
            let desired = expected | extraBits
            if tg_atomic_u64_cas(statePtr, &expected, desired) {
                guard ioProcDestroyed else { return false }
                return (desired & Self.countMask) == 0
            }
        }
    }
}

/// Zero-ARC, wait-free C real-time CoreAudio IOProc callback.
/// Uses `AudioDeviceCreateIOProcID` (never `AudioDeviceCreateIOProcIDWithBlock(..., nil)`, which
/// silently drops callbacks on macOS when given a nil queue).
private let macStudioCoreAudioIOProc: AudioDeviceIOProc = {
    _, _, inInputData, _, outOutputData, _, inClientData in
    guard let inClientData else { return noErr }
    let shouldDeferredRelease: Bool = Unmanaged<IOProcControlBox>.fromOpaque(inClientData)._withUnsafeGuaranteedRef { box in
        guard box.enterIOProc() else {
            let outABL = UnsafeMutableAudioBufferListPointer(outOutputData)
            for i in 0..<outABL.count {
                if let data = outABL[i].mData, outABL[i].mDataByteSize > 0 {
                    memset(data, 0, Int(outABL[i].mDataByteSize))
                }
            }
            return false
        }
        box.processor.processAudioBufferLists(inputList: inInputData, outputList: outOutputData)
        return box.leaveIOProc()
    }
    if shouldDeferredRelease {
        let rawBoxAddress = UInt(bitPattern: inClientData)
        DispatchQueue.global(qos: .utility).async {
            if let ptr = UnsafeMutableRawPointer(bitPattern: rawBoxAddress) {
                Unmanaged<IOProcControlBox>.fromOpaque(ptr).release()
            }
        }
    }
    return noErr
}

// MARK: - Teardown Resource Holder (Ensures Clean Cleanup Off @MainActor & in `deinit`)

private final class CoreAudioTapResourceHolder: @unchecked Sendable {
    private static let teardownQueue = DispatchQueue(
        label: "com.astundzia.tubeguide.coreaudio-teardown",
        qos: .userInitiated
    )

    struct DetachedHandles: @unchecked Sendable {
        var tapID: AudioObjectID
        var aggregateDeviceID: AudioObjectID
        var ioProcID: AudioDeviceIOProcID?
        var ioProcControlRef: Unmanaged<IOProcControlBox>?
    }

    var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    var ioProcID: AudioDeviceIOProcID?
    var ioProcControlRef: Unmanaged<IOProcControlBox>?
    var defaultOutputListener: AudioObjectPropertyListenerBlock?
    var deviceListeners: [(objectID: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []

    func removeListeners() {
        if let listener = defaultOutputListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                listener
            )
            defaultOutputListener = nil
        }
        removeDeviceListeners()
    }

    func removeDeviceListeners() {
        for entry in deviceListeners {
            var addr = entry.address
            AudioObjectRemovePropertyListenerBlock(
                entry.objectID,
                &addr,
                DispatchQueue.main,
                entry.block
            )
        }
        deviceListeners.removeAll()
    }

    func detachHandles() -> DetachedHandles {
        let handles = DetachedHandles(
            tapID: tapID,
            aggregateDeviceID: aggregateDeviceID,
            ioProcID: ioProcID,
            ioProcControlRef: ioProcControlRef
        )
        tapID = AudioObjectID(kAudioObjectUnknown)
        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        ioProcID = nil
        ioProcControlRef = nil
        return handles
    }

    func teardownTapResourcesAsync(settleDelayMs: Int = 0) {
        let handles = detachHandles()
        Self.teardownDetachedHandlesAsync(handles, settleDelayMs: settleDelayMs)
    }

    static func teardownDetachedHandlesAsync(_ handles: DetachedHandles, settleDelayMs: Int = 0) {
        let hasWork = handles.ioProcControlRef != nil
            || handles.ioProcID != nil
            || handles.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown)
            || handles.tapID != AudioObjectID(kAudioObjectUnknown)
        guard hasWork else { return }

        if settleDelayMs > 0 {
            Self.teardownQueue.asyncAfter(deadline: .now() + .milliseconds(settleDelayMs)) {
                Self.performTeardown(handles)
            }
        } else {
            handles.ioProcControlRef?.takeUnretainedValue().markStopping()
            Self.teardownQueue.async {
                Self.performTeardown(handles)
            }
        }
    }

    func teardownTapResourcesSync() {
        let handles = detachHandles()
        Self.performTeardown(handles)
    }

    private static func performTeardown(_ handles: DetachedHandles) {
        if let ref = handles.ioProcControlRef {
            _ = ref.takeUnretainedValue().markStoppingAndDrain(maxWaitMs: 80)
        }

        var ioProcDestroyed = true
        if let procID = handles.ioProcID, handles.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            let stopStatus = AudioDeviceStop(handles.aggregateDeviceID, procID)
            let destroyStatus = AudioDeviceDestroyIOProcID(handles.aggregateDeviceID, procID)
            let deviceGone = (destroyStatus == kAudioHardwareBadObjectError || destroyStatus == kAudioHardwareBadDeviceError)
            ioProcDestroyed = (destroyStatus == noErr || deviceGone) && (stopStatus == noErr || deviceGone || destroyStatus == noErr)
        }

        if let ref = handles.ioProcControlRef {
            _ = ref.takeUnretainedValue().markStoppingAndDrain(maxWaitMs: 80)
            if ref.takeUnretainedValue().completeTeardownAndClaimRelease(ioProcDestroyed: ioProcDestroyed) {
                ref.release()
            }
        }

        if handles.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyAggregateDevice(handles.aggregateDeviceID)
        }

        if handles.tapID != AudioObjectID(kAudioObjectUnknown) {
            if #available(macOS 14.2, *) {
                _ = AudioHardwareDestroyProcessTap(handles.tapID)
            }
        }
    }

    deinit {
        removeListeners()
        teardownTapResourcesSync()
    }
}

// MARK: - CoreAudio Process Tap Engine (macOS 14.2+)

/// Manages a private CoreAudio Process Tap (`AudioHardwareCreateProcessTap`) capturing ONLY
/// TubeGuide's attributed WebKit audio helper processes (`com.apple.WebKit.GPU`) — strictly
/// excluding TubeGuide's own `ownerPID` so processed output is never self-muted — and routing
/// them through `MacStudioAudioProcessor`.
///
/// Uses an **unmuted probe-then-promote** handshake:
/// 1. Starts the tap with `muteBehavior = .unmuted` and processor output muted so YouTube audio
///    plays uninterruptedly while we verify TCC (`kTCCServiceAudioCapture`) is delivering real PCM.
/// 2. Only once sustained audible PCM (`> -72 dBFS` across `>= 5` blocks) is confirmed does it
///    promote the tap to `.mutedWhenTapped` and enable processed output — guaranteeing zero audio
///    loss even when TCC is denied or invalidated after an ad-hoc rebuild.
@MainActor
public final class MacAudioProcessTapEngine {
    public private(set) var snapshot: MacAudioEngineSnapshot = MacAudioEngineSnapshot()
    public var onSnapshotChanged: (@MainActor (MacAudioEngineSnapshot) -> Void)?
    /// Optional hook invoked right before tearing down an active `.mutedWhenTapped` tap so
    /// `WKWebView` can restore `desiredVolume` and invoke the completion callback (bounded by a
    /// 150 ms safety timeout) before direct WebKit speakers unmute.
    public var onWillTeardownActiveTap: (@MainActor (_ confirmRestored: @escaping @MainActor () -> Void) -> Void)?

    private var desiredPlaybackActive: Bool = false
    private var desiredVideoPlaying: Bool = false
    private var desiredAudioMode: AudioNormalizationMode = .standardBroadcast
    private var desiredSpeechMode: SpeechEnhancementMode = .off
    private var desiredMaxBoostDb: Double = 6.0
    private var desiredVolume: Double = 1.0
    private var desiredMuted: Bool = false
    private var isSponsorMuted: Bool = false
    private var isWebElementMuted: Bool = false
    private var desiredContentLoudnessDb: Double? = nil

    private let resources = CoreAudioTapResourceHolder()
    private var processor: MacStudioAudioProcessor?
    private var tapUUID: UUID?
    private var tappedProcessIDs: Set<AudioObjectID> = []
    private var tappedProcessPIDs: [pid_t] = []
    private var tappedOutputDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var tappedOutputDeviceUID: String?
    private var tappedOutputDeviceName: String?
    private var tappedSampleRate: Double = 0.0
    private var tappedInputBufferOffset: Int = 0
    private var tappedInputBufferCount: Int = 0
    private var isTapPromotedToMutedWhenTapped: Bool = false
    private var consecutivePhase2ProgressTicks: Int = 0
    private var lastOSStatus: OSStatus = noErr
    private let isAdHocSigned: Bool

    private var monitorTask: Task<Void, Never>?
    private var audibleSilenceStartedAt: Date?
    private var lastObservedIOProcCallbacks: UInt64 = 0
    private var isPermissionBlocked: Bool = false
    private var failedDeviceKey: String?
    private var consecutiveFailures: Int = 0
    private var nextRetryAllowedAt: Date?

    public init() {
        self.isAdHocSigned = Self.detectAdHocCodeSignature()
        installDefaultOutputListener()
    }

    deinit {
        monitorTask?.cancel()
    }

    private var effectiveMuted: Bool {
        desiredMuted || isSponsorMuted
    }

    /// Updates playback/tuning activity and desired DSP settings, starting or stopping the
    /// CoreAudio Process Tap as needed.
    public func configure(
        isPlaybackActive: Bool,
        isVideoPlaying: Bool? = nil,
        audioMode: AudioNormalizationMode,
        speechEnhancementMode: SpeechEnhancementMode,
        maxNormalizationBoostDb: Double? = nil,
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
        if let maxNormalizationBoostDb, maxNormalizationBoostDb.isFinite {
            self.desiredMaxBoostDb = min(ConfigConstants.audioNormMaxMakeupGainDb, max(0.0, maxNormalizationBoostDb))
        }
        self.desiredVolume = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        self.desiredMuted = isMuted

        if modeChanged && (audioMode != .off || speechEnhancementMode != .off) {
            self.isPermissionBlocked = false
            self.failedDeviceKey = nil
            self.consecutiveFailures = 0
            self.nextRetryAllowedAt = nil
        }

        processor?.updateConfig(
            audioMode: audioMode,
            speechMode: speechEnhancementMode,
            maxBoostDb: self.desiredMaxBoostDb,
            volume: self.desiredVolume,
            isMuted: effectiveMuted
        )

        if !self.desiredVideoPlaying || effectiveMuted || self.desiredVolume <= 0.02 {
            audibleSilenceStartedAt = nil
        }

        reconcileTapState()
    }

    public func setVideoPlaying(_ playing: Bool) {
        guard desiredVideoPlaying != playing else { return }
        desiredVideoPlaying = playing
        if !playing {
            audibleSilenceStartedAt = nil
        }
    }

    public func setSponsorMuted(_ muted: Bool) {
        guard isSponsorMuted != muted else { return }
        isSponsorMuted = muted
        processor?.setMuted(effectiveMuted)
        if muted {
            audibleSilenceStartedAt = nil
        }
    }

    public func setWebElementMuted(_ muted: Bool) {
        guard isWebElementMuted != muted else { return }
        isWebElementMuted = muted
        if muted {
            audibleSilenceStartedAt = nil
        }
    }

    public func updateContentLoudnessDb(_ contentLoudnessDb: Double?) {
        let normalized: Double? = {
            if let v = contentLoudnessDb, v.isFinite { return v }
            return nil
        }()
        guard desiredContentLoudnessDb != normalized else { return }
        desiredContentLoudnessDb = normalized
        processor?.setContentLoudnessDb(normalized)
    }

    public func setVolume(_ volume: Double) {
        let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        guard abs(desiredVolume - clamped) > 1e-6 else { return }
        desiredVolume = clamped
        processor?.setVolume(clamped)
        if clamped <= 0.02 {
            audibleSilenceStartedAt = nil
        }
    }

    public func setMuted(_ muted: Bool) {
        guard desiredMuted != muted else { return }
        desiredMuted = muted
        processor?.setMuted(effectiveMuted)
        if muted {
            audibleSilenceStartedAt = nil
        }
    }

    public func resetForNewVideo() {
        desiredContentLoudnessDb = nil
        isSponsorMuted = false
        isWebElementMuted = false
        audibleSilenceStartedAt = nil
        processor?.resetForNewVideo()
        processor?.setMuted(effectiveMuted)
    }

    public func retryAfterPermissionGrant() {
        isPermissionBlocked = false
        failedDeviceKey = nil
        consecutiveFailures = 0
        nextRetryAllowedAt = nil
        audibleSilenceStartedAt = nil
        reconcileTapState()
    }

    /// Triggers an immediate output-device / process refresh (e.g. after closing AirPlay route picker).
    public func refreshRouteNow() {
        failedDeviceKey = nil
        nextRetryAllowedAt = nil
        reconcileTapState()
    }

    public func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        teardownTap(synchronous: true)
        publishSnapshot(
            status: .idle,
            measured: nil
        )
    }

    internal nonisolated static func deviceKey(deviceID: AudioObjectID, uid: String) -> String {
        "\(deviceID):\(uid)"
    }

    /// True ONLY when the CoreAudio tap has been promoted to `.mutedWhenTapped` and is actively
    /// processing & outputting TubeGuide's audio (so `WKWebView` should keep `<video>.volume = 1.0`).
    public var isActivelyProcessingAudio: Bool {
        snapshot.status.isActive && snapshot.hasReceivedSignal && isTapPromotedToMutedWhenTapped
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
            publishSnapshot(status: .idle, measured: nil)
            return
        }

        if isPermissionBlocked {
            monitorTask?.cancel()
            monitorTask = nil
            teardownTap()
            publishSnapshot(
                status: .permissionRequired(permissionGuidanceMessage()),
                measured: nil
            )
            return
        }

        guard #available(macOS 14.2, *) else {
            monitorTask?.cancel()
            monitorTask = nil
            teardownTap()
            publishSnapshot(
                status: .unavailable("macOS 14.2 or newer is required for native studio audio processing."),
                measured: nil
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
                let intervalNs: UInt64 = {
                    guard let self else { return 1_000_000_000 }
                    if let retryAt = self.nextRetryAllowedAt, Date() < retryAt {
                        return 2_000_000_000 // Backoff idle
                    }
                    if case .unavailable = self.snapshot.status {
                        return 2_000_000_000 // AirPlay or non-PCM route: slow poll until route changes
                    }
                    let locked = (self.isTapPromotedToMutedWhenTapped && self.snapshot.hasReceivedSignal)
                    return locked ? 1_000_000_000 : 250_000_000
                }()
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

        guard let proc = processor, resources.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) else {
            return
        }
        let measured = proc.currentMeasuredSnapshot()
        let isAudiblyPlaying = desiredVideoPlaying && !effectiveMuted && !isWebElementMuted && desiredVolume > 0.08

        // Phase 1: Unmuted TCC probe -> wait for sustained audible PCM before muting WebKit!
        if !isTapPromotedToMutedWhenTapped {
            if measured.hasReceivedSignal && measured.consecutiveAudibleInputBlocks >= MacStudioAudioProcessor.requiredAudibleBlocksForLock {
                if #available(macOS 14.2, *), promoteTapToMutedWhenTapped() {
                    audibleSilenceStartedAt = nil
                    consecutivePhase2ProgressTicks = 0
                    lastObservedIOProcCallbacks = measured.ioProcCallbackCount
                    publishSnapshot(status: .active, measured: measured)
                    return
                } else {
                    // Could not promote tap cleanly -> back off cleanly without thrash loop.
                    let failKey = Self.deviceKey(deviceID: tappedOutputDeviceID, uid: tappedOutputDeviceUID ?? "promote-fail")
                    teardownTap()
                    recordSetupFailure(deviceKey: failKey)
                    publishSnapshot(
                        status: .unavailable("Could not switch CoreAudio tap into exclusive DSP mode (OSStatus \(lastOSStatus))."),
                        measured: nil
                    )
                    return
                }
            }

            if isAudiblyPlaying && measured.ioProcCallbackCount > 20 {
                let started = audibleSilenceStartedAt ?? Date()
                audibleSilenceStartedAt = started
                if Date().timeIntervalSince(started) > 10.0 {
                    isPermissionBlocked = true
                    monitorTask?.cancel()
                    monitorTask = nil
                    teardownTap()
                    publishSnapshot(
                        status: .permissionRequired(permissionGuidanceMessage()),
                        measured: nil
                    )
                    return
                }
            } else {
                audibleSilenceStartedAt = nil
            }

            publishSnapshot(status: .probingSignal, measured: measured)
            return
        }

        // Phase 2: Promoted & active -> verify IOProc liveness!
        // Never flag TCC permission error on quiet intros/pauses/buffering when IOProc is alive;
        // only rebuild the aggregate device if CoreAudio IOProc callbacks completely stall for >4s.
        let ioProgressed = measured.ioProcCallbackCount != lastObservedIOProcCallbacks
        lastObservedIOProcCallbacks = measured.ioProcCallbackCount

        if ioProgressed {
            consecutivePhase2ProgressTicks += 1
            if consecutivePhase2ProgressTicks >= 2 {
                failedDeviceKey = nil
                consecutiveFailures = 0
                nextRetryAllowedAt = nil
            }
        }

        if isAudiblyPlaying && !ioProgressed {
            let started = audibleSilenceStartedAt ?? Date()
            audibleSilenceStartedAt = started
            if Date().timeIntervalSince(started) > 4.0 {
                let failKey = Self.deviceKey(deviceID: tappedOutputDeviceID, uid: tappedOutputDeviceUID ?? "ioproc-stall")
                teardownTap()
                recordSetupFailure(deviceKey: failKey)
                publishSnapshot(
                    status: .unavailable("CoreAudio stream stalled; falling back to native audio."),
                    measured: nil
                )
                return
            }
        } else {
            audibleSilenceStartedAt = nil
        }

        publishSnapshot(status: .active, measured: measured)
    }

    @available(macOS 14.2, *)
    private func promoteTapToMutedWhenTapped() -> Bool {
        guard resources.tapID != AudioObjectID(kAudioObjectUnknown),
              !tappedProcessIDs.isEmpty else {
            return false
        }

        let updatedDesc = CATapDescription(stereoMixdownOfProcesses: Array(tappedProcessIDs))
        if let existingUUID = tapUUID {
            updatedDesc.uuid = existingUUID
        }
        updatedDesc.name = "TubeGuide Studio Audio Tap"
        updatedDesc.isPrivate = true
        updatedDesc.muteBehavior = .mutedWhenTapped

        var descRef: CATapDescription = updatedDesc
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyDescription,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafePointer(to: &descRef) { ptr in
            AudioObjectSetPropertyData(
                resources.tapID,
                &addr,
                0,
                nil,
                UInt32(MemoryLayout<CATapDescription>.size),
                ptr
            )
        }
        lastOSStatus = status
        guard status == noErr else {
            return false
        }

        isTapPromotedToMutedWhenTapped = true
        processor?.setOutputEnabled(true)
        return true
    }

    @available(macOS 14.2, *)
    private func attemptStartOrRefreshTapIfNeeded() {
        if let retryAt = nextRetryAllowedAt, Date() < retryAt {
            return
        }

        let currentProcessMatches = Self.discoverTubeGuideAudioProcessDetails()
        let currentProcesses = currentProcessMatches.map(\.objectID)
        let currentPIDs = currentProcessMatches.map(\.pid)

        guard !currentProcesses.isEmpty else {
            if resources.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
                teardownTap()
            }
            publishSnapshot(status: .waitingForAudioProcess, measured: nil)
            return
        }

        // Resolve output device ID ONCE (avoids TOCTOU mismatch between UID, rate, and stream config).
        guard let outputDeviceID = Self.defaultOutputDeviceID(),
              let outputUID = Self.stringProperty(objectID: outputDeviceID, selector: kAudioDevicePropertyDeviceUID),
              !outputUID.isEmpty else {
            if resources.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
                teardownTap()
            }
            publishSnapshot(
                status: .unavailable("No default audio output device found."),
                measured: nil
            )
            return
        }

        let outputName = Self.stringProperty(objectID: outputDeviceID, selector: kAudioObjectPropertyName)

        // AirPlay HAL devices frequently reject private aggregate taps or lose volume control;
        // gracefully yield to native WebKit AirPlay output instead of thrashing.
        if Self.transportType(deviceID: outputDeviceID) == kAudioDeviceTransportTypeAirPlay {
            if resources.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
                teardownTap()
            }
            tappedOutputDeviceName = outputName
            publishSnapshot(
                status: .unavailable("AirPlay output uses native AirPlay audio routing."),
                measured: nil
            )
            return
        }

        let currentDeviceKey = Self.deviceKey(deviceID: outputDeviceID, uid: outputUID)
        if failedDeviceKey == currentDeviceKey, consecutiveFailures >= 3 {
            return
        }

        let currentOutputRate = Self.nominalSampleRate(deviceID: outputDeviceID) ?? 48_000.0
        let processSet = Set(currentProcesses)

        // Fast-path: check if current aggregate device is alive, same output device, sample rate,
        // input stream buffer layout, and Float32 PCM output virtual format.
        let aggIsValid = resources.aggregateDeviceID != AudioObjectID(kAudioObjectUnknown)
            && Self.isDeviceAlive(deviceID: resources.aggregateDeviceID)
            && Self.isDeviceAlive(deviceID: outputDeviceID)
        let currentAggRate = aggIsValid ? (Self.nominalSampleRate(deviceID: resources.aggregateDeviceID) ?? currentOutputRate) : 0.0
        let currentAggInputBufCount = aggIsValid
            ? Self.streamConfigurationBufferCount(deviceID: resources.aggregateDeviceID, scope: kAudioDevicePropertyScopeInput)
            : 0
        let outputFormatStillPCM: Bool = {
            guard aggIsValid,
                  let fmt = Self.firstStreamVirtualFormat(deviceID: resources.aggregateDeviceID, scope: kAudioDevicePropertyScopeOutput) else {
                return aggIsValid
            }
            return Self.isFloat32LinearPCM(fmt)
        }()
        let sameOutputAndRate = aggIsValid
            && outputFormatStillPCM
            && (outputDeviceID == tappedOutputDeviceID)
            && (outputUID == tappedOutputDeviceUID)
            && (currentAggInputBufCount == tappedInputBufferCount)
            && abs(currentOutputRate - tappedSampleRate) < 1.0
            && abs(currentAggRate - tappedSampleRate) < 1.0

        if sameOutputAndRate {
            if processSet == tappedProcessIDs {
                return
            }
            // Helper process list changed on the same output device & rate: update tap description
            // in place without tearing down the aggregate device or AudioUnits!
            if resources.tapID != AudioObjectID(kAudioObjectUnknown) {
                let updatedDesc = CATapDescription(stereoMixdownOfProcesses: currentProcesses)
                if let existingUUID = tapUUID {
                    updatedDesc.uuid = existingUUID
                }
                updatedDesc.name = "TubeGuide Studio Audio Tap"
                updatedDesc.isPrivate = true
                updatedDesc.muteBehavior = isTapPromotedToMutedWhenTapped ? .mutedWhenTapped : .unmuted
                var descRef: CATapDescription = updatedDesc
                var addr = AudioObjectPropertyAddress(
                    mSelector: kAudioTapPropertyDescription,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                let updateStatus = withUnsafePointer(to: &descRef) { ptr in
                    AudioObjectSetPropertyData(
                        resources.tapID,
                        &addr,
                        0,
                        nil,
                        UInt32(MemoryLayout<CATapDescription>.size),
                        ptr
                    )
                }
                if updateStatus == noErr {
                    tappedProcessIDs = processSet
                    tappedProcessPIDs = currentPIDs
                    return
                }
            }
        }

        // Rebuild tap cleanly when output device, sample rate, or aggregate health changes.
        teardownTap()

        // Start UNMUTED (probe phase) with processor output gated OFF so YouTube never drops to
        // silence while we verify TCC is delivering real non-zero audio.
        let tapDesc = CATapDescription(stereoMixdownOfProcesses: currentProcesses)
        tapDesc.name = "TubeGuide Studio Audio Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        lastOSStatus = tapStatus
        guard tapStatus == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
            if tapStatus == -66748 || tapStatus == OSStatus(kAudioHardwareIllegalOperationError) {
                isPermissionBlocked = true
                monitorTask?.cancel()
                monitorTask = nil
                publishSnapshot(
                    status: .permissionRequired(permissionGuidanceMessage()),
                    measured: nil
                )
            } else {
                recordSetupFailure(deviceKey: currentDeviceKey)
                publishSnapshot(
                    status: .unavailable("CoreAudio tap failed (OSStatus \(tapStatus))."),
                    measured: nil
                )
            }
            return
        }

        guard let tapUID = Self.stringProperty(objectID: newTapID, selector: kAudioTapPropertyUID), !tapUID.isEmpty else {
            AudioHardwareDestroyProcessTap(newTapID)
            recordSetupFailure(deviceKey: currentDeviceKey)
            publishSnapshot(
                status: .unavailable("Could not read CoreAudio tap UID."),
                measured: nil
            )
            return
        }

        // Validate tap format is Float32 PCM and determine exact tap buffer count.
        let tapASBD = Self.tapStreamFormat(tapID: newTapID)
        if let asbd = tapASBD, !Self.isFloat32LinearPCM(asbd) {
            AudioHardwareDestroyProcessTap(newTapID)
            recordSetupFailure(deviceKey: currentDeviceKey)
            publishSnapshot(
                status: .unavailable("Unsupported CoreAudio tap format (non-Float32 PCM)."),
                measured: nil
            )
            return
        }

        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TubeGuide Studio Audio Engine",
            kAudioAggregateDeviceUIDKey: "com.astundzia.tubeguide.studio-agg.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            // Start IO workloop immediately (false avoids tapAutoStart writer-wait deadlocks).
            kAudioAggregateDeviceTapAutoStartKey: false,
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
        lastOSStatus = aggStatus
        guard aggStatus == noErr, newAggID != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(newTapID)
            recordSetupFailure(deviceKey: currentDeviceKey)
            publishSnapshot(
                status: .unavailable("Could not create CoreAudio aggregate device (OSStatus \(aggStatus))."),
                measured: nil
            )
            return
        }

        // Verify output stream virtual format is Float32 PCM (reject encoded AC-3/DTS passthrough).
        if let outFormat = Self.firstStreamVirtualFormat(deviceID: newAggID, scope: kAudioDevicePropertyScopeOutput),
           !Self.isFloat32LinearPCM(outFormat) {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            recordSetupFailure(deviceKey: currentDeviceKey)
            publishSnapshot(
                status: .unavailable("Output device uses non-PCM/passthrough format; using native player audio."),
                measured: nil
            )
            return
        }

        // Compute exact tap input buffer offset directly from `newAggID` (not a second default-device lookup)
        // and disable subdevice hardware microphone streams via kAudioDevicePropertyIOProcStreamUsage.
        let aggInputBufCount = Self.streamConfigurationBufferCount(deviceID: newAggID, scope: kAudioDevicePropertyScopeInput)
        let tapBufCount: Int = {
            if let asbd = tapASBD {
                let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
                return nonInterleaved ? max(1, Int(asbd.mChannelsPerFrame)) : 1
            }
            return 1
        }()
        guard aggInputBufCount >= tapBufCount else {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            recordSetupFailure(deviceKey: currentDeviceKey)
            publishSnapshot(
                status: .unavailable("Aggregate tap device reported insufficient input buffers; using native audio."),
                measured: nil
            )
            return
        }
        let resolvedTapOffset = aggInputBufCount - tapBufCount

        let resolvedRate = Self.nominalSampleRate(deviceID: newAggID)
            ?? currentOutputRate

        let newProcessor = MacStudioAudioProcessor(
            sampleRate: resolvedRate,
            tapInputBufferOffset: resolvedTapOffset,
            initialAudioMode: desiredAudioMode,
            initialSpeechMode: desiredSpeechMode,
            initialMaxBoostDb: desiredMaxBoostDb,
            initialVolume: desiredVolume,
            initialMuted: effectiveMuted,
            initialOutputEnabled: false // Muted during unmuted probe until real audio is confirmed!
        )
        newProcessor.setContentLoudnessDb(desiredContentLoudnessDb)

        let controlBox = IOProcControlBox(processor: newProcessor)
        let retainedRef = Unmanaged.passRetained(controlBox)
        var newIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcID(
            newAggID,
            macStudioCoreAudioIOProc,
            retainedRef.toOpaque(),
            &newIOProcID
        )
        lastOSStatus = ioStatus
        guard ioStatus == noErr, let validIOProc = newIOProcID else {
            retainedRef.release()
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            recordSetupFailure(deviceKey: currentDeviceKey)
            publishSnapshot(
                status: .unavailable("Could not create CoreAudio IOProc (OSStatus \(ioStatus))."),
                measured: nil
            )
            return
        }

        // On duplex devices (AirPods, headsets, Wave XLR, Studio Display), disable hardware mic
        // input streams on our IOProc so we never open the user's mic or trigger Bluetooth HFP.
        if resolvedTapOffset > 0 {
            let inputStreamCount = Self.deviceStreamCount(deviceID: newAggID, scope: kAudioDevicePropertyScopeInput)
            let enabledFromStream = max(0, inputStreamCount - tapBufCount)
            if inputStreamCount > 0 && enabledFromStream > 0 {
                Self.configureInputStreamUsage(
                    deviceID: newAggID,
                    ioProcID: validIOProc,
                    totalInputStreams: inputStreamCount,
                    enabledFromIndex: enabledFromStream
                )
            }
        }

        let startStatus = AudioDeviceStart(newAggID, validIOProc)
        lastOSStatus = startStatus
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(newAggID, validIOProc)
            retainedRef.release()
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            recordSetupFailure(deviceKey: currentDeviceKey)
            publishSnapshot(
                status: .unavailable("Could not start CoreAudio studio device (OSStatus \(startStatus))."),
                measured: nil
            )
            return
        }

        resources.tapID = newTapID
        resources.aggregateDeviceID = newAggID
        resources.ioProcID = validIOProc
        resources.ioProcControlRef = retainedRef
        self.processor = newProcessor
        self.tapUUID = tapDesc.uuid
        self.tappedProcessIDs = processSet
        self.tappedProcessPIDs = currentPIDs
        self.tappedOutputDeviceID = outputDeviceID
        self.tappedOutputDeviceUID = outputUID
        self.tappedOutputDeviceName = outputName
        self.tappedSampleRate = resolvedRate
        self.tappedInputBufferOffset = resolvedTapOffset
        self.tappedInputBufferCount = aggInputBufCount
        self.isTapPromotedToMutedWhenTapped = false
        self.consecutivePhase2ProgressTicks = 0
        self.audibleSilenceStartedAt = nil
        self.lastObservedIOProcCallbacks = 0

        installDeviceListeners(on: outputDeviceID)

        publishSnapshot(status: .probingSignal, measured: nil)
    }

    private func recordSetupFailure(deviceKey: String) {
        if failedDeviceKey == deviceKey {
            consecutiveFailures += 1
        } else {
            failedDeviceKey = deviceKey
            consecutiveFailures = 1
        }
        let backoffSec = min(15.0, pow(2.0, Double(consecutiveFailures)))
        nextRetryAllowedAt = Date().addingTimeInterval(backoffSec)
    }

    private func teardownTap(synchronous: Bool = false) {
        let wasPromoted = isTapPromotedToMutedWhenTapped
        resources.removeDeviceListeners()

        if wasPromoted {
            // Mute processor smoothly BEFORE releasing `.mutedWhenTapped` so users never hear
            // a 100% full-volume blast while `<video>.volume` restores.
            processor?.setOutputEnabled(false)
        }

        if synchronous {
            if wasPromoted {
                onWillTeardownActiveTap?({})
            }
            resources.teardownTapResourcesSync()
        } else if wasPromoted {
            let handles = resources.detachHandles()
            var didScheduleTeardown = false
            let scheduleTeardownOnce: @MainActor () -> Void = {
                guard !didScheduleTeardown else { return }
                didScheduleTeardown = true
                CoreAudioTapResourceHolder.teardownDetachedHandlesAsync(handles, settleDelayMs: 0)
            }
            if let hook = onWillTeardownActiveTap {
                // Bounded 150 ms fallback ensures HAL teardown completes even if JS evaluation stalls.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    scheduleTeardownOnce()
                }
                hook(scheduleTeardownOnce)
            } else {
                CoreAudioTapResourceHolder.teardownDetachedHandlesAsync(handles, settleDelayMs: 75)
            }
        } else {
            resources.teardownTapResourcesAsync(settleDelayMs: 0)
        }

        processor = nil
        tapUUID = nil
        tappedProcessIDs.removeAll()
        tappedProcessPIDs.removeAll()
        tappedOutputDeviceID = AudioObjectID(kAudioObjectUnknown)
        tappedOutputDeviceUID = nil
        tappedOutputDeviceName = nil
        tappedSampleRate = 0.0
        tappedInputBufferOffset = 0
        tappedInputBufferCount = 0
        isTapPromotedToMutedWhenTapped = false
        consecutivePhase2ProgressTicks = 0
        audibleSilenceStartedAt = nil
        lastObservedIOProcCallbacks = 0
    }

    private func permissionGuidanceMessage() -> String {
        if isAdHocSigned {
            return "macOS blocked audio capture (unsigned ad-hoc builds lose TCC permission on each update). In System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only, select TubeGuide, click − to remove it (or run `tccutil reset AudioCapture com.astundzia.tubeguide`), then quit and relaunch TubeGuide."
        }
        return "Allow TubeGuide in System Settings → Privacy & Security → Screen & System Audio Recording (System Audio Recording Only), then quit and relaunch TubeGuide."
    }

    private func publishSnapshot(
        status: MacAudioEngineStatus,
        measured: MacStudioAudioProcessor.MeasuredSnapshot?
    ) {
        let targetLUFS = AudioDSPProfile.profile(for: desiredAudioMode).targetLUFS
        let inDbfs = measured.map {
            $0.lastInputPeak > 0 ? LoudnessEnvelopeProcessor.linearToDb(Double($0.lastInputPeak)) : LoudnessEnvelopeProcessor.silenceFloorDbfs
        } ?? LoudnessEnvelopeProcessor.silenceFloorDbfs
        let outDbfs = measured.map {
            $0.lastOutputPeak > 0 ? LoudnessEnvelopeProcessor.linearToDb(Double($0.lastOutputPeak)) : LoudnessEnvelopeProcessor.silenceFloorDbfs
        } ?? LoudnessEnvelopeProcessor.silenceFloorDbfs

        let next = MacAudioEngineSnapshot(
            status: status,
            audioMode: desiredAudioMode,
            speechEnhancementMode: desiredSpeechMode,
            gainDb: measured?.telemetry.gainDb ?? 0.0,
            estimatedLUFS: measured?.telemetry.estimatedLUFS ?? targetLUFS,
            isSoundIsolationUnitLoaded: processor?.isSoundIsolationAvailable ?? false,
            isSpeechEQLoaded: processor?.isSpeechEQAvailable ?? false,
            hasReceivedSignal: measured?.hasReceivedSignal ?? false,
            tappedProcessCount: tappedProcessIDs.count,
            tappedProcessPIDs: tappedProcessPIDs,
            sampleRate: tappedSampleRate,
            outputDeviceName: tappedOutputDeviceName,
            tapInputBufferOffset: tappedInputBufferOffset,
            ioProcCallbackCount: measured?.ioProcCallbackCount ?? 0,
            lastInputPeakDbfs: inDbfs,
            lastOutputPeakDbfs: outDbfs,
            lastOSStatus: lastOSStatus,
            isAdHocSigned: isAdHocSigned
        )
        if next != snapshot {
            snapshot = next
            onSnapshotChanged?(next)
        }
    }

    // MARK: - CoreAudio Property Listeners (Instant Hot-Plug & Sample-Rate Reaction)

    private func installDefaultOutputListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.failedDeviceKey = nil
                self.consecutiveFailures = 0
                self.nextRetryAllowedAt = nil
                if self.needsDSPProcessing && !self.isPermissionBlocked {
                    self.reconcileTapState()
                }
            }
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main,
            listener
        ) == noErr {
            resources.defaultOutputListener = listener
        }
    }

    private func installDeviceListeners(on deviceID: AudioObjectID) {
        resources.removeDeviceListeners()
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return }

        let addresses: [AudioObjectPropertyAddress] = [
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
        ]

        for var addr in addresses {
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.needsDSPProcessing && !self.isPermissionBlocked {
                        self.reconcileTapState()
                    }
                }
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &addr, DispatchQueue.main, listener) == noErr {
                resources.deviceListeners.append((objectID: deviceID, address: addr, block: listener))
            }
        }

        // Also listen to output stream VirtualFormat changes so passthrough/format switches trigger teardown immediately.
        let outputStreams = Self.deviceStreamIDs(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput)
        for streamID in outputStreams {
            var fmtAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyVirtualFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let streamListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.needsDSPProcessing && !self.isPermissionBlocked {
                        self.reconcileTapState()
                    }
                }
            }
            if AudioObjectAddPropertyListenerBlock(streamID, &fmtAddr, DispatchQueue.main, streamListener) == noErr {
                resources.deviceListeners.append((objectID: streamID, address: fmtAddr, block: streamListener))
            }
        }
    }

    // MARK: - CoreAudio Process Discovery & Pure Filter (Testably Excludes Self!)

    private typealias ResponsibilityFn = @convention(c) (pid_t) -> pid_t

    private nonisolated static let lookupResponsiblePID: ResponsibilityFn? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let sym = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(sym, to: ResponsibilityFn.self)
    }()

    /// Pure, unit-testable process selector that STRICTLY EXCLUDES `ownerPID` (preventing TubeGuide
    /// from self-muting its own aggregate device output when `.mutedWhenTapped` is active) and selects
    /// only TubeGuide's attributed WebKit audio-rendering helpers (`com.apple.WebKit.GPU` / `WebContent`).
    public nonisolated static func filterWebKitAudioProcesses(
        candidates: [AudioProcessCandidate],
        ownerPID: pid_t,
        ownerResponsiblePID: pid_t?
    ) -> [AudioProcessCandidate] {
        let isStandaloneApp = (ownerResponsiblePID == nil || ownerResponsiblePID == ownerPID)
        var matched: [AudioProcessCandidate] = []

        for candidate in candidates {
            // CRITICAL: NEVER tap or mute our own process — TubeGuide's own IOProc plays the
            // processed DSP audio back to speakers from `ownerPID`!
            if candidate.pid == ownerPID || candidate.pid <= 0 {
                continue
            }

            let isWebKitAudioBundle: Bool = {
                guard let bid = candidate.bundleID else { return false }
                return bid == "com.apple.WebKit.GPU" || bid == "com.apple.WebKit.WebContent"
            }()
            guard isWebKitAudioBundle else { continue }

            if isStandaloneApp {
                if candidate.responsiblePID == ownerPID {
                    matched.append(candidate)
                }
            } else if let ownerResp = ownerResponsiblePID, candidate.responsiblePID == ownerResp {
                // Non-LaunchServices dev/CLI launch (`swift run`): match only actively outputting
                // WebKit helpers sharing the same ancestor responsibility PID.
                if candidate.isRunningOutput {
                    matched.append(candidate)
                }
            }
        }
        return matched
    }

    /// Returns all CoreAudio `AudioObjectID`s belonging to TubeGuide's attributed WebKit audio
    /// helper processes (`com.apple.WebKit.GPU`), strictly excluding `ownerPID` itself.
    public nonisolated static func discoverTubeGuideAudioProcessObjects(
        ownerPID: pid_t = getpid()
    ) -> [AudioObjectID] {
        discoverTubeGuideAudioProcessDetails(ownerPID: ownerPID).map(\.objectID)
    }

    private nonisolated static func discoverTubeGuideAudioProcessDetails(
        ownerPID: pid_t = getpid()
    ) -> [AudioProcessCandidate] {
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

        let ownerResp = lookupResponsiblePID?(ownerPID)
        var candidates: [AudioProcessCandidate] = []
        candidates.reserveCapacity(objects.count)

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
                continue
            }

            let bundleID = stringProperty(objectID: objID, selector: kAudioProcessPropertyBundleID)
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(objID, &runAddr, 0, nil, &runSize, &running)

            candidates.append(
                AudioProcessCandidate(
                    objectID: objID,
                    pid: pid,
                    responsiblePID: lookupResponsiblePID?(pid),
                    bundleID: bundleID,
                    isRunningOutput: running != 0
                )
            )
        }

        return filterWebKitAudioProcesses(
            candidates: candidates,
            ownerPID: ownerPID,
            ownerResponsiblePID: ownerResp
        )
    }

    // MARK: - CoreAudio Device & Format Inspection Helpers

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

    private nonisolated static func isDeviceAlive(deviceID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &alive) == noErr else {
            return false
        }
        return alive != 0
    }

    private nonisolated static func transportType(deviceID: AudioObjectID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport)
        return transport
    }

    private nonisolated static func streamConfigurationBufferCount(
        deviceID: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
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

    private nonisolated static func tapStreamFormat(tapID: AudioObjectID) -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd) == noErr else {
            return nil
        }
        return asbd
    }

    private nonisolated static func firstStreamVirtualFormat(
        deviceID: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) -> AudioStreamBasicDescription? {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &byteSize) == noErr,
              byteSize >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return nil
        }
        let count = Int(byteSize) / MemoryLayout<AudioObjectID>.size
        var streamIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, nil, &byteSize, &streamIDs) == noErr,
              let firstStream = streamIDs.first else {
            return nil
        }
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(firstStream, &fmtAddr, 0, nil, &fmtSize, &asbd) == noErr else {
            return nil
        }
        return asbd
    }

    private nonisolated static func isFloat32LinearPCM(_ asbd: AudioStreamBasicDescription) -> Bool {
        asbd.mFormatID == kAudioFormatLinearPCM
            && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && asbd.mBitsPerChannel == 32
    }

    private nonisolated static func deviceStreamIDs(
        deviceID: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) -> [AudioObjectID] {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &byteSize) == noErr,
              byteSize >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return []
        }
        let count = Int(byteSize) / MemoryLayout<AudioObjectID>.size
        var streamIDs = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, nil, &byteSize, &streamIDs) == noErr else {
            return []
        }
        return streamIDs
    }

    private nonisolated static func deviceStreamCount(
        deviceID: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) -> Int {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &byteSize) == noErr else {
            return 0
        }
        return Int(byteSize) / MemoryLayout<AudioObjectID>.size
    }

    /// Disables subdevice hardware microphone input streams (`0..<enabledFromIndex`) on the
    /// aggregate device IOProc so duplex devices (headsets, AirPods, Studio Display, Wave XLR)
    /// do not activate their microphone or drop Bluetooth headphones into HFP voice mode.
    private nonisolated static func configureInputStreamUsage(
        deviceID: AudioObjectID,
        ioProcID: AudioDeviceIOProcID,
        totalInputStreams: Int,
        enabledFromIndex: Int
    ) {
        guard totalInputStreams > 0 else { return }
        let byteSize = MemoryLayout<AudioHardwareIOProcStreamUsage>.size
            + max(0, totalInputStreams - 1) * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: byteSize,
            alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
        )
        defer { raw.deallocate() }
        memset(raw, 0, byteSize)

        let usagePtr = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        usagePtr.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        usagePtr.pointee.mNumberStreams = UInt32(totalInputStreams)

        let streamFlagsOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 12
        let flagsPtr = raw.advanced(by: streamFlagsOffset).assumingMemoryBound(to: UInt32.self)
        for i in 0..<totalInputStreams {
            flagsPtr[i] = (i >= enabledFromIndex) ? 1 : 0
        }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(byteSize), raw)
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

    private nonisolated static func detectAdHocCodeSignature() -> Bool {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let code = selfCode else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let sCode = staticCode else {
            return false
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let flags = info[kSecCodeInfoFlags as String] as? UInt32 else {
            return false
        }
        return (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
    }
}
#endif
