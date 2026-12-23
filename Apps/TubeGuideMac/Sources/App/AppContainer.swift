import AppKit
import Foundation
import Observation
import TubeGuideAudioDSP
import TubeGuideAuth
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuideGeminiDecisions
import TubeGuideIngestionAPI
import TubeGuideIngestionRSS
import TubeGuideMacGuideGrid
import TubeGuideMacHistorySync
import TubeGuideMacHoverHUD
import TubeGuideMacThemesSettings
import TubeGuideMacWebPlayer
import TubeGuidePersistence
import TubeGuideRemoteAPI
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTelemetry

/// Composition root wiring all TubeGuideCore services, startup Google login gate, and macOS SwiftUI ViewModels.
@MainActor
@Observable
final class AppContainer {
    let store: SQLiteDatabaseStore
    let sponsorBlockClient: SponsorBlockClient
    let credentialStore: AdaptiveCredentialStore
    let oauthConfigStore: OAuthClientConfigurationStore
    let geminiKeyStore: GeminiAPIKeyStore
    let geminiClient: GeminiDecisionsClient
    let thumbnailFetcher: YouTubeThumbnailFetcher
    let authService: MacAuthService
    let rssPoller: RSSFeedPoller
    let audioDSPProvider: WebAudioDSPProvider
    let macAudioEngine: MacAudioProcessTapEngine
    let apiClient: YouTubeDataAPIClient
    let scheduler: EPGScheduler
    let cloudTransport: AdaptiveCloudSyncTransport
    let cloudSyncService: CloudSyncService
    let guideSnapshotCoordinator: GuideSnapshotCoordinator
    let takeoutImporter: GoogleTakeoutImporter
    let historySyncService: BackgroundHistorySyncService
    let feedSyncService: BackgroundFeedSyncService
    let sessionStore: WebPlayerSessionStore
    let playerDispatcher: WebPlayerCommandDispatcher
    let remoteAPIConfigStore: RemoteAPIConfigurationStore
    let remoteAPIServer: RemoteAPIServer

    let guideViewModel: GuideViewModel
    let settingsViewModel: SettingsViewModel
    let themeEditorViewModel: ThemeEditorViewModel
    let sponsorBlockStatsViewModel: SponsorBlockStatsViewModel
    let watchHistoryViewModel: WatchHistoryViewModel
    let recommendedThemesViewModel: RecommendedThemesViewModel
    let syncActivityTracker: SyncActivityTracker
    let hoverHUDController: HoverHUDController

    var startupAuthStep: StartupAuthStep = .checkingSession
    var selectedDestination: AppDestination = .liveGuide
    var isPresentingRecommendedThemes: Bool = false
    var isPresentingSyncActivity: Bool = false
    var mediaSessionHealth: MediaSessionHealth = MediaSessionHealth()
    var isPremiumSignedIn: Bool = false
    var isOAuthSignedIn: Bool = false
    var isOAuthSignInInProgress: Bool = false
    var configuredOAuthClientID: String?
    var oauthConfigSource: OAuthClientConfigSource = .unconfigured
    var accountEmail: String?
    var syncStatus: CloudSyncStatus = CloudSyncStatus()
    var cloudSyncBackendName: String = "Checking iCloud…"
    var availableCloudBackup: CloudBackupSummary?
    var isSyncingICloud: Bool = false
    var didRestoreFromICloudInOnboarding: Bool = false
    var historySyncStatus: HistorySyncStatus = HistorySyncStatus()
    var feedSyncStatus: FeedSyncStatus = FeedSyncStatus()
    var geminiSettingsSnapshot: GeminiRoutingSettingsSnapshot = GeminiRoutingSettingsSnapshot()
    var isGeminiRoutingInProgress: Bool = false
    var hasUndoableSponsorSkip: Bool = false
    var isUsingEphemeralFallbackDB: Bool = false
    var databaseErrorMessage: String?
    var remoteAPIConfig: RemoteAPIConfiguration
    var isRemoteAPIRunning: Bool = false
    var remoteAPIErrorMessage: String?
    let persistentWebPlayerHost = PersistentWebPlayerHost()
    var macAudioEngineSnapshot: MacAudioEngineSnapshot = MacAudioEngineSnapshot()
    var isNativeAudioEngineActive: Bool = false

