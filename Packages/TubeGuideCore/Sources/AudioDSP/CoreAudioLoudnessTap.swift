import AVFoundation
import Foundation
import MediaToolbox
import os
import TubeGuideDomain

/// Errors thrown when constructing a CoreAudio `MTAudioProcessingTap` audio mix.
public enum CoreAudioLoudnessTapError: Error, Sendable, Equatable, LocalizedError {
    case tapCreationFailed(OSStatus)
    case noAudioTracksAvailable

    public var errorDescription: String? {
        switch self {
        case .tapCreationFailed(let status):
            return "Failed to create CoreAudio MTAudioProcessingTap (OSStatus \(status))."
        case .noAudioTracksAvailable:
            return "AVAsset did not expose any audio tracks for CoreAudio MTAudioProcessingTap attachment."
        }
    }
}

/// Fixed-capacity, pre-allocated rolling energy ring buffer for zero-allocation real-time RMS metering.
private struct RealTimeEnergyRing {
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

/// Zero-allocation Stage 3 soft-knee leveling compressor + `-1.0 dBFS` brickwall safety limiter.
private struct RealTimeDynamicsStage {
    struct Coefficients {
        let compAttack: Double
        let compRelease: Double
        let limiterRelease: Double
        let ceilingLinear: Double
    }

    private static let ln10Over20: Double = log(10.0) / 20.0

    var compressorEnvelopeDb: Double = 0.0
    var limiterGainLinear: Double = 1.0

    mutating func reset() {
        compressorEnvelopeDb = 0.0
        limiterGainLinear = 1.0
    }

    static func coefficients(for profile: AudioDSPProfile, sampleRate: Double) -> Coefficients {
        let comp = profile.levelingCompressor
        let lim = profile.brickwallLimiter
        let ceiling = lim.enabled
            ? min(AudioNormalizationTapContext.brickwallCeilingLinear, LoudnessEnvelopeProcessor.dbToLinear(lim.threshold))
            : AudioNormalizationTapContext.brickwallCeilingLinear
        return Coefficients(
            compAttack: comp.enabled ? exp(-1.0 / max(1.0, comp.attack * sampleRate)) : 0.0,
            compRelease: comp.enabled ? exp(-1.0 / max(1.0, comp.release * sampleRate)) : 0.0,
            limiterRelease: lim.enabled ? exp(-1.0 / max(1.0, lim.release * sampleRate)) : 0.0,
            ceilingLinear: ceiling
        )
    }

    @inline(__always)
    mutating func stepGain(framePeak: Double, profile: AudioDSPProfile, coeffs: Coefficients) -> Double {
        var dynamicsLinear = 1.0
        let comp = profile.levelingCompressor
        let lim = profile.brickwallLimiter

        if comp.enabled {
            let inputDb = LoudnessEnvelopeProcessor.linearToDb(framePeak)
            let reductionDb = Self.softKneeReductionDb(
                inputDb: inputDb,
                thresholdDb: comp.threshold,
                kneeDb: comp.knee,
                ratio: comp.ratio
            )
            let coeff = reductionDb < compressorEnvelopeDb ? coeffs.compAttack : coeffs.compRelease
            compressorEnvelopeDb = (coeff * compressorEnvelopeDb) + ((1.0 - coeff) * reductionDb)
            dynamicsLinear = exp(compressorEnvelopeDb * Self.ln10Over20)
        } else {
            compressorEnvelopeDb = 0.0
        }

        if lim.enabled {
            let postCompPeak = framePeak * dynamicsLinear
            let requiredGain = postCompPeak > coeffs.ceilingLinear ? (coeffs.ceilingLinear / postCompPeak) : 1.0
            if requiredGain < limiterGainLinear {
                limiterGainLinear = requiredGain
            } else {
                limiterGainLinear = (coeffs.limiterRelease * limiterGainLinear)
                    + ((1.0 - coeffs.limiterRelease) * requiredGain)
            }
            dynamicsLinear *= limiterGainLinear
        } else {
            limiterGainLinear = 1.0
        }

        return dynamicsLinear
    }

