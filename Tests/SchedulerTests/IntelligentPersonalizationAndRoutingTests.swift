import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSponsorBlock
import TubeGuideTestSupport

@Suite("Intelligent Personalization, Smart Theme Routing & Implicit Creator Tracking")
struct IntelligentPersonalizationAndRoutingTests {
    // MARK: - SmartThemeRouter

    @Test("SmartThemeRouter routes feed videos via Topic Chips, Up Next source affinity, keywords, and lexical similarity while enforcing hard vetoes")
    func smartThemeRouterMultiSignalAndVetoes() async throws {
        let now = 1_770_000_000
        let techTheme = TestFixtures.theme(
            id: "starter-tech-hardware",
            channelNumber: 4,
            name: "Tech & Hardware",
            discoveryQueries: ["gpu cpu benchmark review", "swift programming compiler"]
        )
        let spaceTheme = TestFixtures.theme(
            id: "starter-science-space",
            channelNumber: 6,
            name: "Science & Space",
            discoveryQueries: ["rocket launch orbital physics", "nasa astronomy telescope"]
        )
        let forYouTheme = TestFixtures.theme(
            id: SpecialThemeIDs.forYouFeed,
            channelNumber: 1,
            name: "For You"
        )

        let channels: [String: Channel] = [
            "UC_DIRECT_TECH": TestFixtures.channel(id: "UC_DIRECT_TECH", title: "Direct Tech", isSubscribed: true),
            "UC_HOME_DISC": TestFixtures.channel(id: "UC_HOME_DISC", title: "Home Discovery", isSubscribed: false),
            "UC_EXCLUDED": TestFixtures.channel(id: "UC_EXCLUDED", title: "Excluded Creator", isSubscribed: false)
        ]

        var directTechVideo = TestFixtures.video(
            id: "vid_direct_tech",
            channelId: "UC_DIRECT_TECH",
            title: "Inside Modern GPU Architecture",
            publishedAt: now - 3600,
            rawDurationSec: 900
        )
        directTechVideo.categoryId = "28"
        var topicChipSpaceVideo = TestFixtures.video(
            id: "vid_chip_space",
            channelId: "UC_HOME_DISC",
            title: "Starship Orbital Flight Analysis",
            publishedAt: now - 7200,
            rawDurationSec: 1200
        )
        topicChipSpaceVideo.categoryId = "28"
        let upNextTechVideo = TestFixtures.video(
            id: "vid_upnext_tech",
            channelId: "UC_HOME_DISC",
            title: "Deep Silicon Fabrication Walkthrough",
            publishedAt: now - 10_800,
            rawDurationSec: 1000
        )
        let excludedCreatorVideo = TestFixtures.video(
            id: "vid_excluded_ch",
            channelId: "UC_EXCLUDED",
            title: "Apple M5 CPU Benchmark GPU Review",
            publishedAt: now - 3600,
            rawDurationSec: 800
        )
        let excludedKeywordVideo = TestFixtures.video(
            id: "vid_excluded_kw",
            channelId: "UC_HOME_DISC",
            title: "GPU Review Sponsored Clickbait",
            publishedAt: now - 3600,
            rawDurationSec: 800
        )

        let context = SmartThemeRoutingContext(
            themes: [forYouTheme, techTheme, spaceTheme],
            channelsById: channels,
            channelIdsByTheme: ["starter-tech-hardware": ["UC_DIRECT_TECH"]],
            excludedChannelIdsByTheme: ["starter-tech-hardware": ["UC_EXCLUDED"]],
            keywordRulesByTheme: [
                "starter-tech-hardware": [
                    ThemeKeywordRule(themeId: "starter-tech-hardware", ruleType: .include, pattern: "gpu"),
                    ThemeKeywordRule(themeId: "starter-tech-hardware", ruleType: .exclude, pattern: "clickbait")
                ]
            ],
            videos: [
                directTechVideo,
                topicChipSpaceVideo,
                upNextTechVideo,
                excludedCreatorVideo,
                excludedKeywordVideo
            ],
            feedSignalsByVideoId: [
                "vid_chip_space": [
                    FeedSignal(videoId: "vid_chip_space", source: .homeTopicChip, rank: 0, topicLabel: "Space & Rocket Science", seenAt: now)
                ],
                "vid_upnext_tech": [
                    FeedSignal(videoId: "vid_upnext_tech", source: .relatedUpNext, rank: 0, sourceVideoId: "vid_direct_tech", seenAt: now)
                ],
                "vid_excluded_ch": [
                    FeedSignal(videoId: "vid_excluded_ch", source: .homeFeed, rank: 0, seenAt: now)
                ],
                "vid_excluded_kw": [
                    FeedSignal(videoId: "vid_excluded_kw", source: .homeFeed, rank: 1, seenAt: now)
                ]
            ],
            now: now
        )

        // Disable on-device NLEmbedding so unit test assertions remain 100% deterministic across all environments.
        let router = SmartThemeRouter(useOnDeviceEmbeddings: false)
        let assignments = router.route(context)

        // Dedicated For You channel must never receive smart topic assignments.
        #expect(!assignments.contains { $0.themeId == SpecialThemeIDs.forYouFeed })
        // Direct-assigned creator video does not duplicate membership.
        #expect(!assignments.contains { $0.videoId == "vid_direct_tech" && $0.themeId == "starter-tech-hardware" })
        // Space topic chip video routes into Science & Space.
        #expect(assignments.contains { $0.videoId == "vid_chip_space" && $0.themeId == "starter-science-space" })
        // Up Next video from direct Tech video routes into Tech & Hardware.
        #expect(assignments.contains { $0.videoId == "vid_upnext_tech" && $0.themeId == "starter-tech-hardware" })
        // Hard vetoes enforced (excluded channel and exclude keyword).
        #expect(!assignments.contains { $0.videoId == "vid_excluded_ch" && $0.themeId == "starter-tech-hardware" })
        #expect(!assignments.contains { $0.videoId == "vid_excluded_kw" && $0.themeId == "starter-tech-hardware" })
    }

