import AppKit
import SwiftUI
import TubeGuideDomain
import TubeGuideMacWebPlayer
import TubeGuideSharedUI

/// Translucent on-hover Quick Curation HUD overlay (Section 7.3) shared by both the Split-Deck
/// mini-player and Full Screen Mode. Fades in within `120ms` and auto-hides after `2.5s` of
/// pointer inactivity unless a dropdown or route picker popover is open.
public struct PlayerHoverHUDOverlay: View {
    public let guideViewModel: GuideViewModel
    public let controller: HoverHUDController
    public let tracksPointerHover: Bool
    public let showsBottomVolumeControl: Bool
    public let isAllowReplayEnabled: Bool?
    public let onTogglePlayPause: (() -> Void)?
    public let onSetVolume: ((Double) -> Void)?
    public let onToggleMute: (() -> Void)?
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

    public enum PendingModerationAction: String, Sendable, Equatable {
        case notInterested
        case hideCreatorFromTheme
        case blockChannelGlobally
    }

    // Explicit `State<Value>` storage (no `@State` macro) for CLT SDK compatibility.
    private var localAllowReplayState = State<Bool>(initialValue: false)
    private var copiedFeedbackState = State<Bool>(initialValue: false)
    private var pendingModerationState = State<PendingModerationAction?>(initialValue: nil)
    private var tapPlaybackSymbolState = State<String?>(initialValue: nil)
    private var tapFeedbackTaskState = State<Task<Void, Never>?>(initialValue: nil)
    private var clickDisambiguatorState = State<VideoSurfaceClickDisambiguator>(
        initialValue: VideoSurfaceClickDisambiguator()
    )

    private var localAllowReplay: Bool {
        get { localAllowReplayState.wrappedValue }
        nonmutating set { localAllowReplayState.wrappedValue = newValue }
    }

    private var copiedFeedback: Bool {
        get { copiedFeedbackState.wrappedValue }
        nonmutating set { copiedFeedbackState.wrappedValue = newValue }
    }

    private var pendingModeration: PendingModerationAction? {
        get { pendingModerationState.wrappedValue }
        nonmutating set { pendingModerationState.wrappedValue = newValue }
    }

    private var tapPlaybackSymbol: String? {
        get { tapPlaybackSymbolState.wrappedValue }
        nonmutating set { tapPlaybackSymbolState.wrappedValue = newValue }
    }

    private var tapFeedbackTask: Task<Void, Never>? {
        get { tapFeedbackTaskState.wrappedValue }
        nonmutating set { tapFeedbackTaskState.wrappedValue = newValue }
    }

    private var clickDisambiguator: VideoSurfaceClickDisambiguator {
        clickDisambiguatorState.wrappedValue
    }

    public init(
        guideViewModel: GuideViewModel,
        controller: HoverHUDController,
        tracksPointerHover: Bool = true,
        showsBottomVolumeControl: Bool = true,
        isAllowReplayEnabled: Bool? = nil,
        onTogglePlayPause: (() -> Void)? = nil,
        onSetVolume: ((Double) -> Void)? = nil,
        onToggleMute: (() -> Void)? = nil,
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
        onConfirmSponsorSkip: ((SponsorSegment) -> Void)? = nil
    ) {
        self.guideViewModel = guideViewModel
        self.controller = controller
        self.tracksPointerHover = tracksPointerHover
        self.showsBottomVolumeControl = showsBottomVolumeControl
        self.isAllowReplayEnabled = isAllowReplayEnabled
        self.onTogglePlayPause = onTogglePlayPause
        self.onSetVolume = onSetVolume
        self.onToggleMute = onToggleMute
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
    }

    // MARK: - Pure Formatting Helpers (Testable)

    /// Formats the first split-menu curation option: `Hide "<Creator>" from this Theme (<CH XX>)`.
    public nonisolated static func hideCreatorOptionTitle(creatorName: String, theme: Theme?) -> String {
        let safeCreator = creatorName.isEmpty ? "Creator" : creatorName
        let channelLabel = theme?.formattedChannelNumber ?? "Active Channel"
        return "Hide \"\(safeCreator)\" from this Theme (\(channelLabel))"
    }

    /// Formats the second split-menu curation option: `Block "<Creator>" Across All Channels`.
    public nonisolated static func blockCreatorOptionTitle(creatorName: String) -> String {
        let safeCreator = creatorName.isEmpty ? "Creator" : creatorName
        return "Block \"\(safeCreator)\" Across All Channels"
    }

    /// Formats real-time Web Audio makeup/attenuation gain telemetry (e.g., `"+4.2 dB"`, `"-1.5 dB"`).
    public nonisolated static func formatAudioGainTelemetry(gainDb: Double) -> String {
        guard gainDb.isFinite else { return "+0.0 dB" }
        let rounded = (gainDb * 10.0).rounded() / 10.0
        if rounded > 0 {
            return String(format: "+%.1f dB", rounded)
        } else if rounded < 0 {
            return String(format: "%.1f dB", rounded)
        } else {
            return "+0.0 dB"
        }
    }