    @inline(__always)
    private static func softKneeReductionDb(
        inputDb: Double,
        thresholdDb: Double,
        kneeDb: Double,
        ratio: Double
    ) -> Double {
        guard ratio > 1.0 else { return 0.0 }
        let overshoot = inputDb - thresholdDb
        let slope = (1.0 / ratio) - 1.0
        if kneeDb <= 0.0 {
            return overshoot > 0.0 ? (slope * overshoot) : 0.0
        }
        let halfKnee = kneeDb * 0.5
        if overshoot <= -halfKnee {
            return 0.0
        } else if overshoot < halfKnee {
            let x = overshoot + halfKnee
            return slope * (x * x) / (2.0 * kneeDb)
        }
        return slope * overshoot
    }
}

/// Real-time safe CoreAudio `MTAudioProcessingTap` DSP context implementing TubeGuide's
/// 3-stage `-16 LUFS` broadcast loudness normalizer with zero heap allocations on the
/// audio render thread.
public final class AudioNormalizationTapContext: @unchecked Sendable {
    /// Brickwall safety ceiling in dBFS (`-1.0 dBFS`).
    public static let brickwallCeilingDbfs: Double = -1.0
    /// Linear amplitude corresponding to `-1.0 dBFS` (`10^(-1 / 20) ≈ 0.89125`).
    public static let brickwallCeilingLinear: Double = pow(10.0, brickwallCeilingDbfs / 20.0)

    private static let defaultSampleRate: Double = 48_000.0
    private static let ringCapacity: Int = 2048

    private struct ParameterState {
        var mode: AudioNormalizationMode
        var creatorLoudnessDb: Double?
        var modeVersion: UInt64 = 0
        var creatorLoudnessVersion: UInt64 = 0
        var resetVersion: UInt64 = 0
    }

    private struct TelemetryState {
        var appliedGainDb: Double
        var estimatedLUFS: Double
        var mode: AudioNormalizationMode
    }

    private struct FormatState {
        var sampleRate: Double = AudioNormalizationTapContext.defaultSampleRate
        var isSupportedFloat32: Bool = true
    }

    private let parameterLock: OSAllocatedUnfairLock<ParameterState>
    private let telemetryLock: OSAllocatedUnfairLock<TelemetryState>
    private let formatLock: OSAllocatedUnfairLock<FormatState>

    private var momentaryRing: RealTimeEnergyRing
    private var shortTermRing: RealTimeEnergyRing
    private var dynamics = RealTimeDynamicsStage()

    private var renderMode: AudioNormalizationMode
    private var renderCreatorLoudnessDb: Double?
    private var appliedModeVersion: UInt64 = 0
    private var appliedCreatorLoudnessVersion: UInt64 = 0
    private var appliedResetVersion: UInt64 = 0

    private var currentGainDb: Double
    private var smoothedLinearGain: Double
    private var estimatedLUFS: Double

    public init(mode: AudioNormalizationMode = .standardBroadcast, creatorLoudnessDb: Double? = nil) {
        let preGain = LoudnessEnvelopeProcessor.initialPreGainDb(contentLoudnessDb: creatorLoudnessDb, mode: mode)
        let profile = AudioDSPProfile.profile(for: mode)
        let initLUFS = (profile.enabled && creatorLoudnessDb?.isFinite == true)
            ? ((creatorLoudnessDb ?? profile.targetLUFS) + preGain)
            : profile.targetLUFS

        self.parameterLock = OSAllocatedUnfairLock(
            initialState: ParameterState(mode: mode, creatorLoudnessDb: creatorLoudnessDb)
        )
        self.telemetryLock = OSAllocatedUnfairLock(
            initialState: TelemetryState(appliedGainDb: preGain, estimatedLUFS: initLUFS, mode: mode)
        )
        self.formatLock = OSAllocatedUnfairLock(initialState: FormatState())
        self.momentaryRing = RealTimeEnergyRing(capacity: Self.ringCapacity)
        self.shortTermRing = RealTimeEnergyRing(capacity: Self.ringCapacity)
        self.renderMode = mode
        self.renderCreatorLoudnessDb = creatorLoudnessDb
        self.currentGainDb = preGain
        self.smoothedLinearGain = profile.enabled ? LoudnessEnvelopeProcessor.dbToLinear(preGain) : 1.0
        self.estimatedLUFS = initLUFS
    }

    deinit {
        momentaryRing.deallocate()
        shortTermRing.deallocate()
    }

