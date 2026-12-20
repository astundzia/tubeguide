import Foundation
import Testing
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideTestSupport

@Suite("CloudSyncService & Two-Device Convergence")
struct CloudSyncServiceTests {
    // MARK: - Two-Device End-to-End Convergence

    @Test("Device A pushes all 6 durable record types and empty Device B converges identically")
    func twoDeviceFullConvergence() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clockA = FixedClock(nowUnix: 1_765_900_000)
        let clockB = FixedClock(nowUnix: 1_765_900_050)

        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)

        // Seed Device A with all 6 durable record categories.
        let subscribedChannel = TestFixtures.channel(id: "UC_TECH_01", title: "Silicon Deep Dive", isSubscribed: true, isBlocked: false)
        let mutedChannel = TestFixtures.channel(id: "UC_MUTED_02", title: "Off-Topic Tech", isSubscribed: false, isBlocked: false)
        let blockedChannel = TestFixtures.channel(id: "UC_SPAM_03", title: "Clickbait Daily", isSubscribed: false, isBlocked: true)
        try await storeA.upsertChannels([subscribedChannel, mutedChannel, blockedChannel])

        let techTheme = Theme(
            themeId: "theme-tech",
            channelNumber: 2,
            name: "Tech & Engineering",
            colorHex: "#3B82F6",
            iconName: "cpu",
            isActive: true,
            minDurationSec: 240,
            maxDurationSec: 5400,
            allowShorts: false,
            discoveryQueries: ["semiconductor fabrication", "systems programming"],
            sortOrder: 1
        )
        let spaceTheme = Theme(
            themeId: "theme-space",
            channelNumber: 4,
            name: "Science & Space",
            colorHex: "#8B5CF6",
            iconName: "sparkles",
            isActive: true,
            minDurationSec: 300,
            maxDurationSec: 7200,
            allowShorts: false,
            discoveryQueries: ["orbital mechanics"],
            sortOrder: 2
        )
        try await storeA.upsertTheme(techTheme)
        try await storeA.upsertTheme(spaceTheme)
        try await storeA.assignChannel(subscribedChannel.channelId, toTheme: techTheme.themeId)
        try await storeA.excludeChannel(mutedChannel.channelId, fromTheme: techTheme.themeId, excludedAt: 1_765_899_500)

        let customSettings = CurationSettings(
            doNotReplayWatched: true,
            watchedThresholdPct: 25,
            viewPriority: .maximum,
            preferSubscribedRatio: 0.70,
            dynamicCreatorVariety: true,
            recencyWindow: .pastYear,
            defaultQuality: .hd1440,
            audioNormalizationMode: .lateNightBoost,
            perThemeAudioOverrides: [spaceTheme.themeId: .attenuateOnly],
            launchFullScreenOnSelect: true,
            continuousPlay: true,
            channelTuningMode: .startFromBeginning,
            sponsorBlockEnabled: true,
            rssPollIntervalSec: 2400,
            epgZoomPointsPerMinute: 12.0,
            launchAtLogin: false,
            cloudKitSyncEnabled: true
        )
        try await storeA.saveCurationSettings(customSettings, updatedAt: 1_765_900_000)

        let watch1 = WatchHistoryEntry(
            videoId: "vid_alpha_01",
            watchedAt: 1_765_899_100,
            progressSec: 420,
            percentWatched: 95,
            allowReplay: false,
            source: .local
        )
        let watch2 = WatchHistoryEntry(
            videoId: "vid_beta_02",
            watchedAt: 1_765_899_800,
            progressSec: 120,
            percentWatched: 100,
            allowReplay: true,
            source: .tvos
        )
        try await storeA.upsertWatchHistoryBatch([watch1, watch2])

        // Device A status before push should report all 8 pending durable records:
        // 2 themes + 1 themeChannel + 1 blockedChannel + 1 themeExclusion + 1 settings + 2 watch entries.
        let statusBeforePush = await syncA.syncStatus()
        #expect(statusBeforePush.isEnabled == true)
        #expect(statusBeforePush.accountAvailable == true)
        #expect(statusBeforePush.pendingChangesCount == 8)
        #expect(statusBeforePush.lastSyncedAt == nil)

        // Device A pushes to shared private zone.
        let pushStatus = try await syncA.pushLocalChanges()
        #expect(pushStatus.isEnabled == true)
        #expect(pushStatus.accountAvailable == true)
        #expect(pushStatus.lastSyncedAt == 1_765_900_000)
        #expect(pushStatus.pendingChangesCount == 0)
        #expect(pushStatus.lastError == nil)

        // Verify persisted metadata keys on Device A.
        let savedLastSync = try await storeA.fetchSetting(key: CloudSyncMetadataKey.lastSyncedAt)
        let savedTimestamps = try await storeA.fetchSetting(key: CloudSyncMetadataKey.recordTimestamps)
        #expect(savedLastSync != nil)
        #expect(savedTimestamps != nil)

        // Empty Device B pulls from shared transport (zero pre-existing channels or themes — tests FK ordering).
        let pullStatus = try await syncB.pullRemoteChanges()
        #expect(pullStatus.isEnabled == true)
        #expect(pullStatus.accountAvailable == true)
        #expect(pullStatus.lastSyncedAt == 1_765_900_050)
        #expect(pullStatus.pendingChangesCount == 0)
        #expect(pullStatus.lastError == nil)

        // Verify persisted change token on Device B.
        let savedTokenB = try await storeB.fetchSetting(key: CloudSyncMetadataKey.changeToken)
        #expect(savedTokenB != nil)

        // Assert every durable entity converged identically on Device B.
        let themesB = try await storeB.fetchAllThemes()
        #expect(themesB == [techTheme, spaceTheme])

        let techChannelsB = try await storeB.fetchChannelIds(forTheme: techTheme.themeId)
        #expect(techChannelsB == [subscribedChannel.channelId])

        let blockedB = try await storeB.fetchBlockedChannels()
        #expect(blockedB.count == 1)
        #expect(blockedB.first?.channelId == blockedChannel.channelId)
        #expect(blockedB.first?.title == blockedChannel.title)
        #expect(blockedB.first?.isBlocked == true)

        let exclusionsB = try await storeB.fetchAllThemeExclusions()
        #expect(exclusionsB == [ThemeExcludedChannel(themeId: techTheme.themeId, channelId: mutedChannel.channelId, excludedAt: 1_765_899_500)])

        let settingsB = try await storeB.fetchCurationSettings()
        #expect(settingsB == customSettings)

        let watchHistoryB = try await storeB.fetchAllWatchHistory()
        #expect(Set(watchHistoryB) == Set([watch1, watch2]))

        // Subsequent pull with saved token should receive zero deltas and keep pendingChangesCount == 0.
        let secondPullStatus = try await syncB.pullRemoteChanges()
        #expect(secondPullStatus.pendingChangesCount == 0)
    }

    @Test("syncNow pushes local changes and pulls remote changes in one round-trip")
    func syncNowBidirectional() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clockA = FixedClock(nowUnix: 1_765_910_000)
        let clockB = FixedClock(nowUnix: 1_765_910_010)

        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)

        // Device A creates Theme 1, Device B creates Theme 2 independently.
        let themeA = TestFixtures.theme(id: "theme-a", channelNumber: 1, name: "From Mac A")
        let themeB = TestFixtures.theme(id: "theme-b", channelNumber: 2, name: "From Apple TV B")
        try await storeA.upsertTheme(themeA)
        try await storeB.upsertTheme(themeB)

        _ = try await syncA.syncNow()
        let statusB = try await syncB.syncNow()
        #expect(statusB.pendingChangesCount == 0)

        // Device B should already have both themes right after its syncNow().
        let themesOnB = try await storeB.fetchAllThemes()
        #expect(Set(themesOnB) == Set([themeA, themeB]))

        // Device A runs syncNow() and receives Theme 2 from Device B.
        clockA.advance(by: 20)
        let statusA2 = try await syncA.syncNow()
        #expect(statusA2.pendingChangesCount == 0)
        let themesOnA = try await storeA.fetchAllThemes()
        #expect(Set(themesOnA) == Set([themeA, themeB]))
    }

    // MARK: - LWW Conflict Resolution

    @Test("LWW conflict resolution: newer updatedAt wins in both directions and stale remote never overwrites newer local")
    func lastWriteWinsBidirectionalAndStaleProtection() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clockA = FixedClock(nowUnix: 1_000)
        let clockB = FixedClock(nowUnix: 1_000)

        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)

        // 1. Initial common state at t = 1000.
        let baseTheme = TestFixtures.theme(id: "theme-lww", channelNumber: 3, name: "Initial Name")
        try await storeA.upsertTheme(baseTheme)
        _ = try await syncA.syncNow()
        _ = try await syncB.syncNow()
        #expect(try await storeB.fetchTheme(id: "theme-lww")?.name == "Initial Name")

        // 2. Device A makes a NEWER edit at t = 2000 and pushes.
        clockA.set(nowUnix: 2_000)
        var themeFromA = baseTheme
        themeFromA.name = "Winner From A (2000)"
        try await storeA.upsertTheme(themeFromA)
        _ = try await syncA.pushLocalChanges()

        // 3. Device B makes an OLDER uncommitted edit at t = 1500 and pulls -> A (2000) MUST win over B (1500).
        clockB.set(nowUnix: 1_500)
        var olderLocalB = baseTheme
        olderLocalB.name = "Older Local B (1500)"
        try await storeB.upsertTheme(olderLocalB)
        _ = try await syncB.pullRemoteChanges()
        #expect(try await storeB.fetchTheme(id: "theme-lww")?.name == "Winner From A (2000)")

        // 4. Reverse direction: Device B makes an even NEWER uncommitted edit at t = 3000.
        clockB.set(nowUnix: 3_000)
        var newerLocalB = baseTheme
        newerLocalB.name = "Newer Local B (3000)"
        try await storeB.upsertTheme(newerLocalB)

        // Inject a STALE remote record (t = 2500) into the transport (bypassing server LWW so B actually receives it).
        var staleRemoteTheme = baseTheme
        staleRemoteTheme.name = "Stale Remote (2500)"
        await transport.seedRecords(
            [.theme(staleRemoteTheme, updatedAt: 2_500)],
            bypassLWW: true
        )

        // Device B pulls: stale remote (2500) MUST NOT overwrite newer uncommitted local edit (3000)!
        let pullStatusB = try await syncB.pullRemoteChanges()
        #expect(try await storeB.fetchTheme(id: "theme-lww")?.name == "Newer Local B (3000)")
        // Because local edit at 3000 hasn't been pushed yet, it remains pending.
        #expect(pullStatusB.pendingChangesCount == 1)

        // Now Device B pushes its t = 3000 edit -> beats t = 2500 on transport and syncs to Device A.
        _ = try await syncB.pushLocalChanges()
        clockA.set(nowUnix: 3_100)
        _ = try await syncA.pullRemoteChanges()
        #expect(try await storeA.fetchTheme(id: "theme-lww")?.name == "Newer Local B (3000)")

        // 5. Already-pushed local record at t = 3000 must NOT be overwritten by a stale remote at t = 2999.
        var staleOlderRemote = baseTheme
        staleOlderRemote.name = "Stale Remote (2999)"
        await transport.seedRecords(
            [.theme(staleOlderRemote, updatedAt: 2_999)],
            bypassLWW: true
        )
        _ = try await syncB.pullRemoteChanges()
        #expect(try await storeB.fetchTheme(id: "theme-lww")?.name == "Newer Local B (3000)")

        // Equal-timestamp conflict at t = 3000 converges deterministically via unified total-order winsLWW.
        var equalTimestampRemote = baseTheme
        equalTimestampRemote.name = "Equal Timestamp Remote (3000)"
        let localEnvelope = CloudSyncRecordEnvelope.theme(newerLocalB, updatedAt: 3_000)
        let equalRemoteEnvelope = CloudSyncRecordEnvelope.theme(equalTimestampRemote, updatedAt: 3_000)
        let expectedTieWinner = equalRemoteEnvelope.winsLWW(over: localEnvelope)
            ? equalTimestampRemote.name
            : newerLocalB.name
        await transport.seedRecords([equalRemoteEnvelope], bypassLWW: true)
        _ = try await syncB.pullRemoteChanges()
        _ = try await syncA.pullRemoteChanges()
        #expect(try await storeB.fetchTheme(id: "theme-lww")?.name == expectedTieWinner)
        #expect(try await storeA.fetchTheme(id: "theme-lww")?.name == expectedTieWinner)
    }

    @Test("LWW conflict resolution works for CurationSettings and WatchHistory allowReplay updates")
    func lwwSettingsAndWatchHistory() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clockA = FixedClock(nowUnix: 5_000)
        let clockB = FixedClock(nowUnix: 5_000)

        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)

        // Device A saves settings at t = 4000, Device B saves settings at t = 4500.
        let settingsA = CurationSettings(viewPriority: .low, recencyWindow: .pastWeek)
        let settingsB = CurationSettings(viewPriority: .maximum, recencyWindow: .allTime)
        try await storeA.saveCurationSettings(settingsA, updatedAt: 4_000)
        try await storeB.saveCurationSettings(settingsB, updatedAt: 4_500)

        _ = try await syncA.pushLocalChanges()
        _ = try await syncB.syncNow()
        _ = try await syncA.pullRemoteChanges()

        // Both devices converge to settingsB (4500 > 4000).
        #expect(try await storeA.fetchCurationSettings() == settingsB)
        #expect(try await storeB.fetchCurationSettings() == settingsB)

        // Watch history entry toggled with allowReplay (same watchedAt) must still bump LWW timestamp and sync.
        let initialWatch = WatchHistoryEntry(
            videoId: "vid_replay_test",
            watchedAt: 4_100,
            progressSec: 500,
            percentWatched: 100,
            allowReplay: false,
            source: .local
        )
        try await storeA.upsertWatchHistory(initialWatch)
        _ = try await syncA.pushLocalChanges()
        _ = try await syncB.pullRemoteChanges()
        #expect(try await storeB.fetchWatchHistory(videoId: "vid_replay_test")?.allowReplay == false)

        clockA.advance(by: 60)
        try await storeA.setAllowReplay(videoId: "vid_replay_test", allowReplay: true)
        _ = try await syncA.pushLocalChanges()
        _ = try await syncB.pullRemoteChanges()
        #expect(try await storeB.fetchWatchHistory(videoId: "vid_replay_test")?.allowReplay == true)
    }

    // MARK: - Tombstone Deletion Propagation

    @Test("Tombstones propagate theme deletion, blocklist restore, theme-exclusion restore, channel removal, and watch deletion")
    func tombstonePropagationAcrossAllEntities() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clockA = FixedClock(nowUnix: 10_000)
        let clockB = FixedClock(nowUnix: 10_000)

        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)

        // Device B starts with rich local metadata on a channel to verify unblock preserves it.
        let richChannelB = Channel(
            channelId: "UC_BLOCK_ME",
            title: "Creator With Metadata",
            handle: "@creatormeta",
            thumbnailURL: "https://example.com/thumb.jpg",
            isSubscribed: true,
            isBlocked: false,
            medianViews: 250_000,
            rssETag: "etag-123"
        )
        try await storeB.upsertChannel(richChannelB)

        // Seed Device A with records across every type.
        let keepTheme = TestFixtures.theme(id: "theme-keep", channelNumber: 1, name: "Keep Me")
        let deleteTheme = TestFixtures.theme(id: "theme-delete", channelNumber: 2, name: "Delete Me")
        let chanKeep = TestFixtures.channel(id: "UC_KEEP", title: "Assigned Creator")
        let chanMute = TestFixtures.channel(id: "UC_MUTE", title: "Muted Creator")
        let chanBlock = TestFixtures.channel(id: "UC_BLOCK_ME", title: "Creator With Metadata", isBlocked: true)

        try await storeA.upsertChannels([chanKeep, chanMute, chanBlock])
        try await storeA.upsertTheme(keepTheme)
        try await storeA.upsertTheme(deleteTheme)
        try await storeA.assignChannel(chanKeep.channelId, toTheme: keepTheme.themeId)
        try await storeA.assignChannel(chanKeep.channelId, toTheme: deleteTheme.themeId)
        try await storeA.excludeChannel(chanMute.channelId, fromTheme: keepTheme.themeId, excludedAt: 10_000)
        try await storeA.upsertWatchHistory(
            WatchHistoryEntry(videoId: "vid_drop", watchedAt: 10_000, progressSec: 300, percentWatched: 100, source: .local)
        )

        _ = try await syncA.pushLocalChanges()
        _ = try await syncB.pullRemoteChanges()

        // Confirm Device B received all active state and preserved local metadata on UC_BLOCK_ME.
        #expect(try await storeB.fetchTheme(id: deleteTheme.themeId) != nil)
        #expect(try await storeB.fetchChannelIds(forTheme: keepTheme.themeId) == [chanKeep.channelId])
        #expect(try await storeB.fetchExcludedChannelIds(forTheme: keepTheme.themeId) == [chanMute.channelId])
        #expect(try await storeB.fetchWatchHistory(videoId: "vid_drop") != nil)
        let blockedOnB = try #require(try await storeB.fetchChannel(id: "UC_BLOCK_ME"))
        #expect(blockedOnB.isBlocked == true)
        #expect(blockedOnB.isSubscribed == true)
        #expect(blockedOnB.medianViews == 250_000)
        #expect(blockedOnB.rssETag == "etag-123")

        // Now perform deletions & restores on Device A at t = 10_500.
        clockA.advance(by: 500)
        clockB.advance(by: 500)
        try await storeA.deleteTheme(themeId: deleteTheme.themeId)
        try await storeA.removeChannel(chanKeep.channelId, fromTheme: keepTheme.themeId)
        try await storeA.removeExcludedChannel(chanMute.channelId, fromTheme: keepTheme.themeId)
        try await storeA.setChannelBlocked(channelId: "UC_BLOCK_ME", isBlocked: false)
        try await storeA.deleteWatchHistory(videoId: "vid_drop")

        _ = try await syncA.pushLocalChanges()
        let pullAfterDelete = try await syncB.pullRemoteChanges()
        #expect(pullAfterDelete.pendingChangesCount == 0)

        // Verify all tombstones propagated cleanly to Device B.
        #expect(try await storeB.fetchTheme(id: deleteTheme.themeId) == nil)
        #expect(try await storeB.fetchTheme(id: keepTheme.themeId) != nil)
        #expect(try await storeB.fetchChannelIds(forTheme: keepTheme.themeId).isEmpty)
        #expect(try await storeB.fetchExcludedChannelIds(forTheme: keepTheme.themeId).isEmpty)
        #expect(try await storeB.fetchBlockedChannels().isEmpty)
        #expect(try await storeB.fetchWatchHistory(videoId: "vid_drop") == nil)

        let restoredOnB = try #require(try await storeB.fetchChannel(id: "UC_BLOCK_ME"))
        #expect(restoredOnB.isBlocked == false)
        #expect(restoredOnB.isSubscribed == true)
        #expect(restoredOnB.medianViews == 250_000)

        // Re-blocking a previously unblocked channel later must propagate again.
        clockA.advance(by: 500)
        clockB.advance(by: 500)
        try await storeA.setChannelBlocked(channelId: "UC_BLOCK_ME", isBlocked: true)
        _ = try await syncA.pushLocalChanges()
        _ = try await syncB.pullRemoteChanges()
        #expect(try await storeB.fetchChannel(id: "UC_BLOCK_ME")?.isBlocked == true)
    }

    // MARK: - FK Ordering & Channel Number Swap Safety

    @Test("Handles theme channel-number swaps and orphan child records without SQLite constraint failures")
    func channelNumberSwapAndOrphanSafety() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clock = FixedClock(nowUnix: 20_000)

        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clock)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clock)

        var theme1 = TestFixtures.theme(id: "t-one", channelNumber: 1, name: "Channel One")
        var theme2 = TestFixtures.theme(id: "t-two", channelNumber: 2, name: "Channel Two")
        try await storeA.upsertTheme(theme1)
        try await storeA.upsertTheme(theme2)
        _ = try await syncA.pushLocalChanges()
        _ = try await syncB.pullRemoteChanges()

        // Swap channel numbers on Device A (via temp slot to respect local UNIQUE constraint).
        clock.advance(by: 100)
        theme1.channelNumber = 999
        try await storeA.upsertTheme(theme1)
        theme2.channelNumber = 1
        try await storeA.upsertTheme(theme2)
        theme1.channelNumber = 2
        try await storeA.upsertTheme(theme1)

        // Also seed an orphan themeChannel pointing to a non-existent theme to verify graceful skipping.
        await transport.seedRecords([
            .themeChannel(ThemeChannel(themeId: "non-existent-theme", channelId: "UC_ORPHAN"), updatedAt: 20_100)
        ])

        _ = try await syncA.pushLocalChanges()
        _ = try await syncB.pullRemoteChanges()

        #expect(try await storeB.fetchTheme(id: "t-one")?.channelNumber == 2)
        #expect(try await storeB.fetchTheme(id: "t-two")?.channelNumber == 1)
    }

    // MARK: - Disabled Sync & Unavailable iCloud Account

    @Test("When cloudKitSyncEnabled is false, returns clean disabled status without hitting transport")
    func disabledSyncSkipsTransportCompletely() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport(accountAvailable: true)
        let clock = FixedClock(nowUnix: 30_000)
        let sync = CloudSyncService(store: store, transport: transport, clock: clock)

        var disabledSettings = CurationSettings()
        disabledSettings.cloudKitSyncEnabled = false
        try await store.saveCurationSettings(disabledSettings, updatedAt: 30_000)
        try await store.upsertTheme(TestFixtures.theme(id: "local-only", channelNumber: 5, name: "Local Only"))

        let status1 = await sync.syncStatus()
        let status2 = try await sync.pushLocalChanges()
        let status3 = try await sync.pullRemoteChanges()
        let status4 = try await sync.syncNow()

        for status in [status1, status2, status3, status4] {
            #expect(status.isEnabled == false)
            #expect(status.accountAvailable == false)
            #expect(status.pendingChangesCount == 0)
            #expect(status.lastError == nil)
        }

        // Transport must never have been touched.
        #expect(await transport.availabilityCheckCount() == 0)
        #expect(await transport.pushCallCount() == 0)
        #expect(await transport.pullCallCount() == 0)
        #expect(await transport.allStoredRecords().isEmpty)
    }

    @Test("Handles unavailable iCloud account cleanly and resumes syncing once account returns")
    func unavailableAccountAndRecovery() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport(accountAvailable: false)
        let clock = FixedClock(nowUnix: 40_000)
        let sync = CloudSyncService(store: store, transport: transport, clock: clock)

        try await store.upsertTheme(TestFixtures.theme(id: "queued-theme", channelNumber: 8, name: "Queued"))

        let status = await sync.syncStatus()
        #expect(status.isEnabled == true)
        #expect(status.accountAvailable == false)
        #expect(status.pendingChangesCount == 1)

        let syncResult = try await sync.syncNow()
        #expect(syncResult.isEnabled == true)
        #expect(syncResult.accountAvailable == false)
        #expect(syncResult.pendingChangesCount == 1)
        #expect(syncResult.lastError != nil)
        #expect(syncResult.lastSyncedAt == nil)
        #expect(await transport.pushCallCount() == 0)
        #expect(await transport.pullCallCount() == 0)

        // iCloud account becomes available -> syncNow succeeds and clears lastError & pending count.
        await transport.setAccountAvailable(true)
        let recoveredStatus = try await sync.syncNow()
        #expect(recoveredStatus.isEnabled == true)
        #expect(recoveredStatus.accountAvailable == true)
        #expect(recoveredStatus.pendingChangesCount == 0)
        #expect(recoveredStatus.lastError == nil)
        #expect(recoveredStatus.lastSyncedAt == 40_000)
        #expect(await transport.storedRecord(named: "theme:queued-theme") != nil)
    }

    // MARK: - Persistence Across Service Restarts & Error Recovery

    @Test("Restores sync metadata across CloudSyncService restarts and records transport errors")
    func metadataPersistenceAcrossRestartAndErrors() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport(accountAvailable: true)
        let clock = FixedClock(nowUnix: 50_000)

        let theme = TestFixtures.theme(id: "persist-theme", channelNumber: 6, name: "Persistent")
        try await store.upsertTheme(theme)

        do {
            let syncSession1 = CloudSyncService(store: store, transport: transport, clock: clock)
            let result = try await syncSession1.syncNow()
            #expect(result.lastSyncedAt == 50_000)
            #expect(result.pendingChangesCount == 0)
        }

        // Simulate app relaunch with a brand-new CloudSyncService attached to the same SQLite store.
        clock.advance(by: 120)
        let syncSession2 = CloudSyncService(store: store, transport: transport, clock: clock)
        let restartedStatus = await syncSession2.syncStatus()
        #expect(restartedStatus.lastSyncedAt == 50_000)
        #expect(restartedStatus.pendingChangesCount == 0)

        // Deleting locally after restart must still emit a tombstone.
        try await store.deleteTheme(themeId: theme.themeId)
        let pendingAfterDelete = await syncSession2.syncStatus()
        #expect(pendingAfterDelete.pendingChangesCount == 1)

        // Simulate a transient transport failure -> error is thrown and surfaced in syncStatus().
        await transport.setSimulatedFailure(.syncError("Simulated CloudKit 503"))
        do {
            _ = try await syncSession2.pushLocalChanges()
            Issue.record("Expected simulated transport failure to throw.")
        } catch let error as DomainError {
            #expect(error == .syncError("Simulated CloudKit 503"))
        }

        let errorStatus = await syncSession2.syncStatus()
        #expect(errorStatus.lastError?.contains("Simulated CloudKit 503") == true)
        #expect(errorStatus.pendingChangesCount == 1)

        // Clear simulated error -> push succeeds and stores tombstone.
        await transport.setSimulatedFailure(nil)
        let recovered = try await syncSession2.pushLocalChanges()
        #expect(recovered.lastError == nil)
        #expect(recovered.pendingChangesCount == 0)
        #expect(await transport.storedRecord(named: "theme:persist-theme")?.isDeleted == true)
    }

    @Test("Respects externally persisted cloud_sync_record_timestamps during LWW pull resolution")
    func externallyPersistedRecordTimestampsLWW() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clock = FixedClock(nowUnix: 90_000)
        let sync = CloudSyncService(store: store, transport: transport, clock: clock)

        let localTheme = TestFixtures.theme(id: "seeded-theme", channelNumber: 3, name: "Seeded Local")
        try await store.upsertTheme(localTheme)

        // Pre-seed cloud_sync_record_timestamps directly at t = 60_000 without snapshots.
        let seededTimestampsJSON = #"{"theme:seeded-theme":60000}"#
        try await store.saveSetting(
            key: CloudSyncMetadataKey.recordTimestamps,
            valueJSON: seededTimestampsJSON,
            updatedAt: 60_000
        )

        // Stale remote at t = 55_000 must be ignored.
        var staleTheme = localTheme
        staleTheme.name = "Stale Remote (55000)"
        await transport.seedRecords([.theme(staleTheme, updatedAt: 55_000)], bypassLWW: true)
        _ = try await sync.pullRemoteChanges()
        #expect(try await store.fetchTheme(id: "seeded-theme")?.name == "Seeded Local")

        // Newer remote at t = 65_000 must win even though clock is at 90_000.
        var newerTheme = localTheme
        newerTheme.name = "Newer Remote (65000)"
        await transport.seedRecords([.theme(newerTheme, updatedAt: 65_000)], bypassLWW: true)
        _ = try await sync.pullRemoteChanges()
        #expect(try await store.fetchTheme(id: "seeded-theme")?.name == "Newer Remote (65000)")
    }

    @Test("InMemoryCloudSyncTransport rejects malformed change tokens with DomainError.syncError")
    func inMemoryTransportInvalidTokenError() async {
        let transport = InMemoryCloudSyncTransport()
        let corruptToken = Data("not-json-token".utf8)
        do {
            _ = try await transport.pullRecords(sinceToken: corruptToken)
            Issue.record("Expected corrupt token to throw DomainError.syncError")
        } catch let error as DomainError {
            if case .syncError = error {
                // Expected.
            } else {
                Issue.record("Expected DomainError.syncError, got \(error)")
            }
        } catch {
            Issue.record("Expected DomainError.syncError, got \(error)")
        }
    }

    @Test("Pull-before-push prevents fresh 2nd-Mac starter-theme defaults from overwriting Mac 1 customizations or resurrecting tombstones")
    func pullBeforePushProtectsAgainstFreshSecondMacStarterDefaults() async throws {
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let transport = InMemoryCloudSyncTransport()
        let clockA = FixedClock(nowUnix: 1_000)
        let clockB = FixedClock(nowUnix: 5_000) // Mac 2 boots much later than Mac 1!

        let syncA = CloudSyncService(store: storeA, transport: transport, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: transport, clock: clockB)

        // Mac 1 starts with two starter themes, customizes one, deletes the other, and customizes settings.
        let starterTechA = TestFixtures.theme(id: "starter-tech-hardware", channelNumber: 4, name: "Mac 1 Custom Tech")
        let starterGamingA = TestFixtures.theme(id: "starter-gaming", channelNumber: 6, name: "Gaming")
        try await storeA.upsertTheme(starterTechA)
        try await storeA.upsertTheme(starterGamingA)
        var settingsA = CurationSettings()
        settingsA.viewPriority = .low
        settingsA.preferSubscribedRatio = 0.90
        try await storeA.saveCurationSettings(settingsA, updatedAt: 1_000)
        _ = try await syncA.syncNow()

        // Mac 1 deletes starter-gaming at t = 1_500 -> emits tombstone.
        clockA.set(nowUnix: 1_500)
        try await storeA.deleteTheme(themeId: starterGamingA.themeId)
        _ = try await syncA.syncNow()

        // Fresh Mac 2 boots at t = 5_000 and seeds untouched starter defaults (as StarterThemesCatalog.seedIfEmpty does).
        try await storeB.upsertTheme(TestFixtures.theme(id: "starter-tech-hardware", channelNumber: 4, name: "Tech & Hardware"))
        try await storeB.upsertTheme(TestFixtures.theme(id: "starter-gaming", channelNumber: 6, name: "Gaming"))
        try await storeB.upsertTheme(TestFixtures.theme(id: "starter-cooking", channelNumber: 8, name: "Cooking"))
        var defaultStarterSettings = CurationSettings()
        defaultStarterSettings.perThemeAudioOverrides["starter-music"] = .attenuateOnly
        try await storeB.saveCurationSettings(defaultStarterSettings, updatedAt: 5_000)

        // Mac 2 runs regular syncNow() -> must pull Mac 1's state BEFORE pushing!
        let statusB = try await syncB.syncNow()
        #expect(statusB.accountAvailable == true)
        #expect(statusB.pendingChangesCount == 0)

        // Mac 2 must adopt Mac 1's customized starter theme, delete Mac 1's tombstoned theme,
        // drop untouched extra starter theme, and adopt Mac 1's custom settings.
        let themesB = try await storeB.fetchAllThemes()
        #expect(themesB.map(\.themeId) == ["starter-tech-hardware"])
        #expect(themesB.first?.name == "Mac 1 Custom Tech")
        #expect(try await storeB.fetchCurationSettings() == settingsA)

        // Verify shared transport was NOT overwritten by Mac 2's defaults or resurrected tombstones.
        let remoteGaming = try #require(await transport.storedRecord(named: "theme:starter-gaming"))
        #expect(remoteGaming.isDeleted == true)
        if case .theme(let remoteTech) = await transport.storedRecord(named: "theme:starter-tech-hardware")?.payload {
            #expect(remoteTech.name == "Mac 1 Custom Tech")
        } else {
            Issue.record("Expected remote theme:starter-tech-hardware record.")
        }
    }

    @Test("applyThemeUpserts resolves collisions atomically, dirty timestamps prevent stale overwrites, and ties converge via winsLWW")
    func atomicThemeCollisionsTrueDirtyTimestampsAndEqualTimestampConvergence() async throws {
        // 1. Atomic theme upsert when Theme B holds channel 4 (and stays at 4) while higher-priority Theme A targets 4
        let store1 = try SQLiteDatabaseStore(inMemory: true)
        let transport1 = InMemoryCloudSyncTransport()
        let clock1 = FixedClock(nowUnix: 50_000)
        let sync1 = CloudSyncService(store: store1, transport: transport1, clock: clock1)

        try await store1.upsertTheme(Theme(themeId: "t-b", channelNumber: 4, name: "B Local", sortOrder: 2))
        await transport1.seedRecords([
            .theme(Theme(themeId: "t-a", channelNumber: 4, name: "A Remote", sortOrder: 1), updatedAt: 50_100),
            .theme(Theme(themeId: "t-b", channelNumber: 4, name: "B Remote", sortOrder: 2), updatedAt: 50_100)
        ])
        _ = try await sync1.restoreFromRemote()
        let themesAfter = try await store1.fetchAllThemes()
        #expect(themesAfter.count == 2)
        #expect(themesAfter.allSatisfy { $0.channelNumber > 0 })
        #expect(Set(themesAfter.map(\.channelNumber)).count == 2)

        // 2. True dirty timestamps: Mac A edits offline at 10:00 (10_000), Mac B edits at 14:00 (14_000) & syncs,
        //    Mac A wakes up at 17:00 (17_000) and syncs -> Mac B's 14:00 edit MUST win over Mac A's 10:00 offline edit!
        let clockA = FixedClock(nowUnix: 10_000)
        let clockB = FixedClock(nowUnix: 14_000)
        let storeA = try SQLiteDatabaseStore(inMemory: true, clock: clockA)
        let storeB = try SQLiteDatabaseStore(inMemory: true, clock: clockB)
        let shared = InMemoryCloudSyncTransport()
        let syncA = CloudSyncService(store: storeA, transport: shared, clock: clockA)
        let syncB = CloudSyncService(store: storeB, transport: shared, clock: clockB)

        // Initial synced baseline at t = 9_000
        clockA.set(nowUnix: 9_000)
        try await storeA.upsertTheme(TestFixtures.theme(id: "t-shared", channelNumber: 1, name: "Baseline"))
        _ = try await syncA.syncNow()
        clockB.set(nowUnix: 9_000)
        _ = try await syncB.syncNow()

        // Mac A edits offline at t = 10_000
        clockA.set(nowUnix: 10_000)
        try await storeA.upsertTheme(TestFixtures.theme(id: "t-shared", channelNumber: 1, name: "Mac A 10AM Offline"))

        // Mac B edits at t = 14_000 and syncs
        clockB.set(nowUnix: 14_000)
        try await storeB.upsertTheme(TestFixtures.theme(id: "t-shared", channelNumber: 1, name: "Mac B 2PM Newer"))
        _ = try await syncB.syncNow()

        // Mac A wakes up at t = 17_000 and syncs -> must adopt Mac B's 2PM edit instead of stamping 10AM edit with 5PM!
        clockA.set(nowUnix: 17_000)
        _ = try await syncA.syncNow()
        #expect(try await storeA.fetchTheme(id: "t-shared")?.name == "Mac B 2PM Newer")

        // 3. Unified total-order LWW tie-breaking: exactly one of two distinct equal-timestamp envelopes wins!
        let env1 = CloudSyncRecordEnvelope.theme(TestFixtures.theme(id: "t-tie", channelNumber: 1, name: "Alpha"), updatedAt: 77_000)
        let env2 = CloudSyncRecordEnvelope.theme(TestFixtures.theme(id: "t-tie", channelNumber: 1, name: "Beta"), updatedAt: 77_000)
        #expect(env1.winsLWW(over: env2) != env2.winsLWW(over: env1))
        #expect(env1.winsLWW(over: env1) == false)
    }
}