    /// Formats the prompted SponsorBlock pill label (`Skip <Category> [S]`).
    public nonisolated static func sponsorPromptLabel(for segment: SponsorSegment) -> String {
        "Skip \(segment.category.displayName) [S]"
    }

    /// Builds a canonical YouTube watch URL for a given `videoId`.
    public nonisolated static func youtubeWatchURL(for videoId: String) -> URL? {
        let trimmed = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: "https://www.youtube.com/watch?v=\(trimmed)")
    }

    // MARK: - Derived Bindings & State

    private var skipMenuBinding: Binding<Bool> {
        Binding(
            get: { controller.isSkipMenuPresented },
            set: { controller.setSkipMenuPresented($0) }
        )
    }

    private var overflowMenuBinding: Binding<Bool> {
        Binding(
            get: { controller.isOverflowMenuPresented },
            set: { controller.setOverflowMenuPresented($0) }
        )
    }

    private var activeCreatorName: String {
        guideViewModel.activeSlot?.channel.title ?? "Creator"
    }

    private var activeVideoId: String? {
        guard let id = guideViewModel.activeSlot?.video.videoId, !id.isEmpty else {
            return nil
        }
        return id
    }

    private var effectiveAllowReplay: Bool {
        isAllowReplayEnabled ?? localAllowReplay
    }

    private var moderationAlertPresentedBinding: Binding<Bool> {
        Binding(
            get: { pendingModeration != nil },
            set: { isPresented in
                if !isPresented {
                    pendingModeration = nil
                }
            }
        )
    }

    private var activeVideoTitle: String {
        guideViewModel.activeSlot?.video.title ?? "this video"
    }

    // MARK: - Body

    public var body: some View {
        if guideViewModel.activeSlot != nil {
            activeOverlayBody
        }
    }

    private var activeOverlayBody: some View {
        ZStack {
            // 1. Click to toggle Play/Pause, double-click to toggle native macOS Full Screen
            if guideViewModel.activeSlot != nil {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 1, coordinateSpace: .local) { location in
                        handleVideoSurfaceTap(at: location)
                    }
            }

            // 2. Transient center Play/Pause feedback badge
            if let symbol = tapPlaybackSymbol {
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.64))
                        .frame(width: 62, height: 62)
                    Image(systemName: symbol)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }

            // 3. Top gradient scrim + Top Pill Bar (fades with `controller.isHUDVisible`)
            VStack(spacing: 0) {
                topBarContainer
                    .opacity(controller.isHUDVisible ? 1.0 : 0.0)
                    .allowsHitTesting(controller.isHUDVisible)
                    .accessibilityHidden(!controller.isHUDVisible)
                    .animation(.easeInOut(duration: controller.fadeInDurationSec), value: controller.isHUDVisible)

                Spacer(minLength: 0)

                // Bottom row: on-video volume slider (bottom-left, fades with HUD) and
                // prompted SponsorBlock skip pill (bottom-right, always interactive when present).
                if showsBottomVolumeControl || guideViewModel.pendingSponsorPrompt != nil {
                    HStack(alignment: .bottom, spacing: 12) {
                        if showsBottomVolumeControl {
                            VStack(alignment: .leading, spacing: 6) {
                                if let publishedAt = guideViewModel.activeSlot?.video.publishedAt,
                                   let age = VideoPublishAgeFormatter.format(
                                       publishedAt: publishedAt,
                                       now: guideViewModel.nowUnix
                                   ) {
                                    HStack(spacing: 5) {
                                        if age.isNew {
                                            Text("NEW")
                                                .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                                                .foregroundStyle(Color.white)
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1.5)
                                                .background(Color(hex: "#10B981"), in: Capsule())
                                        }
                                        Image(systemName: age.isExactDate ? "calendar" : "clock")
                                            .font(.system(size: 9.5, weight: .semibold))
                                        Text(age.label)
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .lineLimit(1)
                                    }
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(age.isNew ? Color(hex: "#34D399") : Color.white.opacity(0.9))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.black.opacity(0.68)))
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(
                                                age.isNew ? Color(hex: "#10B981").opacity(0.55) : Color.white.opacity(0.18),
                                                lineWidth: 1
                                            )
                                    )
                                    .help("Published \(age.exactDateLabel)")
                                }

                                HStack(spacing: 8) {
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
                                            if let onToggleCaptions {
                                                onToggleCaptions()
                                            }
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
                                }
                            }
                            .opacity(controller.isHUDVisible ? 1.0 : 0.0)
                            .allowsHitTesting(controller.isHUDVisible)
                            .accessibilityHidden(!controller.isHUDVisible)
                            .animation(.easeInOut(duration: controller.fadeInDurationSec), value: controller.isHUDVisible)
                        }

                        Spacer(minLength: 8)

                        if let promptSegment = guideViewModel.pendingSponsorPrompt {
                            sponsorPromptPill(for: promptSegment)
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(PointerHoverTrackingModifier(enabled: tracksPointerHover, controller: controller))
        .onChange(of: guideViewModel.activeSlot?.video.videoId) { _, _ in
            clickDisambiguator.cancel()
            localAllowReplay = false
            copiedFeedback = false
        }
        .onChange(of: guideViewModel.isFullScreen) { _, _ in
            clickDisambiguator.cancel()
        }
        .onDisappear {
            clickDisambiguator.cancel()
            tapFeedbackTask?.cancel()
            tapFeedbackTask = nil
            tapPlaybackSymbol = nil
            controller.dismissAllMenus()
        }
        .alert(
            moderationAlertTitle,
            isPresented: moderationAlertPresentedBinding,
            actions: {
                Button("Cancel", role: .cancel) {
                    pendingModeration = nil
                }
                Button(moderationConfirmButtonTitle, role: .destructive) {
                    executePendingModeration()
                }
            },
            message: {
                Text(moderationAlertMessage)
            }
        )
    }

    private func handleVideoSurfaceTap(at location: CGPoint) {
        if controller.isSkipMenuPresented
            || controller.isOverflowMenuPresented
            || controller.isBlockMenuPresented
            || controller.isAirPlayMenuPresented {
            clickDisambiguator.cancel()
            controller.dismissAllMenus()
            return
        }
        let tappedVideoId = guideViewModel.activeSlot?.video.videoId
        let tappedFullScreen = guideViewModel.isFullScreen
        clickDisambiguator.registerTap(
            at: location,
            onSingleTap: {
                guard !controller.isAnyMenuPresented,
                      guideViewModel.activeSlot?.video.videoId == tappedVideoId,
                      guideViewModel.isFullScreen == tappedFullScreen else {
                    return
                }
                performSingleTapPlayPause()
            },
            onDoubleTap: {
                performDoubleTapFullScreenToggle()
            }
        )
    }

    private func performSingleTapPlayPause() {
        guard onTogglePlayPause != nil else { return }
        let nextSymbol = guideViewModel.telemetry.isPlaying ? "pause.fill" : "play.fill"
        onTogglePlayPause?()
        controller.handlePointerMoved()

        tapFeedbackTask?.cancel()
        withAnimation(.easeOut(duration: 0.12)) {
            tapPlaybackSymbol = nextSymbol
        }
        tapFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                tapPlaybackSymbol = nil
            }
        }
    }

    private func performDoubleTapFullScreenToggle() {
        tapFeedbackTask?.cancel()
        tapFeedbackTask = nil
        tapPlaybackSymbol = nil
        triggerToggleFullScreen()
    }

    private func triggerToggleFullScreen() {
        if let onToggleFullScreen {
            onToggleFullScreen()
        } else {
            guideViewModel.isFullScreen.toggle()
        }
    }

    private var moderationAlertTitle: String {
        switch pendingModeration {
        case .hideCreatorFromTheme:
            return Self.hideCreatorOptionTitle(creatorName: activeCreatorName, theme: guideViewModel.activeTheme) + "?"
        case .blockChannelGlobally:
            return Self.blockCreatorOptionTitle(creatorName: activeCreatorName) + "?"
        case .notInterested:
            return "Mark Video as Not Interested?"
        case nil:
            return ""
        }
    }

    private var moderationConfirmButtonTitle: String {
        switch pendingModeration {
        case .hideCreatorFromTheme: return "Hide Creator"
        case .blockChannelGlobally: return "Block Channel"
        case .notInterested: return "Not Interested"
        case nil: return "Confirm"
        }
    }

    private var moderationAlertMessage: String {
        switch pendingModeration {
        case .hideCreatorFromTheme:
            return "Upcoming slots from \"\(activeCreatorName)\" will be removed from this theme and replaced immediately. You can restore this creator anytime in Settings."
        case .blockChannelGlobally:
            return "\"\(activeCreatorName)\" will be hidden across every TubeGuide channel. You can undo immediately or unblock later in Settings."
        case .notInterested:
            return "This skips and dismisses \"\(activeVideoTitle)\" without blocking \"\(activeCreatorName)\"."
        case nil:
            return ""
        }
    }

    private func executePendingModeration() {
        guard let action = pendingModeration else { return }
        pendingModeration = nil
        switch action {
        case .hideCreatorFromTheme:
            if let onHideCreatorFromTheme {
                onHideCreatorFromTheme()
            } else {
                Task { await guideViewModel.hideCurrentCreatorFromTheme() }
            }
        case .blockChannelGlobally:
            if let onBlockChannelGlobally {
                onBlockChannelGlobally()
            } else {
                Task { await guideViewModel.blockCurrentChannelGlobally() }
            }
        case .notInterested:
            if let onDismissVideo {
                onDismissVideo()
            } else {
                Task { await guideViewModel.dismissCurrentVideo() }
            }
        }
    }

    // MARK: - Top Pill Bar

    private var topBarContainer: some View {
        HStack(alignment: .center, spacing: 8) {
            if let activeTheme = guideViewModel.activeTheme {
                ChannelBadgeView(theme: activeTheme, size: .compact, showName: false)
            }

            if !guideViewModel.settings.recordWatchHistory {
                Button {
                    if let onToggleRecordWatchHistory {
                        onToggleRecordWatchHistory()
                    } else {
                        Task { await guideViewModel.toggleRecordWatchHistory() }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("History Paused")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(BroadcastTheme.premiumGold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(BroadcastTheme.panelBackground.opacity(0.9))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(BroadcastTheme.premiumGold.opacity(0.65), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Watch history recording is paused. Click to resume recording watched videos.")
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                skipVideoButton
                audioNormBadgeButton
                speechEnhancementPillButton
                airPlayPillButton
                overflowMenuButton
                fullScreenToggleButton
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(BroadcastTheme.panelBackground.opacity(0.88))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(BroadcastTheme.hairlineBorder.opacity(0.95), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 22)
        .background(
            LinearGradient(
                colors: [
                    Color.black.opacity(0.72),
                    Color.black.opacity(0.28),
                    Color.clear
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        )
    }

    // 1. Skip Video (N) -> TubeGuide-only Skip Duration Popup (Skip Video / 30 Days / Forever)
    private var skipVideoButton: some View {
        Button {
            controller.setSkipMenuPresented(!controller.isSkipMenuPresented)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("Skip Video")
                    .font(.system(size: 11, weight: .semibold))
                keycapBadge("N")
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }
            .foregroundStyle(BroadcastTheme.textPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                pillBackground(
                    accent: controller.isSkipMenuPresented
                        ? BroadcastTheme.accentBlue.opacity(0.28)
                        : BroadcastTheme.elevatedPanel
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(guideViewModel.activeSlot == nil)
        .opacity(guideViewModel.activeSlot == nil ? 0.45 : 1.0)
        .help("Skip video in TubeGuide (Now, 30 Days, Forever, or Show Less from Channel)")
        .popover(isPresented: skipMenuBinding, arrowEdge: .bottom) {
            skipOptionsPopoverContent
        }
    }

    private var skipOptionsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("SKIP IN TUBEGUIDE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textMuted)
                Spacer()
                Text("TubeGuide Only")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.accentBlue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(BroadcastTheme.accentBlue.opacity(0.14), in: Capsule())
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)

            skipScopeRow(
                scope: .once,
                icon: "forward.end.fill",
                tint: BroadcastTheme.accentBlue
            )

            skipScopeRow(
                scope: .thirtyDays,
                icon: "calendar.badge.clock",
                tint: BroadcastTheme.premiumGold
            )

            skipScopeRow(
                scope: .forever,
                icon: "eye.slash.fill",
                tint: BroadcastTheme.liveRed
            )

            skipScopeRow(
                scope: .showLessFromChannel,
                icon: "arrow.down.circle.fill",
                tint: Color(hex: "#F97316")
            )

            Divider()
                .overlay(BroadcastTheme.hairlineBorder)
                .padding(.vertical, 2)

            Button {
                controller.setSkipMenuPresented(false)
                if let onMarkAsWatched {
                    onMarkAsWatched()
                } else {
                    Task { await guideViewModel.markCurrentVideoAsWatched() }
                }
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(hex: "#2ECC71"))
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mark as Watched (100%)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(hex: "#2ECC71"))
                        Text("Record 100% viewed in watch history and jump to the next video.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(hex: "#2ECC71").opacity(0.10))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("Only affects TubeGuide scheduling, never changes your YouTube account.")
                .font(.system(size: 10))
                .foregroundStyle(BroadcastTheme.textMuted)
                .padding(.horizontal, 8)
                .padding(.top, 2)
        }
        .padding(10)
        .frame(width: 290)
        .background(BroadcastTheme.panelBackground)
    }

    private func skipScopeRow(
        scope: VideoSkipScope,
        icon: String,
        tint: Color
    ) -> some View {
        Button {
            controller.setSkipMenuPresented(false)
            if let onSkipVideoWithScope {
                onSkipVideoWithScope(scope)
            } else if scope == .once, let onSkipVideo {
                onSkipVideo()
            } else {
                Task { await guideViewModel.skipCurrentVideo(scope: scope) }
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(scope.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            scope == .forever
                                ? BroadcastTheme.liveRed
                                : (scope == .showLessFromChannel ? Color(hex: "#F97316") : BroadcastTheme.textPrimary)
                        )
                    Text(
                        scope == .showLessFromChannel
                            ? "Skip this video and schedule \(activeCreatorName) much less often."
                            : scope.subtitle
                    )
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        scope == .forever
                            ? BroadcastTheme.liveRed.opacity(0.10)
                            : (scope == .showLessFromChannel ? Color(hex: "#F97316").opacity(0.10) : BroadcastTheme.elevatedPanel.opacity(0.75))
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // 2. Audio Norm Quick Toggle Badge + Live +X.X dB Telemetry Pill
    private var audioNormBadgeButton: some View {
        let mode = guideViewModel.activeAudioMode
        let isActive = mode != .off
        let badgeAccent: Color = {
            switch mode {
            case .off: return BroadcastTheme.textMuted
            case .standardBroadcast: return BroadcastTheme.accentBlue
            case .lateNightBoost: return BroadcastTheme.premiumGold
            case .attenuateOnly: return Color(hex: "#2ECC71")
            }
        }()

        return Button {
            if let onCycleAudioNorm {
                onCycleAudioNorm()
            } else {
                Task { await guideViewModel.cycleAudioNormalizationMode() }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isActive ? "waveform" : "speaker.slash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(badgeAccent)

                Text(mode.shortBadge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isActive ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)

                if isActive {
                    AudioNormGainPillLabel(
                        guideViewModel: guideViewModel,
                        isVisible: controller.isHUDVisible,
                        badgeAccent: badgeAccent
                    )
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(pillBackground(accent: isActive ? badgeAccent.opacity(0.16) : BroadcastTheme.elevatedPanel))
        }
        .buttonStyle(.plain)
        .help("\(mode.displayName) — Click or press Shift+A to cycle")
    }

    // 3. AI Voice Isolation & Dialogue Clarity Pill (Shift+V)
    private var speechEnhancementPillButton: some View {
        let mode = guideViewModel.activeSpeechEnhancementMode
        let isActive = mode != .off
        let accent: Color = {
            switch mode {
            case .off: return BroadcastTheme.textMuted
            case .voiceIsolation: return Color(hex: "#00CEC9")
            case .dialogueClarity: return Color(hex: "#2ECC71")
            }
        }()

        return Button {
            if let onCycleSpeechEnhancement {
                onCycleSpeechEnhancement()
            } else {
                Task { await guideViewModel.cycleSpeechEnhancementMode() }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isActive ? "person.wave.2.fill" : "person.wave.2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)

                Text(mode.shortBadge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isActive ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(pillBackground(accent: isActive ? accent.opacity(0.18) : BroadcastTheme.elevatedPanel))
        }
        .buttonStyle(.plain)
        .help("\(mode.displayName): \(mode.subtitle) (Shift+V)")
    }

    // 5. Compact AirPlay 2 Route Picker
    private var airPlayPillButton: some View {
        AirPlayRoutePickerView(
            isBordered: false,
            onWillBeginPresentingRoutes: {
                controller.setAirPlayMenuPresented(true)
            },
            onDidEndPresentingRoutes: {
                controller.setAirPlayMenuPresented(false)
            }
        )
        .frame(width: 24, height: 22)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(pillBackground(accent: BroadcastTheme.elevatedPanel))
        .help("AirPlay 2 Route Picker")
    }

    // 6. Overflow Menu (•••)
    private var overflowMenuButton: some View {
        Button {
            controller.setOverflowMenuPresented(!controller.isOverflowMenuPresented)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(BroadcastTheme.textPrimary)
                .frame(width: 26, height: 24)
                .background(
                    pillBackground(
                        accent: controller.isOverflowMenuPresented
                            ? BroadcastTheme.accentBlue.opacity(0.28)
                            : BroadcastTheme.elevatedPanel
                    )
                )
        }
        .buttonStyle(.plain)
        .help("More playback actions")
        .popover(isPresented: overflowMenuBinding, arrowEdge: .bottom) {
            overflowPopoverContent
        }
    }

    private var overflowPopoverContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            overflowRowButton(
                title: "Restart from 0:00",
                systemImage: "backward.end.fill",
                disabled: activeVideoId == nil
            ) {
                controller.setOverflowMenuPresented(false)
                if let onRestartFromBeginning {
                    onRestartFromBeginning()
                } else {
                    guideViewModel.restartCurrentVideoFromBeginning()
                }
            }

            overflowRowButton(
                title: "Mark as Watched (100%)",
                systemImage: "checkmark.circle.fill",
                tint: Color(hex: "#2ECC71"),
                disabled: activeVideoId == nil
            ) {
                controller.setOverflowMenuPresented(false)
                if let onMarkAsWatched {
                    onMarkAsWatched()
                } else {
                    Task { await guideViewModel.markCurrentVideoAsWatched() }
                }
            }

            overflowRowButton(
                title: guideViewModel.settings.recordWatchHistory
                    ? "Don't Record Watch History"
                    : "Record Watch History (Paused)",
                systemImage: guideViewModel.settings.recordWatchHistory
                    ? "eye.slash"
                    : "record.circle.fill",
                tint: guideViewModel.settings.recordWatchHistory
                    ? BroadcastTheme.textPrimary
                    : BroadcastTheme.premiumGold,
                disabled: false
            ) {
                controller.setOverflowMenuPresented(false)
                if let onToggleRecordWatchHistory {
                    onToggleRecordWatchHistory()
                } else {
                    Task { await guideViewModel.toggleRecordWatchHistory() }
                }
            }

            overflowRowButton(
                title: effectiveAllowReplay ? "Allow Replay: On" : "Toggle Allow Replay",
                systemImage: effectiveAllowReplay ? "checkmark.circle.fill" : "arrow.clockwise.circle",
                tint: effectiveAllowReplay ? BroadcastTheme.accentBlue : BroadcastTheme.textPrimary,
                disabled: activeVideoId == nil
            ) {
                guard let videoId = activeVideoId else { return }
                let nextValue = !effectiveAllowReplay
                localAllowReplay = nextValue
                controller.setOverflowMenuPresented(false)
                if let onToggleAllowReplay {
                    onToggleAllowReplay(videoId, nextValue)
                } else {
                    Task { await guideViewModel.setAllowReplay(videoId: videoId, allowReplay: nextValue) }
                }
            }

            Divider()
                .overlay(BroadcastTheme.hairlineBorder)
                .padding(.vertical, 2)

            overflowRowButton(
                title: "Open on YouTube",
                systemImage: "safari",
                disabled: activeVideoId == nil
            ) {
                guard let videoId = activeVideoId, let url = Self.youtubeWatchURL(for: videoId) else { return }
                controller.setOverflowMenuPresented(false)
                if let onOpenOnYouTube {
                    onOpenOnYouTube(url)
                } else {
                    NSWorkspace.shared.open(url)
                }
            }

            overflowRowButton(
                title: copiedFeedback ? "Copied Video URL" : "Copy Video URL",
                systemImage: copiedFeedback ? "checkmark" : "doc.on.doc",
                tint: copiedFeedback ? Color(hex: "#2ECC71") : BroadcastTheme.textPrimary,
                disabled: activeVideoId == nil
            ) {
                guard let videoId = activeVideoId, let url = Self.youtubeWatchURL(for: videoId) else { return }
                copiedFeedback = true
                controller.setOverflowMenuPresented(false)
                if let onCopyVideoURL {
                    onCopyVideoURL(url.absoluteString)
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            }

            Divider()
                .overlay(BroadcastTheme.hairlineBorder)
                .padding(.vertical, 2)

            // Nested Channel & Video Moderation Options (each action requires confirmation)
            Button {
                controller.setBlockMenuPresented(!controller.isBlockMenuPresented)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.slash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.premiumGold)
                        .frame(width: 16)
                    Text("Don't Show / Channel Options")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Spacer()
                    Image(systemName: controller.isBlockMenuPresented ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(activeVideoId == nil)
            .opacity(activeVideoId == nil ? 0.45 : 1.0)

            if controller.isBlockMenuPresented {
                VStack(alignment: .leading, spacing: 4) {
                    overflowRowButton(
                        title: "Not Interested (This Video)…",
                        systemImage: "hand.thumbsdown",
                        tint: BroadcastTheme.textSecondary,
                        disabled: activeVideoId == nil
                    ) {
                        controller.setBlockMenuPresented(false)
                        controller.setOverflowMenuPresented(false)
                        pendingModeration = .notInterested
                    }

                    overflowRowButton(
                        title: Self.hideCreatorOptionTitle(creatorName: activeCreatorName, theme: guideViewModel.activeTheme) + "…",
                        systemImage: "eye.slash",
                        tint: BroadcastTheme.premiumGold,
                        disabled: activeVideoId == nil
                    ) {
                        controller.setBlockMenuPresented(false)
                        controller.setOverflowMenuPresented(false)
                        pendingModeration = .hideCreatorFromTheme
                    }

                    overflowRowButton(
                        title: Self.blockCreatorOptionTitle(creatorName: activeCreatorName) + "…",
                        systemImage: "nosign",
                        tint: BroadcastTheme.liveRed,
                        disabled: activeVideoId == nil
                    ) {
                        controller.setBlockMenuPresented(false)
                        controller.setOverflowMenuPresented(false)
                        pendingModeration = .blockChannelGlobally
                    }
                }
                .padding(.leading, 12)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(BroadcastTheme.surfaceBackground.opacity(0.65))
                )
            }
        }
        .padding(8)
        .frame(width: controller.isBlockMenuPresented ? 310 : 250)
        .background(BroadcastTheme.panelBackground)
    }

    private func overflowRowButton(
        title: String,
        systemImage: String,
        tint: Color = BroadcastTheme.textPrimary,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tint)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1.0)
    }

    // 7. Full Screen (F or Double-Click) Toggle Button
    private var fullScreenToggleButton: some View {
        Button {
            clickDisambiguator.cancel()
            triggerToggleFullScreen()
        } label: {
            HStack(spacing: 4) {
                Image(
                    systemName: guideViewModel.isFullScreen
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right"
                )
                .font(.system(size: 11, weight: .semibold))
                keycapBadge("F")
            }
            .foregroundStyle(BroadcastTheme.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(pillBackground(accent: BroadcastTheme.elevatedPanel))
        }
        .buttonStyle(.plain)
        .help(
            guideViewModel.isFullScreen
                ? "Exit Full Screen (F or Double-Click)"
                : "Enter Full Screen (F or Double-Click)"
        )
    }

    // MARK: - Prompted SponsorBlock Skip Pill

    private func sponsorPromptPill(for segment: SponsorSegment) -> some View {
        let categoryColor = BroadcastTheme.sponsorColor(for: segment.category)
        return Button {
            if let onConfirmSponsorSkip {
                onConfirmSponsorSkip(segment)
            } else {
                guideViewModel.pendingSponsorPrompt = nil
            }
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(categoryColor)
                    .frame(width: 8, height: 8)

                Text(Self.sponsorPromptLabel(for: segment))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)

                Image(systemName: "forward.frame.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(categoryColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                Capsule(style: .continuous)
                    .fill(BroadcastTheme.panelBackground.opacity(0.94))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(categoryColor.opacity(0.85), lineWidth: 1.2)
            )
            .shadow(color: Color.black.opacity(0.55), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.sponsorPromptLabel(for: segment))
    }

    // MARK: - Chrome Helpers

    private func pillBackground(accent: Color) -> some View {
        Capsule(style: .continuous)
            .fill(accent)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(BroadcastTheme.hairlineBorder.opacity(0.8), lineWidth: 0.75)
            )
    }

    private func keycapBadge(_ key: String) -> some View {
        Text(key)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(BroadcastTheme.textSecondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(BroadcastTheme.surfaceBackground.opacity(0.9))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 0.5)
            )
    }
}

private struct AudioNormGainPillLabel: View {
    let guideViewModel: GuideViewModel
    let isVisible: Bool
    let badgeAccent: Color

    var body: some View {
        let gainText = isVisible
            ? PlayerHoverHUDOverlay.formatAudioGainTelemetry(gainDb: guideViewModel.telemetry.loudnessGainDb)
            : "+0.0 dB"
        Text(gainText)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(badgeAccent)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule(style: .continuous)
                    .fill(badgeAccent.opacity(0.18))
            )
    }
}

private struct PointerHoverTrackingModifier: ViewModifier {
    let enabled: Bool
    let controller: HoverHUDController

    func body(content: Content) -> some View {
        if enabled {
            content.onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    controller.handlePointerMoved(to: location)
                case .ended:
                    controller.handlePointerExited()
                }
            }
        } else {
            content
        }
    }
}

/// Compact translucent on-video volume slider pill with mute/unmute toggle and percentage readout.
/// Shared by both Split-Deck (`PlayerHoverHUDOverlay`) and Full Screen (`FullScreenPlayerView`).
public struct PlayerVolumeControlPill: View {
    public let volume: Double
    public let isMuted: Bool
    public let onSetVolume: (Double) -> Void
    public let onToggleMute: () -> Void
    public let onDraggingChanged: ((Bool) -> Void)?

    private var isDraggingState = State<Bool>(initialValue: false)

    private var isDragging: Bool {
        get { isDraggingState.wrappedValue }
        nonmutating set { isDraggingState.wrappedValue = newValue }
    }

    public init(
        volume: Double,
        isMuted: Bool,
        onSetVolume: @escaping (Double) -> Void,
        onToggleMute: @escaping () -> Void,
        onDraggingChanged: ((Bool) -> Void)? = nil
    ) {
        self.volume = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        self.isMuted = isMuted
        self.onSetVolume = onSetVolume
        self.onToggleMute = onToggleMute
        self.onDraggingChanged = onDraggingChanged
    }

    /// Pure testable helper selecting the SF Symbol for the given volume & mute state.
    public nonisolated static func speakerSymbolName(volume: Double, isMuted: Bool) -> String {
        let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        if isMuted || clamped <= 0.001 {
            return "speaker.slash.fill"
        } else if clamped <= 0.33 {
            return "speaker.wave.1.fill"
        } else if clamped <= 0.66 {
            return "speaker.wave.2.fill"
        } else {
            return "speaker.wave.3.fill"
        }
    }

    /// Pure testable helper formatting volume as a concise percentage label (e.g., `"75%"`, `"0%"`).
    public nonisolated static func formattedPercentage(volume: Double, isMuted: Bool) -> String {
        if isMuted { return "0%" }
        let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        let percent = Int((clamped * 100.0).rounded())
        return "\(percent)%"
    }

    private var displayedFraction: Double {
        isMuted ? 0.0 : volume
    }

    public var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleMute) {
                Image(systemName: Self.speakerSymbolName(volume: volume, isMuted: isMuted))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isMuted || volume <= 0.001 ? BroadcastTheme.liveRed : BroadcastTheme.textPrimary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isMuted ? "Unmute (M)" : "Mute (M)")
            .accessibilityLabel(isMuted ? "Unmute video" : "Mute video")

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let fillWidth = width * CGFloat(displayedFraction)
                let thumbDiameter: CGFloat = isDragging ? 13 : 11
                let clampedThumbX = min(
                    max(thumbDiameter / 2, fillWidth),
                    max(thumbDiameter / 2, width - (thumbDiameter / 2))
                )

                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.24))
                        .frame(height: 4)

                    Capsule(style: .continuous)
                        .fill(isMuted ? BroadcastTheme.textMuted : BroadcastTheme.accentBlue)
                        .frame(width: max(0, fillWidth), height: 4)

                    Circle()
                        .fill(Color.white)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .shadow(color: Color.black.opacity(0.45), radius: 2, y: 1)
                        .position(x: clampedThumbX, y: geo.size.height / 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                onDraggingChanged?(true)
                            }
                            let fraction = Double(min(max(0, value.location.x / width), 1))
                            onSetVolume(fraction)
                        }
                        .onEnded { value in
                            let fraction = Double(min(max(0, value.location.x / width), 1))
                            onSetVolume(fraction)
                            isDragging = false
                            onDraggingChanged?(false)
                        }
                )
            }
            .frame(width: 86, height: 22)
            .accessibilityLabel("Video volume slider")
            .accessibilityValue(Self.formattedPercentage(volume: volume, isMuted: isMuted))

            Text(Self.formattedPercentage(volume: volume, isMuted: isMuted))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(isMuted ? BroadcastTheme.textMuted : BroadcastTheme.textSecondary)
                .frame(width: 32, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(BroadcastTheme.panelBackground.opacity(0.88))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder.opacity(0.95), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
        .onDisappear {
            if isDragging {
                isDragging = false
                onDraggingChanged?(false)
            }
        }
    }
}

/// Compact translucent Closed Captions (CC) on/off toggle pill for the player bottom bar.
public struct PlayerCaptionsTogglePill: View {
    public let isEnabled: Bool
    public let onToggle: () -> Void

    public init(isEnabled: Bool, onToggle: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.onToggle = onToggle
    }

    public var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 4) {
                Image(systemName: isEnabled ? "captions.bubble.fill" : "captions.bubble")
                    .font(.system(size: 11, weight: .semibold))
                Text("CC")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(isEnabled ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        isEnabled
                            ? BroadcastTheme.accentBlue.opacity(0.88)
                            : BroadcastTheme.panelBackground.opacity(0.88)
                    )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isEnabled
                            ? BroadcastTheme.accentBlue
                            : BroadcastTheme.hairlineBorder.opacity(0.95),
                        lineWidth: 1
                    )
            )
            .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .help(isEnabled ? "Turn Closed Captions Off (C)" : "Turn Closed Captions On (C)")
        .accessibilityLabel(isEnabled ? "Closed captions on" : "Closed captions off")
    }
}

