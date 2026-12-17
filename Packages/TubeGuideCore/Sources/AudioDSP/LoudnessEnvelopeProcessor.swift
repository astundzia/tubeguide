import Foundation
import TubeGuideDomain

/// Pure Swift DSP math state machine mirroring the Web Audio 3-stage AGC loudness follower
/// for deterministic offline unit testing, pre-gain estimation, and telemetry modeling.
public struct LoudnessEnvelopeProcessor: Sendable {
    /// Hard floor for Stage 1 telemetry pre-gain and Stage 2 attenuation (dB).
    public static let minPreGainDb: Double = -18.0
    /// Hard ceiling for Stage 1/2 upward makeup gain (dB).
    public static let maxPreGainDb: Double = ConfigConstants.audioNormMaxMakeupGainDb
    /// Digital silence floor returned for empty or zero-energy sample buffers (dBFS).
    public static let silenceFloorDbfs: Double = -120.0
    /// YouTube's internal reference loudness for relative `content loudness X.XdB` telemetry (LUFS).
    public static let youtubeReferenceLUFS: Double = -14.0

    public init() {}

    // MARK: - Stage 1: YouTube Telemetry Pre-Gain

    /// Converts YouTube's relative `content loudness` offset (relative to `-14 LUFS`) into absolute LUFS.
    public func contentLoudnessLUFS(fromYouTubeRelativeDb relativeDb: Double) -> Double {
        Self.contentLoudnessLUFS(fromYouTubeRelativeDb: relativeDb)
    }

    /// Converts YouTube's relative `content loudness` offset (relative to `-14 LUFS`) into absolute LUFS.
    public static func contentLoudnessLUFS(fromYouTubeRelativeDb relativeDb: Double) -> Double {
        youtubeReferenceLUFS + relativeDb
    }

    /// Computes initial Stage 1 makeup gain (dB) from measured content loudness (LUFS).
    ///
    /// - Returns: `0.0` when `mode == .off` or `contentLoudnessDb` is missing/non-finite;
    ///   otherwise `targetLUFS - contentLoudnessDb` clamped to `[-18, +12]` (or `[-18, 0]` in `.attenuateOnly`).
    public func initialPreGainDb(
        contentLoudnessDb: Double?,
        mode: AudioNormalizationMode
    ) -> Double {
        Self.initialPreGainDb(contentLoudnessDb: contentLoudnessDb, mode: mode)
    }

    /// Computes initial Stage 1 makeup gain (dB) from measured content loudness (LUFS).
    public static func initialPreGainDb(
        contentLoudnessDb: Double?,
        mode: AudioNormalizationMode,
        maxBoostDb: Double? = nil
    ) -> Double {
        let profile = AudioDSPProfile.profile(for: mode)
        guard profile.enabled,
              let loudness = contentLoudnessDb,
              loudness.isFinite
        else {
            return 0.0
        }

        let effectiveMaxBoost = maxBoostDb.map { min(maxPreGainDb, max(0.0, $0.isFinite ? $0 : maxPreGainDb)) } ?? maxPreGainDb
        let upperBound = profile.allowBoost ? min(profile.maxMakeupGainDb, effectiveMaxBoost) : 0.0
        let lowerBound = max(profile.minGainDb, minPreGainDb)
        let rawGainDb = profile.targetLUFS - loudness
        return clamp(rawGainDb, lower: lowerBound, upper: upperBound)
    }

    // MARK: - Stage 2: Rolling Momentary/Short-Term RMS AGC Follower

    /// Advances the AGC makeup gain by `deltaTimeSec` seconds given rolling `400ms` momentary
    /// and `3000ms` short-term RMS levels (dBFS).
    ///
    /// Behavior:
    /// - Returns `0.0` immediately when `mode == .off`.
    /// - Freezes upward gain when momentary input RMS is below `noiseGateDbfs` (`-50 dBFS`)
    ///   so silent pauses never lift background hiss.
    /// - Clamps upward boost to `maxMakeupGainDb` (`+12 dB`), clamps to `<= 0` in `.attenuateOnly`,
    ///   and slews upward/downward at no more than `ConfigConstants.audioNormGainSlewDbPerSec` (`1.5 dB/sec`).
    public func stepAGC(
        currentGainDb: Double,
        momentaryRmsDbfs: Double,
        shortTermRmsDbfs: Double,
        deltaTimeSec: Double,
        mode: AudioNormalizationMode
    ) -> Double {
        Self.stepAGC(
            currentGainDb: currentGainDb,
            momentaryRmsDbfs: momentaryRmsDbfs,
            shortTermRmsDbfs: shortTermRmsDbfs,
            deltaTimeSec: deltaTimeSec,
            mode: mode
        )
    }

