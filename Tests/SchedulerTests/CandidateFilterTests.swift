import Foundation
import Testing
import TubeGuideDomain
import TubeGuideScheduler
import TubeGuideTestSupport

@Suite("CandidateFilter 7 Hard Rules Tests")
struct CandidateFilterTests {
    private let now = 1_797_379_200 // 2026-12-16T00:00:00Z
    private let filter = CandidateFilter()

    @Test("Rule 1 excludes unavailable, live/upcoming, and dismissed videos")
    func rule1AvailabilityAndDismissal() {
        let theme = TestFixtures.theme(id: "t1")
        let ch = TestFixtures.channel(id: "c1")
        let videos = [
            TestFixtures.video(id: "ok", channelId: "c1", publishedAt: now - 3600),
            TestFixtures.video(id: "unavail", channelId: "c1", publishedAt: now - 3600, isUnavailable: true),
            TestFixtures.video(id: "live", channelId: "c1", publishedAt: now - 3600, isLiveOrUpcoming: true),
            TestFixtures.video(id: "dismissed", channelId: "c1", publishedAt: now - 3600, isDismissed: true)
        ]

        let result = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: [ch.channelId],
                now: now
            )
        )

        #expect(result.candidates.map(\.videoId) == ["ok"])
    }

    @Test("Rule 2 enforces global channel blocklist and per-theme channel exclusions")
    func rule2ChannelBlocklistAndThemeExclusions() {
        let theme = TestFixtures.theme(id: "t1")
        let chOk = TestFixtures.channel(id: "c_ok", isBlocked: false)
        let chBlocked = TestFixtures.channel(id: "c_blocked", isBlocked: true)
        let chMuted = TestFixtures.channel(id: "c_muted", isBlocked: false)

        let videos = [
            TestFixtures.video(id: "v_ok", channelId: "c_ok", publishedAt: now - 100),
            TestFixtures.video(id: "v_blocked", channelId: "c_blocked", publishedAt: now - 100),
            TestFixtures.video(id: "v_muted", channelId: "c_muted", publishedAt: now - 100)
        ]

        let result = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [
                    chOk.channelId: chOk,
                    chBlocked.channelId: chBlocked,
                    chMuted.channelId: chMuted
                ],
                themeChannelIds: ["c_ok", "c_blocked", "c_muted"],
                excludedChannelIds: ["c_muted"],
                now: now
            )
        )

        #expect(result.candidates.map(\.videoId) == ["v_ok"])
    }

    @Test("Rule 3 enforces inclusive duration bounds and allowShorts toggle")
    func rule3DurationBoundsAndShorts() {
        let ch = TestFixtures.channel(id: "c1")
        let videos = [
            TestFixtures.video(id: "too_short", channelId: "c1", publishedAt: now - 100, rawDurationSec: 179),
            TestFixtures.video(id: "min_exact", channelId: "c1", publishedAt: now - 100, rawDurationSec: 180),
            TestFixtures.video(id: "max_exact", channelId: "c1", publishedAt: now - 100, rawDurationSec: 3600),
            TestFixtures.video(id: "too_long", channelId: "c1", publishedAt: now - 100, rawDurationSec: 3601),
            TestFixtures.video(id: "short_vid", channelId: "c1", publishedAt: now - 100, rawDurationSec: 180, isShort: true)
        ]

        let themeNoShorts = TestFixtures.theme(id: "t1", minDurationSec: 180, maxDurationSec: 3600, allowShorts: false)
        let resNoShorts = filter.filter(
            CandidateFilterContext(
                theme: themeNoShorts,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                now: now
            )
        )
        #expect(Set(resNoShorts.candidates.map(\.videoId)) == ["min_exact", "max_exact"])

        let themeAllowShorts = TestFixtures.theme(id: "t1", minDurationSec: 180, maxDurationSec: 3600, allowShorts: true)
        let resAllowShorts = filter.filter(
            CandidateFilterContext(
                theme: themeAllowShorts,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                now: now
            )
        )
        #expect(Set(resAllowShorts.candidates.map(\.videoId)) == ["min_exact", "max_exact", "short_vid"])
    }

    @Test("Rule 4 evaluates themeChannels, discoveryThemeId, include/exclude substring and /regex/ rules")
    func rule4ThemeMembershipAndKeywordRules() {
        let theme = TestFixtures.theme(id: "t_space")
        let chAssigned = TestFixtures.channel(id: "c_assigned")
        let chOther = TestFixtures.channel(id: "c_other")

        let videos = [
            TestFixtures.video(id: "by_channel", channelId: "c_assigned", title: "Weekly Update", publishedAt: now - 100, tags: []),
            TestFixtures.video(id: "by_discovery", channelId: "c_other", title: "Rocket Launch", publishedAt: now - 100, tags: [], discoveryThemeId: "t_space"),
            TestFixtures.video(id: "by_inc_title", channelId: "c_other", title: "James WEBB Deep Field", publishedAt: now - 100, tags: []),
            TestFixtures.video(id: "by_inc_tag", channelId: "c_other", title: "Unrelated Title", publishedAt: now - 100, tags: ["Orbital Mechanics"]),
            TestFixtures.video(id: "by_inc_regex", channelId: "c_other", title: "Apollo-11 Documentary", publishedAt: now - 100, tags: []),
            TestFixtures.video(id: "excluded_sub", channelId: "c_assigned", title: "Clickbait Drama Reaction", publishedAt: now - 100, tags: []),
            TestFixtures.video(id: "excluded_regex", channelId: "c_assigned", title: "Space News #Shorts Compilation", publishedAt: now - 100, tags: []),
            TestFixtures.video(id: "unrelated", channelId: "c_other", title: "Sourdough Bread Recipe", publishedAt: now - 100, tags: ["baking"])
        ]

        let rules = [
            ThemeKeywordRule(themeId: "t_space", ruleType: .include, pattern: "webb"),
            ThemeKeywordRule(themeId: "t_space", ruleType: .include, pattern: "orbital"),
            ThemeKeywordRule(themeId: "t_space", ruleType: .include, pattern: "/apollo[- ]?\\d+/"),
            ThemeKeywordRule(themeId: "t_space", ruleType: .include, pattern: "/[invalid_regex/"),
            ThemeKeywordRule(themeId: "t_space", ruleType: .exclude, pattern: "drama"),
            ThemeKeywordRule(themeId: "t_space", ruleType: .exclude, pattern: "/#shorts\\b/")
        ]

        let result = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [
                    chAssigned.channelId: chAssigned,
                    chOther.channelId: chOther
                ],
                themeChannelIds: ["c_assigned"],
                keywordRules: rules,
                now: now
            )
        )

        #expect(Set(result.candidates.map(\.videoId)) == [
            "by_channel",
            "by_discovery",
            "by_inc_title",
            "by_inc_tag",
            "by_inc_regex"
        ])
    }

    @Test("Rule 5 enforces watch history filter, watchedThresholdPct, allowReplay override, and toggle")
    func rule5WatchHistoryFilter() {
        let theme = TestFixtures.theme(id: "t1")
        let ch = TestFixtures.channel(id: "c1")
        let videos = [
            TestFixtures.video(id: "unwatched", channelId: "c1", publishedAt: now - 100),
            TestFixtures.video(id: "below_threshold", channelId: "c1", publishedAt: now - 100),
            TestFixtures.video(id: "at_threshold", channelId: "c1", publishedAt: now - 100),
            TestFixtures.video(id: "watched_allow_replay", channelId: "c1", publishedAt: now - 100)
        ]

        let history: [String: WatchHistoryEntry] = [
            "below_threshold": WatchHistoryEntry(videoId: "below_threshold", watchedAt: now - 50, percentWatched: 14, allowReplay: false, source: .local),
            "at_threshold": WatchHistoryEntry(videoId: "at_threshold", watchedAt: now - 50, percentWatched: 15, allowReplay: false, source: .ytHistorySync),
            "watched_allow_replay": WatchHistoryEntry(videoId: "watched_allow_replay", watchedAt: now - 50, percentWatched: 100, allowReplay: true, source: .manual)
        ]

        let enabledSettings = CurationSettings(doNotReplayWatched: true, watchedThresholdPct: 15)
        let enabledResult = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                watchHistoryByVideoId: history,
                settings: enabledSettings,
                now: now
            )
        )
        #expect(Set(enabledResult.candidates.map(\.videoId)) == ["unwatched", "below_threshold", "watched_allow_replay"])

        let disabledSettings = CurationSettings(doNotReplayWatched: false, watchedThresholdPct: 15)
        let disabledResult = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                watchHistoryByVideoId: history,
                settings: disabledSettings,
                now: now
            )
        )
        #expect(disabledResult.candidates.count == 4)
    }

    @Test("Rule 6 excludes videos already scheduled within the 72h dedup window")
    func rule6ScheduleDedup() {
        let theme = TestFixtures.theme(id: "t1")
        let ch = TestFixtures.channel(id: "c1")
        let videos = [
            TestFixtures.video(id: "v1", channelId: "c1", publishedAt: now - 100),
            TestFixtures.video(id: "v2", channelId: "c1", publishedAt: now - 100),
            TestFixtures.video(id: "v3", channelId: "c1", publishedAt: now - 100)
        ]

        let result = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                scheduledVideoIds: ["v2"],
                now: now
            )
        )
        #expect(Set(result.candidates.map(\.videoId)) == ["v1", "v3"])
    }

    @Test("Rule 7 steps out recency window when fewer than 15 pass and NEVER relaxes watched or blocked filters")
    func rule7RecencyStepOutNeverRelaxesHardRules() {
        let theme = TestFixtures.theme(id: "t1")
        let chGood = TestFixtures.channel(id: "c_good", isBlocked: false)
        let chBlocked = TestFixtures.channel(id: "c_blocked", isBlocked: true)

        var videos: [Video] = []
        var history: [String: WatchHistoryEntry] = [:]

        // 10 eligible videos within past week (below minCandidatePoolSize = 15)
        for i in 0..<10 {
            videos.append(TestFixtures.video(id: "week_\(i)", channelId: "c_good", publishedAt: now - (i + 1) * 3600))
        }
        // 8 additional eligible videos between 10 and 20 days old (in pastMonth -> total 18 >= 15)
        for i in 0..<8 {
            videos.append(TestFixtures.video(id: "month_\(i)", channelId: "c_good", publishedAt: now - (10 + i) * 86_400))
        }
        // 5 older eligible videos (200 days old — should NOT be included once pastMonth satisfies >= 15)
        for i in 0..<5 {
            videos.append(TestFixtures.video(id: "old_\(i)", channelId: "c_good", publishedAt: now - (200 + i) * 86_400))
        }
        // 20 watched videos within past week (must NEVER satisfy Rule 7!)
        for i in 0..<20 {
            let vid = "watched_\(i)"
            videos.append(TestFixtures.video(id: vid, channelId: "c_good", publishedAt: now - 600))
            history[vid] = WatchHistoryEntry(videoId: vid, watchedAt: now - 300, percentWatched: 95, allowReplay: false, source: .local)
        }
        // 20 blocked-channel videos within past week (must NEVER satisfy Rule 7!)
        for i in 0..<20 {
            videos.append(TestFixtures.video(id: "blocked_\(i)", channelId: "c_blocked", publishedAt: now - 600))
        }

        let settings = CurationSettings(doNotReplayWatched: true, recencyWindow: .pastWeek)
        let stepOutResult = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [chGood.channelId: chGood, chBlocked.channelId: chBlocked],
                themeChannelIds: ["c_good", "c_blocked"],
                watchHistoryByVideoId: history,
                settings: settings,
                now: now
            )
        )

        #expect(stepOutResult.effectiveRecencyWindow == .pastMonth)
        #expect(stepOutResult.candidates.count == 18)
        #expect(stepOutResult.candidates.allSatisfy { !$0.videoId.hasPrefix("watched_") })
        #expect(stepOutResult.candidates.allSatisfy { !$0.videoId.hasPrefix("blocked_") })
        #expect(stepOutResult.candidates.allSatisfy { !$0.videoId.hasPrefix("old_") })

        // Now test stepping all the way to .allTime when only 6 hard-passing videos exist total
        // despite 40 watched/blocked videos existing.
        let scarceVideos = videos.filter {
            $0.videoId.hasPrefix("watched_")
                || $0.videoId.hasPrefix("blocked_")
                || $0.videoId == "week_0"
                || $0.videoId == "old_0"
                || $0.videoId == "old_1"
                || $0.videoId == "old_2"
                || $0.videoId == "old_3"
                || $0.videoId == "old_4"
        }

        let allTimeResult = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: scarceVideos,
                channelsById: [chGood.channelId: chGood, chBlocked.channelId: chBlocked],
                themeChannelIds: ["c_good", "c_blocked"],
                watchHistoryByVideoId: history,
                settings: settings,
                now: now
            )
        )
        #expect(allTimeResult.effectiveRecencyWindow == .allTime)
        #expect(allTimeResult.candidates.count == 6)
        #expect(allTimeResult.candidates.allSatisfy { $0.channelId == "c_good" && history[$0.videoId] == nil })
    }

    @Test("Rule 5 excludes locally watched long videos via watchedMinSeconds (60s) even when percentWatched < threshold")
    func rule5WatchedMinSecondsCanonicalEligibility() {
        let theme = TestFixtures.theme(id: "t1")
        let ch = TestFixtures.channel(id: "c1")
        let videos = [
            TestFixtures.video(id: "long_watched_65s", channelId: "c1", publishedAt: now - 100, rawDurationSec: 3600),
            TestFixtures.video(id: "long_under_60s", channelId: "c1", publishedAt: now - 100, rawDurationSec: 3600),
            TestFixtures.video(id: "long_allow_replay", channelId: "c1", publishedAt: now - 100, rawDurationSec: 3600),
            TestFixtures.video(id: "tvos_watched_60s", channelId: "c1", publishedAt: now - 100, rawDurationSec: 3600),
            TestFixtures.video(id: "yt_sync_10pct", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1200),
            TestFixtures.video(id: "yt_sync_5pct", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1200),
            TestFixtures.video(id: "takeout_0pct", channelId: "c1", publishedAt: now - 100, rawDurationSec: 1200)
        ]

        let history: [String: WatchHistoryEntry] = [
            "long_watched_65s": WatchHistoryEntry(videoId: "long_watched_65s", watchedAt: now - 50, progressSec: 65, percentWatched: 1, allowReplay: false, source: .local),
            "long_under_60s": WatchHistoryEntry(videoId: "long_under_60s", watchedAt: now - 50, progressSec: 59, percentWatched: 1, allowReplay: false, source: .local),
            "long_allow_replay": WatchHistoryEntry(videoId: "long_allow_replay", watchedAt: now - 50, progressSec: 120, percentWatched: 3, allowReplay: true, source: .local),
            "tvos_watched_60s": WatchHistoryEntry(videoId: "tvos_watched_60s", watchedAt: now - 50, progressSec: 60, percentWatched: 1, allowReplay: false, source: .tvos),
            "yt_sync_10pct": WatchHistoryEntry(videoId: "yt_sync_10pct", watchedAt: now - 50, progressSec: 120, percentWatched: 10, allowReplay: false, source: .ytHistorySync),
            "yt_sync_5pct": WatchHistoryEntry(videoId: "yt_sync_5pct", watchedAt: now - 50, progressSec: 60, percentWatched: 5, allowReplay: false, source: .ytHistorySync),
            "takeout_0pct": WatchHistoryEntry(videoId: "takeout_0pct", watchedAt: now - 50, progressSec: 0, percentWatched: 0, allowReplay: false, source: .takeout)
        ]

        let result = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                watchHistoryByVideoId: history,
                settings: CurationSettings(doNotReplayWatched: true, watchedThresholdPct: 15),
                now: now
            )
        )

        #expect(Set(result.candidates.map(\.videoId)) == ["long_under_60s", "long_allow_replay", "yt_sync_5pct"])
    }

    @Test("Rule 7 recency step-out ignores non-subscribed videos when preferSubscribedRatio >= 1.0")
    func rule7StepOutCountsOnlySubscribedWhenSubscribedOnlyMode() {
        let theme = TestFixtures.theme(id: "t_sub_stepout")
        let chSub = TestFixtures.channel(id: "c_sub", isSubscribed: true)
        let chDisc = TestFixtures.channel(id: "c_disc", isSubscribed: false)

        var videos: [Video] = []
        // 20 recent non-subscribed discovery videos within pastWeek (must NOT satisfy minCandidatePoolSize!)
        for i in 0..<20 {
            videos.append(TestFixtures.video(
                id: "disc_week_\(i)",
                channelId: "c_disc",
                publishedAt: now - (i + 1) * 3600,
                discoveryThemeId: theme.themeId
            ))
        }
        // 0 subscribed videos in pastWeek, 15 subscribed videos in pastMonth (10-24 days old)
        for i in 0..<15 {
            videos.append(TestFixtures.video(
                id: "sub_month_\(i)",
                channelId: "c_sub",
                publishedAt: now - (10 + i) * 86_400
            ))
        }

        let settings = CurationSettings(preferSubscribedRatio: 1.0, recencyWindow: .pastWeek)
        let result = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [chSub.channelId: chSub, chDisc.channelId: chDisc],
                themeChannelIds: ["c_sub"],
                settings: settings,
                now: now
            )
        )

        #expect(result.effectiveRecencyWindow == .pastMonth)
        #expect(result.candidates.count == 15)
        #expect(result.candidates.allSatisfy { $0.videoId.hasPrefix("sub_month_") })
    }

    @Test("Regex keyword rules enforce a 256-character upper bound")
    func regexPatternLengthBoundAt256Chars() {
        let valid256 = "/" + String(repeating: "a", count: 256) + "/"
        let oversized257 = "/" + String(repeating: "a", count: 257) + "/"
        let matchingTitle = String(repeating: "a", count: 300)

        #expect(CandidateFilter.matchesKeywordPattern(valid256, in: matchingTitle, tags: []) == true)
        #expect(CandidateFilter.matchesKeywordPattern(oversized257, in: matchingTitle, tags: []) == false)
    }

    @Test("Rule 3 excludes unenriched zero-duration video stubs even when minDurationSec is 0")
    func rule3ExcludesZeroDurationStubsWhenMinDurationIsZero() {
        let ch = TestFixtures.channel(id: "c1")
        let theme = TestFixtures.theme(id: "t_zero_min", minDurationSec: 0, maxDurationSec: 3600, allowShorts: true)
        let videos = [
            TestFixtures.video(id: "stub_zero", channelId: "c1", publishedAt: now - 100, rawDurationSec: 0),
            TestFixtures.video(id: "real_short", channelId: "c1", publishedAt: now - 100, rawDurationSec: 45, isShort: true)
        ]

        let result = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: videos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                now: now
            )
        )
        #expect(result.candidates.map(\.videoId) == ["real_short"])
    }

    @Test("ReDoS regex patterns with nested quantifiers or backreferences are rejected quickly")
    func redosKeywordRegexPatternsAreRejectedWithoutHanging() {
        let adversarialTitle = String(repeating: "a", count: 40) + "!"
        let start = ContinuousClock.now
        #expect(CandidateFilter.matchesKeywordPattern("/(.+)+podcast/", in: adversarialTitle, tags: []) == false)
        #expect(CandidateFilter.matchesKeywordPattern("/(a+)+$/", in: adversarialTitle, tags: []) == false)
        #expect(CandidateFilter.matchesKeywordPattern("/(a+)\\1/", in: "aaaa", tags: []) == false)
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .milliseconds(100))
    }

    @Test("avoidLivestreamsAndReplays defaults ON, filters recorded streams & replay markers, preserves concerts/normal videos/Watch Later, and can be toggled OFF")
    func avoidLivestreamsAndReplaysFiltering() {
        #expect(CurationSettings().avoidLivestreamsAndReplays == true)

        let theme = TestFixtures.theme(id: "t_tech")
        let watchLaterTheme = TestFixtures.theme(id: SpecialThemeIDs.watchLater, channelNumber: 3, name: "Watch Later")
        let ch = TestFixtures.channel(id: "c1")

        let normal = TestFixtures.video(
            id: "v_normal",
            channelId: "c1",
            title: "Living on Mars — Delivery Logistics Explained",
            publishedAt: now - 3600
        )
        let activeLive = TestFixtures.video(
            id: "v_live_now",
            channelId: "c1",
            title: "Breaking News Coverage",
            publishedAt: now - 1800,
            isLiveOrUpcoming: true
        )
        let recordedVod = TestFixtures.video(
            id: "v_recorded_vod",
            channelId: "c1",
            title: "Friday Night Engineering Chat",
            publishedAt: now - 7200,
            isRecordedLivestream: true
        )
        let metadataReplayTitle = TestFixtures.video(
            id: "v_replay_title",
            channelId: "c1",
            title: "Full Livestream Replay: Building a Compiler",
            publishedAt: now - 7200
        )
        let metadataTwitchVod = TestFixtures.video(
            id: "v_twitch_vod",
            channelId: "c1",
            title: "Twitch VOD Archive Episode 14",
            publishedAt: now - 7200
        )
        let metadataLiveQA = TestFixtures.video(
            id: "v_live_qa",
            channelId: "c1",
            title: "Monthly Live Q&A with Subscribers",
            publishedAt: now - 7200
        )
        let metadataTag = TestFixtures.video(
            id: "v_tag_stream",
            channelId: "c1",
            title: "Weekend Hangout",
            publishedAt: now - 7200,
            tags: ["tech", "livestream"]
        )
        let musicConcert = Video(
            videoId: "v_music_concert",
            channelId: "c1",
            title: "Acoustic Band: Tiny Desk Concert (Live Session)",
            description: "Recorded live in studio",
            publishedAt: now - 7200,
            rawDurationSec: 1200,
            effectiveDurationSec: 1200,
            viewCount: 500_000,
            likeCount: 25_000,
            thumbnailURL: "",
            tags: ["live performance", "concert"],
            categoryId: "10",
            isShort: false,
            isLiveOrUpcoming: false,
            isRecordedLivestream: false,
            isUnavailable: false,
            isDismissed: false,
            fetchedAt: now
        )

        let allVideos = [
            normal,
            activeLive,
            recordedVod,
            metadataReplayTitle,
            metadataTwitchVod,
            metadataLiveQA,
            metadataTag,
            musicConcert
        ]

        // Default ON: filters activeLive, recordedVod, and metadata replay videos; preserves normal & music concert.
        let defaultResult = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: allVideos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                settings: CurationSettings(),
                now: now
            )
        )
        #expect(Set(defaultResult.candidates.map(\.videoId)) == ["v_normal", "v_music_concert"])

        // Watch Later explicitly exempts recorded livestream replays the user manually saved.
        let watchLaterResult = filter.filter(
            CandidateFilterContext(
                theme: watchLaterTheme,
                videos: [normal, recordedVod, metadataReplayTitle, activeLive],
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                settings: CurationSettings(avoidLivestreamsAndReplays: true),
                now: now,
                feedSignalsByVideoId: [
                    "v_normal": [FeedSignal(videoId: "v_normal", source: .watchLater, seenAt: now)],
                    "v_recorded_vod": [FeedSignal(videoId: "v_recorded_vod", source: .watchLater, seenAt: now)],
                    "v_replay_title": [FeedSignal(videoId: "v_replay_title", source: .watchLater, seenAt: now)],
                    "v_live_now": [FeedSignal(videoId: "v_live_now", source: .watchLater, seenAt: now)]
                ]
            )
        )
        #expect(Set(watchLaterResult.candidates.map(\.videoId)) == ["v_normal", "v_recorded_vod", "v_replay_title"])

        // Toggled OFF: admits recorded livestream VODs & replay titles, still excluding actively live broadcasts.
        var allowReplaysSettings = CurationSettings()
        allowReplaysSettings.avoidLivestreamsAndReplays = false
        let allowReplaysResult = filter.filter(
            CandidateFilterContext(
                theme: theme,
                videos: allVideos,
                channelsById: [ch.channelId: ch],
                themeChannelIds: ["c1"],
                settings: allowReplaysSettings,
                now: now
            )
        )
        #expect(!allowReplaysResult.candidates.contains { $0.videoId == "v_live_now" })
        #expect(allowReplaysResult.candidates.contains { $0.videoId == "v_recorded_vod" })
        #expect(allowReplaysResult.candidates.contains { $0.videoId == "v_replay_title" })
        #expect(allowReplaysResult.candidates.contains { $0.videoId == "v_twitch_vod" })
    }
}