    /// Updates the active `AudioNormalizationMode` live without recreating the `AVPlayerItem`.
    public func setMode(_ mode: AudioNormalizationMode) {
        let creatorLoudness = parameterLock.withLock { state -> Double? in
            state.mode = mode
            state.modeVersion &+= 1
            return state.creatorLoudnessDb
        }

        let profile = AudioDSPProfile.profile(for: mode)
        telemetryLock.withLock { telemetry in
            let wasOff = !AudioDSPProfile.profile(for: telemetry.mode).enabled
            telemetry.mode = mode
            if !profile.enabled {
                telemetry.appliedGainDb = 0.0
                telemetry.estimatedLUFS = profile.targetLUFS
            } else if wasOff, let creatorLoudness, creatorLoudness.isFinite {
                let preGain = LoudnessEnvelopeProcessor.initialPreGainDb(contentLoudnessDb: creatorLoudness, mode: mode)
                telemetry.appliedGainDb = preGain
                telemetry.estimatedLUFS = creatorLoudness + preGain
            } else {
                let upper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0
                telemetry.appliedGainDb = min(upper, max(profile.minGainDb, telemetry.appliedGainDb))
            }
        }
    }

    /// Updates Stage 1 creator loudness telemetry (absolute LUFS) live without recreating the `AVPlayerItem`.
    public func setCreatorLoudnessDb(_ loudnessDb: Double?) {
        let sanitized = (loudnessDb?.isFinite == true) ? loudnessDb : nil
        let activeMode = parameterLock.withLock { state -> AudioNormalizationMode in
            state.creatorLoudnessDb = sanitized
            state.creatorLoudnessVersion &+= 1
            return state.mode
        }
        let preGain = LoudnessEnvelopeProcessor.initialPreGainDb(contentLoudnessDb: sanitized, mode: activeMode)
        let profile = AudioDSPProfile.profile(for: activeMode)
        telemetryLock.withLock { telemetry in
            telemetry.mode = activeMode
            telemetry.appliedGainDb = preGain
            telemetry.estimatedLUFS = (profile.enabled && sanitized != nil)
                ? ((sanitized ?? profile.targetLUFS) + preGain)
                : profile.targetLUFS
        }
    }

    public func currentMode() -> AudioNormalizationMode {
        parameterLock.withLock { $0.mode }
    }

    /// Returns the live Stage 1 + Stage 2 applied normalization gain in decibels for HUD telemetry.
    public func currentAppliedGainDb() -> Double {
        telemetryLock.withLock { $0.appliedGainDb }
    }

    public func currentTelemetry() -> AudioDSPTelemetry {
        telemetryLock.withLock { AudioDSPTelemetry(gainDb: $0.appliedGainDb, estimatedLUFS: $0.estimatedLUFS, mode: $0.mode) }
    }

    public func reset() {
        let snapshot = parameterLock.withLock { state -> (AudioNormalizationMode, Double?) in
            state.resetVersion &+= 1
            return (state.mode, state.creatorLoudnessDb)
        }
        let preGain = LoudnessEnvelopeProcessor.initialPreGainDb(contentLoudnessDb: snapshot.1, mode: snapshot.0)
        let profile = AudioDSPProfile.profile(for: snapshot.0)
        telemetryLock.withLock { telemetry in
            telemetry.mode = snapshot.0
            telemetry.appliedGainDb = preGain
            telemetry.estimatedLUFS = profile.targetLUFS
        }
    }

