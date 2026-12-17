import Foundation
import Testing
import TubeGuideDomain
import TubeGuideTestSupport

@Suite("Domain Contracts & Constants")
struct DomainTests {
    @Test("ConfigConstants match Section 10 specification defaults")
    func configConstantsMatchSpecification() {
        #expect(ConfigConstants.rssPollIntervalSec == 1800)
        #expect(ConfigConstants.rssMaxConcurrency == 8)
        #expect(ConfigConstants.historySyncIntervalSec == 1800)
        #expect(ConfigConstants.watchedProgressThresholdPct == 15)
        #expect(ConfigConstants.watchedMinSeconds == 60)
        #expect(ConfigConstants.epgPastHorizonSec == 7200)
        #expect(ConfigConstants.epgFutureHorizonSec == 86400)
        #expect(ConfigConstants.scheduleDedupHours == 72)
        #expect(ConfigConstants.minCandidatePoolSize == 15)
        #expect(ConfigConstants.creatorCooldownSlots == 2)
        #expect(ConfigConstants.maxDailySearchQuotaUnits == 3000)
        #expect(ConfigConstants.sponsorBlockTimeoutMs == 2000)
        #expect(ConfigConstants.sponsorBlockManualSeekGraceSec == 10)
        #expect(ConfigConstants.audioNormTargetLUFS == -16.0)
        #expect(ConfigConstants.audioNormMaxMakeupGainDb == 12.0)
        #expect(ConfigConstants.audioNormNoiseGateDbfs == -50.0)
        #expect(ConfigConstants.hoverHUDAutohideMs == 2500)
        #expect(ConfigConstants.curationActionUndoWindowSec == 6)
        #expect(ConfigConstants.cloudKitContainerId == "iCloud.com.astundzia.tubeguide")
    }

    @Test("CurationSettings defaults, per-theme audio override, and JSON round-trip")
    func curationSettingsDefaultsAndAudioOverride() throws {
        var settings = CurationSettings()
        #expect(settings.doNotReplayWatched == true)
        #expect(settings.watchedThresholdPct == 15)
        #expect(settings.viewPriority == .high)
        #expect(settings.viewPriority.weight == 1.5)
        #expect(abs(settings.preferSubscribedRatio - 0.80) < 0.0001)
        #expect(settings.dynamicCreatorVariety == true)
        #expect(settings.audioNormalizationMode == .standardBroadcast)

        settings.perThemeAudioOverrides["music"] = .attenuateOnly
        #expect(settings.effectiveAudioMode(for: "music") == .attenuateOnly)
        #expect(settings.effectiveAudioMode(for: "tech") == .standardBroadcast)

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(CurationSettings.self, from: data)
        #expect(decoded == settings)
    }

    @Test("RecencyWindow tier step-out progression")
    func recencyWindowStepOutProgression() {
        #expect(RecencyWindow.pastWeek.nextWiderTier == .pastMonth)
        #expect(RecencyWindow.pastMonth.nextWiderTier == .past6Months)
        #expect(RecencyWindow.past6Months.nextWiderTier == .pastYear)
        #expect(RecencyWindow.pastYear.nextWiderTier == .allTime)
        #expect(RecencyWindow.allTime.nextWiderTier == nil)
    }

    @Test("MockURLProtocol isolates concurrent sessions")
    func mockURLProtocolSessionIsolation() async throws {
        let (sessionA, idA) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("alpha".utf8))
        }
        let (sessionB, idB) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("beta".utf8))
        }
        defer {
            MockURLProtocol.unregister(sessionId: idA)
            MockURLProtocol.unregister(sessionId: idB)
        }

        let url = URL(string: "https://example.test/check")!
        let (dataA, _) = try await sessionA.data(from: url)
        let (dataB, _) = try await sessionB.data(from: url)
        #expect(String(data: dataA, encoding: .utf8) == "alpha")
        #expect(String(data: dataB, encoding: .utf8) == "beta")
    }
}
