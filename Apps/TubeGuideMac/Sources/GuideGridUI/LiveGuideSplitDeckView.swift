import Observation
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

// MARK: - EPG Program Context Actions

/// Right-click context menu actions exposed on every EPG grid program cell.
public enum EPGSlotContextAction: Sendable, Equatable, Hashable {
    case playNow
    case swapWithCurrent
    case startFromBeginning
    case skipVideo
    case skipVideo30Days
    case skipVideoForever
    case showLessFromChannel
    case markAsWatched
    case allowReplay
    case hideCreatorFromTheme
    case blockChannelGlobally
}

// MARK: - Horizontal Scroll Offset Preference Key

private struct EPGHorizontalOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Program Hover Dwell Controller

/// Delays showing the timeline program description popover until the pointer dwells on a
/// program cell for ~1 second, avoiding flashing popovers while sweeping across the guide.
@MainActor
@Observable
public final class ProgramHoverDelayController {
    public static let defaultHoverDelaySec: Double = 1.0

    public struct HoveredPreview: Equatable {
        public let slot: EnrichedEPGSlot
        public let theme: Theme
        public let cellFrame: CGRect

        public init(slot: EnrichedEPGSlot, theme: Theme, cellFrame: CGRect) {
            self.slot = slot
            self.theme = theme
            self.cellFrame = cellFrame
        }
    }

    public private(set) var activePreview: HoveredPreview?

    @ObservationIgnored private let hoverDelaySec: Double
    @ObservationIgnored private var pendingKey: String?
    @ObservationIgnored private var pendingTask: Task<Void, Never>?

    public init(hoverDelaySec: Double = ProgramHoverDelayController.defaultHoverDelaySec) {
        self.hoverDelaySec = max(0, hoverDelaySec)
    }

    deinit {
        pendingTask?.cancel()
    }

