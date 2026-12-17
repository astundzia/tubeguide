import Foundation
import Observation
import TubeGuideAudioDSP
import TubeGuideAuth
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuideIngestionRSS
import TubeGuideInnerTube
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTelemetry
import TubeGuideTVLogic
import TubeGuideTVPlayerEngine

/// Top-level 10-foot navigation tabs for the standalone Apple TV (tvOS) app.
public enum TVAppTab: String, CaseIterable, Hashable, Sendable, Identifiable {
    case liveGuide = "live_guide"
    case fullScreen = "full_screen"
    case settings = "settings"

    public var id: String { rawValue }
}

/// Composition root for the standalone Apple TV (tvOS) app wiring:
/// - `SQLiteDatabaseStore` (`Library/Caches/TubeGuide/tubeguide.sqlite` on tvOS)
/// - `TVDeviceAuthService` (zero-keyboard OAuth 2.0 device flow + Keychain)
/// - `InnerTubeProfileStore` + `InnerTubeClient` (Apple HLS `/player`, quota-free `/browse`)
/// - `SponsorBlockClient` (on-device CryptoKit SHA-256 prefix lookup)
/// - `WatchtimeHeartbeatReporter` (`/api/stats/playback` & 30s `/api/stats/watchtime`)
/// - `EPGScheduler`, `CloudKitSyncTransport` + `CloudSyncService`, `TVCacheRecoveryCoordinator`
/// - `TopShelfCacheBridge` (`group.com.astundzia.tubeguide`), `TVPlaybackController`, `GuideViewModel`
@MainActor
@Observable
public final class TVAppContainer {
    // MARK: - Core Services & ViewModels

    public let store: SQLiteDatabaseStore
    public let credentialStore: AdaptiveCredentialStore
    public let oauthConfigStore: OAuthClientConfigurationStore
    public let authService: TVDeviceAuthService
    public let profileStore: InnerTubeProfileStore
    public let innerTubeClient: InnerTubeClient
    public let rssPoller: RSSFeedPoller
    public let sponsorBlockClient: SponsorBlockClient
    public let heartbeatReporter: WatchtimeHeartbeatReporter
    public let scheduler: EPGScheduler
    public let cloudTransport: CloudKitSyncTransport
    public let cloudSyncService: CloudSyncService
    public let topShelfBridge: TopShelfCacheBridge
    public let cacheRecoveryCoordinator: TVCacheRecoveryCoordinator
    public let playbackController: TVPlaybackController
    public let guideViewModel: GuideViewModel
    public let settingsViewModel: SettingsViewModel

    // MARK: - Observable App Shell State

    public var selectedTab: TVAppTab = .liveGuide
    public var isSignedIn: Bool = false
    public var accountEmail: String?
    public var hasConfiguredOAuthClient: Bool = false
    public var activeDeviceCode: TVDeviceCodeResponse?
    public var devicePollStatus: TVDevicePollStatus?
    public var isLoadingDeviceCode: Bool = false
    public var signInErrorMessage: String?
    public var iCloudAvailable: Bool = false
    public var activeInnerTubeProfileSummary: String = "VISIONOS (fallback: IOS)"
    public var recoveryReport: TVCacheRecoveryReport?
    public var databaseErrorMessage: String?

    // Full-screen OSD overlay state
    public var isQuickActionBarVisible: Bool = false
    public var isMiniGuideVisible: Bool = false
    public var channelBannerTheme: Theme?

    @ObservationIgnored private var didBootstrap: Bool = false
    @ObservationIgnored private var deviceSignInTask: Task<Void, Never>?
    @ObservationIgnored private var channelBannerTask: Task<Void, Never>?
    @ObservationIgnored private var sponsorPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDeepLink: TubeGuideDeepLink?

