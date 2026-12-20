import Foundation
import Testing
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideTestSupport

@Suite("Guide Snapshot Multi-Mac Sync & Race-Safety Tests")
struct GuideSnapshotTests {
    private func makeTempSyncDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-guide-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func seedPopulatedMac(
        store: SQLiteDatabaseStore,
        now: Int
    ) async throws -> (theme: Theme, channel: Channel, videos: [Video], slots: [EPGSlot], segments: [SponsorSegment]) {
        let theme = TestFixtures.theme(id: "theme-tech", channelNumber: 4, name: "Tech & Hardware")
        let channel = TestFixtures.channel(id: "UC_TECH_01", title: "Hardware Lab", isSubscribed: true)
        let v1 = TestFixtures.video(
            id: "snap_vid_01",
            channelId: channel.channelId,
            title: "Deep Dive: Apple Silicon Memory",
            publishedAt: now - 3600,
            rawDurationSec: 1800
        )
        let v2 = TestFixtures.video(
            id: "snap_vid_02",
            channelId: channel.channelId,
            title: "Building a Silent Rack Server",
            publishedAt: now - 7200,
            rawDurationSec: 1200
        )
        try await store.upsertTheme(theme)
        try await store.upsertChannel(channel)
        try await store.assignChannel(channel.channelId, toTheme: theme.themeId)
        try await store.upsertVideos([v1, v2])

        let seg = SponsorSegment(
            segmentUUID: "seg-uuid-001",
            videoId: v1.videoId,
            category: .sponsor,
            actionType: .skip,
            startSec: 120,
            endSec: 180,
            votes: 12
        )
        try await store.replaceSegments(forVideo: v1.videoId, segments: [seg])

        let s1 = EPGSlot(
            themeId: theme.themeId,
            videoId: v1.videoId,
            startTime: now - 300,
            endTime: now + 1500,
            curationScore: 95.0
        )
        let s2 = EPGSlot(
            themeId: theme.themeId,
            videoId: v2.videoId,
            startTime: now + 1500,
            endTime: now + 2700,
            curationScore: 88.0
        )
        try await store.replaceAllSlots(forTheme: theme.themeId, with: [s1, s2])
        return (theme, channel, [v1, v2], [s1, s2], [seg])
    }

    @Test("2nd Mac 1-click restore hydrates identical EPG slots, videos, channels, and SponsorBlock segments")
    func secondMacRestoresExactGuideImmediately() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_000_000
        let clock = FixedClock(nowUnix: now)

