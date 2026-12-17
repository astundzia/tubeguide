import Foundation
import TubeGuideDomain

/// Dynamics compressor or peak limiter configuration matching Web Audio `DynamicsCompressorNode` parameters.
public struct CompressorParameters: Sendable, Codable, Equatable, Hashable {
    public var enabled: Bool
    /// Decibel threshold above which gain reduction begins (`[-100, 0]`).
    public var threshold: Double
    /// Decibel range above threshold where curve smoothly transitions to compressed ratio (`[0, 40]`).
    public var knee: Double
    /// Input-to-output dB compression ratio (`[1, 20]`).
    public var ratio: Double
    /// Time in seconds to reduce gain by 10 dB (`[0, 1]`).
    public var attack: Double
    /// Time in seconds to increase gain by 10 dB (`[0, 1]`).
    public var release: Double

    public init(
        enabled: Bool = true,
        threshold: Double,
        knee: Double,
        ratio: Double,
        attack: Double,
        release: Double
    ) {
        self.enabled = enabled
        self.threshold = threshold
        self.knee = knee
        self.ratio = ratio
        self.attack = attack
        self.release = release
    }
}

/// Complete real-time 3-stage loudness normalization DSP profile for a given `AudioNormalizationMode`.
public struct AudioDSPProfile: Sendable, Codable, Equatable, Hashable {
    public var mode: AudioNormalizationMode
    public var enabled: Bool
    public var targetLUFS: Double
    public var maxMakeupGainDb: Double
    public var minGainDb: Double
    public var noiseGateDbfs: Double
    public var slewDbPerSec: Double
    public var allowBoost: Bool
    public var momentaryWindowMs: Int
    public var shortTermWindowMs: Int
    public var levelingCompressor: CompressorParameters
    public var brickwallLimiter: CompressorParameters

    public init(
        mode: AudioNormalizationMode,
        enabled: Bool,
        targetLUFS: Double,
        maxMakeupGainDb: Double,
        minGainDb: Double = -18.0,
        noiseGateDbfs: Double = ConfigConstants.audioNormNoiseGateDbfs,
        slewDbPerSec: Double = ConfigConstants.audioNormGainSlewDbPerSec,
        allowBoost: Bool,
        momentaryWindowMs: Int = 400,
        shortTermWindowMs: Int = 3000,
        levelingCompressor: CompressorParameters,
        brickwallLimiter: CompressorParameters
    ) {
        self.mode = mode
        self.enabled = enabled
        self.targetLUFS = targetLUFS
        self.maxMakeupGainDb = maxMakeupGainDb
        self.minGainDb = minGainDb
        self.noiseGateDbfs = noiseGateDbfs
        self.slewDbPerSec = slewDbPerSec
        self.allowBoost = allowBoost
        self.momentaryWindowMs = momentaryWindowMs
        self.shortTermWindowMs = shortTermWindowMs
        self.levelingCompressor = levelingCompressor
        self.brickwallLimiter = brickwallLimiter
    }

    /// True-peak safety brickwall limiter shared across all active normalization modes.
    public static let defaultBrickwallLimiter = CompressorParameters(
        enabled: true,
        threshold: -1.0,
        knee: 0.0,
        ratio: 20.0,
        attack: 0.001,
        release: 0.080
    )

    /// Full bypass profile (`AudioNormalizationMode.off`).
    public static let off = AudioDSPProfile(
        mode: .off,
        enabled: false,
        targetLUFS: ConfigConstants.audioNormTargetLUFS,
        maxMakeupGainDb: 0.0,
        minGainDb: 0.0,
        noiseGateDbfs: ConfigConstants.audioNormNoiseGateDbfs,
        slewDbPerSec: ConfigConstants.audioNormGainSlewDbPerSec,
        allowBoost: false,
        momentaryWindowMs: 400,
        shortTermWindowMs: 3000,
        levelingCompressor: CompressorParameters(
            enabled: false,
            threshold: 0.0,
            knee: 0.0,
            ratio: 1.0,
            attack: 0.010,
            release: 0.250
        ),
        brickwallLimiter: CompressorParameters(
            enabled: false,
            threshold: 0.0,
            knee: 0.0,
            ratio: 1.0,
            attack: 0.001,
            release: 0.080
        )
    )