/// Compact translucent Subscribe / Subscribed pill button shown right on the video player.
public struct PlayerSubscribePillButton: View {
    public let channelTitle: String
    public let isSubscribed: Bool
    public let isBusy: Bool
    public let onToggle: () -> Void

    public init(
        channelTitle: String,
        isSubscribed: Bool,
        isBusy: Bool = false,
        onToggle: @escaping () -> Void
    ) {
        self.channelTitle = channelTitle
        self.isSubscribed = isSubscribed
        self.isBusy = isBusy
        self.onToggle = onToggle
    }

    public var body: some View {
        let safeTitle = channelTitle.isEmpty ? "Channel" : channelTitle
        return Button(action: onToggle) {
            HStack(spacing: 5) {
                Image(systemName: isSubscribed ? "checkmark.circle.fill" : "plus.circle.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(isSubscribed ? Color(hex: "#2ECC71") : Color.white)
                Text(isSubscribed ? "Subscribed" : "Subscribe")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        isSubscribed
                            ? BroadcastTheme.panelBackground.opacity(0.90)
                            : BroadcastTheme.liveRed.opacity(0.90)
                    )
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isSubscribed
                            ? Color(hex: "#2ECC71").opacity(0.65)
                            : BroadcastTheme.liveRed,
                        lineWidth: 1
                    )
            )
            .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .opacity(isBusy ? 0.6 : 1.0)
        .help(isSubscribed ? "Unsubscribe from \(safeTitle)" : "Subscribe to \(safeTitle)")
        .accessibilityLabel(isSubscribed ? "Unsubscribe from \(safeTitle)" : "Subscribe to \(safeTitle)")
    }
}