    var hasConfiguredOAuthClient: Bool {
        guard let configuredOAuthClientID else { return false }
        return !configuredOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isGeminiRoutingConfiguredAndEnabled: Bool {
        guideViewModel.settings.autoRouteFeedVideosToThemes
            && guideViewModel.settings.geminiDecisionsEnabled
            && geminiKeyStore.hasAPIKey()
    }

    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var scrollWheelMonitor: Any?
    @ObservationIgnored private var fullScreenObservers: [NSObjectProtocol] = []
    @ObservationIgnored private weak var trackedMainWindow: NSWindow?
    @ObservationIgnored private var isNativeFullScreenTransitionInProgress: Bool = false
    @ObservationIgnored private var fullScreenTransitionResetTask: Task<Void, Never>?
    @ObservationIgnored private var isMainWindowVisible: Bool = true
    @ObservationIgnored private var volumePersistTask: Task<Void, Never>?
    @ObservationIgnored private var lastSentNativeAudioActive: Bool = false
    @ObservationIgnored private var lastAudioEngineVideoId: String?
    @ObservationIgnored private var bootstrapPhase1Task: Task<Void, Never>?
    @ObservationIgnored private var bootstrapPhase2Task: Task<Void, Never>?
    @ObservationIgnored private var historySyncStartTask: Task<Void, Never>?
    @ObservationIgnored private var historySyncedTask: Task<Void, Never>?
    @ObservationIgnored private var feedSyncStartTask: Task<Void, Never>?
    @ObservationIgnored private var feedSyncedTask: Task<Void, Never>?
    @ObservationIgnored private var geminiRoutingDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var geminiRoutingTask: Task<Void, Never>?
    @ObservationIgnored private var geminiStoryDedupTask: Task<Void, Never>?
    @ObservationIgnored private var storyDedupTriggeredVideoIds: Set<String> = []
    @ObservationIgnored private var pendingGeminiThemeIds: Set<String>?
    @ObservationIgnored private var geminiRoutingGeneration: UInt64 = 0
    @ObservationIgnored private var geminiSnapshotGeneration: UInt64 = 0
    @ObservationIgnored private var activeGeminiRunCount: Int = 0
    @ObservationIgnored private var lastSavedSettingsSnapshot: CurationSettings?
    @ObservationIgnored private var lastGeminiRunAt: Int?
    @ObservationIgnored private var lastGeminiSummary: String?
    @ObservationIgnored private var lastGeminiError: String?
    @ObservationIgnored private var relatedVideosCommitTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRelatedVideosBySourceId: [String: [RelatedVideoStub]] = [:]
    @ObservationIgnored private var committedRelatedSourceIds: Set<String> = []
    @ObservationIgnored private var initialICloudSyncTask: Task<Void, Never>?
    @ObservationIgnored private var startupChannelRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var rssPollTask: Task<Void, Never>?
    @ObservationIgnored private var guideAutoRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var sponsorPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var numericCommitTask: Task<Void, Never>?
    @ObservationIgnored private var numericCommitGeneration: UInt64 = 0
    @ObservationIgnored private var remoteAPIReloadTask: Task<Void, Never>?
    @ObservationIgnored private var remoteAPIReloadGeneration: UInt64 = 0
    @ObservationIgnored private var inFlightGuideSyncTask: Task<Void, Error>?
    @ObservationIgnored private var inFlightGuideSyncToken: UUID?
    @ObservationIgnored private var activeOAuthTask: Task<OAuthTokenSet, Error>?
    @ObservationIgnored private var activeOAuthToken: UUID?
    @ObservationIgnored private var pendingICloudTail: Task<Void, Never>?
    @ObservationIgnored private var latestLocalScheduleMutationAt: Int = 0
    @ObservationIgnored private var lastRSSPollCompletedAt: Int = 0
    @ObservationIgnored private var didCompleteBootstrapPhase1: Bool = false
    @ObservationIgnored private var didStartBackgroundWorkers: Bool = false
    @ObservationIgnored private var didRunStartupChannelRefresh: Bool = false
    @ObservationIgnored private var didUserAdvanceOnboarding: Bool = false
    @ObservationIgnored private var isShutDown: Bool = false
    private static let cachedMediaSessionReadyKey = "last_known_media_session_ready"

    init() {
        let database: SQLiteDatabaseStore
        var fallbackActive = false
        var dbError: String?
        do {
            let opened = try SQLiteDatabaseStore.openWithCorruptionRecovery(
                url: SQLiteDatabaseStore.defaultDatabaseURL()
            )
            database = opened.store
            if let recovery = opened.recovery {
                dbError = "Recovered from a damaged local database (backup saved to \(recovery.quarantinedURL.lastPathComponent)). You can restore your themes and history from iCloud in Settings."
            }
        } catch {
            fallbackActive = true
            dbError = "Could not open local TubeGuide database (\(error.localizedDescription)). Running in temporary in-memory mode — local edits will not persist and iCloud push is paused to protect your cloud backup."
            do {
                database = try SQLiteDatabaseStore(inMemory: true)
            } catch let inMemoryError {
                fatalError("TubeGuide could not initialize SQLite fallback store: \(inMemoryError.localizedDescription)")
            }
        }
        self.store = database
        self.isUsingEphemeralFallbackDB = fallbackActive
        self.databaseErrorMessage = dbError

        let sponsorBlock = SponsorBlockClient()
        self.sponsorBlockClient = sponsorBlock

        let credentials = AdaptiveCredentialStore()
        self.credentialStore = credentials

        let configStore = OAuthClientConfigurationStore(credentialStore: credentials)
        self.oauthConfigStore = configStore

        let geminiKeys = GeminiAPIKeyStore(credentialStore: credentials)
        self.geminiKeyStore = geminiKeys
        self.geminiClient = GeminiDecisionsClient(apiKeyStore: geminiKeys, store: database)
        self.thumbnailFetcher = YouTubeThumbnailFetcher()

        let resolved = configStore.resolveConfiguration()
        self.configuredOAuthClientID = resolved.configuration.clientId.isEmpty ? nil : resolved.configuration.clientId
        self.oauthConfigSource = resolved.source

        let auth = MacAuthService(
            configuration: resolved.configuration,
            credentialStore: credentials
        )
        self.authService = auth

        self.rssPoller = RSSFeedPoller()
        self.audioDSPProvider = WebAudioDSPProvider()
        self.macAudioEngine = MacAudioProcessTapEngine()
        let api = YouTubeDataAPIClient(auth: auth, store: database)
        self.apiClient = api
        // Keep schedule packing 100% local SQLite + CPU (< 15ms) so app launch and guide rebuilds
        // are instantaneous; SponsorBlock segments prefetch concurrently in the background.
        let epgScheduler = EPGScheduler(
            store: database,
            segmentProvider: sponsorBlock,
            prefetchSponsorBlockOnSchedule: false
        )
        self.scheduler = epgScheduler
        let adaptiveTransport = AdaptiveCloudSyncTransport()
        self.cloudTransport = adaptiveTransport
        let cloudSync = CloudSyncService(
            store: database,
            transport: adaptiveTransport
        )
        self.cloudSyncService = cloudSync
        self.guideSnapshotCoordinator = GuideSnapshotCoordinator(
            store: database,
            transport: adaptiveTransport
        )
        let takeout = GoogleTakeoutImporter(store: database)
        self.takeoutImporter = takeout
        let historySync = BackgroundHistorySyncService(
            store: database,
            pageLoader: OffscreenWKWebViewHistoryLoader()
        )
        self.historySyncService = historySync
        let feedSync = BackgroundFeedSyncService(
            store: database,
            feedLoader: OffscreenWKWebViewFeedLoader(),
            enrichUncachedVideos: { videoIds in
                guard await auth.isSignedIn() else { return [] }
                let enriched = try await api.enrichUncachedVideos(videoIds: videoIds)
                return enriched.newlyFetched
            }
        )
        self.feedSyncService = feedSync
        self.sessionStore = .shared
        self.playerDispatcher = WebPlayerCommandDispatcher()
        let apiConfigStore = RemoteAPIConfigurationStore()
        self.remoteAPIConfigStore = apiConfigStore
        self.remoteAPIServer = RemoteAPIServer()
        self.remoteAPIConfig = apiConfigStore.loadOrCreateDefault()

        let guideVM = GuideViewModel(
            store: database,
            scheduler: epgScheduler,
            segmentProvider: sponsorBlock,
            autoTuneOnLoad: false,
            freezeUntunedTimelines: true
        )
        if UserDefaults.standard.object(forKey: Self.playerVolumeDefaultsKey) != nil {
            guideVM.setPlayerVolume(UserDefaults.standard.double(forKey: Self.playerVolumeDefaultsKey))
        }
        if UserDefaults.standard.bool(forKey: Self.playerMutedDefaultsKey) {
            guideVM.setPlayerMuted(true)
        }
        self.guideViewModel = guideVM
        let settingsVM = SettingsViewModel(
            store: database,
            scheduler: epgScheduler,
            cloudSync: cloudSync,
            takeoutImporter: takeout
        )
        self.settingsViewModel = settingsVM
        let themeEditorVM = ThemeEditorViewModel(store: database, scheduler: epgScheduler)
        self.themeEditorViewModel = themeEditorVM
        self.sponsorBlockStatsViewModel = SponsorBlockStatsViewModel(store: database)
        let watchHistoryVM = WatchHistoryViewModel(store: database)
        self.watchHistoryViewModel = watchHistoryVM
        self.recommendedThemesViewModel = RecommendedThemesViewModel(
            store: database,
            scheduler: epgScheduler,
            onPrepareMetadata: {
                _ = try? await historySync.syncWatchHistoryNow()
                if await auth.isSignedIn() {
                    let history = (try? await database.fetchAllWatchHistory()) ?? []
                    let recentIds = history
                        .sorted { $0.watchedAt > $1.watchedAt }
                        .prefix(100)
                        .map(\.videoId)
                    if !recentIds.isEmpty {
                        _ = try? await api.enrichUncachedVideos(videoIds: recentIds)
                    }
                }
            }
        )
        self.syncActivityTracker = SyncActivityTracker()
        self.hoverHUDController = HoverHUDController()

        self.recommendedThemesViewModel.onThemesAdded = { [weak self] _ in
            guard let self else { return }
            await self.guideViewModel.loadGuide(ensureSchedule: false)
            await self.themeEditorViewModel.load()
            await self.settingsViewModel.load(preserveFeedback: true)
            await self.watchHistoryViewModel.load()
            self.prefetchSponsorBlockInBackground()
        }

        settingsVM.onDidSaveSettings = { [weak self] in
            guard let self else { return }
            let previous = self.lastSavedSettingsSnapshot ?? self.guideViewModel.settings
            let updated = self.settingsViewModel.settings
            self.lastSavedSettingsSnapshot = updated

            // Clear stale cap-reached error banner when user raises their daily spend or request cap.
            if (updated.geminiDailyCostCapUSD == 0 || updated.geminiDailyCostCapUSD > previous.geminiDailyCostCapUSD)
                || (updated.geminiDailyRequestBudget > previous.geminiDailyRequestBudget) {
                if let err = self.lastGeminiError?.lowercased(),
                   err.contains("spend cap") || err.contains("limit reached") {
                    self.lastGeminiError = nil
                }
            }

            self.guideViewModel.applyUpdatedSettings(updated)
            self.syncNativeAudioEngineState()
            await self.syncHistorySyncServiceState()
            await self.syncFeedSyncServiceState()
            await self.refreshGeminiSettingsSnapshot()

            // Only trigger paid Gemini API routing when Gemini classification inputs actually expanded;
            // threshold-only sliders, lowering spend cap, or unrelated settings (Zoom/Audio/SponsorBlock) make 0 API calls.
            let shouldTriggerGeminiAPIRun = self.isGeminiRoutingConfiguredAndEnabled && (
                (!previous.geminiDecisionsEnabled && updated.geminiDecisionsEnabled)
                || (!previous.autoRouteFeedVideosToThemes && updated.autoRouteFeedVideosToThemes)
                || (previous.geminiDecisionsModel != updated.geminiDecisionsModel)
                || (!previous.geminiIncludeThumbnails && updated.geminiIncludeThumbnails)
                || (previous.geminiRoutingMode != updated.geminiRoutingMode && updated.geminiRoutingMode != .hybrid)
                || (!previous.geminiQualityFilterEnabled && updated.geminiQualityFilterEnabled)
                || (!previous.filterSyntheticAndFakeStories && updated.filterSyntheticAndFakeStories)
                || (previous.preferredVideoLanguage != updated.preferredVideoLanguage)
            )
            if shouldTriggerGeminiAPIRun {
                self.scheduleBackgroundGeminiRouting(themeIds: nil, debounceSec: 1.5)
            }
            if updated.sponsorBlockEnabled {
                self.prefetchSponsorBlockInBackground()
            }
        }
        settingsVM.onBeforeScheduleRebuild = { [weak self] now in
            guard let self, !self.isShutDown else { return }
            let updated = self.settingsViewModel.settings
            self.lastSavedSettingsSnapshot = updated
            if updated.autoRouteFeedVideosToThemes {
                // Re-materialize smart_theme_assignments from local + cached Gemini probabilities (0 API calls)
                // so lowering threshold, toggling quality/authenticity/language, or turning Gemini OFF applies immediately!
                _ = try? await HybridSmartThemeRouter().routeAndPersist(
                    in: self.store,
                    now: now,
                    client: self.geminiClient,
                    thumbnailFetcher: nil,
                    targetThemeIds: nil,
                    bypassCache: false,
                    allowNetworkCalls: false,
                    fallbackRoutingInstructions: StarterThemesCatalog.defaultRoutingInstructionsMap()
                )
            }
        }
        settingsVM.onDidApplyToLiveGuide = { [weak self] in
            guard let self, !self.isShutDown else { return }
            self.guideViewModel.applyUpdatedSettings(self.settingsViewModel.settings)
            await self.refreshGeminiSettingsSnapshot()
        }
        themeEditorVM.onDidMutateThemes = { [weak self] in
            guard let self else { return }
            await self.guideViewModel.loadGuide(ensureSchedule: false)
            await self.settingsViewModel.load(preserveFeedback: true)
            self.syncNativeAudioEngineState()
            self.prefetchSponsorBlockInBackground()
            self.markLocalScheduleMutationAndPublishSnapshot()
            if self.isGeminiRoutingConfiguredAndEnabled {
                let editedId = self.themeEditorViewModel.selectedThemeId.map { Set([$0]) }
                self.scheduleBackgroundGeminiRouting(themeIds: editedId, debounceSec: 2.5)
            }
        }
        macAudioEngine.onWillTeardownActiveTap = { [weak self] confirmRestored in
            guard let self else {
                confirmRestored()
                return
            }
            if self.isNativeAudioEngineActive {
                self.isNativeAudioEngineActive = false
            }
            if self.lastSentNativeAudioActive {
                self.lastSentNativeAudioActive = false
                self.playerDispatcher.restoreWebVolumeAndDisableNativeAudio(
                    volume: self.guideViewModel.playerVolume,
                    isMuted: self.guideViewModel.isPlayerMuted,
                    completion: confirmRestored
                )
            } else {
                confirmRestored()
            }
        }
        macAudioEngine.onSnapshotChanged = { [weak self] snapshot in
            guard let self else { return }
            // Only write the high-frequency diagnostic snapshot to `@Observable` while the
            // Playback & Audio settings diagnostics panel is actually on screen.
            if self.selectedDestination == .settings && self.settingsViewModel.selectedTab == .playbackAudio {
                self.macAudioEngineSnapshot = snapshot
            }
            let active = self.macAudioEngine.isActivelyProcessingAudio
            if self.isNativeAudioEngineActive != active {
                self.isNativeAudioEngineActive = active
            }
            if active != self.lastSentNativeAudioActive {
                self.lastSentNativeAudioActive = active
                self.playerDispatcher.send(.setVolume(self.guideViewModel.playerVolume))
                self.playerDispatcher.send(.setNativeAudioEngineActive(active))
                if self.guideViewModel.isPlayerMuted {
                    self.playerDispatcher.send(.setMuted(true))
                }
            }
        }
    }

    func ensureActiveOnAppear() {
        isShutDown = false
        isMainWindowVisible = true
        isNativeFullScreenTransitionInProgress = false
        if let window = primaryAppWindow() {
            let windowIsFullScreen = window.styleMask.contains(.fullScreen)
            if guideViewModel.isFullScreen != windowIsFullScreen {
                if guideViewModel.isFullScreen && !windowIsFullScreen {
                    // Window was closed while full-screen and reopened in windowed mode: reconcile cleanly.
                    preserveLivePlaybackTimestampIfActive()
                    guideViewModel.isFullScreen = false
                } else if windowIsFullScreen && startupAuthStep == .ready && selectedDestination == .liveGuide {
                    guideViewModel.isFullScreen = true
                }
            }
        }
        installKeyboardMonitor()
        installScrollWheelMonitor()
        installFullScreenObservers()
        syncNativeAudioEngineState()
        if didCompleteBootstrapPhase1 && startupAuthStep == .ready {
            startBackgroundWorkers()
        }
        if didCompleteBootstrapPhase1 && remoteAPIConfig.isEnabled && !isRemoteAPIRunning {
            Task { await startOrReloadRemoteAPIServer() }
        }
    }

    func handleMainWindowDisappear() {
        isMainWindowVisible = false
        isNativeFullScreenTransitionInProgress = false
        hoverHUDController.dismissAllMenus()
        preserveLivePlaybackTimestampIfActive()
        Task { await guideViewModel.persistCurrentPlaybackCheckpoint(force: true) }
        reconcilePersistentWebPlayerHost()
        syncNativeAudioEngineState()
    }

    /// Starts AppContainer-owned Phase 1 + Phase 2 bootstrap decoupled from SwiftUI `.task`
    /// view-lifecycle cancellation so closing/hiding the window mid-launch never wedges onboarding.
    func startBootstrapIfNeeded() {
        isShutDown = false
        if didCompleteBootstrapPhase1 {
            ensureActiveOnAppear()
            return
        }
        guard bootstrapPhase1Task == nil else { return }
        bootstrapPhase1Task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.bootstrapPhase1Task = nil }
            await self.runBootstrapPhase1()
        }
    }

    func bootstrap() async {
        startBootstrapIfNeeded()
        await bootstrapPhase1Task?.value
    }

    private func runBootstrapPhase1() async {
        guard !isShutDown else { return }

        if let dbError = databaseErrorMessage {
            guideViewModel.errorMessage = dbError
            settingsViewModel.errorMessage = dbError
            syncActivityTracker.appendLog(stage: "Database", message: dbError, isError: true)
        }

        if remoteAPIConfig.isEnabled {
            Task { await startOrReloadRemoteAPIServer() }
        }

        // PHASE 1 — Instant local launch (< 50ms): zero WebKit IPC, zero network, zero Keychain prompts.
        if let tokens = try? await authService.currentTokens() {
            isOAuthSignedIn = true
            accountEmail = tokens.accountEmail
        }
        // If local credential store doesn't have the OAuth Client ID yet (e.g. migrating off
        // legacy ad-hoc Keychain or setting up a second Mac), auto-hydrate from iCloud Drive.
        if !hasConfiguredOAuthClient,
           let syncedOAuth = await cloudTransport.loadOAuthClientConfiguration(),
           !syncedOAuth.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let restoredConfig = OAuthClientConfiguration(
                clientId: syncedOAuth.clientId,
                clientSecret: syncedOAuth.clientSecret
            )
            try? await authService.saveAndApplyConfiguration(
                restoredConfig,
                configurationStore: oauthConfigStore
            )
            let resolved = oauthConfigStore.resolveConfiguration()
            configuredOAuthClientID = resolved.configuration.clientId.isEmpty ? nil : resolved.configuration.clientId
            oauthConfigSource = resolved.source
        }
        let didSkipOAuth = await loadDidSkipOAuthPreference()
        let hadCachedMediaSession = await loadCachedMediaSessionReady()

        if hadCachedMediaSession && !didUserAdvanceOnboarding {
            isPremiumSignedIn = true
            let fastSnapshot = StartupAuthSnapshot(
                hasMediaSession: true,
                hasPremiumMediaCookies: true,
                hasOAuthTokens: isOAuthSignedIn,
                hasConfiguredOAuthClient: hasConfiguredOAuthClient,
                didSkipOAuthForNow: didSkipOAuth
            )
            startupAuthStep = StartupAuthGate.resolveStep(for: fastSnapshot, requiresMediaSession: true)
        }

        // Seed starter themes only if persistent DB is completely empty (never seed into ephemeral fallback DB,
        // so an emergency in-memory store cannot push fresh defaults over real iCloud data).
        if !isUsingEphemeralFallbackDB {
            _ = try? await StarterThemesCatalog.seedIfEmpty(
                in: store,
                now: Int(Date().timeIntervalSince1970)
            )
        }

        // Hydrate the cached Live Guide immediately from local SQLite so all channels render on Frame 1.
        await guideViewModel.loadGuide(ensureSchedule: false)
        guard !Task.isCancelled, !isShutDown else { return }
        if startupAuthStep == .ready {
            _ = await guideViewModel.restoreLastPlaybackSessionIfNeeded()
        }
        guard !Task.isCancelled, !isShutDown else { return }
        installKeyboardMonitor()
        installScrollWheelMonitor()
        installFullScreenObservers()

        // PHASE 2 — Background non-blocking hydration (WebKit cookies, rolling schedule top-up,
        // Settings/ThemeEditor hydration, iCloud diagnostics, concurrent SponsorBlock prefetch).
        bootstrapPhase2Task?.cancel()
        bootstrapPhase2Task = Task { [weak self] in
            guard let self, !Task.isCancelled, !self.isShutDown else { return }

            let initialAudit = self.guideViewModel.auditChannelQueues()
            let didBeginStartupBanner = initialAudit.needsImmediateRefresh && self.startupAuthStep == .ready
            if didBeginStartupBanner {
                self.guideViewModel.beginExternalLoading()
                self.syncActivityTracker.beginPipeline(
                    headline: initialAudit.refreshingStatusMessage,
                    steps: [
                        (id: "local", title: "Local Guide Schedule"),
                        (id: "remote", title: "YouTube Channels & Feeds")
                    ],
                    footerPrefix: initialAudit.footerRefreshPrefix
                )
                self.syncActivityTracker.updateStep(
                    id: "local",
                    state: .running,
                    detail: "Checking local cache for \(initialAudit.affectedCount) channel(s)…",
                    progressFraction: 0.4
                )
            }
            defer {
                if didBeginStartupBanner {
                    self.guideViewModel.endExternalLoading()
                }
            }

            // Top up the 24-hour rolling horizon purely from local SQLite (~10ms).
            await self.guideViewModel.loadGuide(ensureSchedule: true)
            guard !Task.isCancelled, !self.isShutDown else { return }
            if didBeginStartupBanner {
                self.syncActivityTracker.updateStep(
                    id: "local",
                    state: .completed,
                    detail: "Checked local schedule across \(self.guideViewModel.themes.count) active channels."
                )
            }

            // Verify real WebKit media session health and iCloud status asynchronously.
            await self.refreshAccountAndSyncState()
            guard !Task.isCancelled, !self.isShutDown else { return }

            // Only update `startupAuthStep` if the user has not already completed or manually navigated onboarding.
            // Never return early out of Phase 2 on `didUserAdvanceOnboarding`, so Settings/ThemeEditor/Audio still hydrate.
            if !self.didUserAdvanceOnboarding && self.startupAuthStep != .ready {
                let latestDidSkipOAuth = await self.loadDidSkipOAuthPreference()
                guard !Task.isCancelled, !self.isShutDown else { return }
                if !self.didUserAdvanceOnboarding && self.startupAuthStep != .ready {
                    let verifiedSnapshot = StartupAuthSnapshot(
                        hasMediaSession: self.isPremiumSignedIn,
                        hasPremiumMediaCookies: self.mediaSessionHealth.hasPremiumSessionCookies,
                        hasOAuthTokens: self.isOAuthSignedIn,
                        hasConfiguredOAuthClient: self.hasConfiguredOAuthClient,
                        didSkipOAuthForNow: latestDidSkipOAuth
                    )
                    let resolvedStep = StartupAuthGate.resolveStep(for: verifiedSnapshot, requiresMediaSession: true)
                    if self.startupAuthStep != resolvedStep {
                        self.startupAuthStep = resolvedStep
                    }
                }
            }

            await self.settingsViewModel.load(preserveFeedback: true)
            guard !Task.isCancelled, !self.isShutDown else { return }
            self.syncNativeAudioEngineState()
            await self.themeEditorViewModel.load()
            guard !Task.isCancelled, !self.isShutDown else { return }

            if self.startupAuthStep == .ready {
                self.startBackgroundWorkers()
                self.launchStartupLowContentChannelRefreshIfNeeded(
                    hadInitialLowChannels: didBeginStartupBanner,
                    initialAffectedCount: initialAudit.affectedCount
                )
            } else if didBeginStartupBanner && self.inFlightGuideSyncTask == nil {
                self.syncActivityTracker.finishPipeline(headline: "Guide Ready")
            }
        }
        didCompleteBootstrapPhase1 = true
    }

    func shutdown() {
        isShutDown = true
        isMainWindowVisible = false
        didStartBackgroundWorkers = false
        isNativeFullScreenTransitionInProgress = false
        fullScreenTransitionResetTask?.cancel()
        fullScreenTransitionResetTask = nil
        preserveLivePlaybackTimestampIfActive()
        let guideVMForSave = self.guideViewModel
        Task { await guideVMForSave.persistCurrentPlaybackCheckpoint(force: true) }
        volumePersistTask?.cancel()
        volumePersistTask = nil
        UserDefaults.standard.set(guideViewModel.playerVolume, forKey: Self.playerVolumeDefaultsKey)
        UserDefaults.standard.set(guideViewModel.isPlayerMuted, forKey: Self.playerMutedDefaultsKey)
        hoverHUDController.cancelAllTimers()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let scrollWheelMonitor {
            NSEvent.removeMonitor(scrollWheelMonitor)
            self.scrollWheelMonitor = nil
        }
        for observer in fullScreenObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        fullScreenObservers.removeAll()
        persistentWebPlayerHost.teardown()
        macAudioEngine.stop()
        bootstrapPhase1Task?.cancel()
        bootstrapPhase1Task = nil
        bootstrapPhase2Task?.cancel()
        bootstrapPhase2Task = nil
        historySyncStartTask?.cancel()
        historySyncStartTask = nil
        historySyncedTask?.cancel()
        historySyncedTask = nil
        feedSyncStartTask?.cancel()
        feedSyncStartTask = nil
        feedSyncedTask?.cancel()
        feedSyncedTask = nil
        geminiRoutingDebounceTask?.cancel()
        geminiRoutingDebounceTask = nil
        geminiRoutingTask?.cancel()
        geminiRoutingTask = nil
        geminiStoryDedupTask?.cancel()
        geminiStoryDedupTask = nil
        activeGeminiRunCount = 0
        isGeminiRoutingInProgress = false
        relatedVideosCommitTask?.cancel()
        relatedVideosCommitTask = nil
        initialICloudSyncTask?.cancel()
        initialICloudSyncTask = nil
        startupChannelRefreshTask?.cancel()
        startupChannelRefreshTask = nil
        pendingICloudTail?.cancel()
        pendingICloudTail = nil
        inFlightGuideSyncTask?.cancel()
        inFlightGuideSyncTask = nil
        inFlightGuideSyncToken = nil
        remoteAPIReloadGeneration &+= 1
        remoteAPIReloadTask?.cancel()
        remoteAPIReloadTask = nil
        rssPollTask?.cancel()
        rssPollTask = nil
        guideAutoRefreshTask?.cancel()
        guideAutoRefreshTask = nil
        sponsorPrefetchTask?.cancel()
        sponsorPrefetchTask = nil
        numericCommitTask?.cancel()
        numericCommitTask = nil
        activeOAuthTask?.cancel()
        activeOAuthTask = nil
        let historyService = self.historySyncService
        let feedService = self.feedSyncService
        let apiServer = self.remoteAPIServer
        isRemoteAPIRunning = false
        Task {
            await historyService.stopPeriodicSync()
            await feedService.stopPeriodicSync()
            await apiServer.stop()
        }
    }

    /// Graceful async shutdown invoked from `NSApplicationDelegate.applicationShouldTerminate(_:)`
    /// so the final playback checkpoint and async service teardown finish cleanly before exit.
    func shutdownAndFlushForTermination() async {
        shutdown()
        await guideViewModel.persistCurrentPlaybackCheckpoint(force: true)
        await historySyncService.stopPeriodicSync()
        await feedSyncService.stopPeriodicSync()
        await remoteAPIServer.stop()
    }

    // MARK: - Local Remote Control REST API

    func startOrReloadRemoteAPIServer() async {
        guard !isShutDown else { return }
        remoteAPIReloadGeneration &+= 1
        let generation = remoteAPIReloadGeneration
        let previous = remoteAPIReloadTask
        previous?.cancel()

        let configSnapshot = remoteAPIConfig
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, !self.isShutDown, self.remoteAPIReloadGeneration == generation else {
                return
            }
            self.remoteAPIErrorMessage = nil
            guard configSnapshot.isEnabled else {
                await self.remoteAPIServer.stop()
                if self.remoteAPIReloadGeneration == generation {
                    self.isRemoteAPIRunning = false
                }
                return
            }
            do {
                let handler = AppContainerRemoteAPIHandler(container: self)
                let port = try await self.remoteAPIServer.start(
                    configuration: configSnapshot,
                    handler: handler
                )
                if self.isShutDown {
                    await self.remoteAPIServer.stop()
                    self.isRemoteAPIRunning = false
                    return
                }
                guard self.remoteAPIReloadGeneration == generation else { return }
                self.isRemoteAPIRunning = port > 0
                self.remoteAPIErrorMessage = nil
            } catch is CancellationError {
                // Superseded by a newer reload or shutdown; never clobber the newer state.
                return
            } catch {
                guard !self.isShutDown, self.remoteAPIReloadGeneration == generation else { return }
                self.isRemoteAPIRunning = false
                self.remoteAPIErrorMessage = error.localizedDescription
            }
        }
        remoteAPIReloadTask = task
        await task.value
        if remoteAPIReloadGeneration == generation {
            remoteAPIReloadTask = nil
        }
    }

    func updateRemoteAPIConfiguration(isEnabled: Bool, port: Int, allowLAN: Bool) async {
        let clampedPort = UInt16(min(65535, max(1024, port)))
        var updated = remoteAPIConfig
        updated.isEnabled = isEnabled
        updated.port = clampedPort
        updated.allowLAN = allowLAN
        do {
            try remoteAPIConfigStore.save(updated)
            remoteAPIConfig = updated
            await startOrReloadRemoteAPIServer()
        } catch {
            remoteAPIErrorMessage = "Failed to save REST API configuration: \(error.localizedDescription)"
        }
    }

    func regenerateRemoteAPIToken() async {
        do {
            let updated = try remoteAPIConfigStore.regenerateToken()
            remoteAPIConfig = updated
            await remoteAPIServer.updateBearerToken(updated.bearerToken)
            settingsViewModel.statusMessage = "Generated a new REST API bearer token."
        } catch {
            remoteAPIErrorMessage = "Failed to regenerate bearer token: \(error.localizedDescription)"
        }
    }

    private func loadCachedMediaSessionReady() async -> Bool {
        guard let stored = try? await store.fetchSetting(key: Self.cachedMediaSessionReadyKey) else {
            return false
        }
        return stored.valueJSON == "true"
    }

    private func saveCachedMediaSessionReady(_ ready: Bool) async {
        try? await store.saveSetting(
            key: Self.cachedMediaSessionReadyKey,
            valueJSON: ready ? "true" : "false",
            updatedAt: Int(Date().timeIntervalSince1970)
        )
    }

    // MARK: - Startup Google Login Flow & In-App OAuth Configuration

    func refreshAccountAndSyncState() async {
        let resolved = oauthConfigStore.resolveConfiguration()
        configuredOAuthClientID = resolved.configuration.clientId.isEmpty ? nil : resolved.configuration.clientId
        oauthConfigSource = resolved.source
        await authService.updateConfiguration(resolved.configuration)

        let health = await sessionStore.checkYouTubeSessionHealth()
        mediaSessionHealth = health
        isPremiumSignedIn = health.isSignedIn
        await saveCachedMediaSessionReady(health.isSignedIn)

        if let tokens = try? await authService.currentTokens() {
            isOAuthSignedIn = true
            accountEmail = tokens.accountEmail
        } else {
            isOAuthSignedIn = false
            accountEmail = nil
        }

        syncStatus = await cloudSyncService.syncStatus()
        cloudSyncBackendName = await cloudTransport.activeBackendDisplayName()
        availableCloudBackup = await cloudTransport.inspectBackupSummary()
        historySyncStatus = await historySyncService.status()
        feedSyncStatus = await feedSyncService.status()
        await refreshGeminiSettingsSnapshot()
    }

    /// Backs up the user's Desktop OAuth Client ID configuration to private iCloud Drive (if iCloud Sync is enabled)
    /// so setting up another Mac can restore it automatically. Access/refresh tokens stay strictly local in Keychain.
    private func backupOAuthConfigToICloudIfEnabled() async {
        guard !isUsingEphemeralFallbackDB else { return }
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        guard settings.cloudKitSyncEnabled else { return }
        let resolved = oauthConfigStore.resolveConfiguration().configuration
        guard !resolved.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try? await cloudTransport.saveOAuthClientConfiguration(
            CloudSyncedOAuthClient(
                clientId: resolved.clientId,
                clientSecret: resolved.clientSecret,
                updatedAt: Int(Date().timeIntervalSince1970)
            )
        )
    }

    /// Exports this Mac's Google OAuth token set and allowlisted `.youtube.com`/`.google.com`
    /// WebKit cookies to private iCloud Drive (`auth-sessions/<deviceId>.json`, mode `0600`)
    /// when both iCloud Sync and Auth Session Sync are enabled.
    private func backupAuthSessionToICloudIfEnabled() async {
        guard !isUsingEphemeralFallbackDB else { return }
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        guard settings.cloudKitSyncEnabled && settings.syncAuthSessionsViaICloud else { return }

        let tokens = try? await authService.currentTokens()
        let cookies = await sessionStore.exportYouTubeSessionCookies()
        guard tokens != nil || !cookies.isEmpty else { return }

        try? await cloudTransport.saveAuthSession(
            oauthTokens: tokens,
            mediaCookies: cookies,
            updatedAt: Int(Date().timeIntervalSince1970)
        )
    }

    private static let localAuthSignOutWatermarkKey = "local_auth_signout_watermark"

    private func loadLocalAuthSignOutWatermark() async -> Int {
        guard let row = try? await store.fetchSetting(key: Self.localAuthSignOutWatermarkKey),
              let parsed = Int(row.valueJSON.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return 0
        }
        return parsed
    }

    private func saveLocalAuthSignOutWatermark(_ timestamp: Int) async {
        try? await store.saveSetting(
            key: Self.localAuthSignOutWatermarkKey,
            valueJSON: "\(max(0, timestamp))",
            updatedAt: max(timestamp, Int(Date().timeIntervalSince1970))
        )
    }

    /// Restores Google OAuth tokens and YouTube WebKit cookies from private iCloud Drive
    /// (`auth-sessions/*.json`, AES-GCM encrypted) when this Mac is missing either plane
    /// (or when `force` is true), honoring any local sign-out watermark on automatic syncs.
    @discardableResult
    private func restoreAuthSessionFromICloudIfNeeded(force: Bool) async -> (restoredOAuth: Bool, restoredCookieCount: Int) {
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        if !force {
            guard settings.cloudKitSyncEnabled && settings.syncAuthSessionsViaICloud else {
                return (false, 0)
            }
        }
        guard let synced = await cloudTransport.loadLatestAuthSession() else {
            return (false, 0)
        }

        if force {
            await saveLocalAuthSignOutWatermark(0)
        } else {
            let signOutWatermark = await loadLocalAuthSignOutWatermark()
            if signOutWatermark > 0 && synced.updatedAt <= signOutWatermark {
                return (false, 0)
            }
        }

        var restoredOAuth = false
        if (force || !isOAuthSignedIn), let tokens = synced.oauthTokens {
            if (try? await authService.saveManualTokens(tokens)) != nil {
                isOAuthSignedIn = true
                accountEmail = tokens.accountEmail
                await saveDidSkipOAuthPreference(false)
                restoredOAuth = true
            }
        }

        var restoredCookieCount = 0
        if (force || !mediaSessionHealth.hasPremiumSessionCookies), !synced.mediaCookies.isEmpty {
            restoredCookieCount = await sessionStore.importYouTubeSessionCookies(synced.mediaCookies)
            let refreshedHealth = await sessionStore.checkYouTubeSessionHealth()
            mediaSessionHealth = refreshedHealth
            isPremiumSignedIn = refreshedHealth.isSignedIn
            await saveCachedMediaSessionReady(refreshedHealth.isSignedIn)
        }

        return (restoredOAuth, restoredCookieCount)
    }

    /// Removes all synced `auth-sessions/*.json` files from private iCloud Drive.
    func clearCloudAuthSessions() async throws {
        try await runSerializedICloudOperation {
            try await self.cloudTransport.deleteAllAuthSessions()
            self.availableCloudBackup = await self.cloudTransport.inspectBackupSummary()
            self.syncActivityTracker.appendLog(
                stage: "iCloud Sync",
                message: "Cleared synced Google & YouTube sign-in sessions from iCloud Drive."
            )
        }
    }

    /// Strictly serializes all iCloud sync, restore, and Guide Snapshot operations in FIFO order
    /// so onboarding restore, background periodic sync, and post-mutation publishes never race.
    private func runSerializedICloudOperation<T: Sendable>(
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        guard !isShutDown else { throw CancellationError() }
        try Task.checkCancellation()
        let previous = pendingICloudTail
        let task = Task<T, Error> { @MainActor in
            _ = await previous?.value
            guard !self.isShutDown else { throw CancellationError() }
            try Task.checkCancellation()
            return try await operation()
        }
        pendingICloudTail = Task { @MainActor in
            await withTaskCancellationHandler {
                _ = try? await task.value
            } onCancel: {
                task.cancel()
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func currentPreservingActiveVideo() -> (themeId: String, videoId: String)? {
        guideViewModel.activeSlot.map { (themeId: $0.slot.themeId, videoId: $0.video.videoId) }
    }

    /// Marks an explicit local schedule mutation eagerly (preventing any in-flight background
    /// iCloud sync from applying a stale remote snapshot over this mutation) and queues
    /// publishing an updated Guide Snapshot to iCloud.
    func markLocalScheduleMutationAndPublishSnapshot() {
        guard !isShutDown, !isUsingEphemeralFallbackDB else { return }
        let now = max(Int(Date().timeIntervalSince1970), latestLocalScheduleMutationAt + 1)
        latestLocalScheduleMutationAt = now

        // Record the persistent watermark immediately (outside the serialized iCloud queue)
        // so any concurrent sync sees the newer local mutation right away.
        let coordinator = self.guideSnapshotCoordinator
        Task {
            await coordinator.recordLocalScheduleMutation(at: now)
        }

        Task { [weak self] in
            guard let self, !self.isShutDown else { return }
            _ = try? await self.runSerializedICloudOperation {
                guard !self.isShutDown, !Task.isCancelled, !self.isUsingEphemeralFallbackDB else { return }
                await self.guideSnapshotCoordinator.recordLocalScheduleMutation(at: now)
                _ = try? await self.guideSnapshotCoordinator.publishCurrentGuideSnapshot(now: now)
                guard !self.isShutDown, !Task.isCancelled else { return }
                self.availableCloudBackup = await self.cloudTransport.inspectBackupSummary()
            }
        }
    }

    @discardableResult
    func runICloudSyncNow() async throws -> CloudSyncStatus {
        guard !isUsingEphemeralFallbackDB else {
            throw DomainError.syncError(
                "iCloud sync is paused while running on the temporary fallback database to protect your cloud data."
            )
        }
        return try await runSerializedICloudOperation {
            guard !self.isUsingEphemeralFallbackDB else {
                throw DomainError.syncError(
                    "iCloud sync is paused while running on the temporary fallback database to protect your cloud data."
                )
            }
            self.isSyncingICloud = true
            defer { self.isSyncingICloud = false }

            let localMutationWatermarkBeforeSync = self.latestLocalScheduleMutationAt
            self.syncActivityTracker.appendLog(stage: "iCloud Sync", message: "Starting sync via \(self.cloudSyncBackendName)…")
            await self.backupOAuthConfigToICloudIfEnabled()
            // Pull missing Google/YouTube sessions from a peer Mac before publishing our own.
            let sessionRestored = await self.restoreAuthSessionFromICloudIfNeeded(force: false)
            await self.backupAuthSessionToICloudIfEnabled()
            do {
                let updatedStatus = try await self.cloudSyncService.syncNow()
                let now = Int(Date().timeIntervalSince1970)
                var snapshotNote = ""
                if sessionRestored.restoredOAuth || sessionRestored.restoredCookieCount > 0 {
                    snapshotNote += " • restored Google/YouTube sign-in"
                }

                if updatedStatus.accountAvailable && updatedStatus.isEnabled {
                    // Merge peer Macs' compressed video & channel catalogs (Takeout metadata +
                    // API-enriched videos) before publishing ours so all Macs share one unified cache.
                    let catalogMerge = (try? await self.guideSnapshotCoordinator.mergeRemoteMediaCatalogs(
                        preferRemote: false
                    )) ?? CloudMediaCatalogMergeOutcome()
                    if catalogMerge.videosMerged > 0 || catalogMerge.channelsMerged > 0 {
                        snapshotNote += " • merged \(catalogMerge.videosMerged) cached videos"
                    }

                    let publishedCatalogCount = (try? await self.guideSnapshotCoordinator.publishMediaCatalogIfChanged(
                        now: now
                    )) ?? 0
                    if publishedCatalogCount > 0 {
                        snapshotNote += " • synced \(publishedCatalogCount) cached videos to iCloud"
                    }

                    let hasNewerLocalMutation = self.latestLocalScheduleMutationAt > localMutationWatermarkBeforeSync
                    let applyOutcome: GuideSnapshotApplyOutcome
                    if hasNewerLocalMutation {
                        applyOutcome = .skipped(.supersededByLocalMutation)
                    } else {
                        let preserving = self.currentPreservingActiveVideo()
                        applyOutcome = (try? await self.guideSnapshotCoordinator.applyLatestRemoteSnapshot(
                            now: now,
                            preferRemote: false,
                            preservingActiveVideo: preserving
                        )) ?? .skipped(.noRemoteSnapshot)
                    }

                    if applyOutcome.applied {
                        snapshotNote += " • applied peer Guide Snapshot (\(applyOutcome.slotsApplied) slots)"
                    } else if let published = try? await self.guideSnapshotCoordinator.publishCurrentGuideSnapshot(now: now) {
                        snapshotNote += " • published Guide Snapshot (\(published.slots.count) slots)"
                    }
                }

                guard !self.isShutDown, !Task.isCancelled else { throw CancellationError() }
                self.syncStatus = updatedStatus
                self.cloudSyncBackendName = await self.cloudTransport.activeBackendDisplayName()
                self.availableCloudBackup = await self.cloudTransport.inspectBackupSummary()

                await self.settingsViewModel.load(preserveFeedback: true)
                guard !self.isShutDown, !Task.isCancelled else { throw CancellationError() }
                self.syncNativeAudioEngineState()
                await self.themeEditorViewModel.load()
                guard !self.isShutDown, !Task.isCancelled else { throw CancellationError() }
                await self.reloadWatchHistoryIfActive()
                await self.guideViewModel.loadGuide(ensureSchedule: false)
                guard !self.isShutDown, !Task.isCancelled else { throw CancellationError() }
                self.prefetchSponsorBlockInBackground()

                if updatedStatus.accountAvailable {
                    self.syncActivityTracker.appendLog(
                        stage: "iCloud Sync",
                        message: "Synced cleanly via \(self.cloudSyncBackendName) (\(self.availableCloudBackup?.compactDescription ?? "up to date"))\(snapshotNote)."
                    )
                } else {
                    self.syncActivityTracker.appendLog(
                        stage: "iCloud Sync",
                        message: updatedStatus.lastError ?? "iCloud unavailable on this Mac.",
                        isError: true
                    )
                }
                return updatedStatus
            } catch {
                self.syncActivityTracker.appendLog(stage: "iCloud Sync", message: error.localizedDescription, isError: true)
                throw error
            }
        }
    }

    /// Restores themes, settings, blocked channels, watch history, Desktop OAuth Client ID,
    /// and the latest live Guide Snapshot (exact EPG slots + referenced videos/channels/SponsorBlock)
    /// from iCloud so a 2nd Mac sees the identical TV Guide immediately in 1 click.
    @discardableResult
    func restoreFromICloud() async throws -> CloudSyncStatus {
        try await runSerializedICloudOperation {
            self.isSyncingICloud = true
            defer { self.isSyncingICloud = false }

            let status = try await self.cloudSyncService.restoreFromRemote()
            self.syncStatus = status
            self.cloudSyncBackendName = await self.cloudTransport.activeBackendDisplayName()

            guard status.accountAvailable else {
                throw DomainError.syncError(status.lastError ?? "iCloud account is unavailable on this Mac.")
            }

            // Restore OAuth Client ID configuration if local credential store doesn't have one yet.
            if !self.hasConfiguredOAuthClient,
               let syncedOAuth = await self.cloudTransport.loadOAuthClientConfiguration(),
               !syncedOAuth.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let restoredConfig = OAuthClientConfiguration(
                    clientId: syncedOAuth.clientId,
                    clientSecret: syncedOAuth.clientSecret
                )
                try await self.authService.saveAndApplyConfiguration(restoredConfig, configurationStore: self.oauthConfigStore)
                let resolved = self.oauthConfigStore.resolveConfiguration()
                self.configuredOAuthClientID = resolved.configuration.clientId.isEmpty ? nil : resolved.configuration.clientId
                self.oauthConfigSource = resolved.source
            }

            // Restore Google OAuth tokens & YouTube WebKit session cookies if synced in iCloud Drive
            // so a 2nd Mac enters the Live Guide immediately with zero extra sign-in prompts.
            let sessionRestore = await self.restoreAuthSessionFromICloudIfNeeded(force: true)

            // Restore full cached video & channel catalogs (including Takeout titles/creators
            // and API-enriched video metadata) from peer Macs in a single fast SQLite transaction.
            let catalogOutcome = (try? await self.guideSnapshotCoordinator.mergeRemoteMediaCatalogs(
                preferRemote: true
            )) ?? CloudMediaCatalogMergeOutcome()

            // Apply the freshest remote Guide Snapshot (exact live EPG lineup + referenced videos,
            // channels, and SponsorBlock segments) so Mac #2 renders Mac #1's exact TV Guide immediately.
            let now = Int(Date().timeIntervalSince1970)
            let snapshotOutcome = try await self.guideSnapshotCoordinator.applyLatestRemoteSnapshot(
                now: now,
                preferRemote: true,
                preservingActiveVideo: self.currentPreservingActiveVideo()
            )

            self.availableCloudBackup = await self.cloudTransport.inspectBackupSummary()
            self.didRestoreFromICloudInOnboarding = true

            await self.settingsViewModel.load(preserveFeedback: true)
            self.syncNativeAudioEngineState()
            await self.themeEditorViewModel.load()
            await self.reloadWatchHistoryIfActive()
            // Preserve the restored snapshot slots verbatim; only run local schedule top-up if no snapshot applied.
            await self.guideViewModel.loadGuide(ensureSchedule: !snapshotOutcome.applied)
            self.prefetchSponsorBlockInBackground()

            if catalogOutcome.videosMerged > 0 || catalogOutcome.channelsMerged > 0 {
                self.syncActivityTracker.appendLog(
                    stage: "iCloud Restore",
                    message: "Restored \(catalogOutcome.videosMerged) cached videos and \(catalogOutcome.channelsMerged) channels (including Takeout history titles)."
                )
            }

            if sessionRestore.restoredOAuth || sessionRestore.restoredCookieCount > 0 {
                self.syncActivityTracker.appendLog(
                    stage: "iCloud Restore",
                    message: "Restored Google/YouTube sign-in session (OAuth: \(sessionRestore.restoredOAuth ? "yes" : "unchanged"), \(sessionRestore.restoredCookieCount) YouTube cookies)."
                )
            }
            if snapshotOutcome.applied {
                self.syncActivityTracker.appendLog(
                    stage: "iCloud Restore",
                    message: "Restored \(snapshotOutcome.slotsApplied) live guide slots across \(snapshotOutcome.themesUpdated) themes (\(snapshotOutcome.videosMerged) videos, \(snapshotOutcome.sponsorSegmentsMerged) SponsorBlock segments)."
                )
            }

            // Re-evaluate startup gate: if both media session & OAuth tokens are now active,
            // jump straight into the Live Guide without prompting for Google sign-in.
            if self.startupAuthStep != .ready {
                let didSkipOAuth = await self.loadDidSkipOAuthPreference()
                let restoredSnapshot = StartupAuthSnapshot(
                    hasMediaSession: self.isPremiumSignedIn,
                    hasPremiumMediaCookies: self.mediaSessionHealth.hasPremiumSessionCookies,
                    hasOAuthTokens: self.isOAuthSignedIn,
                    hasConfiguredOAuthClient: self.hasConfiguredOAuthClient,
                    didSkipOAuthForNow: didSkipOAuth
                )
                let nextStep = StartupAuthGate.resolveStep(for: restoredSnapshot, requiresMediaSession: true)
                if nextStep == .ready {
                    self.completeOnboardingAndStartWorkers()
                } else {
                    self.startupAuthStep = nextStep
                }
            }
            return status
        }
    }

    func refreshMediaSessionForOnboarding(autoAdvance: Bool) async {
        let health = await sessionStore.checkYouTubeSessionHealth()
        mediaSessionHealth = health
        isPremiumSignedIn = health.isSignedIn
        await saveCachedMediaSessionReady(health.isSignedIn)
        if health.isSignedIn {
            await backupAuthSessionToICloudIfEnabled()
        }

        if autoAdvance && health.hasPremiumSessionCookies && startupAuthStep == .googleMediaSignIn {
            advanceFromMediaSignIn()
        }
    }

    func advanceFromMediaSignIn() {
        didUserAdvanceOnboarding = true
        if isOAuthSignedIn {
            completeOnboardingAndStartWorkers()
        } else {
            startupAuthStep = .googleOAuthConnect
        }
    }

    func saveOAuthCredentials(clientID: String, clientSecret: String?) async throws {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let config: OAuthClientConfiguration
        if trimmed.hasPrefix("{") {
            // Also support pasting raw client_secret_*.json directly into the field.
            config = try OAuthClientConfigurationStore.parseGoogleClientJSON(Data(trimmed.utf8))
        } else {
            config = OAuthClientConfiguration(clientId: trimmed, clientSecret: clientSecret)
        }
        try await authService.saveAndApplyConfiguration(config, configurationStore: oauthConfigStore)
        let resolved = oauthConfigStore.resolveConfiguration()
        configuredOAuthClientID = resolved.configuration.clientId.isEmpty ? nil : resolved.configuration.clientId
        oauthConfigSource = resolved.source
        await backupOAuthConfigToICloudIfEnabled()
    }

    @discardableResult
    func importOAuthClientJSON(from url: URL) async throws -> String {
        let imported = try oauthConfigStore.importGoogleClientJSON(from: url)
        await authService.updateConfiguration(imported)
        configuredOAuthClientID = imported.clientId
        oauthConfigSource = .keychain
        await backupOAuthConfigToICloudIfEnabled()
        return imported.clientId
    }

    func cancelGoogleOAuthSignIn() {
        activeOAuthTask?.cancel()
        activeOAuthTask = nil
        activeOAuthToken = nil
        isOAuthSignInInProgress = false
        settingsViewModel.statusMessage = nil
        settingsViewModel.errorMessage = nil
    }

    func performGoogleOAuthSignIn() async throws {
        guard await authService.hasConfiguredClientID() else {
            throw DomainError.invalidInput(
                "Enter a Google OAuth Client ID or import your client_secret_*.json file first."
            )
        }

        // Cancel any lingering earlier loopback listener before starting a new sign-in attempt.
        activeOAuthTask?.cancel()

        let attemptToken = UUID()
        activeOAuthToken = attemptToken
        isOAuthSignInInProgress = true
        settingsViewModel.errorMessage = nil
        settingsViewModel.statusMessage = "Waiting for Google sign-in in your browser… (Click Cancel if you closed the browser)"

        let auth = self.authService
        let task = Task<OAuthTokenSet, Error> {
            try await auth.authenticateWithLoopback(timeoutSec: 60) { url in
                _ = await MainActor.run {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        activeOAuthTask = task

        defer {
            if activeOAuthToken == attemptToken {
                activeOAuthTask = nil
                activeOAuthToken = nil
                isOAuthSignInInProgress = false
            }
        }

        let tokens: OAuthTokenSet
        do {
            tokens = try await task.value
        } catch is CancellationError {
            if activeOAuthToken == attemptToken {
                settingsViewModel.statusMessage = nil
            }
            throw CancellationError()
        }

        isOAuthSignedIn = true
        accountEmail = tokens.accountEmail
        await saveLocalAuthSignOutWatermark(0)
        await saveDidSkipOAuthPreference(false)
        await backupAuthSessionToICloudIfEnabled()

        // Complete onboarding as soon as OAuth tokens are persisted so a recoverable network/quota
        // error during initial subscription sync never strands the user on Step 2.
        guard activeOAuthToken == attemptToken, !Task.isCancelled else {
            throw CancellationError()
        }
        if startupAuthStep != .ready {
            completeOnboardingAndStartWorkers()
        }
        selectedDestination = .liveGuide

        do {
            try await syncSubscriptionsAndBuildGuide()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            settingsViewModel.errorMessage = error.localizedDescription
            guideViewModel.errorMessage = error.localizedDescription
        }
    }

    /// Full cache-first ingestion & EPG bootstrap pipeline:
    /// 1. Sync YouTube subscriptions (reusing local DB if already synced within 24h unless forced)
    /// 2. Poll public Atom RSS feeds concurrently (`0` API quota, conditional `ETag`/`304`)
    /// 3. Cache-first batch enrichment (`enrichUncachedVideos`) storing ALL playable videos permanently in SQLite
    /// 4. Assign subscribed channels to starter themes & optionally fill sparse discovery themes within daily budget
    /// 5. Rebuild the rolling 24-hour Live Guide EPG purely from locally stored videos
    func syncSubscriptionsAndBuildGuide(
        forceSubscriptionSync: Bool = false,
        customHeadline: String? = nil,
        footerPrefix: String? = nil,
        prioritizedLowContentThemeIds: Set<String> = []
    ) async throws {
        if let existingTask = inFlightGuideSyncTask {
            try await existingTask.value
            return
        }
        let token = UUID()
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            try await self.performSyncSubscriptionsAndBuildGuide(
                forceSubscriptionSync: forceSubscriptionSync,
                customHeadline: customHeadline,
                footerPrefix: footerPrefix,
                prioritizedLowContentThemeIds: prioritizedLowContentThemeIds
            )
        }
        inFlightGuideSyncToken = token
        inFlightGuideSyncTask = task
        defer {
            if inFlightGuideSyncToken == token {
                inFlightGuideSyncTask = nil
                inFlightGuideSyncToken = nil
            }
        }
        try await task.value
    }

    private func performSyncSubscriptionsAndBuildGuide(
        forceSubscriptionSync: Bool,
        customHeadline: String? = nil,
        footerPrefix: String? = nil,
        prioritizedLowContentThemeIds: Set<String> = []
    ) async throws {
        guideViewModel.beginExternalLoading()
        settingsViewModel.errorMessage = nil
        syncActivityTracker.beginPipeline(
            headline: customHeadline ?? "Syncing YouTube subscriptions & refreshing Live Guide…",
            steps: [
                (id: "subs", title: "YouTube Subscriptions"),
                (id: "rss", title: "Zero-Quota RSS Feeds"),
                (id: "cache", title: "Local Video Metadata Cache"),
                (id: "themes", title: "Theme Assignment & Discovery"),
                (id: "epg", title: "24-Hour Live Guide Schedule")
            ],
            footerPrefix: footerPrefix
        )
        defer { guideViewModel.endExternalLoading() }

        do {
            let nowUnix = Int(Date().timeIntervalSince1970)
            _ = try await StarterThemesCatalog.seedIfEmpty(in: store, now: nowUnix)

            let subscribedChannels: [Channel]
            let lastSubSync = await loadLastSubscriptionsSyncAt()
            let shouldSyncSubs = forceSubscriptionSync
                || lastSubSync == nil
                || (nowUnix - (lastSubSync ?? 0)) >= 86_400

            if shouldSyncSubs {
                settingsViewModel.statusMessage = "Syncing YouTube subscriptions…"
                syncActivityTracker.updateStep(id: "subs", state: .running, detail: "Fetching subscribed channels from YouTube Data API…", progressFraction: 0.3)
                subscribedChannels = try await apiClient.syncSubscriptions()
                await saveLastSubscriptionsSyncAt(nowUnix)
                syncActivityTracker.updateStep(id: "subs", state: .completed, detail: "Synced \(subscribedChannels.count) subscribed channels.")
            } else {
                subscribedChannels = try await store.fetchSubscribedChannels()
                syncActivityTracker.updateStep(id: "subs", state: .completed, detail: "Reused \(subscribedChannels.count) locally stored subscriptions (0 quota).")
            }

            var newlyEnrichedCount = 0
            var reusedCachedCount = 0
            let settingsSnapshot = try await store.fetchCurationSettings()

            var channelsToPoll = subscribedChannels.filter {
                !$0.isBlocked && $0.channelId.hasPrefix("UC") && $0.channelId != YouTubeDataAPIClient.unavailablePlaceholderChannelId
            }
            var polledChannelIds = Set(channelsToPoll.map(\.channelId))
            // Also poll all non-blocked creators explicitly assigned to active themes (0 API quota).
            let themeAssignedChannels = (try? await store.fetchAllThemeAssignedChannels()) ?? []
            for assigned in themeAssignedChannels
            where !assigned.isBlocked
                && assigned.channelId.hasPrefix("UC")
                && assigned.channelId != YouTubeDataAPIClient.unavailablePlaceholderChannelId
                && polledChannelIds.insert(assigned.channelId).inserted {
                channelsToPoll.append(assigned)
            }
            if settingsSnapshot.pollImplicitFavoriteCreators && settingsSnapshot.preferSubscribedRatio < 1.0 {
                let implicitFavorites = (try? await ImplicitCreatorTracker().findImplicitFavoriteChannels(
                    in: store,
                    now: nowUnix
                )) ?? []
                for fav in implicitFavorites
                where !fav.isBlocked
                    && fav.channelId.hasPrefix("UC")
                    && fav.channelId != YouTubeDataAPIClient.unavailablePlaceholderChannelId
                    && polledChannelIds.insert(fav.channelId).inserted {
                    channelsToPoll.append(fav)
                }
            }
            // Poll stalest channels first so HTTP 429 interruptions never permanently starve late-alphabet creators.
            channelsToPoll.sort { lhs, rhs in
                let lPolled = lhs.lastPolledAt ?? 0
                let rPolled = rhs.lastPolledAt ?? 0
                if lPolled != rPolled { return lPolled < rPolled }
                return lhs.channelId < rhs.channelId
            }

            if !channelsToPoll.isEmpty {
                try Task.checkCancellation()
                settingsViewModel.statusMessage = "Polling zero-quota RSS feeds for \(channelsToPoll.count) channels…"
                syncActivityTracker.updateStep(id: "rss", state: .running, detail: "Polling Atom feeds for \(channelsToPoll.count) creators (0 API quota)…", progressFraction: 0.4)
                let results = await rssPoller.pollChannels(channelsToPoll)
                try Task.checkCancellation()

                // Collect stubs per channel: take a balanced 3-per-channel breadth pass first,
                // then fill remaining slots up to 1,000 sorted by newest `publishedAt DESC`.
                let channelsById = Dictionary(uniqueKeysWithValues: channelsToPoll.map { ($0.channelId, $0) })
                var rssMetadataUpdates: [(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int)] = []
                rssMetadataUpdates.reserveCapacity(results.count)
                var stubsByChannel: [[RSSVideoStub]] = []
                var allStubs: [RSSVideoStub] = []
                var updatedFeeds = 0
                var notModifiedFeeds = 0
                for result in results {
                    switch result.status {
                    case .updated(let stubs, let etag, let lastModified):
                        updatedFeeds += 1
                        rssMetadataUpdates.append((
                            channelId: result.channelId,
                            etag: etag,
                            lastModified: lastModified,
                            lastPolledAt: result.polledAt
                        ))
                        if !stubs.isEmpty {
                            stubsByChannel.append(stubs)
                            allStubs.append(contentsOf: stubs)
                        }
                    case .notModified:
                        notModifiedFeeds += 1
                        if let existing = channelsById[result.channelId] {
                            rssMetadataUpdates.append((
                                channelId: result.channelId,
                                etag: existing.rssETag,
                                lastModified: existing.rssLastModified,
                                lastPolledAt: result.polledAt
                            ))
                        }
                    case .failed:
                        break
                    }
                }
                if !rssMetadataUpdates.isEmpty {
                    try? await store.updateChannelRSSMetadataBatch(rssMetadataUpdates)
                }

                // Gather up to 1,000 IDs: 3 newest per creator breadth pass, then global newest uploads.
                var candidateIds: [String] = []
                var seenIds: Set<String> = []
                let maxBatchSample = 1000
                for depth in 0..<3 where candidateIds.count < maxBatchSample {
                    for channelStubs in stubsByChannel {
                        if depth < channelStubs.count {
                            let vid = channelStubs[depth].videoId
                            if seenIds.insert(vid).inserted {
                                candidateIds.append(vid)
                                if candidateIds.count >= maxBatchSample { break }
                            }
                        }
                    }
                }
                if candidateIds.count < maxBatchSample {
                    let newestRemaining = allStubs
                        .filter { !seenIds.contains($0.videoId) }
                        .sorted { $0.publishedAt > $1.publishedAt }
                    for stub in newestRemaining {
                        if seenIds.insert(stub.videoId).inserted {
                            candidateIds.append(stub.videoId)
                            if candidateIds.count >= maxBatchSample { break }
                        }
                    }
                }
                syncActivityTracker.updateStep(
                    id: "rss",
                    state: .completed,
                    detail: "Polled \(channelsToPoll.count) feeds (\(updatedFeeds) updated, \(notModifiedFeeds) cached 304) • \(candidateIds.count) candidate videos."
                )
                lastRSSPollCompletedAt = Int(Date().timeIntervalSince1970)

                if !candidateIds.isEmpty {
                    settingsViewModel.statusMessage = "Caching metadata for new videos (reusing locally stored videos)…"
                    syncActivityTracker.updateStep(id: "cache", state: .running, detail: "Checking \(candidateIds.count) videos against local SQLite cache…", progressFraction: 0.4)
                    let result = try await apiClient.enrichUncachedVideos(videoIds: candidateIds)
                    reusedCachedCount = result.cached.count
                    newlyEnrichedCount = result.newlyFetched.count
                    syncActivityTracker.updateStep(
                        id: "cache",
                        state: .completed,
                        detail: "\(newlyEnrichedCount) newly stored • \(reusedCachedCount) reused from local cache."
                    )
                } else {
                    syncActivityTracker.updateStep(id: "cache", state: .completed, detail: "All RSS videos already up to date.")
                }
            } else {
                syncActivityTracker.updateStep(id: "rss", state: .completed, detail: "No subscribed channels to poll.")
                syncActivityTracker.updateStep(id: "cache", state: .completed, detail: "Skipped (no RSS candidates).")
            }

            syncActivityTracker.updateStep(id: "themes", state: .running, detail: "Syncing YouTube feeds & routing videos to themes…", progressFraction: 0.25)
            let settings = try await store.fetchCurationSettings()
            if isPremiumSignedIn && (settings.syncYouTubeHomeFeed || settings.syncWatchLaterFeed) {
                if let feedSummary = try? await feedSyncService.syncFeedsNow() {
                    _ = try? await StarterThemesCatalog.ensureSmartFeedChannelsOnce(
                        in: store,
                        includeForYou: feedSummary.homeFeedCount > 0,
                        includeWatchLater: feedSummary.watchLaterCount > 0,
                        now: nowUnix
                    )
                    feedSyncStatus = await feedSyncService.status()
                }
            }
            let allStoredVideos = try await store.fetchAllVideos()
            try await StarterThemesCatalog.assignSubscribedChannels(
                subscribedChannels,
                videos: allStoredVideos,
                in: store
            )
            if settings.autoRouteFeedVideosToThemes {
                let routedCount = (try? await SmartThemeRouter().routeAndPersist(in: store, now: nowUnix)) ?? 0
                feedSyncStatus.routedVideoCount = routedCount
            }

            // When discovery is permitted (`preferSubscribedRatio < 1.0`), populate sparse starter themes
            // capped to 4 sparsest themes per sync (`maxQueries: 1` each) using playable, unwatched,
            // smart-routed counts and breaking immediately on daily quota exhaustion.
            var discoveredThemesCount = 0
            if settings.preferSubscribedRatio < 1.0 {
                try Task.checkCancellation()
                let activeThemes = try await store.fetchActiveThemes()
                let queryableThemes = activeThemes.filter { !$0.discoveryQueries.isEmpty }
                let allSmartAssignments = (try? await store.fetchAllSmartThemeAssignments()) ?? []
                let smartCountByTheme = Dictionary(grouping: allSmartAssignments, by: \.themeId).mapValues { Set($0.map(\.videoId)) }
                let allWatch = (try? await store.fetchAllWatchHistory()) ?? []
                let watchedIds = Set(allWatch.filter { $0.isConsideredWatched(settings: settings) }.map(\.videoId))
                let blockedChIds = Set(((try? await store.fetchBlockedChannels()) ?? []).map(\.channelId))
                let playableUnwatchedVideos = allStoredVideos.filter { v in
                    v.rawDurationSec > 0
                        && !v.isUnavailable
                        && !v.isDismissed
                        && !v.isLiveOrUpcoming
                        && !blockedChIds.contains(v.channelId)
                        && (!settings.doNotReplayWatched || !watchedIds.contains(v.videoId))
                }
                var sparseThemes: [(theme: Theme, localCount: Int, isPrioritized: Bool)] = []
                for theme in queryableThemes {
                    let assignedIds = try await store.fetchChannelIds(forTheme: theme.themeId)
                    let smartIds = smartCountByTheme[theme.themeId] ?? []
                    let localCount = playableUnwatchedVideos.filter { v in
                        (assignedIds.contains(v.channelId) || v.discoveryThemeId == theme.themeId || smartIds.contains(v.videoId))
                            && (theme.allowShorts || !v.isShort)
                            && v.rawDurationSec >= theme.minDurationSec
                            && v.rawDurationSec <= theme.maxDurationSec
                    }.count
                    let isPriority = prioritizedLowContentThemeIds.contains(theme.themeId)
                    if localCount < 8 || isPriority {
                        sparseThemes.append((theme: theme, localCount: localCount, isPrioritized: isPriority))
                    }
                }
                sparseThemes.sort { lhs, rhs in
                    if lhs.isPrioritized != rhs.isPrioritized { return lhs.isPrioritized }
                    if lhs.localCount != rhs.localCount { return lhs.localCount < rhs.localCount }
                    return lhs.theme.channelNumber < rhs.theme.channelNumber
                }
                let cappedDiscoveryThemes = Array(sparseThemes.prefix(4).map(\.theme))
                for (index, theme) in cappedDiscoveryThemes.enumerated() {
                    try Task.checkCancellation()
                    let frac = 0.3 + (0.65 * Double(index + 1) / Double(max(1, cappedDiscoveryThemes.count)))
                    settingsViewModel.statusMessage = "Discovering & caching videos for \(theme.name)…"
                    syncActivityTracker.updateStep(
                        id: "themes",
                        state: .running,
                        detail: "Discovering & caching videos for \(theme.name)…",
                        progressFraction: frac
                    )
                    do {
                        let discovered = try await apiClient.discoverVideos(
                            forTheme: theme,
                            preferSubscribedRatio: settings.preferSubscribedRatio,
                            forceRefresh: false,
                            maxQueries: 1
                        )
                        if !discovered.isEmpty {
                            discoveredThemesCount += 1
                        }
                    } catch DomainError.quotaExceeded {
                        syncActivityTracker.appendLog(
                            stage: "Discovery",
                            message: "Daily YouTube search quota reached; skipping remaining discovery themes.",
                            isError: true
                        )
                        break
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        syncActivityTracker.appendLog(
                            stage: "Discovery",
                            message: "Skipped discovery for \(theme.name): \(error.localizedDescription)",
                            isError: true
                        )
                    }
                }
            }
            syncActivityTracker.updateStep(
                id: "themes",
                state: .completed,
                detail: discoveredThemesCount > 0
                    ? "Assigned channels and cached discovery videos for \(discoveredThemesCount) sparse themes."
                    : "Assigned channels across active themes from local cache."
            )

            settingsViewModel.statusMessage = "Updating 24-hour Live Guide schedule from local cache…"
            syncActivityTracker.updateStep(id: "epg", state: .running, detail: "Packing rolling 24-hour schedule & SponsorBlock durations…", progressFraction: 0.5)
            let scheduleNow = Int(Date().timeIntervalSince1970)
            let existingUpcomingSlots = ((try? await store.fetchAllSlots(from: scheduleNow, to: scheduleNow + 86_400)) ?? [])
                .filter { $0.endTime > scheduleNow }
            if existingUpcomingSlots.isEmpty {
                await guideViewModel.rebuildGuide()
                if let rebuildError = guideViewModel.errorMessage {
                    throw DomainError.syncError(rebuildError)
                }
            } else {
                // Preserve an already-populated schedule (such as a freshly restored iCloud Guide Snapshot)
                // while topping up any sparse themes and evicting watched/blocked entries.
                try await scheduler.ensureRollingSchedule(
                    now: scheduleNow,
                    preservingActiveVideo: currentPreservingActiveVideo()
                )
                await guideViewModel.loadGuide(ensureSchedule: false)
            }
            settingsViewModel.markScheduleRebuilt()
            await themeEditorViewModel.load()
            await settingsViewModel.load(preserveFeedback: true)
            await sponsorBlockStatsViewModel.load()

            let totalStored = (try? await store.countVideos()) ?? allStoredVideos.count
            let activeCount = guideViewModel.themes.count
            let finalSummary = "Synced \(subscribedChannels.count) subscriptions • \(newlyEnrichedCount) newly stored, \(reusedCachedCount) reused from cache (\(totalStored) videos cached locally)."
            settingsViewModel.statusMessage = finalSummary
            syncActivityTracker.updateStep(id: "epg", state: .completed, detail: "Scheduled \(activeCount) active channels from \(totalStored) cached videos.")
            syncActivityTracker.finishPipeline(headline: finalSummary)
            prefetchSponsorBlockInBackground()
            markLocalScheduleMutationAndPublishSnapshot()
            if isGeminiRoutingConfiguredAndEnabled {
                scheduleBackgroundGeminiRouting(themeIds: nil, debounceSec: 1.0)
            }
        } catch {
            syncActivityTracker.finishPipeline(headline: "Sync failed", error: error.localizedDescription)
            throw error
        }
    }

    func handleRebuildGuideAction() async {
        if isOAuthSignedIn {
            let videosEmpty = ((try? await store.countVideos()) ?? 0) == 0
            if videosEmpty {
                do {
                    try await syncSubscriptionsAndBuildGuide(forceSubscriptionSync: false)
                    return
                } catch {
                    settingsViewModel.errorMessage = error.localizedDescription
                    guideViewModel.errorMessage = error.localizedDescription
                    return
                }
            }
        }
        syncActivityTracker.beginPipeline(
            headline: "Rebuilding 24-hour Live Guide from local video cache…",
            steps: [(id: "epg", title: "Rebuild Live Guide Schedule")]
        )
        syncActivityTracker.updateStep(id: "epg", state: .running, detail: "Scheduling local cached videos across active themes…", progressFraction: 0.5)
        await guideViewModel.rebuildGuide()
        if let rebuildError = guideViewModel.errorMessage {
            syncActivityTracker.updateStep(id: "epg", state: .failed, detail: rebuildError)
            syncActivityTracker.finishPipeline(headline: "Guide rebuild failed", error: rebuildError)
            return
        }
        settingsViewModel.markScheduleRebuilt()
        await settingsViewModel.load(preserveFeedback: true)
        syncActivityTracker.updateStep(id: "epg", state: .completed, detail: "Rebuilt \(guideViewModel.themes.count) channels from local cache.")
        syncActivityTracker.finishPipeline(headline: "Guide rebuilt from local cache (\(settingsViewModel.cachedVideoCount) videos cached).")
        prefetchSponsorBlockInBackground()
        markLocalScheduleMutationAndPublishSnapshot()
    }

    /// Regenerates all active channels (or a single `themeId`) with a completely fresh list of
    /// videos: pulls uncached RSS uploads, deeper back-catalog uploads (`playlistItems.list`),
    /// and fresh paginated/rotated discovery queries (when discovery is enabled), then shuffles
    /// out previously scheduled videos via `EPGScheduler.regenerateSchedule`.
    func handleRegenerateGuideAction(
        themeId: String? = nil,
        fetchFreshFromYouTube: Bool = true
    ) async {
        guard !isShutDown else { return }
        // Queue after any active sync/regeneration instead of silently dropping the user's regeneration request.
        if let existingTask = inFlightGuideSyncTask {
            _ = try? await existingTask.value
            guard !isShutDown, !Task.isCancelled else { return }
        }
        let token = UUID()
        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { return }
            await self.performRegenerateGuideAction(
                themeId: themeId,
                fetchFreshFromYouTube: fetchFreshFromYouTube
            )
        }
        inFlightGuideSyncToken = token
        inFlightGuideSyncTask = task
        defer {
            if inFlightGuideSyncToken == token {
                inFlightGuideSyncTask = nil
                inFlightGuideSyncToken = nil
            }
        }
        try? await task.value
    }

    private func performRegenerateGuideAction(
        themeId: String?,
        fetchFreshFromYouTube: Bool
    ) async {
        guideViewModel.beginExternalLoading()
        defer { guideViewModel.endExternalLoading() }

        let targetTheme: Theme?
        if let themeId {
            targetTheme = try? await store.fetchTheme(id: themeId)
            guard targetTheme != nil else {
                guideViewModel.errorMessage = "Channel not found."
                return
            }
        } else {
            targetTheme = nil
        }

        let targetLabel = targetTheme?.name ?? "all channels"
        let footerPrefix = targetTheme.map { "Regenerating \($0.name)" } ?? "Generating new lineup"
        var signedInOAuth = isOAuthSignedIn
        if fetchFreshFromYouTube && !signedInOAuth {
            signedInOAuth = await authService.isSignedIn()
        }
        let shouldFetchRemote = fetchFreshFromYouTube && signedInOAuth

        var steps: [(id: String, title: String)] = []
        if shouldFetchRemote {
            steps.append((id: "rss", title: "Latest Channel Feeds"))
            steps.append((id: "catalog", title: "Deeper Back-Catalog Uploads"))
            steps.append((id: "discovery", title: "Fresh Discovery Queries"))
        }
        steps.append((id: "epg", title: "Shuffle Fresh Lineup"))

        syncActivityTracker.beginPipeline(
            headline: "Generating a completely new video lineup for \(targetLabel)…",
            steps: steps,
            footerPrefix: footerPrefix
        )

        var newlyFetchedCount = 0

        if shouldFetchRemote {
            let nowUnix = Int(Date().timeIntervalSince1970)
            let allSubscribed = (try? await store.fetchSubscribedChannels()) ?? []
            let allThemeAssigned = (try? await store.fetchAllThemeAssignedChannels()) ?? []
            let targetChannels: [Channel]
            if let targetTheme {
                let assignedIds = (try? await store.fetchChannelIds(forTheme: targetTheme.themeId)) ?? []
                var combined: [Channel] = []
                var seenIds: Set<String> = []
                for ch in (allSubscribed + allThemeAssigned) where assignedIds.contains(ch.channelId) && !ch.isBlocked {
                    if seenIds.insert(ch.channelId).inserted {
                        combined.append(ch)
                    }
                }
                targetChannels = combined
            } else {
                var combined: [Channel] = []
                var seenIds: Set<String> = []
                for ch in (allSubscribed + allThemeAssigned) where !ch.isBlocked {
                    if seenIds.insert(ch.channelId).inserted {
                        combined.append(ch)
                    }
                }
                targetChannels = combined
            }

            // 1. Zero-quota RSS poll for newest uploads
            if !targetChannels.isEmpty {
                syncActivityTracker.updateStep(
                    id: "rss",
                    state: .running,
                    detail: "Checking \(targetChannels.count) channel feeds for newest uploads…",
                    progressFraction: 0.4
                )
                let pollResults = await rssPoller.pollChannels(targetChannels)
                lastRSSPollCompletedAt = nowUnix
                var rssCandidateIds: [String] = []
                var seenRssIds: Set<String> = []
                for result in pollResults {
                    if case .updated(let stubs, let etag, let lastModified) = result.status {
                        try? await store.updateChannelRSSMetadata(
                            channelId: result.channelId,
                            etag: etag,
                            lastModified: lastModified,
                            lastPolledAt: result.polledAt
                        )
                        for stub in stubs where seenRssIds.insert(stub.videoId).inserted {
                            rssCandidateIds.append(stub.videoId)
                        }
                    }
                }
                if !rssCandidateIds.isEmpty {
                    if let enriched = try? await apiClient.enrichUncachedVideos(videoIds: Array(rssCandidateIds.prefix(300))) {
                        newlyFetchedCount += enriched.newlyFetched.count
                    }
                }
                syncActivityTracker.updateStep(
                    id: "rss",
                    state: .completed,
                    detail: "Checked \(targetChannels.count) feeds."
                )
            } else {
                syncActivityTracker.updateStep(
                    id: "rss",
                    state: .completed,
                    detail: "No subscribed channels to poll."
                )
            }

            // 2. Deeper back-catalog uploads via playlistItems.list (1 unit per 50 video IDs)
            if !targetChannels.isEmpty {
                let deepLimit = targetTheme == nil ? 25 : 50
                syncActivityTracker.updateStep(
                    id: "catalog",
                    state: .running,
                    detail: "Pulling older back-catalog uploads (up to \(min(deepLimit, targetChannels.count)) creators)…",
                    progressFraction: 0.45
                )
                do {
                    let deepResult = try await apiClient.fetchDeeperUploads(
                        forChannels: targetChannels,
                        maxChannels: deepLimit
                    )
                    newlyFetchedCount += deepResult.newlyFetched.count
                    syncActivityTracker.updateStep(
                        id: "catalog",
                        state: .completed,
                        detail: "Scanned \(deepResult.channelsFetched) creators • \(deepResult.newlyFetched.count) new videos cached."
                    )
                } catch {
                    syncActivityTracker.updateStep(
                        id: "catalog",
                        state: .failed,
                        detail: "Back-catalog fetch skipped: \(error.localizedDescription)"
                    )
                }
            } else {
                syncActivityTracker.updateStep(
                    id: "catalog",
                    state: .completed,
                    detail: "No subscribed channels for back-catalog fetch."
                )
            }

            // 3. Fresh paginated/rotated discovery queries (when discovery is enabled)
            let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
            if settings.preferSubscribedRatio < 1.0 {
                let candidateThemes: [Theme]
                if let targetTheme {
                    candidateThemes = targetTheme.discoveryQueries.isEmpty ? [] : [targetTheme]
                } else {
                    let allActive = (try? await store.fetchActiveThemes()) ?? []
                    let queryable = allActive.filter { !$0.discoveryQueries.isEmpty }
                    let allVideos = (try? await store.fetchCandidateVideos()) ?? []
                    var countsByTheme: [String: Int] = [:]
                    for video in allVideos {
                        if let discThemeId = video.discoveryThemeId {
                            countsByTheme[discThemeId, default: 0] += 1
                        }
                    }
                    candidateThemes = Array(
                        queryable.sorted { lhs, rhs in
                            let lCount = countsByTheme[lhs.themeId] ?? 0
                            let rCount = countsByTheme[rhs.themeId] ?? 0
                            if lCount != rCount { return lCount < rCount }
                            return lhs.channelNumber < rhs.channelNumber
                        }.prefix(6)
                    )
                }

                if candidateThemes.isEmpty {
                    syncActivityTracker.updateStep(
                        id: "discovery",
                        state: .completed,
                        detail: "No discovery queries configured."
                    )
                } else {
                    var discThemesUpdated = 0
                    let perThemeQueries = targetTheme == nil ? 1 : 2
                    for (idx, theme) in candidateThemes.enumerated() {
                        let frac = 0.2 + (0.75 * Double(idx + 1) / Double(max(1, candidateThemes.count)))
                        syncActivityTracker.updateStep(
                            id: "discovery",
                            state: .running,
                            detail: "Discovering fresh videos for \(theme.name)…",
                            progressFraction: frac
                        )
                        do {
                            let discovered = try await apiClient.discoverVideos(
                                forTheme: theme,
                                preferSubscribedRatio: settings.preferSubscribedRatio,
                                forceRefresh: true,
                                maxQueries: perThemeQueries
                            )
                            if !discovered.isEmpty {
                                discThemesUpdated += 1
                                newlyFetchedCount += discovered.count
                            }
                        } catch DomainError.quotaExceeded {
                            syncActivityTracker.appendLog(
                                stage: "Discovery",
                                message: "Daily YouTube search quota reached; skipping remaining themes.",
                                isError: true
                            )
                            break
                        } catch {
                            syncActivityTracker.appendLog(
                                stage: "Discovery",
                                message: "Skipped fresh discovery for \(theme.name): \(error.localizedDescription)",
                                isError: true
                            )
                        }
                    }
                    syncActivityTracker.updateStep(
                        id: "discovery",
                        state: .completed,
                        detail: "Refreshed discovery queries for \(discThemesUpdated) theme(s)."
                    )
                }
            } else {
                syncActivityTracker.updateStep(
                    id: "discovery",
                    state: .completed,
                    detail: "Skipped (subscribed-only mode)."
                )
            }

            if newlyFetchedCount > 0, let allStoredVideos = try? await store.fetchAllVideos() {
                try? await StarterThemesCatalog.assignSubscribedChannels(
                    allSubscribed,
                    videos: allStoredVideos,
                    in: store
                )
            }
        }

        // Refresh personalized YouTube Home/Subscriptions/Watch Later feeds + smart theme routing on New Lineup.
        let regenSettings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        let regenNow = Int(Date().timeIntervalSince1970)
        if fetchFreshFromYouTube && isPremiumSignedIn && (regenSettings.syncYouTubeHomeFeed || regenSettings.syncWatchLaterFeed) {
            if let feedSummary = try? await feedSyncService.syncFeedsNow() {
                newlyFetchedCount += feedSummary.newlyEnrichedCount
                _ = try? await StarterThemesCatalog.ensureSmartFeedChannelsOnce(
                    in: store,
                    includeForYou: feedSummary.homeFeedCount > 0,
                    includeWatchLater: feedSummary.watchLaterCount > 0,
                    now: regenNow
                )
                feedSyncStatus = await feedSyncService.status()
            }
        }
        if regenSettings.autoRouteFeedVideosToThemes {
            if fetchFreshFromYouTube && isGeminiRoutingConfiguredAndEnabled {
                await cancelAndAwaitBackgroundGeminiTasks()
                guard !isShutDown, !Task.isCancelled else { return }
                beginGeminiRunActivity()
                defer { endGeminiRunActivity() }
                let scopedIds = targetTheme.flatMap { SpecialThemeIDs.isExcludedFromSmartTopicRouting($0.themeId) ? nil : Set([$0.themeId]) }
                let hybridSummary = (try? await HybridSmartThemeRouter().routeAndPersist(
                    in: store,
                    now: regenNow,
                    client: geminiClient,
                    thumbnailFetcher: regenSettings.geminiIncludeThumbnails ? thumbnailFetcher : nil,
                    targetThemeIds: scopedIds,
                    fallbackRoutingInstructions: StarterThemesCatalog.defaultRoutingInstructionsMap()
                )) ?? SmartRoutingRunSummary()
                feedSyncStatus.routedVideoCount = hybridSummary.totalAssigned
                lastGeminiRunAt = regenNow
                lastGeminiSummary = Self.formatGeminiSummary(hybridSummary)
                lastGeminiError = hybridSummary.lastError
            } else {
                let routedCount = (try? await SmartThemeRouter().routeAndPersist(in: store, now: regenNow)) ?? 0
                feedSyncStatus.routedVideoCount = routedCount
            }
        }

        // 4. Shuffle a completely fresh lineup preferring unseen videos
        syncActivityTracker.updateStep(
            id: "epg",
            state: .running,
            detail: "Shuffling brand-new lineup for \(targetLabel)…",
            progressFraction: 0.6
        )
        if let targetTheme {
            await guideViewModel.regenerateChannel(themeId: targetTheme.themeId)
        } else {
            await guideViewModel.regenerateGuide()
        }

        if let regenError = guideViewModel.errorMessage {
            syncActivityTracker.updateStep(id: "epg", state: .failed, detail: regenError)
            syncActivityTracker.finishPipeline(headline: "Lineup regeneration failed", error: regenError)
            return
        }

        settingsViewModel.markScheduleRebuilt()
        await themeEditorViewModel.load()
        await settingsViewModel.load(preserveFeedback: true)
        await sponsorBlockStatsViewModel.load()
        prefetchSponsorBlockInBackground()
        markLocalScheduleMutationAndPublishSnapshot()

        let channelCount = targetTheme == nil ? guideViewModel.themes.count : 1
        let summary = shouldFetchRemote
            ? "Generated new lineup across \(channelCount) channel(s) (\(newlyFetchedCount) new videos fetched)."
            : "Shuffled new lineup across \(channelCount) channel(s) from local cache."
        settingsViewModel.statusMessage = summary
        syncActivityTracker.updateStep(id: "epg", state: .completed, detail: summary)
        syncActivityTracker.finishPipeline(headline: summary)
    }

    private func loadLastSubscriptionsSyncAt() async -> Int? {
        guard let stored = try? await store.fetchSetting(key: "last_subscriptions_sync_at") else {
            return nil
        }
        return Int(stored.valueJSON)
    }

    private func saveLastSubscriptionsSyncAt(_ unix: Int) async {
        try? await store.saveSetting(
            key: "last_subscriptions_sync_at",
            valueJSON: String(unix),
            updatedAt: unix
        )
    }

    func skipOAuthDuringOnboarding() async {
        didUserAdvanceOnboarding = true
        await saveDidSkipOAuthPreference(true)
        completeOnboardingAndStartWorkers()
    }

    func enterAppWithoutFullSignIn() async {
        didUserAdvanceOnboarding = true
        await saveDidSkipOAuthPreference(true)
        completeOnboardingAndStartWorkers()
    }

    func presentStartupLoginFlow() {
        didUserAdvanceOnboarding = true
        startupAuthStep = isPremiumSignedIn ? .googleOAuthConnect : .googleMediaSignIn
    }

    func presentRecommendedThemes() {
        isPresentingRecommendedThemes = true
        Task {
            await recommendedThemesViewModel.analyze(enrichMissingMetadata: true)
            historySyncStatus = await historySyncService.status()
            await watchHistoryViewModel.load()
            await settingsViewModel.load(preserveFeedback: true)
        }
    }

    private func completeOnboardingAndStartWorkers() {
        didUserAdvanceOnboarding = true
        startupAuthStep = .ready
        startBackgroundWorkers()
        if inFlightGuideSyncTask == nil {
            launchStartupLowContentChannelRefreshIfNeeded(
                hadInitialLowChannels: false,
                initialAffectedCount: 0
            )
        }
    }

    /// Immediately refreshes channels that are empty or have less than 3 hours of content queued
    /// at startup, surfacing active progress in the bottom status bar via `SyncActivityTracker`.
    private func launchStartupLowContentChannelRefreshIfNeeded(
        hadInitialLowChannels: Bool,
        initialAffectedCount: Int
    ) {
        guard !didRunStartupChannelRefresh, !isShutDown, startupAuthStep == .ready else {
            if hadInitialLowChannels && syncActivityTracker.isSyncing && inFlightGuideSyncTask == nil {
                syncActivityTracker.finishPipeline(headline: "Guide Ready")
            }
            return
        }
        didRunStartupChannelRefresh = true

        let currentAudit = guideViewModel.auditChannelQueues()
        guard currentAudit.needsImmediateRefresh else {
            if hadInitialLowChannels && syncActivityTracker.isSyncing && inFlightGuideSyncTask == nil {
                syncActivityTracker.updateStep(
                    id: "remote",
                    state: .completed,
                    detail: "All channels now have 3+ hours queued."
                )
                syncActivityTracker.finishPipeline(
                    headline: "Refreshed \(initialAffectedCount) channels from local cache."
                )
            }
            return
        }

        // Increment loading synchronously before `bootstrapPhase2Task`'s `defer` exits so
        // the bottom-bar spinner never flickers off between Phase 2 and the startup refresh.
        guideViewModel.beginExternalLoading()
        if !syncActivityTracker.isSyncing {
            syncActivityTracker.beginPipeline(
                headline: currentAudit.refreshingStatusMessage,
                steps: [
                    (id: "local", title: "Local Guide Schedule"),
                    (id: "remote", title: "YouTube Channels & Feeds")
                ],
                footerPrefix: currentAudit.footerRefreshPrefix
            )
            syncActivityTracker.updateStep(
                id: "local",
                state: .completed,
                detail: "Checked local schedule across \(guideViewModel.themes.count) active channels."
            )
        }
        syncActivityTracker.updateStep(
            id: "remote",
            state: .running,
            detail: currentAudit.refreshingStatusMessage,
            progressFraction: 0.35
        )

        let pendingICloud = initialICloudSyncTask
        startupChannelRefreshTask?.cancel()
        startupChannelRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.guideViewModel.endExternalLoading()
                self.startupChannelRefreshTask = nil
            }
            if let pendingICloud {
                await pendingICloud.value
            }
            guard !Task.isCancelled, !self.isShutDown else { return }

            let postICloudAudit = self.guideViewModel.auditChannelQueues()
            guard postICloudAudit.needsImmediateRefresh else {
                if self.syncActivityTracker.isSyncing && self.inFlightGuideSyncTask == nil {
                    self.syncActivityTracker.updateStep(
                        id: "remote",
                        state: .completed,
                        detail: "Restored channels from iCloud sync."
                    )
                    self.syncActivityTracker.finishPipeline(
                        headline: "Channels refreshed from iCloud sync."
                    )
                }
                return
            }

            var signedInOAuth = self.isOAuthSignedIn
            if !signedInOAuth {
                signedInOAuth = await self.authService.isSignedIn()
            }
            guard !Task.isCancelled, !self.isShutDown else { return }

            if signedInOAuth {
                do {
                    try await self.syncSubscriptionsAndBuildGuide(
                        forceSubscriptionSync: false,
                        customHeadline: postICloudAudit.refreshingStatusMessage,
                        footerPrefix: postICloudAudit.footerRefreshPrefix,
                        prioritizedLowContentThemeIds: Set(postICloudAudit.affectedThemeIds)
                    )
                } catch {
                    self.syncActivityTracker.appendLog(
                        stage: "Startup Refresh",
                        message: "Automatic low-content channel refresh failed: \(error.localizedDescription)",
                        isError: true
                    )
                }
            } else {
                self.syncActivityTracker.updateStep(
                    id: "remote",
                    state: .running,
                    detail: "Rebuilding \(postICloudAudit.affectedCount) channel(s) from local cache (sign in with OAuth to fetch new videos)…",
                    progressFraction: 0.7
                )
                let now = Int(Date().timeIntervalSince1970)
                try? await self.scheduler.ensureRollingSchedule(
                    now: now,
                    preservingActiveVideo: self.currentPreservingActiveVideo()
                )
                guard !Task.isCancelled, !self.isShutDown else { return }
                await self.guideViewModel.loadGuide(ensureSchedule: false)
                guard !Task.isCancelled, !self.isShutDown else { return }
                self.prefetchSponsorBlockInBackground()
                let remainingAudit = self.guideViewModel.auditChannelQueues()
                let summary: String
                if remainingAudit.needsImmediateRefresh {
                    summary = "\(remainingAudit.affectedCount) channel(s) still under 3h (sign in with Google OAuth to fetch new videos)."
                } else {
                    summary = "Refreshed \(postICloudAudit.affectedCount) channel(s) from local cache."
                }
                self.syncActivityTracker.updateStep(
                    id: "remote",
                    state: .completed,
                    detail: summary
                )
                self.syncActivityTracker.finishPipeline(headline: summary)
            }
        }
    }

    private func loadDidSkipOAuthPreference() async -> Bool {
        guard let stored = try? await store.fetchSetting(key: StartupAuthGate.skippedOAuthSettingKey) else {
            return false
        }
        return stored.valueJSON == "true"
    }

    private func saveDidSkipOAuthPreference(_ skipped: Bool) async {
        try? await store.saveSetting(
            key: StartupAuthGate.skippedOAuthSettingKey,
            valueJSON: skipped ? "true" : "false",
            updatedAt: Int(Date().timeIntervalSince1970)
        )
    }

    // MARK: - Settings Context

    func makeSettingsAccountContext() -> SettingsAccountContext {
        SettingsAccountContext(
            oauthClientID: configuredOAuthClientID,
            isOAuthSignedIn: isOAuthSignedIn,
            accountEmail: accountEmail,
            initialHistorySyncStatus: historySyncStatus,
            initialFeedSyncStatus: feedSyncStatus,
            onSaveOAuthCredentials: { [weak self] clientID, clientSecret in
                guard let self else { return }
                try await self.saveOAuthCredentials(clientID: clientID, clientSecret: clientSecret)
            },
            onImportOAuthClientJSON: { [weak self] url in
                guard let self else { return "" }
                return try await self.importOAuthClientJSON(from: url)
            },
            onOAuthSignIn: { [weak self] in
                guard let self else { return }
                do {
                    try await self.performGoogleOAuthSignIn()
                } catch is CancellationError {
                    self.settingsViewModel.statusMessage = nil
                } catch {
                    self.settingsViewModel.statusMessage = nil
                    self.settingsViewModel.errorMessage = error.localizedDescription
                }
            },
            onCancelOAuthSignIn: { [weak self] in
                self?.cancelGoogleOAuthSignIn()
            },
            onOAuthSignOut: { [weak self] in
                guard let self else { return }
                do {
                    try await self.authService.signOut()
                    let signOutAt = Int(Date().timeIntervalSince1970)
                    await self.saveLocalAuthSignOutWatermark(signOutAt)
                    let settings = (try? await self.store.fetchCurationSettings()) ?? CurationSettings()
                    if settings.cloudKitSyncEnabled && settings.syncAuthSessionsViaICloud {
                        try? await self.clearCloudAuthSessions()
                    }
                    self.isOAuthSignedIn = false
                    self.accountEmail = nil
                    self.settingsViewModel.statusMessage = "Signed out of Google OAuth."
                } catch {
                    self.settingsViewModel.errorMessage = "Failed to sign out cleanly: \(error.localizedDescription)"
                }
            },
            onSyncSubscriptionsAndBuildGuide: { [weak self] in
                guard let self else { return }
                do {
                    try await self.syncSubscriptionsAndBuildGuide()
                } catch {
                    self.settingsViewModel.errorMessage = error.localizedDescription
                }
            },
            onOpenStartupLoginFlow: { [weak self] in
                self?.presentStartupLoginFlow()
            },
            onOpenThemeRecommendations: { [weak self] in
                self?.presentRecommendedThemes()
            },
            onSyncWatchHistoryNow: { [weak self] in
                guard let self else { return 0 }
                let count = try await self.historySyncService.syncWatchHistoryNow()
                self.historySyncStatus = await self.historySyncService.status()
                await self.watchHistoryViewModel.load()
                return count
            },
            onSyncYouTubeFeedsNow: { [weak self] in
                guard let self else { return "Unavailable." }
                return try await self.syncYouTubeFeedsNow()
            },
            onTakeoutImportCompleted: { [weak self] _ in
                guard let self else { return }
                Task {
                    await self.reloadWatchHistoryIfActive()
                    await self.settingsViewModel.load(preserveFeedback: true)
                    self.presentRecommendedThemes()
                    // Automatically push newly imported Takeout watch history & cached video metadata to iCloud.
                    let settings = (try? await self.store.fetchCurationSettings()) ?? CurationSettings()
                    if settings.cloudKitSyncEnabled && !self.isUsingEphemeralFallbackDB {
                        _ = try? await self.runICloudSyncNow()
                    }
                }
            },
            cloudSyncBackendName: cloudSyncBackendName,
            availableCloudBackupSummary: availableCloudBackup?.compactDescription,
            hasSyncedCloudAuthSession: availableCloudBackup?.hasSyncedAuthSession ?? false,
            onSyncICloudNow: { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.runICloudSyncNow()
                } catch {
                    self.settingsViewModel.errorMessage = error.localizedDescription
                }
            },
            onRestoreFromICloud: { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.restoreFromICloud()
                    self.settingsViewModel.statusMessage = "Restored themes, live guide, sign-in sessions, settings, and watch history from iCloud."
                } catch {
                    self.settingsViewModel.errorMessage = error.localizedDescription
                }
            },
            onClearCloudAuthSessions: { [weak self] in
                guard let self else { return }
                do {
                    try await self.clearCloudAuthSessions()
                    self.settingsViewModel.statusMessage = "Cleared synced Google & YouTube sessions from iCloud Drive."
                } catch {
                    self.settingsViewModel.errorMessage = error.localizedDescription
                }
            },
            onGuideDidChange: { [weak self] in
                guard let self else { return }
                await self.guideViewModel.loadGuide(ensureSchedule: false)
                await self.refreshGeminiSettingsSnapshot()
                self.syncNativeAudioEngineState()
                self.prefetchSponsorBlockInBackground()
                self.markLocalScheduleMutationAndPublishSnapshot()
            },
            onMediaSessionHealthChanged: { [weak self] health in
                guard let self else { return }
                self.mediaSessionHealth = health
                self.isPremiumSignedIn = health.isSignedIn
                await self.saveCachedMediaSessionReady(health.isSignedIn)
                if health.isSignedIn {
                    await self.backupAuthSessionToICloudIfEnabled()
                }
            },
            remoteAPI: RemoteAPISettingsSnapshot(
                isEnabled: remoteAPIConfig.isEnabled,
                isRunning: isRemoteAPIRunning,
                port: Int(remoteAPIConfig.port),
                allowLAN: remoteAPIConfig.allowLAN,
                bearerToken: remoteAPIConfig.bearerToken,
                lastError: remoteAPIErrorMessage
            ),
            onUpdateRemoteAPIConfig: { [weak self] isEnabled, port, allowLAN in
                await self?.updateRemoteAPIConfiguration(isEnabled: isEnabled, port: port, allowLAN: allowLAN)
            },
            onRegenerateRemoteAPIToken: { [weak self] in
                await self?.regenerateRemoteAPIToken()
            },
            nativeAudioEngineStatusLabel: macAudioEngineSnapshot.status.displayLabel,
            nativeAudioEngineDetailMessage: macAudioEngineSnapshot.status.detailMessage,
            nativeAudioEngineDiagnosticsLine: {
                let s = macAudioEngineSnapshot
                let dev = s.outputDeviceName ?? "Default Output"
                let rateStr = s.sampleRate > 0 ? String(format: "%.1f kHz", s.sampleRate / 1000.0) : "n/a"
                let pids = s.tappedProcessPIDs.isEmpty ? "none" : s.tappedProcessPIDs.map(String.init).joined(separator: ",")
                let inDb = String(format: "%.1f dBFS", s.lastInputPeakDbfs)
                let outDb = String(format: "%.1f dBFS", s.lastOutputPeakDbfs)
                return "Output: \(dev) (\(rateStr)) • Tapped WebKit PIDs: [\(pids)] • Callbacks: \(s.ioProcCallbackCount) • In: \(inDb) / Out: \(outDb)"
            }(),
            nativeAudioEngineIsHealthyActive: macAudioEngineSnapshot.status.isActive && macAudioEngineSnapshot.hasReceivedSignal,
            nativeAudioEngineIsUnavailable: {
                if case .unavailable = macAudioEngineSnapshot.status { return true }
                return false
            }(),
            nativeAudioEngineNeedsPermission: {
                if case .permissionRequired = macAudioEngineSnapshot.status { return true }
                return false
            }(),
            onRetryNativeAudioEngine: { [weak self] in
                self?.macAudioEngine.retryAfterPermissionGrant()
            },
            gemini: geminiSettingsSnapshot,
            onSaveGeminiAPIKey: { [weak self] key in
                guard let self else { return }
                try await self.saveGeminiAPIKey(key)
            },
            onClearGeminiAPIKey: { [weak self] in
                guard let self else { return }
                try await self.clearGeminiAPIKey()
            },
            onTestGeminiConnection: { [weak self] candidateKey, model in
                guard let self else { return "Unavailable." }
                return try await self.testGeminiConnection(candidateKey: candidateKey, model: model)
            },
            onRerouteWithGeminiNow: { [weak self] in
                guard let self else { return "Unavailable." }
                return try await self.rerouteWithGeminiNow(themeId: nil, bypassCache: false)
            },
            onClearGeminiCache: { [weak self] in
                guard let self else { return 0 }
                return try await self.clearGeminiRoutingCache()
            }
        )
    }

    private static let playerVolumeDefaultsKey = "com.astundzia.tubeguide.playerVolume"
    private static let playerMutedDefaultsKey = "com.astundzia.tubeguide.isPlayerMuted"

    private func scheduleDebouncedVolumePersistence() {
        volumePersistTask?.cancel()
        let vol = guideViewModel.playerVolume
        let muted = guideViewModel.isPlayerMuted
        volumePersistTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(vol, forKey: Self.playerVolumeDefaultsKey)
            UserDefaults.standard.set(muted, forKey: Self.playerMutedDefaultsKey)
        }
    }

    func setPlayerVolume(_ volume: Double) {
        let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        let wasMuted = guideViewModel.isPlayerMuted
        if abs(guideViewModel.playerVolume - clamped) < 0.0005 && !wasMuted && clamped > 0.001 {
            return
        }
        guideViewModel.setPlayerVolume(clamped)
        scheduleDebouncedVolumePersistence()
        macAudioEngine.setVolume(guideViewModel.playerVolume)
        if !guideViewModel.isPlayerMuted {
            macAudioEngine.setSponsorMuted(false)
        }
        macAudioEngine.setMuted(guideViewModel.isPlayerMuted)
        if !macAudioEngine.isActivelyProcessingAudio {
            playerDispatcher.send(.setVolume(guideViewModel.playerVolume))
        }
        if wasMuted != guideViewModel.isPlayerMuted {
            playerDispatcher.send(.setMuted(guideViewModel.isPlayerMuted))
        }
    }

    func setPlayerMuted(_ muted: Bool) {
        guideViewModel.setPlayerMuted(muted)
        scheduleDebouncedVolumePersistence()
        macAudioEngine.setVolume(guideViewModel.playerVolume)
        if !guideViewModel.isPlayerMuted {
            macAudioEngine.setSponsorMuted(false)
        }
        macAudioEngine.setMuted(guideViewModel.isPlayerMuted)
        if !macAudioEngine.isActivelyProcessingAudio {
            playerDispatcher.send(.setVolume(guideViewModel.playerVolume))
        }
        playerDispatcher.send(.setMuted(guideViewModel.isPlayerMuted))
    }

    func togglePlayerMute() {
        guideViewModel.togglePlayerMute()
        scheduleDebouncedVolumePersistence()
        macAudioEngine.setVolume(guideViewModel.playerVolume)
        if !guideViewModel.isPlayerMuted {
            macAudioEngine.setSponsorMuted(false)
        }
        macAudioEngine.setMuted(guideViewModel.isPlayerMuted)
        if !macAudioEngine.isActivelyProcessingAudio {
            playerDispatcher.send(.setVolume(guideViewModel.playerVolume))
        }
        playerDispatcher.send(.setMuted(guideViewModel.isPlayerMuted))
    }

    func adjustPlayerVolume(by delta: Double) {
        guard delta.isFinite, abs(delta) > 0.0001 else { return }
        let base = guideViewModel.isPlayerMuted ? 0.0 : guideViewModel.playerVolume
        let next = min(1.0, max(0.0, base + delta))
        if next <= 0.001 {
            if !guideViewModel.isPlayerMuted || guideViewModel.playerVolume > 0.001 {
                guideViewModel.setPlayerVolume(0.0)
                setPlayerMuted(true)
            }
            return
        }
        setPlayerVolume(next)
    }

    func toggleCaptions() {
        let next = !guideViewModel.isCaptionsEnabled
        guideViewModel.setCaptionsEnabledLocally(next)
        playerDispatcher.send(.toggleCaptions)
        hoverHUDController.revealHUDTemporarily()
    }

    func setCaptionsEnabled(_ enabled: Bool) {
        guideViewModel.setCaptionsEnabledLocally(enabled)
        playerDispatcher.send(.setCaptionsEnabled(enabled))
        hoverHUDController.revealHUDTemporarily()
    }

    func cycleAudioNormalizationMode() async {
        await guideViewModel.cycleAudioNormalizationMode()
        settingsViewModel.applyExternalSettingsSync(guideViewModel.settings)
        playerDispatcher.send(.setAudioMode(guideViewModel.activeAudioMode))
        syncNativeAudioEngineState()
    }

    func cycleSpeechEnhancementMode() async {
        await guideViewModel.cycleSpeechEnhancementMode()
        settingsViewModel.applyExternalSettingsSync(guideViewModel.settings)
        syncNativeAudioEngineState()
    }

    func setSpeechEnhancementMode(_ mode: SpeechEnhancementMode) async {
        await guideViewModel.setSpeechEnhancementMode(mode)
        settingsViewModel.applyExternalSettingsSync(guideViewModel.settings)
        syncNativeAudioEngineState()
    }

    func setRecordWatchHistory(_ enabled: Bool) async {
        await guideViewModel.setRecordWatchHistory(enabled)
        settingsViewModel.applyExternalSettingsSync(guideViewModel.settings)
        await syncHistorySyncServiceState()
        syncActivityTracker.appendLog(
            stage: "Watch History",
            message: enabled
                ? "Watch history recording resumed (Record Watch History)."
                : "Watch history recording paused (Don't Record Watch History)."
        )
        hoverHUDController.revealHUDTemporarily()
    }

    func toggleRecordWatchHistory() async {
        await setRecordWatchHistory(!guideViewModel.settings.recordWatchHistory)
    }

    func syncHistorySyncServiceState() async {
        if guideViewModel.settings.recordWatchHistory {
            await historySyncService.startPeriodicSync()
        } else {
            await historySyncService.stopPeriodicSync()
        }
        historySyncStatus = await historySyncService.status()
    }

    func syncFeedSyncServiceState() async {
        let settings = guideViewModel.settings
        if isPremiumSignedIn && (settings.syncYouTubeHomeFeed || settings.syncWatchLaterFeed) {
            await feedSyncService.startPeriodicSync()
        } else {
            await feedSyncService.stopPeriodicSync()
        }
        feedSyncStatus = await feedSyncService.status()
    }

    /// Manually syncs YouTube Home / Topic Chips / Subscriptions / Watch Later / Liked feeds,
    /// provisions smart feed channels on first sync, runs semantic topic routing, and refreshes the guide.
    func syncYouTubeFeedsNow() async throws -> String {
        let summary = try await feedSyncService.syncFeedsNow()
        let now = Int(Date().timeIntervalSince1970)
        _ = try? await StarterThemesCatalog.ensureSmartFeedChannelsOnce(
            in: store,
            includeForYou: summary.homeFeedCount > 0,
            includeWatchLater: summary.watchLaterCount > 0,
            now: now
        )
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        var routedCount = 0
        if settings.autoRouteFeedVideosToThemes {
            routedCount = (try? await SmartThemeRouter().routeAndPersist(in: store, now: now)) ?? 0
        }
        var updatedStatus = await feedSyncService.status()
        updatedStatus.routedVideoCount = routedCount
        feedSyncStatus = updatedStatus

        try? await scheduler.ensureRollingSchedule(
            now: guideViewModel.nowUnix,
            preservingActiveVideo: currentPreservingActiveVideo()
        )
        await guideViewModel.loadGuide(ensureSchedule: false)
        await themeEditorViewModel.load()
        await settingsViewModel.load(preserveFeedback: true)
        prefetchSponsorBlockInBackground()
        markLocalScheduleMutationAndPublishSnapshot()

        let tagPart = summary.tagFeedCount > 0 ? ", \(summary.tagFeedCount) Tag Feed" : ""
        let text = "Synced \(summary.homeFeedCount) Home, \(summary.subscriptionsFeedCount) Sub Feed, \(summary.watchLaterCount) Watch Later\(tagPart) (\(routedCount) routed)."
        syncActivityTracker.appendLog(stage: "Intelligent Feeds", message: text)
        if isGeminiRoutingConfiguredAndEnabled {
            scheduleBackgroundGeminiRouting(themeIds: nil, debounceSec: 0.4)
        }
        return text
    }

    /// Fetches zero-quota YouTube tag videos for a single channel and immediately updates its guide lineup.
    func syncChannelTagsNow(forThemeId themeId: String) async throws -> String {
        let summary = try await feedSyncService.syncChannelTagsNow(forThemeId: themeId)
        let now = Int(Date().timeIntervalSince1970)
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        if settings.autoRouteFeedVideosToThemes {
            _ = try? await SmartThemeRouter().routeAndPersist(in: store, now: now)
        }
        feedSyncStatus = await feedSyncService.status()
        try? await scheduler.ensureRollingSchedule(
            now: guideViewModel.nowUnix,
            preservingActiveVideo: currentPreservingActiveVideo()
        )
        await guideViewModel.loadGuide(ensureSchedule: false)
        prefetchSponsorBlockInBackground()
        markLocalScheduleMutationAndPublishSnapshot()
        if isGeminiRoutingConfiguredAndEnabled {
            scheduleBackgroundGeminiRouting(themeIds: [themeId], debounceSec: 0.5)
        }
        let message = "Fetched \(summary.tagFeedCount) quality tag video(s) for this channel."
        syncActivityTracker.appendLog(stage: "Channel Tags", message: message)
        return message
    }

    // MARK: - Optional Google Gemini Decisions Routing

    private func beginGeminiRunActivity() {
        activeGeminiRunCount += 1
        isGeminiRoutingInProgress = true
    }

    private func endGeminiRunActivity() {
        activeGeminiRunCount = max(0, activeGeminiRunCount - 1)
        isGeminiRoutingInProgress = activeGeminiRunCount > 0
        Task { @MainActor [weak self] in
            await self?.refreshGeminiSettingsSnapshot()
        }
    }

    private func cancelAndAwaitBackgroundGeminiTasks() async {
        geminiRoutingDebounceTask?.cancel()
        geminiRoutingDebounceTask = nil
        geminiRoutingGeneration &+= 1
        let activeRouting = geminiRoutingTask
        let activeDedup = geminiStoryDedupTask
        activeRouting?.cancel()
        activeDedup?.cancel()
        if let activeRouting { _ = await activeRouting.value }
        if let activeDedup { _ = await activeDedup.value }
    }

    func refreshGeminiSettingsSnapshot() async {
        geminiSnapshotGeneration &+= 1
        let gen = geminiSnapshotGeneration

        let settings = (try? await store.fetchCurationSettings()) ?? guideViewModel.settings
        let dateKey = GeminiDecisionsClient.quotaDateKey(for: Date())
        let dailyUsage = (try? await store.fetchGeminiDailyUsage(dateKey: dateKey)) ?? GeminiDailyUsage(dateKey: dateKey)
        let recent30 = (try? await store.fetchRecentGeminiUsage(limitDays: 30)) ?? []
        let cost30Days = recent30.reduce(0.0) { $0 + $1.effectiveEstimatedCostUSD }
        let tokens30Days = recent30.reduce(0) { $0 + $1.inputTokens }
        let requests30Days = recent30.reduce(0) { $0 + $1.requestCount }
        let cachedCount = (try? await store.countGeminiRoutingCacheEntries()) ?? 0
        let allSmart = (try? await store.fetchAllSmartThemeAssignments()) ?? []
        let activeGeminiCount = allSmart.filter { $0.source.isGeminiBacked }.count
        let breaker = await geminiClient.circuitBreakerState()

        // Guard against stale async snapshot overwrites after awaits.
        guard geminiSnapshotGeneration == gen, !isShutDown else { return }

        // Read synchronous live key/status properties AFTER awaits so UI never flashes stale values.
        let hasKey = geminiKeyStore.hasAPIKey()
        let masked = geminiKeyStore.maskedAPIKeySummary()
        let sourceLabel = geminiKeyStore.activeStorageSourceLabel()

        geminiSettingsSnapshot = GeminiRoutingSettingsSnapshot(
            hasAPIKey: hasKey,
            maskedAPIKey: masked,
            keySourceLabel: sourceLabel,
            isRoutingInProgress: isGeminiRoutingInProgress,
            isAuthInvalidated: breaker.authFailureKeyFingerprint != nil,
            lastRunAt: lastGeminiRunAt,
            lastSummary: lastGeminiSummary,
            lastError: lastGeminiError,
            requestsUsedToday: dailyUsage.requestCount,
            dailyRequestBudget: settings.geminiDailyRequestBudget,
            estimatedCostTodayUSD: dailyUsage.effectiveEstimatedCostUSD,
            dailyCostCapUSD: settings.geminiDailyCostCapUSD,
            estimatedCost30DaysUSD: cost30Days,
            inputTokens30Days: tokens30Days,
            requests30Days: requests30Days,
            inputTokensToday: dailyUsage.inputTokens,
            cachedTokensToday: dailyUsage.cachedTokens,
            cacheHitsToday: dailyUsage.cacheHits,
            dateKey: dateKey,
            cachedDecisionCount: cachedCount,
            activeGeminiRoutedCount: activeGeminiCount
        )
    }

    func saveGeminiAPIKey(_ apiKey: String) async throws {
        try geminiKeyStore.saveAPIKey(apiKey)
        await geminiClient.resetCircuitBreaker()
        lastGeminiError = nil
        await refreshGeminiSettingsSnapshot()
        syncActivityTracker.appendLog(
            stage: "Gemini Routing",
            message: "Saved local Gemini API key (\(geminiKeyStore.activeStorageSourceLabel()))."
        )
    }

    func clearGeminiAPIKey() async throws {
        await cancelAndAwaitBackgroundGeminiTasks()
        try geminiKeyStore.deleteAPIKey()
        await geminiClient.resetCircuitBreaker()
        lastGeminiError = nil
        await refreshGeminiSettingsSnapshot()
        syncActivityTracker.appendLog(
            stage: "Gemini Routing",
            message: "Cleared local Gemini API key."
        )
    }

    func testGeminiConnection(candidateKey: String?, model: String) async throws -> String {
        let keyToTest: String
        if let candidate = candidateKey?.trimmingCharacters(in: .whitespacesAndNewlines), !candidate.isEmpty {
            keyToTest = candidate
        } else if let saved = try geminiKeyStore.loadAPIKey() {
            keyToTest = saved
        } else {
            throw GeminiDecisionsError.apiKeyNotConfigured
        }
        let started = Date()
        let usage = try await geminiClient.validateAPIKey(keyToTest, model: model)
        let elapsedMs = Int((Date().timeIntervalSince(started) * 1000.0).rounded())
        let estCost = GeminiDecisionsPricing.formattedUSD(
            GeminiDecisionsPricing.estimatedCostUSD(inputTokens: usage.totalInputTokens, model: model)
        )
        lastGeminiError = nil
        await refreshGeminiSettingsSnapshot()
        return "Connected • \(model) responded in \(elapsedMs) ms (\(usage.totalInputTokens) input tokens, est. \(estCost))."
    }

    func clearGeminiRoutingCache() async throws -> Int {
        await cancelAndAwaitBackgroundGeminiTasks()
        let removed = try await store.deleteAllGeminiRoutingCache()
        // Re-materialize local non-Gemini assignments so cleared Gemini verdicts don't linger in live channels.
        let now = Int(Date().timeIntervalSince1970)
        _ = try? await HybridSmartThemeRouter().routeAndPersist(
            in: store,
            now: now,
            client: nil,
            thumbnailFetcher: nil,
            allowNetworkCalls: false
        )
        try? await scheduler.ensureRollingSchedule(
            now: guideViewModel.nowUnix,
            preservingActiveVideo: currentPreservingActiveVideo()
        )
        await guideViewModel.loadGuide(ensureSchedule: false)
        await refreshGeminiSettingsSnapshot()
        syncActivityTracker.appendLog(
            stage: "Gemini Routing",
            message: "Cleared \(removed) cached Gemini decision(s)."
        )
        return removed
    }

    func rerouteWithGeminiNow(themeId: String? = nil, bypassCache: Bool = false) async throws -> String {
        guard !isShutDown else { throw CancellationError() }
        let settings = (try? await store.fetchCurationSettings()) ?? guideViewModel.settings
        guard settings.autoRouteFeedVideosToThemes else {
            throw GeminiDecisionsError.invalidRequest("Enable Smart Channel Auto-Routing in Settings → Curation & Feeds first.")
        }
        guard settings.geminiDecisionsEnabled else {
            throw GeminiDecisionsError.invalidRequest("Enable Gemini Decisions API in Settings → Curation & Feeds first.")
        }
        guard geminiKeyStore.hasAPIKey() else {
            throw GeminiDecisionsError.apiKeyNotConfigured
        }

        // Cancel & await any active background Gemini routing/dedup task so we never double-bill API calls or race SQLite writes.
        await cancelAndAwaitBackgroundGeminiTasks()
        guard !isShutDown, !Task.isCancelled else { throw CancellationError() }

        let task = Task<String, Error> { @MainActor [weak self] in
            guard let self, !self.isShutDown else { throw CancellationError() }
            self.beginGeminiRunActivity()
            await self.refreshGeminiSettingsSnapshot()
            defer { self.endGeminiRunActivity() }

            let now = Int(Date().timeIntervalSince1970)
            let scopedIds = themeId.map { Set([$0]) }
            let summary = try await HybridSmartThemeRouter().routeAndPersist(
                in: self.store,
                now: now,
                client: self.geminiClient,
                thumbnailFetcher: settings.geminiIncludeThumbnails ? self.thumbnailFetcher : nil,
                targetThemeIds: scopedIds,
                bypassCache: bypassCache,
                fallbackRoutingInstructions: StarterThemesCatalog.defaultRoutingInstructionsMap()
            )
            guard !self.isShutDown, !Task.isCancelled else { throw CancellationError() }

            let text = Self.formatGeminiSummary(summary)
            self.lastGeminiRunAt = now
            self.lastGeminiSummary = text
            self.lastGeminiError = summary.lastError
            self.feedSyncStatus.routedVideoCount = summary.totalAssigned

            try? await self.scheduler.ensureRollingSchedule(
                now: self.guideViewModel.nowUnix,
                preservingActiveVideo: self.currentPreservingActiveVideo()
            )
            guard !self.isShutDown, !Task.isCancelled else { throw CancellationError() }

            let dedupSummary = (try? await GeminiStoryDeduplicator().evaluateSameDayCollisions(
                in: self.store,
                now: now,
                client: self.geminiClient
            )) ?? StoryDedupRunSummary()
            guard !self.isShutDown, !Task.isCancelled else { throw CancellationError() }

            if dedupSummary.duplicatePairsFound > 0 {
                try? await self.scheduler.ensureRollingSchedule(
                    now: self.guideViewModel.nowUnix,
                    preservingActiveVideo: self.currentPreservingActiveVideo()
                )
            }
            await self.guideViewModel.loadGuide(ensureSchedule: false)
            self.prefetchSponsorBlockInBackground()
            self.markLocalScheduleMutationAndPublishSnapshot()

            let finalText = dedupSummary.duplicatePairsFound > 0
                ? "\(text) • \(dedupSummary.duplicatePairsFound) same-day story dup(s) filtered"
                : text
            self.lastGeminiSummary = finalText
            self.syncActivityTracker.appendLog(
                stage: "Gemini Routing",
                message: finalText,
                isError: summary.lastError != nil && summary.apiCalls == 0
            )
            return finalText
        }
        geminiRoutingTask = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func scheduleBackgroundGeminiRouting(themeIds: Set<String>?, debounceSec: TimeInterval) {
        guard !isShutDown, isGeminiRoutingConfiguredAndEnabled else { return }
        if let themeIds {
            if var existing = pendingGeminiThemeIds {
                existing.formUnion(themeIds)
                pendingGeminiThemeIds = existing
            }
            // If pendingGeminiThemeIds is nil when a pass is already queued, keep nil (= all themes).
            if geminiRoutingDebounceTask == nil {
                pendingGeminiThemeIds = themeIds
            }
        } else {
            pendingGeminiThemeIds = nil
        }

        geminiRoutingDebounceTask?.cancel()
        geminiRoutingDebounceTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0.1, debounceSec) * 1_000_000_000.0)
            try? await Task.sleep(nanoseconds: nanos)
            guard let self, !Task.isCancelled, !self.isShutDown else { return }
            let targetSet = self.pendingGeminiThemeIds
            self.pendingGeminiThemeIds = nil
            self.geminiRoutingDebounceTask = nil
            await self.runBackgroundGeminiRouting(targetThemeIds: targetSet)
        }
    }

    private func runBackgroundGeminiRouting(targetThemeIds: Set<String>?) async {
        guard !isShutDown, isGeminiRoutingConfiguredAndEnabled else {
            return
        }
        let previousRouting = geminiRoutingTask
        let previousGuide = inFlightGuideSyncTask
        let task = Task { @MainActor [weak self] in
            _ = await previousRouting?.value
            _ = try? await previousGuide?.value
            guard let self, !self.isShutDown, !Task.isCancelled else {
                return
            }
            let settings = (try? await self.store.fetchCurationSettings()) ?? self.guideViewModel.settings
            guard settings.autoRouteFeedVideosToThemes && settings.geminiDecisionsEnabled && self.geminiKeyStore.hasAPIKey() else { return }

            self.beginGeminiRunActivity()
            await self.refreshGeminiSettingsSnapshot()
            defer { self.endGeminiRunActivity() }

            let now = Int(Date().timeIntervalSince1970)
            let beforeFingerprint = self.currentScheduleFingerprint()
            do {
                let summary = try await HybridSmartThemeRouter().routeAndPersist(
                    in: self.store,
                    now: now,
                    client: self.geminiClient,
                    thumbnailFetcher: settings.geminiIncludeThumbnails ? self.thumbnailFetcher : nil,
                    targetThemeIds: targetThemeIds,
                    fallbackRoutingInstructions: StarterThemesCatalog.defaultRoutingInstructionsMap()
                )
                guard !self.isShutDown, !Task.isCancelled else { return }
                let text = Self.formatGeminiSummary(summary)
                self.lastGeminiRunAt = now
                self.lastGeminiSummary = text
                self.lastGeminiError = summary.lastError
                self.feedSyncStatus.routedVideoCount = summary.totalAssigned

                if summary.geminiAssigned > 0 || summary.hybridAssigned > 0 || summary.apiCalls > 0 {
                    try? await self.scheduler.ensureRollingSchedule(
                        now: self.guideViewModel.nowUnix,
                        preservingActiveVideo: self.currentPreservingActiveVideo()
                    )
                    guard !self.isShutDown, !Task.isCancelled else { return }
                    await self.guideViewModel.loadGuide(ensureSchedule: false)
                    self.prefetchSponsorBlockInBackground()
                    if beforeFingerprint != self.currentScheduleFingerprint() {
                        self.markLocalScheduleMutationAndPublishSnapshot()
                    }
                    self.syncActivityTracker.appendLog(
                        stage: "Gemini Routing",
                        message: text,
                        isError: summary.lastError != nil && summary.apiCalls == 0
                    )
                }

                // Follow up with same-day cross-provider story deduplication using Gemini Decisions.
                if settings.avoidDuplicateStoriesSameDay {
                    let dedup = (try? await GeminiStoryDeduplicator().evaluateSameDayCollisions(
                        in: self.store,
                        now: now,
                        client: self.geminiClient
                    )) ?? StoryDedupRunSummary()
                    guard !self.isShutDown, !Task.isCancelled else { return }
                    if dedup.duplicatePairsFound > 0 {
                        try? await self.scheduler.ensureRollingSchedule(
                            now: self.guideViewModel.nowUnix,
                            preservingActiveVideo: self.currentPreservingActiveVideo()
                        )
                        await self.guideViewModel.loadGuide(ensureSchedule: false)
                        self.markLocalScheduleMutationAndPublishSnapshot()
                        self.syncActivityTracker.appendLog(
                            stage: "Gemini Story Dedup",
                            message: "Filtered \(dedup.duplicatePairsFound) same-day duplicate story pair(s) (\(dedup.pairsEvaluated) checked, est. \(GeminiDecisionsPricing.formattedUSD(dedup.estimatedCostUSD)))."
                        )
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                self.lastGeminiError = error.localizedDescription
                self.syncActivityTracker.appendLog(
                    stage: "Gemini Routing",
                    message: error.localizedDescription,
                    isError: true
                )
            }
        }
        geminiRoutingTask = task
        await task.value
    }

    private static func formatGeminiSummary(_ summary: SmartRoutingRunSummary) -> String {
        let geminiTotal = summary.geminiAssigned + summary.hybridAssigned
        var parts = [
            "\(summary.totalAssigned) routed (\(geminiTotal) Gemini)",
            "\(summary.cacheHits) cached",
            "\(summary.apiCalls) API call(s)"
        ]
        if summary.totalInputTokens > 0 {
            let costText = GeminiDecisionsPricing.formattedUSD(summary.estimatedCostUSD)
            parts.append("\(summary.totalInputTokens.formatted()) tok (est. \(costText))")
        }
        if let err = summary.lastError, !err.isEmpty {
            parts.append("fallback: \(err)")
        }
        return parts.joined(separator: " • ")
    }

    func scheduleBackgroundGeminiStoryDedup(debounceSec: TimeInterval = 5.0) {
        guard !isShutDown,
              guideViewModel.settings.avoidDuplicateStoriesSameDay,
              isGeminiRoutingConfiguredAndEnabled else {
            return
        }
        geminiStoryDedupTask?.cancel()
        let delayNanos = UInt64(max(0.5, debounceSec) * 1_000_000_000.0)
        geminiStoryDedupTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNanos)
            } catch {
                return
            }
            guard let self, !self.isShutDown, !Task.isCancelled else { return }
            // Serialize after any active Gemini routing pass so story dedup never runs concurrently with routing.
            if let activeRouting = self.geminiRoutingTask {
                _ = await activeRouting.value
                guard !self.isShutDown, !Task.isCancelled else { return }
            }
            let now = Int(Date().timeIntervalSince1970)
            let dedup = (try? await GeminiStoryDeduplicator().evaluateSameDayCollisions(
                in: self.store,
                now: now,
                client: self.geminiClient
            )) ?? StoryDedupRunSummary()
            guard !self.isShutDown, !Task.isCancelled else { return }
            if dedup.apiCalls > 0 {
                await self.refreshGeminiSettingsSnapshot()
            }
            if dedup.duplicatePairsFound > 0 {
                let beforeFingerprint = self.currentScheduleFingerprint()
                try? await self.scheduler.ensureRollingSchedule(
                    now: self.guideViewModel.nowUnix,
                    preservingActiveVideo: self.currentPreservingActiveVideo()
                )
                guard !self.isShutDown, !Task.isCancelled else { return }
                await self.guideViewModel.loadGuide(ensureSchedule: false)
                if beforeFingerprint != self.currentScheduleFingerprint() {
                    self.markLocalScheduleMutationAndPublishSnapshot()
                }
                self.syncActivityTracker.appendLog(
                    stage: "Gemini Story Dedup",
                    message: "Swapped out \(dedup.duplicatePairsFound) same-day duplicate story match(es) (\(dedup.pairsEvaluated) checked, est. \(GeminiDecisionsPricing.formattedUSD(dedup.estimatedCostUSD)))."
                )
            }
        }
    }

    private func handleBackgroundFeedsSynced(summary: FeedSyncSummary) async {
        guard !isShutDown, !Task.isCancelled, inFlightGuideSyncTask == nil else { return }
        let now = Int(Date().timeIntervalSince1970)
        _ = try? await StarterThemesCatalog.ensureSmartFeedChannelsOnce(
            in: store,
            includeForYou: summary.homeFeedCount > 0,
            includeWatchLater: summary.watchLaterCount > 0,
            now: now
        )
        guard !isShutDown, !Task.isCancelled else { return }
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        var routedCount = 0
        if settings.autoRouteFeedVideosToThemes {
            routedCount = (try? await SmartThemeRouter().routeAndPersist(in: store, now: now)) ?? 0
        }
        guard !isShutDown, !Task.isCancelled else { return }
        var updatedStatus = await feedSyncService.status()
        updatedStatus.routedVideoCount = routedCount
        feedSyncStatus = updatedStatus

        syncActivityTracker.appendLog(
            stage: "Intelligent Feeds",
            message: "Synced \(summary.homeFeedCount) Home, \(summary.subscriptionsFeedCount) Subs, \(summary.watchLaterCount) Watch Later • \(routedCount) smart-routed."
        )
        let beforeFingerprint = currentScheduleFingerprint()
        try? await scheduler.ensureRollingSchedule(
            now: guideViewModel.nowUnix,
            preservingActiveVideo: currentPreservingActiveVideo()
        )
        guard !isShutDown, !Task.isCancelled else { return }
        await guideViewModel.loadGuide(ensureSchedule: false)
        guard !isShutDown, !Task.isCancelled else { return }
        await themeEditorViewModel.load()
        await settingsViewModel.load(preserveFeedback: true)
        prefetchSponsorBlockInBackground()
        if beforeFingerprint != currentScheduleFingerprint() {
            markLocalScheduleMutationAndPublishSnapshot()
        }
        if isGeminiRoutingConfiguredAndEnabled {
            scheduleBackgroundGeminiRouting(themeIds: nil, debounceSec: 1.0)
        }
    }

    /// Buffers passively harvested "Up Next" related videos for `sourceVideoId` until the user
    /// confirms engagement (>= 50% watched, finished, or Thumbs Up).
    func handleRelatedVideosHarvested(sourceVideoId: String, items: [RelatedVideoStub]) {
        guard !isShutDown,
              guideViewModel.settings.harvestUpNextRecommendations,
              !sourceVideoId.isEmpty,
              !items.isEmpty,
              !committedRelatedSourceIds.contains(sourceVideoId) else {
            return
        }
        pendingRelatedVideosBySourceId[sourceVideoId] = Array(items.prefix(12))
        if pendingRelatedVideosBySourceId.count > 16 {
            let overflow = pendingRelatedVideosBySourceId.count - 16
            for key in pendingRelatedVideosBySourceId.keys.sorted().prefix(overflow) where key != sourceVideoId {
                pendingRelatedVideosBySourceId.removeValue(forKey: key)
            }
        }
    }

    /// Commits buffered "Up Next" recommendations for `sourceVideoId` into SQLite once the user
    /// watched >= 50%, finished, or liked the source video.
    func commitHarvestedRelatedVideosIfReady(for sourceVideoId: String) {
        guard !isShutDown,
              guideViewModel.settings.harvestUpNextRecommendations,
              !sourceVideoId.isEmpty,
              !committedRelatedSourceIds.contains(sourceVideoId),
              let stubs = pendingRelatedVideosBySourceId.removeValue(forKey: sourceVideoId),
              !stubs.isEmpty else {
            return
        }
        committedRelatedSourceIds.insert(sourceVideoId)
        if committedRelatedSourceIds.count > 256 {
            committedRelatedSourceIds.removeAll()
            committedRelatedSourceIds.insert(sourceVideoId)
        }

        let db = self.store
        let auth = self.authService
        let api = self.apiClient
        let shouldRoute = guideViewModel.settings.autoRouteFeedVideosToThemes
        let previousCommit = relatedVideosCommitTask
        relatedVideosCommitTask = Task { [weak self] in
            _ = await previousCommit?.value
            guard !Task.isCancelled else { return }
            let now = Int(Date().timeIntervalSince1970)
            let videoIds = stubs.map(\.videoId)
            if await auth.isSignedIn() {
                _ = try? await api.enrichUncachedVideos(videoIds: videoIds)
            }
            guard !Task.isCancelled else { return }
            let existingVideos = (try? await db.fetchVideos(ids: videoIds)) ?? []
            let existingVideoIds = Set(existingVideos.map(\.videoId))
            var playableIds = Set(existingVideos.filter { $0.rawDurationSec > 0 && !$0.isUnavailable && !$0.isDismissed }.map(\.videoId))

            // Zero-OAuth fallback ONLY for absent video IDs (never resurrect `isUnavailable` or `isDismissed` tombstones!).
            var fallbackChannels: [Channel] = []
            var seenFallbackChIds: Set<String> = []
            var fallbackVideos: [Video] = []
            for stub in stubs where !existingVideoIds.contains(stub.videoId) {
                guard let channelId = stub.channelId, !channelId.isEmpty,
                      let duration = stub.durationSec, duration >= 60 else {
                    continue
                }
                if seenFallbackChIds.insert(channelId).inserted {
                    fallbackChannels.append(
                        Channel(
                            channelId: channelId,
                            title: stub.channelTitle ?? channelId,
                            isSubscribed: false,
                            isBlocked: false
                        )
                    )
                }
                fallbackVideos.append(
                    Video(
                        videoId: stub.videoId,
                        channelId: channelId,
                        title: stub.title,
                        publishedAt: 0,
                        rawDurationSec: duration,
                        effectiveDurationSec: duration,
                        viewCount: stub.viewCount ?? 0,
                        thumbnailURL: stub.thumbnailURL,
                        fetchedAt: now
                    )
                )
                playableIds.insert(stub.videoId)
            }
            guard !Task.isCancelled else { return }
            if !fallbackChannels.isEmpty {
                try? await db.insertChannelsIfAbsent(fallbackChannels)
            }
            if !fallbackVideos.isEmpty {
                try? await db.insertVideosIfAbsent(fallbackVideos)
            }

            let signals = stubs.compactMap { stub -> FeedSignal? in
                guard playableIds.contains(stub.videoId) else { return nil }
                return FeedSignal(
                    videoId: stub.videoId,
                    source: .relatedUpNext,
                    rank: stub.rank,
                    sourceVideoId: sourceVideoId,
                    seenAt: now
                )
            }
            guard !signals.isEmpty, !Task.isCancelled else { return }
            try? await db.upsertFeedSignals(signals)
            if shouldRoute && !Task.isCancelled {
                _ = try? await SmartThemeRouter().routeAndPersist(in: db, now: now)
            }
            await MainActor.run {
                guard let self, !self.isShutDown else { return }
                self.syncActivityTracker.appendLog(
                    stage: "Up Next Discovery",
                    message: "Learned \(signals.count) related videos from watched video \(sourceVideoId)."
                )
                self.scheduleBackgroundGeminiRouting(themeIds: nil, debounceSec: 3.0)
            }
        }
    }

    func markCurrentVideoAsWatchedAndSync() async {
        await guideViewModel.markCurrentVideoAsWatched()
        if guideViewModel.errorMessage == nil {
            await reloadWatchHistoryIfActive()
            markLocalScheduleMutationAndPublishSnapshot()
        }
    }

    func toggleCurrentChannelSubscription() async {
        guard let result = await guideViewModel.toggleCurrentChannelSubscription() else { return }
        playerDispatcher.send(.setChannelSubscribed(channelId: result.channelId, subscribed: result.subscribed))
        await themeEditorViewModel.load()
        markLocalScheduleMutationAndPublishSnapshot()
    }

    func handleSubscriptionBridgeResult(channelId: String, subscribed: Bool, ok: Bool, message: String) {
        let actionLabel = subscribed ? "Subscribed" : "Unsubscribed"
        syncActivityTracker.appendLog(
            stage: "YouTube Subscription",
            message: ok ? "\(actionLabel) on YouTube (\(channelId))." : "\(actionLabel) locally; YouTube sync note: \(message)",
            isError: !ok
        )
    }

    func rateCurrentVideo(_ requested: VideoRating) {
        guard let result = guideViewModel.beginToggleCurrentVideoRating(requested) else { return }
        playerDispatcher.send(.setVideoRating(videoId: result.videoId, rating: result.rating))
        hoverHUDController.revealHUDTemporarily()
    }

    func handleVideoRatingBridgeResult(videoId: String, rating: VideoRating, ok: Bool, message: String) {
        guideViewModel.finishVideoRatingResult(videoId: videoId, rating: rating, ok: ok)
        if ok && (rating == .like || rating == .dislike) {
            let channelId = (guideViewModel.activeSlot?.video.videoId == videoId)
                ? guideViewModel.activeSlot?.channel.channelId
                : nil
            let interactionKind: VideoInteractionKind = (rating == .like) ? .like : .dislike
            let db = self.store
            let now = Int(Date().timeIntervalSince1970)
            Task {
                let resolvedChannelId: String?
                if let channelId, !channelId.isEmpty {
                    resolvedChannelId = channelId
                } else {
                    resolvedChannelId = (try? await db.fetchVideo(id: videoId))?.channelId
                }
                if let cid = resolvedChannelId, !cid.isEmpty {
                    try? await db.recordVideoInteraction(
                        VideoInteractionSignal(
                            videoId: videoId,
                            channelId: cid,
                            kind: interactionKind,
                            recordedAt: now
                        )
                    )
                }
            }
            if rating == .like {
                commitHarvestedRelatedVideosIfReady(for: videoId)
            }
        }
        let actionLabel: String = {
            switch rating {
            case .like: return "Thumbs Up"
            case .dislike: return "Thumbs Down"
            case .none: return "Cleared rating"
            }
        }()
        syncActivityTracker.appendLog(
            stage: "YouTube Rating",
            message: ok ? "\(actionLabel) synced on YouTube (\(videoId))." : "\(actionLabel) failed on YouTube: \(message)",
            isError: !ok
        )
    }

    var isPlayerSurfaceMounted: Bool {
        !isShutDown
            && isMainWindowVisible
            && startupAuthStep == .ready
            && guideViewModel.activeSlot != nil
            && (guideViewModel.isFullScreen || selectedDestination == .liveGuide)
    }

    func reconcilePersistentWebPlayerHost() {
        if !isPlayerSurfaceMounted {
            persistentWebPlayerHost.teardown()
        }
    }

    func syncNativeAudioEngineState() {
        reconcilePersistentWebPlayerHost()
        let mounted = isPlayerSurfaceMounted
        let currentVideoId = mounted ? guideViewModel.activeSlot?.video.videoId : nil
        if currentVideoId != lastAudioEngineVideoId {
            lastAudioEngineVideoId = currentVideoId
            macAudioEngine.resetForNewVideo()
        }
        if !mounted {
            macAudioEngine.setVideoPlaying(false)
            macAudioEngine.setSponsorMuted(false)
            macAudioEngine.setWebElementMuted(false)
        }
        macAudioEngine.configure(
            isPlaybackActive: mounted,
            isVideoPlaying: mounted && guideViewModel.telemetry.isPlaying,
            audioMode: guideViewModel.activeAudioMode,
            speechEnhancementMode: guideViewModel.activeSpeechEnhancementMode,
            maxNormalizationBoostDb: guideViewModel.settings.maxNormalizationBoostDb,
            volume: guideViewModel.playerVolume,
            isMuted: guideViewModel.isPlayerMuted
        )
    }

    func handlePlayerTelemetry(_ telemetry: PlayerTelemetry) async {
        guard isPlayerSurfaceMounted,
              let activeId = guideViewModel.activeSlot?.video.videoId,
              telemetry.videoId.isEmpty || telemetry.videoId == activeId else {
            return
        }

        // Sync engine state FIRST so resetForNewVideo() doesn't wipe fresh contentLoudnessDb
        // or overwrite desiredVideoPlaying with stale telemetry.
        if lastAudioEngineVideoId != activeId {
            syncNativeAudioEngineState()
        }
        if let contentDb = telemetry.contentLoudnessDb {
            macAudioEngine.updateContentLoudnessDb(contentDb)
        }
        macAudioEngine.setVideoPlaying(telemetry.isPlaying)
        macAudioEngine.setWebElementMuted(telemetry.isMuted)

        var merged = telemetry
        if macAudioEngine.isActivelyProcessingAudio {
            let liveSnap = macAudioEngine.snapshot
            merged.loudnessGainDb = liveSnap.gainDb
            merged.estimatedLUFS = liveSnap.estimatedLUFS
        }
        await guideViewModel.handleTelemetry(merged)
        if merged.isPlaying, !activeId.isEmpty {
            let duration = merged.durationSec > 0
                ? merged.durationSec
                : Double(max(0, guideViewModel.activeSlot?.video.rawDurationSec ?? 0))
            let ratio = duration > 0 ? (merged.currentTimeSec / duration) : 0

            if pendingRelatedVideosBySourceId[activeId] != nil,
               !committedRelatedSourceIds.contains(activeId),
               (ratio >= 0.50 || merged.currentTimeSec >= 180) {
                commitHarvestedRelatedVideosIfReady(for: activeId)
            }

            if guideViewModel.settings.avoidDuplicateStoriesSameDay,
               !storyDedupTriggeredVideoIds.contains(activeId),
               (ratio >= 0.25 || merged.currentTimeSec >= 120) {
                storyDedupTriggeredVideoIds.insert(activeId)
                if storyDedupTriggeredVideoIds.count > 256 {
                    storyDedupTriggeredVideoIds.removeAll()
                    storyDedupTriggeredVideoIds.insert(activeId)
                }
                scheduleBackgroundGeminiStoryDedup(debounceSec: 5.0)
            }
        }
    }

    // MARK: - True Native macOS Full Screen Synchronization

    private func beginNativeFullScreenTransition() {
        isNativeFullScreenTransitionInProgress = true
        fullScreenTransitionResetTask?.cancel()
        fullScreenTransitionResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.isNativeFullScreenTransitionInProgress = false
            self.fullScreenTransitionResetTask = nil
            if let primary = self.primaryAppWindow() {
                let isWindowFullScreen = primary.styleMask.contains(.fullScreen)
                if self.guideViewModel.isFullScreen != isWindowFullScreen {
                    if !isWindowFullScreen {
                        self.preserveLivePlaybackTimestampIfActive()
                    }
                    self.guideViewModel.isFullScreen = isWindowFullScreen
                }
            }
        }
    }

    private func endNativeFullScreenTransition() {
        fullScreenTransitionResetTask?.cancel()
        fullScreenTransitionResetTask = nil
        isNativeFullScreenTransitionInProgress = false
    }

    private func installFullScreenObservers() {
        guard fullScreenObservers.isEmpty else { return }
        let willEnter = NotificationCenter.default.addObserver(
            forName: NSWindow.willEnterFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let windowId = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let windowId, let primary = self.primaryAppWindow(),
                      ObjectIdentifier(primary) == windowId else { return }
                self.beginNativeFullScreenTransition()
            }
        }
        let didEnter = NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let windowId = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let windowId, let primary = self.primaryAppWindow(),
                      ObjectIdentifier(primary) == windowId else { return }
                self.endNativeFullScreenTransition()
                if !self.guideViewModel.isFullScreen,
                   self.startupAuthStep == .ready,
                   self.selectedDestination == .liveGuide {
                    self.guideViewModel.isFullScreen = true
                }
            }
        }
        let willExit = NotificationCenter.default.addObserver(
            forName: NSWindow.willExitFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let windowId = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let windowId, let primary = self.primaryAppWindow(),
                      ObjectIdentifier(primary) == windowId else { return }
                self.beginNativeFullScreenTransition()
            }
        }
        let didExit = NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let windowId = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let windowId, let primary = self.primaryAppWindow(),
                      ObjectIdentifier(primary) == windowId else { return }
                self.endNativeFullScreenTransition()
                if self.guideViewModel.isFullScreen {
                    self.preserveLivePlaybackTimestampIfActive()
                    self.guideViewModel.isFullScreen = false
                }
            }
        }
        let willClose = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let windowId = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let windowId, let primary = self.trackedMainWindow,
                      ObjectIdentifier(primary) == windowId else { return }
                self.endNativeFullScreenTransition()
                self.trackedMainWindow = nil
            }
        }
        fullScreenObservers = [willEnter, didEnter, willExit, didExit, willClose]
    }

    private func primaryAppWindow() -> NSWindow? {
        if let tracked = trackedMainWindow, NSApp.windows.contains(tracked) {
            return tracked
        }
        let resolved: NSWindow?
        if let key = NSApp.keyWindow, key.canBecomeMain, key.sheetParent == nil {
            resolved = key
        } else if let main = NSApp.mainWindow, main.canBecomeMain, main.sheetParent == nil {
            resolved = main
        } else {
            resolved = NSApp.windows.first { $0.isVisible && $0.canBecomeMain && $0.sheetParent == nil }
                ?? NSApp.windows.first { $0.canBecomeMain && $0.sheetParent == nil }
        }
        if let resolved {
            trackedMainWindow = resolved
        }
        return resolved
    }

    func setFullScreen(_ enabled: Bool) {
        guard !isNativeFullScreenTransitionInProgress else { return }
        guard guideViewModel.isFullScreen != enabled else { return }
        preserveLivePlaybackTimestampIfActive()
        guideViewModel.isFullScreen = enabled
    }

    func toggleFullScreen() {
        setFullScreen(!guideViewModel.isFullScreen)
    }

    func syncNativeWindowFullScreen(to enabled: Bool) {
        guard !isNativeFullScreenTransitionInProgress else { return }
        guard let window = primaryAppWindow() else { return }
        guard window.attachedSheet == nil, !window.isMiniaturized, window.isVisible else { return }
        if !window.collectionBehavior.contains(.fullScreenPrimary) {
            window.collectionBehavior.insert(.fullScreenPrimary)
        }
        let isCurrentlyFullScreen = window.styleMask.contains(.fullScreen)
        if isCurrentlyFullScreen != enabled {
            // Never set `isNativeFullScreenTransitionInProgress = true` preemptively before
            // `toggleFullScreen(nil)`: AppKit sets it inside `willEnter`/`willExit` only when accepted.
            window.toggleFullScreen(nil)
        }
    }

    // MARK: - Playback & Curation Handlers

    func handleSponsorDecision(_ decision: SponsorBlockDecision) {
        switch decision {
        case .seekTo(_, let event):
            hasUndoableSponsorSkip = true
            Task {
                await guideViewModel.recordSponsorSkip(event)
                if selectedDestination == .sponsorBlockStats {
                    await sponsorBlockStatsViewModel.load()
                }
            }
        case .promptSkip(let segment):
            guideViewModel.pendingSponsorPrompt = segment
        case .clearPrompt:
            guideViewModel.pendingSponsorPrompt = nil
        case .setMuted(let muted, _):
            macAudioEngine.setSponsorMuted(muted)
        case .confirmUnplayable(let videoId):
            Task {
                await guideViewModel.handleUnplayableVideo(videoId: videoId)
            }
        }
    }

    func handleSlotContextAction(_ action: EPGSlotContextAction, slot: EnrichedEPGSlot) {
        Task {
            switch action {
            case .playNow:
                await guideViewModel.selectSlot(slot, startFromBeginning: false)
            case .swapWithCurrent:
                await guideViewModel.swapAndPlaySlot(slot)
                markLocalScheduleMutationAndPublishSnapshot()
            case .startFromBeginning:
                await guideViewModel.selectSlot(slot, startFromBeginning: true)
            case .skipVideo:
                await guideViewModel.skipSlot(slot, scope: .once)
                if guideViewModel.errorMessage == nil {
                    markLocalScheduleMutationAndPublishSnapshot()
                }
            case .skipVideo30Days:
                await guideViewModel.skipSlot(slot, scope: .thirtyDays)
                if guideViewModel.errorMessage == nil {
                    markLocalScheduleMutationAndPublishSnapshot()
                }
            case .skipVideoForever:
                await guideViewModel.skipSlot(slot, scope: .forever)
                if guideViewModel.errorMessage == nil {
                    markLocalScheduleMutationAndPublishSnapshot()
                }
            case .showLessFromChannel:
                await guideViewModel.skipSlot(slot, scope: .showLessFromChannel)
                if guideViewModel.errorMessage == nil {
                    await settingsViewModel.load(preserveFeedback: true)
                    markLocalScheduleMutationAndPublishSnapshot()
                }
            case .markAsWatched:
                await guideViewModel.markSlotAsWatched(slot)
                if guideViewModel.errorMessage == nil {
                    await reloadWatchHistoryIfActive()
                    markLocalScheduleMutationAndPublishSnapshot()
                }
            case .allowReplay:
                await guideViewModel.setAllowReplay(videoId: slot.video.videoId, allowReplay: true)
            case .hideCreatorFromTheme:
                do {
                    let action = try await scheduler.hideCreatorFromTheme(
                        themeId: slot.slot.themeId,
                        channelId: slot.channel.channelId,
                        currentVideoId: guideViewModel.activeSlot?.video.videoId,
                        now: guideViewModel.nowUnix
                    )
                    guideViewModel.activeUndoAction = action
                    await guideViewModel.loadGuide(ensureSchedule: false)
                    markLocalScheduleMutationAndPublishSnapshot()
                } catch {
                    guideViewModel.errorMessage = error.localizedDescription
                }
            case .blockChannelGlobally:
                do {
                    let action = try await scheduler.blockChannelGlobally(
                        channelId: slot.channel.channelId,
                        activeThemeId: guideViewModel.activeThemeId,
                        currentVideoId: guideViewModel.activeSlot?.video.videoId,
                        now: guideViewModel.nowUnix
                    )
                    guideViewModel.activeUndoAction = action
                    await guideViewModel.loadGuide(ensureSchedule: false)
                    markLocalScheduleMutationAndPublishSnapshot()
                } catch {
                    guideViewModel.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func startBackgroundWorkers() {
        guard !didStartBackgroundWorkers, !isShutDown else { return }
        didStartBackgroundWorkers = true

        // Prefetch SponsorBlock segments concurrently in the background for upcoming scheduled videos
        // so the Live Guide renders instantly on launch while badges & skip segments hydrate smoothly.
        prefetchSponsorBlockInBackground()

        // Kick off initial bidirectional iCloud Sync automatically if enabled, available,
        // and NOT running on the emergency fallback DB.
        initialICloudSyncTask?.cancel()
        initialICloudSyncTask = nil
        startupChannelRefreshTask?.cancel()
        startupChannelRefreshTask = nil
        if !isUsingEphemeralFallbackDB {
            initialICloudSyncTask = Task { [weak self] in
                guard let self, !Task.isCancelled, !self.isShutDown else { return }
                let settings = (try? await self.store.fetchCurationSettings()) ?? CurationSettings()
                guard !Task.isCancelled, !self.isShutDown else { return }
                if settings.cloudKitSyncEnabled {
                    _ = try? await self.runICloudSyncNow()
                }
            }
        }

        // Defer initial `/feed/history` sync until after `initialICloudSyncTask` finishes so launch
        // peer Guide Snapshot sync is never raced by a background history poll.
        let initialSyncToAwait = initialICloudSyncTask
        historySyncStartTask?.cancel()
        historySyncStartTask = Task { [weak self] in
            if let initialSyncToAwait {
                await initialSyncToAwait.value
            }
            guard let self, !Task.isCancelled, !self.isShutDown else { return }
            await self.historySyncService.setOnHistorySynced { [weak self] syncedCount in
                await MainActor.run {
                    guard let self, !self.isShutDown else { return }
                    self.historySyncedTask?.cancel()
                    self.historySyncedTask = Task { [weak self] in
                        await self?.handleBackgroundWatchHistorySynced(syncedCount: syncedCount)
                    }
                }
            }
            guard !Task.isCancelled, !self.isShutDown else { return }
            let settings = (try? await self.store.fetchCurationSettings()) ?? CurationSettings()
            guard !Task.isCancelled, !self.isShutDown else { return }
            if settings.recordWatchHistory {
                await self.historySyncService.startPeriodicSync()
            } else {
                await self.historySyncService.stopPeriodicSync()
            }
            self.historySyncStatus = await self.historySyncService.status()
        }

        feedSyncStartTask?.cancel()
        feedSyncStartTask = Task { [weak self] in
            if let initialSyncToAwait {
                await initialSyncToAwait.value
            }
            // Brief yield so launch + history sync never compete with initial feed fetch.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, !Task.isCancelled, !self.isShutDown else { return }
            await self.feedSyncService.setOnFeedSynced { [weak self] summary in
                await MainActor.run {
                    guard let self, !self.isShutDown else { return }
                    self.feedSyncedTask?.cancel()
                    self.feedSyncedTask = Task { [weak self] in
                        await self?.handleBackgroundFeedsSynced(summary: summary)
                    }
                }
            }
            guard !Task.isCancelled, !self.isShutDown else { return }
            await self.syncFeedSyncServiceState()
        }

        rssPollTask?.cancel()
        rssPollTask = Task { [weak self] in
            // Short initial yield so launch stays 100% focused on instant UI responsiveness.
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            while !Task.isCancelled {
                // Scope strong `self` strictly inside the poll work so no strong reference
                // is held across the 15-60 minute sleep interval.
                let nextInterval: Int? = await {
                    guard let container = self, !container.isShutDown else { return nil }
                    let interval = max(300, container.guideViewModel.settings.rssPollIntervalSec)
                    let nowUnix = Int(Date().timeIntervalSince1970)
                    let recentlyPolled = container.lastRSSPollCompletedAt > 0
                        && (nowUnix - container.lastRSSPollCompletedAt) < 60
                    if container.startupChannelRefreshTask == nil
                        && container.inFlightGuideSyncTask == nil
                        && !recentlyPolled {
                        await container.pollRSSOnce()
                    }
                    return interval
                }()
                guard let interval = nextInterval, !Task.isCancelled else { break }
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            }
        }

        // Auto-refresh and repopulate the rolling TV guide every 30 minutes, or faster whenever
        // any active channel has <= 3 hours of queued videos remaining (checked every 60s).
        guideAutoRefreshTask?.cancel()
        guideAutoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { break }
                let shouldContinue: Bool = await {
                    guard let container = self, !container.isShutDown else { return false }
                    let didRefresh = await container.guideViewModel.refreshRollingScheduleIfNeeded(force: false)
                    if didRefresh {
                        container.prefetchSponsorBlockInBackground()
                    }
                    return true
                }()
                if !shouldContinue { break }
            }
        }
    }

    func handleActiveVideoChanged() {
        hasUndoableSponsorSkip = false
        syncNativeAudioEngineState()
        guideViewModel.ensureSponsorSegmentsForActivePlayback()
    }

    func handleRestartCurrentVideoFromBeginning() {
        hasUndoableSponsorSkip = false
        macAudioEngine.setSponsorMuted(false)
        guideViewModel.restartCurrentVideoFromBeginning()
        playerDispatcher.send(.restartFromBeginning)
    }

    /// Concurrently fetches SponsorBlock segments (bounded) for upcoming stale/uncached scheduled
    /// videos using SQLite TTL metadata, prioritizing active/next playback and streaming each result
    /// straight into `guideViewModel` without blocking launch or forcing full guide reloads.
    private func prefetchSponsorBlockInBackground(maxVideos: Int = 40, maxConcurrency: Int = 6) {
        guard !isShutDown else { return }
        guideViewModel.ensureSponsorSegmentsForActivePlayback()
        sponsorPrefetchTask?.cancel()
        sponsorPrefetchTask = Task { [weak self] in
            guard let self, !Task.isCancelled, !self.isShutDown else { return }
            let settings = self.guideViewModel.settings
            guard settings.sponsorBlockEnabled else { return }

            // Collect upcoming slots round-robin across active themes; activeSlot & nextSlot
            // are already handled immediately at top priority by `ensureSponsorSegmentsForActivePlayback()`.
            var pool: [(video: Video, cachedSegments: [SponsorSegment])] = []
            var seen: Set<String> = []
            if let activeId = self.guideViewModel.activeSlot?.video.videoId {
                seen.insert(activeId)
            }
            if let nextId = self.guideViewModel.nextSlot?.video.videoId {
                seen.insert(nextId)
            }

            let perThemeLists = self.guideViewModel.themes.map {
                self.guideViewModel.slotsByTheme[$0.themeId] ?? []
            }
            let scanCap = maxVideos * 3
            var depth = 0
            while pool.count < scanCap {
                var addedAtDepth = false
                for slots in perThemeLists {
                    if depth < slots.count {
                        let slot = slots[depth]
                        if seen.insert(slot.video.videoId).inserted {
                            pool.append((slot.video, slot.segments))
                            addedAtDepth = true
                            if pool.count >= scanCap { break }
                        }
                    }
                }
                if !addedAtDepth { break }
                depth += 1
            }

            guard !pool.isEmpty else { return }

            let now = Int(Date().timeIntervalSince1970)
            let metadataByVideoId = (try? await self.store.fetchSponsorFetchMetadata(
                forVideos: pool.map(\.video.videoId)
            )) ?? [:]
            guard !Task.isCancelled, !self.isShutDown else { return }

            var candidates: [Video] = []
            for entry in pool {
                if SponsorBlockCachePolicy.shouldFetch(
                    videoPublishedAt: entry.video.publishedAt,
                    cachedSegments: entry.cachedSegments,
                    metadata: metadataByVideoId[entry.video.videoId],
                    now: now
                ) {
                    candidates.append(entry.video)
                    if candidates.count >= maxVideos { break }
                }
            }

            guard !candidates.isEmpty else { return }

            let sbClient = self.sponsorBlockClient
            let dbStore = self.store
            let autoSkipCats = settings.autoSkipCategories

            await withTaskGroup(
                of: (videoId: String, segments: [SponsorSegment], effectiveDuration: Int)?.self
            ) { group in
                var nextIdx = 0
                let initialBatch = min(maxConcurrency, candidates.count)

                func enqueue(_ video: Video) {
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        do {
                            let fetched = try await sbClient.fetchSegments(
                                videoId: video.videoId,
                                categories: SponsorCategory.allCases
                            )
                            guard !Task.isCancelled else { return nil }
                            let fetchedNow = Int(Date().timeIntervalSince1970)
                            try await dbStore.replaceSegments(
                                forVideo: video.videoId,
                                segments: fetched,
                                fetchedAt: fetchedNow,
                                queriedAllCategories: true
                            )
                            let effective = sbClient.effectiveDuration(
                                rawDurationSec: video.rawDurationSec,
                                segments: fetched,
                                autoSkipCategories: autoSkipCats
                            )
                            if effective != video.effectiveDurationSec {
                                try await dbStore.updateEffectiveDuration(
                                    videoId: video.videoId,
                                    effectiveDurationSec: effective
                                )
                            }
                            return (video.videoId, fetched, effective)
                        } catch {
                            return nil
                        }
                    }
                }

                for _ in 0..<initialBatch {
                    enqueue(candidates[nextIdx])
                    nextIdx += 1
                }

                while let result = await group.next() {
                    if let result, !Task.isCancelled, !self.isShutDown {
                        self.guideViewModel.applySponsorSegments(
                            result.segments,
                            forVideoId: result.videoId,
                            effectiveDurationSec: result.effectiveDuration
                        )
                    }
                    if nextIdx < candidates.count, !Task.isCancelled, !self.isShutDown {
                        enqueue(candidates[nextIdx])
                        nextIdx += 1
                    }
                }
            }
        }
    }

    private func pollRSSOnce() async {
        guard !isShutDown, !Task.isCancelled, inFlightGuideSyncTask == nil else { return }
        let pollNow = Int(Date().timeIntervalSince1970)
        let pollSettings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        let staleCutoff = pollNow - max(300, pollSettings.rssPollIntervalSec - 60)

        var channels = ((try? await store.fetchSubscribedChannels()) ?? []).filter {
            !$0.isBlocked && $0.channelId.hasPrefix("UC") && $0.channelId != YouTubeDataAPIClient.unavailablePlaceholderChannelId
        }
        var existingIds = Set(channels.map(\.channelId))
        let themeAssigned = (try? await store.fetchAllThemeAssignedChannels()) ?? []
        for ch in themeAssigned
        where !ch.isBlocked
            && ch.channelId.hasPrefix("UC")
            && ch.channelId != YouTubeDataAPIClient.unavailablePlaceholderChannelId
            && existingIds.insert(ch.channelId).inserted {
            channels.append(ch)
        }
        if pollSettings.pollImplicitFavoriteCreators && pollSettings.preferSubscribedRatio < 1.0 {
            let implicitFavorites = (try? await ImplicitCreatorTracker().findImplicitFavoriteChannels(
                in: store,
                now: pollNow
            )) ?? []
            for fav in implicitFavorites
            where !fav.isBlocked
                && fav.channelId.hasPrefix("UC")
                && fav.channelId != YouTubeDataAPIClient.unavailablePlaceholderChannelId
                && existingIds.insert(fav.channelId).inserted {
                channels.append(fav)
            }
        }
        // Respect persisted `lastPolledAt` and poll stalest channels first so cold starts & HTTP 429 never hammer fresh/early channels.
        channels = channels
            .filter { ($0.lastPolledAt ?? 0) <= staleCutoff }
            .sorted { lhs, rhs in
                let lPolled = lhs.lastPolledAt ?? 0
                let rPolled = rhs.lastPolledAt ?? 0
                if lPolled != rPolled { return lPolled < rPolled }
                return lhs.channelId < rhs.channelId
            }
        guard !channels.isEmpty else { return }
        guard !isShutDown, !Task.isCancelled else { return }
        let results = await rssPoller.pollChannels(channels)
        lastRSSPollCompletedAt = Int(Date().timeIntervalSince1970)
        guard !isShutDown, !Task.isCancelled else { return }

        let channelsById = Dictionary(uniqueKeysWithValues: channels.map { ($0.channelId, $0) })
        var rssMetadataUpdates: [(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int)] = []
        rssMetadataUpdates.reserveCapacity(results.count)
        var candidateStubIds: [String] = []
        var seenStubIds: Set<String> = []
        for result in results {
            guard !isShutDown, !Task.isCancelled else { return }
            switch result.status {
            case .updated(let stubs, let etag, let lastModified):
                rssMetadataUpdates.append((
                    channelId: result.channelId,
                    etag: etag,
                    lastModified: lastModified,
                    lastPolledAt: result.polledAt
                ))
                for stub in stubs where seenStubIds.insert(stub.videoId).inserted {
                    candidateStubIds.append(stub.videoId)
                }
            case .notModified:
                if let existing = channelsById[result.channelId] {
                    rssMetadataUpdates.append((
                        channelId: result.channelId,
                        etag: existing.rssETag,
                        lastModified: existing.rssLastModified,
                        lastPolledAt: result.polledAt
                    ))
                }
            case .failed:
                break
            }
        }
        if !rssMetadataUpdates.isEmpty {
            try? await store.updateChannelRSSMetadataBatch(rssMetadataUpdates)
        }

        guard !candidateStubIds.isEmpty, !isShutDown, !Task.isCancelled else { return }
        let existingVideos = (try? await store.fetchVideos(ids: candidateStubIds)) ?? []
        let nowUnix = Int(Date().timeIntervalSince1970)
        let skipIds = Set(existingVideos.compactMap { video -> String? in
            if video.rawDurationSec > 0 || video.isUnavailable {
                return video.videoId
            }
            if video.isLiveOrUpcoming,
               (nowUnix - video.fetchedAt) < YouTubeDataAPIClient.liveOrUpcomingRecheckTTLSec {
                return video.videoId
            }
            return nil
        })
        let newVideoIds = Array(candidateStubIds.filter { !skipIds.contains($0) }.prefix(500))

        guard !newVideoIds.isEmpty, !isShutDown, !Task.isCancelled, await authService.isSignedIn() else {
            return
        }
        guard let enrichResult = try? await apiClient.enrichUncachedVideos(videoIds: newVideoIds),
              !enrichResult.newlyFetched.isEmpty,
              !isShutDown, !Task.isCancelled else {
            return
        }
        if pollSettings.autoRouteFeedVideosToThemes {
            _ = try? await SmartThemeRouter().routeAndPersist(in: store, now: Int(Date().timeIntervalSince1970))
        }
        try? await scheduler.ensureRollingSchedule(
            now: guideViewModel.nowUnix,
            preservingActiveVideo: currentPreservingActiveVideo()
        )
        guard !isShutDown, !Task.isCancelled else { return }
        await guideViewModel.loadGuide(ensureSchedule: false)
        guard !isShutDown, !Task.isCancelled else { return }
        prefetchSponsorBlockInBackground()
        markLocalScheduleMutationAndPublishSnapshot()
        if isGeminiRoutingConfiguredAndEnabled {
            scheduleBackgroundGeminiRouting(themeIds: nil, debounceSec: 1.5)
        }
    }

    private func reloadWatchHistoryIfActive() async {
        if selectedDestination == .watchHistory {
            await watchHistoryViewModel.load()
        }
    }

    private func currentScheduleFingerprint() -> [String: [String]] {
        guideViewModel.slotsByTheme.mapValues { slots in
            slots.map { "\($0.video.videoId)@\($0.slot.startTime)" }
        }
    }

    private func handleBackgroundWatchHistorySynced(syncedCount: Int) async {
        guard !isShutDown, !Task.isCancelled else { return }
        historySyncStatus = await historySyncService.status()
        guard !isShutDown, !Task.isCancelled else { return }
        syncActivityTracker.appendLog(
            stage: "Watch History",
            message: "Synced \(syncedCount) updated watch-history entries from YouTube /feed/history."
        )
        let beforeFingerprint = currentScheduleFingerprint()
        let preserving: (themeId: String, videoId: String)? = guideViewModel.activeSlot.map {
            (themeId: $0.slot.themeId, videoId: $0.video.videoId)
        }
        try? await scheduler.ensureRollingSchedule(
            now: guideViewModel.nowUnix,
            preservingActiveVideo: preserving
        )
        guard !isShutDown, !Task.isCancelled else { return }
        await guideViewModel.loadGuide(ensureSchedule: false)
        guard !isShutDown, !Task.isCancelled else { return }
        let afterFingerprint = currentScheduleFingerprint()
        prefetchSponsorBlockInBackground()
        await reloadWatchHistoryIfActive()
        await settingsViewModel.load(preserveFeedback: true)
        guard !isShutDown, !Task.isCancelled else { return }
        // Only bump the Guide Snapshot local mutation watermark when synced history actually
        // evicted or changed scheduled slots, preventing no-op polls from blocking peer sync.
        if beforeFingerprint != afterFingerprint {
            markLocalScheduleMutationAndPublishSnapshot()
        }
        if syncedCount > 0 {
            scheduleBackgroundGeminiStoryDedup(debounceSec: 6.0)
        }
    }

    private func installScrollWheelMonitor() {
        guard scrollWheelMonitor == nil else { return }
        scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self else { return event }
            guard self.startupAuthStep == .ready,
                  self.guideViewModel.isFullScreen,
                  self.guideViewModel.activeSlot != nil,
                  !self.guideViewModel.isMiniGuideVisible,
                  !self.hoverHUDController.isAnyMenuPresented,
                  !self.isPresentingRecommendedThemes,
                  !self.isPresentingSyncActivity,
                  NSApp.keyWindow?.attachedSheet == nil,
                  NSApp.modalWindow == nil
            else {
                return event
            }
            if let eventWindow = event.window,
               let mainWindow = self.primaryAppWindow(),
               eventWindow !== mainWindow {
                return event
            }
            guard let delta = ScrollWheelVolumeMapper.volumeDelta(
                scrollingDeltaY: Double(event.scrollingDeltaY),
                scrollingDeltaX: Double(event.scrollingDeltaX),
                hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
                isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                isMomentum: !event.momentumPhase.isEmpty
            ) else {
                return event
            }
            self.adjustPlayerVolume(by: delta)
            self.hoverHUDController.revealHUDTemporarily()
            return nil
        }
    }

    private func installKeyboardMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard self.startupAuthStep == .ready else { return event }
            let primaryWindow = self.primaryAppWindow()
            let keyWindow = NSApp.keyWindow
            let isNonPrimaryWindow = (event.window != nil && primaryWindow != nil && event.window !== primaryWindow)
                || (keyWindow != nil && primaryWindow != nil && keyWindow !== primaryWindow)
            let isSheetActive = (keyWindow?.attachedSheet != nil)
                || (keyWindow?.sheetParent != nil)
                || (primaryWindow?.attachedSheet != nil)
                || (NSApp.mainWindow?.attachedSheet != nil)
                || (NSApp.modalWindow != nil)
            let isTextFieldFocused = KeyEventInput.isResponderTextOrWebInput(
                keyWindow?.firstResponder,
                excludingView: self.persistentWebPlayerHost.webView
            )
            let hasDismissibleOverlay = self.hoverHUDController.isAnyMenuPresented
                || self.guideViewModel.isMiniGuideVisible
            let isModalPresented = self.isPresentingRecommendedThemes
                || self.isPresentingSyncActivity
                || isSheetActive
                || isNonPrimaryWindow
            let isPlayerSurfaceActive = self.isMainWindowVisible
                && (self.selectedDestination == .liveGuide || self.guideViewModel.isFullScreen)
            let input = KeyEventInput.from(
                nsEvent: event,
                isFullScreen: self.guideViewModel.isFullScreen,
                isTextInputFocused: isTextFieldFocused,
                hasPendingSponsorPrompt: self.guideViewModel.pendingSponsorPrompt != nil,
                hasUndoableSponsorSkip: self.hasUndoableSponsorSkip,
                hasDismissibleOverlay: hasDismissibleOverlay,
                isModalPresented: isModalPresented,
                isPlayerSurfaceActive: isPlayerSurfaceActive
            )
            guard let action = KeyboardShortcutRouter.route(input) else {
                return event
            }
            self.dispatchShortcut(action)
            return nil
        }
    }

    private func dispatchShortcut(_ action: PlayerShortcutAction) {
        switch action {
        case .toggleFullScreen:
            toggleFullScreen()
        case .togglePlayPause:
            playerDispatcher.send(.togglePlay)
        case .toggleMute:
            togglePlayerMute()
            hoverHUDController.revealHUDTemporarily()
        case .toggleCaptions:
            toggleCaptions()
        case .surfPreviousChannel:
            Task {
                await guideViewModel.surfChannel(delta: -1)
                syncNativeAudioEngineState()
                if let theme = guideViewModel.activeTheme {
                    hoverHUDController.showChannelSurfBanner(for: theme)
                }
            }
        case .surfNextChannel:
            Task {
                await guideViewModel.surfChannel(delta: 1)
                syncNativeAudioEngineState()
                if let theme = guideViewModel.activeTheme {
                    hoverHUDController.showChannelSurfBanner(for: theme)
                }
            }
        case .appendChannelDigit(let digit):
            numericCommitGeneration &+= 1
            let generation = numericCommitGeneration
            numericCommitTask?.cancel()
            numericCommitTask = nil
            Task { [weak self] in
                guard let self else { return }
                await self.guideViewModel.appendNumericDigit(digit)
                self.syncNativeAudioEngineState()
                guard self.numericCommitGeneration == generation else { return }
                if !self.guideViewModel.numericTuneBuffer.isEmpty {
                    self.numericCommitTask?.cancel()
                    self.numericCommitTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        guard !Task.isCancelled, let self, self.numericCommitGeneration == generation else { return }
                        await self.guideViewModel.commitNumericBuffer()
                        self.syncNativeAudioEngineState()
                    }
                }
            }
        case .toggleMiniGuide:
            guideViewModel.isMiniGuideVisible.toggle()
        case .skipCurrentVideo:
            guard guideViewModel.activeSlot != nil,
                  selectedDestination == .liveGuide || guideViewModel.isFullScreen else { return }
            hoverHUDController.handlePointerEntered()
            hoverHUDController.setSkipMenuPresented(true)
        case .openBlockChannelMenu:
            guard guideViewModel.activeSlot != nil,
                  selectedDestination == .liveGuide || guideViewModel.isFullScreen else { return }
            hoverHUDController.handlePointerEntered()
            hoverHUDController.setOverflowMenuPresented(true)
            hoverHUDController.setBlockMenuPresented(true)
        case .cycleAudioNormalization:
            Task {
                await cycleAudioNormalizationMode()
            }
        case .cycleSpeechEnhancement:
            Task {
                await cycleSpeechEnhancementMode()
            }
        case .confirmSponsorSkip:
            if let decision = playerDispatcher.confirmPromptedSponsorSkip() {
                guideViewModel.pendingSponsorPrompt = nil
                handleSponsorDecision(decision)
            }
        case .undoSponsorSkip:
            if playerDispatcher.undoLastSponsorSkip() != nil {
                hasUndoableSponsorSkip = false
            }
        case .dismissOverlayOrExitFullScreen:
            if hoverHUDController.isAnyMenuPresented {
                hoverHUDController.dismissAllMenus()
            } else if guideViewModel.isMiniGuideVisible {
                guideViewModel.isMiniGuideVisible = false
            } else if guideViewModel.isFullScreen {
                setFullScreen(false)
            }
        }
    }

    func preserveLivePlaybackTimestampIfActive() {
        guard let activeSlot = guideViewModel.activeSlot else { return }
        let videoId = activeSlot.video.videoId
        let liveTime = guideViewModel.livePlaybackTimeSec
        if liveTime.isFinite && liveTime > 0 {
            guideViewModel.requestedStartSeconds = liveTime
            guideViewModel.startedProgressByVideoId[videoId] = liveTime
        }
    }
}