    public init() {
        let database: SQLiteDatabaseStore
        var dbWarning: String?
        do {
            let opened = try SQLiteDatabaseStore.openWithCorruptionRecovery(
                url: SQLiteDatabaseStore.defaultDatabaseURL()
            )
            database = opened.store
            if let recovery = opened.recovery {
                dbWarning = "Recovered local tvOS cache from damaged database (\(recovery.quarantinedURL.lastPathComponent))."
            }
        } catch {
            dbWarning = "Could not open Library/Caches SQLite store (\(error.localizedDescription)); using temporary memory cache."
            do {
                database = try SQLiteDatabaseStore(inMemory: true)
            } catch let fallbackError {
                fatalError("TubeGuideTV could not initialize fallback SQLite store: \(fallbackError.localizedDescription)")
            }
        }
        self.store = database
        self.databaseErrorMessage = dbWarning

        let credentials = AdaptiveCredentialStore()
        self.credentialStore = credentials

        let configStore = OAuthClientConfigurationStore(credentialStore: credentials)
        self.oauthConfigStore = configStore
        let resolvedOAuth = configStore.resolveConfiguration()
        self.hasConfiguredOAuthClient = !resolvedOAuth.configuration.clientId
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty

        let auth = TVDeviceAuthService(
            configuration: resolvedOAuth.configuration,
            credentialStore: credentials
        )
        self.authService = auth

        let profiles = InnerTubeProfileStore(
            remoteURL: InnerTubeProfileStore.defaultGitHubProfileURL
        )
        self.profileStore = profiles

        let innerTube = InnerTubeClient(
            auth: auth,
            profileStore: profiles
        )
        self.innerTubeClient = innerTube

        let poller = RSSFeedPoller()
        self.rssPoller = poller

        let sponsorBlock = SponsorBlockClient()
        self.sponsorBlockClient = sponsorBlock

        let reporter = WatchtimeHeartbeatReporter(auth: auth)
        self.heartbeatReporter = reporter

        let epgScheduler = EPGScheduler(
            store: database,
            segmentProvider: sponsorBlock,
            prefetchSponsorBlockOnSchedule: false
        )
        self.scheduler = epgScheduler

        let ckTransport = CloudKitSyncTransport(
            containerIdentifier: ConfigConstants.cloudKitContainerId
        )
        self.cloudTransport = ckTransport

        let cloudSync = CloudSyncService(
            store: database,
            transport: ckTransport
        )
        self.cloudSyncService = cloudSync

        let topShelf = TopShelfCacheBridge()
        self.topShelfBridge = topShelf

        self.cacheRecoveryCoordinator = TVCacheRecoveryCoordinator(
            store: database,
            cloudSync: cloudSync,
            scheduler: epgScheduler,
            topShelfBridge: topShelf,
            syncSubscriptions: {
                let subscribedChannels = try await innerTube.fetchSubscriptions(maxPages: 5)
                if !subscribedChannels.isEmpty {
                    try await database.upsertChannels(subscribedChannels)
                    let pollResults = await poller.pollChannels(subscribedChannels)
                    let now = Int(Date().timeIntervalSince1970)
                    var ingestedVideos: [Video] = []
                    for result in pollResults {
                        if case .updated(let stubs, let etag, let lastModified) = result.status {
                            try? await database.updateChannelRSSMetadata(
                                channelId: result.channelId,
                                etag: etag,
                                lastModified: lastModified,
                                lastPolledAt: result.polledAt
                            )
                            for stub in stubs {
                                ingestedVideos.append(
                                    Video(
                                        videoId: stub.videoId,
                                        channelId: stub.channelId,
                                        title: stub.title,
                                        description: stub.description,
                                        publishedAt: stub.publishedAt,
                                        rawDurationSec: 900,
                                        effectiveDurationSec: 900,
                                        thumbnailURL: stub.thumbnailURL,
                                        fetchedAt: now
                                    )
                                )
                            }
                        }
                    }
                    if !ingestedVideos.isEmpty {
                        try await database.upsertVideos(ingestedVideos)
                    }
                    try await StarterThemesCatalog.assignSubscribedChannels(
                        subscribedChannels,
                        videos: ingestedVideos,
                        in: database
                    )
                    return ingestedVideos.count
                }
                return 0
            },
            syncHistory: {
                let entries = try await innerTube.fetchHistory(maxPages: 5)
                if !entries.isEmpty {
                    try await database.upsertWatchHistoryBatch(entries)
                }
                return entries.count
            },
            seedStarterThemes: { store, now in
                try await StarterThemesCatalog.seedIfEmpty(in: store, now: now)
            }
        )

        let controller = TVPlaybackController(
            streamResolver: innerTube,
            heartbeatReporter: reporter
        )
        self.playbackController = controller

        let guideVM = GuideViewModel(
            store: database,
            scheduler: epgScheduler,
            autoTuneOnLoad: true,
            freezeUntunedTimelines: false
        )
        self.guideViewModel = guideVM

        let settingsVM = SettingsViewModel(
            store: database,
            scheduler: epgScheduler,
            cloudSync: cloudSync
        )
        self.settingsViewModel = settingsVM

        bindCallbacks()
    }

    // MARK: - Bootstrap & Lifecycle

    public func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        iCloudAvailable = await cloudTransport.checkAccountAvailability()