    /// Advances the AGC makeup gain by `deltaTimeSec` seconds given rolling `400ms` momentary
    /// and `3000ms` short-term RMS levels (dBFS).
    public static func stepAGC(
        currentGainDb: Double,
        momentaryRmsDbfs: Double,
        shortTermRmsDbfs: Double,
        deltaTimeSec: Double,
        mode: AudioNormalizationMode,
        minGainDb: Double? = nil,
        maxGainDb: Double? = nil,
        upwardSlewDbPerSec: Double? = nil,
        downwardSlewDbPerSec: Double? = nil,
        deadbandDb: Double = 0.0
    ) -> Double {
        let profile = AudioDSPProfile.profile(for: mode)
        guard profile.enabled else {
            return 0.0
        }

        let defaultUpper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0
        let rawUpper = maxGainDb ?? defaultUpper
        let rawLower = minGainDb ?? profile.minGainDb
        let lowerBound = min(rawLower, rawUpper)
        let upperBound = max(rawLower, rawUpper)
        let safeCurrent = currentGainDb.isFinite ? currentGainDb : 0.0

        guard deltaTimeSec > 0.0, deltaTimeSec.isFinite else {
            return clamp(safeCurrent, lower: lowerBound, upper: upperBound)
        }

        let upRate = (upwardSlewDbPerSec ?? profile.slewDbPerSec)
        let downRate = (downwardSlewDbPerSec ?? profile.slewDbPerSec)
        let maxUpStep = max(0.0, upRate.isFinite ? upRate : profile.slewDbPerSec) * deltaTimeSec
        let maxDownStep = max(0.0, downRate.isFinite ? downRate : profile.slewDbPerSec) * deltaTimeSec

        let momentary = momentaryRmsDbfs.isNaN ? silenceFloorDbfs : momentaryRmsDbfs
        let shortTerm = shortTermRmsDbfs.isNaN ? silenceFloorDbfs : shortTermRmsDbfs

        // Noise gate: freeze upward gain whenever momentary input falls below the noise floor.
        if momentary < profile.noiseGateDbfs {
            guard shortTerm >= profile.noiseGateDbfs else {
                return clamp(safeCurrent, lower: lowerBound, upper: upperBound)
            }
            let tailTarget = clamp(profile.targetLUFS - shortTerm, lower: lowerBound, upper: upperBound)
            if tailTarget >= safeCurrent {
                return clamp(safeCurrent, lower: lowerBound, upper: upperBound)
            }
            let stepped = max(tailTarget, safeCurrent - maxDownStep)
            return clamp(stepped, lower: lowerBound, upper: upperBound)
        }

        // Combine 400ms momentary and 3000ms short-term windows:
        // - If short-term window still reflects prior silence, follow momentary immediately.
        // - If momentary surges louder than short-term, react promptly to avoid overshoot.
        // - Otherwise weight 75% short-term / 25% momentary for smooth, pump-free dialogue leveling.
        let effectiveRmsDbfs: Double
        if shortTerm < profile.noiseGateDbfs {
            effectiveRmsDbfs = momentary
        } else if momentary > shortTerm {
            effectiveRmsDbfs = momentary
        } else {
            effectiveRmsDbfs = (0.75 * shortTerm) + (0.25 * momentary)
        }

        let rawTargetGainDb = profile.targetLUFS - effectiveRmsDbfs
        let clampedTargetGainDb = clamp(rawTargetGainDb, lower: lowerBound, upper: upperBound)
        let delta = clampedTargetGainDb - safeCurrent

        // Optional deadband around target avoids subtle vocal gain pumping on steady speech.
        if deadbandDb > 0, abs(delta) <= deadbandDb, safeCurrent >= lowerBound, safeCurrent <= upperBound {
            return safeCurrent
        }

        let nextGainDb: Double
        if delta > maxUpStep {
            nextGainDb = safeCurrent + maxUpStep
        } else if delta < -maxDownStep {
            nextGainDb = safeCurrent - maxDownStep
        } else {
            nextGainDb = clampedTargetGainDb
        }

        return clamp(nextGainDb, lower: lowerBound, upper: upperBound)
    }