    public func prepare(processingFormat: AudioStreamBasicDescription) {
        let isLinearPCM = processingFormat.mFormatID == kAudioFormatLinearPCM
        let isFloat = (processingFormat.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let rate = processingFormat.mSampleRate > 0.0 ? processingFormat.mSampleRate : Self.defaultSampleRate
        formatLock.withLock { state in
            state.sampleRate = rate
            state.isSupportedFloat32 = isLinearPCM && isFloat && (processingFormat.mBitsPerChannel == 32)
        }
    }

    public func unprepare() {
        dynamics.reset()
    }

    public func handleDiscontinuity() {
        momentaryRing.reset()
        shortTermRing.reset()
        dynamics.reset()
    }

    fileprivate func currentRenderFormat() -> (sampleRate: Double, isSupportedFloat32: Bool) {
        formatLock.withLockIfAvailable { ($0.sampleRate, $0.isSupportedFloat32) } ?? (Self.defaultSampleRate, false)
    }

    /// Processes a CoreAudio `AudioBufferList` in-place with zero heap allocations.
    public func processAudioBuffers(
        _ bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int,
        sampleRate: Double
    ) {
        guard frameCount > 0, sampleRate.isFinite, sampleRate > 0.0 else { return }

        syncParametersOnRenderThread()

        let profile = AudioDSPProfile.profile(for: renderMode)
        guard profile.enabled else {
            currentGainDb = 0.0
            dynamics.reset()
            estimatedLUFS = profile.targetLUFS
            // Smoothly ramp gain back to 1.0 over one buffer before entering bit-exact bypass
            // so switching normalization off never causes a single-sample click.
            if abs(smoothedLinearGain - 1.0) > 1e-4 {
                let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
                if !buffers.isEmpty {
                    let startLinear = smoothedLinearGain
                    let gainStep = (1.0 - startLinear) / Double(frameCount)
                    if buffers.count > 1 {
                        for idx in 0..<buffers.count {
                            guard let ptr = buffers[idx].mData?.assumingMemoryBound(to: Float.self) else { continue }
                            let safeFrames = min(frameCount, Int(buffers[idx].mDataByteSize) / MemoryLayout<Float>.size)
                            var g = startLinear
                            for frame in 0..<safeFrames {
                                g += gainStep
                                ptr[frame] = ptr[frame].isFinite ? Float(Double(ptr[frame]) * g) : 0.0
                            }
                        }
                    } else if let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                        let channels = max(1, Int(buffers[0].mNumberChannels))
                        let safeFrames = min(frameCount, (Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size) / channels)
                        var g = startLinear
                        for frame in 0..<safeFrames {
                            g += gainStep
                            let base = frame * channels
                            for ch in 0..<channels {
                                let idx = base + ch
                                ptr[idx] = ptr[idx].isFinite ? Float(Double(ptr[idx]) * g) : 0.0
                            }
                        }
                    }
                }
            }
            smoothedLinearGain = 1.0
            publishTelemetryOnRenderThread()
            return
        }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !buffers.isEmpty else { return }

        let measurement = buffers.count > 1
            ? measurePlanarMeanSquare(buffers: buffers, requestedFrames: frameCount)
            : measureInterleavedMeanSquare(buffer: buffers[0], requestedFrames: frameCount)
        guard measurement.frames > 0 else { return }

        let dt = Double(measurement.frames) / sampleRate
        momentaryRing.push(meanSquare: measurement.meanSquare, durationSec: dt, windowLimitSec: Double(profile.momentaryWindowMs) / 1000.0)
        shortTermRing.push(meanSquare: measurement.meanSquare, durationSec: dt, windowLimitSec: Double(profile.shortTermWindowMs) / 1000.0)

        let momentaryDbfs = momentaryRing.rmsDbfs()
        let shortTermDbfs = shortTermRing.rmsDbfs()
        currentGainDb = LoudnessEnvelopeProcessor.stepAGC(
            currentGainDb: currentGainDb,
            momentaryRmsDbfs: momentaryDbfs,
            shortTermRmsDbfs: shortTermDbfs,
            deltaTimeSec: dt,
            mode: renderMode
        )
        estimatedLUFS = LoudnessEnvelopeProcessor.estimatedOutputLUFS(
            inputRmsDbfs: max(momentaryDbfs, shortTermDbfs),
            appliedGainDb: currentGainDb,
            fallbackLUFS: estimatedLUFS
        )

        let startLinear = smoothedLinearGain
        let targetLinear = LoudnessEnvelopeProcessor.dbToLinear(currentGainDb)
        smoothedLinearGain = targetLinear

        if buffers.count > 1 {
            applyPlanarDSP(
                buffers: buffers,
                frameCount: measurement.frames,
                sampleRate: sampleRate,
                startLinear: startLinear,
                targetLinear: targetLinear,
                profile: profile
            )
        } else {
            applyInterleavedDSP(
                buffer: buffers[0],
                frameCount: measurement.frames,
                sampleRate: sampleRate,
                startLinear: startLinear,
                targetLinear: targetLinear,
                profile: profile
            )
        }
        publishTelemetryOnRenderThread()
    }
}

private extension AudioNormalizationTapContext {
    func syncParametersOnRenderThread() {
        guard let latest = parameterLock.withLockIfAvailable({ $0 }) else { return }

        if latest.resetVersion != appliedResetVersion {
            appliedResetVersion = latest.resetVersion
            appliedModeVersion = latest.modeVersion
            appliedCreatorLoudnessVersion = latest.creatorLoudnessVersion
            renderMode = latest.mode
            renderCreatorLoudnessDb = latest.creatorLoudnessDb
            momentaryRing.reset()
            shortTermRing.reset()
            dynamics.reset()
            let preGain = LoudnessEnvelopeProcessor.initialPreGainDb(contentLoudnessDb: renderCreatorLoudnessDb, mode: renderMode)
            let profile = AudioDSPProfile.profile(for: renderMode)
            currentGainDb = preGain
            estimatedLUFS = profile.targetLUFS
            return
        }

        if latest.modeVersion != appliedModeVersion {
            let wasEnabled = AudioDSPProfile.profile(for: renderMode).enabled
            appliedModeVersion = latest.modeVersion
            renderMode = latest.mode
            let nextProfile = AudioDSPProfile.profile(for: renderMode)
            if !nextProfile.enabled {
                currentGainDb = 0.0
                dynamics.reset()
                estimatedLUFS = nextProfile.targetLUFS
            } else if !wasEnabled {
                currentGainDb = LoudnessEnvelopeProcessor.initialPreGainDb(contentLoudnessDb: latest.creatorLoudnessDb, mode: renderMode)
            } else {
                let upper = nextProfile.allowBoost ? nextProfile.maxMakeupGainDb : 0.0
                currentGainDb = min(upper, max(nextProfile.minGainDb, currentGainDb))
                if !nextProfile.levelingCompressor.enabled { dynamics.compressorEnvelopeDb = 0.0 }
            }
        }

        if latest.creatorLoudnessVersion != appliedCreatorLoudnessVersion {
            appliedCreatorLoudnessVersion = latest.creatorLoudnessVersion
            renderCreatorLoudnessDb = latest.creatorLoudnessDb
            momentaryRing.reset()
            shortTermRing.reset()
            currentGainDb = LoudnessEnvelopeProcessor.initialPreGainDb(contentLoudnessDb: renderCreatorLoudnessDb, mode: renderMode)
        }
    }