        // Mac 1 builds guide and syncs to iCloud Drive
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-studio-1")
        let mac1CloudSync = CloudSyncService(store: mac1Store, transport: mac1Transport, clock: clock)
        let mac1Coordinator = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: clock)

        let seeded = try await seedPopulatedMac(store: mac1Store, now: now)
        _ = try await mac1CloudSync.syncNow()
        let published = try #require(try await mac1Coordinator.publishCurrentGuideSnapshot(now: now))
        #expect(published.slots.count == 2)
        #expect(published.videos.count == 2)
        #expect(published.channels.count == 1)
        #expect(published.sponsorSegments.count == 1)

        // Mac 2 inspects backup summary before clicking Sync from iCloud
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "macbook-pro-2")
        let summary = try #require(await mac2Transport.inspectBackupSummary())
        #expect(summary.guideSnapshotSlotCount == 2)
        #expect(summary.themeCount == 1)
        #expect(summary.compactDescription.contains("2 live guide slots"))

        // Mac 2 runs 1-click restoreFromRemote + applyLatestRemoteSnapshot(preferRemote: true)
        let mac2CloudSync = CloudSyncService(store: mac2Store, transport: mac2Transport, clock: clock)
        let mac2Coordinator = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: clock)

        _ = try await mac2CloudSync.restoreFromRemote()
        let outcome = try await mac2Coordinator.applyLatestRemoteSnapshot(now: now, preferRemote: true)

        #expect(outcome.applied == true)
        #expect(outcome.themesUpdated == 1)
        #expect(outcome.slotsApplied == 2)
        #expect(outcome.videosMerged == 2)
        #expect(outcome.sponsorSegmentsMerged == 1)

        // Verify Mac 2 has the exact same slots, video titles, and SponsorBlock segments immediately!
        let mac2Slots = try await mac2Store.fetchSlots(forTheme: seeded.theme.themeId, from: now - 3600, to: now + 7200)
        #expect(mac2Slots.map(\.videoId) == ["snap_vid_01", "snap_vid_02"])
        #expect(mac2Slots.map(\.startTime) == [now - 300, now + 1500])

        let restoredVideo = try #require(try await mac2Store.fetchVideo(id: "snap_vid_01"))
        #expect(restoredVideo.title == "Deep Dive: Apple Silicon Memory")

        let restoredSegments = try await mac2Store.fetchSegments(forVideo: "snap_vid_01")
        #expect(restoredSegments.count == 1)
        #expect(restoredSegments.first?.segmentUUID == "seg-uuid-001")

        // Subsequent non-forced sync is idempotent and does not re-apply the same snapshot
        let repeatOutcome = try await mac2Coordinator.applyLatestRemoteSnapshot(now: now + 5, preferRemote: false)
        #expect(repeatOutcome.applied == false)
        #expect(repeatOutcome.skipReason == .alreadyApplied)
    }

    @Test("Empty Mac never publishes an empty snapshot and cannot clobber populated Mac")
    func emptyMacCannotClobberPopulatedMac() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_010_000
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: FixedClock(nowUnix: now))
        _ = try await seedPopulatedMac(store: mac1Store, now: now)
        _ = try await mac1Coord.publishCurrentGuideSnapshot(now: now)

        // Brand-new Mac 2 at later timestamp tries to publish its empty schedule
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-2")
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: FixedClock(nowUnix: now + 600))
        let published = try await mac2Coord.publishCurrentGuideSnapshot(now: now + 600)
        #expect(published == nil)

        // Latest snapshot in iCloud Drive is still Mac 1's populated snapshot
        let latest = try #require(await mac2Transport.loadLatestGuideSnapshot(excludingOwnDevice: false))
        #expect(latest.deviceId == "mac-1")
        #expect(latest.slots.count == 2)
    }

    @Test("Older peer snapshot never overwrites newer local schedule mutation")
    func olderPeerSnapshotCannotClobberLocalMutation() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let t1 = 1_766_020_000
        let t2 = t1 + 120

        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: FixedClock(nowUnix: t1))
        let seeded = try await seedPopulatedMac(store: mac1Store, now: t1)
        _ = try await mac1Coord.publishCurrentGuideSnapshot(now: t1)

        // Mac 2 has its own newer local mutation at t2 > t1
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        try await mac2Store.upsertTheme(seeded.theme)
        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-2")
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: FixedClock(nowUnix: t2))
        await mac2Coord.recordLocalScheduleMutation(at: t2)

        let outcome = try await mac2Coord.applyLatestRemoteSnapshot(now: t2 + 10, preferRemote: false)
        #expect(outcome.applied == false)
        #expect(outcome.skipReason == .supersededByLocalMutation)
    }

    @Test("Snapshot apply filters locally watched/blocked/dismissed items and preserves active playback")
    func filtersLocalCurationAndPreservesActivePlayback() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_030_000
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: FixedClock(nowUnix: now))

        let theme = TestFixtures.theme(id: "theme-sci", channelNumber: 6, name: "Science")
        let chGood = TestFixtures.channel(id: "UC_GOOD", title: "Good Science", isSubscribed: true)
        let chBlocked = TestFixtures.channel(id: "UC_BAD", title: "Blocked Creator", isSubscribed: true)
        let vWatched = TestFixtures.video(id: "vid_watched_10", channelId: chGood.channelId, title: "Already Watched", publishedAt: now - 1000, rawDurationSec: 600)
        let vBlocked = TestFixtures.video(id: "vid_from_blocked", channelId: chBlocked.channelId, title: "From Blocked", publishedAt: now - 1000, rawDurationSec: 600)
        let vKeep = TestFixtures.video(id: "vid_keep_next", channelId: chGood.channelId, title: "Fresh Upcoming", publishedAt: now - 500, rawDurationSec: 900)

        try await mac1Store.upsertTheme(theme)
        try await mac1Store.upsertChannels([chGood, chBlocked])
        try await mac1Store.upsertVideos([vWatched, vBlocked, vKeep])
        try await mac1Store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: vWatched.videoId, startTime: now, endTime: now + 600, curationScore: 90),
            EPGSlot(themeId: theme.themeId, videoId: vBlocked.videoId, startTime: now + 600, endTime: now + 1200, curationScore: 85),
            EPGSlot(themeId: theme.themeId, videoId: vKeep.videoId, startTime: now + 1200, endTime: now + 2100, curationScore: 80)
        ])
        _ = try await mac1Coord.publishCurrentGuideSnapshot(now: now)

        // Mac 2 already watched vid_watched_10 (10% ytHistorySync), blocked UC_BAD, and is actively watching vid_playing_now
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        try await mac2Store.upsertTheme(theme)
        try await mac2Store.upsertChannel(chGood)
        try await mac2Store.upsertChannel(Channel(channelId: chBlocked.channelId, title: chBlocked.title, isSubscribed: false, isBlocked: true))
        let vPlaying = TestFixtures.video(id: "vid_playing_now", channelId: chGood.channelId, title: "Currently Playing", publishedAt: now - 200, rawDurationSec: 1000)
        try await mac2Store.upsertVideo(vPlaying)
        try await mac2Store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: vPlaying.videoId, startTime: now - 200, endTime: now + 800, curationScore: 92)
        ])
        try await mac2Store.upsertWatchHistory(
            WatchHistoryEntry(videoId: vWatched.videoId, watchedAt: now - 100, progressSec: 60, percentWatched: 10, allowReplay: false, source: .ytHistorySync)
        )

        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-2")
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: FixedClock(nowUnix: now + 10))
        let outcome = try await mac2Coord.applyLatestRemoteSnapshot(
            now: now + 10,
            preferRemote: true,
            preservingActiveVideo: (themeId: theme.themeId, videoId: vPlaying.videoId)
        )

        #expect(outcome.applied == true)
        // Locally blocked channel MUST remain blocked
        let blockedAfter = try #require(try await mac2Store.fetchChannel(id: chBlocked.channelId))
        #expect(blockedAfter.isBlocked == true)

        // Active playback slot is preserved, watched/blocked remote slots are filtered, vKeep is scheduled after it
        let finalSlots = try await mac2Store.fetchSlots(forTheme: theme.themeId, from: now - 1000, to: now + 5000)
        #expect(finalSlots.map(\.videoId) == ["vid_playing_now", "vid_keep_next"])
    }

    @Test("Expired snapshot is rejected cleanly")
    func expiredSnapshotRejected() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let oldNow = 1_700_000_000
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: FixedClock(nowUnix: oldNow))
        let seeded = try await seedPopulatedMac(store: mac1Store, now: oldNow)
        _ = try await mac1Coord.publishCurrentGuideSnapshot(now: oldNow)

        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        try await mac2Store.upsertTheme(seeded.theme)
        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-2")
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: FixedClock(nowUnix: oldNow + 100_000))

        let outcome = try await mac2Coord.applyLatestRemoteSnapshot(now: oldNow + 100_000, preferRemote: true)
        #expect(outcome.applied == false)
        #expect(outcome.skipReason == .expiredSnapshot)
    }

    @Test("Concurrent multi-device publishes and applies remain race-free with strictly monotonic revisions")
    func concurrentStressRaceSafety() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_050_000
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        let seeded = try await seedPopulatedMac(store: mac1Store, now: now)
        try await mac2Store.upsertTheme(seeded.theme)

        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-2")
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: FixedClock(nowUnix: now))
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: FixedClock(nowUnix: now))

        try await withThrowingTaskGroup(of: Void.self) { group in
            for step in 0..<8 {
                group.addTask {
                    _ = try await mac1Coord.publishCurrentGuideSnapshot(now: now + step, force: true)
                }
                group.addTask {
                    _ = try await mac2Coord.applyLatestRemoteSnapshot(now: now + step, preferRemote: false)
                }
            }
            try await group.waitForAll()
        }

        let latest = try #require(await mac2Transport.loadLatestGuideSnapshot(excludingOwnDevice: false))
        #expect(latest.deviceId == "mac-1")
        #expect(latest.revision >= 8)
        #expect(latest.slots.count == 2)

        // Verify unchanged non-forced publish skips redundant iCloud upload (anti ping-pong)
        let skipped = try await mac1Coord.publishCurrentGuideSnapshot(now: now + 100)
        let afterSkip = try #require(await mac2Transport.loadLatestGuideSnapshot(excludingOwnDevice: false))
        #expect(skipped == nil || afterSkip.revision == latest.revision)
    }

    @Test("FK-safe discoveryThemeId: remote videos referencing themes absent on Mac 2 sanitize discoveryThemeId to nil without SQLite FK error")
    func foreignKeySafeDiscoveryThemeIdSanitization() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_060_000
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: FixedClock(nowUnix: now))

        let sharedTheme = TestFixtures.theme(id: "theme-shared", channelNumber: 3, name: "Shared Tech")
        let mac1OnlyTheme = TestFixtures.theme(id: "theme-mac1-only", channelNumber: 9, name: "Mac 1 Exclusive")
        let ch = TestFixtures.channel(id: "UC_DISC_01", title: "Discovery Creator", isSubscribed: true)

        // Video 1: brand-new on Mac 2, carries discoveryThemeId referencing Mac 1's exclusive theme.
        let vidAbsentTheme = TestFixtures.video(
            id: "vid_fk_absent_theme",
            channelId: ch.channelId,
            title: "Discovered On Mac 1 Only Theme",
            publishedAt: now - 1000,
            rawDurationSec: 900,
            discoveryThemeId: mac1OnlyTheme.themeId
        )
        // Video 2: already exists on Mac 2 with discoveryThemeId == nil (theme deleted locally),
        // while Mac 1 still carries discoveryThemeId = theme-mac1-only.
        let vidExistingDeletedTheme = TestFixtures.video(
            id: "vid_fk_existing_deleted_theme",
            channelId: ch.channelId,
            title: "Existing Video After Theme Delete",
            publishedAt: now - 2000,
            rawDurationSec: 900,
            discoveryThemeId: mac1OnlyTheme.themeId
        )
        // Video 3: carries discoveryThemeId referencing a theme that DOES exist locally on Mac 2.
        let vidValidTheme = TestFixtures.video(
            id: "vid_fk_valid_theme",
            channelId: ch.channelId,
            title: "Discovered On Shared Theme",
            publishedAt: now - 3000,
            rawDurationSec: 900,
            discoveryThemeId: sharedTheme.themeId
        )

        try await mac1Store.upsertTheme(sharedTheme)
        try await mac1Store.upsertTheme(mac1OnlyTheme)
        try await mac1Store.upsertChannel(ch)
        try await mac1Store.upsertVideos([vidAbsentTheme, vidExistingDeletedTheme, vidValidTheme])
        try await mac1Store.replaceAllSlots(forTheme: sharedTheme.themeId, with: [
            EPGSlot(themeId: sharedTheme.themeId, videoId: vidAbsentTheme.videoId, startTime: now, endTime: now + 900, curationScore: 95),
            EPGSlot(themeId: sharedTheme.themeId, videoId: vidExistingDeletedTheme.videoId, startTime: now + 900, endTime: now + 1800, curationScore: 90),
            EPGSlot(themeId: sharedTheme.themeId, videoId: vidValidTheme.videoId, startTime: now + 1800, endTime: now + 2700, curationScore: 85)
        ])
        _ = try await mac1Coord.publishCurrentGuideSnapshot(now: now)

        // Mac 2 has ONLY sharedTheme (NOT mac1OnlyTheme) and already has vidExistingDeletedTheme with nil discoveryThemeId.
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        try await mac2Store.upsertTheme(sharedTheme)
        try await mac2Store.upsertChannel(ch)
        var localExisting = vidExistingDeletedTheme
        localExisting.discoveryThemeId = nil
        localExisting.viewCount = 10 // smaller so merge triggers upsert
        try await mac2Store.upsertVideo(localExisting)

        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-2")
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: FixedClock(nowUnix: now + 5))

        // Must NOT fail with SQLITE_CONSTRAINT_FOREIGNKEY.
        let outcome = try await mac2Coord.applyLatestRemoteSnapshot(now: now + 5, preferRemote: true)
        #expect(outcome.applied == true)
        #expect(outcome.slotsApplied == 3)

        let storedAbsent = try #require(try await mac2Store.fetchVideo(id: vidAbsentTheme.videoId))
        #expect(storedAbsent.discoveryThemeId == nil)

        let storedExisting = try #require(try await mac2Store.fetchVideo(id: vidExistingDeletedTheme.videoId))
        #expect(storedExisting.discoveryThemeId == nil)

        let storedValid = try #require(try await mac2Store.fetchVideo(id: vidValidTheme.videoId))
        #expect(storedValid.discoveryThemeId == sharedTheme.themeId)
    }

    @Test("Clock skew resilience: fast-clock peer cannot poison lastAppliedAt into far future and NTP recovery applies cleanly")
    func clockSkewClampingAndPerPeerRevisionTracking() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let realNow = 1_766_070_000
        let fastClockNow = realNow + 7_200 // Peer Mac A clock is 2 hours fast!

        let theme = TestFixtures.theme(id: "theme-skew", channelNumber: 5, name: "Skew Test")
        let channel = TestFixtures.channel(id: "UC_SKEW", title: "Clock Channel", isSubscribed: true)
        let v1 = TestFixtures.video(id: "vid_skew_1", channelId: channel.channelId, title: "Fast Clock Slot", publishedAt: realNow - 3600, rawDurationSec: 3600)
        let v2 = TestFixtures.video(id: "vid_skew_2", channelId: channel.channelId, title: "Post-NTP Slot", publishedAt: realNow - 1800, rawDurationSec: 3600)

        let macAStore = try SQLiteDatabaseStore(inMemory: true)
        try await macAStore.upsertTheme(theme)
        try await macAStore.upsertChannel(channel)
        try await macAStore.upsertVideos([v1, v2])
        try await macAStore.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: v1.videoId, startTime: realNow, endTime: realNow + 3600, curationScore: 90)
        ])

        let macATransport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-fast-a")
        let macACoord = GuideSnapshotCoordinator(store: macAStore, transport: macATransport, clock: FixedClock(nowUnix: fastClockNow))
        // Publish snapshot stamped with fastClockNow (+2 hours) while horizonEnd covers realNow + 3600.
        let fastSnap = CloudGuideSnapshot(
            deviceId: "mac-fast-a",
            revision: 1,
            generatedAt: fastClockNow,
            horizonEnd: realNow + 3600,
            activeThemeIds: [theme.themeId],
            channels: [channel],
            videos: [v1],
            slots: [EPGSlot(themeId: theme.themeId, videoId: v1.videoId, startTime: realNow, endTime: realNow + 3600, curationScore: 90)]
        )
        try await macATransport.saveGuideSnapshot(fastSnap)

        // Mac B (accurate clock) applies fastSnap at realNow.
        let macBStore = try SQLiteDatabaseStore(inMemory: true)
        try await macBStore.upsertTheme(theme)
        let macBTransport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-accurate-b")
        let macBCoord = GuideSnapshotCoordinator(store: macBStore, transport: macBTransport, clock: FixedClock(nowUnix: realNow))

        let firstOutcome = try await macBCoord.applyLatestRemoteSnapshot(now: realNow, preferRemote: false)
        #expect(firstOutcome.applied == true)

        // Verify lastAppliedAt was clamped to realNow + 300 (NOT poisoned to realNow + 7200).
        let persistedAppliedAt = try #require(try await macBStore.fetchSetting(key: GuideSnapshotMetadataKey.lastAppliedAt))
        let appliedAtValue = try #require(Int(persistedAppliedAt.valueJSON))
        #expect(appliedAtValue == realNow + GuideSnapshotCoordinator.maxForwardClockSkewSec)

        // Re-applying identical fastSnap is skipped as alreadyApplied.
        let dupOutcome = try await macBCoord.applyLatestRemoteSnapshot(now: realNow + 10, preferRemote: false)
        #expect(dupOutcome.applied == false)
        #expect(dupOutcome.skipReason == .alreadyApplied)

        // Mac A's clock is corrected by NTP to realNow + 120 and it publishes revision 2 with v2.
        try await macAStore.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: v2.videoId, startTime: realNow + 120, endTime: realNow + 3720, curationScore: 95)
        ])
        _ = try await macACoord.publishCurrentGuideSnapshot(now: realNow + 120)

        // Mac B applies revision 2 cleanly despite realNow + 120 < fastClockNow!
        let secondOutcome = try await macBCoord.applyLatestRemoteSnapshot(now: realNow + 130, preferRemote: false)
        #expect(secondOutcome.applied == true)
        let finalSlots = try await macBStore.fetchSlots(forTheme: theme.themeId, from: realNow, to: realNow + 5000)
        #expect(finalSlots.map(\.videoId) == ["vid_skew_2"])

        // A third accurate-clock Mac C publishing after the 300s clamp window (realNow + 400) also applies cleanly.
        let macCTransport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-accurate-c")
        let snapC = CloudGuideSnapshot(
            deviceId: "mac-accurate-c",
            revision: 1,
            generatedAt: realNow + 400,
            horizonEnd: realNow + 4000,
            activeThemeIds: [theme.themeId],
            channels: [channel],
            videos: [v1],
            slots: [EPGSlot(themeId: theme.themeId, videoId: v1.videoId, startTime: realNow + 400, endTime: realNow + 4000, curationScore: 98)]
        )
        try await macCTransport.saveGuideSnapshot(snapC)
        let thirdOutcome = try await macBCoord.applyLatestRemoteSnapshot(now: realNow + 410, preferRemote: false)
        #expect(thirdOutcome.applied == true)
        #expect(thirdOutcome.sourceDeviceId == "mac-accurate-c")
    }

    @Test("Canonical watched-video rule filters locally watched long videos exceeding watchedMinSeconds even below percentage threshold")
    func canonicalWatchedMinSecondsFilteringInSnapshotApply() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_080_000
        let theme = TestFixtures.theme(id: "theme-long", channelNumber: 8, name: "Longform")
        let ch = TestFixtures.channel(id: "UC_LONG", title: "Longform Docs", isSubscribed: true)
        let longWatched = TestFixtures.video(id: "vid_1hr_65s", channelId: ch.channelId, title: "1 Hour Documentary", publishedAt: now - 1000, rawDurationSec: 3600)
        let freshVideo = TestFixtures.video(id: "vid_unwatched", channelId: ch.channelId, title: "Unwatched Episode", publishedAt: now - 500, rawDurationSec: 1800)

        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        try await mac1Store.upsertTheme(theme)
        try await mac1Store.upsertChannel(ch)
        try await mac1Store.upsertVideos([longWatched, freshVideo])
        try await mac1Store.replaceAllSlots(forTheme: theme.themeId, with: [
            EPGSlot(themeId: theme.themeId, videoId: longWatched.videoId, startTime: now, endTime: now + 3600, curationScore: 95),
            EPGSlot(themeId: theme.themeId, videoId: freshVideo.videoId, startTime: now + 3600, endTime: now + 5400, curationScore: 90)
        ])

        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: FixedClock(nowUnix: now))
        _ = try await mac1Coord.publishCurrentGuideSnapshot(now: now)

        // Mac 2 watched 65 seconds of the 1-hour video (1% < 15% threshold, but >= 60s watchedMinSeconds).
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        try await mac2Store.upsertTheme(theme)
        try await mac2Store.upsertWatchHistory(
            WatchHistoryEntry(
                videoId: longWatched.videoId,
                watchedAt: now - 30,
                progressSec: 65,
                percentWatched: 1,
                allowReplay: false,
                source: .local
            )
        )

        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-2")
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: FixedClock(nowUnix: now + 5))
        let outcome = try await mac2Coord.applyLatestRemoteSnapshot(now: now + 5, preferRemote: true)
        #expect(outcome.applied == true)
        #expect(outcome.slotsApplied == 1)

        let slots = try await mac2Store.fetchSlots(forTheme: theme.themeId, from: now, to: now + 7200)
        #expect(slots.map(\.videoId) == ["vid_unwatched"])
    }

    @Test("Serialized recordLocalScheduleMutation keeps lastLocalMutationAt strictly monotonic under concurrent calls")
    func serializedLocalMutationWatermarkMonotonicity() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let base = 1_766_090_000
        let store = try SQLiteDatabaseStore(inMemory: true)
        let transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-serial")
        let coord = GuideSnapshotCoordinator(store: store, transport: transport, clock: FixedClock(nowUnix: base))

        await withTaskGroup(of: Void.self) { group in
            for offset in [500, 100, 900, 300, 700, 200, 800, 400] {
                group.addTask {
                    await coord.recordLocalScheduleMutation(at: base + offset)
                }
            }
            await group.waitForAll()
        }

        let persisted = try #require(try await store.fetchSetting(key: GuideSnapshotMetadataKey.lastLocalMutationAt))
        #expect(Int(persisted.valueJSON) == base + 900)
    }

    @Test("CloudSyncService UC-UID placeholder channels are replaced with real names from GuideSnapshot and peer catalogs")
    func healsUCPlaceholderChannelTitlesOnRestoreAndSync() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_100_000
        let clock = FixedClock(nowUnix: now)

        // Mac 1 has a scheduled channel AND an extra subscribed/theme-assigned channel not in the active 24h slots
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-studio")
        let mac1CloudSync = CloudSyncService(store: mac1Store, transport: mac1Transport, clock: clock)
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: clock)

        let seeded = try await seedPopulatedMac(store: mac1Store, now: now)
        let extraChannel = Channel(
            channelId: "UC_EXTRA_ASSIGNED_99",
            title: "Veritasium",
            handle: "@veritasium",
            isSubscribed: true
        )
        try await mac1Store.upsertChannel(extraChannel)
        try await mac1Store.assignChannel(extraChannel.channelId, toTheme: seeded.theme.themeId)

        _ = try await mac1CloudSync.syncNow()
        let published = try #require(try await mac1Coord.publishCurrentGuideSnapshot(now: now))
        // Snapshot includes BOTH scheduled channels AND extra subscribed/assigned channels
        #expect(published.channels.contains { $0.channelId == "UC_TECH_01" && $0.title == "Hardware Lab" })
        #expect(published.channels.contains { $0.channelId == "UC_EXTRA_ASSIGNED_99" && $0.title == "Veritasium" })

        // Mac 2 runs CloudSyncService.restoreFromRemote() FIRST -> creates UC-UID placeholder rows!
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-mini-tv")
        let mac2CloudSync = CloudSyncService(store: mac2Store, transport: mac2Transport, clock: clock)
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: clock)

        _ = try await mac2CloudSync.restoreFromRemote()
        let stubBefore = try #require(try await mac2Store.fetchChannel(id: "UC_TECH_01"))
        #expect(stubBefore.title == "UC_TECH_01")

        // GuideSnapshot restore replaces ALL UC-UID placeholder titles with real creator names!
        let outcome = try await mac2Coord.applyLatestRemoteSnapshot(now: now + 5, preferRemote: true)
        #expect(outcome.applied == true)

        let healedScheduled = try #require(try await mac2Store.fetchChannel(id: "UC_TECH_01"))
        #expect(healedScheduled.title == "Hardware Lab")
        let healedExtra = try #require(try await mac2Store.fetchChannel(id: "UC_EXTRA_ASSIGNED_99"))
        #expect(healedExtra.title == "Veritasium")
        #expect(healedExtra.handle == "@veritasium")

        // Even if a peer had a corrupt/placeholder local DB and skipped slot apply, repairPlaceholderChannelsFromCloud heals it!
        try await mac2Store.upsertChannel(Channel(channelId: "UC_TECH_01", title: "UC_TECH_01", isSubscribed: false))
        let repaired = try await mac2Coord.repairPlaceholderChannelsFromCloud()
        #expect(repaired == 1)
        let repairedChannel = try #require(try await mac2Store.fetchChannel(id: "UC_TECH_01"))
        #expect(repairedChannel.title == "Hardware Lab")
    }

    @Test("Compressed CloudMediaCatalog syncs Takeout stub videos and rich API videos non-destructively across Macs alongside batched watchLedger pull")
    func compressedMediaCatalogAndBatchedWatchLedgerSync() async throws {
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_090_000
        let clock = FixedClock(nowUnix: now)

        // Mac 1 has 150 Takeout stub videos (rawDurationSec == 0), 1 rich API video, and 150 watch_history entries
        let mac1Store = try SQLiteDatabaseStore(inMemory: true)
        let chTakeout = Channel(channelId: "takeout-ch-creator", title: "Takeout Creator", isSubscribed: false)
        let chRich = Channel(channelId: "UC_RICH_01", title: "Rich Channel", handle: "@rich", isSubscribed: true)
        try await mac1Store.upsertChannels([chTakeout, chRich])

        var mac1Videos: [Video] = [
            TestFixtures.video(
                id: "vid_rich_01",
                channelId: chRich.channelId,
                title: "Deep Dive Documentary",
                publishedAt: now - 3600,
                rawDurationSec: 1800
            )
        ]
        var mac1WatchEntries: [WatchHistoryEntry] = []
        for idx in 0..<150 {
            let vid = "takeout_vid_\(idx)"
            mac1Videos.append(
                Video(
                    videoId: vid,
                    channelId: chTakeout.channelId,
                    title: "Takeout Video #\(idx)",
                    publishedAt: now - 86_400 - idx,
                    rawDurationSec: 0,
                    effectiveDurationSec: 0,
                    fetchedAt: now
                )
            )
            mac1WatchEntries.append(
                WatchHistoryEntry(
                    videoId: vid,
                    watchedAt: now - idx,
                    progressSec: 0,
                    percentWatched: 100,
                    allowReplay: false,
                    source: .takeout
                )
            )
        }
        try await mac1Store.upsertVideos(mac1Videos)
        try await mac1Store.upsertWatchHistoryBatch(mac1WatchEntries)

        let mac1Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-studio")
        let mac1CloudSync = CloudSyncService(store: mac1Store, transport: mac1Transport, clock: clock)
        let mac1Coord = GuideSnapshotCoordinator(store: mac1Store, transport: mac1Transport, clock: clock)

        _ = try await mac1CloudSync.pushLocalChanges()
        let publishedCount = try await mac1Coord.publishMediaCatalogIfChanged(now: now)
        #expect(publishedCount == 151)

        // Second publish with no changes is a no-op (FNV-1a fingerprint match)
        let noopCount = try await mac1Coord.publishMediaCatalogIfChanged(now: now + 5)
        #expect(noopCount == 0)

        // Mac 2 already has a RICHER copy of takeout_vid_0 (enriched via API) and empty watch_history
        let mac2Store = try SQLiteDatabaseStore(inMemory: true)
        try await mac2Store.upsertChannel(chTakeout)
        try await mac2Store.upsertVideo(
            Video(
                videoId: "takeout_vid_0",
                channelId: chTakeout.channelId,
                title: "Enriched Takeout Video #0",
                description: "Full API description",
                publishedAt: now - 86_400,
                rawDurationSec: 950,
                effectiveDurationSec: 900,
                viewCount: 120_000,
                fetchedAt: now + 10
            )
        )

        let mac2Transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-mini")
        let mac2CloudSync = CloudSyncService(store: mac2Store, transport: mac2Transport, clock: clock)
        let mac2Coord = GuideSnapshotCoordinator(store: mac2Store, transport: mac2Transport, clock: clock)

        // 1. Batched watchLedger pull lands all 150 Takeout watch entries
        _ = try await mac2CloudSync.pullRemoteChanges()
        let pulledWatch = try await mac2Store.fetchAllWatchHistory()
        #expect(pulledWatch.count == 150)

        // 2. Compressed catalog merge brings Mac 2 to all 151 cached videos while preserving richer local copy of takeout_vid_0
        let mergeOutcome = try await mac2Coord.mergeRemoteMediaCatalogs(preferRemote: false)
        #expect(mergeOutcome.peersMerged == 1)
        #expect(mergeOutcome.videosMerged >= 150)
        #expect(try await mac2Store.countVideos() == 151)

        let preservedRich = try #require(try await mac2Store.fetchVideo(id: "takeout_vid_0"))
        #expect(preservedRich.rawDurationSec == 950)
        #expect(preservedRich.description == "Full API description")

        let syncedRich = try #require(try await mac2Store.fetchVideo(id: "vid_rich_01"))
        #expect(syncedRich.title == "Deep Dive Documentary")
        #expect(syncedRich.rawDurationSec == 1800)
    }

    @Test("GuideSnapshotCoordinator.mergeChannel and snapshot apply never resurrect unblocked channels or clobber isSubscribed")
    func guideSnapshotNeverResurrectsUnblockedChannels() async throws {
        let localUnblocked = Channel(channelId: "UC_UNBLK", title: "Creator", isSubscribed: false, isBlocked: false)
        let staleRemoteBlocked = Channel(channelId: "UC_UNBLK", title: "Creator", isSubscribed: true, isBlocked: true)
        let merged = GuideSnapshotCoordinator.mergeChannel(existing: localUnblocked, remote: staleRemoteBlocked)
        #expect(merged.isBlocked == false)
        #expect(merged.isSubscribed == false)

        // End-to-end: own prior snapshot had channel blocked; after unblocking locally, publishing & repairing MUST keep isBlocked == false!
        let syncDir = try makeTempSyncDir()
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let now = 1_766_120_000
        let clock = FixedClock(nowUnix: now)
        let store = try SQLiteDatabaseStore(inMemory: true)
        let transport = ICloudDriveSyncTransport(customSyncDirectoryURL: syncDir, deviceId: "mac-1")
        let coord = GuideSnapshotCoordinator(store: store, transport: transport, clock: clock)

        let theme = TestFixtures.theme(id: "t-1", channelNumber: 1, name: "Tech")
        let ch = Channel(channelId: "UC_UNBLK", title: "Creator", isSubscribed: true, isBlocked: true)
        let chLive = Channel(channelId: "UC_LIVE", title: "Live Creator", isSubscribed: true, isBlocked: false)
        try await store.upsertTheme(theme)
        try await store.upsertChannels([ch, chLive])
        try await store.upsertVideo(TestFixtures.video(id: "vid_live", channelId: chLive.channelId, publishedAt: now - 100, rawDurationSec: 1200))
        try await store.replaceAllSlots(
            forTheme: theme.themeId,
            with: [EPGSlot(themeId: theme.themeId, videoId: "vid_live", startTime: now, endTime: now + 1200, curationScore: 90)]
        )
        _ = try await coord.publishCurrentGuideSnapshot(now: now, force: true)

        // Unblock UC_UNBLK locally and re-run repair + publish + apply
        try await store.setChannelBlocked(channelId: "UC_UNBLK", isBlocked: false)
        _ = try await coord.repairPlaceholderChannelsFromCloud()
        _ = try await coord.publishCurrentGuideSnapshot(now: now + 60, force: true)
        _ = try await coord.applyLatestRemoteSnapshot(now: now + 120, preferRemote: false)

        let afterUnblock = try #require(try await store.fetchChannel(id: "UC_UNBLK"))
        #expect(afterUnblock.isBlocked == false)
    }
}