    public func beginHover(slot: EnrichedEPGSlot, theme: Theme, cellFrame: CGRect) {
        let key = Self.key(for: slot)
        if activePreview.map({ Self.key(for: $0.slot) }) == key {
            return
        }
        pendingTask?.cancel()
        pendingTask = nil
        if activePreview != nil {
            activePreview = nil
        }
        pendingKey = key
        let delaySec = hoverDelaySec
        let preview = HoveredPreview(slot: slot, theme: theme, cellFrame: cellFrame)
        if delaySec <= 0 {
            activePreview = preview
            return
        }
        pendingTask = Task { [weak self] in
            let nanos = UInt64((delaySec * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self, self.pendingKey == key else { return }
            self.pendingTask = nil
            withAnimation(.easeOut(duration: 0.12)) {
                self.activePreview = preview
            }
        }
    }

    public func endHover(for slot: EnrichedEPGSlot) {
        let key = Self.key(for: slot)
        if pendingKey == key {
            pendingKey = nil
            pendingTask?.cancel()
            pendingTask = nil
        }
        if activePreview.map({ Self.key(for: $0.slot) }) == key {
            activePreview = nil
        }
    }

    public func cancelAll() {
        pendingKey = nil
        pendingTask?.cancel()
        pendingTask = nil
        if activePreview != nil {
            activePreview = nil
        }
    }

    private static func key(for slot: EnrichedEPGSlot) -> String {
        "\(slot.slot.themeId)|\(slot.video.videoId)|\(slot.slot.startTime)"
    }
}

// MARK: - Live Guide Split-Deck View (Section 7.2)

/// macOS Split-Deck Live Guide (Section 7.2):
/// - **Top Deck (~45% height):** Left `16:9` embedded player container + `SponsorBlockScrubBar`,
///   and right *Now Airing* telemetry card with `Next up`, live audio gain telemetry badge,
///   and live SponsorBlock skip log.
/// - **Bottom Deck (~55% height):** Sticky 30-minute time ruler with `LIVE: HH:MM PM` pill &
///   vertical red playhead (`#E53935`), sticky `190 pt` left channel column, virtualized (`LazyVStack`)
///   horizontally scrollable program cells with right-click curation menu, and translucent 2-digit
///   numeric channel tune OSD pill (`CH 04`).
public struct LiveGuideSplitDeckView<PlayerSurface: View>: View {
    public static var rulerHeight: CGFloat { 36 }
    public static var channelRowHeight: CGFloat { 64 }

    private static var deckSpaceName: String { "TubeGuideSplitDeckSpace" }
    private static var horizontalSpaceName: String { "TubeGuideEPGHorizontalSpace" }
    private static var liveAnchorID: String { "TubeGuideEPGLiveAnchor" }

    public let guideViewModel: GuideViewModel
    public let onSeek: (Double) -> Void
    public let onToggleAudioNormalization: (() -> Void)?
    public let onMarkCurrentAsWatched: (() -> Void)?
    public let onSlotAction: ((EPGSlotContextAction, EnrichedEPGSlot) -> Void)?
    public let onRegenerateChannel: ((Theme) -> Void)?
    public let onOpenSetup: (() -> Void)?
    public let timeZone: TimeZone

    private let playerSurface: () -> PlayerSurface

    private struct PendingSlotModeration: Equatable {
        let action: EPGSlotContextAction
        let slot: EnrichedEPGSlot
    }

    // Explicit `DynamicProperty` storage avoids SwiftUI macro dependencies under CLT SDKs.
    private var scrollTrackerState = State<EPGScrollTracker>(initialValue: EPGScrollTracker())
    private var didInitialLiveScrollState = State<Bool>(initialValue: false)
    private var pendingSlotModerationState = State<PendingSlotModeration?>(initialValue: nil)
    private var hoverControllerState = State<ProgramHoverDelayController>(initialValue: ProgramHoverDelayController())

    private var scrollTracker: EPGScrollTracker {
        scrollTrackerState.wrappedValue
    }

    private var didInitialLiveScroll: Bool {
        get { didInitialLiveScrollState.wrappedValue }
        nonmutating set { didInitialLiveScrollState.wrappedValue = newValue }
    }

    private var pendingSlotModeration: PendingSlotModeration? {
        get { pendingSlotModerationState.wrappedValue }
        nonmutating set { pendingSlotModerationState.wrappedValue = newValue }
    }

    private var hoverController: ProgramHoverDelayController {
        hoverControllerState.wrappedValue
    }

    private var slotModerationAlertBinding: Binding<Bool> {
        Binding(
            get: { pendingSlotModeration != nil },
            set: { isPresented in
                if !isPresented {
                    pendingSlotModeration = nil
                }
            }
        )
    }

    public init(
        guideViewModel: GuideViewModel,
        timeZone: TimeZone = .current,
        onSeek: @escaping (Double) -> Void = { _ in },
        onToggleAudioNormalization: (() -> Void)? = nil,
        onMarkCurrentAsWatched: (() -> Void)? = nil,
        onSlotAction: ((EPGSlotContextAction, EnrichedEPGSlot) -> Void)? = nil,
        onRegenerateChannel: ((Theme) -> Void)? = nil,
        onOpenSetup: (() -> Void)? = nil,
        @ViewBuilder playerSurface: @escaping () -> PlayerSurface
    ) {
        self.guideViewModel = guideViewModel
        self.timeZone = timeZone
        self.onSeek = onSeek
        self.onToggleAudioNormalization = onToggleAudioNormalization
        self.onMarkCurrentAsWatched = onMarkCurrentAsWatched
        self.onSlotAction = onSlotAction
        self.onRegenerateChannel = onRegenerateChannel
        self.onOpenSetup = onOpenSetup
        self.playerSurface = playerSurface
    }

    public var body: some View {
        GeometryReader { geometry in
            let totalHeight = max(geometry.size.height, 500)
            let topDeckHeight = max(230, min(totalHeight * 0.45, totalHeight - 250))

            VStack(spacing: 0) {
                // Isolated Top Deck subview: observes 1 Hz live telemetry for scrub bar & clock
                // without invalidating the bottom EPG timeline grid.
                LiveGuideTopDeckView(
                    guideViewModel: guideViewModel,
                    timeZone: timeZone,
                    availableHeight: topDeckHeight,
                    availableWidth: geometry.size.width,
                    onSeek: onSeek,
                    onToggleAudioNormalization: handleToggleAudioNormalization,
                    onMarkCurrentAsWatched: handleMarkCurrentAsWatched,
                    onSwapSlot: { slot in
                        dispatchSlotAction(.swapWithCurrent, slot: slot)
                    },
                    playerSurface: playerSurface
                )
                .frame(height: topDeckHeight)

                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(height: 1)

                // Bottom EPG Deck refreshes on a calm 30s clock tick (or on explicit guide/channel
                // mutations), completely decoupled from 1 Hz playback telemetry ticks.
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    let nowUnix = guideViewModel.nowUnix
                    let window = GuideGridMath.makeFutureWindow(
                        now: nowUnix,
                        pointsPerMinute: guideViewModel.settings.epgZoomPointsPerMinute
                    )
                    let markers = GuideGridMath.halfHourMarkers(in: window)
                    let playheadX = GuideGridMath.playheadX(now: nowUnix, in: window)

                    bottomEPGDeck(
                        window: window,
                        markers: markers,
                        nowUnix: nowUnix,
                        playheadX: playheadX,
                        viewportWidth: max(0, geometry.size.width - BroadcastTheme.channelColumnWidth)
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .coordinateSpace(name: Self.deckSpaceName)
            .overlay(alignment: .topTrailing) {
                if !guideViewModel.numericTuneBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    numericTuneOSDPill
                        .padding(.top, 16)
                        .padding(.trailing, 20)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                        .zIndex(40)
                }
            }
            .overlay(alignment: .topLeading) {
                LiveGuideHoverPreviewLayer(
                    hoverController: hoverController,
                    containerSize: geometry.size,
                    cardBuilder: { hovered, cardWidth in
                        hoveredProgramPreviewCard(hovered, cardWidth: cardWidth)
                    }
                )
                .zIndex(35)
            }
            .onDisappear {
                hoverController.cancelAll()
            }
        }
        .background(BroadcastTheme.surfaceBackground)
        .alert(
            slotModerationAlertTitle,
            isPresented: slotModerationAlertBinding,
            actions: {
                Button("Cancel", role: .cancel) {
                    pendingSlotModeration = nil
                }
                Button(slotModerationConfirmTitle, role: .destructive) {
                    if let pending = pendingSlotModeration {
                        pendingSlotModeration = nil
                        dispatchSlotAction(pending.action, slot: pending.slot)
                    }
                }
            },
            message: {
                Text(slotModerationAlertMessage)
            }
        )
    }

    private var slotModerationAlertTitle: String {
        guard let pending = pendingSlotModeration else { return "" }
        switch pending.action {
        case .hideCreatorFromTheme:
            return "Hide \"\(pending.slot.channel.title)\" from This Theme?"
        case .blockChannelGlobally:
            return "Block \"\(pending.slot.channel.title)\" Globally?"
        default:
            return "Confirm Channel Action"
        }
    }

    private var slotModerationConfirmTitle: String {
        guard let pending = pendingSlotModeration else { return "Confirm" }
        switch pending.action {
        case .hideCreatorFromTheme: return "Hide Creator"
        case .blockChannelGlobally: return "Block Channel"
        default: return "Confirm"
        }
    }

    private var slotModerationAlertMessage: String {
        guard let pending = pendingSlotModeration else { return "" }
        switch pending.action {
        case .hideCreatorFromTheme:
            return "Upcoming slots from \"\(pending.slot.channel.title)\" will be removed from this channel only and replaced immediately."
        case .blockChannelGlobally:
            return "\"\(pending.slot.channel.title)\" will be blocked across all TubeGuide channels. You can unblock it later in Settings."
        default:
            return ""
        }
    }

    // MARK: - Bottom Deck (~55% Height): Virtualized EPG Grid

    @ViewBuilder
    private func bottomEPGDeck(
        window: TimelineWindow,
        markers: [Int],
        nowUnix: Int,
        playheadX: CGFloat,
        viewportWidth: CGFloat
    ) -> some View {
        ScrollViewReader { horizontalProxy in
            VStack(spacing: 0) {
                // Sticky Top Ruler Header Row
                HStack(spacing: 0) {
                    // Sticky 190 pt Corner Header with Live Red Pill Badge
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            horizontalProxy.scrollTo(Self.liveAnchorID, anchor: .leading)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 6, height: 6)

                            Text("LIVE: \(DurationFormatter.formatClockTime(unix: nowUnix, timeZone: timeZone))")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(BroadcastTheme.liveRed)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    }
                    .buttonStyle(.plain)
                    .frame(width: BroadcastTheme.channelColumnWidth, height: Self.rulerHeight)
                    .background(BroadcastTheme.panelBackground)
                    .accessibilityLabel("Jump to live time \(DurationFormatter.formatClockTime(unix: nowUnix, timeZone: timeZone))")

                    Rectangle()
                        .fill(BroadcastTheme.hairlineBorder)
                        .frame(width: 1, height: Self.rulerHeight)

                    // Sticky Synchronized Future-Only Time Ruler (`NOW` -> `+24h`)
                    // Isolated subview observes `scrollTracker.rulerOffsetX` without re-rendering grid rows.
                    StickyEPGRulerBar(
                        window: window,
                        markers: markers,
                        playheadX: playheadX,
                        timeZone: timeZone,
                        rulerHeight: Self.rulerHeight,
                        scrollTracker: scrollTracker
                    )
                }
                .frame(height: Self.rulerHeight)

                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(height: 1)

                // Vertically Scrollable Channel + Timeline Matrix
                if guideViewModel.themes.isEmpty {
                    let onlyHiddenWatchLater = guideViewModel.hasAnyActiveThemesInStore
                    VStack(spacing: 10) {
                        Image(systemName: onlyHiddenWatchLater ? "clock.badge.checkmark" : "tv")
                            .font(.system(size: 28))
                            .foregroundStyle(BroadcastTheme.textMuted)
                        Text(onlyHiddenWatchLater ? "Watch Later Queue Is Empty" : "No Active Channels Scheduled Yet")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Text(
                            onlyHiddenWatchLater
                                ? "Your Watch Later channel is automatically hidden while empty. Add videos to Watch Later on YouTube or activate another channel under Themes & Channels."
                                : "Sign in with Google OAuth to automatically import your YouTube subscriptions and build starter TV channels, or create custom channels under Themes & Channels."
                        )
                            .font(.system(size: 12))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                        if !onlyHiddenWatchLater, let onOpenSetup {
                            Button("Sign In & Sync Subscriptions") {
                                onOpenSetup()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BroadcastTheme.accentBlue)
                            .padding(.top, 4)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(BroadcastTheme.surfaceBackground)
                } else {
                    ScrollView(.vertical) {
                        HStack(alignment: .top, spacing: 0) {
                            // Sticky 190 pt Left Channel Column (Virtualized)
                            LazyVStack(spacing: 0) {
                                ForEach(guideViewModel.themes) { theme in
                                    channelColumnRow(theme)
                                        .frame(
                                            width: BroadcastTheme.channelColumnWidth,
                                            height: Self.channelRowHeight
                                        )
                                }
                            }
                            .frame(width: BroadcastTheme.channelColumnWidth)
                            .background(BroadcastTheme.panelBackground)

                            Rectangle()
                                .fill(BroadcastTheme.hairlineBorder)
                                .frame(width: 1)

                            // Horizontally Scrollable Virtualized Program Grid
                            ScrollView(.horizontal) {
                                ZStack(alignment: .topLeading) {
                                    // Coordinate space tracker synchronizing the sticky top ruler
                                    GeometryReader { proxy in
                                        Color.clear.preference(
                                            key: EPGHorizontalOffsetKey.self,
                                            value: proxy.frame(in: .named(Self.horizontalSpaceName)).minX
                                        )
                                    }
                                    .frame(width: 1, height: 1)

                                    // Anchor positioned at x = 0 (NOW) for instant jump-to-now
                                    Color.clear
                                        .frame(width: 1, height: 1)
                                        .id(Self.liveAnchorID)

                                    // Subtle 30-minute vertical grid guide lines rendered as lightweight
                                    // 1 pt hairlines instead of a 24h-wide Canvas (which would exceed
                                    // Metal's 16,384 px Retina 2D texture limit at wide EPG zoom levels).
                                    ForEach(markers, id: \.self) { marker in
                                        let x = GuideGridMath.xOffset(for: marker, in: window)
                                        Rectangle()
                                            .fill(BroadcastTheme.hairlineBorder.opacity(0.42))
                                            .frame(width: 1)
                                            .frame(maxHeight: .infinity)
                                            .offset(x: x)
                                            .allowsHitTesting(false)
                                    }

                                    // Virtualized Channel Program Rows (bucketed horizontal viewport culling
                                    // so scrolling or layout passes never trigger per-pixel full-grid rebuilds).
                                    let bucketOrigin = CGFloat(scrollTracker.cullBucket) * 400
                                    let visibleMinX = max(0, bucketOrigin - 800)
                                    let visibleMaxX = bucketOrigin + max(viewportWidth, 1600) + 1600
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(guideViewModel.themes) { theme in
                                            epgProgramRow(
                                                theme: theme,
                                                slots: guideViewModel.displaySlots(for: theme.themeId, at: nowUnix),
                                                window: window,
                                                nowUnix: nowUnix,
                                                visibleMinX: visibleMinX,
                                                visibleMaxX: visibleMaxX
                                            )
                                            .frame(width: window.totalWidth, height: Self.channelRowHeight)
                                        }
                                    }
                                    .frame(width: window.totalWidth, alignment: .leading)

                                    // Continuous Vertical Red Playhead Line (#E53935) spanning full grid height
                                    Rectangle()
                                        .fill(BroadcastTheme.liveRed)
                                        .frame(width: 2)
                                        .frame(maxHeight: .infinity)
                                        .offset(x: playheadX)
                                        .allowsHitTesting(false)
                                }
                                .frame(width: window.totalWidth, alignment: .leading)
                            }
                            .coordinateSpace(name: Self.horizontalSpaceName)
                            .onPreferenceChange(EPGHorizontalOffsetKey.self) { minX in
                                let scrolled = abs(scrollTracker.rulerOffsetX - minX.rounded()) > 2
                                scrollTracker.update(minX: minX)
                                if scrolled {
                                    hoverController.cancelAll()
                                }
                            }
                            .onAppear {
                                if !didInitialLiveScroll {
                                    didInitialLiveScroll = true
                                    horizontalProxy.scrollTo(Self.liveAnchorID, anchor: .leading)
                                }
                            }
                        }
                    }
                    .background(BroadcastTheme.surfaceBackground)
                }
            }
        }
    }

    // MARK: - Sticky Left Channel Row (190 pt)

    private func channelColumnRow(_ theme: Theme) -> some View {
        let isActiveTheme = theme.themeId == guideViewModel.activeThemeId
        let themeColor = Color(hex: theme.colorHex)

        return Button {
            Task {
                await guideViewModel.selectTheme(theme.themeId)
            }
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(isActiveTheme ? themeColor : Color.clear)
                        .frame(width: 3, height: 34)

                    ChannelThemeIconView(
                        theme: theme,
                        size: 30,
                        cornerRadius: 7,
                        showBorder: true
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            ChannelBadgeView(theme: theme, size: .compact, showIcon: false)

                            if isActiveTheme {
                                Circle()
                                    .fill(BroadcastTheme.liveRed)
                                    .frame(width: 6, height: 6)
                            }
                        }

                        Text(theme.name)
                            .font(.system(size: 12, weight: isActiveTheme ? .semibold : .medium))
                            .foregroundStyle(isActiveTheme ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(isActiveTheme ? BroadcastTheme.elevatedPanel : BroadcastTheme.panelBackground)

                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(height: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Channel \(theme.formattedChannelNumber), \(theme.name)")
        .contextMenu {
            Button {
                if let onRegenerateChannel {
                    onRegenerateChannel(theme)
                } else {
                    Task {
                        await guideViewModel.regenerateChannel(themeId: theme.themeId)
                    }
                }
            } label: {
                Label("Regenerate Channel Lineup", systemImage: "shuffle")
            }
        }
    }

    // MARK: - Horizontally Positioned Program Row

    private func epgProgramRow(
        theme: Theme,
        slots: [EnrichedEPGSlot],
        window: TimelineWindow,
        nowUnix: Int,
        visibleMinX: CGFloat,
        visibleMaxX: CGFloat
    ) -> some View {
        let isActiveTheme = theme.themeId == guideViewModel.activeThemeId

        return VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                (isActiveTheme ? BroadcastTheme.elevatedPanel.opacity(0.28) : Color.clear)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                let visibleOrdered = slots
                    .filter { $0.slot.endTime > $0.slot.startTime && $0.slot.endTime > window.startUnix && $0.slot.startTime < window.endUnix }
                    .sorted { lhs, rhs in
                        if lhs.slot.startTime != rhs.slot.startTime {
                            return lhs.slot.startTime < rhs.slot.startTime
                        }
                        return lhs.video.videoId < rhs.video.videoId
                    }
                ForEach(Array(visibleOrdered.enumerated()), id: \.element.video.videoId) { idx, enriched in
                    let nextSlotStartX: CGFloat? = (idx + 1 < visibleOrdered.count)
                        ? GuideGridMath.xOffset(
                            for: max(visibleOrdered[idx + 1].slot.startTime, window.startUnix),
                            in: window
                        )
                        : nil
                    if let frame = GuideGridMath.slotFrame(
                        for: enriched.slot,
                        in: window,
                        maxEndX: nextSlotStartX
                    ),
                       frame.x + frame.width >= visibleMinX,
                       frame.x <= visibleMaxX {
                        let cellWidth = max(4, frame.width - 3)
                        epgProgramCell(
                            enriched: enriched,
                            theme: theme,
                            nowUnix: nowUnix
                        )
                        .frame(width: cellWidth, height: Self.channelRowHeight - 9)
                        .offset(x: frame.x + 1.5, y: 4)
                    }
                }
            }
            .frame(width: window.totalWidth, height: Self.channelRowHeight - 1, alignment: .topLeading)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 1)
        }
    }

    // MARK: - Individual Program Cell

    private func epgProgramCell(
        enriched: EnrichedEPGSlot,
        theme: Theme,
        nowUnix: Int
    ) -> some View {
        let isSelected = guideViewModel.activeSlot?.video.videoId == enriched.video.videoId
            && guideViewModel.activeSlot?.slot.themeId == enriched.slot.themeId
        let isAiring = isSelected || (theme.themeId == guideViewModel.activeThemeId && enriched.slot.isAiring(at: nowUnix))
        let isPast = theme.themeId == guideViewModel.activeThemeId && enriched.slot.endTime <= nowUnix
        let themeColor = Color(hex: theme.colorHex)
        let visibleSegments = guideViewModel.settings.visibleSponsorSegments(in: enriched.segments)
        let hasSegments = !visibleSegments.isEmpty
        let primarySegmentCategory = visibleSegments.first?.category ?? .sponsor

        let backgroundFill: Color = {
            if isSelected {
                return themeColor.opacity(0.22)
            }
            if isAiring {
                return BroadcastTheme.elevatedPanel
            }
            if isPast {
                return BroadcastTheme.panelBackground.opacity(0.6)
            }
            return BroadcastTheme.panelBackground
        }()

        let borderColor: Color = {
            if isSelected {
                return themeColor
            }
            if isAiring {
                return BroadcastTheme.liveRed.opacity(0.85)
            }
            return BroadcastTheme.hairlineBorder
        }()

        let borderWidth: CGFloat = (isSelected || isAiring) ? 1.5 : 1.0

        return GeometryReader { cellGeo in
            Button {
                hoverController.cancelAll()
                dispatchSlotAction(.swapWithCurrent, slot: enriched)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if isAiring {
                            Circle()
                                .fill(BroadcastTheme.liveRed)
                                .frame(width: 5, height: 5)
                        }

                        Text(enriched.video.title)
                            .font(.system(size: 12, weight: (isSelected || isAiring) ? .bold : .semibold))
                            .foregroundStyle(isPast ? BroadcastTheme.textSecondary : BroadcastTheme.textPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 2)

                        if hasSegments {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(BroadcastTheme.sponsorColor(for: primarySegmentCategory))
                                    .frame(width: 5, height: 5)
                                Text("SB")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.sponsorColor(for: primarySegmentCategory))
                            }
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(BroadcastTheme.sponsorColor(for: primarySegmentCategory).opacity(0.16))
                            )
                            .accessibilityLabel("\(visibleSegments.count) SponsorBlock segments")
                        }
                    }

                    HStack(spacing: 6) {
                        Text(enriched.channel.title)
                            .font(.system(size: 11))
                            .foregroundStyle(isPast ? BroadcastTheme.textMuted : BroadcastTheme.textSecondary)
                            .lineLimit(1)

                        Spacer(minLength: 2)

                        if isSelected {
                            ActiveSlotRemainingLabel(
                                guideViewModel: guideViewModel,
                                slot: enriched,
                                accentColor: themeColor
                            )
                        } else if let remaining = guideViewModel.nonActiveRemainingSeconds(for: enriched) {
                            Text("\(DurationFormatter.formatDuration(remaining)) left")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.accentBlue)
                                .lineLimit(1)
                        } else {
                            Text(DurationFormatter.formatDuration(enriched.video.effectiveDurationSec))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textMuted)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(backgroundFill)
                )
                .overlay(alignment: .bottomLeading) {
                    if isSelected {
                        ActiveSlotProgressBar(
                            guideViewModel: guideViewModel,
                            slot: enriched,
                            accentColor: themeColor
                        )
                    } else if let progress = guideViewModel.nonActiveProgressFraction(for: enriched), progress > 0 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle()
                                    .fill(Color.white.opacity(0.10))
                                Rectangle()
                                    .fill(BroadcastTheme.accentBlue)
                                    .frame(width: max(2, geo.size.width * progress))
                            }
                        }
                        .frame(height: 2.5)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: borderWidth)
                )
                .clipped()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovering in
                if isHovering {
                    let frameInDeck = cellGeo.frame(in: .named(Self.deckSpaceName))
                    hoverController.beginHover(
                        slot: enriched,
                        theme: theme,
                        cellFrame: frameInDeck
                    )
                } else {
                    hoverController.endHover(for: enriched)
                }
            }
            .contextMenu {
            Button {
                dispatchSlotAction(.playNow, slot: enriched)
            } label: {
                Label("Play Now", systemImage: "play.fill")
            }

            Button {
                dispatchSlotAction(.startFromBeginning, slot: enriched)
            } label: {
                Label("Start from 0:00", systemImage: "backward.end.fill")
            }

            Divider()

            Button {
                dispatchSlotAction(.skipVideo, slot: enriched)
            } label: {
                Label("Skip Video", systemImage: "forward.end.fill")
            }

            Button {
                dispatchSlotAction(.skipVideo30Days, slot: enriched)
            } label: {
                Label("Skip for 30 Days", systemImage: "calendar.badge.clock")
            }

            Button(role: .destructive) {
                dispatchSlotAction(.skipVideoForever, slot: enriched)
            } label: {
                Label("Skip Forever", systemImage: "eye.slash.fill")
            }

            Button {
                dispatchSlotAction(.showLessFromChannel, slot: enriched)
            } label: {
                Label("Show Less from This Channel", systemImage: "arrow.down.circle")
            }

            Divider()

            Button {
                dispatchSlotAction(.markAsWatched, slot: enriched)
            } label: {
                Label("Mark as Watched (100%)", systemImage: "checkmark.circle.fill")
            }

            Button {
                dispatchSlotAction(.allowReplay, slot: enriched)
            } label: {
                Label("Allow Replay", systemImage: "arrow.counterclockwise")
            }

            Divider()

            Menu {
                Button {
                    pendingSlotModeration = PendingSlotModeration(
                        action: .hideCreatorFromTheme,
                        slot: enriched
                    )
                } label: {
                    Label("Hide Creator from Theme…", systemImage: "eye.slash")
                }

                Button(role: .destructive) {
                    pendingSlotModeration = PendingSlotModeration(
                        action: .blockChannelGlobally,
                        slot: enriched
                    )
                } label: {
                    Label("Block Channel Globally…", systemImage: "hand.raised.fill")
                }
            } label: {
                Label("Don't Show / Channel Options", systemImage: "hand.raised.slash")
            }
        }
        }
    }

    // MARK: - Single Anchored Hover Preview Card (Below & Right of Hovered Video)

    private func hoveredProgramPreviewCard(_ hovered: ProgramHoverDelayController.HoveredPreview, cardWidth: CGFloat) -> some View {
        let slot = hovered.slot
        let themeColor = Color(hex: hovered.theme.colorHex)
        let cleanedDesc = (slot.video.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ChannelBadgeView(theme: hovered.theme, size: .compact)

                Text(slot.channel.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                    .lineLimit(1)

                if let badge = slot.provenanceBadge, !badge.isEmpty {
                    let pillColor = Self.provenanceAccentColor(for: slot.provenanceStyle)
                    Text(badge)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(pillColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(pillColor.opacity(0.14), in: Capsule())
                }

                if let age = VideoPublishAgeFormatter.format(
                    publishedAt: slot.video.publishedAt,
                    now: guideViewModel.nowUnix,
                    timeZone: timeZone
                ) {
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
                    Text(age.label)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(age.isNew ? Color(hex: "#34D399") : BroadcastTheme.textMuted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Spacer(minLength: 6)

                Text(
                    "\(DurationFormatter.formatClockTime(unix: slot.slot.startTime, timeZone: timeZone)) • \(DurationFormatter.formatDuration(slot.video.effectiveDurationSec))"
                )
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textMuted)
            }

            Text(slot.video.title)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(BroadcastTheme.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            Text(cleanedDesc.isEmpty ? "No description available for this video." : cleanedDesc)
                .font(.system(size: 11))
                .foregroundStyle(cleanedDesc.isEmpty ? BroadcastTheme.textMuted : BroadcastTheme.textSecondary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)

            if let detail = slot.provenanceDetail, !detail.isEmpty {
                let pillColor = Self.provenanceAccentColor(for: slot.provenanceStyle)
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: Self.provenanceIconName(for: slot.provenanceStyle))
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(pillColor)
                        .padding(.top, 1.5)
                    Text(detail)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 5) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(themeColor)
                Text("Click to swap into the current video slot")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textMuted)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: cardWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(BroadcastTheme.panelBackground.opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(themeColor.opacity(0.65), lineWidth: 1.2)
        )
        .shadow(color: Color.black.opacity(0.6), radius: 16, y: 6)
    }

    internal static func provenanceAccentColor(for style: SlotProvenanceStyle?) -> Color {
        switch style {
        case .geminiDecision:
            return Color(hex: "#38BDF8")
        case .tagFeed:
            return Color(hex: "#14B8A6")
        case .recentUpload:
            return Color(hex: "#34D399")
        case .feedSignal, .localSmartMatch, .none:
            return BroadcastTheme.premiumGold
        }
    }

    internal static func provenanceIconName(for style: SlotProvenanceStyle?) -> String {
        switch style {
        case .geminiDecision:
            return "sparkles"
        case .tagFeed:
            return "number"
        case .recentUpload:
            return "clock.badge.checkmark"
        case .feedSignal, .localSmartMatch, .none:
            return "sparkles"
        }
    }

    // MARK: - Translucent 2-Digit Numeric Channel Tune OSD Pill

    private var numericTuneOSDPill: some View {
        let buffer = guideViewModel.numericTuneBuffer
        let label = GuideGridFormatting.numericOSDLabel(for: buffer)
        let matchedTheme: Theme? = {
            guard let num = Int(buffer.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            return guideViewModel.themes.first { $0.isActive && $0.channelNumber == num }
        }()

        return HStack(spacing: 10) {
            Image(systemName: "dial.medium.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(BroadcastTheme.accentBlue)

            Text(label)
                .font(.system(size: 20, weight: .bold, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textPrimary)

            if let matchedTheme {
                Text("•")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textMuted)

                Text(matchedTheme.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            Capsule()
                .fill(BroadcastTheme.panelBackground.opacity(0.92))
        )
        .overlay(
            Capsule()
                .strokeBorder(BroadcastTheme.accentBlue.opacity(0.65), lineWidth: 1.5)
        )
        .shadow(color: Color.black.opacity(0.55), radius: 14, y: 6)
        .accessibilityLabel("Numeric channel tune \(label)")
    }

    // MARK: - Action Dispatch & Numeric Keyboard Handling

    private func handleToggleAudioNormalization() {
        if let onToggleAudioNormalization {
            onToggleAudioNormalization()
        } else {
            Task {
                await guideViewModel.cycleAudioNormalizationMode()
            }
        }
    }

    private func handleMarkCurrentAsWatched() {
        if let onMarkCurrentAsWatched {
            onMarkCurrentAsWatched()
        } else {
            Task {
                await guideViewModel.markCurrentVideoAsWatched()
            }
        }
    }

    private func dispatchSlotAction(_ action: EPGSlotContextAction, slot: EnrichedEPGSlot) {
        if let onSlotAction {
            onSlotAction(action, slot)
            return
        }

        Task {
            switch action {
            case .playNow:
                await guideViewModel.selectSlot(slot, startFromBeginning: false)

            case .swapWithCurrent:
                await guideViewModel.swapAndPlaySlot(slot)

            case .startFromBeginning:
                await guideViewModel.selectSlot(slot, startFromBeginning: true)

            case .skipVideo:
                await guideViewModel.skipSlot(slot, scope: .once)

            case .skipVideo30Days:
                await guideViewModel.skipSlot(slot, scope: .thirtyDays)

            case .skipVideoForever:
                await guideViewModel.skipSlot(slot, scope: .forever)

            case .showLessFromChannel:
                await guideViewModel.skipSlot(slot, scope: .showLessFromChannel)

            case .markAsWatched:
                await guideViewModel.markSlotAsWatched(slot)

            case .allowReplay:
                await guideViewModel.setAllowReplay(videoId: slot.video.videoId, allowReplay: true)

            case .hideCreatorFromTheme:
                if guideViewModel.activeSlot?.id != slot.id {
                    await guideViewModel.selectSlot(slot, startFromBeginning: false)
                }
                await guideViewModel.hideCurrentCreatorFromTheme()

            case .blockChannelGlobally:
                if guideViewModel.activeSlot?.id != slot.id {
                    await guideViewModel.selectSlot(slot, startFromBeginning: false)
                }
                await guideViewModel.blockCurrentChannelGlobally()
            }
        }
    }
}

// MARK: - Isolated Performance Helpers (Decoupled from 1 Hz Telemetry & Sub-Pixel Scroll Churn)

@MainActor
@Observable
private final class EPGScrollTracker {
    var rulerOffsetX: CGFloat = 0
    var cullBucket: Int = 0

    func update(minX: CGFloat) {
        let snapped = minX.rounded()
        if abs(rulerOffsetX - snapped) >= 1.0 {
            rulerOffsetX = snapped
        }
        let nextBucket = Int(max(0, -snapped) / 400)
        if cullBucket != nextBucket {
            cullBucket = nextBucket
        }
    }
}

/// Isolated sticky time ruler that observes `scrollTracker.rulerOffsetX` without re-rendering EPG rows.
private struct StickyEPGRulerBar: View {
    let window: TimelineWindow
    let markers: [Int]
    let playheadX: CGFloat
    let timeZone: TimeZone
    let rulerHeight: CGFloat
    let scrollTracker: EPGScrollTracker

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, minHeight: rulerHeight, maxHeight: rulerHeight)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 5) {
                        Text("NOW")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.liveRed)
                    }
                    .padding(.leading, 10)
                    .frame(height: rulerHeight, alignment: .center)

                    ForEach(markers, id: \.self) { markerUnix in
                        let markerX = GuideGridMath.xOffset(for: markerUnix, in: window)
                        if markerX >= 48 {
                            HStack(spacing: 0) {
                                Rectangle()
                                    .fill(BroadcastTheme.hairlineBorder)
                                    .frame(width: 1, height: rulerHeight)

                                Text(DurationFormatter.formatClockTime(unix: markerUnix, timeZone: timeZone))
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                                    .padding(.leading, 8)
                                    .lineLimit(1)
                            }
                            .frame(height: rulerHeight, alignment: .leading)
                            .offset(x: markerX)
                        }
                    }

                    VStack(spacing: 0) {
                        Circle()
                            .fill(BroadcastTheme.liveRed)
                            .frame(width: 8, height: 8)
                        Rectangle()
                            .fill(BroadcastTheme.liveRed)
                            .frame(width: 2, height: rulerHeight - 8)
                    }
                    .offset(x: max(0, playheadX), y: 2)
                    .allowsHitTesting(false)
                }
                .frame(width: window.totalWidth, height: rulerHeight, alignment: .leading)
                .offset(x: scrollTracker.rulerOffsetX)
            }
            .clipped()
            .background(BroadcastTheme.panelBackground)
    }
}

