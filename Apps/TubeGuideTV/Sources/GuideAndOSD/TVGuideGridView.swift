import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI
import TubeGuideTVLogic

/// 10-foot Apple TV (tvOS) Electronic Program Guide grid adhering to Section 8.6:
/// - `60 pt` horizontal and `90 pt` vertical overscan safe zones
/// - `38 pt` broadcast headers and `29 pt` body typography
/// - High-contrast focus borders for Focus Engine navigation
/// - Channel badge column (`CH 02`) + 30-minute time ruler + live red playhead
/// - Pressing `Select` on any slot tunes immediately into `TVFullScreenPlayerView`
public struct TVGuideGridView: View {
    public let guideViewModel: GuideViewModel
    public let onTuneSlot: (EnrichedEPGSlot, Theme) -> Void
    public let onTuneChannel: (Theme) -> Void
    public let onOpenFullScreen: () -> Void
    public let onRefreshGuide: () -> Void

    private static let horizontalSafeInset: CGFloat = 60
    private static let verticalSafeInset: CGFloat = 90
    private static let channelColumnWidth: CGFloat = 340
    private static let rowHeight: CGFloat = 132
    private static let pointsPerMinute: CGFloat = 10.0
    private static let minSlotWidth: CGFloat = 280
    private static let maxSlotWidth: CGFloat = 920

    public init(
        guideViewModel: GuideViewModel,
        onTuneSlot: @escaping (EnrichedEPGSlot, Theme) -> Void,
        onTuneChannel: @escaping (Theme) -> Void,
        onOpenFullScreen: @escaping () -> Void,
        onRefreshGuide: @escaping () -> Void
    ) {
        self.guideViewModel = guideViewModel
        self.onTuneSlot = onTuneSlot
        self.onTuneChannel = onTuneChannel
        self.onOpenFullScreen = onOpenFullScreen
        self.onRefreshGuide = onRefreshGuide
    }

    private var nowUnix: Int {
        guideViewModel.nowUnix
    }

    private var rulerStartUnix: Int {
        let halfHour = 1800
        return (nowUnix / halfHour) * halfHour
    }

    private var rulerTicks: [Int] {
        (0..<8).map { rulerStartUnix + ($0 * 1800) }
    }