    // MARK: - ImplicitCreatorTracker

    @Test("ImplicitCreatorTracker selects frequently watched unsubscribed creators and filters subscribed/blocked/disliked")
    func implicitCreatorTrackerSelection() {
        let now = 1_770_000_000
        let channels = [
            TestFixtures.channel(id: "UC_SUB", title: "Already Subscribed", isSubscribed: true),
            TestFixtures.channel(id: "UC_BLOCKED", title: "Blocked Unsub", isSubscribed: false, isBlocked: true),
            TestFixtures.channel(id: "UC_FAV_UNSUB", title: "Frequent Unsub", isSubscribed: false),
            TestFixtures.channel(id: "UC_DISLIKED", title: "Disliked Unsub", isSubscribed: false),
            TestFixtures.channel(id: "UC_ONE_OFF", title: "One-off Unsub", isSubscribed: false)
        ]

        var videosById: [String: Video] = [:]
        var history: [WatchHistoryEntry] = []
        for idx in 1...3 {
            let favVid = TestFixtures.video(id: "fav_\(idx)", channelId: "UC_FAV_UNSUB", title: "Fav \(idx)")
            videosById[favVid.videoId] = favVid
            history.append(WatchHistoryEntry(videoId: favVid.videoId, watchedAt: now - idx * 3600, progressSec: 600, percentWatched: 90, source: .local))

            let subVid = TestFixtures.video(id: "sub_\(idx)", channelId: "UC_SUB", title: "Sub \(idx)")
            videosById[subVid.videoId] = subVid
            history.append(WatchHistoryEntry(videoId: subVid.videoId, watchedAt: now - idx * 3600, progressSec: 600, percentWatched: 90, source: .local))

            let blkVid = TestFixtures.video(id: "blk_\(idx)", channelId: "UC_BLOCKED", title: "Blk \(idx)")
            videosById[blkVid.videoId] = blkVid
            history.append(WatchHistoryEntry(videoId: blkVid.videoId, watchedAt: now - idx * 3600, progressSec: 600, percentWatched: 90, source: .local))
        }
        let oneOff = TestFixtures.video(id: "one_1", channelId: "UC_ONE_OFF", title: "One Off")
        videosById[oneOff.videoId] = oneOff
        history.append(WatchHistoryEntry(videoId: "one_1", watchedAt: now - 3600, progressSec: 500, percentWatched: 85, source: .local))

        let dislikedVid = TestFixtures.video(id: "dis_1", channelId: "UC_DISLIKED", title: "Disliked")
        videosById[dislikedVid.videoId] = dislikedVid
        history.append(WatchHistoryEntry(videoId: "dis_1", watchedAt: now - 3600, progressSec: 500, percentWatched: 80, source: .local))

        let interactions = [
            VideoInteractionSignal(videoId: "dis_1", channelId: "UC_DISLIKED", kind: .dislike, recordedAt: now),
            VideoInteractionSignal(videoId: "dis_2", channelId: "UC_DISLIKED", kind: .dismiss, recordedAt: now)
        ]

        let tracker = ImplicitCreatorTracker(minWatches: 3, maxChannels: 25)
        let selected = tracker.selectImplicitFavoriteChannels(
            channels: channels,
            videosById: videosById,
            watchHistory: history,
            interactions: interactions
        )

        #expect(selected.map(\.channelId) == ["UC_FAV_UNSUB"])
    }