/// Tiny leaf view observing 1 Hz live remaining time ONLY on the single active cell.
private struct ActiveSlotRemainingLabel: View {
    let guideViewModel: GuideViewModel
    let slot: EnrichedEPGSlot
    let accentColor: Color

    var body: some View {
        if let remaining = guideViewModel.remainingSeconds(for: slot) {
            Text("\(DurationFormatter.formatDuration(remaining)) left")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(accentColor)
                .lineLimit(1)
        } else {
            Text(DurationFormatter.formatDuration(slot.video.effectiveDurationSec))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textMuted)
                .lineLimit(1)
        }
    }
}

/// Tiny leaf view observing 1 Hz playback progress bar ONLY on the single active cell.
private struct ActiveSlotProgressBar: View {
    let guideViewModel: GuideViewModel
    let slot: EnrichedEPGSlot
    let accentColor: Color

    var body: some View {
        if let progress = guideViewModel.progressFraction(for: slot), progress > 0 {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.white.opacity(0.10))
                    Rectangle()
                        .fill(accentColor)
                        .frame(width: max(2, geo.size.width * progress))
                }
            }
            .frame(height: 2.5)
        }
    }
}

/// Isolated hover preview overlay observing `hoverController.activePreview` so EPG cell hover
/// changes never invalidate `LiveGuideSplitDeckView` or its embedded player/grid rows.
private struct LiveGuideHoverPreviewLayer<Card: View>: View {
    let hoverController: ProgramHoverDelayController
    let containerSize: CGSize
    let cardBuilder: (ProgramHoverDelayController.HoveredPreview, CGFloat) -> Card

