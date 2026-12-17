import Foundation
import Testing
import TubeGuideAudioDSP
import TubeGuideDomain

@Suite("AudioDSPProfile Specifications")
struct AudioDSPProfileTests {
    @Test("Off profile is full bypass with zero makeup boost")
    func offProfileValues() {
        let profile = AudioDSPProfile.profile(for: .off)
        #expect(profile == .off)
        #expect(profile.mode == .off)
        #expect(profile.enabled == false)
        #expect(profile.targetLUFS == -16.0)
        #expect(profile.maxMakeupGainDb == 0.0)
        #expect(profile.allowBoost == false)
        #expect(profile.levelingCompressor.enabled == false)
        #expect(profile.brickwallLimiter.enabled == false)
    }

    @Test("Standard Broadcast profile matches Section 6.3 parameters")
    func standardBroadcastProfileValues() {
        let profile = AudioDSPProfile.profile(for: .standardBroadcast)
        #expect(profile == .standardBroadcast)
        #expect(profile.mode == .standardBroadcast)
        #expect(profile.enabled == true)
        #expect(profile.targetLUFS == ConfigConstants.audioNormTargetLUFS)
        #expect(profile.targetLUFS == -16.0)
        #expect(profile.maxMakeupGainDb == ConfigConstants.audioNormMaxMakeupGainDb)
        #expect(profile.maxMakeupGainDb == 12.0)
        #expect(profile.minGainDb == -18.0)
        #expect(profile.noiseGateDbfs == ConfigConstants.audioNormNoiseGateDbfs)
        #expect(profile.noiseGateDbfs == -50.0)
        #expect(profile.slewDbPerSec == ConfigConstants.audioNormGainSlewDbPerSec)
        #expect(profile.slewDbPerSec == 1.5)
        #expect(profile.allowBoost == true)
        #expect(profile.momentaryWindowMs == 400)
        #expect(profile.shortTermWindowMs == 3000)

        #expect(profile.levelingCompressor.enabled == true)
        #expect(profile.levelingCompressor.threshold == -20.0)
        #expect(profile.levelingCompressor.knee == 12.0)
        #expect(profile.levelingCompressor.ratio == 3.5)
        #expect(abs(profile.levelingCompressor.attack - 0.010) < 1e-9)
        #expect(abs(profile.levelingCompressor.release - 0.250) < 1e-9)

        #expect(profile.brickwallLimiter.enabled == true)
        #expect(profile.brickwallLimiter.threshold == -1.0)
        #expect(profile.brickwallLimiter.knee == 0.0)
        #expect(profile.brickwallLimiter.ratio == 20.0)
        #expect(abs(profile.brickwallLimiter.attack - 0.001) < 1e-9)
        #expect(abs(profile.brickwallLimiter.release - 0.080) < 1e-9)
    }

    @Test("Late Night Boost profile targets -14 LUFS with tighter leveling compressor")
    func lateNightBoostProfileValues() {
        let profile = AudioDSPProfile.profile(for: .lateNightBoost)
        #expect(profile == .lateNightBoost)
        #expect(profile.mode == .lateNightBoost)
        #expect(profile.enabled == true)
        #expect(profile.targetLUFS == ConfigConstants.audioNormNightTargetLUFS)
        #expect(profile.targetLUFS == -14.0)
        #expect(profile.maxMakeupGainDb == 12.0)
        #expect(profile.noiseGateDbfs == -50.0)
        #expect(profile.slewDbPerSec == 1.5)
        #expect(profile.allowBoost == true)

        #expect(profile.levelingCompressor.enabled == true)
        #expect(profile.levelingCompressor.threshold == -24.0)
        #expect(profile.levelingCompressor.knee == 10.0)
        #expect(profile.levelingCompressor.ratio == 5.0)
        #expect(abs(profile.levelingCompressor.attack - 0.006) < 1e-9)
        #expect(abs(profile.levelingCompressor.release - 0.200) < 1e-9)

        #expect(profile.brickwallLimiter.enabled == true)
        #expect(profile.brickwallLimiter.threshold == -1.0)
        #expect(profile.brickwallLimiter.knee == 0.0)
        #expect(profile.brickwallLimiter.ratio == 20.0)
        #expect(abs(profile.brickwallLimiter.attack - 0.001) < 1e-9)
        #expect(abs(profile.brickwallLimiter.release - 0.080) < 1e-9)
    }

    @Test("Attenuate Only profile forbids boost, bypasses leveling compressor, keeps brickwall safety limiter")
    func attenuateOnlyProfileValues() {
        let profile = AudioDSPProfile.profile(for: .attenuateOnly)
        #expect(profile == .attenuateOnly)
        #expect(profile.mode == .attenuateOnly)
        #expect(profile.enabled == true)
        #expect(profile.targetLUFS == -16.0)
        #expect(profile.maxMakeupGainDb == 0.0)
        #expect(profile.minGainDb == -18.0)
        #expect(profile.allowBoost == false)
        #expect(profile.levelingCompressor.enabled == false)
        #expect(profile.brickwallLimiter.enabled == true)
        #expect(profile.brickwallLimiter.threshold == -1.0)
        #expect(profile.brickwallLimiter.ratio == 20.0)
    }

    @Test("All AudioNormalizationMode profiles survive Codable JSON round-trip")
    func codableRoundTripAllModes() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for mode in AudioNormalizationMode.allCases {
            let profile = AudioDSPProfile.profile(for: mode)
            let data = try encoder.encode(profile)
            let decoded = try decoder.decode(AudioDSPProfile.self, from: data)
            #expect(decoded == profile)
        }
    }
}
