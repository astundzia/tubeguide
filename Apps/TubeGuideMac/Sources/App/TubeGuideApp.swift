import AppKit
import SwiftUI
import TubeGuideDomain
import TubeGuideMacGuideGrid
import TubeGuideMacHoverHUD
import TubeGuideMacThemesSettings
import TubeGuideMacWebPlayer
import TubeGuideSharedUI

@MainActor
final class TubeGuideAppDelegate: NSObject, NSApplicationDelegate {
    var onShouldTerminate: (@MainActor () async -> Void)?
    private var isTerminating = false
    private var didReplyToTermination = false
    private var terminationFlushTask: Task<Void, Never>?
    private var terminationTimeoutTask: Task<Void, Never>?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        guard let onShouldTerminate else { return .terminateNow }
        isTerminating = true
        didReplyToTermination = false

        terminationFlushTask = Task { @MainActor [weak self] in
            await onShouldTerminate()
            self?.finishTermination(sender)
        }
        terminationTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            self?.finishTermination(sender)
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication) {
        guard !didReplyToTermination else { return }
        didReplyToTermination = true
        terminationFlushTask?.cancel()
        terminationFlushTask = nil
        terminationTimeoutTask?.cancel()
        terminationTimeoutTask = nil
        sender.reply(toApplicationShouldTerminate: true)
    }
}

@main
struct TubeGuideMacApp: App {
    @NSApplicationDelegateAdaptor(TubeGuideAppDelegate.self) private var appDelegate
    private let container = AppContainer()

    var body: some Scene {
        Window("TubeGuide", id: "main") {
            TubeGuideRootView(container: container, appDelegate: appDelegate)
                .preferredColorScheme(.dark)
                .frame(
                    minWidth: BroadcastTheme.minWindowWidth,
                    idealWidth: BroadcastTheme.defaultWindowWidth,
                    minHeight: BroadcastTheme.minWindowHeight,
                    idealHeight: BroadcastTheme.defaultWindowHeight
                )
        }
        .defaultSize(
            width: BroadcastTheme.defaultWindowWidth,
            height: BroadcastTheme.defaultWindowHeight
        )
    }
}

struct TubeGuideRootView: View {
    let container: AppContainer
    let appDelegate: TubeGuideAppDelegate