    var body: some View {
        if let hovered = hoverController.activePreview {
            let cardWidth: CGFloat = 370
            let estimatedHeight: CGFloat = 220
            let margin: CGFloat = 12
            let preferredX = hovered.cellFrame.minX + 20
            let clampedX = min(
                max(margin, preferredX),
                max(margin, containerSize.width - cardWidth - margin)
            )
            let belowY = hovered.cellFrame.maxY + 8
            let aboveY = max(margin, hovered.cellFrame.minY - estimatedHeight - 8)
            let clampedY = (belowY + estimatedHeight <= containerSize.height - margin)
                ? belowY
                : aboveY

            cardBuilder(hovered, cardWidth)
                .offset(x: clampedX, y: clampedY)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

/// Tiny leaf view observing 1 Hz telemetry for the Top Deck scrub bar so `LiveGuideTopDeckView`
/// (and `playerSurface()` / description `ScrollView`) never rebuild on telemetry ticks.
private struct LiveGuideTopDeckScrubBarLeaf: View {
    let guideViewModel: GuideViewModel
    let width: CGFloat
    let onSeek: (Double) -> Void

    private var activeDurationSeconds: Double {
        if guideViewModel.telemetry.durationSec.isFinite && guideViewModel.telemetry.durationSec > 0 {
            return guideViewModel.telemetry.durationSec
        }
        return Double(guideViewModel.activeSlot?.video.rawDurationSec ?? 0)
    }

    private var activeElapsedSeconds: Double {
        if let activeSlot = guideViewModel.activeSlot,
           guideViewModel.telemetry.videoId == activeSlot.video.videoId {
            return guideViewModel.telemetry.currentTimeSec
        }
        return guideViewModel.requestedStartSeconds
    }

    var body: some View {
        SponsorBlockScrubBar(
            currentTimeSec: activeElapsedSeconds,
            durationSec: activeDurationSeconds,
            segments: guideViewModel.activeSlot?.segments ?? [],
            settings: guideViewModel.settings,
            isInteractive: guideViewModel.activeSlot != nil,
            showTimeLabels: true,
            onSeek: onSeek
        )
        .frame(width: width)
    }
}

/// Tiny leaf view observing 1 Hz elapsed/duration/remaining readout decoupled from Top Deck layout.
private struct LiveGuideTopDeckClockLeaf: View {
    let guideViewModel: GuideViewModel

    private var activeDurationSeconds: Double {
        if guideViewModel.telemetry.durationSec.isFinite && guideViewModel.telemetry.durationSec > 0 {
            return guideViewModel.telemetry.durationSec
        }
        return Double(guideViewModel.activeSlot?.video.rawDurationSec ?? 0)
    }

    private var activeElapsedSeconds: Double {
        if let activeSlot = guideViewModel.activeSlot,
           guideViewModel.telemetry.videoId == activeSlot.video.videoId {
            return guideViewModel.telemetry.currentTimeSec
        }
        return guideViewModel.requestedStartSeconds
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(
                "\(DurationFormatter.formatPlaybackTime(activeElapsedSeconds)) / \(DurationFormatter.formatDuration(activeDurationSeconds))"
            )
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(BroadcastTheme.textSecondary)
            .lineLimit(1)

            Text("(\(DurationFormatter.formatRemaining(elapsed: activeElapsedSeconds, duration: activeDurationSeconds)))")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textMuted)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Tiny leaf view observing 1-4 Hz audio gain telemetry decoupled from Top Deck layout.
private struct LiveGuideTopDeckAudioBadgeLeaf: View {
    let guideViewModel: GuideViewModel
    let onToggleAudioNormalization: () -> Void

    var body: some View {
        let audioMode = guideViewModel.activeAudioMode
        let audioBadgeText = GuideGridFormatting.audioNormalizationBadge(
            mode: audioMode,
            telemetry: guideViewModel.telemetry
        )

        Button(action: onToggleAudioNormalization) {
            HStack(spacing: 5) {
                Image(systemName: audioMode == .off ? "speaker.slash" : "waveform")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        audioMode == .off ? BroadcastTheme.textMuted : BroadcastTheme.accentBlue
                    )

                Text(audioBadgeText)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(
                        audioMode == .off ? BroadcastTheme.textSecondary : BroadcastTheme.textPrimary
                    )
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(
                        audioMode == .off
                            ? BroadcastTheme.surfaceBackground
                            : BroadcastTheme.accentBlue.opacity(0.16)
                    )
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        audioMode == .off
                            ? BroadcastTheme.hairlineBorder
                            : BroadcastTheme.accentBlue.opacity(0.5),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Audio normalization telemetry: \(audioBadgeText)")
    }
}

/// Isolated Top Deck view containing the 16:9 player surface, scrub bar, and Now Airing card.
/// Scopes 1-4 Hz live telemetry observation exclusively to tiny leaf subviews so neither the
/// embedded player surface, the description ScrollView, nor the bottom EPG grid rebuilds on ticks.
private struct LiveGuideTopDeckView<PlayerSurface: View>: View {
    let guideViewModel: GuideViewModel
    let timeZone: TimeZone
    let availableHeight: CGFloat
    let availableWidth: CGFloat
    let onSeek: (Double) -> Void
    let onToggleAudioNormalization: () -> Void
    let onMarkCurrentAsWatched: () -> Void
    let onSwapSlot: (EnrichedEPGSlot) -> Void
    let playerSurface: () -> PlayerSurface

    var body: some View {
        let verticalPadding: CGFloat = 12
        let scrubBarReserve: CGFloat = 38
        let maxVideoHeight = max(120, availableHeight - (verticalPadding * 2) - scrubBarReserve)
        let maxVideoWidthByDeck = max(240, (availableWidth - 36) * 0.54)
        let idealVideoWidth = min(maxVideoWidthByDeck, maxVideoHeight * (16.0 / 9.0))
        let fittedVideoHeight = idealVideoWidth * (9.0 / 16.0)

        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 8) {
                ZStack {
                    Color.black
                    playerSurface()
                }
                .frame(width: idealVideoWidth, height: fittedVideoHeight)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                )

                LiveGuideTopDeckScrubBarLeaf(
                    guideViewModel: guideViewModel,
                    width: idealVideoWidth,
                    onSeek: onSeek
                )
            }
            .frame(maxHeight: .infinity, alignment: .center)

            nowAiringCard
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, verticalPadding)
        .background(BroadcastTheme.surfaceBackground)
    }

    private var nowAiringCard: some View {
        let activeTheme = guideViewModel.activeTheme
        let activeSlot = guideViewModel.activeSlot
        let nextSlot = guideViewModel.nextSlot

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(BroadcastTheme.liveRed)
                        .frame(width: 7, height: 7)

                    Text("NOW AIRING")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.7)
                        .foregroundStyle(BroadcastTheme.liveRed)
                }

                if let activeTheme {
                    ChannelBadgeView(theme: activeTheme, size: .compact)

                    Text(activeTheme.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if activeSlot != nil {
                    Button(action: onMarkCurrentAsWatched) {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(hex: "#2ECC71"))
                            Text("Watched 100%")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color(hex: "#2ECC71").opacity(0.14)))
                        .overlay(Capsule().strokeBorder(Color(hex: "#2ECC71").opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Mark the current video as 100% watched and advance to the next video")

                    Button {
                        guideViewModel.untuneChannel()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8, weight: .bold))
                            Text("Untune")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(BroadcastTheme.surfaceBackground))
                        .overlay(Capsule().strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Stop watching this channel and browse the Live Guide without marking videos watched")
                }

                LiveGuideTopDeckAudioBadgeLeaf(
                    guideViewModel: guideViewModel,
                    onToggleAudioNormalization: onToggleAudioNormalization
                )
            }

            if let activeSlot {
                VStack(alignment: .leading, spacing: 4) {
                    Text(activeSlot.video.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Text(activeSlot.channel.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                            .lineLimit(1)

                        if let badge = activeSlot.provenanceBadge, !badge.isEmpty {
                            let pillColor = LiveGuideSplitDeckView<PlayerSurface>.provenanceAccentColor(for: activeSlot.provenanceStyle)
                            let iconName = LiveGuideSplitDeckView<PlayerSurface>.provenanceIconName(for: activeSlot.provenanceStyle)
                            HStack(spacing: 3) {
                                Image(systemName: iconName)
                                    .font(.system(size: 8.5, weight: .bold))
                                Text(badge)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(pillColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(pillColor.opacity(0.14), in: Capsule())
                            .help(activeSlot.provenanceDetail ?? badge)
                        }

                        if let age = VideoPublishAgeFormatter.format(
                            publishedAt: activeSlot.video.publishedAt,
                            now: guideViewModel.nowUnix,
                            timeZone: timeZone
                        ) {
                            HStack(spacing: 4) {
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
                                Text(age.label)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(age.isNew ? Color(hex: "#34D399") : BroadcastTheme.textSecondary)
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .help("Published \(age.exactDateLabel)")
                        }

                        Text("•")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textMuted)

                        LiveGuideTopDeckClockLeaf(guideViewModel: guideViewModel)

                        Spacer(minLength: 0)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("DESCRIPTION")
                            .font(.system(size: 9, weight: .bold))
                            .tracking(0.6)
                            .foregroundStyle(BroadcastTheme.textMuted)

                        let cleanedDescription = (activeSlot.video.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        ScrollView(.vertical) {
                            Text(cleanedDescription.isEmpty ? "No description available for this video." : cleanedDescription)
                                .font(.system(size: 11.5))
                                .foregroundStyle(cleanedDescription.isEmpty ? BroadcastTheme.textMuted : BroadcastTheme.textSecondary)
                                .lineSpacing(2)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(BroadcastTheme.surfaceBackground.opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(BroadcastTheme.hairlineBorder.opacity(0.75), lineWidth: 1)
                    )
                    .padding(.top, 4)
                }
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                Text("Tune a channel from the guide below to begin live broadcast playback.")
                    .font(.system(size: 13))
                    .foregroundStyle(BroadcastTheme.textMuted)
                    .padding(.vertical, 4)
            }

            if let nextSlot {
                let liveNextStartTime = guideViewModel.liveNextSlotStartTime(at: guideViewModel.nowUnix)
                    ?? nextSlot.slot.startTime
                Button {
                    onSwapSlot(nextSlot)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("NEXT UP")
                                    .font(.system(size: 9, weight: .bold))
                                    .tracking(0.6)
                                    .foregroundStyle(BroadcastTheme.accentBlue)

                                Text(DurationFormatter.formatClockTime(unix: liveNextStartTime, timeZone: timeZone))
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                            }

                            Text(nextSlot.video.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                                .lineLimit(1)

                            Text(nextSlot.channel.title)
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Text(DurationFormatter.formatDuration(nextSlot.video.effectiveDurationSec))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.textMuted)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(BroadcastTheme.elevatedPanel)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("SPONSORBLOCK SKIP LOG")
                        .font(.system(size: 10, weight: .bold))
                        .tracking(0.7)
                        .foregroundStyle(BroadcastTheme.textMuted)

                    Spacer()

                    Text("Total Saved: \(DurationFormatter.formatSavedTime(guideViewModel.totalTimeSavedSec))")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.sponsorColor(for: .sponsor))
                }

                if guideViewModel.recentSkipEvents.isEmpty {
                    Text("No SponsorBlock segments skipped yet in this session.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(BroadcastTheme.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(guideViewModel.recentSkipEvents) { event in
                                HStack(spacing: 7) {
                                    Circle()
                                        .fill(BroadcastTheme.sponsorColor(for: event.category))
                                        .frame(width: 7, height: 7)

                                    Text(event.category.displayName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(BroadcastTheme.textPrimary)
                                        .lineLimit(1)

                                    Text(
                                        "\(DurationFormatter.formatDuration(event.startSec))–\(DurationFormatter.formatDuration(event.endSec))"
                                    )
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textMuted)

                                    Spacer(minLength: 4)

                                    Text("+\(DurationFormatter.formatSavedTime(event.savedSec))")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(BroadcastTheme.sponsorColor(for: event.category))
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(BroadcastTheme.surfaceBackground.opacity(0.65))
                                )
                            }
                        }
                    }
                    .frame(maxHeight: 68)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }
}
