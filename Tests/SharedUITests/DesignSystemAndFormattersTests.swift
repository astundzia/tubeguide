import Foundation
import Testing
import TubeGuideDomain
import TubeGuideSharedUI

@Suite("Broadcast Design System & Formatters")
struct DesignSystemAndFormattersTests {
    // MARK: - HexColorParser Tests

    @Test("HexColorParser parses exact Section 7.1 dark broadcast palette tokens")
    func parsesBroadcastPaletteHexTokens() throws {
        let surface = try #require(HexColorParser.rgb(from: BroadcastTheme.surfaceBackgroundHex))
        #expect(abs(surface.r - (0x12 / 255.0)) < 0.0001)
        #expect(abs(surface.g - (0x14 / 255.0)) < 0.0001)
        #expect(abs(surface.b - (0x17 / 255.0)) < 0.0001)

        let panel = try #require(HexColorParser.rgb(from: BroadcastTheme.panelBackgroundHex))
        #expect(abs(panel.r - (0x1B / 255.0)) < 0.0001)
        #expect(abs(panel.g - (0x1F / 255.0)) < 0.0001)
        #expect(abs(panel.b - (0x24 / 255.0)) < 0.0001)

        let elevated = try #require(HexColorParser.rgb(from: BroadcastTheme.elevatedPanelHex))
        #expect(abs(elevated.r - (0x23 / 255.0)) < 0.0001)
        #expect(abs(elevated.g - (0x28 / 255.0)) < 0.0001)
        #expect(abs(elevated.b - (0x30 / 255.0)) < 0.0001)

        let border = try #require(HexColorParser.rgb(from: BroadcastTheme.hairlineBorderHex))
        #expect(abs(border.r - (0x2A / 255.0)) < 0.0001)
        #expect(abs(border.g - (0x30 / 255.0)) < 0.0001)
        #expect(abs(border.b - (0x38 / 255.0)) < 0.0001)

        let liveRed = try #require(HexColorParser.rgb(from: BroadcastTheme.liveRedHex))
        #expect(abs(liveRed.r - (0xE5 / 255.0)) < 0.0001)
        #expect(abs(liveRed.g - (0x39 / 255.0)) < 0.0001)
        #expect(abs(liveRed.b - (0x35 / 255.0)) < 0.0001)

        let premiumGold = try #require(HexColorParser.rgb(from: BroadcastTheme.premiumGoldHex))
        #expect(abs(premiumGold.r - (0xF5 / 255.0)) < 0.0001)
        #expect(abs(premiumGold.g - (0x9E / 255.0)) < 0.0001)
        #expect(abs(premiumGold.b - (0x0B / 255.0)) < 0.0001)

        let accentBlue = try #require(HexColorParser.rgb(from: BroadcastTheme.accentBlueHex))
        #expect(abs(accentBlue.r - (0x3B / 255.0)) < 0.0001)
        #expect(abs(accentBlue.g - (0x82 / 255.0)) < 0.0001)
        #expect(abs(accentBlue.b - (0xF6 / 255.0)) < 0.0001)
    }

    @Test("HexColorParser handles formats with/without #, shorthand, alpha, and rejects invalid inputs")
    func parsesVariantsAndRejectsInvalidHex() throws {
        let withoutHash = try #require(HexColorParser.rgb(from: "2ecc71"))
        #expect(abs(withoutHash.r - (0x2E / 255.0)) < 0.0001)
        #expect(abs(withoutHash.g - (0xCC / 255.0)) < 0.0001)
        #expect(abs(withoutHash.b - (0x71 / 255.0)) < 0.0001)

        let shorthand = try #require(HexColorParser.rgb(from: "  #F0A "))
        #expect(abs(shorthand.r - 1.0) < 0.0001)
        #expect(abs(shorthand.g - 0.0) < 0.0001)
        #expect(abs(shorthand.b - (0xAA / 255.0)) < 0.0001)

        let withAlpha = try #require(HexColorParser.rgba(from: "#3B82F680"))
        #expect(abs(withAlpha.r - (0x3B / 255.0)) < 0.0001)
        #expect(abs(withAlpha.a - (0x80 / 255.0)) < 0.0001)

        #expect(HexColorParser.rgb(from: "") == nil)
        #expect(HexColorParser.rgb(from: "#") == nil)
        #expect(HexColorParser.rgb(from: "#12345") == nil)
        #expect(HexColorParser.rgb(from: "#1234567") == nil)
        #expect(HexColorParser.rgb(from: "#GGGGGG") == nil)
        #expect(HexColorParser.rgb(from: "not-a-color") == nil)
    }

    @Test("BroadcastTheme maps every SponsorCategory to exact Section 7.2 hex colors")
    func sponsorCategoryColorMappings() {
        #expect(BroadcastTheme.sponsorColorHex(for: .sponsor) == "#2ECC71")
        #expect(BroadcastTheme.sponsorColorHex(for: .selfpromo) == "#F1C40F")
        #expect(BroadcastTheme.sponsorColorHex(for: .intro) == "#00CEC9")
        #expect(BroadcastTheme.sponsorColorHex(for: .preview) == "#00CEC9")
        #expect(BroadcastTheme.sponsorColorHex(for: .outro) == "#9B59B6")
        #expect(BroadcastTheme.sponsorColorHex(for: .interaction) == "#E84393")
        #expect(BroadcastTheme.sponsorColorHex(for: .musicOfftopic) == "#E67E22")
        #expect(BroadcastTheme.sponsorColorHex(for: .filler) == "#74B9FF")

        for category in SponsorCategory.allCases {
            #expect(HexColorParser.rgb(from: BroadcastTheme.sponsorColorHex(for: category)) != nil)
            _ = BroadcastTheme.sponsorColor(for: category)
        }
    }