    /// Standard Broadcast normalization targeting `-16.0 LUFS` with gentle leveling and brickwall safety limiting.
    public static let standardBroadcast = AudioDSPProfile(
        mode: .standardBroadcast,
        enabled: true,
        targetLUFS: ConfigConstants.audioNormTargetLUFS,
        maxMakeupGainDb: ConfigConstants.audioNormMaxMakeupGainDb,
        minGainDb: -18.0,
        noiseGateDbfs: ConfigConstants.audioNormNoiseGateDbfs,
        slewDbPerSec: ConfigConstants.audioNormGainSlewDbPerSec,
        allowBoost: true,
        momentaryWindowMs: 400,
        shortTermWindowMs: 3000,
        levelingCompressor: CompressorParameters(
            enabled: true,
            threshold: -20.0,
            knee: 12.0,
            ratio: 3.5,
            attack: 0.010,
            release: 0.250
        ),
        brickwallLimiter: defaultBrickwallLimiter
    )

    /// Late Night Boost targeting `-14.0 LUFS` with tighter dynamic range compression for whisper-clear dialogue.
    public static let lateNightBoost = AudioDSPProfile(
        mode: .lateNightBoost,
        enabled: true,
        targetLUFS: ConfigConstants.audioNormNightTargetLUFS,
        maxMakeupGainDb: ConfigConstants.audioNormMaxMakeupGainDb,
        minGainDb: -18.0,
        noiseGateDbfs: ConfigConstants.audioNormNoiseGateDbfs,
        slewDbPerSec: ConfigConstants.audioNormGainSlewDbPerSec,
        allowBoost: true,
        momentaryWindowMs: 400,
        shortTermWindowMs: 3000,
        levelingCompressor: CompressorParameters(
            enabled: true,
            threshold: -24.0,
            knee: 10.0,
            ratio: 5.0,
            attack: 0.006,
            release: 0.200
        ),
        brickwallLimiter: defaultBrickwallLimiter
    )

    /// Attenuate-only profile for Music channels: never boosts or flattens crescendos, only attenuates loud streams
    /// above `-16.0 LUFS` with the `-1.0 dB` brickwall safety limiter active.
    public static let attenuateOnly = AudioDSPProfile(
        mode: .attenuateOnly,
        enabled: true,
        targetLUFS: ConfigConstants.audioNormTargetLUFS,
        maxMakeupGainDb: 0.0,
        minGainDb: -18.0,
        noiseGateDbfs: ConfigConstants.audioNormNoiseGateDbfs,
        slewDbPerSec: ConfigConstants.audioNormGainSlewDbPerSec,
        allowBoost: false,
        momentaryWindowMs: 400,
        shortTermWindowMs: 3000,
        levelingCompressor: CompressorParameters(
            enabled: false,
            threshold: 0.0,
            knee: 0.0,
            ratio: 1.0,
            attack: 0.010,
            release: 0.250
        ),
        brickwallLimiter: defaultBrickwallLimiter
    )

    /// Returns the canonical DSP profile for the requested normalization mode.
    public static func profile(for mode: AudioNormalizationMode) -> AudioDSPProfile {
        switch mode {
        case .off:
            return .off
        case .standardBroadcast:
            return .standardBroadcast
        case .lateNightBoost:
            return .lateNightBoost
        case .attenuateOnly:
            return .attenuateOnly
        }
    }
}

/// Live telemetry payload returned by `window.__tubeguideAudio.getTelemetry()`.
public struct AudioDSPTelemetry: Sendable, Codable, Equatable {
    public var gainDb: Double
    public var estimatedLUFS: Double
    public var mode: AudioNormalizationMode

    public init(
        gainDb: Double = 0.0,
        estimatedLUFS: Double = ConfigConstants.audioNormTargetLUFS,
        mode: AudioNormalizationMode = .standardBroadcast
    ) {
        self.gainDb = gainDb
        self.estimatedLUFS = estimatedLUFS
        self.mode = mode
    }
}
