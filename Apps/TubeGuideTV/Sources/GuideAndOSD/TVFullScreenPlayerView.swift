import AVFoundation
import AVKit
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI
import TubeGuideTVLogic

#if os(tvOS)
import UIKit
#endif

/// Full-bleed native `AVPlayer` 10-foot Full Screen playback view for Apple TV (tvOS):
/// - Upper-left retro channel banner OSD (`CH 04 • SCIENCE & SPACE`) on Clickpad Ring Up/Down
/// - Top focusable **Quick Curation & Audio Bar** (Clickpad Swipe Down)
/// - Bottom translucent 4-row **Mini-Guide Drawer** (Clickpad Swipe Up)
/// - Top-right 4-second SponsorBlock Undo toast (`Skipped Sponsor • Press Back to Undo`)
/// - Prompted SponsorBlock skip pill + `SponsorBlockScrubBar` timeline markers
public struct TVFullScreenPlayerView: View {
    public let player: AVPlayer
    public let guideViewModel: GuideViewModel
    public let isQuickActionBarVisible: Bool
    public let isMiniGuideVisible: Bool
    public let channelBannerTheme: Theme?
    public let sponsorUndoToastMessage: String?
    public let pendingSponsorPrompt: SponsorSegment?
    public let curationUndoAction: CurationUndoAction?
    public let streamStatusMessage: String?
    public let onRemoteInput: (TVRemoteInput) -> Void
    public let onSkipVideo: () -> Void
    public let onHideCreatorFromTheme: () -> Void
    public let onBlockChannelGlobally: () -> Void
    public let onCycleAudioNormalization: () -> Void
    public let onSelectTheme: (Theme) -> Void
    public let onConfirmSponsorSkip: (SponsorSegment) -> Void
    public let onUndoSponsorSkip: () -> Void
    public let onUndoCurationAction: () -> Void
    public let onExitFullScreen: () -> Void

    private static let horizontalSafeInset: CGFloat = 60
    private static let verticalSafeInset: CGFloat = 60

    public init(
        player: AVPlayer,
        guideViewModel: GuideViewModel,
        isQuickActionBarVisible: Bool,
        isMiniGuideVisible: Bool,
        channelBannerTheme: Theme?,
        sponsorUndoToastMessage: String?,
        pendingSponsorPrompt: SponsorSegment?,
        curationUndoAction: CurationUndoAction?,
        streamStatusMessage: String? = nil,
        onRemoteInput: @escaping (TVRemoteInput) -> Void,
        onSkipVideo: @escaping () -> Void,
        onHideCreatorFromTheme: @escaping () -> Void,
        onBlockChannelGlobally: @escaping () -> Void,
        onCycleAudioNormalization: @escaping () -> Void,
        onSelectTheme: @escaping (Theme) -> Void,
        onConfirmSponsorSkip: @escaping (SponsorSegment) -> Void,
        onUndoSponsorSkip: @escaping () -> Void,
        onUndoCurationAction: @escaping () -> Void,
        onExitFullScreen: @escaping () -> Void
    ) {
        self.player = player
        self.guideViewModel = guideViewModel
        self.isQuickActionBarVisible = isQuickActionBarVisible
        self.isMiniGuideVisible = isMiniGuideVisible
        self.channelBannerTheme = channelBannerTheme
        self.sponsorUndoToastMessage = sponsorUndoToastMessage
        self.pendingSponsorPrompt = pendingSponsorPrompt
        self.curationUndoAction = curationUndoAction
        self.streamStatusMessage = streamStatusMessage
        self.onRemoteInput = onRemoteInput
        self.onSkipVideo = onSkipVideo
        self.onHideCreatorFromTheme = onHideCreatorFromTheme
        self.onBlockChannelGlobally = onBlockChannelGlobally
        self.onCycleAudioNormalization = onCycleAudioNormalization
        self.onSelectTheme = onSelectTheme
        self.onConfirmSponsorSkip = onConfirmSponsorSkip
        self.onUndoSponsorSkip = onUndoSponsorSkip
        self.onUndoCurationAction = onUndoCurationAction
        self.onExitFullScreen = onExitFullScreen
    }

    public nonisolated static func channelBannerHeadline(for theme: Theme) -> String {
        "\(theme.formattedChannelNumber) • \(theme.name.uppercased())"
    }

