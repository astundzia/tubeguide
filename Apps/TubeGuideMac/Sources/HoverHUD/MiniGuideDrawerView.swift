import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

/// Translucent 4-row bottom Mini-Guide overlay toggled via `G` in Full Screen Mode,
/// centered around the currently tuned themed TV channel.
public struct MiniGuideDrawerView: View {
    public let guideViewModel: GuideViewModel
    public let maxRows: Int
    public let onSelectTheme: ((Theme) -> Void)?
    public let onDismiss: (() -> Void)?

    public init(
        guideViewModel: GuideViewModel,
        maxRows: Int = MiniGuideWindowing.defaultMaxRows,
        onSelectTheme: ((Theme) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.guideViewModel = guideViewModel
        self.maxRows = maxRows
        self.onSelectTheme = onSelectTheme
        self.onDismiss = onDismiss
    }

    private func rows(at now: Int) -> [MiniGuideRowSummary] {
        var displayByTheme: [String: [EnrichedEPGSlot]] = [:]
        displayByTheme.reserveCapacity(guideViewModel.themes.count)
        for theme in guideViewModel.themes {
            displayByTheme[theme.themeId] = guideViewModel.displaySlots(for: theme.themeId, at: now)
        }
        return MiniGuideWindowing.rowSummaries(
            allThemes: guideViewModel.themes,
            slotsByTheme: displayByTheme,
            activeThemeId: guideViewModel.activeThemeId,
            now: now,
            maxRows: maxRows
        )
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let now = guideViewModel.nowUnix
            let currentRows = rows(at: now)
            VStack(spacing: 0) {
                headerBar(visibleRowCount: currentRows.count)
                Divider()
                    .overlay(BroadcastTheme.hairlineBorder)

                if currentRows.isEmpty {
                    emptyStateView
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(currentRows.enumerated()), id: \.element.id) { index, summary in
                            miniGuideRow(summary)
                            if index < currentRows.count - 1 {
                                Divider()
                                    .overlay(BroadcastTheme.hairlineBorder.opacity(0.75))
                            }
                        }
                    }
                }
            }
            .background(BroadcastTheme.panelBackground.opacity(0.95))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.65), radius: 18, y: -4)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Live Mini-Guide")
        }
    }

    // MARK: - Header Bar

    private func headerBar(visibleRowCount: Int) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(BroadcastTheme.liveRed)
                    .frame(width: 7, height: 7)

                Text("MINI-GUIDE")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textPrimary)
            }

            if !guideViewModel.themes.isEmpty {
                Text("\(visibleRowCount) of \(guideViewModel.themes.count) channels • ↑/↓ Surf")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            Button {
                if let onDismiss {
                    onDismiss()
                } else {
                    guideViewModel.isMiniGuideVisible = false
                }
            } label: {
                HStack(spacing: 5) {
                    Text("Close")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    Text("G")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(BroadcastTheme.elevatedPanel)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 0.75)
                        )
                }
            }
            .buttonStyle(.plain)
            .help("Hide Mini-Guide (G or Esc)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Channel Row

    private func miniGuideRow(_ summary: MiniGuideRowSummary) -> some View {
        let accentColor = Color(hex: summary.theme.colorHex)

        return Button {
            if let onSelectTheme {
                onSelectTheme(summary.theme)
            } else {
                Task { await guideViewModel.selectTheme(summary.theme.themeId) }
            }
        } label: {
            HStack(spacing: 14) {
                // Active channel accent bar
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(summary.isActive ? accentColor : Color.clear)
                    .frame(width: 3, height: 38)

                // Channel badge + Theme name
                HStack(spacing: 8) {
                    ChannelBadgeView(theme: summary.theme, size: .standard, showName: false)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(summary.theme.name)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                                .lineLimit(1)

                            if summary.isActive {
                                Text("ON AIR")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(BroadcastTheme.liveRed)
                                    )
                            }
                        }

                        if let creator = summary.currentSlot?.channel.title {
                            Text(creator)
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textMuted)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(width: 225, alignment: .leading)

                // Currently airing video title + remaining time + progress bar
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(summary.currentSlot?.video.title ?? "No scheduled video")
                            .font(.system(size: 13, weight: summary.isActive ? .semibold : .medium))
                            .foregroundStyle(
                                summary.currentSlot != nil ? BroadcastTheme.textPrimary : BroadcastTheme.textMuted
                            )
                            .lineLimit(1)

                        Spacer(minLength: 6)

                        if let remainingLabel = summary.remainingLabel {
                            Text(remainingLabel)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(summary.isActive ? accentColor : BroadcastTheme.textSecondary)
                        }
                    }

                    // Subtle live slot progress indicator
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(BroadcastTheme.surfaceBackground)
                            Capsule(style: .continuous)
                                .fill(summary.isActive ? accentColor : BroadcastTheme.accentBlue.opacity(0.65))
                                .frame(width: geometry.size.width * summary.progressRatio)
                        }
                    }
                    .frame(height: 3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Next up column
                VStack(alignment: .leading, spacing: 2) {
                    Text("NEXT UP")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textMuted)

                    Text(summary.nextSlot?.video.title ?? "—")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }
                .frame(width: 210, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                summary.isActive
                    ? BroadcastTheme.elevatedPanel.opacity(0.9)
                    : Color.clear
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyStateView: some View {
        HStack {
            Spacer()
            Text("No active themes scheduled.")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(BroadcastTheme.textSecondary)
                .padding(.vertical, 24)
            Spacer()
        }
    }
}