    // MARK: - PersonalizationEngine & CompositeScorer

    @Test("CompositeScorer preserves exact Section 5.3 math when personalizationStrength == 0 and lifts personalized picks when enabled")
    func compositeScorerInvarianceAndPersonalization() {
        let now = 1_770_000_000
        let channels: [String: Channel] = [
            "UC_LOVED": TestFixtures.channel(id: "UC_LOVED", title: "Loved Creator", isSubscribed: true, medianViews: 100_000),
            "UC_SKIPPED": TestFixtures.channel(id: "UC_SKIPPED", title: "Skipped Creator", isSubscribed: true, medianViews: 100_000)
        ]
        // Identical view/like/age metrics so only personalization separates them!
        let lovedVideo = TestFixtures.video(
            id: "vid_loved_new",
            channelId: "UC_LOVED",
            title: "Loved Creator New Upload",
            publishedAt: now - 3 * 86_400,
            rawDurationSec: 900,
            viewCount: 100_000,
            likeCount: 5_000
        )
        let skippedVideo = TestFixtures.video(
            id: "vid_skipped_new",
            channelId: "UC_SKIPPED",
            title: "Skipped Creator New Upload",
            publishedAt: now - 3 * 86_400,
            rawDurationSec: 900,
            viewCount: 100_000,
            likeCount: 5_000
        )

        let pastLoved1 = TestFixtures.video(id: "past_l1", channelId: "UC_LOVED", title: "Past 1", rawDurationSec: 900)
        let pastLoved2 = TestFixtures.video(id: "past_l2", channelId: "UC_LOVED", title: "Past 2", rawDurationSec: 900)
        let pastLoved3 = TestFixtures.video(id: "past_l3", channelId: "UC_LOVED", title: "Past 3", rawDurationSec: 900)

        let engine = PersonalizationEngine()
        let profile = engine.buildProfile(
            watchHistory: [
                WatchHistoryEntry(videoId: "past_l1", watchedAt: now - 86_400, progressSec: 880, percentWatched: 98, source: .local),
                WatchHistoryEntry(videoId: "past_l2", watchedAt: now - 2 * 86_400, progressSec: 850, percentWatched: 94, source: .local),
                WatchHistoryEntry(videoId: "past_l3", watchedAt: now - 3 * 86_400, progressSec: 890, percentWatched: 99, source: .local)
            ],
            videosById: [
                "past_l1": pastLoved1,
                "past_l2": pastLoved2,
                "past_l3": pastLoved3
            ],
            feedSignals: [
                FeedSignal(videoId: "vid_loved_new", source: .homeFeed, rank: 0, seenAt: now - 600)
            ],
            interactions: [
                VideoInteractionSignal(videoId: "past_l1", channelId: "UC_LOVED", kind: .like, recordedAt: now - 86_400),
                VideoInteractionSignal(videoId: "past_s1", channelId: "UC_SKIPPED", kind: .dislike, recordedAt: now - 86_400),
                VideoInteractionSignal(videoId: "past_s2", channelId: "UC_SKIPPED", kind: .quickSkip, recordedAt: now - 2 * 86_400)
            ],
            now: now
        )

        #expect(profile.creatorAffinity(for: "UC_LOVED") > 0.5)
        #expect(profile.creatorAffinity(for: "UC_SKIPPED") < -0.3)
        #expect(profile.feedScore(for: "vid_loved_new", now: now) > 0.8)

        let scorer = CompositeScorer()
        let candidates = [lovedVideo, skippedVideo]

        // Strength == 0 MUST match Section 5.3 baseline to 1e-12 precision.
        let baseline = scorer.computeBaseComponents(
            for: candidates,
            channelsById: channels,
            viewPriority: .high,
            activeRecencyWindow: .pastMonth,
            now: now
        )
        let zeroStrength = scorer.computeBaseComponents(
            for: candidates,
            channelsById: channels,
            viewPriority: .high,
            activeRecencyWindow: .pastMonth,
            now: now,
            personalization: profile,
            personalizationStrength: 0.0
        )
        #expect(abs((baseline["vid_loved_new"]?.baseScore ?? 0) - (zeroStrength["vid_loved_new"]?.baseScore ?? 0)) < 1e-12)
        #expect(abs((baseline["vid_skipped_new"]?.baseScore ?? 0) - (zeroStrength["vid_skipped_new"]?.baseScore ?? 0)) < 1e-12)

        // Strength == 0.70 must strongly prefer the loved + Home-featured video.
        let personalized = scorer.computeBaseComponents(
            for: candidates,
            channelsById: channels,
            viewPriority: .high,
            activeRecencyWindow: .pastMonth,
            now: now,
            personalization: profile,
            personalizationStrength: 0.70
        )
        let lovedScore = personalized["vid_loved_new"]?.baseScore ?? 0
        let skippedScore = personalized["vid_skipped_new"]?.baseScore ?? 0
        #expect(lovedScore > skippedScore + 0.20)
    }