    public var body: some View {
        let base = ZStack {
            Color.black
                .ignoresSafeArea()

            // 1. Native AVPlayer surface
            TVNativeAVPlayerSurface(player: player)
                .ignoresSafeArea()

            #if os(tvOS)
            // Invisible Siri Remote swipe & long-press Play/Pause recognizer overlay
            TVSiriRemoteGestureCaptureView(onRemoteInput: onRemoteInput)
                .ignoresSafeArea()
            #endif

            // 2. Top layer: Quick Curation & Audio Bar, Retro Channel Banner, SponsorBlock Undo Toast
            topOverlayLayer

            // 3. Center status indicator while resolving HLS stream
            if let streamStatusMessage, !streamStatusMessage.isEmpty {
                streamStatusOverlay(streamStatusMessage)
            }

            // 4. Bottom layer: Prompted SponsorBlock pill, Curation Undo banner, Scrub bar, 4-row Mini-Guide
            bottomOverlayLayer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)

        #if os(tvOS)
        return base
            .onMoveCommand { direction in
                switch direction {
                case .up:
                    onRemoteInput(.moveUp)
                case .down:
                    onRemoteInput(.moveDown)
                default:
                    break
                }
            }
            .onPlayPauseCommand {
                onRemoteInput(.playPause)
            }
            .onExitCommand {
                onRemoteInput(.menuBack)
            }
        #else
        return base
        #endif
    }

    // MARK: - Top Overlay Layer

