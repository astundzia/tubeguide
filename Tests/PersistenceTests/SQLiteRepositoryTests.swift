import Darwin
import Foundation
import Testing
import TubeGuideDomain
import TubeGuideTestSupport
@testable import TubeGuidePersistence

@Suite("SQLiteDatabaseStore Repositories & Backup")
struct SQLiteRepositoryTests {
    // MARK: - ChannelRepository

    @Test("ChannelRepository full CRUD, RSS metadata, median views, and block toggles")
    func channelRepositoryCRUD() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)

        // Empty batch is a safe no-op
        try await store.upsertChannels([])
        #expect(try await store.fetchAllChannels().isEmpty)
        #expect(try await store.fetchChannel(id: "UC_NONE") == nil)

        let ch1 = Channel(
            channelId: "UC_ALPHA",
            title: "Alpha Tech",
            handle: "@alphatech",
            thumbnailURL: "https://example.com/a.jpg",
            isSubscribed: true,
            isBlocked: false,
            medianViews: 50_000,
            rssETag: "W/\"etag-1\"",
            rssLastModified: "Mon, 01 Dec 2026 12:00:00 GMT",
            lastPolledAt: 1_765_000_000
        )
        let ch2 = Channel(
            channelId: "UC_BETA",
            title: "Beta Science",
            handle: nil,
            thumbnailURL: nil,
            isSubscribed: false,
            isBlocked: true,
            medianViews: 10_000
        )
        let ch3 = Channel(
            channelId: "UC_GAMMA",
            title: "Gamma Audio 🎧",
            handle: "@gamma",
            thumbnailURL: "https://example.com/g.jpg",
            isSubscribed: true,
            isBlocked: false,
            medianViews: 250_000
        )

        try await store.upsertChannel(ch1)
        try await store.upsertChannels([ch2, ch3])

        #expect(try await store.fetchChannel(id: "UC_ALPHA") == ch1)
        #expect(try await store.fetchChannel(id: "UC_BETA") == ch2)
        #expect(try await store.fetchAllChannels().map(\.channelId) == ["UC_ALPHA", "UC_BETA", "UC_GAMMA"])
        #expect(try await store.fetchSubscribedChannels().map(\.channelId) == ["UC_ALPHA", "UC_GAMMA"])
        #expect(try await store.fetchBlockedChannels().map(\.channelId) == ["UC_BETA"])

        try await store.setChannelBlocked(channelId: "UC_ALPHA", isBlocked: true)
        try await store.setChannelBlocked(channelId: "UC_BETA", isBlocked: false)
        #expect(try await store.fetchBlockedChannels().map(\.channelId) == ["UC_ALPHA"])

        try await store.updateChannelRSSMetadata(
            channelId: "UC_GAMMA",
            etag: "\"new-etag\"",
            lastModified: "Tue, 02 Dec 2026 08:30:00 GMT",
            lastPolledAt: 1_765_100_000
        )
        try await store.updateChannelMedianViews(channelId: "UC_GAMMA", medianViews: 310_500)

        let updatedGamma = try #require(try await store.fetchChannel(id: "UC_GAMMA"))
        #expect(updatedGamma.rssETag == "\"new-etag\"")
        #expect(updatedGamma.rssLastModified == "Tue, 02 Dec 2026 08:30:00 GMT")
        #expect(updatedGamma.lastPolledAt == 1_765_100_000)
        #expect(updatedGamma.medianViews == 310_500)
    }

    // MARK: - ThemeRepository

    @Test("ThemeRepository CRUD, discoveryQueries JSON, assignments, exclusions, and keyword rules")
    func themeRepositoryCRUD() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertChannels([
            TestFixtures.channel(id: "UC_1", title: "One"),
            TestFixtures.channel(id: "UC_2", title: "Two")
        ])

        let tech = Theme(
            themeId: "theme-tech",
            channelNumber: 2,
            name: "Tech & Systems",
            colorHex: "#3B82F6",
            iconName: "cpu",
            isActive: true,
            minDurationSec: 300,
            maxDurationSec: 5400,
            allowShorts: false,
            discoveryQueries: ["apple silicon deep dive", "rust \"async\" internals"],
            sortOrder: 1
        )
        let music = Theme(
            themeId: "theme-music",
            channelNumber: 8,
            name: "Late Night Music",
            colorHex: "#A855F7",
            iconName: "music.note",
            isActive: false,
            minDurationSec: 120,
            maxDurationSec: 3600,
            allowShorts: true,
            discoveryQueries: [],
            sortOrder: 0
        )

        try await store.upsertTheme(tech)
        try await store.upsertTheme(music)

        #expect(try await store.fetchTheme(id: "theme-tech") == tech)
        #expect(try await store.fetchTheme(id: "theme-missing") == nil)
        // Ordered by sort_order ASC, channel_number ASC
        #expect(try await store.fetchAllThemes().map(\.themeId) == ["theme-music", "theme-tech"])
        #expect(try await store.fetchActiveThemes().map(\.themeId) == ["theme-tech"])

        // Duplicate channel_number for a different theme_id must fail UNIQUE constraint
        let duplicateNumberTheme = TestFixtures.theme(id: "theme-dup", channelNumber: 2, name: "Duplicate Number")
        await #expect(throws: DomainError.self) {
            try await store.upsertTheme(duplicateNumberTheme)
        }

        // Channel assignments (idempotent duplicate assign)
        try await store.assignChannel("UC_1", toTheme: "theme-tech")
        try await store.assignChannel("UC_1", toTheme: "theme-tech")
        try await store.assignChannel("UC_2", toTheme: "theme-tech")
        #expect(try await store.fetchChannelIds(forTheme: "theme-tech") == ["UC_1", "UC_2"])

        try await store.removeChannel("UC_2", fromTheme: "theme-tech")
        #expect(try await store.fetchChannelIds(forTheme: "theme-tech") == ["UC_1"])

        // Exclusions
        try await store.excludeChannel("UC_2", fromTheme: "theme-tech", excludedAt: 1_765_000_100)
        try await store.excludeChannel("UC_2", fromTheme: "theme-tech", excludedAt: 1_765_000_200)
        try await store.excludeChannel("UC_1", fromTheme: "theme-music", excludedAt: 1_765_000_500)

        #expect(try await store.fetchExcludedChannelIds(forTheme: "theme-tech") == ["UC_2"])
        let allExclusions = try await store.fetchAllThemeExclusions()
        #expect(allExclusions == [
            ThemeExcludedChannel(themeId: "theme-music", channelId: "UC_1", excludedAt: 1_765_000_500),
            ThemeExcludedChannel(themeId: "theme-tech", channelId: "UC_2", excludedAt: 1_765_000_200)
        ])

        try await store.removeExcludedChannel("UC_2", fromTheme: "theme-tech")
        #expect(try await store.fetchExcludedChannelIds(forTheme: "theme-tech").isEmpty)

        // Keyword rules
        let includeRule = try await store.addKeywordRule(
            ThemeKeywordRule(themeId: "theme-tech", ruleType: .include, pattern: "benchmark")
        )
        let excludeRule = try await store.addKeywordRule(
            ThemeKeywordRule(themeId: "theme-tech", ruleType: .exclude, pattern: "unboxing")
        )
        let includeRuleId = try #require(includeRule.ruleId)
        let excludeRuleId = try #require(excludeRule.ruleId)
        #expect(includeRuleId > 0)
        #expect(excludeRuleId > includeRuleId)

        let rules = try await store.fetchKeywordRules(forTheme: "theme-tech")
        #expect(rules == [includeRule, excludeRule])

        try await store.deleteKeywordRule(ruleId: includeRuleId)
        #expect(try await store.fetchKeywordRules(forTheme: "theme-tech") == [excludeRule])

        // SQLite CHECK constraint rejects invalid rule_type
        await #expect(throws: DomainError.self) {
            try await store.executeRawSQL(
                "INSERT INTO theme_keyword_rules (theme_id, rule_type, pattern) VALUES ('theme-tech', 'invalid', 'foo');"
            )
        }
    }

    // MARK: - VideoRepository

    @Test("VideoRepository CRUD, tags JSON, candidate filtering, and status updates")
    func videoRepositoryCRUDAndCandidateFiltering() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertChannel(TestFixtures.channel(id: "UC_1"))
        try await store.upsertTheme(TestFixtures.theme(id: "theme-1", channelNumber: 2))

        try await store.upsertVideos([])
        #expect(try await store.fetchVideos(ids: []).isEmpty)

        let goodVideo = Video(
            videoId: "vid_good",
            channelId: "UC_1",
            title: "Great Documentary",
            description: "Full description with \"quotes\" and\nnewlines.",
            publishedAt: 1_765_500_000,
            rawDurationSec: 1800,
            effectiveDurationSec: 1710,
            viewCount: 540_000,
            likeCount: 28_000,
            thumbnailURL: "https://i.ytimg.com/vi/vid_good/hqdefault.jpg",
            tags: ["documentary", "space", "4k hdr"],
            categoryId: "28",
            isShort: false,
            isLiveOrUpcoming: false,
            isUnavailable: false,
            isDismissed: false,
            discoveryThemeId: "theme-1",
            fetchedAt: 1_765_600_000
        )
        let shortCandidate = TestFixtures.video(
            id: "vid_short",
            channelId: "UC_1",
            publishedAt: 1_765_400_000,
            rawDurationSec: 45,
            tags: [],
            isShort: true
        )
        let unavailableVideo = TestFixtures.video(
            id: "vid_unavail",
            channelId: "UC_1",
            publishedAt: 1_765_300_000,
            isUnavailable: true
        )
        let liveVideo = TestFixtures.video(
            id: "vid_live",
            channelId: "UC_1",
            publishedAt: 1_765_200_000,
            isLiveOrUpcoming: true
        )
        let dismissedVideo = TestFixtures.video(
            id: "vid_dismissed",
            channelId: "UC_1",
            publishedAt: 1_765_100_000,
            isDismissed: true
        )

        try await store.upsertVideo(goodVideo)
        try await store.upsertVideos([shortCandidate, unavailableVideo, liveVideo, dismissedVideo])

        #expect(try await store.fetchVideo(id: "vid_good") == goodVideo)
        #expect(try await store.fetchVideo(id: "vid_nonexistent") == nil)
        #expect(try await store.fetchAllVideos().count == 5)

        let subset = try await store.fetchVideos(ids: ["vid_live", "vid_good", "vid_good", "vid_missing"])
        #expect(subset.map(\.videoId) == ["vid_good", "vid_live"])

        // fetchCandidateVideos returns only is_unavailable=0 AND is_live_or_upcoming=0 AND is_dismissed=0
        let candidates = try await store.fetchCandidateVideos()
        #expect(candidates.map(\.videoId) == ["vid_good", "vid_short"])

        // Mutations
        try await store.updateEffectiveDuration(videoId: "vid_good", effectiveDurationSec: 1620)
        #expect(try await store.fetchVideo(id: "vid_good")?.effectiveDurationSec == 1620)

        try await store.setVideoDismissed(videoId: "vid_good", isDismissed: true)
        #expect(try await store.fetchCandidateVideos().map(\.videoId) == ["vid_short"])

        try await store.setVideoUnavailable(videoId: "vid_short", isUnavailable: true)
        #expect(try await store.fetchCandidateVideos().isEmpty)

        try await store.setVideoDismissed(videoId: "vid_good", isDismissed: false)
        #expect(try await store.fetchCandidateVideos().map(\.videoId) == ["vid_good"])
    }

    // MARK: - SponsorSegmentRepository

    @Test("SponsorSegmentRepository segments replacement, batch lookup, and SponsorBlock stats total")
    func sponsorSegmentsAndStats() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertChannel(TestFixtures.channel(id: "UC_1"))
        try await store.upsertVideos([
            TestFixtures.video(id: "vid_1", channelId: "UC_1"),
            TestFixtures.video(id: "vid_2", channelId: "UC_1")
        ])

        #expect(try await store.totalTimeSavedSeconds() == 0.0)
        #expect(try await store.fetchSegments(forVideos: []).isEmpty)

        let initialSegments = [
            SponsorSegment(segmentUUID: "u2", videoId: "vid_1", category: .outro, actionType: .skip, startSec: 800.5, endSec: 845.25, votes: 7),
            SponsorSegment(segmentUUID: "u1", videoId: "vid_1", category: .sponsor, actionType: .skip, startSec: 42.0, endSec: 105.5, votes: 31),
            SponsorSegment(segmentUUID: "u3", videoId: "vid_1", category: .musicOfftopic, actionType: .mute, startSec: 300.0, endSec: 320.0, votes: 5)
        ]
        let video2Segments = [
            SponsorSegment(segmentUUID: "u4", videoId: "vid_2", category: .selfpromo, actionType: .poi, startSec: 120.0, endSec: 120.0, votes: 2)
        ]

        try await store.replaceSegments(forVideo: "vid_1", segments: initialSegments)
        try await store.replaceSegments(forVideo: "vid_2", segments: video2Segments)

        // Sorted by start_sec ASC
        let fetchedV1 = try await store.fetchSegments(forVideo: "vid_1")
        #expect(fetchedV1.map(\.segmentUUID) == ["u1", "u3", "u2"])
        #expect(fetchedV1[1].category == .musicOfftopic)
        #expect(fetchedV1[1].actionType == .mute)

        let grouped = try await store.fetchSegments(forVideos: ["vid_1", "vid_2", "vid_empty"])
        #expect(grouped["vid_1"]?.count == 3)
        #expect(grouped["vid_2"] == video2Segments)
        #expect(grouped["vid_empty"] == nil)

        // Replacing segments for vid_1 clears old ones without touching vid_2
        let replacement = [
            SponsorSegment(segmentUUID: "u5", videoId: "vid_1", category: .intro, actionType: .full, startSec: 0.0, endSec: 18.0, votes: 9)
        ]
        try await store.replaceSegments(forVideo: "vid_1", segments: replacement)
        #expect(try await store.fetchSegments(forVideo: "vid_1") == replacement)
        #expect(try await store.fetchSegments(forVideo: "vid_2") == video2Segments)

        // SponsorBlock stats & totalTimeSavedSeconds
        try await store.recordSponsorStat(SponsorBlockStat(
            videoId: "vid_1",
            segmentUUID: "u1",
            category: .sponsor,
            savedSec: 63.5,
            skippedAt: 1_765_900_100
        ))
        try await store.recordSponsorStat(SponsorBlockStat(
            videoId: "vid_2",
            segmentUUID: "u4",
            category: .selfpromo,
            savedSec: 19.25,
            skippedAt: 1_765_900_200
        ))

        let stats = try await store.fetchSponsorStats()
        #expect(stats.count == 2)
        #expect(stats[0].videoId == "vid_2")
        #expect(stats[0].statId != nil)
        #expect(stats[1].videoId == "vid_1")
        #expect(abs((try await store.totalTimeSavedSeconds()) - 82.75) < 0.0001)

        // Atomic replaceSegments with fetch metadata + batched metadata queries
        try await store.replaceSegments(
            forVideo: "vid_1",
            segments: initialSegments,
            fetchedAt: 1_765_900_500,
            queriedAllCategories: true
        )
        try await store.replaceSegments(
            forVideo: "vid_2",
            segments: [],
            fetchedAt: 1_765_900_600,
            queriedAllCategories: false
        )
        let meta1 = try #require(try await store.fetchSponsorFetchMetadata(forVideo: "vid_1"))
        #expect(meta1 == SponsorSegmentFetchMetadata(
            videoId: "vid_1",
            fetchedAt: 1_765_900_500,
            segmentCount: 3,
            queriedAllCategories: true
        ))
        let batchMeta = try await store.fetchSponsorFetchMetadata(forVideos: ["vid_1", "vid_2", "vid_missing"])
        #expect(batchMeta.count == 2)
        #expect(batchMeta["vid_2"] == SponsorSegmentFetchMetadata(
            videoId: "vid_2",
            fetchedAt: 1_765_900_600,
            segmentCount: 0,
            queriedAllCategories: false
        ))
        #expect(batchMeta["vid_missing"] == nil)
    }

    // MARK: - WatchHistoryRepository

    @Test("WatchHistoryRepository CRUD, allowReplay toggle, and CHECK source constraints")
    func watchHistoryCRUDAndConstraints() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)

        try await store.upsertWatchHistoryBatch([])
        #expect(try await store.fetchAllWatchHistory().isEmpty)

        // Verify every valid WatchHistorySource case persists and round-trips
        let entries: [WatchHistoryEntry] = [
            WatchHistoryEntry(videoId: "v_local", watchedAt: 100, progressSec: 300, percentWatched: 50, allowReplay: false, source: .local),
            WatchHistoryEntry(videoId: "v_sync", watchedAt: 200, progressSec: 400, percentWatched: 75, allowReplay: false, source: .ytHistorySync),
            WatchHistoryEntry(videoId: "v_takeout", watchedAt: 300, progressSec: 0, percentWatched: 100, allowReplay: false, source: .takeout),
            WatchHistoryEntry(videoId: "v_manual", watchedAt: 400, progressSec: 0, percentWatched: 100, allowReplay: true, source: .manual),
            WatchHistoryEntry(videoId: "v_tvos", watchedAt: 500, progressSec: 900, percentWatched: 95, allowReplay: false, source: .tvos)
        ]
        try await store.upsertWatchHistoryBatch(entries)

        let all = try await store.fetchAllWatchHistory()
        #expect(all.count == 5)
        #expect(all.map(\.videoId) == ["v_tvos", "v_manual", "v_takeout", "v_sync", "v_local"])
        #expect(try await store.fetchWatchHistory(videoId: "v_sync") == entries[1])

        // Toggle allowReplay
        try await store.setAllowReplay(videoId: "v_local", allowReplay: true)
        #expect(try await store.fetchWatchHistory(videoId: "v_local")?.allowReplay == true)
        try await store.setAllowReplay(videoId: "v_local", allowReplay: false)
        #expect(try await store.fetchWatchHistory(videoId: "v_local")?.allowReplay == false)

        // Upsert updates existing row
        let updated = WatchHistoryEntry(videoId: "v_local", watchedAt: 600, progressSec: 890, percentWatched: 99, allowReplay: false, source: .local)
        try await store.upsertWatchHistory(updated)
        #expect(try await store.fetchWatchHistory(videoId: "v_local") == updated)

        // Delete
        try await store.deleteWatchHistory(videoId: "v_takeout")
        #expect(try await store.fetchWatchHistory(videoId: "v_takeout") == nil)
        #expect(try await store.fetchAllWatchHistory().count == 4)

        // SQLite CHECK constraint rejects invalid source
        await #expect(throws: DomainError.self) {
            try await store.executeRawSQL("""
                INSERT INTO watch_history (video_id, watched_at, progress_sec, percent_watched, allow_replay, source)
                VALUES ('v_bad', 700, 10, 20, 0, 'invalid_source');
                """)
        }
    }

    // MARK: - ScheduleRepository

    @Test("ScheduleRepository atomic replaceSlots, replaceAllSlots, overlap queries, dedup, and pruning")
    func scheduleRepositoryOperations() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertChannel(TestFixtures.channel(id: "UC_1"))
        try await store.upsertTheme(TestFixtures.theme(id: "theme-1", channelNumber: 2))
        try await store.upsertTheme(TestFixtures.theme(id: "theme-2", channelNumber: 4))
        try await store.upsertVideos([
            TestFixtures.video(id: "v1", channelId: "UC_1"),
            TestFixtures.video(id: "v2", channelId: "UC_1"),
            TestFixtures.video(id: "v3", channelId: "UC_1"),
            TestFixtures.video(id: "v4", channelId: "UC_1"),
            TestFixtures.video(id: "v5", channelId: "UC_1")
        ])

        try await store.replaceAllSlots(forTheme: "theme-1", with: [
            EPGSlot(themeId: "theme-1", videoId: "v1", startTime: 1000, endTime: 2000, curationScore: 0.70),
            EPGSlot(themeId: "theme-1", videoId: "v2", startTime: 2000, endTime: 3000, curationScore: 0.80),
            EPGSlot(themeId: "theme-1", videoId: "v3", startTime: 3000, endTime: 4000, curationScore: 0.90)
        ])
        try await store.replaceAllSlots(forTheme: "theme-2", with: [
            EPGSlot(themeId: "theme-2", videoId: "v4", startTime: 1500, endTime: 2500, curationScore: 0.85)
        ])

        // replaceSlots fromStartTime=2000 keeps slot [1000, 2000), replaces [2000, 3000) and [3000, 4000)
        try await store.replaceSlots(forTheme: "theme-1", fromStartTime: 2000, with: [
            EPGSlot(themeId: "theme-1", videoId: "v5", startTime: 2000, endTime: 3500, curationScore: 0.95)
        ])

        let t1Slots = try await store.fetchSlots(forTheme: "theme-1", from: 0, to: 10_000)
        #expect(t1Slots.map(\.videoId) == ["v1", "v5"])
        #expect(t1Slots.allSatisfy { $0.slotId != nil })

        // Verify transactional rollback if replacement fails partway (FK error on missing video)
        await #expect(throws: DomainError.self) {
            try await store.replaceSlots(forTheme: "theme-1", fromStartTime: 2000, with: [
                EPGSlot(themeId: "theme-1", videoId: "v2", startTime: 2000, endTime: 2500, curationScore: 0.6),
                EPGSlot(themeId: "theme-1", videoId: "vid_does_not_exist", startTime: 2500, endTime: 3000, curationScore: 0.5)
            ])
        }
        // Original slot v5 must remain intact after failed transaction
        #expect(try await store.fetchSlots(forTheme: "theme-1", from: 0, to: 10_000).map(\.videoId) == ["v1", "v5"])

        // Overlap window check: [1800, 2200) overlaps v1 [1000,2000), v4 [1500,2500), and v5 [2000,3500)
        let windowSlots = try await store.fetchAllSlots(from: 1800, to: 2200)
        #expect(windowSlots.map(\.videoId) == ["v1", "v4", "v5"])

        // Dedup query across themes for [2000, 3000): v1 ends at 2000 (not overlapping), v4 and v5 overlap
        let scheduledIds = try await store.fetchScheduledVideoIds(from: 2000, to: 3000)
        #expect(scheduledIds == ["v4", "v5"])

        // Prune slots that ended at or before 2000 (deletes v1 [1000,2000), keeps v4 [1500,2500) and v5 [2000,3500))
        try await store.deleteSlotsBefore(timestamp: 2000)
        let afterPrune = try await store.fetchAllSlots(from: 0, to: 10_000)
        #expect(afterPrune.map(\.videoId) == ["v4", "v5"])
    }

    // MARK: - SettingsRepository

    @Test("SettingsRepository raw settings and CurationSettings round-trip")
    func settingsRepositoryRoundTrip() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)

        #expect(try await store.fetchSetting(key: "missing") == nil)
        #expect(try await store.fetchCurationSettings() == CurationSettings())

        try await store.saveSetting(key: "custom_flag", valueJSON: "{\"enabled\":true}", updatedAt: 1000)
        let fetched = try #require(try await store.fetchSetting(key: "custom_flag"))
        #expect(fetched.valueJSON == "{\"enabled\":true}")
        #expect(fetched.updatedAt == 1000)

        try await store.saveSetting(key: "custom_flag", valueJSON: "{\"enabled\":false}", updatedAt: 2000)
        let updated = try #require(try await store.fetchSetting(key: "custom_flag"))
        #expect(updated.valueJSON == "{\"enabled\":false}")
        #expect(updated.updatedAt == 2000)

        let customCuration = CurationSettings(
            doNotReplayWatched: false,
            watchedThresholdPct: 25,
            viewPriority: .maximum,
            preferSubscribedRatio: 0.65,
            dynamicCreatorVariety: false,
            recencyWindow: .pastMonth,
            defaultQuality: .hd2160,
            audioNormalizationMode: .lateNightBoost,
            perThemeAudioOverrides: [
                "theme-music": .attenuateOnly,
                "theme-news": .off
            ],
            launchFullScreenOnSelect: true,
            continuousPlay: false,
            channelTuningMode: .startFromBeginning,
            sponsorBlockEnabled: true,
            sponsorBlockCategoryRules: [
                .sponsor: .autoSkip,
                .selfpromo: .promptToSkip,
                .interaction: .off,
                .intro: .seekbarOnly,
                .outro: .autoSkip,
                .preview: .off,
                .musicOfftopic: .promptToSkip,
                .filler: .autoSkip
            ],
            rssPollIntervalSec: 900,
            epgZoomPointsPerMinute: 12.5,
            launchAtLogin: true,
            cloudKitSyncEnabled: false
        )

        try await store.saveCurationSettings(customCuration, updatedAt: 1_765_950_000)

        // Confirm stored under exact key "curation_settings"
        let rawRow = try #require(try await store.fetchSetting(key: "curation_settings"))
        #expect(rawRow.updatedAt == 1_765_950_000)
        #expect(!rawRow.valueJSON.isEmpty)

        let roundTripped = try await store.fetchCurationSettings()
        #expect(roundTripped == customCuration)
    }

    // MARK: - QuotaRepository

    @Test("QuotaRepository daily ledger accounting and discovery cache round-trip")
    func quotaLedgerAndDiscoveryCache() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)

        let initial = try await store.fetchQuotaStatus(dateKey: "2026-12-16")
        #expect(initial.totalUnitsUsed == 0)
        #expect(initial.searchUnitsUsed == 0)
        #expect(initial.maxDailyUnits == ConfigConstants.maxDailyTotalQuotaUnits)
        #expect(initial.maxDailySearchUnits == ConfigConstants.maxDailySearchQuotaUnits)

        // Non-search call (e.g. subscriptions.list / videos.list)
        let afterMetadata = try await store.recordQuotaUsage(dateKey: "2026-12-16", units: 6, isSearch: false)
        #expect(afterMetadata.totalUnitsUsed == 6)
        #expect(afterMetadata.searchUnitsUsed == 0)

        // Search call increments both total and search counters
        let afterSearch = try await store.recordQuotaUsage(dateKey: "2026-12-16", units: 100, isSearch: true)
        #expect(afterSearch.totalUnitsUsed == 106)
        #expect(afterSearch.searchUnitsUsed == 100)
        #expect(afterSearch.remainingTotalUnits == ConfigConstants.maxDailyTotalQuotaUnits - 106)
        #expect(afterSearch.remainingSearchUnits == ConfigConstants.maxDailySearchQuotaUnits - 100)

        // Separate day is independent
        let nextDay = try await store.fetchQuotaStatus(dateKey: "2026-12-17")
        #expect(nextDay.totalUnitsUsed == 0)
        #expect(nextDay.searchUnitsUsed == 0)

        // Negative units rejected
        await #expect(throws: DomainError.self) {
            _ = try await store.recordQuotaUsage(dateKey: "2026-12-16", units: -1, isSearch: false)
        }

        // Discovery cache CRUD
        #expect(try await store.fetchDiscoveryCache(queryKey: "missing") == nil)

        let cacheEntry = DiscoveryCacheEntry(
            queryKey: "theme-tech::apple silicon",
            themeId: "theme-tech",
            videoIds: ["vid_a", "vid_b", "vid_c"],
            cachedAt: 1_765_900_000
        )
        try await store.saveDiscoveryCache(cacheEntry)
        #expect(try await store.fetchDiscoveryCache(queryKey: "theme-tech::apple silicon") == cacheEntry)

        let refreshedEntry = DiscoveryCacheEntry(
            queryKey: "theme-tech::apple silicon",
            themeId: "theme-tech",
            videoIds: ["vid_d"],
            cachedAt: 1_766_072_800
        )
        try await store.saveDiscoveryCache(refreshedEntry)
        #expect(try await store.fetchDiscoveryCache(queryKey: "theme-tech::apple silicon") == refreshedEntry)
    }

    // MARK: - Backup Round-Trip

    @Test("backupDatabase(to:) copies WAL file-backed database cleanly and isolates snapshot from later writes")
    func backupDatabaseRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TubeGuideBackupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("source.sqlite")
        let backupURL = tempDir.appendingPathComponent("backups/tubeguide-backup.sqlite")

        let source = try SQLiteDatabaseStore(url: sourceURL)
        #expect(try await source.journalMode().lowercased() == "wal")

        let channel = TestFixtures.channel(id: "UC_BK", title: "Backup Creator")
        let theme = TestFixtures.theme(id: "theme-bk", channelNumber: 5, name: "Backup Theme", discoveryQueries: ["swift 6"])
        let video = TestFixtures.video(id: "vid_bk", channelId: "UC_BK", title: "Backup Video", tags: ["sqlite", "wal"])
        let segment = SponsorSegment(segmentUUID: "seg-bk", videoId: "vid_bk", category: .sponsor, startSec: 12, endSec: 48, votes: 15)
        let history = WatchHistoryEntry(videoId: "vid_bk", watchedAt: 1_765_900_000, progressSec: 120, percentWatched: 20, allowReplay: true, source: .local)
        let slot = EPGSlot(themeId: "theme-bk", videoId: "vid_bk", startTime: 5000, endTime: 5900, curationScore: 0.91)
        let curation = CurationSettings(viewPriority: .low, audioNormalizationMode: .attenuateOnly)
        let cache = DiscoveryCacheEntry(queryKey: "q1", themeId: "theme-bk", videoIds: ["vid_bk"], cachedAt: 1_765_900_000)

        try await source.upsertChannel(channel)
        try await source.upsertTheme(theme)
        try await source.assignChannel("UC_BK", toTheme: "theme-bk")
        try await source.upsertVideo(video)
        try await source.replaceSegments(forVideo: "vid_bk", segments: [segment])
        try await source.recordSponsorStat(SponsorBlockStat(videoId: "vid_bk", segmentUUID: "seg-bk", category: .sponsor, savedSec: 36.0, skippedAt: 1_765_900_050))
        try await source.upsertWatchHistory(history)
        try await source.replaceAllSlots(forTheme: "theme-bk", with: [slot])
        try await source.saveCurationSettings(curation, updatedAt: 1_765_900_100)
        _ = try await source.recordQuotaUsage(dateKey: "2026-12-16", units: 200, isSearch: true)
        try await source.saveDiscoveryCache(cache)

        // Attempting to back up onto the active source path must fail
        await #expect(throws: DomainError.self) {
            try await source.backupDatabase(to: sourceURL)
        }

        // Execute backup while WAL transactions exist
        try await source.backupDatabase(to: backupURL)
        #expect(FileManager.default.fileExists(atPath: backupURL.path))

        // Mutate source AFTER backup to confirm snapshot isolation
        try await source.upsertChannel(TestFixtures.channel(id: "UC_POST_BACKUP", title: "Post Backup"))
        try await source.setChannelBlocked(channelId: "UC_BK", isBlocked: true)

        // Open backup in a fresh store and verify full round-trip fidelity
        let restored = try SQLiteDatabaseStore(url: backupURL)
        #expect(try await restored.fetchChannel(id: "UC_BK") == channel)
        #expect(try await restored.fetchChannel(id: "UC_POST_BACKUP") == nil)
        #expect(try await restored.fetchTheme(id: "theme-bk") == theme)
        #expect(try await restored.fetchChannelIds(forTheme: "theme-bk") == ["UC_BK"])
        #expect(try await restored.fetchVideo(id: "vid_bk") == video)
        #expect(try await restored.fetchSegments(forVideo: "vid_bk") == [segment])
        #expect(abs((try await restored.totalTimeSavedSeconds()) - 36.0) < 0.0001)
        #expect(try await restored.fetchWatchHistory(videoId: "vid_bk") == history)
        let restoredSlots = try await restored.fetchSlots(forTheme: "theme-bk", from: 0, to: 10_000)
        #expect(restoredSlots.count == 1)
        #expect(restoredSlots.first?.videoId == "vid_bk")
        #expect(try await restored.fetchCurationSettings() == curation)
        let restoredQuota = try await restored.fetchQuotaStatus(dateKey: "2026-12-16")
        #expect(restoredQuota.totalUnitsUsed == 200)
        #expect(restoredQuota.searchUnitsUsed == 200)
        #expect(try await restored.fetchDiscoveryCache(queryKey: "q1") == cache)

        // Backing up again over an existing backup file overwrites cleanly
        try await source.backupDatabase(to: backupURL)
        let secondRestore = try SQLiteDatabaseStore(url: backupURL)
        #expect(try await secondRestore.fetchChannel(id: "UC_POST_BACKUP")?.title == "Post Backup")
        #expect(try await secondRestore.fetchChannel(id: "UC_BK")?.isBlocked == true)
    }

    @Test("backupDatabase(to:) also works from an in-memory store")
    func backupFromInMemoryStore() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TubeGuideMemBackupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let memStore = try SQLiteDatabaseStore(inMemory: true)
        let ch = TestFixtures.channel(id: "UC_MEM", title: "Memory Creator")
        try await memStore.upsertChannel(ch)

        let backupURL = tempDir.appendingPathComponent("from-memory.sqlite")
        try await memStore.backupDatabase(to: backupURL)

        let diskStore = try SQLiteDatabaseStore(url: backupURL)
        #expect(try await diskStore.fetchChannel(id: "UC_MEM") == ch)
    }

    @Test("backupDatabase(to:) blocks symlink and APFS case aliases to the live DB without unlinking live files")
    func backupRejectsSymlinkAndCaseVariantAliases() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TubeGuideBackupAliasTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceDir = tempDir.appendingPathComponent("live", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("tubeguide.sqlite", isDirectory: false)

        let source = try SQLiteDatabaseStore(url: sourceURL)
        let channel = TestFixtures.channel(id: "UC_LIVE", title: "Live Creator")
        try await source.upsertChannel(channel)

        // 1. Direct file symlink pointing to live DB must be rejected.
        let fileSymlinkURL = tempDir.appendingPathComponent("alias.sqlite", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: fileSymlinkURL, withDestinationURL: sourceURL)
        await #expect(throws: DomainError.self) {
            try await source.backupDatabase(to: fileSymlinkURL)
        }

        // 2. Symlinked parent directory pointing to live DB's directory must be rejected.
        let dirSymlinkURL = tempDir.appendingPathComponent("live-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: dirSymlinkURL, withDestinationURL: sourceDir)
        let viaDirSymlink = dirSymlinkURL.appendingPathComponent("tubeguide.sqlite", isDirectory: false)
        await #expect(throws: DomainError.self) {
            try await source.backupDatabase(to: viaDirSymlink)
        }

        // 3. Case-variant alias on case-insensitive APFS must be rejected via device/inode comparison.
        let caseVariantURL = sourceDir.appendingPathComponent("TUBEGUIDE.SQLITE", isDirectory: false)
        var liveStat = stat()
        var variantStat = stat()
        if stat(sourceURL.path, &liveStat) == 0,
           stat(caseVariantURL.path, &variantStat) == 0,
           liveStat.st_dev == variantStat.st_dev,
           liveStat.st_ino == variantStat.st_ino
        {
            await #expect(throws: DomainError.self) {
                try await source.backupDatabase(to: caseVariantURL)
            }
        }

        // Live database and its contents must remain completely intact.
        #expect(FileManager.default.fileExists(atPath: sourceURL.path))
        #expect(try await source.fetchChannel(id: "UC_LIVE") == channel)
    }

    @Test("backupDatabase(to:) preserves an existing backup on failure, cleans temp siblings, and respects cancellation")
    func backupPreservesExistingBackupOnFailureAndSupportsCancellation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TubeGuideBackupAtomicTests-\(UUID().uuidString)", isDirectory: true)
        let backupDir = tempDir.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        defer {
            _ = Darwin.chmod(backupDir.path, mode_t(0o700))
            try? FileManager.default.removeItem(at: tempDir)
        }

        let sourceURL = tempDir.appendingPathComponent("source.sqlite", isDirectory: false)
        let backupURL = backupDir.appendingPathComponent("existing-backup.sqlite", isDirectory: false)

        let source = try SQLiteDatabaseStore(url: sourceURL)
        let originalChannel = TestFixtures.channel(id: "UC_ORIGINAL", title: "Original Backup Creator")
        try await source.upsertChannel(originalChannel)
        try await source.backupDatabase(to: backupURL)

        // Mutate live DB, then make backup directory read-only so creating the sibling temp file fails.
        try await source.upsertChannel(TestFixtures.channel(id: "UC_NEW", title: "Should Not Corrupt Old Backup"))
        #expect(Darwin.chmod(backupDir.path, mode_t(0o500)) == 0)

        await #expect(throws: DomainError.self) {
            try await source.backupDatabase(to: backupURL)
        }

        // Restore directory permissions and verify the prior valid backup was NOT destroyed.
        #expect(Darwin.chmod(backupDir.path, mode_t(0o700)) == 0)
        let preserved = try SQLiteDatabaseStore(url: backupURL)
        #expect(try await preserved.fetchChannel(id: "UC_ORIGINAL") == originalChannel)
        #expect(try await preserved.fetchChannel(id: "UC_NEW") == nil)

        // Verify cancelled tasks abort cleanly without creating or corrupting destination.
        let cancelledDest = backupDir.appendingPathComponent("cancelled-backup.sqlite", isDirectory: false)
        let cancelledTask = Task {
            try? await Task.sleep(for: .milliseconds(10))
            try await source.backupDatabase(to: cancelledDest, busyTimeoutSec: 0.2, maxBusyRetries: 5)
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancelledTask.value
        }
        #expect(!FileManager.default.fileExists(atPath: cancelledDest.path))

        // Verify no stray temporary sibling files remain in backupDir.
        let remainingEntries = try FileManager.default.contentsOfDirectory(atPath: backupDir.path)
        #expect(remainingEntries.allSatisfy { !$0.hasPrefix(".tubeguide-backup-") })
    }
}
