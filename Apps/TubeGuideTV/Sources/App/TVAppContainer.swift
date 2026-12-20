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
    @ObservationIgnored private var guideAutoRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeTuningTask: Task<Void, Never>?
    @ObservationIgnored private var telemetryWorkerTask: Task<Void, Never>?
    @ObservationIgnored private var pendingTelemetryUpdate: (telemetry: PlayerTelemetry, loadGen: UInt64)?
    @ObservationIgnored private var pendingDeepLink: TubeGuideDeepLink?
    @ObservationIgnored private var playbackLoadGeneration: UInt64 = 0
    @ObservationIgnored private var tuningActionGeneration: UInt64 = 0
    @ObservationIgnored private var lastIncrementalSyncAt: Date?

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

        let profiles = InnerTubeProfileStore(remoteURL: nil)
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
                    let existingChannels = try await database.fetchAllChannels()
                    let existingChannelsById = Dictionary(
                        uniqueKeysWithValues: existingChannels.map { ($0.channelId, $0) }
                    )
                    let mergedChannels = TVCacheRecoveryMergeHelper.mergeSubscribedChannels(
                        incoming: subscribedChannels,
                        existingById: existingChannelsById
                    )
                    try await database.upsertChannels(mergedChannels)

                    // Only poll non-blocked subscribed channels, carrying preserved ETag/Last-Modified.
                    let channelsToPoll = mergedChannels.filter { !$0.isBlocked }
                    let pollResults = await poller.pollChannels(channelsToPoll)
                    let now = Int(Date().timeIntervalSince1970)
                    var rawStubVideos: [Video] = []
                    for result in pollResults {
                        if case .updated(let stubs, let etag, let lastModified) = result.status {
                            try? await database.updateChannelRSSMetadata(
                                channelId: result.channelId,
                                etag: etag,
                                lastModified: lastModified,
                                lastPolledAt: result.polledAt
                            )
                            for stub in stubs {
                                rawStubVideos.append(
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
                    var mergedVideos: [Video] = []
                    if !rawStubVideos.isEmpty {
                        let existingVideos = try await database.fetchVideos(
                            ids: Array(Set(rawStubVideos.map(\.videoId)))
                        )
                        let existingVideosById = Dictionary(
                            uniqueKeysWithValues: existingVideos.map { ($0.videoId, $0) }
                        )
                        mergedVideos = TVCacheRecoveryMergeHelper.mergeRSSStubVideos(
                            incomingStubs: rawStubVideos,
                            existingById: existingVideosById
                        )
                        try await database.upsertVideos(mergedVideos)
                    }
                    try await StarterThemesCatalog.assignSubscribedChannels(
                        mergedChannels,
                        videos: mergedVideos,
                        in: database
                    )
                    return mergedVideos.count
                }
                return 0
            },
            syncHistory: {
                let entries = try await innerTube.fetchHistory(maxPages: 5)
                guard !entries.isEmpty else { return 0 }
                let pausedIgnoredIds = await PausedWatchHistoryRegistry.loadSet(from: database)
                let existingHistory = try await database.fetchAllWatchHistory()
                let existingById = Dictionary(
                    uniqueKeysWithValues: existingHistory.map { ($0.videoId, $0) }
                )
                let mergedEntries = TVCacheRecoveryMergeHelper.mergeWatchHistoryEntries(
                    incoming: entries,
                    existingById: existingById,
                    pausedIgnoredVideoIds: pausedIgnoredIds
                )
                if !mergedEntries.isEmpty {
                    try await database.upsertWatchHistoryBatch(mergedEntries)
                }
                return mergedEntries.count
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
            segmentProvider: sponsorBlock,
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
            if report.wasCacheEvicted {
                lastIncrementalSyncAt = Date()
            }
        } catch {
            guideViewModel.errorMessage = error.localizedDescription
        }

        await guideViewModel.loadGuide(ensureSchedule: false)
        await settingsViewModel.load(preserveFeedback: true)
        startGuideAutoRefreshWorker()

        if let pending = pendingDeepLink {
            pendingDeepLink = nil
            await applyDeepLink(pending)
        }

        // On warm launches (non-evicted cache), perform an incremental background sync so new
        // RSS uploads, FEhistory watch entries, and CloudKit changes arrive promptly.
        if recoveryReport?.wasCacheEvicted != true {
            Task { @MainActor [weak self] in
                guard let self, self.isSignedIn else { return }
                await self.runIncrementalBackgroundSync()
            }
        }
    }

    private func runIncrementalBackgroundSync() async {
        do {
            let report = try await cacheRecoveryCoordinator.syncIncremental()
            guard isSignedIn else { return }
            recoveryReport = report
            lastIncrementalSyncAt = Date()
            await guideViewModel.loadGuide(ensureSchedule: false)
            await settingsViewModel.load(preserveFeedback: true)
            playbackController.updateSponsorSettings(guideViewModel.settings)
            await refreshTopShelfCache()
        } catch {
            // Keep cached guide usable if incremental background sync encounters transient network errors.
        }
    }

    private func startGuideAutoRefreshWorker() {
        guideAutoRefreshTask?.cancel()
        guideAutoRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { break }
                guard let self, self.isSignedIn else { break }
                let now = Date()
                let needsIncrementalSync = self.lastIncrementalSyncAt == nil
                    || now.timeIntervalSince(self.lastIncrementalSyncAt ?? .distantPast) >= 1_800.0
                if needsIncrementalSync {
                    await self.runIncrementalBackgroundSync()
                } else {
                    let refreshed = await self.guideViewModel.refreshRollingScheduleIfNeeded(force: false)
                    if refreshed {
                        await self.refreshTopShelfCache()
                    }
                }
            }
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
        playbackLoadGeneration &+= 1
        tuningActionGeneration &+= 1
        deviceSignInTask?.cancel()
        deviceSignInTask = nil
        guideAutoRefreshTask?.cancel()
        guideAutoRefreshTask = nil
        activeTuningTask?.cancel()
        activeTuningTask = nil
        telemetryWorkerTask?.cancel()
        telemetryWorkerTask = nil
        pendingTelemetryUpdate = nil
        channelBannerTask?.cancel()
        channelBannerTask = nil

        playbackController.stop()
        try? topShelfBridge.clearSnapshot()
        try? await authService.signOut()
        guideViewModel.resetForSignOut()
        try? await store.purgeAllAccountData()

        isSignedIn = false
        accountEmail = nil
        activeDeviceCode = nil
        devicePollStatus = nil
        recoveryReport = nil
        lastIncrementalSyncAt = nil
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
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        activeTuningTask?.cancel()
        activeTuningTask = nil
        let wasAlreadyPlaying = (playbackController.activeVideoId == slot.video.videoId)
            && playbackController.playbackError == nil
        await guideViewModel.swapAndPlaySlot(slot)
        guard tuningActionGeneration == generation, isSignedIn else { return }
        guideViewModel.isFullScreen = true
        selectedTab = .fullScreen
        isQuickActionBarVisible = false
        isMiniGuideVisible = false
        flashChannelBanner(for: theme)
        if !wasAlreadyPlaying || playbackController.activeVideoId != guideViewModel.activeSlot?.video.videoId {
            await loadActiveSlotIntoPlayer()
        }
        guard tuningActionGeneration == generation, isSignedIn else { return }
        await refreshTopShelfCache()
    }

    public func tuneChannelAndEnterFullScreen(_ theme: Theme) async {
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        activeTuningTask?.cancel()
        activeTuningTask = nil
        await performTuneChannelAndEnterFullScreen(theme, expectedGeneration: generation)
    }

    private func performTuneChannelAndEnterFullScreen(_ theme: Theme, expectedGeneration: UInt64) async {
        await guideViewModel.selectTheme(theme.themeId)
        guard tuningActionGeneration == expectedGeneration, isSignedIn else { return }
        guideViewModel.isFullScreen = true
        selectedTab = .fullScreen
        isQuickActionBarVisible = false
        isMiniGuideVisible = false
        flashChannelBanner(for: theme)
        await loadActiveSlotIntoPlayer()
        guard tuningActionGeneration == expectedGeneration, isSignedIn else { return }
        await refreshTopShelfCache()
    }

    public func enterFullScreenFromTab() async {
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        activeTuningTask?.cancel()
        activeTuningTask = nil
        await performEnterFullScreenFromTab(expectedGeneration: generation)
    }

    private func performEnterFullScreenFromTab(expectedGeneration: UInt64) async {
        if guideViewModel.activeSlot == nil, let firstTheme = guideViewModel.themes.first {
            await guideViewModel.selectTheme(firstTheme.themeId)
        }
        guard tuningActionGeneration == expectedGeneration, isSignedIn else { return }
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
        playbackLoadGeneration &+= 1
        tuningActionGeneration &+= 1
        activeTuningTask?.cancel()
        activeTuningTask = nil
        playbackController.stop()
        guideViewModel.isFullScreen = false
        isQuickActionBarVisible = false
        isMiniGuideVisible = false
        selectedTab = .liveGuide
    }

    public func loadActiveSlotIntoPlayer() async {
        playbackLoadGeneration &+= 1
        let generation = playbackLoadGeneration

        guard let activeSlot = guideViewModel.activeSlot else {
            playbackController.stop()
            return
        }

        // Kick off prioritized, cancellable SponsorBlock download immediately IN PARALLEL
        // with InnerTube stream resolution & playback startup (never serialized after loadSlot/heartbeat).
        guideViewModel.ensureSponsorSegmentsForActivePlayback()

        let startSec = max(0, guideViewModel.requestedStartSeconds)
        await playbackController.loadSlot(
            videoId: activeSlot.video.videoId,
            startSeconds: startSec,
            jumpToLiveEdgeIfLive: guideViewModel.preferLiveEdgeOnStart,
            segments: guideViewModel.activeSlot?.video.videoId == activeSlot.video.videoId
                ? (guideViewModel.activeSlot?.segments ?? activeSlot.segments)
                : activeSlot.segments,
            settings: guideViewModel.settings,
            audioMode: guideViewModel.activeAudioMode
        )

        // If segments finished downloading while `loadSlot` was resolving, ensure the freshly attached
        // `SponsorBlockAVCoordinator` has the latest segments without touching any newer channel surf.
        guard generation == playbackLoadGeneration,
              let currentActive = guideViewModel.activeSlot,
              currentActive.video.videoId == activeSlot.video.videoId,
              playbackController.activeVideoId == activeSlot.video.videoId
        else {
            return
        }
        if !currentActive.segments.isEmpty {
            playbackController.updateSponsorSegments(currentActive.segments)
        }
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
            enqueueSerializedTuningAction { [weak self] generation in
                guard let self else { return }
                await self.guideViewModel.surfChannel(delta: delta)
                guard self.tuningActionGeneration == generation, self.isSignedIn else { return }
                if let theme = self.guideViewModel.activeTheme {
                    self.flashChannelBanner(for: theme)
                }
                await self.loadActiveSlotIntoPlayer()
                guard self.tuningActionGeneration == generation else { return }
                await self.refreshTopShelfCache()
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
            enqueueSerializedTuningAction { [weak self] generation in
                guard let self else { return }
                await self.skipCurrentVideoAndAdvance(expectedGeneration: generation)
            }

        case .confirmSponsorSkip:
            _ = playbackController.confirmPromptedSponsorSkip()

        case .undoSponsorSkip:
            _ = playbackController.undoLastSponsorSkip()

        case .exitFullScreen:
            exitFullScreen()

        case .openFullScreen:
            enqueueSerializedTuningAction { [weak self] generation in
                guard let self else { return }
                await self.performEnterFullScreenFromTab(expectedGeneration: generation)
            }

        case .none:
            break
        }
    }

    private func enqueueSerializedTuningAction(
        _ operation: @escaping @MainActor (UInt64) async -> Void
    ) {
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        activeTuningTask?.cancel()
        activeTuningTask = Task { @MainActor in
            await operation(generation)
        }
    }

    // MARK: - Mid-Stream Curation, Audio & Sync Actions

    public func skipCurrentVideoAndAdvance() async {
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        await skipCurrentVideoAndAdvance(expectedGeneration: generation)
    }

    private func skipCurrentVideoAndAdvance(expectedGeneration: UInt64) async {
        await guideViewModel.skipCurrentVideo()
        guard tuningActionGeneration == expectedGeneration, isSignedIn else { return }
        await loadActiveSlotIntoPlayer()
        guard tuningActionGeneration == expectedGeneration else { return }
        await refreshTopShelfCache()
    }

    public func hideCurrentCreatorFromThemeAndAdvance() async {
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        await guideViewModel.hideCurrentCreatorFromTheme()
        guard tuningActionGeneration == generation, isSignedIn else { return }
        isQuickActionBarVisible = false
        await loadActiveSlotIntoPlayer()
        guard tuningActionGeneration == generation else { return }
        await refreshTopShelfCache()
        Task { _ = try? await cloudSyncService.pushLocalChanges() }
    }

    public func blockCurrentChannelGloballyAndAdvance() async {
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        await guideViewModel.blockCurrentChannelGlobally()
        guard tuningActionGeneration == generation, isSignedIn else { return }
        isQuickActionBarVisible = false
        await loadActiveSlotIntoPlayer()
        guard tuningActionGeneration == generation else { return }
        await refreshTopShelfCache()
        Task { _ = try? await cloudSyncService.pushLocalChanges() }
    }

    public func undoLastCurationAndReload() async {
        guideViewModel.clearExpiredUndoAction()
        guard guideViewModel.activeUndoAction != nil else { return }
        tuningActionGeneration &+= 1
        let generation = tuningActionGeneration
        let beforeVideoId = guideViewModel.activeSlot?.video.videoId
        await guideViewModel.undoLastCurationAction()
        guard tuningActionGeneration == generation, isSignedIn else { return }
        if guideViewModel.activeSlot?.video.videoId != beforeVideoId {
            await loadActiveSlotIntoPlayer()
        }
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
        playbackController.updateSponsorSettings(guideViewModel.settings)
        guideViewModel.ensureSponsorSegmentsForActivePlayback()
        await refreshTopShelfCache()
    }

    public func triggerManualCacheRecovery() async {
        do {
            let report = try await cacheRecoveryCoordinator.recoverIfNeeded(forceFullSync: true)
            recoveryReport = report
            lastIncrementalSyncAt = Date()
        } catch {
            settingsViewModel.errorMessage = error.localizedDescription
        }
        await guideViewModel.loadGuide(ensureSchedule: true)
        await settingsViewModel.load(preserveFeedback: true)
        playbackController.updateSponsorSettings(guideViewModel.settings)
        guideViewModel.ensureSponsorSegmentsForActivePlayback()
        await refreshTopShelfCache()
    }

    public func refreshGuideAndTopShelf() async {
        if guideViewModel.themes.isEmpty || guideViewModel.slotsByTheme.isEmpty {
            await triggerManualCacheRecovery()
            return
        }
        do {
            let report = try await cacheRecoveryCoordinator.syncIncremental()
            recoveryReport = report
            lastIncrementalSyncAt = Date()
        } catch {
            guideViewModel.errorMessage = error.localizedDescription
        }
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
        guideViewModel.onActiveSponsorSegmentsUpdated = { [weak self] videoId, segments in
            guard let self, self.playbackController.activeVideoId == videoId else { return }
            self.playbackController.updateSponsorSegments(segments)
        }

        playbackController.onTelemetryUpdate = { [weak self] telemetry in
            guard let self else { return }
            self.enqueueTelemetryUpdate(telemetry, loadGen: self.playbackLoadGeneration)
        }

        playbackController.onSponsorSkip = { [weak self] event in
            guard let self else { return }
            Task { await self.guideViewModel.recordSponsorSkip(event) }
        }

        playbackController.onVideoEnded = { [weak self] in
            guard let self else { return }
            let endedPlayerVideoId = self.playbackController.activeVideoId
            let endedLoadGeneration = self.playbackLoadGeneration
            let expectedRequestId = self.guideViewModel.playbackRequestId
            Task { @MainActor [weak self] in
                guard let self, self.playbackLoadGeneration == endedLoadGeneration else { return }
                // Wait for any in-flight telemetry tick to finish so early end-screen skip and
                // native AVPlayerItemDidPlayToEndTime never race into a double-advance.
                await self.telemetryWorkerTask?.value
                guard self.playbackLoadGeneration == endedLoadGeneration else { return }

                // Guard against double-advance if early end-screen skip already advanced `activeSlot`.
                if let currentActiveId = self.guideViewModel.activeSlot?.video.videoId,
                   endedPlayerVideoId != nil,
                   currentActiveId != endedPlayerVideoId {
                    await self.loadActiveSlotIntoPlayer()
                    await self.refreshTopShelfCache()
                    return
                }
                let beforeVideoId = self.guideViewModel.activeSlot?.video.videoId
                let beforeRequestId = self.guideViewModel.playbackRequestId
                await self.guideViewModel.handleVideoEnded(
                    expectedVideoId: endedPlayerVideoId,
                    expectedPlaybackRequestId: expectedRequestId
                )
                guard self.playbackLoadGeneration == endedLoadGeneration else { return }
                let afterVideoId = self.guideViewModel.activeSlot?.video.videoId
                let afterRequestId = self.guideViewModel.playbackRequestId
                guard afterVideoId != beforeVideoId || afterRequestId != beforeRequestId else {
                    return
                }
                await self.loadActiveSlotIntoPlayer()
                await self.refreshTopShelfCache()
            }
        }

        playbackController.onUnplayableVideo = { [weak self] videoId in
            guard let self else { return }
            let expectedLoadGen = self.playbackLoadGeneration
            let previousVideoId = self.guideViewModel.activeSlot?.video.videoId
            Task { @MainActor [weak self] in
                guard let self, self.playbackLoadGeneration == expectedLoadGen else { return }
                await self.guideViewModel.handleUnplayableVideo(videoId: videoId)
                guard self.playbackLoadGeneration == expectedLoadGen else { return }
                let nextVideoId = self.guideViewModel.activeSlot?.video.videoId
                guard let nextVideoId, nextVideoId != previousVideoId else { return }
                await self.loadActiveSlotIntoPlayer()
                await self.refreshTopShelfCache()
            }
        }

        settingsViewModel.onDidSaveSettings = { [weak self] in
            guard let self else { return }
            self.guideViewModel.applyUpdatedSettings(self.settingsViewModel.settings)
            await self.guideViewModel.loadGuide(ensureSchedule: false)
            self.playbackController.updateSponsorSettings(self.guideViewModel.settings)
            self.playbackController.setAudioMode(self.guideViewModel.activeAudioMode)
            self.guideViewModel.ensureSponsorSegmentsForActivePlayback()
        }

        settingsViewModel.onDidApplyToLiveGuide = { [weak self] in
            guard let self else { return }
            await self.guideViewModel.loadGuide(ensureSchedule: false)
            self.playbackController.updateSponsorSettings(self.guideViewModel.settings)
            self.guideViewModel.ensureSponsorSegmentsForActivePlayback()
            await self.refreshTopShelfCache()
        }
    }

    private func enqueueTelemetryUpdate(_ telemetry: PlayerTelemetry, loadGen: UInt64) {
        pendingTelemetryUpdate = (telemetry, loadGen)
        guard telemetryWorkerTask == nil else { return }
        telemetryWorkerTask = Task { @MainActor [weak self] in
            defer { self?.telemetryWorkerTask = nil }
            while let self, !Task.isCancelled, let item = self.pendingTelemetryUpdate {
                self.pendingTelemetryUpdate = nil
                guard self.playbackLoadGeneration == item.loadGen else { continue }
                let didEarlyAdvance = await self.guideViewModel.handleTelemetry(item.telemetry)
                if didEarlyAdvance,
                   self.playbackLoadGeneration == item.loadGen,
                   let nextActiveId = self.guideViewModel.activeSlot?.video.videoId,
                   self.playbackController.activeVideoId != nextActiveId {
                    await self.loadActiveSlotIntoPlayer()
                    await self.refreshTopShelfCache()
                }
            }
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
}