    @Test("AppDestination and SettingsTab cover all required navigation destinations")
    func navigationEnums() {
        #expect(AppDestination.allCases == [
            .liveGuide,
            .themesAndChannels,
            .sponsorBlockStats,
            .watchHistory,
            .settings
        ])
        #expect(SettingsTab.allCases == [
            .general,
            .curation,
            .playbackAudio,
            .sponsorBlock,
            .accountSync
        ])
        #expect(Set(AppDestination.allCases.map(\.id)).count == 5)
        #expect(Set(SettingsTab.allCases.map(\.id)).count == 5)
    }

    // MARK: - DurationFormatter Tests

    @Test("DurationFormatter formats playback durations and remaining times accurately")
    func formatsPlaybackDurations() {
        #expect(DurationFormatter.formatDuration(905) == "15:05")
        #expect(DurationFormatter.formatDuration(4210) == "1:10:10")
        #expect(DurationFormatter.formatDuration(0) == "0:00")
        #expect(DurationFormatter.formatDuration(-42) == "0:00")
        #expect(DurationFormatter.formatDuration(5.9) == "0:05")
        #expect(DurationFormatter.formatDuration(65.0) == "1:05")
        #expect(DurationFormatter.formatDuration(3600.0) == "1:00:00")
        #expect(DurationFormatter.formatDuration(.nan) == "0:00")
        #expect(DurationFormatter.formatDuration(.infinity) == "0:00")
        #expect(DurationFormatter.formatPlaybackTime(905.4) == "15:05")

        #expect(DurationFormatter.formatRemaining(elapsed: 300, duration: 905) == "-10:05")
        #expect(DurationFormatter.formatRemaining(elapsed: 1000, duration: 905) == "-0:00")
        #expect(DurationFormatter.formatRemaining(elapsed: 10, duration: 4210) == "-1:10:00")
    }

    @Test("DurationFormatter formats cumulative SponsorBlock saved time accurately")
    func formatsSavedTime() {
        #expect(DurationFormatter.formatSavedTime(0) == "0s")
        #expect(DurationFormatter.formatSavedTime(-10) == "0s")
        #expect(DurationFormatter.formatSavedTime(.nan) == "0s")
        #expect(DurationFormatter.formatSavedTime(45) == "45s")
        #expect(DurationFormatter.formatSavedTime(120) == "2m")
        #expect(DurationFormatter.formatSavedTime(135) == "2m 15s")
        #expect(DurationFormatter.formatSavedTime(3600) == "1h")
        #expect(DurationFormatter.formatSavedTime(2 * 3600 + 14 * 60) == "2h 14m")
        #expect(DurationFormatter.formatSavedTime(2 * 3600 + 14 * 60 + 55) == "2h 14m")
    }

    @Test("DurationFormatter formats UTC clock times deterministically")
    func formatsClockTimes() {
        let gmt = TimeZone(secondsFromGMT: 0)!
        // 1970-01-01 00:05 UTC -> 12:05 AM
        #expect(DurationFormatter.formatClockTime(unix: 300, timeZone: gmt) == "12:05 AM")
        // 1970-01-01 12:30 UTC -> 12:30 PM
        #expect(DurationFormatter.formatClockTime(unix: 12 * 3600 + 30 * 60, timeZone: gmt) == "12:30 PM")
        // 1970-01-01 20:45 UTC -> 8:45 PM
        #expect(DurationFormatter.formatClockTime(unix: 20 * 3600 + 45 * 60, timeZone: gmt) == "8:45 PM")
    }

    // MARK: - SponsorBlockScrubBar Helper Tests

    @Test("SponsorBlockScrubBar filters segments by settings and projects ranges accurately")
    func scrubBarSegmentFilteringAndGeometry() throws {
        let segments: [SponsorSegment] = [
            SponsorSegment(segmentUUID: "s1", videoId: "v1", category: .sponsor, startSec: 60, endSec: 120),
            SponsorSegment(segmentUUID: "s2", videoId: "v1", category: .filler, startSec: 200, endSec: 260),
            SponsorSegment(segmentUUID: "s3", videoId: "v1", category: .outro, startSec: 540, endSec: 600)
        ]

        var settings = CurationSettings()
        settings.sponsorBlockEnabled = true
        settings.sponsorBlockCategoryRules[.sponsor] = .autoSkip
        settings.sponsorBlockCategoryRules[.filler] = .off
        settings.sponsorBlockCategoryRules[.outro] = .seekbarOnly

        let visible = SponsorBlockScrubBar.visibleSegments(from: segments, settings: settings)
        #expect(visible.map(\.segmentUUID) == ["s1", "s3"])

        settings.sponsorBlockEnabled = false
        #expect(SponsorBlockScrubBar.visibleSegments(from: segments, settings: settings).isEmpty)

        let range = try #require(SponsorBlockScrubBar.normalizedRange(for: segments[0], duration: 600))
        #expect(abs(range.lowerBound - 0.1) < 0.0001)
        #expect(abs(range.upperBound - 0.2) < 0.0001)
        #expect(SponsorBlockScrubBar.normalizedRange(for: segments[0], duration: 0) == nil)

        #expect(abs(SponsorBlockScrubBar.seekTime(atX: 150, trackWidth: 300, duration: 600) - 300.0) < 0.0001)
        #expect(SponsorBlockScrubBar.seekTime(atX: -50, trackWidth: 300, duration: 600) == 0)
        #expect(SponsorBlockScrubBar.seekTime(atX: 500, trackWidth: 300, duration: 600) == 600)
    }
}
