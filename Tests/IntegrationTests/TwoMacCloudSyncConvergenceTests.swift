import Foundation
import Testing
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSponsorBlock
import TubeGuideTestSupport

@Suite("Workflow 5: Two-Mac Private CloudKit Sync Convergence E2E")
struct TwoMacCloudSyncConvergenceTests {
    private static let baseNow = 1_797_422_400

    private struct NormalizedSlot: Equatable {
        let themeId: String
        let videoId: String
        let startTime: Int
        let endTime: Int
        let curationScoreRounded: Int64

        init(_ slot: EPGSlot) {
            self.themeId = slot.themeId
            self.videoId = slot.videoId
            self.startTime = slot.startTime
            self.endTime = slot.endTime
            self.curationScoreRounded = Int64((slot.curationScore * 1_000_000.0).rounded())
        }
    }

    private static func makeSharedCatalog(now: Int) -> (channels: [Channel], videos: [Video]) {
        let channels: [Channel] = [
            TestFixtures.channel(id: "UC_SYNC_01", title: "Alpha Tech", isSubscribed: true, medianViews: 120_000),
            TestFixtures.channel(id: "UC_SYNC_02", title: "Beta Hardware", isSubscribed: true, medianViews: 110_000),
            TestFixtures.channel(id: "UC_SYNC_03", title: "Gamma Compilers", isSubscribed: true, medianViews: 100_000),
            TestFixtures.channel(id: "UC_SYNC_04", title: "Delta Docs", isSubscribed: true, medianViews: 140_000),
            TestFixtures.channel(id: "UC_SYNC_05", title: "Epsilon History", isSubscribed: true, medianViews: 130_000),
            TestFixtures.channel(id: "UC_SYNC_06", title: "Zeta Earth", isSubscribed: true, medianViews: 125_000),
            TestFixtures.channel(id: "UC_SYNC_BLOCKED", title: "Globally Blocked Creator", isSubscribed: true, medianViews: 300_000),
            TestFixtures.channel(id: "UC_SYNC_EXCLUDED", title: "Theme Muted Creator", isSubscribed: true, medianViews: 250_000)
        ]

        var videos: [Video] = []

        // 4 videos per standard subscribed creator
        for (cIdx, cid) in ["UC_SYNC_01", "UC_SYNC_02", "UC_SYNC_03", "UC_SYNC_04", "UC_SYNC_05", "UC_SYNC_06"].enumerated() {
            for vIdx in 1...4 {
                videos.append(
                    TestFixtures.video(
                        id: "vid_sync_\(cIdx + 1)_\(vIdx)",
                        channelId: cid,
                        title: "Catalog Video \(cid) #\(vIdx)",
                        publishedAt: now - ((cIdx * 4 + vIdx) * 3600),
                        rawDurationSec: 2400,
                        viewCount: 150_000 + (cIdx * 10_000) + (vIdx * 4_000),
                        likeCount: 7_500,
                        fetchedAt: now
                    )
                )
            }
        }

        // High-scoring videos from globally blocked creator (would win top slot if not blocked)
        for i in 1...2 {
            videos.append(
                TestFixtures.video(
                    id: "vid_blocked_\(i)",
                    channelId: "UC_SYNC_BLOCKED",
                    title: "Blocked Creator Viral Upload \(i)",
                    publishedAt: now - (i * 300),
                    rawDurationSec: 2400,
                    viewCount: 1_500_000,
                    likeCount: 90_000,
                    fetchedAt: now
                )
            )
        }

        // High-scoring videos from creator excluded ONLY from theme-tech (still allowed in theme-docs)
        for i in 1...2 {
            videos.append(
                TestFixtures.video(
                    id: "vid_excluded_\(i)",
                    channelId: "UC_SYNC_EXCLUDED",
                    title: "Excluded Creator Special \(i)",
                    publishedAt: now - (i * 450),
                    rawDurationSec: 2400,
                    viewCount: 1_200_000,
                    likeCount: 60_000,
                    fetchedAt: now
                )
            )
        }

        // Watch history test videos on UC_SYNC_01
        videos.append(
            TestFixtures.video(
                id: "vid_watched_block",
                channelId: "UC_SYNC_01",
                title: "Already Watched Video",
                publishedAt: now - 200,
                rawDurationSec: 2400,
                viewCount: 1_100_000,
                likeCount: 55_000,
                fetchedAt: now
            )
        )
        videos.append(
            TestFixtures.video(
                id: "vid_watched_replay",
                channelId: "UC_SYNC_02",
                title: "Watched Video With AllowReplay",
                publishedAt: now - 250,
                rawDurationSec: 2400,
                viewCount: 1_050_000,
                likeCount: 52_000,
                fetchedAt: now
            )
        )

        return (channels, videos)
    }