    func publishTelemetryOnRenderThread() {
        let gainDb = currentGainDb
        let lufs = estimatedLUFS
        let mode = renderMode
        _ = telemetryLock.withLockIfAvailable { state in
            state.appliedGainDb = gainDb
            state.estimatedLUFS = lufs
            state.mode = mode
        }
    }

    func measurePlanarMeanSquare(
        buffers: UnsafeMutableAudioBufferListPointer,
        requestedFrames: Int
    ) -> (meanSquare: Double, frames: Int) {
        var usableFrames = requestedFrames
        for idx in 0..<buffers.count {
            usableFrames = min(usableFrames, Int(buffers[idx].mDataByteSize) / MemoryLayout<Float>.size)
        }
        guard usableFrames > 0 else { return (0.0, 0) }
        var sumSq = 0.0
        var count = 0
        for idx in 0..<buffers.count {
            guard let ptr = buffers[idx].mData?.assumingMemoryBound(to: Float.self) else { continue }
            for frame in 0..<usableFrames where ptr[frame].isFinite {
                let val = Double(ptr[frame])
                sumSq += val * val
                count += 1
            }
        }
        return (count > 0 ? sumSq / Double(count) : 0.0, usableFrames)
    }

    func measureInterleavedMeanSquare(
        buffer: AudioBuffer,
        requestedFrames: Int
    ) -> (meanSquare: Double, frames: Int) {
        let channels = max(1, Int(buffer.mNumberChannels))
        let usableFrames = min(requestedFrames, (Int(buffer.mDataByteSize) / MemoryLayout<Float>.size) / channels)
        guard usableFrames > 0, let ptr = buffer.mData?.assumingMemoryBound(to: Float.self) else { return (0.0, 0) }
        var sumSq = 0.0
        var count = 0
        for idx in 0..<(usableFrames * channels) where ptr[idx].isFinite {
            let val = Double(ptr[idx])
            sumSq += val * val
            count += 1
        }
        return (count > 0 ? sumSq / Double(count) : 0.0, usableFrames)
    }