    private var topOverlayLayer: some View {
        VStack(alignment: .leading, spacing: 20) {
            if isQuickActionBarVisible {
                quickActionBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            HStack(alignment: .top, spacing: 24) {
                if let bannerTheme = channelBannerTheme {
                    retroChannelBanner(for: bannerTheme)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }

                Spacer(minLength: 20)

                if let sponsorToast = sponsorUndoToastMessage {
                    sponsorBlockUndoToast(message: sponsorToast)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, Self.horizontalSafeInset)
        .padding(.top, Self.verticalSafeInset)
        .animation(.easeOut(duration: 0.18), value: isQuickActionBarVisible)
        .animation(.easeOut(duration: 0.18), value: channelBannerTheme?.themeId)
        .animation(.easeOut(duration: 0.18), value: sponsorUndoToastMessage)
    }

    // MARK: - Upper-Left Retro Channel Banner OSD

    private func retroChannelBanner(for theme: Theme) -> some View {
        let accentColor = Color(hex: theme.colorHex)
        return HStack(spacing: 18) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(accentColor)
                .frame(width: 10, height: 74)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Image(systemName: theme.iconName)
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(accentColor)

                    Text(Self.channelBannerHeadline(for: theme))
                        .font(.system(size: 34, weight: .heavy, design: .monospaced))
                        .foregroundStyle(Color.white)
                }

                if let activeSlot = guideViewModel.activeSlot {
                    Text("\(activeSlot.video.title)  •  \(activeSlot.channel.title)")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(BroadcastTheme.panelBackground.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(accentColor.opacity(0.85), lineWidth: 2.5)
        )
        .shadow(color: Color.black.opacity(0.75), radius: 24, y: 8)
    }

    // MARK: - Top-Right 4-Second SponsorBlock Undo Toast

    private func sponsorBlockUndoToast(message: String) -> some View {
        Button(action: onUndoSponsorSkip) {
            HStack(spacing: 14) {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(BroadcastTheme.sponsorColor(for: .sponsor))

                VStack(alignment: .leading, spacing: 4) {
                    Text(message)
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(Color.white)

                    Text("Press Back to Undo")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 18)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(BroadcastTheme.panelBackground.opacity(0.94))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(BroadcastTheme.sponsorColor(for: .sponsor), lineWidth: 2.5)
            )
        }
        .buttonStyle(.plain)
        .shadow(color: Color.black.opacity(0.75), radius: 20, y: 8)
    }

    // MARK: - Top Swipe-Down Quick Curation & Audio Bar

    private var quickActionBar: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("QUICK CURATION & AUDIO")
                    .font(.system(size: 22, weight: .heavy, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textSecondary)

                Spacer()

                Text("Press Back to Dismiss")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textMuted)
            }

            HStack(spacing: 20) {
                Button(action: onSkipVideo) {
                    TVQuickActionPill(
                        title: "Skip Video",
                        systemImage: "forward.end.fill",
                        accentColor: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)

                Button(action: onHideCreatorFromTheme) {
                    TVQuickActionPill(
                        title: "Hide Creator from Theme",
                        systemImage: "eye.slash.fill",
                        accentColor: BroadcastTheme.premiumGold
                    )
                }
                .buttonStyle(.plain)

                Button(action: onBlockChannelGlobally) {
                    TVQuickActionPill(
                        title: "Block Channel Globally",
                        systemImage: "hand.raised.fill",
                        accentColor: BroadcastTheme.liveRed
                    )
                }
                .buttonStyle(.plain)

                Button(action: onCycleAudioNormalization) {
                    TVQuickActionPill(
                        title: "Audio: \(guideViewModel.activeAudioMode.shortBadge)",
                        systemImage: "waveform",
                        accentColor: BroadcastTheme.sponsorColor(for: .intro)
                    )
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)

                Button(action: onExitFullScreen) {
                    TVQuickActionPill(
                        title: "Live Guide",
                        systemImage: "rectangle.grid.2x2",
                        accentColor: BroadcastTheme.elevatedPanel
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(BroadcastTheme.panelBackground.opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
        )
        .shadow(color: Color.black.opacity(0.75), radius: 24, y: 10)
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Bottom Overlay Layer (Sponsor Prompt, Scrub Bar, Mini-Guide Drawer)

    private var bottomOverlayLayer: some View {
        VStack(alignment: .leading, spacing: 20) {
            Spacer(minLength: 0)

            HStack {
                if let prompt = pendingSponsorPrompt {
                    Button {
                        onConfirmSponsorSkip(prompt)
                    } label: {
                        HStack(spacing: 14) {
                            Circle()
                                .fill(BroadcastTheme.sponsorColor(for: prompt.category))
                                .frame(width: 16, height: 16)
                            Text("Skip \(prompt.category.displayName)?  •  Press Select")
                                .font(.system(size: 26, weight: .bold))
                                .foregroundStyle(Color.white)
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 16)
                        .background(
                            Capsule()
                                .fill(BroadcastTheme.panelBackground.opacity(0.95))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(BroadcastTheme.sponsorColor(for: prompt.category), lineWidth: 3)
                        )
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if let undo = curationUndoAction {
                    Button(action: onUndoCurationAction) {
                        HStack(spacing: 14) {
                            Image(systemName: "arrow.uturn.backward.circle.fill")
                                .font(.system(size: 26, weight: .bold))
                                .foregroundStyle(BroadcastTheme.premiumGold)
                            Text("\(undo.message) • Select to Undo")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(Color.white)
                        }
                        .padding(.horizontal, 26)
                        .padding(.vertical, 14)
                        .background(
                            Capsule()
                                .fill(BroadcastTheme.panelBackground.opacity(0.94))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(BroadcastTheme.premiumGold, lineWidth: 2.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // Show SponsorBlock timeline bar whenever Quick Action Bar or Channel Banner is visible
            if (isQuickActionBarVisible || channelBannerTheme != nil),
               let activeSlot = guideViewModel.activeSlot
            {
                VStack(alignment: .leading, spacing: 10) {
                    SponsorBlockScrubBar(
                        currentTimeSec: guideViewModel.telemetry.currentTimeSec,
                        durationSec: max(
                            guideViewModel.telemetry.durationSec,
                            Double(activeSlot.video.rawDurationSec)
                        ),
                        segments: activeSlot.segments,
                        settings: guideViewModel.settings,
                        isInteractive: false,
                        showTimeLabels: true
                    )
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 18)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(BroadcastTheme.panelBackground.opacity(0.90))
                )
            }

            if isMiniGuideVisible {
                miniGuideDrawer
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, Self.horizontalSafeInset)
        .padding(.bottom, Self.verticalSafeInset)
        .animation(.easeOut(duration: 0.2), value: isMiniGuideVisible)
    }

    // MARK: - Bottom 4-Row Translucent Mini-Guide Drawer (Swipe Up)

    private var miniGuideThemes: [Theme] {
        let all = guideViewModel.themes
        guard all.count > 4 else { return all }
        let activeIdx = all.firstIndex { $0.themeId == guideViewModel.activeThemeId } ?? 0
        let start = max(0, min(activeIdx - 1, all.count - 4))
        return Array(all[start..<(start + 4)])
    }

    private var miniGuideDrawer: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 10) {
                    Circle()
                        .fill(BroadcastTheme.liveRed)
                        .frame(width: 12, height: 12)
                    Text("MINI-GUIDE  •  ON NOW")
                        .font(.system(size: 24, weight: .heavy, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                }

                Spacer()

                Text("Select Channel to Tune  •  Back to Close")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            VStack(spacing: 12) {
                ForEach(miniGuideThemes) { theme in
                    let isActive = theme.themeId == guideViewModel.activeThemeId
                    let slots = guideViewModel.displaySlots(for: theme.themeId, at: guideViewModel.nowUnix)
                    let currentSlot = slots.first(where: { $0.slot.isAiring(at: guideViewModel.nowUnix) }) ?? slots.first

                    Button {
                        onSelectTheme(theme)
                    } label: {
                        TVMiniGuideRowCard(
                            theme: theme,
                            currentSlot: currentSlot,
                            isActive: isActive
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(28)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(BroadcastTheme.panelBackground.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
        )
        .shadow(color: Color.black.opacity(0.8), radius: 28, y: -6)
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func streamStatusOverlay(_ message: String) -> some View {
        HStack(spacing: 16) {
            ProgressView()
                .scaleEffect(1.3)
            Text(message)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(Color.white)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 20)
        .background(
            Capsule()
                .fill(BroadcastTheme.panelBackground.opacity(0.92))
        )
        .overlay(
            Capsule()
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
        )
    }
}

// MARK: - Native AVPlayer Surface & Siri Remote Gesture Bridge

#if os(tvOS)
private struct TVNativeAVPlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = false
        controller.videoGravity = .resizeAspect
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}

private struct TVSiriRemoteGestureCaptureView: UIViewRepresentable {
    let onRemoteInput: (TVRemoteInput) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onRemoteInput: (TVRemoteInput) -> Void

        init(onRemoteInput: @escaping (TVRemoteInput) -> Void) {
            self.onRemoteInput = onRemoteInput
        }

        @objc func handleSwipeUp(_ recognizer: UISwipeGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            onRemoteInput(.swipeUp)
        }

        @objc func handleSwipeDown(_ recognizer: UISwipeGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            onRemoteInput(.swipeDown)
        }

        @objc func handleLongPressPlayPause(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            onRemoteInput(.longPressPlayPause)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onRemoteInput: onRemoteInput)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear

        let swipeUp = UISwipeGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSwipeUp(_:))
        )
        swipeUp.direction = .up
        view.addGestureRecognizer(swipeUp)

        let swipeDown = UISwipeGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSwipeDown(_:))
        )
        swipeDown.direction = .down
        view.addGestureRecognizer(swipeDown)

        let longPressPlayPause = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPressPlayPause(_:))
        )
        longPressPlayPause.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
        longPressPlayPause.minimumPressDuration = 0.6
        view.addGestureRecognizer(longPressPlayPause)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onRemoteInput = onRemoteInput
    }
}
#else
private struct TVNativeAVPlayerSurface: View {
    let player: AVPlayer

    var body: some View {
        VideoPlayer(player: player)
    }
}
#endif

// MARK: - Focusable OSD Subcomponents

private struct TVQuickActionPill: View {
    let title: String
    let systemImage: String
    let accentColor: Color

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .bold))
            Text(title)
                .font(.system(size: 24, weight: .bold))
                .lineLimit(1)
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(
            Capsule()
                .fill(isFocused ? Color.white : accentColor.opacity(0.32))
        )
        .overlay(
            Capsule()
                .strokeBorder(isFocused ? Color.white : accentColor, lineWidth: isFocused ? 4 : 2)
        )
        .scaleEffect(isFocused ? 1.06 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

private struct TVMiniGuideRowCard: View {
    let theme: Theme
    let currentSlot: EnrichedEPGSlot?
    let isActive: Bool

    @Environment(\.isFocused) private var isFocused

    private var accentColor: Color {
        Color(hex: theme.colorHex)
    }

    var body: some View {
        HStack(spacing: 20) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(accentColor)
                .frame(width: 8, height: 52)

            HStack(spacing: 10) {
                Image(systemName: theme.iconName)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(accentColor)

                Text(theme.formattedChannelNumber)
                    .font(.system(size: 24, weight: .heavy, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textPrimary)

                Text(theme.name)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .lineLimit(1)
            }
            .frame(width: 390, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(currentSlot?.video.title ?? "No scheduled video")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .lineLimit(1)

                if let currentSlot {
                    Text(currentSlot.channel.title)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if isActive {
                Text("WATCHING")
                    .font(.system(size: 18, weight: .heavy, design: .monospaced))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(BroadcastTheme.liveRed))
            } else if let currentSlot {
                Text(DurationFormatter.formatDuration(currentSlot.slot.durationSec))
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? BroadcastTheme.elevatedPanel : (isActive ? accentColor.opacity(0.18) : BroadcastTheme.surfaceBackground.opacity(0.82)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isFocused ? Color.white : (isActive ? accentColor : BroadcastTheme.hairlineBorder),
                    lineWidth: isFocused ? 4 : 2
                )
        )
        .scaleEffect(isFocused ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}