    @Test("Device A pushes durable state to shared CloudKit transport, Device B pulls and converges to identical EPG schedules")
    func twoMacSyncConvergenceAndDeterministicEPGParity() async throws {
        let transport = InMemoryCloudSyncTransport(accountAvailable: true)
        let (catalogChannels, catalogVideos) = Self.makeSharedCatalog(now: Self.baseNow)

        // --- Device A Setup ---
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let clockA = FixedClock(nowUnix: Self.baseNow)
        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let schedulerA = EPGScheduler(
            store: storeA,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )

        try await storeA.upsertChannels(catalogChannels)
        try await storeA.upsertVideos(catalogVideos)

        let techTheme = TestFixtures.theme(id: "theme-tech", channelNumber: 2, name: "Tech & Code")
        let docsTheme = TestFixtures.theme(id: "theme-docs", channelNumber: 7, name: "Longform Docs")
        try await storeA.upsertTheme(techTheme)
        try await storeA.upsertTheme(docsTheme)

        for cid in ["UC_SYNC_01", "UC_SYNC_02", "UC_SYNC_03", "UC_SYNC_BLOCKED", "UC_SYNC_EXCLUDED"] {
            try await storeA.assignChannel(cid, toTheme: techTheme.themeId)
        }
        for cid in ["UC_SYNC_04", "UC_SYNC_05", "UC_SYNC_06", "UC_SYNC_BLOCKED", "UC_SYNC_EXCLUDED"] {
            try await storeA.assignChannel(cid, toTheme: docsTheme.themeId)
        }

        // Configure global blocklist, per-theme exclusion, custom settings, and watch history on Device A.
        try await storeA.setChannelBlocked(channelId: "UC_SYNC_BLOCKED", isBlocked: true)
        try await storeA.excludeChannel("UC_SYNC_EXCLUDED", fromTheme: techTheme.themeId, excludedAt: Self.baseNow - 30)

        let customSettings = CurationSettings(
            doNotReplayWatched: true,
            watchedThresholdPct: 15,
            viewPriority: .medium,
            preferSubscribedRatio: 1.0,
            dynamicCreatorVariety: true,
            recencyWindow: .pastMonth,
            audioNormalizationMode: .lateNightBoost,
            sponsorBlockEnabled: true,
            cloudKitSyncEnabled: true
        )
        try await storeA.saveCurationSettings(customSettings, updatedAt: Self.baseNow - 20)

        try await storeA.upsertWatchHistoryBatch([
            WatchHistoryEntry(
                videoId: "vid_watched_block",
                watchedAt: Self.baseNow - 1000,
                progressSec: 2400,
                percentWatched: 100,
                allowReplay: false,
                source: .local
            ),
            WatchHistoryEntry(
                videoId: "vid_watched_replay",
                watchedAt: Self.baseNow - 900,
                progressSec: 2400,
                percentWatched: 100,
                allowReplay: true,
                source: .manual
            )
        ])

        // Device A pushes durable records to private CloudKit zone and builds its rolling EPG.
        let pushStatusA = try await syncA.pushLocalChanges()
        #expect(pushStatusA.accountAvailable == true)
        #expect(pushStatusA.pendingChangesCount == 0)
        #expect(pushStatusA.lastError == nil)

        try await schedulerA.ensureRollingSchedule(now: Self.baseNow)

        // --- Device B (Fresh Mac) Pulls & Reconciles Catalog ---
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let clockB = FixedClock(nowUnix: Self.baseNow + 10)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)
        let schedulerB = EPGScheduler(
            store: storeB,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )

        let pullStatusB = try await syncB.pullRemoteChanges()
        #expect(pullStatusB.accountAvailable == true)
        #expect(pullStatusB.lastError == nil)

