import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

/// Full-bleed dark `#000` Full Screen player container integrating:
/// - Retro upper-left channel-surf OSD banner (`CH 04 • SCIENCE & SPACE`)
/// - Direct numeric channel tune OSD buffer (`CH 0_`)
/// - `PlayerHoverHUDOverlay` (120ms fade-in, 2.5s auto-hide with menu lock)
/// - Bottom `SponsorBlockScrubBar` transport overlay (when HUD visible)
/// - Non-blocking 6s `UndoToastBanner`
/// - Slide-up translucent 4-row `MiniGuideDrawerView` (`G` key)
public struct FullScreenPlayerView<PlayerSurface: View>: View {
    public let guideViewModel: GuideViewModel
    public let controller: HoverHUDController
    public let isAllowReplayEnabled: Bool?
    public let onTogglePlayPause: (() -> Void)?
    public let onSetVolume: ((Double) -> Void)?
    public let onToggleMute: (() -> Void)?
    public let onSeek: ((Double) -> Void)?
    public let onSkipVideo: (() -> Void)?
    public let onSkipVideoWithScope: ((VideoSkipScope) -> Void)?
    public let onDismissVideo: (() -> Void)?
    public let onHideCreatorFromTheme: (() -> Void)?
    public let onBlockChannelGlobally: (() -> Void)?
    public let onCycleAudioNorm: (() -> Void)?
    public let onCycleSpeechEnhancement: (() -> Void)?
    public let onToggleCaptions: (() -> Void)?
    public let onToggleSubscribe: (() -> Void)?
    public let onRateVideo: ((VideoRating) -> Void)?
    public let onRestartFromBeginning: (() -> Void)?
    public let onMarkAsWatched: (() -> Void)?
    public let onToggleRecordWatchHistory: (() -> Void)?
    public let onToggleAllowReplay: ((String, Bool) -> Void)?
    public let onOpenOnYouTube: ((URL) -> Void)?
    public let onCopyVideoURL: ((String) -> Void)?
    public let onToggleFullScreen: (() -> Void)?
    public let onConfirmSponsorSkip: ((SponsorSegment) -> Void)?
    public let onSelectTheme: ((Theme) -> Void)?

    private let playerSurface: () -> PlayerSurface

    public init(
        guideViewModel: GuideViewModel,
        controller: HoverHUDController,
        isAllowReplayEnabled: Bool? = nil,
        onTogglePlayPause: (() -> Void)? = nil,
        onSetVolume: ((Double) -> Void)? = nil,
        onToggleMute: (() -> Void)? = nil,
        onSeek: ((Double) -> Void)? = nil,
        onSkipVideo: (() -> Void)? = nil,
        onSkipVideoWithScope: ((VideoSkipScope) -> Void)? = nil,
        onDismissVideo: (() -> Void)? = nil,
        onHideCreatorFromTheme: (() -> Void)? = nil,
        onBlockChannelGlobally: (() -> Void)? = nil,
        onCycleAudioNorm: (() -> Void)? = nil,
        onCycleSpeechEnhancement: (() -> Void)? = nil,
        onToggleCaptions: (() -> Void)? = nil,
        onToggleSubscribe: (() -> Void)? = nil,
        onRateVideo: ((VideoRating) -> Void)? = nil,
        onRestartFromBeginning: (() -> Void)? = nil,
        onMarkAsWatched: (() -> Void)? = nil,
        onToggleRecordWatchHistory: (() -> Void)? = nil,
        onToggleAllowReplay: ((String, Bool) -> Void)? = nil,
        onOpenOnYouTube: ((URL) -> Void)? = nil,
        onCopyVideoURL: ((String) -> Void)? = nil,
        onToggleFullScreen: (() -> Void)? = nil,
        onConfirmSponsorSkip: ((SponsorSegment) -> Void)? = nil,
        onSelectTheme: ((Theme) -> Void)? = nil,
        @ViewBuilder playerSurface: @escaping () -> PlayerSurface
    ) {
        self.guideViewModel = guideViewModel
        self.controller = controller
        self.isAllowReplayEnabled = isAllowReplayEnabled
        self.onTogglePlayPause = onTogglePlayPause
        self.onSetVolume = onSetVolume
        self.onToggleMute = onToggleMute
        self.onSeek = onSeek
        self.onSkipVideo = onSkipVideo
        self.onSkipVideoWithScope = onSkipVideoWithScope
        self.onDismissVideo = onDismissVideo
        self.onHideCreatorFromTheme = onHideCreatorFromTheme
        self.onBlockChannelGlobally = onBlockChannelGlobally
        self.onCycleAudioNorm = onCycleAudioNorm
        self.onCycleSpeechEnhancement = onCycleSpeechEnhancement
        self.onToggleCaptions = onToggleCaptions
        self.onToggleSubscribe = onToggleSubscribe
        self.onRateVideo = onRateVideo
        self.onRestartFromBeginning = onRestartFromBeginning
        self.onMarkAsWatched = onMarkAsWatched
        self.onToggleRecordWatchHistory = onToggleRecordWatchHistory
        self.onToggleAllowReplay = onToggleAllowReplay
        self.onOpenOnYouTube = onOpenOnYouTube
        self.onCopyVideoURL = onCopyVideoURL
        self.onToggleFullScreen = onToggleFullScreen
        self.onConfirmSponsorSkip = onConfirmSponsorSkip
        self.onSelectTheme = onSelectTheme
        self.playerSurface = playerSurface
    }