        let loadedProfiles = await profileStore.loadProfiles()
        activeInnerTubeProfileSummary = "\(loadedProfiles.primary.clientName) v\(loadedProfiles.primary.clientVersion) (fallback: \(loadedProfiles.fallback.clientName))"

        if let tokens = try? await authService.currentTokens() {
            isSignedIn = true
            accountEmail = tokens.accountEmail
            await runPostSignInBootstrap()
        } else {
            isSignedIn = false
            if hasConfiguredOAuthClient {
                startDeviceSignInFlow()
            }
        }
    }

    /// Runs Section 8.5 tvOS Cache Resilience recovery, hydrates Guide & Settings ViewModels,
    /// publishes fresh Top Shelf cards, and executes any pending `tubeguide://` deep link.
    public func runPostSignInBootstrap() async {
        do {
            let report = try await cacheRecoveryCoordinator.recoverIfNeeded()
            recoveryReport = report
        } catch {
            guideViewModel.errorMessage = error.localizedDescription
        }

        await guideViewModel.loadGuide(ensureSchedule: false)
        await settingsViewModel.load(preserveFeedback: true)

        if let pending = pendingDeepLink {
            pendingDeepLink = nil
            await applyDeepLink(pending)
        }
    }

    // MARK: - Device-Code OAuth Flow

    public func startDeviceSignInFlow() {
        deviceSignInTask?.cancel()
        signInErrorMessage = nil
        devicePollStatus = nil
        activeDeviceCode = nil

        guard hasConfiguredOAuthClient else {
            signInErrorMessage = "No Google TV OAuth Client ID is configured yet."
            return
        }

        deviceSignInTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoadingDeviceCode = true
            do {
                let codeResponse = try await self.authService.requestDeviceCode()
                guard !Task.isCancelled else { return }
                self.activeDeviceCode = codeResponse
                self.isLoadingDeviceCode = false
                self.devicePollStatus = .pending

                let tokens = try await self.authService.pollUntilAuthorized(
                    response: codeResponse,
                    onStatusUpdate: { [weak self] status in
                        await MainActor.run {
                            self?.devicePollStatus = status
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                self.isSignedIn = true
                self.accountEmail = tokens.accountEmail
                self.activeDeviceCode = nil
                self.signInErrorMessage = nil
                await self.runPostSignInBootstrap()
            } catch is CancellationError {
                self.isLoadingDeviceCode = false
            } catch {
                self.isLoadingDeviceCode = false
                self.signInErrorMessage = error.localizedDescription
            }
        }
    }

    public func signOut() async {
        deviceSignInTask?.cancel()
        deviceSignInTask = nil
        playbackController.stop()
        try? topShelfBridge.clearSnapshot()
        try? await authService.signOut()

        isSignedIn = false
        accountEmail = nil
        activeDeviceCode = nil
        devicePollStatus = nil
        guideViewModel.isFullScreen = false
        selectedTab = .liveGuide
        isQuickActionBarVisible = false
        isMiniGuideVisible = false
        channelBannerTheme = nil

        if hasConfiguredOAuthClient {
            startDeviceSignInFlow()
        }
    }

    // MARK: - Deep Links (`tubeguide://tune/ch/04`)

    public func handleDeepLink(_ url: URL) async {
        guard let deepLink = TubeGuideDeepLink.parse(url) else { return }
        guard isSignedIn, !guideViewModel.themes.isEmpty else {
            pendingDeepLink = deepLink
            return
        }
        await applyDeepLink(deepLink)
    }

    private func applyDeepLink(_ deepLink: TubeGuideDeepLink) async {
        let targetTheme: Theme?
        switch deepLink {
        case .tuneChannelNumber(let channelNumber):
            targetTheme = guideViewModel.themes.first { $0.channelNumber == channelNumber }
        case .tuneThemeId(let themeId):
            targetTheme = guideViewModel.themes.first { $0.themeId == themeId }
        }

        guard let targetTheme else { return }
        await tuneChannelAndEnterFullScreen(targetTheme)
    }

    // MARK: - Tuning & Playback Orchestration

    public func tuneSlotAndEnterFullScreen(_ slot: EnrichedEPGSlot, theme: Theme) async {
        await guideViewModel.swapAndPlaySlot(slot)
        guideViewModel.isFullScreen = true
        selectedTab = .fullScreen
        isQuickActionBarVisible = false
        isMiniGuideVisible = false
        flashChannelBanner(for: theme)
        await loadActiveSlotIntoPlayer()
        await refreshTopShelfCache()
    }

    public func tuneChannelAndEnterFullScreen(_ theme: Theme) async {
        await guideViewModel.selectTheme(theme.themeId)
        guideViewModel.isFullScreen = true
        selectedTab = .fullScreen
        isQuickActionBarVisible = false
        isMiniGuideVisible = false
        flashChannelBanner(for: theme)
        await loadActiveSlotIntoPlayer()
        await refreshTopShelfCache()
    }

    public func enterFullScreenFromTab() async {
        if guideViewModel.activeSlot == nil, let firstTheme = guideViewModel.themes.first {
            await guideViewModel.selectTheme(firstTheme.themeId)
        }
        guideViewModel.isFullScreen = true
        selectedTab = .fullScreen
        if let activeTheme = guideViewModel.activeTheme {
            flashChannelBanner(for: activeTheme)
        }
        if playbackController.activeVideoId != guideViewModel.activeSlot?.video.videoId {
            await loadActiveSlotIntoPlayer()
        }
    }

    public func exitFullScreen() {
        guideViewModel.isFullScreen = false
        isQuickActionBarVisible = false
        isMiniGuideVisible = false
        selectedTab = .liveGuide
    }

    public func loadActiveSlotIntoPlayer() async {
        guard let activeSlot = guideViewModel.activeSlot else {
            playbackController.stop()
            return
        }

        let startSec = max(0, guideViewModel.requestedStartSeconds)
        await playbackController.loadSlot(
            videoId: activeSlot.video.videoId,
            startSeconds: startSec,
            jumpToLiveEdgeIfLive: guideViewModel.preferLiveEdgeOnStart,
            segments: activeSlot.segments,
            settings: guideViewModel.settings,
            audioMode: guideViewModel.activeAudioMode
        )

        prefetchSponsorSegmentsIfNeeded(for: activeSlot)
    }

    // MARK: - Siri Remote Command Router Integration

    public func handleRemoteInput(_ input: TVRemoteInput) {
        let context = TVPlayerSurfaceContext(
            isFullScreen: guideViewModel.isFullScreen || selectedTab == .fullScreen,
            isMiniGuideVisible: isMiniGuideVisible,
            isQuickActionBarVisible: isQuickActionBarVisible,
            hasActiveSponsorUndoToast: playbackController.activeUndoToast != nil,
            hasPendingSponsorPrompt: playbackController.pendingSponsorPrompt != nil
        )
        let action = TVRemoteCommandRouter.route(input, context: context)
        let next = TVRemoteCommandRouter.nextContext(after: action, from: context)

        switch action {
        case .surfChannel(let delta):
            isQuickActionBarVisible = false
            isMiniGuideVisible = false
            Task {
                await guideViewModel.surfChannel(delta: delta)
                if let theme = guideViewModel.activeTheme {
                    flashChannelBanner(for: theme)
                }
                await loadActiveSlotIntoPlayer()
                await refreshTopShelfCache()
            }

        case .toggleMiniGuide:
            isMiniGuideVisible = next.isMiniGuideVisible
            isQuickActionBarVisible = next.isQuickActionBarVisible

        case .toggleQuickActionBar:
            isQuickActionBarVisible = next.isQuickActionBarVisible
            isMiniGuideVisible = next.isMiniGuideVisible

        case .togglePlayPause:
            playbackController.togglePlayPause()

        case .markWatchedAndSkip:
            Task { await skipCurrentVideoAndAdvance() }

        case .confirmSponsorSkip:
            _ = playbackController.confirmPromptedSponsorSkip()

        case .undoSponsorSkip:
            _ = playbackController.undoLastSponsorSkip()

        case .exitFullScreen:
            exitFullScreen()

        case .openFullScreen:
            Task { await enterFullScreenFromTab() }

        case .none:
            break
        }
    }

    // MARK: - Mid-Stream Curation, Audio & Sync Actions

    public func skipCurrentVideoAndAdvance() async {
        await guideViewModel.skipCurrentVideo()
        await loadActiveSlotIntoPlayer()
        await refreshTopShelfCache()
    }

    public func hideCurrentCreatorFromThemeAndAdvance() async {
        await guideViewModel.hideCurrentCreatorFromTheme()
        isQuickActionBarVisible = false
        await loadActiveSlotIntoPlayer()
        await refreshTopShelfCache()
        Task { _ = try? await cloudSyncService.pushLocalChanges() }
    }

    public func blockCurrentChannelGloballyAndAdvance() async {
        await guideViewModel.blockCurrentChannelGlobally()
        isQuickActionBarVisible = false
        await loadActiveSlotIntoPlayer()
        await refreshTopShelfCache()
        Task { _ = try? await cloudSyncService.pushLocalChanges() }
    }

    public func undoLastCurationAndReload() async {
        await guideViewModel.undoLastCurationAction()
        await loadActiveSlotIntoPlayer()
        await refreshTopShelfCache()
    }

    public func cycleAudioNormalizationMode() async {
        await guideViewModel.cycleAudioNormalizationMode()
        playbackController.setAudioMode(guideViewModel.activeAudioMode)
        await settingsViewModel.load(preserveFeedback: true)
    }

    public func applyAudioNormalizationMode(_ mode: AudioNormalizationMode) {
        playbackController.setAudioMode(mode)
    }

    public func triggerManualCloudSync() async {
        await settingsViewModel.triggerCloudSync()
        await guideViewModel.loadGuide(ensureSchedule: true)
        await refreshTopShelfCache()
    }

    public func triggerManualCacheRecovery() async {
        do {
            let report = try await cacheRecoveryCoordinator.recoverIfNeeded()
            recoveryReport = report
        } catch {
            settingsViewModel.errorMessage = error.localizedDescription
        }
        await guideViewModel.loadGuide(ensureSchedule: true)
        await settingsViewModel.load(preserveFeedback: true)
        await refreshTopShelfCache()
    }

    public func refreshGuideAndTopShelf() async {
        await guideViewModel.rebuildGuide()
        await refreshTopShelfCache()
    }

    public func refreshTopShelfCache() async {
        let snapshot = topShelfBridge.buildSnapshot(
            themes: guideViewModel.themes,
            slotsByTheme: guideViewModel.slotsByTheme,
            now: guideViewModel.nowUnix
        )
        try? topShelfBridge.saveSnapshot(snapshot)
    }

    // MARK: - Private Wiring & Timers

    private func bindCallbacks() {
        playbackController.onTelemetryUpdate = { [weak self] telemetry in
            guard let self else { return }
            Task { await self.guideViewModel.handleTelemetry(telemetry) }
        }

        playbackController.onSponsorSkip = { [weak self] event in
            guard let self else { return }
            Task { await self.guideViewModel.recordSponsorSkip(event) }
        }

        playbackController.onVideoEnded = { [weak self] in
            guard let self else { return }
            Task {
                await self.guideViewModel.handleVideoEnded()
                await self.loadActiveSlotIntoPlayer()
                await self.refreshTopShelfCache()
            }
        }

        playbackController.onUnplayableVideo = { [weak self] videoId in
            guard let self else { return }
            Task {
                await self.guideViewModel.handleUnplayableVideo(videoId: videoId)
                await self.loadActiveSlotIntoPlayer()
                await self.refreshTopShelfCache()
            }
        }

        settingsViewModel.onDidSaveSettings = { [weak self] in
            guard let self else { return }
            await self.guideViewModel.loadGuide(ensureSchedule: false)
            self.playbackController.updateSponsorSettings(self.guideViewModel.settings)
            self.playbackController.setAudioMode(self.guideViewModel.activeAudioMode)
        }

        settingsViewModel.onDidApplyToLiveGuide = { [weak self] in
            guard let self else { return }
            await self.guideViewModel.loadGuide(ensureSchedule: false)
            await self.refreshTopShelfCache()
        }
    }

    private func flashChannelBanner(for theme: Theme) {
        channelBannerTask?.cancel()
        channelBannerTheme = theme
        channelBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.channelBannerTheme = nil
        }
    }

    private func prefetchSponsorSegmentsIfNeeded(for slot: EnrichedEPGSlot) {
        sponsorPrefetchTask?.cancel()
        let categories = guideViewModel.settings.activeSponsorBlockCategories
        guard slot.segments.isEmpty, !categories.isEmpty else { return }

        let videoId = slot.video.videoId
        let client = sponsorBlockClient
        let database = store

        sponsorPrefetchTask = Task { @MainActor [weak self] in
            do {
                let fetched = try await client.fetchSegments(videoId: videoId, categories: categories)
                guard !Task.isCancelled, !fetched.isEmpty else { return }
                try? await database.replaceSegments(forVideo: videoId, segments: fetched)
                guard let self, self.playbackController.activeVideoId == videoId else { return }
                self.playbackController.updateSponsorSegments(fetched)
            } catch {
                // Non-blocking SponsorBlock lookup never interrupts native AVPlayer playback.
            }
        }
    }
}
