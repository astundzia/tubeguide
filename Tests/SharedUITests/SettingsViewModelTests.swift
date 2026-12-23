import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("SettingsViewModel")
@MainActor
struct SettingsViewModelTests {
    @Test("load hydrates settings, blocked channels, theme exclusions with resolved names, quota, and cloud sync status")
    func loadHydratesAllState() async throws {
        let env = try await SeededGuideEnvironment.make()

        // Seed custom settings, blocked channel, theme exclusion, and quota usage
        var custom = CurationSettings()
        custom.viewPriority = .maximum
        custom.preferSubscribedRatio = 0.60
        try await env.store.saveCurationSettings(custom, updatedAt: env.clock.nowUnix)
        try await env.store.setChannelBlocked(channelId: "UC_TECH_4", isBlocked: true)
        try await env.store.excludeChannel("UC_TECH_2", fromTheme: "theme-tech", excludedAt: env.clock.nowUnix)

        // Compute expected UTC date key for 1_765_900_000 (2025-12-16 UTC)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let comps = utc.dateComponents([.year, .month, .day], from: env.clock.nowDate)
        let dateKey = String(format: "%04d-%02d-%02d", comps.year!, comps.month!, comps.day!)
        _ = try await env.store.recordQuotaUsage(dateKey: dateKey, units: 250, isSearch: true)

        let cloudMock = MockCloudSyncService(
            status: CloudSyncStatus(isEnabled: true, accountAvailable: true, lastSyncedAt: 1_765_899_000, pendingChangesCount: 3)
        )
        let vm = SettingsViewModel(
            store: env.store,
            scheduler: env.scheduler,
            cloudSync: cloudMock,
            clock: env.clock
        )

        await vm.load()

        #expect(vm.errorMessage == nil)
        #expect(vm.isBusy == false)
        #expect(vm.settings.viewPriority == .maximum)
        #expect(vm.settings.preferSubscribedRatio == 0.60)
        #expect(vm.hasPendingRebuildChanges == false)

        #expect(vm.blockedChannels.map(\.channelId) == ["UC_TECH_4"])
        #expect(vm.themeExclusions.count == 1)
        let exclusionItem = try #require(vm.themeExclusions.first)
        #expect(exclusionItem.exclusion.channelId == "UC_TECH_2")
        #expect(exclusionItem.exclusion.themeId == "theme-tech")
        #expect(exclusionItem.channelTitle == "Kernel Craft")
        #expect(exclusionItem.themeName == "Tech & Hardware")

        #expect(vm.quotaStatus.dateKey == dateKey)
        #expect(vm.quotaStatus.totalUnitsUsed == 250)
        #expect(vm.quotaStatus.searchUnitsUsed == 250)
        #expect(vm.cloudSyncStatus.accountAvailable == true)
        #expect(vm.cloudSyncStatus.pendingChangesCount == 3)
    }

    @Test("saveSettings auto-saves and flags rebuild changes; saveAndApplyToLiveGuide rebuilds EPG and clears pending flag")
    func autoSaveAndApplyToLiveGuide() async throws {
        let env = try await SeededGuideEnvironment.make()
        // Build an initial schedule and mark its first video watched
        try await env.scheduler.ensureRollingSchedule(now: env.clock.nowUnix)
        let initialSlots = try await env.store.fetchSlots(
            forTheme: "theme-tech",
            from: env.clock.nowUnix,
            to: env.clock.nowUnix + 3600
        )
        let firstVideoId = try #require(initialSlots.first?.videoId)
        try await env.store.upsertWatchHistory(
            WatchHistoryEntry(videoId: firstVideoId, watchedAt: env.clock.nowUnix, percentWatched: 100, source: .local)
        )

        let vm = SettingsViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()

        // Mutate curation setting and auto-save
        vm.settings.viewPriority = .off
        vm.settings.recencyWindow = .pastMonth
        await vm.saveSettings()

        let persisted = try await env.store.fetchCurationSettings()
        #expect(persisted.viewPriority == .off)
        #expect(persisted.recencyWindow == .pastMonth)
        #expect(vm.hasPendingRebuildChanges == true)

        // Apply to Live Guide -> rebuilds schedule (excluding newly watched video) and clears pending flag
        await vm.saveAndApplyToLiveGuide()

        #expect(vm.errorMessage == nil)
        #expect(vm.hasPendingRebuildChanges == false)

        let rebuiltSlots = try await env.store.fetchSlots(
            forTheme: "theme-tech",
            from: env.clock.nowUnix,
            to: env.clock.nowUnix + 3600
        )
        #expect(!rebuiltSlots.isEmpty)
        #expect(!rebuiltSlots.contains { $0.videoId == firstVideoId })
    }