    // MARK: - Pure Formatting Helpers

    /// Formats the retro upper-left channel banner headline (`CH 04 • SCIENCE & SPACE`).
    public nonisolated static func channelBannerHeadline(for theme: Theme) -> String {
        "\(theme.formattedChannelNumber) • \(theme.name.uppercased())"
    }

    /// Formats the numeric channel tune OSD readout while digits are buffered (e.g., `"CH 0_"`).
    public nonisolated static func numericBufferReadout(for buffer: String) -> String {
        let padded = buffer.count == 1 ? "\(buffer)_" : buffer
        return "CH \(padded)"
    }

    // MARK: - Body

    public var body: some View {
        ZStack {
            // 1. Full-bleed pure #000 backdrop + Player surface
            Color.black
                .ignoresSafeArea()

            playerSurface()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // 2. Retro upper-left channel banner OSD + numeric tune buffer
            upperLeftOSDLayer

            // 3. On-hover Quick Curation HUD & prompted SponsorBlock skip pill
            PlayerHoverHUDOverlay(
                guideViewModel: guideViewModel,
                controller: controller,
                tracksPointerHover: false,
                showsBottomVolumeControl: false,
                isAllowReplayEnabled: isAllowReplayEnabled,
                onTogglePlayPause: onTogglePlayPause,
                onSetVolume: onSetVolume,
                onToggleMute: onToggleMute,
                onSkipVideo: onSkipVideo,
                onSkipVideoWithScope: onSkipVideoWithScope,
                onDismissVideo: onDismissVideo,
                onHideCreatorFromTheme: onHideCreatorFromTheme,
                onBlockChannelGlobally: onBlockChannelGlobally,
                onCycleAudioNorm: onCycleAudioNorm,
                onCycleSpeechEnhancement: onCycleSpeechEnhancement,
                onToggleCaptions: onToggleCaptions,
                onToggleSubscribe: onToggleSubscribe,
                onRateVideo: onRateVideo,
                onRestartFromBeginning: onRestartFromBeginning,
                onMarkAsWatched: onMarkAsWatched,
                onToggleRecordWatchHistory: onToggleRecordWatchHistory,
                onToggleAllowReplay: onToggleAllowReplay,
                onOpenOnYouTube: onOpenOnYouTube,
                onCopyVideoURL: onCopyVideoURL,
                onToggleFullScreen: onToggleFullScreen,
                onConfirmSponsorSkip: onConfirmSponsorSkip
            )

            // 4. Bottom stack: Undo toast, SponsorBlock scrub bar, and slide-up Mini-Guide drawer
            bottomOverlayStack
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .onContinuousHover { phase in
            switch phase {
            case .active:
                controller.handlePointerMoved()
            case .ended:
                controller.handlePointerExited()
            }
        }
    }

    // MARK: - Retro Upper-Left Channel Banner & Numeric Tune OSD

    private var upperLeftOSDLayer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                if controller.isChannelBannerVisible, let bannerTheme = controller.channelBannerTheme {
                    channelSurfBanner(for: bannerTheme)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if !guideViewModel.numericTuneBuffer.isEmpty {
                    numericTuneOverlay(buffer: guideViewModel.numericTuneBuffer)
                        .transition(.opacity)
                }

                if !guideViewModel.settings.recordWatchHistory && !controller.isHUDVisible {
                    HStack(spacing: 5) {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("HISTORY PAUSED")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(BroadcastTheme.premiumGold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.68))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(BroadcastTheme.premiumGold.opacity(0.55), lineWidth: 1)
                    )
                }

                Spacer()
            }
            .padding(.top, controller.isHUDVisible ? 62 : 24)
            .padding(.leading, 24)

