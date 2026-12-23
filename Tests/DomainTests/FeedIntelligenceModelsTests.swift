import Foundation
import Testing
import TubeGuideDomain

@Suite("Feed Intelligence Domain Models & CurationSettings Compatibility")
struct FeedIntelligenceModelsTests {
    @Test("CurationSettings intelligent feed defaults, clamping, and legacy JSON decoding")
    func curationSettingsBackwardCompatibilityAndClamping() throws {
        let defaults = CurationSettings()
        #expect(defaults.syncYouTubeHomeFeed == true)
        #expect(defaults.syncWatchLaterFeed == true)
        #expect(defaults.harvestUpNextRecommendations == true)
        #expect(defaults.autoRouteFeedVideosToThemes == true)
        #expect(abs(defaults.personalizationStrength - 0.70) < 0.0001)
        #expect(defaults.pollImplicitFavoriteCreators == true)

        // Clamping out-of-range and non-finite personalizationStrength
        let clampedHigh = CurationSettings(personalizationStrength: 2.5)
        let clampedLow = CurationSettings(personalizationStrength: -1.0)
        let clampedNaN = CurationSettings(personalizationStrength: .nan)
        #expect(clampedHigh.personalizationStrength == 1.0)
        #expect(clampedLow.personalizationStrength == 0.0)
        #expect(abs(clampedNaN.personalizationStrength - 0.70) < 0.0001)

        // Legacy JSON missing all 6 new intelligent-feed fields decodes cleanly to defaults
        let legacyJSON = """
        {
          "doNotReplayWatched": true,
          "watchedThresholdPct": 20,
          "viewPriority": 3,
          "preferSubscribedRatio": 0.75,
          "dynamicCreatorVariety": true,
          "recencyWindow": "pastMonth"
        }
        """
        let decoded = try JSONDecoder().decode(CurationSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.watchedThresholdPct == 20)
        #expect(decoded.syncYouTubeHomeFeed == true)
        #expect(decoded.syncWatchLaterFeed == true)
        #expect(decoded.harvestUpNextRecommendations == true)
        #expect(decoded.autoRouteFeedVideosToThemes == true)
        #expect(abs(decoded.personalizationStrength - 0.70) < 0.0001)
        #expect(decoded.pollImplicitFavoriteCreators == true)
    }

    @Test("SpecialThemeIDs and VideoFeedSource metadata behave accurately")
    func specialThemeIDsAndFeedSourceMetadata() {
        #expect(SpecialThemeIDs.isDedicatedFeedChannel(SpecialThemeIDs.forYouFeed))
        #expect(SpecialThemeIDs.isDedicatedFeedChannel(SpecialThemeIDs.watchLater))
        #expect(!SpecialThemeIDs.isDedicatedFeedChannel(SpecialThemeIDs.allSubscriptions))
        #expect(!SpecialThemeIDs.isDedicatedFeedChannel("starter-tech-hardware"))

        #expect(SpecialThemeIDs.isExcludedFromSmartTopicRouting(SpecialThemeIDs.allSubscriptions))
        #expect(SpecialThemeIDs.isExcludedFromSmartTopicRouting(SpecialThemeIDs.forYouFeed))
        #expect(SpecialThemeIDs.isExcludedFromSmartTopicRouting(SpecialThemeIDs.watchLater))
        #expect(!SpecialThemeIDs.isExcludedFromSmartTopicRouting("starter-tech-hardware"))

        #expect(VideoFeedSource.watchLater.badgePriority > VideoFeedSource.homeFeed.badgePriority)
        #expect(VideoFeedSource.homeFeed.badgePriority > VideoFeedSource.relatedUpNext.badgePriority)
        #expect(VideoFeedSource.watchLater.shortBadge == "Watch Later")
        #expect(VideoFeedSource.homeFeed.shortBadge == "For You")
    }
}