    func applyPlanarDSP(
        buffers: UnsafeMutableAudioBufferListPointer,
        frameCount: Int,
        sampleRate: Double,
        startLinear: Double,
        targetLinear: Double,
        profile: AudioDSPProfile
    ) {
        let gainStep = (targetLinear - startLinear) / Double(frameCount)
        let coeffs = RealTimeDynamicsStage.coefficients(for: profile, sampleRate: sampleRate)
        var agcLinear = startLinear

        for frame in 0..<frameCount {
            agcLinear += gainStep
            var framePeak = 0.0
            for idx in 0..<buffers.count {
                guard let ptr = buffers[idx].mData?.assumingMemoryBound(to: Float.self) else { continue }
                let scaled = ptr[frame].isFinite ? (Double(ptr[frame]) * agcLinear) : 0.0
                ptr[frame] = Float(scaled)
                framePeak = max(framePeak, abs(scaled))
            }
            let dynGain = dynamics.stepGain(framePeak: framePeak, profile: profile, coeffs: coeffs)
            for idx in 0..<buffers.count {
                guard let ptr = buffers[idx].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var outVal = Double(ptr[frame]) * dynGain
                if profile.brickwallLimiter.enabled {
                    outVal = max(-coeffs.ceilingLinear, min(coeffs.ceilingLinear, outVal))
                }
                ptr[frame] = Float(outVal)
            }
        }
    }

    func applyInterleavedDSP(
        buffer: AudioBuffer,
        frameCount: Int,
        sampleRate: Double,
        startLinear: Double,
        targetLinear: Double,
        profile: AudioDSPProfile
    ) {
        guard let ptr = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
        let channels = max(1, Int(buffer.mNumberChannels))
        let gainStep = (targetLinear - startLinear) / Double(frameCount)
        let coeffs = RealTimeDynamicsStage.coefficients(for: profile, sampleRate: sampleRate)
        var agcLinear = startLinear

        for frame in 0..<frameCount {
            agcLinear += gainStep
            let base = frame * channels
            var framePeak = 0.0
            for ch in 0..<channels {
                let scaled = ptr[base + ch].isFinite ? (Double(ptr[base + ch]) * agcLinear) : 0.0
                ptr[base + ch] = Float(scaled)
                framePeak = max(framePeak, abs(scaled))
            }
            let dynGain = dynamics.stepGain(framePeak: framePeak, profile: profile, coeffs: coeffs)
            for ch in 0..<channels {
                var outVal = Double(ptr[base + ch]) * dynGain
                if profile.brickwallLimiter.enabled {
                    outVal = max(-coeffs.ceilingLinear, min(coeffs.ceilingLinear, outVal))
                }
                ptr[base + ch] = Float(outVal)
            }
        }
    }
}

/// Thread-safe handle allowing live UI mode switching, creator loudness updates, telemetry reads,
/// and deterministic float32 sample testing against attached `AudioNormalizationTapContext`s.
public final class CoreAudioLoudnessTapHandle: Sendable {
    private let contexts: [AudioNormalizationTapContext]

    public init(mode: AudioNormalizationMode = .standardBroadcast, creatorLoudnessDb: Double? = nil) {
        self.contexts = [AudioNormalizationTapContext(mode: mode, creatorLoudnessDb: creatorLoudnessDb)]
    }

    internal init(contexts: [AudioNormalizationTapContext]) {
        precondition(!contexts.isEmpty, "CoreAudioLoudnessTapHandle requires at least one tap context.")
        self.contexts = contexts
    }

    public func setMode(_ mode: AudioNormalizationMode) {
        for context in contexts { context.setMode(mode) }
    }

    public func setCreatorLoudnessDb(_ loudnessDb: Double?) {
        for context in contexts { context.setCreatorLoudnessDb(loudnessDb) }
    }

    public func currentMode() -> AudioNormalizationMode { contexts[0].currentMode() }
    public func currentAppliedGainDb() -> Double { contexts[0].currentAppliedGainDb() }
    public func currentTelemetry() -> AudioDSPTelemetry { contexts[0].currentTelemetry() }

