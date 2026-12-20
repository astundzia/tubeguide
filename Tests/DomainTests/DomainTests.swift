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
        #expect(ConfigConstants.sponsorBlockTimeoutMs == 6000)
        #expect(ConfigConstants.sponsorBlockMaxRetries == 2)
        #expect(ConfigConstants.sponsorBlockEmptyCacheTTLSec == 1800)
        #expect(ConfigConstants.sponsorBlockRecentUploadTTLSec == 300)
        #expect(ConfigConstants.sponsorBlockRecentUploadAgeSec == 48 * 3600)
        #expect(ConfigConstants.sponsorBlockPopulatedCacheTTLSec == 7 * 86400)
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

    @Test("SponsorBlockCachePolicy handles missing metadata, partial categories, recent uploads, and TTLs")
    func sponsorBlockCachePolicyTTLs() {
        let now = 1_770_000_000
        let maturePublishedAt = now - (10 * 86400)
        let recentPublishedAt = now - 3600
        let sponsorSeg = SponsorSegment(
            segmentUUID: "seg-1",
            videoId: "vid_1",
            category: .sponsor,
            actionType: .skip,
            startSec: 10,
            endSec: 40
        )

        // Missing metadata (legacy pre-v4 cache) always triggers a refresh even if segments exist.
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: maturePublishedAt,
            cachedSegments: [sponsorSeg],
            metadata: nil,
            now: now
        ) == true)

        // Partial-category metadata always triggers a full-category refresh.
        let partialMeta = SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: now - 10,
            segmentCount: 1,
            queriedAllCategories: false
        )
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: maturePublishedAt,
            cachedSegments: [sponsorSeg],
            metadata: partialMeta,
            now: now
        ) == true)

        // Recent upload (< 48h): fresh for 5 minutes, stale at/after 5 minutes even when populated.
        let recentFreshMeta = SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: now - (ConfigConstants.sponsorBlockRecentUploadTTLSec - 1),
            segmentCount: 1,
            queriedAllCategories: true
        )
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: recentPublishedAt,
            cachedSegments: [sponsorSeg],
            metadata: recentFreshMeta,
            now: now
        ) == false)

        let recentStaleMeta = SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: now - ConfigConstants.sponsorBlockRecentUploadTTLSec,
            segmentCount: 1,
            queriedAllCategories: true
        )
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: recentPublishedAt,
            cachedSegments: [sponsorSeg],
            metadata: recentStaleMeta,
            now: now
        ) == true)

        // Mature video with 0 segments: fresh for 30 min, re-checked at/after 30 min.
        let emptyFreshMeta = SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: now - (ConfigConstants.sponsorBlockEmptyCacheTTLSec - 1),
            segmentCount: 0,
            queriedAllCategories: true
        )
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: maturePublishedAt,
            cachedSegments: [],
            metadata: emptyFreshMeta,
            now: now
        ) == false)

        let emptyStaleMeta = SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: now - ConfigConstants.sponsorBlockEmptyCacheTTLSec,
            segmentCount: 0,
            queriedAllCategories: true
        )
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: maturePublishedAt,
            cachedSegments: [],
            metadata: emptyStaleMeta,
            now: now
        ) == true)

        // Mature video with segments: fresh for 7 days, stale at/after 7 days.
        let populatedFreshMeta = SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: now - (ConfigConstants.sponsorBlockPopulatedCacheTTLSec - 1),
            segmentCount: 1,
            queriedAllCategories: true
        )
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: maturePublishedAt,
            cachedSegments: [sponsorSeg],
            metadata: populatedFreshMeta,
            now: now
        ) == false)

        let populatedStaleMeta = SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: now - ConfigConstants.sponsorBlockPopulatedCacheTTLSec,
            segmentCount: 1,
            queriedAllCategories: true
        )
        #expect(SponsorBlockCachePolicy.shouldFetch(
            videoPublishedAt: maturePublishedAt,
            cachedSegments: [sponsorSeg],
            metadata: populatedStaleMeta,
            now: now
        ) == true)
    }

    @Test("CurationSettings.visibleSponsorSegments ignores disabled toggle, off categories, full, and poi markers")
    func visibleSponsorSegmentsFiltering() {
        var settings = CurationSettings()
        settings.sponsorBlockCategoryRules[.filler] = .off
        let fullSeg = SponsorSegment(segmentUUID: "f1", videoId: "v1", category: .sponsor, actionType: .full, startSec: 0, endSec: 0)
        let poiSeg = SponsorSegment(segmentUUID: "p1", videoId: "v1", category: .intro, actionType: .poi, startSec: 15, endSec: 15)
        let fillerSeg = SponsorSegment(segmentUUID: "fi1", videoId: "v1", category: .filler, actionType: .skip, startSec: 20, endSec: 40)
        let sponsorSeg = SponsorSegment(segmentUUID: "s1", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 50, endSec: 90)
        let muteSeg = SponsorSegment(segmentUUID: "m1", videoId: "v1", category: .selfpromo, actionType: .mute, startSec: 100, endSec: 115)

        // Only `.full` or `.off` categories -> NOT visible
        #expect(settings.hasVisibleSponsorSegments(in: [fullSeg, poiSeg, fillerSeg]) == false)
        #expect(settings.visibleSponsorSegments(in: [fullSeg, poiSeg, fillerSeg]).isEmpty)

        // Active skip/mute ranges are visible
        let visible = settings.visibleSponsorSegments(in: [fullSeg, poiSeg, fillerSeg, sponsorSeg, muteSeg])
        #expect(visible == [sponsorSeg, muteSeg])
        #expect(settings.hasVisibleSponsorSegments(in: [fullSeg, sponsorSeg]) == true)

        // Global toggle OFF hides all segments
        settings.sponsorBlockEnabled = false
        #expect(settings.hasVisibleSponsorSegments(in: [sponsorSeg, muteSeg]) == false)
        #expect(settings.visibleSponsorSegments(in: [sponsorSeg, muteSeg]).isEmpty)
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

    @Test("CurationSettings skipEndScreenLeadMs defaults to 400 ms, clamps bounds, and migrates legacy 5s JSON")
    func skipEndScreenLeadMsDefaultsAndMigration() throws {
        let defaults = CurationSettings()
        #expect(defaults.skipEndScreenLeadMs == 400)

        let clampedLow = CurationSettings(skipEndScreenLeadMs: 10)
        #expect(clampedLow.skipEndScreenLeadMs == CurationSettings.minSkipEndScreenLeadMs)
        let clampedHigh = CurationSettings(skipEndScreenLeadMs: 60_000)
        #expect(clampedHigh.skipEndScreenLeadMs == CurationSettings.maxSkipEndScreenLeadMs)

        // Legacy persisted JSON lacking `skipEndScreenLeadMs` migrates off the old 5s default to 400 ms.
        let legacyJSON = Data(#"{"skipEndScreenEnabled":true,"skipEndScreenLeadSeconds":5}"#.utf8)
        let migrated = try JSONDecoder().decode(CurationSettings.self, from: legacyJSON)
        #expect(migrated.skipEndScreenEnabled == true)
        #expect(migrated.skipEndScreenLeadMs == CurationSettings.defaultSkipEndScreenLeadMs)

        // Explicit millisecond choice round-trips cleanly.
        var custom = CurationSettings()
        custom.skipEndScreenLeadMs = 750
        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(CurationSettings.self, from: encoded)
        #expect(decoded.skipEndScreenLeadMs == 750)
    }

    @Test("CurationSettings defaults syncAuthSessionsViaICloud to false, decodes unknown enums lossily, encodes sponsorBlock rules deterministically, and clamps NaN/overflow")
    func curationSettingsForwardCompatAndBounds() throws {
        let defaults = CurationSettings()
        #expect(defaults.syncAuthSessionsViaICloud == false)

        // Overflow & NaN guards
        let extreme = CurationSettings(
            preferSubscribedRatio: .nan,
            skipEndScreenLeadSeconds: Int.max
        )
        #expect(extreme.preferSubscribedRatio == 0.80)
        #expect(extreme.skipEndScreenLeadMs == CurationSettings.maxSkipEndScreenLeadMs)
        #expect(extreme.skipEndScreenLeadSeconds == 15)

        // Lossy enum decoding with unknown future enum cases and dictionary-formatted sponsor rules
        let futureJSON = Data("""
        {
          "viewPriority": 999,
          "recencyWindow": "future_decade",
          "defaultQuality": "hd8k_ultra",
          "audioNormalizationMode": "future_spatial",
          "speechEnhancementMode": "future_ai_v9",
          "channelTuningMode": "future_mode",
          "perThemeAudioOverrides": { "t1": "late_night_boost", "t2": "future_mode" },
          "sponsorBlockCategoryRules": { "sponsor": "auto_skip", "exclusive_access": "auto_skip", "outro": "future_action" }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(CurationSettings.self, from: futureJSON)
        #expect(decoded.viewPriority == defaults.viewPriority)
        #expect(decoded.recencyWindow == defaults.recencyWindow)
        #expect(decoded.defaultQuality == defaults.defaultQuality)
        #expect(decoded.audioNormalizationMode == defaults.audioNormalizationMode)
        #expect(decoded.speechEnhancementMode == defaults.speechEnhancementMode)
        #expect(decoded.channelTuningMode == defaults.channelTuningMode)
        #expect(decoded.perThemeAudioOverrides == ["t1": .lateNightBoost])
        #expect(decoded.sponsorBlockCategoryRules == [.sponsor: .autoSkip])

        // Deterministic byte-for-byte encoding across repeated encodes
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let firstBytes = try encoder.encode(defaults)
        for _ in 0..<10 {
            #expect(try encoder.encode(defaults) == firstBytes)
        }
    }

    @Test("SyncedHTTPCookie restricts domains strictly to .youtube.com with RFC DNS validation and treats NaN expiresAt as expired")
    func syncedHTTPCookieStrictDomainAndExpiry() {
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain(".youtube.com") == true)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain("youtube.com") == true)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain("www.youtube.com") == true)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain(".google.com") == false)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain("google.com") == false)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain("..youtube.com") == false)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain("evil.com/.youtube.com") == false)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain("a@b.youtube.com") == false)
        #expect(SyncedHTTPCookie.isAllowedYouTubeSessionDomain(" .youtube.com ") == false)

        let nanCookie = SyncedHTTPCookie(name: "SID", value: "v", domain: ".youtube.com", expiresAt: .nan)
        #expect(nanCookie.isExpired() == true)

        // TubeGuideDeepLink handles slash-containing themeId and rejects empty themeId
        #expect(TubeGuideDeepLink.tuneThemeId("").url == nil)
        let slashLink = TubeGuideDeepLink.tuneThemeId("sci/fi-2026")
        let slashURL = slashLink.url
        #expect(slashURL != nil)
        #expect(slashURL.flatMap(TubeGuideDeepLink.parse) == slashLink)
    }
}
