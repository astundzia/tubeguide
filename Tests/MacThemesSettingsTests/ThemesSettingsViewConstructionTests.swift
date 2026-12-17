import Foundation
import SwiftUI
import Testing
import TubeGuideDomain
import TubeGuideMacHistorySync
@testable import TubeGuideMacThemesSettings
import TubeGuideMacWebPlayer
import TubeGuidePersistence
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("Themes & Settings SwiftUI View Construction & Helpers")
@MainActor
struct ThemesSettingsViewConstructionTests {
    @Test("ThemesAndChannelsView constructs cleanly for empty and populated ThemeEditorViewModel")
    func themesAndChannelsViewConstruction() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let scheduler = MockEPGScheduler()
        let clock = FixedClock()
        let vm = ThemeEditorViewModel(store: store, scheduler: scheduler, clock: clock)

        let emptyView = ThemesAndChannelsView(viewModel: vm)
        _ = emptyView.body

        try await store.upsertChannel(TestFixtures.channel(id: "UC_1", title: "Hardware Lab"))
        _ = await vm.createTheme(name: "Tech & Hardware", colorHex: "#3B82F6", iconName: "cpu")
        await vm.load()

        let populatedView = ThemesAndChannelsView(viewModel: vm)
        _ = populatedView.body

        #expect(vm.themes.count == 1)
        #expect(vm.selectedTheme?.name == "Tech & Hardware")
    }

    @Test("SettingsRootView constructs cleanly across all 5 SettingsTab cases")
    func settingsRootViewAllFiveTabsConstruction() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let scheduler = MockEPGScheduler()
        let clock = FixedClock()
        let vm = SettingsViewModel(store: store, scheduler: scheduler, clock: clock)
        await vm.load()

        let sessionStore = WebPlayerSessionStore(dataStore: .nonPersistent())
        let historyService = BackgroundHistorySyncService(
            store: store,
            pageLoader: StubHistoryPageLoader(),
            clock: clock
        )
        let accountContext = SettingsAccountContext(
            oauthClientID: "1234567890-abcdefg.apps.googleusercontent.com",
            isOAuthSignedIn: true,
            accountEmail: "viewer@example.com"
        )

        #expect(accountContext.hasConfiguredClientID == true)
        #expect(accountContext.maskedClientID == "12345678...tent.com")

        for tab in SettingsTab.allCases {
            vm.selectedTab = tab
            let view = SettingsRootView(
                viewModel: vm,
                sessionStore: sessionStore,
                historySyncService: historyService,
                accountContext: accountContext
            )
            _ = view.body
        }

        #expect(SettingsTab.allCases.count == 5)
    }

    @Test("SponsorBlockStatsView constructs cleanly for empty and populated stats")
    func sponsorBlockStatsViewConstruction() {
        let emptyVM = SponsorBlockStatsViewModel()
        let emptyView = SponsorBlockStatsView(viewModel: emptyVM)
        _ = emptyView.body

        let populatedVM = SponsorBlockStatsViewModel(
            stats: [
                SponsorBlockStat(statId: 1, videoId: "v1", segmentUUID: "s1", category: .sponsor, savedSec: 55.0, skippedAt: 1_765_900_100),
                SponsorBlockStat(statId: 2, videoId: "v2", segmentUUID: "s2", category: .outro, savedSec: 25.0, skippedAt: 1_765_900_200)
            ],
            videoTitles: ["v1": "Video One", "v2": "Video Two"]
        )
        let populatedView = SponsorBlockStatsView(viewModel: populatedVM)
        _ = populatedView.body

        #expect(populatedVM.summary.totalSkipCount == 2)
    }

    @Test("WatchHistoryView constructs cleanly across filter pills")
    func watchHistoryViewConstruction() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertWatchHistory(
            WatchHistoryEntry(videoId: "vid_1", watchedAt: 1_765_900_100, progressSec: 300, percentWatched: 60, source: .local)
        )
        let vm = WatchHistoryViewModel(store: store)
        await vm.load()

        for filter in WatchHistoryViewModel.filterPills {
            vm.selectedSourceFilter = filter
            let view = WatchHistoryView(viewModel: vm)
            _ = view.body
        }

        #expect(WatchHistoryViewModel.filterPills.count == 5)
    }

    @Test("ThemeEditorPresets, ThemeAudioOverrideOption, RSSPollIntervalOption, and QuotaProgressMetrics behave deterministically")
    func presetsAndPureHelpers() {
        for swatch in ThemeEditorPresets.colorSwatches {
            #expect(HexColorParser.rgb(from: swatch.hex) != nil)
        }
        #expect(!ThemeEditorPresets.sfSymbols.isEmpty)

        // Round-trip every audio override option
        for option in ThemeAudioOverrideOption.allCases {
            #expect(ThemeAudioOverrideOption(audioMode: option.audioMode) == option)
        }
        #expect(ThemeAudioOverrideOption.inheritGlobal.audioMode == nil)
        #expect(ThemeAudioOverrideOption.attenuateOnly.audioMode == .attenuateOnly)

        // RSS poll interval matching
        #expect(RSSPollIntervalOption.closest(to: 900) == .fifteenMinutes)
        #expect(RSSPollIntervalOption.closest(to: 1800) == .thirtyMinutes)
        #expect(RSSPollIntervalOption.closest(to: 3600) == .sixtyMinutes)
        #expect(RSSPollIntervalOption.closest(to: 1200) == .fifteenMinutes)

        // Quota progress thresholds
        let normalMetrics = QuotaProgressMetrics(
            status: DailyQuotaStatus(dateKey: "2026-12-16", totalUnitsUsed: 2_500, searchUnitsUsed: 600)
        )
        #expect(normalMetrics.totalPercent == 25)
        #expect(normalMetrics.searchPercent == 20)
        #expect(normalMetrics.totalSeverity == .normal)
        #expect(normalMetrics.searchSeverity == .normal)

        let warningAndCritical = QuotaProgressMetrics(
            status: DailyQuotaStatus(dateKey: "2026-12-16", totalUnitsUsed: 8_000, searchUnitsUsed: 2_850)
        )
        #expect(warningAndCritical.totalSeverity == .warning)
        #expect(warningAndCritical.searchSeverity == .critical)

        // Default backup filename formatting
        let backupName = SettingsFilePanels.defaultBackupFileName(for: Date(timeIntervalSince1970: 1_765_900_000))
        #expect(backupName.hasPrefix("tubeguide-backup-"))
        #expect(backupName.hasSuffix(".sqlite"))
    }

    @Test("OAuthClientSetupGuideView content provides 6 Google Cloud Console steps and valid sample JSON")
    @MainActor
    func oauthSetupGuideContentAndViewConstruction() throws {
        #expect(OAuthSetupGuideContent.steps.count == 6)
        #expect(OAuthSetupGuideContent.requiredScope == "https://www.googleapis.com/auth/youtube.readonly")
        #expect(OAuthSetupGuideContent.cloudProjectURL.host == "console.cloud.google.com")
        #expect(OAuthSetupGuideContent.authBrandingURL.path.contains("branding"))
        #expect(OAuthSetupGuideContent.credentialsURL.path.contains("credentials"))

        let sampleData = Data(OAuthSetupGuideContent.sampleJSONSnippet.utf8)
        let jsonObject = try JSONSerialization.jsonObject(with: sampleData) as? [String: Any]
        #expect(jsonObject?["installed"] != nil)

        let view = OAuthClientSetupGuideView(
            expandedByDefault: true,
            isBusy: false,
            onImportJSONFile: { _ in },
            onChooseJSONFile: {}
        )
        _ = view.body

        #expect(TakeoutExportGuideContent.steps.count == 5)
        #expect(TakeoutExportGuideContent.takeoutURL.host == "takeout.google.com")
        #expect(TakeoutExportGuideContent.expectedArchiveRelativePath.hasSuffix("watch-history.json"))
        let takeoutView = TakeoutExportGuideView(expandedByDefault: true)
        _ = takeoutView.body
    }

    @Test("RecommendedThemesViewModel analyzes watch history, supports selection, adds themes, and constructs RecommendedThemesSheetView")
    @MainActor
    func recommendedThemesViewModelAndSheetConstruction() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let scheduler = MockEPGScheduler()
        let clock = FixedClock(nowUnix: 1_765_960_000)

        try await store.upsertChannel(TestFixtures.channel(id: "UC_TECH", title: "Silicon Breakdown"))
        try await store.upsertVideos([
            TestFixtures.video(id: "t1", channelId: "UC_TECH", title: "M5 MacBook GPU Benchmark & Apple Silicon Teardown"),
            TestFixtures.video(id: "t2", channelId: "UC_TECH", title: "RTX GPU Hardware Cooling Review"),
            TestFixtures.video(id: "t3", channelId: "UC_TECH", title: "Linux Laptop CPU Performance Test")
        ])
        try await store.upsertWatchHistoryBatch([
            WatchHistoryEntry(videoId: "t1", watchedAt: clock.nowUnix - 300, progressSec: 600, percentWatched: 100, source: .ytHistorySync),
            WatchHistoryEntry(videoId: "t2", watchedAt: clock.nowUnix - 200, progressSec: 600, percentWatched: 100, source: .ytHistorySync),
            WatchHistoryEntry(videoId: "t3", watchedAt: clock.nowUnix - 100, progressSec: 600, percentWatched: 100, source: .ytHistorySync)
        ])

        var addedCallbackCount = 0
        let vm = RecommendedThemesViewModel(
            store: store,
            scheduler: scheduler,
            clock: clock,
            onThemesAdded: { created in
                addedCallbackCount += created.count
            }
        )

        // Construct empty sheet before analysis
        let initialSheet = RecommendedThemesSheetView(viewModel: vm, autoAnalyzeOnAppear: false)
        _ = initialSheet.body

        await vm.analyze(enrichMissingMetadata: false)
        #expect(vm.report.analyzedVideoCount == 3)
        #expect(!vm.report.recommendations.isEmpty)
        #expect(vm.selectedCount > 0)

        let firstRec = try #require(vm.report.recommendations.first)
        vm.clearSelection()
        #expect(vm.selectedCount == 0)
        vm.toggleSelection(firstRec.id)
        #expect(vm.selectedCount == 1)
        vm.selectAllNew()
        #expect(vm.selectedCount == vm.selectableRecommendations.count)

        let populatedSheet = RecommendedThemesSheetView(viewModel: vm, autoAnalyzeOnAppear: false)
        _ = populatedSheet.body

        let created = await vm.addSingleTheme(firstRec)
        #expect(created.count == 1)
        #expect(vm.addedIds.contains(firstRec.id))
        #expect(addedCallbackCount == 1)
        #expect(vm.statusMessage?.contains("Added 1 theme") == true)
    }

    @Test("SettingsRootUIState auto-collapses completed Account & Sync sections while keeping incomplete sections expanded")
    @MainActor
    func settingsCollapsibleCompletedSectionsState() async throws {
        let uiState = SettingsRootUIState()

        // Incomplete sections stay expanded automatically
        #expect(uiState.isSectionExpanded(id: "oauth", isCompleted: false) == true)
        #expect(uiState.isSectionExpanded(id: "media_session", isCompleted: false) == true)

        // Completed sections auto-collapse until the user clicks Manage
        #expect(uiState.isSectionExpanded(id: "media_session", isCompleted: true) == false)
        #expect(uiState.isSectionExpanded(id: "history_sync", isCompleted: true) == false)

        uiState.toggleCompletedSection(id: "media_session")
        #expect(uiState.isSectionExpanded(id: "media_session", isCompleted: true) == true)

        uiState.toggleCompletedSection(id: "media_session")
        #expect(uiState.isSectionExpanded(id: "media_session", isCompleted: true) == false)

        // Verify Account & Sync tab constructs cleanly in incomplete-OAuth + completed-history state
        let store = try SQLiteDatabaseStore(inMemory: true)
        let scheduler = MockEPGScheduler()
        let vm = SettingsViewModel(store: store, scheduler: scheduler, clock: FixedClock())
        await vm.load()
        vm.selectedTab = .accountSync

        var didCancel = false
        let context = SettingsAccountContext(
            oauthClientID: "123456789012-abcdef.apps.googleusercontent.com",
            isOAuthSignedIn: false,
            initialHistorySyncStatus: HistorySyncStatus(isRunning: true, lastSyncAt: 1_765_900_000, lastSyncedCount: 145),
            onCancelOAuthSignIn: { didCancel = true },
            onOpenThemeRecommendations: {}
        )
        context.onCancelOAuthSignIn?()
        #expect(didCancel == true)
        let settingsView = SettingsRootView(
            viewModel: vm,
            sessionStore: WebPlayerSessionStore(dataStore: .nonPersistent()),
            accountContext: context
        )
        _ = settingsView.body

        let tracker = SyncActivityTracker()
        tracker.beginPipeline(headline: "Syncing…", steps: [(id: "subs", title: "Subscriptions")])
        tracker.updateStep(id: "subs", state: .running, detail: "Fetching…")
        let syncSheet = SyncActivitySheetView(
            tracker: tracker,
            cachedVideoCount: 145,
            cachedChannelCount: 84,
            quotaStatus: DailyQuotaStatus(dateKey: "2026-12-16", totalUnitsUsed: 12, searchUnitsUsed: 0),
            cloudSyncStatus: CloudSyncStatus(isEnabled: true, accountAvailable: true, lastSyncedAt: 1_765_900_000, pendingChangesCount: 0),
            cloudBackendName: "iCloud Drive (TubeGuide)",
            isOAuthSignedIn: true
        )
        _ = syncSheet.body
    }
}