    public func reset() {
        for context in contexts { context.reset() }
    }

    /// Deterministic test entry point invoking the exact real-time `processAudioBuffers` kernel
    /// on interleaved float32 PCM samples.
    public func processFloatSamples(_ samples: inout [Float], sampleRate: Double, channels: Int = 1) {
        guard !samples.isEmpty, sampleRate.isFinite, sampleRate > 0.0, channels > 0 else { return }
        let frameCount = samples.count / channels
        guard frameCount > 0 else { return }
        let byteSize = UInt32(frameCount * channels * MemoryLayout<Float>.size)
        let primaryContext = contexts[0]

        samples.withUnsafeMutableBytes { rawBuffer in
            var bufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels),
                    mDataByteSize: byteSize,
                    mData: rawBuffer.baseAddress
                )
            )
            primaryContext.processAudioBuffers(&bufferList, frameCount: frameCount, sampleRate: sampleRate)
        }
    }
}

/// Factory attaching real-time CoreAudio `MTAudioProcessingTap` `-16 LUFS` loudness normalizers
/// to every audio track of an `AVAsset` via `AVMutableAudioMix`.
public enum CoreAudioLoudnessTapFactory {
    public static func makeAudioMix(
        for asset: AVAsset,
        mode: AudioNormalizationMode = .standardBroadcast,
        creatorLoudnessDb: Double? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> (audioMix: AVAudioMix, handle: CoreAudioLoudnessTapHandle) {
        _ = isolation
        try Task.checkCancellation()

        let trackIDs: [CMPersistentTrackID] = try await withCheckedThrowingContinuation { continuation in
            Self.fetchAudioTrackIDs(from: asset) { continuation.resume(with: $0) }
        }
        try Task.checkCancellation()

        return try makeAudioMix(
            forTrackIDs: trackIDs,
            mode: mode,
            creatorLoudnessDb: creatorLoudnessDb
        )
    }

    /// Constructs a CoreAudio `MTAudioProcessingTap` audio mix directly from hydrated audio track IDs
    /// (for example from `AVPlayerItem.tracks` once an HLS stream reaches `.readyToPlay`).
    public static func makeAudioMix(
        forTrackIDs trackIDs: [CMPersistentTrackID],
        mode: AudioNormalizationMode = .standardBroadcast,
        creatorLoudnessDb: Double? = nil
    ) throws -> (audioMix: AVAudioMix, handle: CoreAudioLoudnessTapHandle) {
        guard !trackIDs.isEmpty else {
            throw CoreAudioLoudnessTapError.noAudioTracksAvailable
        }

        let mix = AVMutableAudioMix()
        var inputParameters: [AVMutableAudioMixInputParameters] = []
        var contexts: [AudioNormalizationTapContext] = []
        inputParameters.reserveCapacity(trackIDs.count)
        contexts.reserveCapacity(trackIDs.count)

        for trackID in trackIDs {
            let context = AudioNormalizationTapContext(mode: mode, creatorLoudnessDb: creatorLoudnessDb)
            let tap = try createTap(context: context)
            let params = AVMutableAudioMixInputParameters()
            params.trackID = trackID
            params.audioTapProcessor = tap
            inputParameters.append(params)
            contexts.append(context)
        }

        mix.inputParameters = inputParameters
        return (mix, CoreAudioLoudnessTapHandle(contexts: contexts))
    }

    private static func fetchAudioTrackIDs(
        from asset: AVAsset,
        completion: @escaping @Sendable (Result<[CMPersistentTrackID], Error>) -> Void
    ) {
        asset.loadTracks(withMediaType: .audio) { tracks, error in
            if let error {
                completion(.failure(error))
                return
            }
            completion(.success((tracks ?? []).map(\.trackID)))
        }
    }

    internal static func createTap(context: AudioNormalizationTapContext) throws -> MTAudioProcessingTap {
        var tapOut: MTAudioProcessingTap?

        let status = withExtendedLifetime(context) { () -> OSStatus in
            var callbacks = MTAudioProcessingTapCallbacks(
                version: kMTAudioProcessingTapCallbacksVersion_0,
                clientInfo: Unmanaged.passUnretained(context).toOpaque(),
                init: { _, clientInfo, tapStorageOut in
                    guard let clientInfo else { return }
                    let ctx = Unmanaged<AudioNormalizationTapContext>.fromOpaque(clientInfo).takeUnretainedValue()
                    tapStorageOut.pointee = Unmanaged.passRetained(ctx).toOpaque()
                },
                finalize: { tap in
                    let storage = MTAudioProcessingTapGetStorage(tap)
                    _ = Unmanaged<AudioNormalizationTapContext>.fromOpaque(storage).takeRetainedValue()
                },
                prepare: { tap, _, processingFormat in
                    let storage = MTAudioProcessingTapGetStorage(tap)
                    let ctx = Unmanaged<AudioNormalizationTapContext>.fromOpaque(storage).takeUnretainedValue()
                    ctx.prepare(processingFormat: processingFormat.pointee)
                },
                unprepare: { tap in
                    let storage = MTAudioProcessingTapGetStorage(tap)
                    let ctx = Unmanaged<AudioNormalizationTapContext>.fromOpaque(storage).takeUnretainedValue()
                    ctx.unprepare()
                },
                process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                    var sourceFlags: MTAudioProcessingTapFlags = 0
                    var timeRange = CMTimeRange.zero
                    var fetchedFrames: CMItemCount = 0

                    let sourceStatus = MTAudioProcessingTapGetSourceAudio(
                        tap, numberFrames, bufferListInOut, &sourceFlags, &timeRange, &fetchedFrames
                    )
                    flagsOut.pointee = sourceFlags
                    guard sourceStatus == noErr else {
                        numberFramesOut.pointee = 0
                        return
                    }
                    numberFramesOut.pointee = fetchedFrames
                    guard fetchedFrames > 0 else { return }

                    let storage = MTAudioProcessingTapGetStorage(tap)
                    Unmanaged<AudioNormalizationTapContext>.fromOpaque(storage)._withUnsafeGuaranteedRef { ctx in
                        if (sourceFlags & kMTAudioProcessingTapFlag_StartOfStream) != 0 {
                            ctx.handleDiscontinuity()
                        }
                        let format = ctx.currentRenderFormat()
                        guard format.isSupportedFloat32 else { return }
                        ctx.processAudioBuffers(bufferListInOut, frameCount: Int(fetchedFrames), sampleRate: format.sampleRate)
                    }
                }
            )

            let (createStatus, createdTap) = invokeMTAudioProcessingTapCreate(
                MTAudioProcessingTapCreate,
                callbacks: &callbacks,
                flags: kMTAudioProcessingTapCreationFlag_PreEffects
            )
            tapOut = createdTap
            return createStatus
        }

        guard status == noErr, let tap = tapOut else {
            throw CoreAudioLoudnessTapError.tapCreationFailed(status)
        }
        return tap
    }
}