    // MARK: - RMS & dB Utilities

    /// Computes RMS loudness in dBFS for a PCM floating-point sample buffer (`[-1.0, +1.0]`).
    /// Returns `silenceFloorDbfs` (`-120.0`) for empty or silent buffers.
    public func rmsDbfs(samples: [Float]) -> Double {
        Self.rmsDbfs(samples: samples)
    }

    /// Computes RMS loudness in dBFS for a PCM floating-point sample buffer (`[-1.0, +1.0]`).
    public static func rmsDbfs(samples: [Float]) -> Double {
        guard !samples.isEmpty else { return silenceFloorDbfs }
        var sumSquares: Double = 0.0
        var count: Int = 0
        for sample in samples where sample.isFinite {
            let value = Double(sample)
            sumSquares += value * value
            count += 1
        }
        guard count > 0 else { return silenceFloorDbfs }
        let rms = sqrt(sumSquares / Double(count))
        return linearToDb(rms)
    }

    /// Converts decibels to linear amplitude multiplier (`10^(dB / 20)`).
    public func dbToLinear(_ db: Double) -> Double {
        Self.dbToLinear(db)
    }

    /// Converts decibels to linear amplitude multiplier (`10^(dB / 20)`).
    public static func dbToLinear(_ db: Double) -> Double {
        guard db.isFinite else { return 0.0 }
        return pow(10.0, db / 20.0)
    }

    /// Converts linear amplitude (`>= 0`) to decibels, floored at `silenceFloorDbfs`.
    public func linearToDb(_ linear: Double) -> Double {
        Self.linearToDb(linear)
    }

    /// Converts linear amplitude (`>= 0`) to decibels, floored at `silenceFloorDbfs`.
    public static func linearToDb(_ linear: Double) -> Double {
        guard linear.isFinite, linear > 1e-6 else { return silenceFloorDbfs }
        return max(silenceFloorDbfs, 20.0 * log10(linear))
    }

    /// Estimates output loudness after applying gain, falling back to `fallbackLUFS` during silence.
    public static func estimatedOutputLUFS(
        inputRmsDbfs: Double,
        appliedGainDb: Double,
        fallbackLUFS: Double = ConfigConstants.audioNormTargetLUFS
    ) -> Double {
        guard inputRmsDbfs.isFinite,
              appliedGainDb.isFinite,
              inputRmsDbfs >= ConfigConstants.audioNormNoiseGateDbfs
        else {
            return fallbackLUFS
        }
        return inputRmsDbfs + appliedGainDb
    }

    private static func clamp(_ value: Double, lower: Double, upper: Double) -> Double {
        if lower > upper { return upper }
        return min(upper, max(lower, value))
    }
}

/// Stateful rolling `400ms` momentary & `3000ms` short-term energy envelope tracker
/// backed by `LoudnessEnvelopeProcessor` for deterministic buffer-by-buffer DSP simulation.
public struct RollingLoudnessTracker: Sendable, Equatable {
    private struct EnergyBlock: Sendable, Equatable {
        let meanSquare: Double
        let durationSec: Double
    }

    public private(set) var mode: AudioNormalizationMode
    public private(set) var currentGainDb: Double
    public private(set) var momentaryRmsDbfs: Double
    public private(set) var shortTermRmsDbfs: Double
    public private(set) var estimatedLUFS: Double

    private var momentaryBlocks: [EnergyBlock] = []
    private var shortTermBlocks: [EnergyBlock] = []
    private var momentaryDurationSec: Double = 0.0
    private var shortTermDurationSec: Double = 0.0