        // Verify all durable state converged onto Device B BEFORE local catalog sync.
        let themesB = try await storeB.fetchAllThemes()
        #expect(themesB == [techTheme, docsTheme])
        let techChannelsA = try await storeA.fetchChannelIds(forTheme: techTheme.themeId)
        let techChannelsB = try await storeB.fetchChannelIds(forTheme: techTheme.themeId)
        #expect(techChannelsB == techChannelsA)
        let docsChannelsA = try await storeA.fetchChannelIds(forTheme: docsTheme.themeId)
        let docsChannelsB = try await storeB.fetchChannelIds(forTheme: docsTheme.themeId)
        #expect(docsChannelsB == docsChannelsA)
        #expect(try await storeB.fetchBlockedChannels().map(\.channelId) == ["UC_SYNC_BLOCKED"])
        #expect(try await storeB.fetchExcludedChannelIds(forTheme: techTheme.themeId) == ["UC_SYNC_EXCLUDED"])
        #expect(try await storeB.fetchExcludedChannelIds(forTheme: docsTheme.themeId).isEmpty)
        #expect(try await storeB.fetchCurationSettings() == customSettings)

        let watchedBlockB = try #require(try await storeB.fetchWatchHistory(videoId: "vid_watched_block"))
        #expect(watchedBlockB.allowReplay == false)
        #expect(watchedBlockB.percentWatched == 100)
        let watchedReplayB = try #require(try await storeB.fetchWatchHistory(videoId: "vid_watched_replay"))
        #expect(watchedReplayB.allowReplay == true)

        // Device B reconciles its YouTube subscription catalog & videos (preserving CloudKit isBlocked flags).
        let existingBById = Dictionary(uniqueKeysWithValues: (try await storeB.fetchAllChannels()).map { ($0.channelId, $0) })
        let reconciledChannelsB = catalogChannels.map { channel -> Channel in
            var copy = channel
            if let existing = existingBById[channel.channelId] {
                copy.isBlocked = existing.isBlocked
            }
            return copy
        }
        try await storeB.upsertChannels(reconciledChannelsB)
        try await storeB.upsertVideos(catalogVideos)

        // Device B builds its rolling EPG at the same wall-clock anchor.
        try await schedulerB.ensureRollingSchedule(now: Self.baseNow)

        // Verify deterministic slot-for-slot schedule parity across both themes!
        for theme in [techTheme, docsTheme] {
            let slotsA = try await storeA.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
            let slotsB = try await storeB.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
            #expect(!slotsA.isEmpty)
            #expect(slotsA.map(NormalizedSlot.init) == slotsB.map(NormalizedSlot.init))
        }

        // Verify blocklist, per-theme exclusion, and watch-history invariants on Device B's schedule.
        let techVideoIdsB = Set((try await storeB.fetchSlots(forTheme: techTheme.themeId, from: Int.min, to: Int.max)).map(\.videoId))
        let docsVideoIdsB = Set((try await storeB.fetchSlots(forTheme: docsTheme.themeId, from: Int.min, to: Int.max)).map(\.videoId))
        let allScheduledB = techVideoIdsB.union(docsVideoIdsB)

        // Globally blocked creator absent everywhere.
        #expect(!allScheduledB.contains("vid_blocked_1"))
        #expect(!allScheduledB.contains("vid_blocked_2"))

        // Theme-excluded creator absent from theme-tech, yet STILL scheduled in theme-docs.
        #expect(!techVideoIdsB.contains("vid_excluded_1"))
        #expect(!techVideoIdsB.contains("vid_excluded_2"))
        #expect(docsVideoIdsB.contains("vid_excluded_1") || docsVideoIdsB.contains("vid_excluded_2"))

        // Watched video excluded; allowReplay == true video admitted!
        #expect(!allScheduledB.contains("vid_watched_block"))
        #expect(techVideoIdsB.contains("vid_watched_replay"))

