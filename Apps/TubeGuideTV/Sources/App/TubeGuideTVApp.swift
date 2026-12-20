import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI
import TubeGuideTVLogic

/// Standalone Apple TV (tvOS) `@main` entry point handling:
/// - `tubeguide://tune/ch/XX` & `tubeguide://tune/theme/<id>` Top Shelf deep links via `.onOpenURL`
/// - Zero-keyboard `TVDeviceSignInView` until Google OAuth Device-Code authorization completes
/// - 10-foot tabbed navigation (`Live Guide`, `Full Screen`, `Settings`) with edge-to-edge Full Screen player
@main
struct TubeGuideTVApp: App {
    private let container = TVAppContainer()

    var body: some Scene {
        WindowGroup {
            TubeGuideTVRootView(container: container)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    Task { await container.handleDeepLink(url) }
                }
        }
    }
}

struct TubeGuideTVRootView: View {
    let container: TVAppContainer

    var body: some View {
        @Bindable var bindableContainer = container

        ZStack {
            BroadcastTheme.surfaceBackground
                .ignoresSafeArea()

            if !container.isSignedIn {
                TVDeviceSignInView(
                    deviceCode: container.activeDeviceCode,
                    pollStatus: container.devicePollStatus,
                    isLoadingCode: container.isLoadingDeviceCode,
                    errorMessage: container.signInErrorMessage,
                    hasConfiguredOAuthClient: container.hasConfiguredOAuthClient,
                    iCloudAvailable: container.iCloudAvailable,
                    onRequestNewCode: {
                        container.startDeviceSignInFlow()
                    }
                )
            } else if container.guideViewModel.isFullScreen {
                fullScreenPlayerView
            } else {
                TabView(selection: $bindableContainer.selectedTab) {
                    TVGuideGridView(
                        guideViewModel: container.guideViewModel,
                        onTuneSlot: { slot, theme in
                            Task { await container.tuneSlotAndEnterFullScreen(slot, theme: theme) }
                        },
                        onTuneChannel: { theme in
                            Task { await container.tuneChannelAndEnterFullScreen(theme) }
                        },
                        onOpenFullScreen: {
                            Task { await container.enterFullScreenFromTab() }
                        },
                        onRefreshGuide: {
                            Task { await container.refreshGuideAndTopShelf() }
                        }
                    )
                    .tabItem {
                        Label("Live Guide", systemImage: "tv")
                    }
                    .tag(TVAppTab.liveGuide)

                    fullScreenTabPlaceholder
                        .tabItem {
                            Label("Full Screen", systemImage: "play.tv.fill")
                        }
                        .tag(TVAppTab.fullScreen)

                    TVSettingsView(
                        settingsViewModel: container.settingsViewModel,
                        totalSponsorTimeSavedSec: container.guideViewModel.totalTimeSavedSec,
                        accountEmail: container.accountEmail,
                        activeInnerTubeProfile: container.activeInnerTubeProfileSummary,
                        recoveryReport: container.recoveryReport,
                        onAudioModeChanged: { mode in
                            container.applyAudioNormalizationMode(mode)
                        },
                        onSyncCloudNow: {
                            Task { await container.triggerManualCloudSync() }
                        },
                        onRunCacheRecovery: {
                            Task { await container.triggerManualCacheRecovery() }
                        },
                        onSignOut: {
                            Task { await container.signOut() }
                        }
                    )
                    .tabItem {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .tag(TVAppTab.settings)
                }
                .onChange(of: container.selectedTab) { _, newTab in
                    if newTab == .fullScreen {
                        Task { await container.enterFullScreenFromTab() }
                    }
                }
            }
        }
        .task {
            await container.bootstrap()
        }
    }

    private var fullScreenTabPlaceholder: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ProgressView("Opening Full Screen…")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(Color.white)
        }
    }

    private var fullScreenPlayerView: some View {
        TVFullScreenPlayerView(
            player: container.playbackController.player,
            guideViewModel: container.guideViewModel,
            isQuickActionBarVisible: container.isQuickActionBarVisible,
            isMiniGuideVisible: container.isMiniGuideVisible,
            channelBannerTheme: container.channelBannerTheme,
            sponsorUndoToastMessage: container.playbackController.activeUndoToast?.message,
            pendingSponsorPrompt: container.playbackController.pendingSponsorPrompt,
            curationUndoAction: container.guideViewModel.activeUndoAction,
            streamStatusMessage: container.playbackController.isLoadingStream
                ? "Tuning Native HLS Stream…"
                : container.playbackController.playbackError,
            onRemoteInput: { input in
                container.handleRemoteInput(input)
            },
            onSkipVideo: {
                Task { await container.skipCurrentVideoAndAdvance() }
            },
            onHideCreatorFromTheme: {
                Task { await container.hideCurrentCreatorFromThemeAndAdvance() }
            },
            onBlockChannelGlobally: {
                Task { await container.blockCurrentChannelGloballyAndAdvance() }
            },
            onCycleAudioNormalization: {
                Task { await container.cycleAudioNormalizationMode() }
            },
            onSelectTheme: { theme in
                Task { await container.tuneChannelAndEnterFullScreen(theme) }
            },
            onConfirmSponsorSkip: { _ in
                _ = container.playbackController.confirmPromptedSponsorSkip()
            },
            onUndoSponsorSkip: {
                _ = container.playbackController.undoLastSponsorSkip()
            },
            onUndoCurationAction: {
                Task { await container.undoLastCurationAndReload() }
            },
            onExitFullScreen: {
                container.exitFullScreen()
            }
        )
    }
}