    @Test("unblockChannel and unmuteChannel update SQLite and refresh observable lists")
    func unblockAndUnmuteChannels() async throws {
        let env = try await SeededGuideEnvironment.make()
        try await env.store.setChannelBlocked(channelId: "UC_TECH_3", isBlocked: true)
        try await env.store.excludeChannel("UC_TECH_2", fromTheme: "theme-tech", excludedAt: env.clock.nowUnix)

        let vm = SettingsViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()

        #expect(vm.blockedChannels.count == 1)
        #expect(vm.themeExclusions.count == 1)

        await vm.unblockChannel("UC_TECH_3")
        #expect(vm.blockedChannels.isEmpty)
        #expect((try await env.store.fetchChannel(id: "UC_TECH_3"))?.isBlocked == false)
        #expect(vm.hasPendingRebuildChanges == true)

        await vm.unmuteChannel("UC_TECH_2", fromTheme: "theme-tech")
        #expect(vm.themeExclusions.isEmpty)
        #expect((try await env.store.fetchExcludedChannelIds(forTheme: "theme-tech")).isEmpty)
    }

    @Test("triggerCloudSync, importTakeout, and backupDatabase update status and summaries")
    func cloudSyncTakeoutAndBackup() async throws {
        let env = try await SeededGuideEnvironment.make()
        let cloudMock = MockCloudSyncService()
        let expectedSummary = TakeoutImportSummary(
            totalEntries: 150,
            importedCount: 120,
            skippedDuplicates: 25,
            malformedCount: 5
        )
        let takeoutMock = MockTakeoutImporter(summary: expectedSummary)

        let vm = SettingsViewModel(
            store: env.store,
            scheduler: env.scheduler,
            cloudSync: cloudMock,
            takeoutImporter: takeoutMock,
            clock: env.clock
        )
        await vm.load()

        // Cloud Sync
        await vm.triggerCloudSync()
        #expect(vm.errorMessage == nil)
        #expect(vm.cloudSyncStatus.pendingChangesCount == 0)
        #expect(vm.cloudSyncStatus.lastSyncedAt == 1_765_900_500)
        #expect(await cloudMock.syncNowCallCount == 1)

        // Takeout Import
        let takeoutURL = URL(fileURLWithPath: "/tmp/tubeguide-watch-history.json")
        await vm.importTakeout(from: takeoutURL)
        #expect(vm.errorMessage == nil)
        #expect(vm.lastTakeoutSummary == expectedSummary)
        #expect(takeoutMock.importedURLs == [takeoutURL])
        #expect(vm.hasPendingRebuildChanges == true)

        // Database Backup
        let backupURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-settings-vm-backup-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: backupURL) }

        await vm.backupDatabase(to: backupURL)
        #expect(vm.errorMessage == nil)
        #expect(FileManager.default.fileExists(atPath: backupURL.path))

        let backupStore = try SQLiteDatabaseStore(url: backupURL)
        let backedUpThemes = try await backupStore.fetchAllThemes()
        #expect(backedUpThemes.count == 4)
    }

    @Test("load(preserveFeedback: true) retains hasPendingRebuildChanges and pre-existing errorMessage while saveSettings preserves audio overrides")
    func preservesPendingRebuildErrorAndAudioOverrides() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = SettingsViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()
        #expect(vm.hasPendingRebuildChanges == false)

        // Simulate ThemeEditor saving a per-theme audio override to SQLite.
        var withOverride = try await env.store.fetchCurationSettings()
        withOverride.perThemeAudioOverrides["theme-tech"] = .attenuateOnly
        try await env.store.saveCurationSettings(withOverride, updatedAt: env.clock.nowUnix + 1)

        // Mutate curation setting and auto-save -> flags pending rebuild without clobbering audio override.
        vm.settings.viewPriority = .maximum
        await vm.saveSettings()
        #expect(vm.hasPendingRebuildChanges == true)

        let storedAfterSave = try await env.store.fetchCurationSettings()
        #expect(storedAfterSave.viewPriority == .maximum)
        #expect(storedAfterSave.perThemeAudioOverrides["theme-tech"] == .attenuateOnly)

        // Tab switch / background reload must NOT erase pending rebuild flag or error message.
        vm.errorMessage = "Subscription sync failed"
        await vm.load(preserveFeedback: true)
        #expect(vm.hasPendingRebuildChanges == true)
        #expect(vm.errorMessage == "Subscription sync failed")
        #expect(vm.isBusy == false)

        // Reverting back to baseline clears pending rebuild flag cleanly.
        vm.settings.viewPriority = CurationSettings().viewPriority
        await vm.saveSettings()
        #expect(vm.hasPendingRebuildChanges == false)
    }

    @Test("SettingsViewModel saveAndApplyToLiveGuide and ThemeEditorViewModel updateDiscoveryQueries preserve concurrent overrides and drafts")
    func atomicSettingsSaveAndTargetedDiscoveryQueryUpdate() async throws {
        let env = try await SeededGuideEnvironment.make()
        let settingsVM = SettingsViewModel(
            store: env.store,
            scheduler: env.scheduler,
            clock: env.clock
        )
        let themeVM = ThemeEditorViewModel(
            store: env.store,
            scheduler: env.scheduler,
            clock: env.clock
        )
        await settingsVM.load()
        await themeVM.load()

        // Concurrent per-theme audio override + SettingsViewModel saveAndApplyToLiveGuide must preserve both writes.
        await themeVM.selectTheme("theme-tech")
        await themeVM.setThemeAudioOverride(.lateNightBoost)
        settingsVM.settings.sponsorBlockEnabled = false
        await settingsVM.saveAndApplyToLiveGuide()

        let persisted = try await env.store.fetchCurationSettings()
        #expect(persisted.sponsorBlockEnabled == false)
        #expect(persisted.perThemeAudioOverrides["theme-tech"] == .lateNightBoost)

        // updateDiscoveryQueries patches only discoveryQueries without touching persisted name/color.
        let beforeTheme = try #require(try await env.store.fetchTheme(id: "theme-tech"))
        await themeVM.updateDiscoveryQueries(forTheme: "theme-tech", queries: ["swift 6 concurrency", "apple silicon"])
        let afterTheme = try #require(try await env.store.fetchTheme(id: "theme-tech"))
        #expect(afterTheme.name == beforeTheme.name)
        #expect(afterTheme.colorHex == beforeTheme.colorHex)
        #expect(afterTheme.discoveryQueries == ["swift 6 concurrency", "apple silicon"])
    }

    @Test("SettingsViewModel hydrates showLessChannels, preserves channelShowLessLevels across saveSettings, resets frequency, and persists avoidLivestreamsAndReplays")
    func showLessChannelsAndAvoidLivestreamsSettings() async throws {
        let env = try await SeededGuideEnvironment.make()

        var initial = try await env.store.fetchCurationSettings()
        #expect(initial.avoidLivestreamsAndReplays == true)
        initial.channelShowLessLevels["UC_TECH_2"] = 2
        try await env.store.saveCurationSettings(initial, updatedAt: env.clock.nowUnix)

        let vm = SettingsViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()

        #expect(vm.settings.avoidLivestreamsAndReplays == true)
        #expect(vm.showLessChannels.count == 1)
        #expect(vm.showLessChannels.first?.channelId == "UC_TECH_2")
        #expect(vm.showLessChannels.first?.channelTitle == "Kernel Craft")
        #expect(vm.showLessChannels.first?.level == 2)

        // Simulate an external Show Less mutation while Settings is open, then save an unrelated setting -> must preserve it!
        var concurrent = try await env.store.fetchCurationSettings()
        concurrent.channelShowLessLevels["UC_TECH_3"] = 1
        try await env.store.saveCurationSettings(concurrent, updatedAt: env.clock.nowUnix + 1)

        vm.settings.avoidLivestreamsAndReplays = false
        await vm.saveSettings()

        let persisted = try await env.store.fetchCurationSettings()
        #expect(persisted.avoidLivestreamsAndReplays == false)
        #expect(persisted.channelShowLessLevels["UC_TECH_2"] == 2)
        #expect(persisted.channelShowLessLevels["UC_TECH_3"] == 1)
        #expect(vm.showLessChannels.count == 2)

        // Resetting one channel removes only that entry and flags rebuild
        await vm.resetShowLessChannel("UC_TECH_2")
        let afterReset = try await env.store.fetchCurationSettings()
        #expect(afterReset.channelShowLessLevels["UC_TECH_2"] == nil)
        #expect(afterReset.channelShowLessLevels["UC_TECH_3"] == 1)
        #expect(vm.showLessChannels.map(\.channelId) == ["UC_TECH_3"])
        #expect(vm.hasPendingRebuildChanges == true)
    }
}