private func invokeMTAudioProcessingTapCreate(
    _ fn: (
        CFAllocator?,
        UnsafePointer<MTAudioProcessingTapCallbacks>,
        MTAudioProcessingTapCreationFlags,
        UnsafeMutablePointer<MTAudioProcessingTap?>
    ) -> OSStatus,
    callbacks: UnsafePointer<MTAudioProcessingTapCallbacks>,
    flags: MTAudioProcessingTapCreationFlags
) -> (OSStatus, MTAudioProcessingTap?) {
    var tapOut: MTAudioProcessingTap?
    let status = fn(kCFAllocatorDefault, callbacks, flags, &tapOut)
    return (status, tapOut)
}

private func invokeMTAudioProcessingTapCreate(
    _ fn: (
        CFAllocator?,
        UnsafePointer<MTAudioProcessingTapCallbacks>,
        MTAudioProcessingTapCreationFlags,
        UnsafeMutablePointer<Unmanaged<MTAudioProcessingTap>?>
    ) -> OSStatus,
    callbacks: UnsafePointer<MTAudioProcessingTapCallbacks>,
    flags: MTAudioProcessingTapCreationFlags
) -> (OSStatus, MTAudioProcessingTap?) {
    var tapOut: Unmanaged<MTAudioProcessingTap>?
    let status = fn(kCFAllocatorDefault, callbacks, flags, &tapOut)
    return (status, tapOut?.takeRetainedValue())
}