    public var body: some View {
        ZStack {
            BroadcastTheme.surfaceBackground
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 28) {
                headerDeck
                timeRulerRow

                if guideViewModel.themes.isEmpty {
                    emptyGuideState
                } else {
                    guideChannelList
                }
            }
            .padding(.horizontal, Self.horizontalSafeInset)
            .padding(.vertical, Self.verticalSafeInset)
        }
    }

    // MARK: - Top Broadcast Header & Now Airing Banner

    private var headerDeck: some View {
        HStack(alignment: .center, spacing: 28) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    Circle()
                        .fill(BroadcastTheme.liveRed)
                        .frame(width: 14, height: 14)

                    Text("LIVE GUIDE")
                        .font(.system(size: 38, weight: .heavy, design: .rounded))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    Text(DurationFormatter.formatClockTime(unix: nowUnix))
                        .font(.system(size: 29, weight: .semibold, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .padding(.leading, 8)
                }

                if let activeTheme = guideViewModel.activeTheme,
                   let activeSlot = guideViewModel.activeSlot
                {
                    HStack(spacing: 14) {
                        Text("\(activeTheme.formattedChannelNumber) • \(activeTheme.name.uppercased())")
                            .font(.system(size: 26, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(hex: activeTheme.colorHex))

                        Text(activeSlot.video.title)
                            .font(.system(size: 29, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                            .lineLimit(1)
                    }
                } else {
                    Text("Select any program to tune straight into Full Screen playback.")
                        .font(.system(size: 29, weight: .regular))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            HStack(spacing: 20) {
                if guideViewModel.activeSlot != nil {
                    Button(action: onOpenFullScreen) {
                        TVFocusPillLabel(
                            title: "Full Screen",
                            systemImage: "play.tv.fill",
                            accentColor: BroadcastTheme.accentBlue,
                            isPrimary: true
                        )
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onRefreshGuide) {
                    TVFocusPillLabel(
                        title: guideViewModel.isLoading ? "Refreshing…" : "Refresh",
                        systemImage: "arrow.clockwise",
                        accentColor: BroadcastTheme.textSecondary,
                        isPrimary: false
                    )
                }
                .buttonStyle(.plain)
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - 30-Minute Time Ruler with Live Red Playhead

    private var timeRulerRow: some View {
        HStack(spacing: 20) {
            HStack(spacing: 10) {
                Image(systemName: "tv")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(BroadcastTheme.accentBlue)
                Text("CHANNELS")
                    .font(.system(size: 24, weight: .bold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }
            .frame(width: Self.channelColumnWidth, alignment: .leading)

            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(rulerTicks, id: \.self) { tick in
                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(BroadcastTheme.hairlineBorder)
                                .frame(width: 2, height: 22)

                            Text(DurationFormatter.formatClockTime(unix: tick))
                                .font(.system(size: 24, weight: .semibold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                                .padding(.leading, 10)

                            Spacer(minLength: 0)
                        }
                        .frame(width: 30.0 * Self.pointsPerMinute, alignment: .leading)
                    }
                }

                // Live red playhead indicator
                let elapsedMinutes = max(0, Double(nowUnix - rulerStartUnix) / 60.0)
                let playheadX = CGFloat(elapsedMinutes) * Self.pointsPerMinute
                VStack(spacing: 0) {
                    Text("ON NOW")
                        .font(.system(size: 16, weight: .heavy, design: .monospaced))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(BroadcastTheme.liveRed)
                        )
                    Rectangle()
                        .fill(BroadcastTheme.liveRed)
                        .frame(width: 3, height: 18)
                }
                .offset(x: max(0, playheadX - 36))
            }
            .frame(height: 44)
            .clipped()
        }
        .padding(.bottom, 4)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 2)
        }
    }

    // MARK: - Channel Rows

    private var guideChannelList: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(guideViewModel.themes) { theme in
                    channelRow(for: theme)
                }
            }
            .padding(.vertical, 12)
        }
        #if os(tvOS)
        .scrollClipDisabled()
        #endif
    }

    private func channelRow(for theme: Theme) -> some View {
        let slots = guideViewModel.displaySlots(for: theme.themeId, at: nowUnix)
        let isActiveChannel = guideViewModel.activeThemeId == theme.themeId

        return HStack(alignment: .center, spacing: 20) {
            // Sticky channel badge column (`CH 02`)
            Button {
                onTuneChannel(theme)
            } label: {
                TVChannelBadgeCard(
                    theme: theme,
                    isActive: isActiveChannel,
                    slotCount: slots.count
                )
            }
            .buttonStyle(.plain)
            .frame(width: Self.channelColumnWidth, height: Self.rowHeight)

            // Horizontally focusable program strip
            ScrollView(.horizontal) {
                LazyHStack(spacing: 18) {
                    if slots.isEmpty {
                        emptyChannelRowCell(for: theme)
                    } else {
                        ForEach(Array(slots.prefix(12))) { enriched in
                            let isAiring = enriched.slot.isAiring(at: nowUnix)
                            let isTunedVideo = isActiveChannel
                                && guideViewModel.activeSlot?.video.videoId == enriched.video.videoId
                            let cellWidth = slotCellWidth(for: enriched)

                            Button {
                                onTuneSlot(enriched, theme)
                            } label: {
                                TVProgramSlotCard(
                                    enriched: enriched,
                                    theme: theme,
                                    isAiring: isAiring,
                                    isTuned: isTunedVideo,
                                    hasVisibleSponsorSegments: guideViewModel.settings.hasVisibleSponsorSegments(in: enriched.segments),
                                    progressFraction: guideViewModel.progressFraction(for: enriched)
                                )
                                .frame(width: cellWidth, height: Self.rowHeight)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
            }
            #if os(tvOS)
            .scrollClipDisabled()
            #endif
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func slotCellWidth(for enriched: EnrichedEPGSlot) -> CGFloat {
        let minutes = max(3.0, Double(max(60, enriched.slot.durationSec)) / 60.0)
        let computed = CGFloat(minutes) * Self.pointsPerMinute
        return min(Self.maxSlotWidth, max(Self.minSlotWidth, computed))
    }

    private func emptyChannelRowCell(for theme: Theme) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textMuted)

            Text("No videos scheduled for \(theme.name) yet.")
                .font(.system(size: 29, weight: .medium))
                .foregroundStyle(BroadcastTheme.textSecondary)
        }
        .padding(.horizontal, 28)
        .frame(height: Self.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
        )
    }

    private var emptyGuideState: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "tv.badge.wifi")
                .font(.system(size: 72, weight: .medium))
                .foregroundStyle(BroadcastTheme.accentBlue)

            Text("Your Live Guide Is Warming Up")
                .font(.system(size: 38, weight: .bold))
                .foregroundStyle(BroadcastTheme.textPrimary)

            Text("TubeGuide is restoring your iCloud channel lineup and syncing your subscriptions.")
                .font(.system(size: 29, weight: .regular))
                .foregroundStyle(BroadcastTheme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 860)

            Button(action: onRefreshGuide) {
                TVFocusPillLabel(
                    title: "Sync Subscriptions & Rebuild Guide",
                    systemImage: "arrow.triangle.2.circlepath",
                    accentColor: BroadcastTheme.accentBlue,
                    isPrimary: true
                )
            }
            .buttonStyle(.plain)

            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 10-Foot Focusable Subcomponents

private struct TVChannelBadgeCard: View {
    let theme: Theme
    let isActive: Bool
    let slotCount: Int

    @Environment(\.isFocused) private var isFocused

    private var accentColor: Color {
        Color(hex: theme.colorHex)
    }

    var body: some View {
        HStack(spacing: 16) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(accentColor)
                .frame(width: 8)
                .padding(.vertical, 12)

            ChannelThemeIconView(
                theme: theme,
                size: 66,
                cornerRadius: 15,
                showBorder: true
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text(theme.formattedChannelNumber)
                        .font(.system(size: 26, weight: .heavy, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    if isActive {
                        Circle()
                            .fill(BroadcastTheme.liveRed)
                            .frame(width: 10, height: 10)
                    }
                }

                Text(theme.name)
                    .font(.system(size: 29, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? BroadcastTheme.elevatedPanel : BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isFocused ? Color.white : (isActive ? accentColor : BroadcastTheme.hairlineBorder),
                    lineWidth: isFocused ? 4 : (isActive ? 2.5 : 1.5)
                )
        )
        .scaleEffect(isFocused ? 1.03 : 1.0)
        .shadow(color: Color.black.opacity(isFocused ? 0.65 : 0.25), radius: isFocused ? 18 : 6, y: isFocused ? 10 : 2)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

private struct TVProgramSlotCard: View {
    let enriched: EnrichedEPGSlot
    let theme: Theme
    let isAiring: Bool
    let isTuned: Bool
    let hasVisibleSponsorSegments: Bool
    let progressFraction: Double?

    @Environment(\.isFocused) private var isFocused

    private var accentColor: Color {
        Color(hex: theme.colorHex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if isTuned {
                    Text("TUNED")
                        .font(.system(size: 18, weight: .heavy, design: .monospaced))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(BroadcastTheme.liveRed))
                } else if isAiring {
                    Text("ON NOW")
                        .font(.system(size: 18, weight: .bold, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.liveRed)
                }

                Text(DurationFormatter.formatClockTime(unix: enriched.slot.startTime))
                    .font(.system(size: 20, weight: .medium, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textSecondary)

                Spacer(minLength: 4)

                if hasVisibleSponsorSegments {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.sponsorColor(for: .sponsor))
                }

                Text(DurationFormatter.formatDuration(enriched.slot.durationSec))
                    .font(.system(size: 20, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Text(enriched.video.title)
                .font(.system(size: 29, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textPrimary)
                .lineLimit(1)

            HStack(spacing: 12) {
                Text(enriched.channel.title)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let progressFraction, progressFraction > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(BroadcastTheme.hairlineBorder)
                            Capsule()
                                .fill(accentColor)
                                .frame(width: geo.size.width * min(1, max(0, progressFraction)))
                        }
                    }
                    .frame(width: 90, height: 6)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? BroadcastTheme.elevatedPanel : (isTuned ? accentColor.opacity(0.20) : BroadcastTheme.panelBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isFocused ? Color.white : (isTuned ? accentColor : BroadcastTheme.hairlineBorder),
                    lineWidth: isFocused ? 4 : (isTuned ? 2.5 : 1.5)
                )
        )
        .scaleEffect(isFocused ? 1.03 : 1.0)
        .shadow(color: Color.black.opacity(isFocused ? 0.7 : 0.25), radius: isFocused ? 18 : 6, y: isFocused ? 10 : 2)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

private struct TVFocusPillLabel: View {
    let title: String
    let systemImage: String
    let accentColor: Color
    let isPrimary: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 24, weight: .bold))
            Text(title)
                .font(.system(size: 26, weight: .bold))
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .background(
            Capsule()
                .fill(isFocused ? Color.white : (isPrimary ? accentColor : BroadcastTheme.elevatedPanel))
        )
        .overlay(
            Capsule()
                .strokeBorder(isFocused ? Color.white : BroadcastTheme.hairlineBorder, lineWidth: isFocused ? 4 : 2)
        )
        .scaleEffect(isFocused ? 1.05 : 1.0)
        .shadow(color: Color.black.opacity(isFocused ? 0.6 : 0.2), radius: isFocused ? 16 : 4, y: 6)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}