// MARK: - Remote REST API Control Adapter

@MainActor
private final class AppContainerRemoteAPIHandler: RemoteAPIControlHandler {
    private weak var container: AppContainer?

    init(container: AppContainer) {
        self.container = container
    }

    func getStatus() async -> RemoteAPIStatusResponse {
        guard let container else {
            return RemoteAPIStatusResponse(
                isPlaying: false,
                isMuted: false,
                volume: 1.0,
                isFullScreen: false,
                audioNormalizationMode: AudioNormalizationMode.off.rawValue,
                activeChannel: nil,
                nowAiring: nil,
                nextUp: nil
            )
        }
        return Self.buildStatus(from: container)
    }

    func listChannels() async -> [RemoteAPIChannelSummary] {
        guard let container else { return [] }
        return Self.buildChannels(from: container)
    }

    func skip(scope: VideoSkipScope, themeId: String?, videoId: String?) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        let gm = container.guideViewModel
        let targetSlot: EnrichedEPGSlot
        let isCurrent: Bool

        if let videoId {
            let found: EnrichedEPGSlot?
            if let themeId {
                found = gm.slotsByTheme[themeId]?.first { $0.video.videoId == videoId }
            } else {
                found = gm.slotsByTheme.values.lazy.flatMap { $0 }.first { $0.video.videoId == videoId }
            }
            guard let resolved = found else {
                throw RemoteAPIActionError.notFound("Video '\(videoId)' is not currently scheduled in the Live Guide.")
            }
            targetSlot = resolved
            isCurrent = false
        } else {
            guard let active = gm.activeSlot else {
                throw RemoteAPIActionError.conflict("No active video is currently playing to skip.")
            }
            targetSlot = active
            isCurrent = true
        }