    // MARK: - CandidateFilter & EPGScheduler Smart Feed Channels & Interaction Recording

    @Test("Dedicated For You & Watch Later channels schedule feed videos cleanly and EPGScheduler records skip/dismiss interactions")
    func dedicatedFeedChannelsAndInteractionRecording() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_770_000_000

        // Set subscribed-only mode (1.0) to prove For You & Watch Later still surface unsubscribed feed videos,
        // while regular channels remain strict!
        var settings = CurationSettings()
        settings.preferSubscribedRatio = 1.0
        settings.recencyWindow = .pastWeek
        try await store.saveCurationSettings(settings, updatedAt: now)

        let unsubHomeChannel = TestFixtures.channel(id: "UC_UNSUB_HOME", title: "Home Discovery", isSubscribed: false)
        let blockedChannel = TestFixtures.channel(id: "UC_BLOCKED_HOME", title: "Blocked Discovery", isSubscribed: false, isBlocked: true)
        try await store.upsertChannels([unsubHomeChannel, blockedChannel])

        let forYouTheme = TestFixtures.theme(id: SpecialThemeIDs.forYouFeed, channelNumber: 1, name: "For You")
        let watchLaterTheme = TestFixtures.theme(id: SpecialThemeIDs.watchLater, channelNumber: 3, name: "Watch Later")
        try await store.upsertTheme(forYouTheme)
        try await store.upsertTheme(watchLaterTheme)

        let homeVideo = TestFixtures.video(
            id: "vid_fy_1",
            channelId: "UC_UNSUB_HOME",
            title: "Home Recommended Pick",
            publishedAt: now - 3600,
            rawDurationSec: 900
        )
        let blockedHomeVideo = TestFixtures.video(
            id: "vid_fy_blocked",
            channelId: "UC_BLOCKED_HOME",
            title: "Blocked Home Video",
            publishedAt: now - 3600,
            rawDurationSec: 900
        )
        // Old 2-year-old Watch Later video should STILL qualify on Watch Later channel!
        let oldWatchLaterVideo = TestFixtures.video(
            id: "vid_wl_old",
            channelId: "UC_UNSUB_HOME",
            title: "Classic Saved Documentary",
            publishedAt: now - 730 * 86_400,
            rawDurationSec: 1800
        )
        try await store.upsertVideos([homeVideo, blockedHomeVideo, oldWatchLaterVideo])

        try await store.upsertFeedSignals([
            FeedSignal(videoId: "vid_fy_1", source: .homeFeed, rank: 0, seenAt: now),
            FeedSignal(videoId: "vid_fy_blocked", source: .homeFeed, rank: 1, seenAt: now),
            FeedSignal(videoId: "vid_wl_old", source: .watchLater, rank: 0, seenAt: now)
        ])

        let scheduler = EPGScheduler(store: store, segmentProvider: SponsorBlockClient())
        try await scheduler.rebuildSchedule(now: now)

        let forYouSlots = try await store.fetchSlots(forTheme: SpecialThemeIDs.forYouFeed, from: now, to: now + 86_400)
        #expect(forYouSlots.map(\.videoId) == ["vid_fy_1"])

        let wlSlots = try await store.fetchSlots(forTheme: SpecialThemeIDs.watchLater, from: now, to: now + 86_400)
        #expect(wlSlots.map(\.videoId) == ["vid_wl_old"])

        // Skipping with .thirtyDays records a .snooze interaction signal in SQLite!
        _ = try await scheduler.skipCurrentVideo(
            themeId: SpecialThemeIDs.forYouFeed,
            videoId: "vid_fy_1",
            scope: .thirtyDays,
            now: now
        )
        let interactions = try await store.fetchVideoInteractions(since: now - 60)
        #expect(interactions.contains { $0.videoId == "vid_fy_1" && $0.channelId == "UC_UNSUB_HOME" && $0.kind == .snooze })
    }
}