            Spacer()
        }
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.2), value: controller.isChannelBannerVisible)
        .animation(.easeInOut(duration: controller.fadeInDurationSec), value: controller.isHUDVisible)
    }

    private func channelSurfBanner(for theme: Theme) -> some View {
        let accentColor = Color(hex: theme.colorHex)

        return HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(accentColor)
                .frame(width: 4, height: 42)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: theme.iconName)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(accentColor)

                    Text(Self.channelBannerHeadline(for: theme))
                        .font(.system(size: 15, weight: .heavy, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .tracking(0.6)
                }

                if let activeSlot = guideViewModel.activeSlot, activeSlot.slot.themeId == theme.themeId {
                    Text("\(activeSlot.video.title) • \(activeSlot.channel.title)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.84))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(accentColor.opacity(0.65), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.6), radius: 14, y: 4)
    }

    private func numericTuneOverlay(buffer: String) -> some View {
        Text(Self.numericBufferReadout(for: buffer))
            .font(.system(size: 22, weight: .heavy, design: .monospaced))
            .foregroundStyle(Color(hex: "#2ECC71"))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.86))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(hex: "#2ECC71").opacity(0.75), lineWidth: 1.2)
            )
            .shadow(color: Color.black.opacity(0.6), radius: 10, y: 4)
    }

    // MARK: - Bottom Stack (Undo Toast + Scrub Bar + Slide-Up Mini-Guide)

    private var bottomOverlayStack: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)

            if let undoAction = guideViewModel.activeUndoAction {
                UndoToastBanner(
                    action: undoAction,
                    onUndo: {
                        Task { await guideViewModel.undoLastCurationAction() }
                    },
                    onDismiss: {
                        guideViewModel.activeUndoAction = nil
                    },
                    onExpired: {
                        guideViewModel.clearExpiredUndoAction()
                    }
                )
                .padding(.horizontal, 24)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if guideViewModel.isMiniGuideVisible {
                MiniGuideDrawerView(
                    guideViewModel: guideViewModel,
                    onSelectTheme: { theme in
                        controller.showChannelSurfBanner(for: theme)
                        if let onSelectTheme {
                            onSelectTheme(theme)
                        } else {
                            Task { await guideViewModel.selectTheme(theme.themeId) }
                        }
                    },
                    onDismiss: {
                        guideViewModel.isMiniGuideVisible = false
                    }
                )
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                bottomScrubBarChrome
                    .opacity(controller.isHUDVisible ? 1.0 : 0.0)
                    .allowsHitTesting(controller.isHUDVisible)
                    .animation(.easeInOut(duration: controller.fadeInDurationSec), value: controller.isHUDVisible)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: guideViewModel.isMiniGuideVisible)
        .animation(.easeInOut(duration: 0.18), value: guideViewModel.activeUndoAction?.id)
    }

    private var bottomScrubBarChrome: some View {
        let durationSec: Double = {
            if guideViewModel.telemetry.durationSec > 0 {
                return guideViewModel.telemetry.durationSec
            }
            return Double(guideViewModel.activeSlot?.video.rawDurationSec ?? 0)
        }()

        return VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Button {
                    onTogglePlayPause?()
                } label: {
                    Image(systemName: guideViewModel.telemetry.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .frame(width: 32, height: 32)
                        .background(
                            Circle()
                                .fill(BroadcastTheme.elevatedPanel.opacity(0.92))
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Play / Pause (Space or K)")

                VStack(alignment: .leading, spacing: 2) {
                    Text(guideViewModel.activeSlot?.video.title ?? "TubeGuide Full Screen")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(1)

                    if let creator = guideViewModel.activeSlot?.channel.title {
                        Text(creator)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                PlayerVolumeControlPill(
                    volume: guideViewModel.playerVolume,
                    isMuted: guideViewModel.isPlayerMuted,
                    onSetVolume: { nextVolume in
                        if let onSetVolume {
                            onSetVolume(nextVolume)
                        } else {
                            guideViewModel.setPlayerVolume(nextVolume)
                        }
                    },
                    onToggleMute: {
                        if let onToggleMute {
                            onToggleMute()
                        } else {
                            guideViewModel.togglePlayerMute()
                        }
                    },
                    onDraggingChanged: { dragging in
                        controller.setVolumeDragging(dragging)
                    }
                )

                PlayerCaptionsTogglePill(
                    isEnabled: guideViewModel.isCaptionsEnabled,
                    onToggle: {
                        onToggleCaptions?()
                    }
                )

                PlayerVideoRatingPill(
                    rating: guideViewModel.currentVideoRating,
                    isBusy: guideViewModel.isUpdatingVideoRating,
                    onSelectRating: { rating in
                        if let onRateVideo {
                            onRateVideo(rating)
                        } else {
                            _ = guideViewModel.beginToggleCurrentVideoRating(rating)
                        }
                    }
                )

                if let channel = guideViewModel.activeSlot?.channel {
                    PlayerSubscribePillButton(
                        channelTitle: channel.title,
                        isSubscribed: channel.isSubscribed,
                        isBusy: guideViewModel.isUpdatingSubscription,
                        onToggle: {
                            if let onToggleSubscribe {
                                onToggleSubscribe()
                            } else {
                                Task { _ = await guideViewModel.toggleCurrentChannelSubscription() }
                            }
                        }
                    )
                }

                if !guideViewModel.telemetry.qualityLabel.isEmpty {
                    Text(guideViewModel.telemetry.qualityLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.premiumGold)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(BroadcastTheme.premiumGold.opacity(0.16))
                        )
                }

                Button {
                    guideViewModel.isMiniGuideVisible.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Guide (G)")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(BroadcastTheme.elevatedPanel.opacity(0.9))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .help("Toggle 4-row Mini-Guide (G)")
            }

            SponsorBlockScrubBar(
                currentTimeSec: guideViewModel.telemetry.currentTimeSec,
                durationSec: durationSec,
                segments: guideViewModel.activeSlot?.segments ?? [],
                settings: guideViewModel.settings,
                isInteractive: true,
                showTimeLabels: true,
                onSeek: { targetSec in
                    onSeek?(targetSec)
                }
            )
        }
        .padding(.horizontal, 24)
        .padding(.top, 26)
        .padding(.bottom, 18)
        .background(
            LinearGradient(
                colors: [
                    Color.clear,
                    Color.black.opacity(0.55),
                    Color.black.opacity(0.88)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        )
    }
}
