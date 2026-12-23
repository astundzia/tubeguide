import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacThemesSettings
import TubeGuideTestSupport

@Suite("BlockedChannelsFilter")
struct BlockedChannelsFilterTests {
    private var sampleBlockedChannels: [Channel] {
        [
            Channel(channelId: "UC_CLICKBAIT", title: "Clickbait Daily", handle: "@clickbaitdaily", isBlocked: true),
            Channel(channelId: "UC_NOISY_TECH", title: "Noisy Tech Reviews", handle: "@noisytech", isBlocked: true),
            Channel(channelId: "UC_GAME_CLIPS", title: "Hyper Game Clips", handle: "@hyperclips", isBlocked: true)
        ]
    }

    private var sampleThemeExclusions: [(exclusion: ThemeExcludedChannel, channelTitle: String, themeName: String)] {
        [
            (
                exclusion: ThemeExcludedChannel(themeId: "theme-tech", channelId: "UC_GADGETS", excludedAt: 1_765_900_100),
                channelTitle: "Gadget Unboxing Pro",
                themeName: "Tech & Hardware"
            ),
            (
                exclusion: ThemeExcludedChannel(themeId: "theme-science", channelId: "UC_ASTRO_POD", excludedAt: 1_765_900_200),
                channelTitle: "Astro Podcast Shorts",
                themeName: "Science & Space"
            ),
            (
                exclusion: ThemeExcludedChannel(themeId: "theme-music", channelId: "UC_NOISY_LIVE", excludedAt: 1_765_900_300),
                channelTitle: "Noisy Festival Clips",
                themeName: "Music & Live"
            )
        ]
    }

    @Test("empty and whitespace queries return all blocked channels and theme exclusions unchanged")
    func emptyQueryReturnsAll() {
        let result = BlockedChannelsFilter.filter(
            blockedChannels: sampleBlockedChannels,
            themeExclusions: sampleThemeExclusions,
            query: "   "
        )

        #expect(result.blockedChannels.count == 3)
        #expect(result.themeExclusions.count == 3)
        #expect(result.totalCount == 6)
        #expect(result.isEmpty == false)
    }

    @Test("searches globally blocked channels by channel title, handle, and channelId")
    func filtersBlockedChannelsByTitleHandleAndId() {
        let byTitle = BlockedChannelsFilter.filterBlockedChannels(sampleBlockedChannels, query: "clickbait")
        #expect(byTitle.map(\.channelId) == ["UC_CLICKBAIT"])

        let byHandle = BlockedChannelsFilter.filterBlockedChannels(sampleBlockedChannels, query: "@hyperclips")
        #expect(byHandle.map(\.channelId) == ["UC_GAME_CLIPS"])

        let byId = BlockedChannelsFilter.filterBlockedChannels(sampleBlockedChannels, query: "UC_NOISY_TECH")
        #expect(byId.map(\.channelId) == ["UC_NOISY_TECH"])
    }

    @Test("searches per-theme exclusions by channel title and by theme name")
    func filtersThemeExclusionsByChannelTitleAndThemeName() {
        let byChannelTitle = BlockedChannelsFilter.filterThemeExclusions(sampleThemeExclusions, query: "Gadget Unboxing")
        #expect(byChannelTitle.map(\.exclusion.channelId) == ["UC_GADGETS"])

        let byThemeName = BlockedChannelsFilter.filterThemeExclusions(sampleThemeExclusions, query: "science & space")
        #expect(byThemeName.map(\.exclusion.channelId) == ["UC_ASTRO_POD"])
        #expect(byThemeName.first?.themeName == "Science & Space")

        let byThemeWord = BlockedChannelsFilter.filterThemeExclusions(sampleThemeExclusions, query: "hardware")
        #expect(byThemeWord.map(\.exclusion.themeId) == ["theme-tech"])
    }

    @Test("combined filter matches across both globally blocked channels and theme-muted creators")
    func combinedFilterCrossSectionAndNoMatch() {
        // "Noisy" appears in both a globally blocked channel title and a theme-muted creator title
        let matchedBoth = BlockedChannelsFilter.filter(
            blockedChannels: sampleBlockedChannels,
            themeExclusions: sampleThemeExclusions,
            query: "noisy"
        )
        #expect(matchedBoth.blockedChannels.map(\.channelId) == ["UC_NOISY_TECH"])
        #expect(matchedBoth.themeExclusions.map(\.exclusion.channelId) == ["UC_NOISY_LIVE"])
        #expect(matchedBoth.totalCount == 2)
        #expect(matchedBoth.isEmpty == false)

        // Query matching only a theme name returns empty blockedChannels and matching themeExclusions
        let themeOnly = BlockedChannelsFilter.filter(
            blockedChannels: sampleBlockedChannels,
            themeExclusions: sampleThemeExclusions,
            query: "Music & Live"
        )
        #expect(themeOnly.blockedChannels.isEmpty)
        #expect(themeOnly.themeExclusions.map(\.exclusion.channelId) == ["UC_NOISY_LIVE"])
        #expect(themeOnly.totalCount == 1)

        // Non-matching query
        let empty = BlockedChannelsFilter.filter(
            blockedChannels: sampleBlockedChannels,
            themeExclusions: sampleThemeExclusions,
            query: "zzz_nonexistent_creator"
        )
        #expect(empty.isEmpty == true)
        #expect(empty.totalCount == 0)
    }

    @Test("filters Show Less reduced-frequency channels by title, handle, and channelId")
    func filtersShowLessChannels() {
        let showLess: [(channelId: String, channelTitle: String, handle: String?, level: Int)] = [
            (channelId: "UC_CHATTER", channelTitle: "Chatterbox Podcast", handle: "@chatterpod", level: 2),
            (channelId: "UC_DAILY", channelTitle: "Daily Tech Clips", handle: "@dailyclips", level: 1)
        ]

        let all = BlockedChannelsFilter.filter(
            blockedChannels: [],
            themeExclusions: [],
            showLessChannels: showLess,
            query: ""
        )
        #expect(all.showLessChannels.count == 2)
        #expect(all.totalCount == 2)

        let byHandle = BlockedChannelsFilter.filter(
            blockedChannels: [],
            themeExclusions: [],
            showLessChannels: showLess,
            query: "@chatterpod"
        )
        #expect(byHandle.showLessChannels.map(\.channelId) == ["UC_CHATTER"])

        let byId = BlockedChannelsFilter.filter(
            blockedChannels: [],
            themeExclusions: [],
            showLessChannels: showLess,
            query: "UC_DAILY"
        )
        #expect(byId.showLessChannels.map(\.channelId) == ["UC_DAILY"])
    }
}
