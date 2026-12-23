import Foundation
import Testing
import TubeGuideDomain
import TubeGuideTestSupport
@testable import TubeGuidePersistence

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("TubeGuidePersistenceTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("SQLiteDatabaseStore Schema, Pragmas & Cascades")
struct SQLiteSchemaAndCascadeTests {
    @Test("Default macOS database URL points to Application Support")
    func defaultDatabaseURLPath() {
        let url = SQLiteDatabaseStore.defaultDatabaseURL()
        #expect(url.lastPathComponent == "tubeguide.sqlite")
        #expect(url.deletingLastPathComponent().lastPathComponent == "TubeGuide")
        #expect(url.path.contains("Application Support"))
    }

    @Test("File-backed database creates parent directories, enables WAL and foreign keys, and migrates idempotently")
    func fileBackedInitPragmasAndReopen() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir
            .appendingPathComponent("nested/subdir", isDirectory: true)
            .appendingPathComponent("test.sqlite")

        let store = try SQLiteDatabaseStore(url: dbURL)
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        #expect(try await store.journalMode().lowercased() == "wal")
        #expect(try await store.foreignKeysEnabled() == true)
        #expect(DatabaseMigrator.latestVersion == 10)
        #expect(try await store.schemaVersion() == DatabaseMigrator.latestVersion)

        // Verify all 21 tables exist
        let expectedTables = [
            "channels",
            "themes",
            "theme_channels",
            "theme_excluded_channels",
            "theme_keyword_rules",
            "videos",
            "sponsor_segments",
            "sponsor_fetch_metadata",
            "watch_history",
            "epg_schedule",
            "sponsorblock_stats",
            "settings",
            "api_quota_ledger",
            "discovery_cache",
            "sync_dirty_timestamps",
            "feed_signals",
            "smart_theme_assignments",
            "video_interactions",
            "gemini_routing_cache",
            "gemini_usage_ledger",
            "gemini_story_pairs"
        ]
        for table in expectedTables {
            let found = try await store.queryScalarString(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name = '\(table)';"
            )
            #expect(found == table, "Expected table '\(table)' to exist")
        }

        // Verify required active performance indexes exist (redundant indexes pruned in v5 & v9)
        let expectedIndexes = [
            "idx_sponsor_segments_video_id",
            "idx_watch_history_watched_at",
            "idx_videos_channel_flags",
            "idx_videos_discovery_theme_id",
            "idx_videos_published_at_id",
            "idx_videos_candidates_published",
            "idx_epg_schedule_theme_end",
            "idx_epg_schedule_end_time",
            "idx_epg_schedule_start_end",
            "idx_sponsorblock_stats_skipped_at",
            "idx_channels_blocked",
            "idx_channels_subscribed",
            "idx_sponsor_fetch_metadata_fetched_at",
            "idx_feed_signals_source_seen",
            "idx_feed_signals_seen_at",
            "idx_smart_theme_assignments_theme",
            "idx_smart_theme_assignments_assigned_at",
            "idx_video_interactions_recorded_at",
            "idx_theme_channels_channel_id",
            "idx_gemini_routing_cache_theme_hash",
            "idx_gemini_routing_cache_evaluated_at",
            "idx_gemini_routing_cache_auth",
            "idx_gemini_story_pairs_model_eval"
        ]
        for idx in expectedIndexes {
            let found = try await store.queryScalarString(
                "SELECT name FROM sqlite_master WHERE type = 'index' AND name = '\(idx)';"
            )
            #expect(found == idx, "Expected index '\(idx)' to exist")
        }
        for prunedIdx in ["idx_videos_channel_id", "idx_watch_history_source_pct", "idx_video_interactions_channel"] {
            let found = try await store.queryScalarString(
                "SELECT name FROM sqlite_master WHERE type = 'index' AND name = '\(prunedIdx)';"
            )
            #expect(found == nil, "Expected redundant index '\(prunedIdx)' to be pruned")
        }

        // Seed a channel and verify reopening is idempotent and preserves data
        let channel = TestFixtures.channel(id: "UC_REOPEN", title: "Persistent Creator")
        try await store.upsertChannel(channel)

        let reopened = try SQLiteDatabaseStore(url: dbURL)
        #expect(try await reopened.journalMode().lowercased() == "wal")
        #expect(try await reopened.foreignKeysEnabled() == true)
        #expect(try await reopened.schemaVersion() == DatabaseMigrator.latestVersion)
        let fetched = try await reopened.fetchChannel(id: "UC_REOPEN")
        #expect(fetched == channel)
    }

    @Test("Deleting a theme cascades theme_channels, theme_excluded_channels, theme_keyword_rules, epg_schedule and nulls videos.discovery_theme_id")
    func themeDeletionCascades() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        #expect(try await store.foreignKeysEnabled() == true)

        let ch1 = TestFixtures.channel(id: "UC_1", title: "Creator One")
        let ch2 = TestFixtures.channel(id: "UC_2", title: "Creator Two")
        try await store.upsertChannels([ch1, ch2])

        let themeA = TestFixtures.theme(id: "theme-a", channelNumber: 2, name: "Tech")
        let themeB = TestFixtures.theme(id: "theme-b", channelNumber: 4, name: "Science")
        try await store.upsertTheme(themeA)
        try await store.upsertTheme(themeB)

        try await store.assignChannel("UC_1", toTheme: "theme-a")
        try await store.assignChannel("UC_1", toTheme: "theme-b")
        try await store.excludeChannel("UC_2", fromTheme: "theme-a", excludedAt: 1_700_000_000)
        try await store.excludeChannel("UC_2", fromTheme: "theme-b", excludedAt: 1_700_000_000)
        _ = try await store.addKeywordRule(ThemeKeywordRule(themeId: "theme-a", ruleType: .include, pattern: "swift"))
        _ = try await store.addKeywordRule(ThemeKeywordRule(themeId: "theme-b", ruleType: .exclude, pattern: "clickbait"))

        let video = TestFixtures.video(
            id: "vid_disc_1",
            channelId: "UC_1",
            title: "Discovery Video",
            discoveryThemeId: "theme-a"
        )
        try await store.upsertVideo(video)

        let slotA = EPGSlot(themeId: "theme-a", videoId: "vid_disc_1", startTime: 1000, endTime: 1900, curationScore: 0.85)
        let slotB = EPGSlot(themeId: "theme-b", videoId: "vid_disc_1", startTime: 1000, endTime: 1900, curationScore: 0.75)
        try await store.replaceAllSlots(forTheme: "theme-a", with: [slotA])
        try await store.replaceAllSlots(forTheme: "theme-b", with: [slotB])

        // Delete theme-a
        try await store.deleteTheme(themeId: "theme-a")

        #expect(try await store.fetchTheme(id: "theme-a") == nil)
        #expect(try await store.fetchChannelIds(forTheme: "theme-a").isEmpty)
        #expect(try await store.fetchExcludedChannelIds(forTheme: "theme-a").isEmpty)
        #expect(try await store.fetchKeywordRules(forTheme: "theme-a").isEmpty)
        #expect(try await store.fetchSlots(forTheme: "theme-a", from: 0, to: 5000).isEmpty)

        // Video remains intact, but discovery_theme_id is SET NULL
        let updatedVideo = try #require(try await store.fetchVideo(id: "vid_disc_1"))
        #expect(updatedVideo.discoveryThemeId == nil)

        // theme-b data remains completely untouched
        #expect(try await store.fetchChannelIds(forTheme: "theme-b") == ["UC_1"])
        #expect(try await store.fetchExcludedChannelIds(forTheme: "theme-b") == ["UC_2"])
        #expect(try await store.fetchKeywordRules(forTheme: "theme-b").count == 1)
        #expect(try await store.fetchSlots(forTheme: "theme-b", from: 0, to: 5000).count == 1)
    }

    @Test("Deleting a video cascades sponsor_segments and epg_schedule")
    func videoDeletionCascadesSponsorSegmentsAndSchedule() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertChannel(TestFixtures.channel(id: "UC_1"))
        try await store.upsertTheme(TestFixtures.theme(id: "theme-1", channelNumber: 2))
        try await store.upsertVideos([
            TestFixtures.video(id: "vid_1", channelId: "UC_1"),
            TestFixtures.video(id: "vid_2", channelId: "UC_1")
        ])

        try await store.replaceSegments(
            forVideo: "vid_1",
            segments: [
                SponsorSegment(segmentUUID: "seg-1", videoId: "vid_1", category: .sponsor, actionType: .skip, startSec: 10, endSec: 45, votes: 12),
                SponsorSegment(segmentUUID: "seg-2", videoId: "vid_1", category: .outro, actionType: .skip, startSec: 850, endSec: 900, votes: 4)
            ],
            fetchedAt: 1_765_900_000,
            queriedAllCategories: true
        )
        try await store.replaceSegments(
            forVideo: "vid_2",
            segments: [
                SponsorSegment(segmentUUID: "seg-3", videoId: "vid_2", category: .intro, actionType: .skip, startSec: 0, endSec: 15, votes: 3)
            ],
            fetchedAt: 1_765_900_000,
            queriedAllCategories: true
        )
        try await store.replaceAllSlots(forTheme: "theme-1", with: [
            EPGSlot(themeId: "theme-1", videoId: "vid_1", startTime: 1000, endTime: 1900, curationScore: 0.9),
            EPGSlot(themeId: "theme-1", videoId: "vid_2", startTime: 1900, endTime: 2800, curationScore: 0.8)
        ])

        // Delete vid_1 directly and verify ON DELETE CASCADE on sponsor_segments, sponsor_fetch_metadata, and epg_schedule
        try await store.executeRawSQL("DELETE FROM videos WHERE video_id = 'vid_1';")

        #expect(try await store.fetchVideo(id: "vid_1") == nil)
        #expect(try await store.fetchSegments(forVideo: "vid_1").isEmpty)
        #expect(try await store.fetchSponsorFetchMetadata(forVideo: "vid_1") == nil)
        #expect(try await store.fetchSegments(forVideo: "vid_2").count == 1)
        #expect(try await store.fetchSponsorFetchMetadata(forVideo: "vid_2")?.segmentCount == 1)

        let remainingSlots = try await store.fetchSlots(forTheme: "theme-1", from: 0, to: 5000)
        #expect(remainingSlots.count == 1)
        #expect(remainingSlots.first?.videoId == "vid_2")
    }

    @Test("Upserting parent rows updates in place without triggering ON DELETE CASCADE")
    func upsertInPlaceDoesNotCascadeDeleteChildren() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let ch = TestFixtures.channel(id: "UC_PARENT", title: "Original Name")
        let theme = TestFixtures.theme(id: "theme-parent", channelNumber: 3, name: "Original Theme")
        let video = TestFixtures.video(id: "vid_parent", channelId: "UC_PARENT", title: "Original Video", discoveryThemeId: "theme-parent")

        try await store.upsertChannel(ch)
        try await store.upsertTheme(theme)
        try await store.assignChannel("UC_PARENT", toTheme: "theme-parent")
        try await store.upsertVideo(video)
        try await store.replaceSegments(forVideo: "vid_parent", segments: [
            SponsorSegment(segmentUUID: "seg-keep", videoId: "vid_parent", category: .sponsor, startSec: 30, endSec: 60)
        ])
        try await store.replaceAllSlots(forTheme: "theme-parent", with: [
            EPGSlot(themeId: "theme-parent", videoId: "vid_parent", startTime: 2000, endTime: 2900, curationScore: 0.7)
        ])

        // Update all three parent records via upsert
        var updatedCh = ch
        updatedCh.title = "Renamed Creator"
        try await store.upsertChannel(updatedCh)

        var updatedTheme = theme
        updatedTheme.name = "Renamed Theme"
        try await store.upsertTheme(updatedTheme)

        var updatedVideo = video
        updatedVideo.title = "Renamed Video"
        try await store.upsertVideo(updatedVideo)

        // All dependent child rows must survive intact
        #expect(try await store.fetchChannelIds(forTheme: "theme-parent") == ["UC_PARENT"])
        #expect(try await store.fetchSegments(forVideo: "vid_parent").map(\.segmentUUID) == ["seg-keep"])
        #expect(try await store.fetchSlots(forTheme: "theme-parent", from: 0, to: 5000).count == 1)
        #expect(try await store.fetchVideo(id: "vid_parent")?.discoveryThemeId == "theme-parent")
    }

    @Test("Foreign key constraints reject orphan inserts")
    func foreignKeyConstraintsEnforced() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)

        // Video for nonexistent channel must fail
        await #expect(throws: DomainError.self) {
            try await store.upsertVideo(TestFixtures.video(id: "vid_orphan", channelId: "UC_MISSING"))
        }

        // Assign nonexistent channel to nonexistent theme must fail
        await #expect(throws: DomainError.self) {
            try await store.assignChannel("UC_MISSING", toTheme: "theme-missing")
        }

        // Keyword rule for nonexistent theme must fail
        await #expect(throws: DomainError.self) {
            _ = try await store.addKeywordRule(ThemeKeywordRule(themeId: "theme-missing", ruleType: .include, pattern: "rust"))
        }
    }

    @Test("Upgrades an existing v1 database to v2 adding missing performance indexes while preserving rows")
    func migratesFromV1ToV2PreservingData() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("upgrade-v1.sqlite", isDirectory: false)

        // Create a schema v1-only database directly via SQLiteConnection.
        do {
            let conn = try SQLiteConnection(path: dbURL.path)
            try conn.execute("PRAGMA journal_mode = WAL;")
            try conn.execute("PRAGMA foreign_keys = ON;")
            let v1 = try #require(DatabaseMigrator.migrations.first(where: { $0.version == 1 }))
            try conn.inTransaction {
                for sql in v1.statements {
                    try conn.execute(sql)
                }
                try conn.execute("PRAGMA user_version = 1;")
                try conn.execute("""
                    INSERT INTO channels (channel_id, title, is_subscribed, is_blocked, median_views)
                    VALUES ('UC_V1', 'Legacy V1 Channel', 1, 0, 12000);
                    """)
            }
        }

        let upgraded = try SQLiteDatabaseStore(url: dbURL)
        #expect(try await upgraded.schemaVersion() == DatabaseMigrator.latestVersion)
        #expect(try await upgraded.fetchChannel(id: "UC_V1")?.title == "Legacy V1 Channel")

        for idx in [
            "idx_videos_channel_flags",
            "idx_epg_schedule_theme_end",
            "idx_channels_blocked",
            "idx_channels_subscribed",
            "idx_sponsor_fetch_metadata_fetched_at",
            "idx_feed_signals_source_seen",
            "idx_feed_signals_seen_at",
            "idx_smart_theme_assignments_theme",
            "idx_smart_theme_assignments_assigned_at",
            "idx_video_interactions_recorded_at",
            "idx_theme_channels_channel_id",
            "idx_gemini_routing_cache_theme_hash",
            "idx_gemini_routing_cache_evaluated_at",
            "idx_gemini_routing_cache_auth",
            "idx_gemini_story_pairs_model_eval"
        ] {
            let found = try await upgraded.queryScalarString(
                "SELECT name FROM sqlite_master WHERE type = 'index' AND name = '\(idx)';"
            )
            #expect(found == idx)
        }
    }

    @Test("SQLiteConnection.inTransaction keeps transactionDepth accurate when COMMIT fails")
    func inTransactionDoesNotDoubleDecrementOnCommitFailure() throws {
        let conn = try SQLiteConnection(path: ":memory:")
        try conn.execute("PRAGMA foreign_keys = ON;")
        try DatabaseMigrator.migrate(conn)

        // Force COMMIT TRANSACTION to fail via deferred foreign key violation:
        // body() succeeds, then COMMIT throws SQLITE_CONSTRAINT_FOREIGNKEY.
        #expect(throws: DomainError.self) {
            try conn.inTransaction {
                try conn.execute("PRAGMA defer_foreign_keys = ON;")
                try conn.execute("""
                    INSERT INTO videos (
                        video_id, channel_id, title, published_at, raw_duration_sec,
                        effective_duration_sec, fetched_at
                    ) VALUES ('vid_bad_fk', 'UC_DOES_NOT_EXIST', 'Broken FK', 1000, 600, 600, 1000);
                    """)
            }
        }

        // Depth must return to 0 (never -1), and subsequent transactions must succeed cleanly.
        #expect(conn.transactionDepth == 0)

        try conn.inTransaction {
            try conn.execute("""
                INSERT INTO channels (channel_id, title, is_subscribed, is_blocked, median_views)
                VALUES ('UC_AFTER_FAIL', 'Recovered Channel', 1, 0, 5000);
                """)
        }
        #expect(conn.transactionDepth == 0)
        #expect(try conn.queryScalarString("SELECT title FROM channels WHERE channel_id = 'UC_AFTER_FAIL';") == "Recovered Channel")

        // Verify nested savepoint rollback preserves outer transaction depth and data.
        try conn.inTransaction {
            #expect(conn.transactionDepth == 1)
            try conn.execute("""
                INSERT INTO channels (channel_id, title, is_subscribed, is_blocked, median_views)
                VALUES ('UC_OUTER', 'Outer Channel', 1, 0, 1000);
                """)

            do {
                try conn.inTransaction {
                    #expect(conn.transactionDepth == 2)
                    try conn.execute("""
                        INSERT INTO channels (channel_id, title, is_subscribed, is_blocked, median_views)
                        VALUES ('UC_INNER_ROLLED_BACK', 'Inner Channel', 1, 0, 1000);
                        """)
                    throw DomainError.invalidInput("Simulated inner failure")
                }
            } catch is DomainError {
                // Expected nested rollback
            }

            #expect(conn.transactionDepth == 1)
        }

        #expect(conn.transactionDepth == 0)
        #expect(try conn.queryScalarString("SELECT title FROM channels WHERE channel_id = 'UC_OUTER';") == "Outer Channel")
        #expect(try conn.queryScalarString("SELECT title FROM channels WHERE channel_id = 'UC_INNER_ROLLED_BACK';") == nil)
    }

    @Test("openWithCorruptionRecovery quarantines corrupt DB + WAL/SHM sidecars and initializes a fresh on-disk DB")
    func corruptionDetectionAndQuarantineRecovery() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("tubeguide.sqlite", isDirectory: false)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal", isDirectory: false)
        let shmURL = URL(fileURLWithPath: dbURL.path + "-shm", isDirectory: false)

        let corruptPayload = Data("this-is-definitely-not-a-valid-sqlite-database-header!".utf8)
        let walPayload = Data("corrupt-wal-bytes".utf8)
        let shmPayload = Data("corrupt-shm-bytes".utf8)
        try corruptPayload.write(to: dbURL)
        try walPayload.write(to: walURL)
        try shmPayload.write(to: shmURL)

        // Direct strict init(url:) detects SQLITE_NOTADB and fails fast without moving files.
        #expect(throws: DomainError.self) {
            _ = try SQLiteDatabaseStore(url: dbURL)
        }
        #expect(FileManager.default.fileExists(atPath: dbURL.path))

        // Recovery opener quarantines corrupt files and creates a clean migrated on-disk DB.
        let fixedDate = Date(timeIntervalSince1970: 1_765_900_000)
        let (recoveredStore, recovery) = try SQLiteDatabaseStore.openWithCorruptionRecovery(
            url: dbURL,
            now: fixedDate
        )

        let info = try #require(recovery)
        #expect(recoveredStore.corruptionRecovery == info)
        #expect(info.originalURL == dbURL)
        #expect(info.quarantinedURL.lastPathComponent.hasPrefix("tubeguide.sqlite.corrupt-"))
        #expect(FileManager.default.fileExists(atPath: info.quarantinedURL.path))
        #expect(try Data(contentsOf: info.quarantinedURL) == corruptPayload)
        #expect(info.quarantinedSidecarURLs.count == 2)
        #expect(info.quarantinedSidecarURLs.contains { $0.path.hasSuffix("-wal") })
        #expect(info.quarantinedSidecarURLs.contains { $0.path.hasSuffix("-shm") })
        for sidecarURL in info.quarantinedSidecarURLs {
            #expect(FileManager.default.fileExists(atPath: sidecarURL.path))
        }

        // Fresh on-disk DB is healthy, in WAL mode, migrated, and persists new writes.
        #expect(try await recoveredStore.journalMode().lowercased() == "wal")
        #expect(try await recoveredStore.schemaVersion() == DatabaseMigrator.latestVersion)
        let savedChannel = TestFixtures.channel(id: "UC_FRESH", title: "Fresh After Recovery")
        try await recoveredStore.upsertChannel(savedChannel)

        // Subsequent openWithCorruptionRecovery on the healthy DB performs no quarantine.
        let (reopenedStore, secondRecovery) = try SQLiteDatabaseStore.openWithCorruptionRecovery(
            url: dbURL,
            now: fixedDate
        )
        #expect(secondRecovery == nil)
        #expect(reopenedStore.corruptionRecovery == nil)
        #expect(try await reopenedStore.fetchChannel(id: "UC_FRESH") == savedChannel)

        // In-memory store remains unaffected.
        let memStore = try SQLiteDatabaseStore(inMemory: true)
        #expect(memStore.corruptionRecovery == nil)
    }

    @Test("DatabaseMigrator rejects downgrades, SQLiteConnection guards read-to-write nesting & NaN bindDouble, and atomic registries recover corrupt JSON")
    func persistencePhase4Hardening() async throws {
        // 1. Future schema downgrade guard
        let conn = try SQLiteConnection(path: ":memory:")
        try conn.execute("PRAGMA user_version = 999;")
        #expect(throws: DomainError.self) {
            try DatabaseMigrator.migrate(conn)
        }

        // 2. Reject starting write inTransaction inside inReadTransaction
        let txConn = try SQLiteConnection(path: ":memory:")
        try DatabaseMigrator.migrate(txConn)
        #expect(throws: DomainError.self) {
            try txConn.inReadTransaction {
                try txConn.inTransaction {
                    try txConn.execute("SELECT 1;")
                }
            }
        }
        #expect(txConn.transactionDepth == 0)

        // 3. bindDouble rejects NaN and Infinity
        let stmt = try txConn.prepare("SELECT ?;")
        #expect(throws: DomainError.self) {
            try stmt.bindDouble(Double.nan, at: 1)
        }
        #expect(throws: DomainError.self) {
            try stmt.bindDouble(Double.infinity, at: 1)
        }

        // 4. Corrupt-JSON self-recovery & concurrent atomic updates in PausedWatchHistoryRegistry & PlaybackResumeStore
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.saveSetting(key: PausedWatchHistoryRegistry.settingKey, valueJSON: "{corrupt!", updatedAt: 100)
        let afterPausedRecover = await PausedWatchHistoryRegistry.add(videoId: "vid_ok", in: store, now: 200)
        #expect(afterPausedRecover == ["vid_ok"])

        try await store.saveSetting(key: PlaybackResumeStore.settingKey, valueJSON: "[corrupt!", updatedAt: 100)
        await PlaybackResumeStore.save(videoId: "vid_res", positionSec: 90, durationSec: 600, now: 200, in: store)
        #expect(await PlaybackResumeStore.positionSeconds(for: "vid_res", in: store) == 90)

        // 5. Corrupt curation_settings JSON quarantines raw payload and self-heals on fetch & atomic update
        try await store.saveSetting(key: "curation_settings", valueJSON: "{broken-json", updatedAt: 300)
        let recovered = try await store.fetchCurationSettings()
        #expect(recovered == CurationSettings())
        let updated = try await store.updateCurationSettings(now: 400) { current in
            var next = current
            next.sponsorBlockEnabled = false
            return next
        }
        #expect(updated.sponsorBlockEnabled == false)
        #expect(try await store.fetchCurationSettings().sponsorBlockEnabled == false)
    }

    @Test("v6 FeedSignalRepository CRUD, Watch Later replacement, pruning, cascades, and purgeAllAccountData")
    func v6FeedSignalsSmartAssignmentsAndInteractions() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_770_000_000

        try await store.upsertChannel(TestFixtures.channel(id: "UC_FEED_1", title: "Feed Creator"))
        try await store.upsertTheme(TestFixtures.theme(id: "theme-tech", channelNumber: 4, name: "Tech"))
        try await store.upsertVideos([
            TestFixtures.video(id: "vid_home_1", channelId: "UC_FEED_1", title: "Home Video"),
            TestFixtures.video(id: "vid_wl_1", channelId: "UC_FEED_1", title: "Watch Later 1"),
            TestFixtures.video(id: "vid_wl_2", channelId: "UC_FEED_1", title: "Watch Later 2")
        ])

        try await store.upsertFeedSignals([
            FeedSignal(videoId: "vid_home_1", source: .homeFeed, rank: 0, seenAt: now),
            FeedSignal(videoId: "vid_home_1", source: .homeTopicChip, rank: 1, topicLabel: "Programming", seenAt: now),
            FeedSignal(videoId: "vid_wl_1", source: .watchLater, rank: 0, seenAt: now - 10_000),
            FeedSignal(videoId: "vid_wl_2", source: .watchLater, rank: 1, seenAt: now - 10_000)
        ])

        let fetchedHome = try await store.fetchFeedSignals(forVideos: ["vid_home_1"])
        #expect(fetchedHome["vid_home_1"]?.count == 2)

        // Watch Later replacement removes vid_wl_1 and keeps vid_wl_2 without touching homeFeed signals.
        try await store.replaceWatchLaterSignals([
            FeedSignal(videoId: "vid_wl_2", source: .watchLater, rank: 0, seenAt: now)
        ])
        let wlIds = try await store.fetchFeedVideoIds(sources: [.watchLater], since: nil)
        #expect(wlIds == ["vid_wl_2"])
        let homeIds = try await store.fetchFeedVideoIds(sources: [.homeFeed], since: nil)
        #expect(homeIds == ["vid_home_1"])

        // Smart theme assignments upsert, fetch, and cascade on theme delete.
        try await store.upsertSmartThemeAssignments([
            SmartThemeAssignment(videoId: "vid_home_1", themeId: "theme-tech", confidence: 0.82, reason: "Topic chip", assignedAt: now)
        ])
        let techAssignments = try await store.fetchSmartThemeAssignments(forTheme: "theme-tech")
        #expect(techAssignments.count == 1)
        #expect(techAssignments[0].videoId == "vid_home_1")

        // Video interactions record and fetch.
        try await store.recordVideoInteractions([
            VideoInteractionSignal(videoId: "vid_home_1", channelId: "UC_FEED_1", kind: .like, recordedAt: now),
            VideoInteractionSignal(videoId: "vid_wl_1", channelId: "UC_FEED_1", kind: .quickSkip, recordedAt: now - 500)
        ])
        let allInteractions = try await store.fetchVideoInteractions(since: now - 1000)
        #expect(allInteractions.count == 2)

        // Pruning old feed signals & smart assignments.
        try await store.upsertFeedSignals([
            FeedSignal(videoId: "vid_wl_1", source: .subscriptionsFeed, rank: 0, seenAt: now - 20 * 86_400)
        ])
        try await store.pruneFeedSignals(olderThan: now - 14 * 86_400)
        let subIds = try await store.fetchFeedVideoIds(sources: [.subscriptionsFeed], since: nil)
        #expect(subIds.isEmpty)

        // Theme deletion cascades smart_theme_assignments.
        try await store.deleteTheme(themeId: "theme-tech")
        #expect(try await store.fetchAllSmartThemeAssignments().isEmpty)

        // Video deletion cascades feed_signals and video_interactions.
        try await store.executeRawSQL("DELETE FROM videos WHERE video_id = 'vid_home_1';")
        #expect(try await store.fetchFeedSignals(forVideos: ["vid_home_1"]).isEmpty)

        // purgeAllAccountData clears remaining rows across all v6 & v7 tables.
        try await store.purgeAllAccountData()
        #expect(try await store.fetchAllFeedSignals(since: nil).isEmpty)
        #expect(try await store.fetchAllSmartThemeAssignments().isEmpty)
        #expect(try await store.fetchVideoInteractions(since: nil).isEmpty)
    }

    @Test("v7 migration preserves v6 rows and supports Gemini cache, usage ledger, topicTags, routingInstructions, and theme-assigned channels")
    func v7MigrationCacheLedgerAndThemeFields() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("upgrade-v6-to-v7.sqlite", isDirectory: false)
        do {
            let conn = try SQLiteConnection(path: dbURL.path)
            try conn.execute("PRAGMA journal_mode = WAL;")
            try conn.execute("PRAGMA foreign_keys = ON;")
            let v1ToV6 = DatabaseMigrator.migrations.filter { $0.version <= 6 }.sorted { $0.version < $1.version }
            try conn.inTransaction {
                for m in v1ToV6 {
                    for sql in m.statements {
                        try conn.execute(sql)
                    }
                    try conn.execute("PRAGMA user_version = \(m.version);")
                }
                try conn.execute("""
                    INSERT INTO channels (channel_id, title, is_subscribed, is_blocked, median_views)
                    VALUES ('UC_V6_UNSUB', 'Theme Unsub Creator', 0, 0, 5000);
                    """)
                try conn.execute("""
                    INSERT INTO themes (theme_id, channel_number, name, color_hex, icon_name, is_active, min_duration_sec, max_duration_sec, allow_shorts, discovery_queries, sort_order)
                    VALUES ('theme-v6', 4, 'Legacy Tech', '#3B82F6', 'cpu', 1, 180, 7200, 0, '[]', 4);
                    """)
                try conn.execute("INSERT INTO theme_channels (theme_id, channel_id) VALUES ('theme-v6', 'UC_V6_UNSUB');")
            }
        }

        let store = try SQLiteDatabaseStore(url: dbURL)
        #expect(try await store.schemaVersion() == DatabaseMigrator.latestVersion)

        let legacyTheme = try #require(try await store.fetchTheme(id: "theme-v6"))
        #expect(legacyTheme.topicTags.isEmpty)
        #expect(legacyTheme.routingInstructions == nil)

        // Verify fetchAllThemeAssignedChannels includes non-subscribed assigned creators.
        let assigned = try await store.fetchAllThemeAssignedChannels()
        #expect(assigned.map(\.channelId) == ["UC_V6_UNSUB"])

        // Round-trip topicTags & routingInstructions.
        var updatedTheme = legacyTheme
        updatedTheme.topicTags = ["#linux", "apple silicon", "#LINUX"]
        updatedTheme.routingInstructions = "Deep engineering breakdowns only."
        try await store.upsertTheme(updatedTheme)
        let reloaded = try #require(try await store.fetchTheme(id: "theme-v6"))
        #expect(reloaded.topicTags == ["#linux", "apple silicon"])
        #expect(reloaded.routingInstructions == "Deep engineering breakdowns only.")

        // Gemini cache positive & negative entries, pruning, and cascade on theme delete.
        let now = 1_760_000_000
        try await store.upsertVideo(TestFixtures.video(id: "vid_gem_1", channelId: "UC_V6_UNSUB", title: "Kernel Dive"))
        try await store.upsertVideo(TestFixtures.video(id: "vid_gem_2", channelId: "UC_V6_UNSUB", title: "Random Vlog"))
        try await store.upsertGeminiRoutingCache([
            GeminiRoutingCacheEntry(
                videoId: "vid_gem_1",
                themeId: "theme-v6",
                themeProfileHash: "hash_a",
                videoContentHash: "vh1",
                model: "gemini-decision-2",
                usedThumbnail: false,
                decision: true,
                probability: 0.93,
                confidence: 0.93,
                qualityScore: 2.8,
                reason: "Gemini matched (93%)",
                evaluatedAt: now
            ),
            GeminiRoutingCacheEntry(
                videoId: "vid_gem_2",
                themeId: "theme-v6",
                themeProfileHash: "hash_a",
                videoContentHash: "vh2",
                model: "gemini-decision-2",
                usedThumbnail: false,
                decision: false,
                probability: 0.11,
                confidence: 0.89,
                qualityScore: 0.6,
                reason: nil,
                evaluatedAt: now - 40 * 86_400
            )
        ])
        #expect(try await store.countGeminiRoutingCacheEntries() == 2)
        let hits = try await store.fetchGeminiRoutingCache(
            videoIds: ["vid_gem_1", "vid_gem_2"],
            themeId: "theme-v6",
            themeProfileHash: "hash_a",
            model: "gemini-decision-2",
            usedThumbnail: false
        )
        #expect(hits.count == 2)
        #expect(hits["vid_gem_1"]?.decision == true)
        #expect(hits["vid_gem_2"]?.decision == false)

        // Prune expired negative entry (> 30d old) while preserving fresh positive entry.
        let pruned = try await store.pruneGeminiRoutingCache(
            positiveCutoffUnix: now - 90 * 86_400,
            negativeCutoffUnix: now - 30 * 86_400,
            maxRows: 100
        )
        #expect(pruned == 1)
        #expect(try await store.countGeminiRoutingCacheEntries() == 1)

        // Usage ledger accumulation including estimated_cost_usd (v8).
        let u1 = try await store.recordGeminiUsage(
            dateKey: "2026-12-23",
            requestDelta: 1,
            candidatesDelta: 12,
            inputTokensDelta: 1500,
            cachedTokensDelta: 0,
            cacheHitsDelta: 4,
            errorsDelta: 0,
            estimatedCostUSDDelta: 0.00015,
            updatedAt: now
        )
        #expect(u1.requestCount == 1)
        #expect(u1.inputTokens == 1500)
        #expect(abs(u1.estimatedCostUSD - 0.00015) < 0.000001)
        let u2 = try await store.recordGeminiUsage(
            dateKey: "2026-12-23",
            requestDelta: 2,
            candidatesDelta: 8,
            inputTokensDelta: 900,
            cachedTokensDelta: 0,
            cacheHitsDelta: 10,
            errorsDelta: 1,
            estimatedCostUSDDelta: 0.00009,
            updatedAt: now + 60
        )
        #expect(u2.requestCount == 3)
        #expect(u2.candidatesEvaluated == 20)
        #expect(u2.inputTokens == 2400)
        #expect(u2.cacheHits == 14)
        #expect(u2.errorsCount == 1)
        #expect(abs(u2.estimatedCostUSD - 0.00024) < 0.000001)

        // Video language_code persistence & COALESCE preservation when RSS/web upsert omits language_code (v8).
        var langVideo = TestFixtures.video(id: "vid_gem_1", channelId: "UC_V6_UNSUB", title: "Localized Test", publishedAt: now)
        langVideo.languageCode = "en-US"
        try await store.upsertVideo(langVideo)
        #expect(try await store.fetchVideo(id: "vid_gem_1")?.languageCode == "en")
        langVideo.languageCode = nil
        try await store.upsertVideo(langVideo)
        #expect(try await store.fetchVideo(id: "vid_gem_1")?.languageCode == "en")

        // SmartThemeAssignment preserves routing_source/model_name/model_confidence & source-scoped delete.
        try await store.upsertSmartThemeAssignments([
            SmartThemeAssignment(videoId: "vid_gem_1", themeId: "theme-v6", confidence: 0.93, reason: "Gemini", assignedAt: now, source: .geminiDecisions, modelName: "gemini-decision-2", modelConfidence: 0.93),
            SmartThemeAssignment(videoId: "vid_gem_2", themeId: "theme-v6", confidence: 0.55, reason: "Local", assignedAt: now, source: .localHeuristic)
        ])
        try await store.deleteSmartThemeAssignments(forTheme: "theme-v6", source: .localHeuristic)
        let remaining = try await store.fetchSmartThemeAssignments(forTheme: "theme-v6")
        #expect(remaining.count == 1)
        #expect(remaining[0].source == .geminiDecisions)
        #expect(remaining[0].modelName == "gemini-decision-2")

        // Theme deletion cascades gemini_routing_cache.
        try await store.deleteTheme(themeId: "theme-v6")
        #expect(try await store.countGeminiRoutingCacheEntries() == 0)

        try await store.purgeAllAccountData()
        #expect(try await store.fetchGeminiDailyUsage(dateKey: "2026-12-23").requestCount == 0)
    }

    @Test("v7 -> v8 -> v9 migration backfills Gemini cost ledger and fetchGeminiSyntheticFlaggedVideoIds uses latest non-null row per video")
    func v9CostBackfillAndLatestAuthenticityRowWins() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("upgrade-v7-to-v9.sqlite", isDirectory: false)
        let now = 1_760_000_000

        // Seed a v7 database with pre-existing input_tokens (before estimated_cost_usd existed).
        do {
            let conn = try SQLiteConnection(path: dbURL.path)
            try conn.execute("PRAGMA journal_mode = WAL;")
            try conn.execute("PRAGMA foreign_keys = ON;")
            for migration in DatabaseMigrator.migrations where migration.version <= 7 {
                try conn.inTransaction {
                    for sql in migration.statements {
                        try conn.execute(sql)
                    }
                    try conn.execute("PRAGMA user_version = \(migration.version);")
                }
            }
            try conn.inTransaction {
                try conn.execute("""
                    INSERT INTO gemini_usage_ledger (
                        date_key, request_count, candidates_evaluated, input_tokens,
                        cached_tokens, cache_hits, errors_count, updated_at
                    ) VALUES ('2026-12-20', 4, 40, 500000, 0, 12, 0, \(now));
                    """)
            }
        }

        // Open with latest migrator -> v8 + v9 run and backfill estimated_cost_usd ($0.05 for 500k tokens).
        let store = try SQLiteDatabaseStore(url: dbURL)
        #expect(try await store.schemaVersion() == DatabaseMigrator.latestVersion)
        let backfilled = try await store.fetchGeminiDailyUsage(dateKey: "2026-12-20")
        #expect(backfilled.inputTokens == 500_000)
        #expect(abs(backfilled.estimatedCostUSD - 0.05) < 0.000001)

        // Verify fetchGeminiSyntheticFlaggedVideoIds inspects only the LATEST non-null authenticity_prob per video.
        try await store.upsertChannel(TestFixtures.channel(id: "UC_AUTH", title: "Crime Channel", isSubscribed: false))
        try await store.upsertTheme(TestFixtures.theme(id: "t-a", channelNumber: 2, name: "Theme A"))
        try await store.upsertTheme(TestFixtures.theme(id: "t-b", channelNumber: 4, name: "Theme B"))
        try await store.upsertVideos([
            TestFixtures.video(id: "v_healed", channelId: "UC_AUTH", title: "Healed Video", publishedAt: now - 3600),
            TestFixtures.video(id: "v_fake", channelId: "UC_AUTH", title: "Fake Story", publishedAt: now - 3600),
            TestFixtures.video(id: "v_expired", channelId: "UC_AUTH", title: "Old Flag", publishedAt: now - 3600)
        ])

        try await store.upsertGeminiRoutingCache([
            // Stale low authenticity on t-a, superseded by newer high authenticity on t-b -> NOT flagged!
            GeminiRoutingCacheEntry(
                videoId: "v_healed", themeId: "t-a", themeProfileHash: "h1", model: "gemini-decision-2",
                decision: true, probability: 0.80, confidence: 0.80, qualityScore: 2.0, authenticityProbability: 0.12,
                evaluatedAt: now - 3600
            ),
            GeminiRoutingCacheEntry(
                videoId: "v_healed", themeId: "t-b", themeProfileHash: "h2", model: "gemini-decision-2",
                decision: true, probability: 0.85, confidence: 0.85, qualityScore: 2.5, authenticityProbability: 0.91,
                evaluatedAt: now - 60
            ),
            // Latest row is genuinely synthetic -> flagged!
            GeminiRoutingCacheEntry(
                videoId: "v_fake", themeId: "t-a", themeProfileHash: "h1", model: "gemini-decision-2",
                decision: false, probability: 0.75, confidence: 0.75, qualityScore: 0.5, authenticityProbability: 0.18,
                evaluatedAt: now - 120
            ),
            // Expired TTL row -> NOT flagged!
            GeminiRoutingCacheEntry(
                videoId: "v_expired", themeId: "t-a", themeProfileHash: "h1", model: "gemini-decision-2",
                decision: false, probability: 0.70, confidence: 0.70, qualityScore: 0.5, authenticityProbability: 0.10,
                evaluatedAt: now - (40 * 86_400)
            )
        ])

        let flagged = try await store.fetchGeminiSyntheticFlaggedVideoIds(
            belowAuthenticityProb: 0.30,
            model: "gemini-decision-2",
            since: now - (30 * 86_400)
        )
        #expect(flagged == ["v_fake"])
    }

    @Test("v9 -> v10 migration adds is_recorded_livestream, preserves flag across RSS upserts, and deletes targeted video interactions")
    func v9ToV10RecordedLivestreamAndDeleteInteraction() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("upgrade-v9-to-v10.sqlite", isDirectory: false)
        let now = 1_765_000_000

        // Seed a v9 database with a pre-existing video row.
        do {
            let conn = try SQLiteConnection(path: dbURL.path)
            try conn.execute("PRAGMA journal_mode = WAL;")
            try conn.execute("PRAGMA foreign_keys = ON;")
            for migration in DatabaseMigrator.migrations where migration.version <= 9 {
                try conn.inTransaction {
                    for sql in migration.statements {
                        try conn.execute(sql)
                    }
                    try conn.execute("PRAGMA user_version = \(migration.version);")
                }
            }
            try conn.inTransaction {
                try conn.execute("""
                    INSERT INTO channels (channel_id, title, is_subscribed, is_blocked, median_views)
                    VALUES ('UC_V9_CH', 'Legacy Channel', 1, 0, 10000);
                    """)
                try conn.execute("""
                    INSERT INTO videos (
                        video_id, channel_id, title, description, published_at,
                        raw_duration_sec, effective_duration_sec, view_count, like_count,
                        thumbnail_url, tags_json, category_id, is_short, is_live_or_upcoming,
                        is_unavailable, is_dismissed, fetched_at
                    ) VALUES (
                        'vid_legacy_v9', 'UC_V9_CH', 'Legacy Upload', '', \(now - 3600),
                        900, 900, 12000, 500, '', '[]', '28', 0, 0, 0, 0, \(now)
                    );
                    """)
            }
        }

        let store = try SQLiteDatabaseStore(url: dbURL)
        #expect(try await store.schemaVersion() == 10)

        let legacy = try #require(try await store.fetchVideo(id: "vid_legacy_v9"))
        #expect(legacy.isRecordedLivestream == false)

        // Persist a recorded livestream flag and verify a later upsert with false (e.g. RSS) preserves true.
        var vod = TestFixtures.video(
            id: "vid_vod_v10",
            channelId: "UC_V9_CH",
            title: "Long Broadcast",
            publishedAt: now - 1800,
            isRecordedLivestream: true
        )
        try await store.upsertVideo(vod)
        #expect((try await store.fetchVideo(id: "vid_vod_v10"))?.isRecordedLivestream == true)

        vod.isRecordedLivestream = false
        try await store.upsertVideo(vod)
        #expect((try await store.fetchVideo(id: "vid_vod_v10"))?.isRecordedLivestream == true)

        // Record .like and .showLess interactions for the same video, then delete only .showLess.
        try await store.recordVideoInteraction(
            VideoInteractionSignal(videoId: "vid_legacy_v9", channelId: "UC_V9_CH", kind: .like, recordedAt: now - 10)
        )
        try await store.recordVideoInteraction(
            VideoInteractionSignal(videoId: "vid_legacy_v9", channelId: "UC_V9_CH", kind: .showLess, recordedAt: now)
        )
        try await store.deleteVideoInteraction(videoId: "vid_legacy_v9", kind: .showLess)

        let remaining = try await store.fetchVideoInteractions(since: nil)
        #expect(remaining.count == 1)
        #expect(remaining.first?.kind == .like)
    }
}