        // --- Bidirectional Tombstone Propagation: Device B unblocks, unmutes, and records a new watch ---
        clockB.advance(by: 60)
        try await storeB.setChannelBlocked(channelId: "UC_SYNC_BLOCKED", isBlocked: false)
        try await storeB.removeExcludedChannel("UC_SYNC_EXCLUDED", fromTheme: techTheme.themeId)
        try await storeB.upsertWatchHistory(
            WatchHistoryEntry(
                videoId: "vid_sync_1_1",
                watchedAt: clockB.nowUnix,
                progressSec: 1200,
                percentWatched: 50,
                allowReplay: false,
                source: .local
            )
        )
        _ = try await syncB.syncNow()

        clockA.advance(by: 90)
        _ = try await syncA.syncNow()

        // Device A must converge on Device B's unblock tombstone, unmute tombstone, and new watch entry.
        #expect(try await storeA.fetchChannel(id: "UC_SYNC_BLOCKED")?.isBlocked == false)
        #expect(try await storeA.fetchExcludedChannelIds(forTheme: techTheme.themeId).isEmpty)
        let syncedWatchA = try #require(try await storeA.fetchWatchHistory(videoId: "vid_sync_1_1"))
        #expect(syncedWatchA.percentWatched == 50)

        // Rebuilding both schedules after bidirectional sync yields exact parity again.
        let rebuildTime = Self.baseNow + 120
        try await schedulerA.rebuildSchedule(now: rebuildTime)
        try await schedulerB.rebuildSchedule(now: rebuildTime)

        for theme in [techTheme, docsTheme] {
            let slotsA = try await storeA.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
            let slotsB = try await storeB.fetchSlots(forTheme: theme.themeId, from: Int.min, to: Int.max)
            #expect(slotsA.map(NormalizedSlot.init) == slotsB.map(NormalizedSlot.init))
            #expect(!slotsA.contains { $0.videoId == "vid_sync_1_1" })
        }
    }

    @Test("Offline concurrent edits across two Macs converge via Last-Write-Wins (LWW) on newer timestamp")
    func twoMacOfflineConflictConvergesViaLWW() async throws {
        let transport = InMemoryCloudSyncTransport(accountAvailable: true)

        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let clockA = FixedClock(nowUnix: Self.baseNow)
        let clockB = FixedClock(nowUnix: Self.baseNow)
        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)

        // Initial shared theme synced to both devices.
        let initialTheme = TestFixtures.theme(id: "theme-shared", channelNumber: 10, name: "Original Name")
        try await storeA.upsertTheme(initialTheme)
        _ = try await syncA.syncNow()
        _ = try await syncB.syncNow()
        #expect(try await storeB.fetchTheme(id: "theme-shared")?.name == "Original Name")

        // Device A edits at t + 30 (older edit).
        clockA.set(nowUnix: Self.baseNow + 30)
        var themeFromA = initialTheme
        themeFromA.name = "Older Edit On Mac A"
        try await storeA.upsertTheme(themeFromA)
        let settingsFromA = CurationSettings(viewPriority: .low, audioNormalizationMode: .attenuateOnly)
        try await storeA.saveCurationSettings(settingsFromA, updatedAt: Self.baseNow + 30)

        // Device B edits at t + 90 (newer edit) and pushes first.
        clockB.set(nowUnix: Self.baseNow + 90)
        var themeFromB = initialTheme
        themeFromB.name = "Newer Edit On Mac B"
        try await storeB.upsertTheme(themeFromB)
        let settingsFromB = CurationSettings(viewPriority: .maximum, audioNormalizationMode: .lateNightBoost)
        try await storeB.saveCurationSettings(settingsFromB, updatedAt: Self.baseNow + 90)
        _ = try await syncB.syncNow()

        // Device A now syncs its older edit: Mac B's strictly newer LWW writes must win on BOTH devices!
        _ = try await syncA.syncNow()
        _ = try await syncB.syncNow()

        let finalThemeA = try #require(try await storeA.fetchTheme(id: "theme-shared"))
        let finalThemeB = try #require(try await storeB.fetchTheme(id: "theme-shared"))
        #expect(finalThemeA.name == "Newer Edit On Mac B")
        #expect(finalThemeB.name == "Newer Edit On Mac B")

        let finalSettingsA = try await storeA.fetchCurationSettings()
        let finalSettingsB = try await storeB.fetchCurationSettings()
        #expect(finalSettingsA == settingsFromB)
        #expect(finalSettingsB == settingsFromB)
    }
}