    public init(
        mode: AudioNormalizationMode = .standardBroadcast,
        initialGainDb: Double = 0.0
    ) {
        let profile = AudioDSPProfile.profile(for: mode)
        self.mode = mode
        self.currentGainDb = profile.enabled ? initialGainDb : 0.0
        self.momentaryRmsDbfs = LoudnessEnvelopeProcessor.silenceFloorDbfs
        self.shortTermRmsDbfs = LoudnessEnvelopeProcessor.silenceFloorDbfs
        self.estimatedLUFS = profile.targetLUFS
    }

    public mutating func setMode(_ newMode: AudioNormalizationMode) {
        self.mode = newMode
        let profile = AudioDSPProfile.profile(for: newMode)
        if !profile.enabled {
            self.currentGainDb = 0.0
            self.estimatedLUFS = profile.targetLUFS
        } else {
            let upper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0
            self.currentGainDb = min(upper, max(profile.minGainDb, self.currentGainDb))
        }
    }

    /// Processes a PCM sample block at the given `sampleRate` (Hz) and returns updated telemetry.
    @discardableResult
    public mutating func processBlock(
        samples: [Float],
        sampleRate: Double = 48_000.0
    ) -> AudioDSPTelemetry {
        guard !samples.isEmpty, sampleRate > 0.0 else {
            return AudioDSPTelemetry(gainDb: currentGainDb, estimatedLUFS: estimatedLUFS, mode: mode)
        }

        let dt = Double(samples.count) / sampleRate
        var sumSquares: Double = 0.0
        var count: Int = 0
        for sample in samples where sample.isFinite {
            let value = Double(sample)
            sumSquares += value * value
            count += 1
        }
        let meanSquare = count > 0 ? (sumSquares / Double(count)) : 0.0
        let block = EnergyBlock(meanSquare: meanSquare, durationSec: dt)

        let profile = AudioDSPProfile.profile(for: mode)
        let momentaryLimit = Double(profile.momentaryWindowMs) / 1000.0
        let shortTermLimit = Double(profile.shortTermWindowMs) / 1000.0

        momentaryBlocks.append(block)
        momentaryDurationSec += dt
        while momentaryBlocks.count > 1, momentaryDurationSec - momentaryBlocks[0].durationSec >= momentaryLimit {
            momentaryDurationSec -= momentaryBlocks.removeFirst().durationSec
        }

        shortTermBlocks.append(block)
        shortTermDurationSec += dt
        while shortTermBlocks.count > 1, shortTermDurationSec - shortTermBlocks[0].durationSec >= shortTermLimit {
            shortTermDurationSec -= shortTermBlocks.removeFirst().durationSec
        }

        momentaryRmsDbfs = Self.windowRmsDbfs(blocks: momentaryBlocks)
        shortTermRmsDbfs = Self.windowRmsDbfs(blocks: shortTermBlocks)

        currentGainDb = LoudnessEnvelopeProcessor.stepAGC(
            currentGainDb: currentGainDb,
            momentaryRmsDbfs: momentaryRmsDbfs,
            shortTermRmsDbfs: shortTermRmsDbfs,
            deltaTimeSec: dt,
            mode: mode
        )

        if profile.enabled {
            let activeRms = max(momentaryRmsDbfs, shortTermRmsDbfs)
            estimatedLUFS = LoudnessEnvelopeProcessor.estimatedOutputLUFS(
                inputRmsDbfs: activeRms,
                appliedGainDb: currentGainDb,
                fallbackLUFS: estimatedLUFS
            )
        } else {
            estimatedLUFS = profile.targetLUFS
        }

        return AudioDSPTelemetry(
            gainDb: currentGainDb,
            estimatedLUFS: estimatedLUFS,
            mode: mode
        )
    }

    private static func windowRmsDbfs(blocks: [EnergyBlock]) -> Double {
        var weightedEnergy: Double = 0.0
        var totalDuration: Double = 0.0
        for block in blocks {
            weightedEnergy += block.meanSquare * block.durationSec
            totalDuration += block.durationSec
        }
        guard totalDuration > 0.0 else { return LoudnessEnvelopeProcessor.silenceFloorDbfs }
        let rms = sqrt(weightedEnergy / totalDuration)
        return LoudnessEnvelopeProcessor.linearToDb(rms)
    }
}