        container.hoverHUDController.revealHUDTemporarily()
        if isCurrent {
            await gm.skipCurrentVideo(scope: scope)
        } else {
            await gm.skipSlot(targetSlot, scope: scope)
        }
        if gm.errorMessage == nil {
            if scope == .showLessFromChannel {
                await container.settingsViewModel.load(preserveFeedback: true)
            }
            container.markLocalScheduleMutationAndPublishSnapshot()
        }
        return RemoteAPICommandResult(
            action: "skip",
            message: "Skipped \"\(targetSlot.video.title)\" (\(scope.displayName)).",
            status: Self.buildStatus(from: container)
        )
    }

    func block(scope: RemoteAPIBlockScope, channelId: String?, themeId: String?) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        let gm = container.guideViewModel
        guard let finalChannelId = channelId ?? gm.activeSlot?.channel.channelId, !finalChannelId.isEmpty else {
            throw RemoteAPIActionError.conflict("No active channel to block; specify 'channelId' or tune to a channel first.")
        }
        let resolvedThemeId = themeId ?? gm.activeThemeId ?? gm.activeSlot?.slot.themeId
        if scope == .theme && (resolvedThemeId?.isEmpty ?? true) {
            throw RemoteAPIActionError.badRequest("Specify 'themeId' or tune to a channel when using block scope 'theme'.")
        }

        switch scope {
        case .theme:
            guard let targetThemeId = resolvedThemeId, !targetThemeId.isEmpty else {
                throw RemoteAPIActionError.badRequest("Specify 'themeId' or tune to a channel when using block scope 'theme'.")
            }
            let activeMatchesTarget = gm.activeSlot?.channel.channelId == finalChannelId
                && (gm.activeThemeId == targetThemeId || gm.activeSlot?.slot.themeId == targetThemeId)
            if activeMatchesTarget {
                await gm.hideCurrentCreatorFromTheme()
            } else {
                let action = try await container.scheduler.hideCreatorFromTheme(
                    themeId: targetThemeId,
                    channelId: finalChannelId,
                    currentVideoId: gm.activeSlot?.video.videoId,
                    now: gm.nowUnix
                )
                gm.activeUndoAction = action
                await gm.loadGuide(ensureSchedule: false)
            }
        case .global:
            let activeMatchesTarget = gm.activeSlot?.channel.channelId == finalChannelId
            if activeMatchesTarget {
                await gm.blockCurrentChannelGlobally()
            } else {
                let action = try await container.scheduler.blockChannelGlobally(
                    channelId: finalChannelId,
                    activeThemeId: gm.activeThemeId,
                    currentVideoId: gm.activeSlot?.video.videoId,
                    now: gm.nowUnix
                )
                gm.activeUndoAction = action
                await gm.loadGuide(ensureSchedule: false)
            }
        }

        if gm.errorMessage == nil {
            await container.settingsViewModel.load(preserveFeedback: true)
            container.markLocalScheduleMutationAndPublishSnapshot()
        }
        let scopeDesc = scope == .global ? "globally" : "from theme"
        return RemoteAPICommandResult(
            action: "block",
            message: "Blocked channel '\(finalChannelId)' \(scopeDesc).",
            status: Self.buildStatus(from: container)
        )
    }

    func changeChannel(_ request: RemoteAPIChannelChangeRequest) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        let gm = container.guideViewModel

        if request.untune == true {
            gm.untuneChannel()
            return RemoteAPICommandResult(
                action: "channel",
                message: "Untuned active channel.",
                status: Self.buildStatus(from: container)
            )
        }

        if let themeId = request.themeId?.trimmingCharacters(in: .whitespacesAndNewlines), !themeId.isEmpty {
            guard gm.themes.contains(where: { $0.themeId == themeId }) else {
                throw RemoteAPIActionError.notFound("Theme '\(themeId)' not found.")
            }
            await gm.selectTheme(themeId)
            if let activeTheme = gm.activeTheme {
                container.hoverHUDController.showChannelSurfBanner(for: activeTheme)
            }
            return RemoteAPICommandResult(
                action: "channel",
                message: "Tuned to \(gm.activeTheme?.name ?? themeId).",
                status: Self.buildStatus(from: container)
            )
        }

        if let channelNumber = request.channelNumber {
            guard let matched = gm.themes.first(where: { $0.channelNumber == channelNumber }) else {
                throw RemoteAPIActionError.notFound("Channel number \(channelNumber) not found.")
            }
            await gm.selectTheme(matched.themeId)
            if let activeTheme = gm.activeTheme {
                container.hoverHUDController.showChannelSurfBanner(for: activeTheme)
            }
            return RemoteAPICommandResult(
                action: "channel",
                message: "Tuned to \(gm.activeTheme?.formattedChannelNumber ?? "CH \(channelNumber)").",
                status: Self.buildStatus(from: container)
            )
        }

        if let delta = request.delta, delta != 0 {
            await gm.surfChannel(delta: delta)
            if let activeTheme = gm.activeTheme {
                container.hoverHUDController.showChannelSurfBanner(for: activeTheme)
            }
            return RemoteAPICommandResult(
                action: "channel",
                message: "Surfed channel by \(delta > 0 ? "+\(delta)" : "\(delta)").",
                status: Self.buildStatus(from: container)
            )
        }

        throw RemoteAPIActionError.badRequest("Specify 'themeId', 'channelNumber', 'delta', or 'untune: true'.")
    }

    func pause() async -> RemoteAPICommandResult {
        guard let container else {
            return RemoteAPICommandResult(ok: false, action: "pause", message: "App unavailable.")
        }
        container.playerDispatcher.send(.pause)
        return RemoteAPICommandResult(
            action: "pause",
            message: "Sent pause command to player.",
            status: Self.buildStatus(from: container)
        )
    }

    func play() async -> RemoteAPICommandResult {
        guard let container else {
            return RemoteAPICommandResult(ok: false, action: "play", message: "App unavailable.")
        }
        container.playerDispatcher.send(.play)
        return RemoteAPICommandResult(
            action: "play",
            message: "Sent play command to player.",
            status: Self.buildStatus(from: container)
        )
    }

    func togglePlay() async -> RemoteAPICommandResult {
        guard let container else {
            return RemoteAPICommandResult(ok: false, action: "toggle-play", message: "App unavailable.")
        }
        container.playerDispatcher.send(.togglePlay)
        return RemoteAPICommandResult(
            action: "toggle-play",
            message: "Toggled play/pause.",
            status: Self.buildStatus(from: container)
        )
    }

    func setMuted(_ muted: Bool?) async -> RemoteAPICommandResult {
        guard let container else {
            return RemoteAPICommandResult(ok: false, action: "mute", message: "App unavailable.")
        }
        if let muted {
            container.setPlayerMuted(muted)
        } else {
            container.togglePlayerMute()
        }
        container.hoverHUDController.revealHUDTemporarily()
        let nowMuted = container.guideViewModel.isPlayerMuted
        return RemoteAPICommandResult(
            action: "mute",
            message: nowMuted ? "Muted player." : "Unmuted player.",
            status: Self.buildStatus(from: container)
        )
    }

    func setVolume(_ volume: Double) async -> RemoteAPICommandResult {
        guard let container else {
            return RemoteAPICommandResult(ok: false, action: "volume", message: "App unavailable.")
        }
        container.setPlayerVolume(volume)
        container.hoverHUDController.revealHUDTemporarily()
        let pct = Int((container.guideViewModel.playerVolume * 100.0).rounded())
        return RemoteAPICommandResult(
            action: "volume",
            message: "Set volume to \(pct)%.",
            status: Self.buildStatus(from: container)
        )
    }

    func setOrCycleAudioNorm(_ mode: AudioNormalizationMode?) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        let gm = container.guideViewModel
        if let mode {
            let targetThemeId = gm.activeThemeId
            let latest = try await container.store.updateCurationSettings(now: Int(Date().timeIntervalSince1970)) { settings in
                var updated = settings
                if let targetThemeId, updated.perThemeAudioOverrides[targetThemeId] != nil {
                    updated.perThemeAudioOverrides[targetThemeId] = mode
                } else {
                    updated.audioNormalizationMode = mode
                }
                return updated
            }
            gm.settings = latest
            container.settingsViewModel.applyExternalSettingsSync(latest)
            container.playerDispatcher.send(.setAudioMode(gm.activeAudioMode))
            container.syncNativeAudioEngineState()
        } else {
            await container.cycleAudioNormalizationMode()
        }
        return RemoteAPICommandResult(
            action: "audio-norm",
            message: "Audio normalization set to \(gm.activeAudioMode.displayName).",
            status: Self.buildStatus(from: container)
        )
    }

    func setOrToggleCaptions(_ enabled: Bool?) async -> RemoteAPICommandResult {
        guard let container else {
            return RemoteAPICommandResult(ok: false, action: "captions", message: "App unavailable.")
        }
        if let enabled {
            container.setCaptionsEnabled(enabled)
        } else {
            container.toggleCaptions()
        }
        let nowEnabled = container.guideViewModel.isCaptionsEnabled
        return RemoteAPICommandResult(
            action: "captions",
            message: nowEnabled ? "Closed captions enabled." : "Closed captions disabled.",
            status: Self.buildStatus(from: container)
        )
    }

    func setOrCycleSpeechEnhancement(_ mode: SpeechEnhancementMode?) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        if let mode {
            await container.setSpeechEnhancementMode(mode)
        } else {
            await container.cycleSpeechEnhancementMode()
        }
        let active = container.guideViewModel.activeSpeechEnhancementMode
        return RemoteAPICommandResult(
            action: "voice-enhance",
            message: "Speech enhancement set to \(active.displayName).",
            status: Self.buildStatus(from: container)
        )
    }

    func setChannelSubscription(channelId: String?, subscribed: Bool?) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        let gm = container.guideViewModel
        let targetChannelId = channelId ?? gm.activeSlot?.channel.channelId
        guard let cid = targetChannelId, !cid.isEmpty else {
            throw RemoteAPIActionError.conflict("No active channel; specify 'channelId' or tune to a channel first.")
        }

        let currentSubscribed: Bool
        if let active = gm.activeSlot?.channel, active.channelId == cid {
            currentSubscribed = active.isSubscribed
        } else {
            currentSubscribed = (try? await container.store.fetchChannel(id: cid))?.isSubscribed ?? false
        }
        let nextSubscribed = subscribed ?? !currentSubscribed

        guard let updated = await gm.setChannelSubscribed(cid, subscribed: nextSubscribed) else {
            throw RemoteAPIActionError.notFound("Channel '\(cid)' not found.")
        }
        container.playerDispatcher.send(.setChannelSubscribed(channelId: updated.channelId, subscribed: updated.isSubscribed))
        await container.themeEditorViewModel.load()
        container.markLocalScheduleMutationAndPublishSnapshot()

        return RemoteAPICommandResult(
            action: "subscribe",
            message: updated.isSubscribed
                ? "Subscribed to \(updated.title)."
                : "Unsubscribed from \(updated.title).",
            status: Self.buildStatus(from: container)
        )
    }

    func setOrToggleRecordWatchHistory(_ enabled: Bool?) async -> RemoteAPICommandResult {
        guard let container else {
            return RemoteAPICommandResult(ok: false, action: "record-history", message: "App unavailable.")
        }
        let target = enabled ?? !container.guideViewModel.settings.recordWatchHistory
        await container.setRecordWatchHistory(target)
        return RemoteAPICommandResult(
            action: "record-history",
            message: target
                ? "Watch history recording enabled (Record Watch History)."
                : "Watch history recording paused (Don't Record Watch History).",
            status: Self.buildStatus(from: container)
        )
    }

    func markWatched(videoId: String?) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        let gm = container.guideViewModel
        if let videoId {
            if let slot = gm.slotsByTheme.values.lazy.flatMap({ $0 }).first(where: { $0.video.videoId == videoId }) {
                await gm.markSlotAsWatched(slot)
                if gm.errorMessage == nil {
                    container.markLocalScheduleMutationAndPublishSnapshot()
                }
                return RemoteAPICommandResult(
                    action: "mark-watched",
                    message: "Marked \"\(slot.video.title)\" as watched (100%).",
                    status: Self.buildStatus(from: container)
                )
            }
            await gm.markVideoWatched(videoId: videoId, watched: true)
            return RemoteAPICommandResult(
                action: "mark-watched",
                message: "Marked video '\(videoId)' as watched (100%).",
                status: Self.buildStatus(from: container)
            )
        }

        guard let active = gm.activeSlot else {
            throw RemoteAPIActionError.conflict("No active video is currently playing to mark as watched.")
        }
        await container.markCurrentVideoAsWatchedAndSync()
        return RemoteAPICommandResult(
            action: "mark-watched",
            message: "Marked \"\(active.video.title)\" as watched (100%).",
            status: Self.buildStatus(from: container)
        )
    }

    func regenerateGuide(
        themeId: String?,
        channelNumber: Int?,
        fetchFresh: Bool
    ) async throws -> RemoteAPICommandResult {
        guard let container else {
            throw RemoteAPIActionError.conflict("TubeGuide app container is unavailable.")
        }
        let resolvedThemeId: String?
        if let themeId {
            resolvedThemeId = themeId
        } else if let channelNumber {
            guard let matched = container.guideViewModel.themes.first(where: { $0.channelNumber == channelNumber }) else {
                throw RemoteAPIActionError.notFound("Channel number \(channelNumber) not found.")
            }
            resolvedThemeId = matched.themeId
        } else {
            resolvedThemeId = nil
        }

        await container.handleRegenerateGuideAction(
            themeId: resolvedThemeId,
            fetchFreshFromYouTube: fetchFresh
        )
        if let error = container.guideViewModel.errorMessage {
            throw RemoteAPIActionError.conflict(error)
        }
        let scopeLabel = resolvedThemeId != nil ? "channel lineup" : "all channel lineups"
        return RemoteAPICommandResult(
            action: "guide-regenerate",
            message: "Regenerated \(scopeLabel).",
            status: Self.buildStatus(from: container)
        )
    }

    // MARK: - Snapshot Builders

    private static func buildChannels(from container: AppContainer) -> [RemoteAPIChannelSummary] {
        let gm = container.guideViewModel
        return gm.themes.map { theme in
            let slots = gm.slotsByTheme[theme.themeId] ?? []
            return RemoteAPIChannelSummary(
                themeId: theme.themeId,
                channelNumber: theme.channelNumber,
                formattedChannelNumber: theme.formattedChannelNumber,
                name: theme.name,
                slotCount: slots.count,
                nowAiringTitle: slots.first?.video.title
            )
        }
    }

    private static func buildStatus(from container: AppContainer) -> RemoteAPIStatusResponse {
        let gm = container.guideViewModel
        let activeChannel: RemoteAPIChannelSummary? = gm.activeTheme.map { theme in
            let slots = gm.slotsByTheme[theme.themeId] ?? []
            return RemoteAPIChannelSummary(
                themeId: theme.themeId,
                channelNumber: theme.channelNumber,
                formattedChannelNumber: theme.formattedChannelNumber,
                name: theme.name,
                slotCount: slots.count,
                nowAiringTitle: gm.activeSlot?.video.title ?? slots.first?.video.title
            )
        }

        let nowAiring: RemoteAPIVideoSummary? = gm.activeSlot.map { slot in
            let elapsed: Int
            if gm.telemetry.videoId == slot.video.videoId && gm.telemetry.currentTimeSec.isFinite {
                elapsed = max(0, Int(gm.telemetry.currentTimeSec.rounded(.down)))
            } else {
                elapsed = max(0, Int(gm.requestedStartSeconds.rounded(.down)))
            }
            let duration = gm.telemetry.videoId == slot.video.videoId && gm.telemetry.durationSec > 0
                ? Int(gm.telemetry.durationSec.rounded())
                : max(0, slot.video.rawDurationSec)
            return RemoteAPIVideoSummary(
                videoId: slot.video.videoId,
                title: slot.video.title,
                channelId: slot.channel.channelId,
                channelTitle: slot.channel.title,
                isSubscribed: slot.channel.isSubscribed,
                elapsedSec: elapsed,
                durationSec: duration
            )
        }

        let nextUp: RemoteAPIVideoSummary? = gm.nextSlot.map { slot in
            RemoteAPIVideoSummary(
                videoId: slot.video.videoId,
                title: slot.video.title,
                channelId: slot.channel.channelId,
                channelTitle: slot.channel.title,
                isSubscribed: slot.channel.isSubscribed,
                elapsedSec: 0,
                durationSec: max(0, slot.video.rawDurationSec)
            )
        }

        return RemoteAPIStatusResponse(
            isPlaying: gm.activeSlot != nil && gm.telemetry.isPlaying,
            isMuted: gm.isPlayerMuted,
            isCaptionsEnabled: gm.isCaptionsEnabled,
            volume: gm.playerVolume,
            isFullScreen: gm.isFullScreen,
            recordWatchHistory: gm.settings.recordWatchHistory,
            audioNormalizationMode: gm.activeAudioMode.rawValue,
            speechEnhancementMode: gm.activeSpeechEnhancementMode.rawValue,
            activeChannel: activeChannel,
            nowAiring: nowAiring,
            nextUp: nextUp
        )
    }
}