    var body: some View {
        @Bindable var bindableContainer = container

        VStack(spacing: 0) {
            if let warning = container.databaseErrorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(BroadcastTheme.premiumGold)
                    Text(warning)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    if !container.isUsingEphemeralFallbackDB {
                        Button("Dismiss") {
                            container.databaseErrorMessage = nil
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(BroadcastTheme.liveRed.opacity(0.22))
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(BroadcastTheme.liveRed.opacity(0.6))
                        .frame(height: 1)
                }
            }

            ZStack {
                if container.startupAuthStep != .ready {
                    GoogleStartupLoginView(container: container)
                } else if container.guideViewModel.isFullScreen {
                    FullScreenPlayerView(
                        guideViewModel: container.guideViewModel,
                        controller: container.hoverHUDController,
                        onTogglePlayPause: {
                            container.playerDispatcher.send(.togglePlay)
                        },
                        onSetVolume: { volume in
                            container.setPlayerVolume(volume)
                        },
                        onToggleMute: {
                            container.togglePlayerMute()
                        },
                        onSeek: { seconds in
                            container.playerDispatcher.send(.seek(seconds))
                        },
                        onSkipVideo: {
                            Task {
                                await container.guideViewModel.skipCurrentVideo()
                                if container.guideViewModel.errorMessage == nil {
                                    container.markLocalScheduleMutationAndPublishSnapshot()
                                }
                            }
                        },
                        onSkipVideoWithScope: { scope in
                            Task {
                                await container.guideViewModel.skipCurrentVideo(scope: scope)
                                if container.guideViewModel.errorMessage == nil {
                                    if scope == .showLessFromChannel {
                                        await container.settingsViewModel.load(preserveFeedback: true)
                                    }
                                    container.markLocalScheduleMutationAndPublishSnapshot()
                                }
                            }
                        },
                        onDismissVideo: {
                            Task {
                                await container.guideViewModel.dismissCurrentVideo()
                                if container.guideViewModel.errorMessage == nil {
                                    container.markLocalScheduleMutationAndPublishSnapshot()
                                }
                            }
                        },
                        onHideCreatorFromTheme: {
                            Task {
                                await container.guideViewModel.hideCurrentCreatorFromTheme()
                                if container.guideViewModel.errorMessage == nil {
                                    container.markLocalScheduleMutationAndPublishSnapshot()
                                }
                            }
                        },
                        onBlockChannelGlobally: {
                            Task {
                                await container.guideViewModel.blockCurrentChannelGlobally()
                                if container.guideViewModel.errorMessage == nil {
                                    container.markLocalScheduleMutationAndPublishSnapshot()
                                }
                            }
                        },
                        onCycleAudioNorm: {
                            Task {
                                await container.cycleAudioNormalizationMode()
                            }
                        },
                        onCycleSpeechEnhancement: {
                            Task {
                                await container.cycleSpeechEnhancementMode()
                            }
                        },
                        onToggleCaptions: {
                            container.toggleCaptions()
                        },
                        onToggleSubscribe: {
                            Task {
                                await container.toggleCurrentChannelSubscription()
                            }
                        },
                        onRateVideo: { rating in
                            container.rateCurrentVideo(rating)
                        },
                        onRestartFromBeginning: {
                            container.handleRestartCurrentVideoFromBeginning()
                        },
                        onMarkAsWatched: {
                            Task {
                                await container.markCurrentVideoAsWatchedAndSync()
                            }
                        },
                        onToggleRecordWatchHistory: {
                            Task {
                                await container.toggleRecordWatchHistory()
                            }
                        },
                        onToggleFullScreen: {
                            container.setFullScreen(false)
                        },
                        onConfirmSponsorSkip: { _ in
                            if let decision = container.playerDispatcher.confirmPromptedSponsorSkip() {
                                container.guideViewModel.pendingSponsorPrompt = nil
                                container.handleSponsorDecision(decision)
                            }
                        },
                        onSelectTheme: { theme in
                            Task {
                                await container.guideViewModel.selectTheme(theme.themeId)
                                container.hoverHUDController.showChannelSurfBanner(for: theme)
                            }
                        },
                        onUndoCurationAction: {
                            Task {
                                await container.guideViewModel.undoLastCurationAction()
                                if container.guideViewModel.errorMessage == nil {
                                    await container.settingsViewModel.load(preserveFeedback: true)
                                    container.markLocalScheduleMutationAndPublishSnapshot()
                                }
                            }
                        },
                        playerSurface: {
                            embeddedWebPlayer
                        }
                    )
                } else {
                    MainWindowChromeView(
                        guideViewModel: container.guideViewModel,
                        selectedDestination: $bindableContainer.selectedDestination,
                        isPremiumSignedIn: container.isPremiumSignedIn,
                        accountEmail: container.accountEmail,
                        syncStatus: container.syncStatus,
                        syncActivitySubtitle: container.syncActivityTracker.footerSubtitle,
                        onToggleFullScreen: {
                            container.setFullScreen(true)
                        },
                        onRebuildGuide: {
                            Task { await container.handleRebuildGuideAction() }
                        },
                        onRegenerateGuide: {
                            Task { await container.handleRegenerateGuideAction() }
                        },
                        onToggleRecordWatchHistory: {
                            Task { await container.toggleRecordWatchHistory() }
                        },
                        onSelectSearchSlot: { slot in
                            container.selectedDestination = .liveGuide
                            Task { await container.guideViewModel.selectSlot(slot) }
                        },
                        onSelectActiveTheme: { theme in
                            container.selectedDestination = .liveGuide
                            Task { await container.guideViewModel.selectTheme(theme.themeId) }
                        },
                        onAccountBadgeTap: {
                            container.selectedDestination = .settings
                            container.settingsViewModel.selectedTab = .accountSync
                        },
                        onSyncStatusTap: {
                            container.isPresentingSyncActivity = true
                        },
                        liveGuide: {
                            LiveGuideSplitDeckView(
                                guideViewModel: container.guideViewModel,
                                onSeek: { seconds in
                                    container.playerDispatcher.send(.seek(seconds))
                                },
                                onToggleAudioNormalization: {
                                    Task {
                                        await container.cycleAudioNormalizationMode()
                                    }
                                },
                                onMarkCurrentAsWatched: {
                                    Task {
                                        await container.markCurrentVideoAsWatchedAndSync()
                                    }
                                },
                                onSlotAction: { action, slot in
                                    container.handleSlotContextAction(action, slot: slot)
                                },
                                onRegenerateChannel: { theme in
                                    Task { await container.handleRegenerateGuideAction(themeId: theme.themeId) }
                                },
                                onOpenSetup: {
                                    if container.isOAuthSignedIn {
                                        Task {
                                            do {
                                                try await container.syncSubscriptionsAndBuildGuide()
                                            } catch {
                                                container.selectedDestination = .settings
                                                container.settingsViewModel.selectedTab = .accountSync
                                                container.settingsViewModel.errorMessage = error.localizedDescription
                                            }
                                        }
                                    } else {
                                        container.selectedDestination = .settings
                                        container.settingsViewModel.selectedTab = .accountSync
                                    }
                                },
                                playerSurface: {
                                    splitDeckPlayerWithOverlay
                                }
                            )
                        },
                        themes: {
                            ThemesAndChannelsView(
                                viewModel: container.themeEditorViewModel,
                                onSuggestThemes: {
                                    container.presentRecommendedThemes()
                                },
                                isGeminiRoutingActive: container.isGeminiRoutingConfiguredAndEnabled,
                                onOpenGeminiSettings: {
                                    container.selectedDestination = .settings
                                    container.settingsViewModel.selectedTab = .curation
                                },
                                onFetchChannelTagsNow: { themeId in
                                    try await container.syncChannelTagsNow(forThemeId: themeId)
                                },
                                onRerouteThemeWithGemini: { themeId in
                                    try await container.rerouteWithGeminiNow(themeId: themeId, bypassCache: true)
                                },
                                isWatchLaterHiddenInGuide: !container.guideViewModel.themes.contains {
                                    $0.themeId == SpecialThemeIDs.watchLater
                                }
                            )
                        },
                        stats: {
                            SponsorBlockStatsView(viewModel: container.sponsorBlockStatsViewModel)
                        },
                        history: {
                            WatchHistoryView(
                                viewModel: container.watchHistoryViewModel,
                                isRecordingWatchHistory: container.guideViewModel.settings.recordWatchHistory,
                                onToggleRecordWatchHistory: {
                                    Task { await container.toggleRecordWatchHistory() }
                                },
                                onSuggestThemes: {
                                    container.presentRecommendedThemes()
                                }
                            )
                        },
                        settings: {
                            SettingsRootView(
                                viewModel: container.settingsViewModel,
                                sessionStore: container.sessionStore,
                                historySyncService: container.historySyncService,
                                accountContext: container.makeSettingsAccountContext()
                            )
                        },
                        airPlayBadge: {
                            AirPlayRoutePickerView()
                                .frame(width: 22, height: 18)
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            let capturedContainer = container
            appDelegate.onShouldTerminate = { [weak capturedContainer] in
                await capturedContainer?.shutdownAndFlushForTermination()
            }
            container.startBootstrapIfNeeded()
            container.ensureActiveOnAppear()
        }
        .onDisappear {
            container.handleMainWindowDisappear()
        }
        .onChange(of: container.guideViewModel.isFullScreen) { _, isFullScreen in
            container.hoverHUDController.dismissAllMenus()
            container.hoverHUDController.resetPointerLocation()
            if !isFullScreen {
                container.guideViewModel.isMiniGuideVisible = false
            }
            container.syncNativeWindowFullScreen(to: isFullScreen)
            container.syncNativeAudioEngineState()
        }
        .onChange(of: container.selectedDestination) { oldDest, newDest in
            if oldDest == .liveGuide && newDest != .liveGuide {
                container.preserveLivePlaybackTimestampIfActive()
                Task { await container.guideViewModel.persistCurrentPlaybackCheckpoint(force: true) }
            }
            if newDest == .settings && container.settingsViewModel.selectedTab == .playbackAudio {
                container.macAudioEngineSnapshot = container.macAudioEngine.snapshot
            }
            container.syncNativeAudioEngineState()
        }
        .onChange(of: container.settingsViewModel.selectedTab) { _, newTab in
            if container.selectedDestination == .settings && newTab == .playbackAudio {
                container.macAudioEngineSnapshot = container.macAudioEngine.snapshot
            }
        }
        .onChange(of: container.startupAuthStep) { _, newStep in
            if newStep == .ready {
                Task { _ = await container.guideViewModel.restoreLastPlaybackSessionIfNeeded() }
            }
            container.syncNativeAudioEngineState()
        }
        .onChange(of: container.guideViewModel.activeSlot?.video.videoId) { _, _ in
            container.handleActiveVideoChanged()
        }
        .onChange(of: container.guideViewModel.playbackRequestId) { _, _ in
            container.hasUndoableSponsorSkip = false
        }
        .onChange(of: container.guideViewModel.activeThemeId) { oldThemeId, newThemeId in
            if let newThemeId, newThemeId != oldThemeId,
               let activeTheme = container.guideViewModel.activeTheme {
                container.hoverHUDController.showChannelSurfBanner(for: activeTheme)
            }
            container.syncNativeAudioEngineState()
        }
        .onChange(of: container.guideViewModel.activeAudioMode) { _, _ in
            container.syncNativeAudioEngineState()
        }
        .onChange(of: container.guideViewModel.activeSpeechEnhancementMode) { _, _ in
            container.syncNativeAudioEngineState()
        }
        .sheet(isPresented: $bindableContainer.isPresentingRecommendedThemes) {
            RecommendedThemesSheetView(
                viewModel: container.recommendedThemesViewModel,
                autoAnalyzeOnAppear: false
            )
        }
        .sheet(isPresented: $bindableContainer.isPresentingSyncActivity) {
            SyncActivitySheetView(
                tracker: container.syncActivityTracker,
                cachedVideoCount: container.settingsViewModel.cachedVideoCount,
                cachedChannelCount: container.settingsViewModel.cachedChannelCount,
                quotaStatus: container.settingsViewModel.quotaStatus,
                cloudSyncStatus: container.syncStatus,
                cloudBackendName: container.cloudSyncBackendName,
                isOAuthSignedIn: container.isOAuthSignedIn,
                onRunGuideSync: {
                    Task {
                        if container.isOAuthSignedIn {
                            _ = try? await container.syncSubscriptionsAndBuildGuide(forceSubscriptionSync: false)
                        } else {
                            await container.handleRebuildGuideAction()
                        }
                    }
                },
                onRegenerateGuide: {
                    Task {
                        await container.handleRegenerateGuideAction()
                    }
                },
                onRunICloudSync: {
                    Task { _ = try? await container.runICloudSyncNow() }
                },
                onOpenAccountSettings: {
                    container.selectedDestination = .settings
                    container.settingsViewModel.selectedTab = .accountSync
                }
            )
        }
    }

    private var splitDeckPlayerWithOverlay: some View {
        ZStack {
            embeddedWebPlayer

            if container.guideViewModel.activeSlot != nil {
                PlayerHoverHUDOverlay(
                    guideViewModel: container.guideViewModel,
                    controller: container.hoverHUDController,
                    tracksPointerHover: true,
                    onTogglePlayPause: {
                        container.playerDispatcher.send(.togglePlay)
                    },
                    onSetVolume: { volume in
                        container.setPlayerVolume(volume)
                    },
                    onToggleMute: {
                        container.togglePlayerMute()
                    },
                    onSkipVideo: {
                        Task {
                            await container.guideViewModel.skipCurrentVideo()
                            if container.guideViewModel.errorMessage == nil {
                                container.markLocalScheduleMutationAndPublishSnapshot()
                            }
                        }
                    },
                    onSkipVideoWithScope: { scope in
                        Task {
                            await container.guideViewModel.skipCurrentVideo(scope: scope)
                            if container.guideViewModel.errorMessage == nil {
                                if scope == .showLessFromChannel {
                                    await container.settingsViewModel.load(preserveFeedback: true)
                                }
                                container.markLocalScheduleMutationAndPublishSnapshot()
                            }
                        }
                    },
                    onDismissVideo: {
                        Task {
                            await container.guideViewModel.dismissCurrentVideo()
                            if container.guideViewModel.errorMessage == nil {
                                container.markLocalScheduleMutationAndPublishSnapshot()
                            }
                        }
                    },
                    onHideCreatorFromTheme: {
                        Task {
                            await container.guideViewModel.hideCurrentCreatorFromTheme()
                            if container.guideViewModel.errorMessage == nil {
                                container.markLocalScheduleMutationAndPublishSnapshot()
                            }
                        }
                    },
                    onBlockChannelGlobally: {
                        Task {
                            await container.guideViewModel.blockCurrentChannelGlobally()
                            if container.guideViewModel.errorMessage == nil {
                                container.markLocalScheduleMutationAndPublishSnapshot()
                            }
                        }
                    },
                    onCycleAudioNorm: {
                        Task {
                            await container.cycleAudioNormalizationMode()
                        }
                    },
                    onCycleSpeechEnhancement: {
                        Task {
                            await container.cycleSpeechEnhancementMode()
                        }
                    },
                    onToggleCaptions: {
                        container.toggleCaptions()
                    },
                    onToggleSubscribe: {
                        Task {
                            await container.toggleCurrentChannelSubscription()
                        }
                    },
                    onRateVideo: { rating in
                        container.rateCurrentVideo(rating)
                    },
                    onRestartFromBeginning: {
                        container.handleRestartCurrentVideoFromBeginning()
                    },
                    onMarkAsWatched: {
                        Task {
                            await container.markCurrentVideoAsWatchedAndSync()
                        }
                    },
                    onToggleRecordWatchHistory: {
                        Task {
                            await container.toggleRecordWatchHistory()
                        }
                    },
                    onToggleFullScreen: {
                        container.setFullScreen(true)
                    },
                    onConfirmSponsorSkip: { _ in
                        if let decision = container.playerDispatcher.confirmPromptedSponsorSkip() {
                            container.guideViewModel.pendingSponsorPrompt = nil
                            container.handleSponsorDecision(decision)
                        }
                    }
                )
            }
        }
        .overlay(alignment: .topLeading) {
            if container.hoverHUDController.isChannelBannerVisible,
               let bannerTheme = container.hoverHUDController.channelBannerTheme {
                let matchingSlot = (container.guideViewModel.activeSlot?.slot.themeId == bannerTheme.themeId)
                    ? container.guideViewModel.activeSlot
                    : nil
                ChannelTuneBannerView(
                    theme: bannerTheme,
                    videoTitle: matchingSlot?.video.title,
                    channelTitle: matchingSlot?.channel.title,
                    style: .splitDeck
                )
                .padding(.top, container.hoverHUDController.isHUDVisible ? 52 : 14)
                .padding(.leading, 14)
                .allowsHitTesting(false)
                .transition(.scale(scale: 0.90, anchor: .topLeading).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: container.hoverHUDController.isChannelBannerVisible)
        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: container.hoverHUDController.channelBannerTheme?.themeId)
        .overlay(alignment: .bottom) {
            if let undoAction = container.guideViewModel.activeUndoAction {
                UndoToastBanner(
                    action: undoAction,
                    onUndo: {
                        Task {
                            await container.guideViewModel.undoLastCurationAction()
                            if container.guideViewModel.errorMessage == nil {
                                await container.settingsViewModel.load(preserveFeedback: true)
                                container.markLocalScheduleMutationAndPublishSnapshot()
                            }
                        }
                    },
                    onDismiss: {
                        container.guideViewModel.activeUndoAction = nil
                    },
                    onExpired: {
                        container.guideViewModel.clearExpiredUndoAction()
                    }
                )
                .padding(.bottom, container.hoverHUDController.isHUDVisible ? 86 : 12)
            }
        }
    }

    private func effectiveStartSeconds(for activeSlot: EnrichedEPGSlot) -> Double {
        let videoId = activeSlot.video.videoId
        if container.guideViewModel.isRestartPending(for: videoId) {
            return 0
        }
        if let live = container.guideViewModel.nonObservingLivePlaybackTimeSec(for: videoId) {
            return live
        }
        let requested = container.guideViewModel.requestedStartSeconds
        if requested.isFinite && requested > 0 {
            return requested
        }
        if let saved = container.guideViewModel.startedProgressByVideoId[videoId],
           saved.isFinite,
           saved > 0 {
            return saved
        }
        return 0
    }

    @ViewBuilder
    private var embeddedWebPlayer: some View {
        if let activeSlot = container.guideViewModel.activeSlot {
            YouTubeWebPlayerView(
                videoId: activeSlot.video.videoId,
                startSeconds: effectiveStartSeconds(for: activeSlot),
                playbackRequestId: container.guideViewModel.playbackRequestId,
                jumpToLiveEdgeIfLive: container.guideViewModel.preferLiveEdgeOnStart,
                quality: container.guideViewModel.settings.defaultQuality,
                audioMode: container.guideViewModel.activeAudioMode,
                useNativeCoreAudioDSP: true,
                isNativeAudioEngineActive: container.isNativeAudioEngineActive,
                volume: container.guideViewModel.playerVolume,
                isMuted: container.guideViewModel.isPlayerMuted,
                sponsorSegments: activeSlot.segments,
                curationSettings: container.guideViewModel.settings,
                dispatcher: container.playerDispatcher,
                persistentHost: container.persistentWebPlayerHost,
                sessionStore: container.sessionStore,
                audioDSPProvider: container.audioDSPProvider,
                onTelemetry: { telemetry in
                    Task { await container.handlePlayerTelemetry(telemetry) }
                },
                onSponsorDecision: { decision in
                    container.handleSponsorDecision(decision)
                },
                onVideoEnded: {
                    let endedVideoId = container.guideViewModel.activeSlot?.video.videoId
                    let endedRequestId = container.guideViewModel.playbackRequestId
                    if let endedVideoId {
                        container.commitHarvestedRelatedVideosIfReady(for: endedVideoId)
                    }
                    Task {
                        await container.guideViewModel.handleVideoEnded(
                            expectedVideoId: endedVideoId,
                            expectedPlaybackRequestId: endedRequestId
                        )
                    }
                },
                onError: { message in
                    container.guideViewModel.errorMessage = "Playback error: \(message)"
                },
                onSubscriptionResult: { channelId, subscribed, ok, message in
                    container.handleSubscriptionBridgeResult(
                        channelId: channelId,
                        subscribed: subscribed,
                        ok: ok,
                        message: message
                    )
                },
                onRatingResult: { videoId, rating, ok, message in
                    container.handleVideoRatingBridgeResult(
                        videoId: videoId,
                        rating: rating,
                        ok: ok,
                        message: message
                    )
                },
                onRelatedVideos: { sourceVideoId, items in
                    container.handleRelatedVideosHarvested(
                        sourceVideoId: sourceVideoId,
                        items: items
                    )
                }
            )
        } else {
            let hasAnyScheduledSlots = container.guideViewModel.slotsByTheme.values.contains { !$0.isEmpty }
            ZStack {
                Color.black
                VStack(spacing: 10) {
                    Image(systemName: hasAnyScheduledSlots ? "play.tv" : "tv")
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(hasAnyScheduledSlots ? BroadcastTheme.accentBlue : BroadcastTheme.textMuted)
                    Text(hasAnyScheduledSlots ? "Select a Channel to Tune In" : "Ready to Populate Your Live Guide")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Text(hasAnyScheduledSlots
                         ? "Untuned channels scroll past without marking videos watched. Click any channel or program below to start watching."
                         : "Sign in with Google OAuth to sync your subscriptions and cache videos locally into your starter channels.")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)

                    HStack(spacing: 10) {
                        if !hasAnyScheduledSlots {
                            Button(container.isOAuthSignedIn ? "Sync Subscriptions & Build Guide" : "Sign In with Google") {
                                if container.isOAuthSignedIn {
                                    Task {
                                        do {
                                            try await container.syncSubscriptionsAndBuildGuide(forceSubscriptionSync: false)
                                        } catch {
                                            container.selectedDestination = .settings
                                            container.settingsViewModel.selectedTab = .accountSync
                                            container.settingsViewModel.errorMessage = error.localizedDescription
                                        }
                                    }
                                } else {
                                    container.selectedDestination = .settings
                                    container.settingsViewModel.selectedTab = .accountSync
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BroadcastTheme.accentBlue)
                        }

                        Button {
                            container.presentRecommendedThemes()
                        } label: {
                            Label("Suggest Themes from History", systemImage: "wand.and.stars")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)
                }
                .padding()
            }
        }
    }
}