/// Compact translucent Thumbs Up / Thumbs Down pill shown right on the video player overlay.
public struct PlayerVideoRatingPill: View {
    public let rating: VideoRating
    public let isBusy: Bool
    public let onSelectRating: (VideoRating) -> Void

    public init(
        rating: VideoRating,
        isBusy: Bool = false,
        onSelectRating: @escaping (VideoRating) -> Void
    ) {
        self.rating = rating
        self.isBusy = isBusy
        self.onSelectRating = onSelectRating
    }

    public var body: some View {
        let isLiked = rating == .like
        let isDisliked = rating == .dislike

        return HStack(spacing: 0) {
            Button {
                onSelectRating(.like)
            } label: {
                Image(systemName: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isLiked ? Color(hex: "#2ECC71") : BroadcastTheme.textSecondary)
                    .padding(.leading, 10)
                    .padding(.trailing, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isLiked ? "Remove Thumbs Up on YouTube" : "Thumbs Up (Like on YouTube)")
            .accessibilityLabel(isLiked ? "Remove thumbs up" : "Thumbs up")

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder.opacity(0.95))
                .frame(width: 1, height: 14)

            Button {
                onSelectRating(.dislike)
            } label: {
                Image(systemName: isDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isDisliked ? BroadcastTheme.liveRed : BroadcastTheme.textSecondary)
                    .padding(.leading, 8)
                    .padding(.trailing, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isDisliked ? "Remove Thumbs Down on YouTube" : "Thumbs Down (Dislike on YouTube)")
            .accessibilityLabel(isDisliked ? "Remove thumbs down" : "Thumbs down")
        }
        .background(
            Capsule(style: .continuous)
                .fill(BroadcastTheme.panelBackground.opacity(0.88))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    isLiked
                        ? Color(hex: "#2ECC71").opacity(0.75)
                        : (isDisliked
                            ? BroadcastTheme.liveRed.opacity(0.75)
                            : BroadcastTheme.hairlineBorder.opacity(0.95)),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
        .disabled(isBusy)
        .opacity(isBusy ? 0.6 : 1.0)
    }
}
