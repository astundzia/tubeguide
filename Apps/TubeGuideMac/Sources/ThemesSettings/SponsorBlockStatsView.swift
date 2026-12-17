import Foundation
import Observation
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

// MARK: - Pure SponsorBlock Stats Aggregator

/// Per-category SponsorBlock aggregation row sorted descending by saved duration.
public struct CategoryBreakdown: Sendable, Equatable, Hashable, Identifiable {
    public var id: SponsorCategory { category }
    public var category: SponsorCategory
    public var savedSec: Double
    public var skipCount: Int
    /// Fraction of total saved seconds in `[0.0, 1.0]` (`0.0` when `totalSavedSec == 0`).
    public var percentageShare: Double

    public init(
        category: SponsorCategory,
        savedSec: Double,
        skipCount: Int,
        percentageShare: Double
    ) {
        self.category = category
        self.savedSec = savedSec
        self.skipCount = skipCount
        self.percentageShare = percentageShare
    }
}

/// Aggregated SponsorBlock time-saved metrics and category breakdown.
public struct SponsorBlockStatsSummary: Sendable, Equatable {
    public var totalSavedSec: Double
    public var totalSkipCount: Int
    public var byCategory: [CategoryBreakdown]
    public var recentStats: [SponsorBlockStat]

    public init(
        totalSavedSec: Double = 0,
        totalSkipCount: Int = 0,
        byCategory: [CategoryBreakdown] = [],
        recentStats: [SponsorBlockStat] = []
    ) {
        self.totalSavedSec = totalSavedSec
        self.totalSkipCount = totalSkipCount
        self.byCategory = byCategory
        self.recentStats = recentStats
    }

    public var averageSavedSecPerSkip: Double {
        guard totalSkipCount > 0 else { return 0 }
        return totalSavedSec / Double(totalSkipCount)
    }

    public var topCategory: CategoryBreakdown? {
        byCategory.first
    }
}

/// Pure, deterministic `Sendable` aggregator for `SponsorBlockStat` records.
public enum SponsorBlockStatsAggregator: Sendable {
    public static func summarize(
        _ stats: [SponsorBlockStat],
        recentLimit: Int? = nil
    ) -> SponsorBlockStatsSummary {
        guard !stats.isEmpty else {
            return SponsorBlockStatsSummary()
        }

        var totalSaved = 0.0
        var savedByCategory: [SponsorCategory: Double] = [:]
        var countByCategory: [SponsorCategory: Int] = [:]

        for stat in stats {
            let safeSaved = (stat.savedSec.isFinite && stat.savedSec > 0) ? stat.savedSec : 0.0
            totalSaved += safeSaved
            savedByCategory[stat.category, default: 0.0] += safeSaved
            countByCategory[stat.category, default: 0] += 1
        }

        let breakdowns: [CategoryBreakdown] = countByCategory.keys
            .map { category in
                let saved = savedByCategory[category] ?? 0.0
                let count = countByCategory[category] ?? 0
                let share = totalSaved > 0 ? (saved / totalSaved) : 0.0
                return CategoryBreakdown(
                    category: category,
                    savedSec: saved,
                    skipCount: count,
                    percentageShare: share
                )
            }
            .sorted { lhs, rhs in
                if lhs.savedSec != rhs.savedSec {
                    return lhs.savedSec > rhs.savedSec
                }
                if lhs.skipCount != rhs.skipCount {
                    return lhs.skipCount > rhs.skipCount
                }
                return lhs.category.rawValue < rhs.category.rawValue
            }

        let sortedRecent = stats.sorted { lhs, rhs in
            if lhs.skippedAt != rhs.skippedAt {
                return lhs.skippedAt > rhs.skippedAt
            }
            let lhsId = lhs.statId ?? Int64.min
            let rhsId = rhs.statId ?? Int64.min
            if lhsId != rhsId {
                return lhsId > rhsId
            }
            return lhs.segmentUUID < rhs.segmentUUID
        }

        let cappedRecent: [SponsorBlockStat]
        if let recentLimit, recentLimit >= 0 {
            cappedRecent = Array(sortedRecent.prefix(recentLimit))
        } else {
            cappedRecent = sortedRecent
        }

        return SponsorBlockStatsSummary(
            totalSavedSec: totalSaved,
            totalSkipCount: stats.count,
            byCategory: breakdowns,
            recentStats: cappedRecent
        )
    }
}

// MARK: - ViewModel

/// Observable ViewModel loading SponsorBlock skip telemetry and cached video titles from `DatabaseStore`.
@MainActor
@Observable
public final class SponsorBlockStatsViewModel {
    public var summary: SponsorBlockStatsSummary
    public var videoTitles: [String: String]
    public var isLoading: Bool = false
    public var errorMessage: String?

    @ObservationIgnored private let store: (any DatabaseStore)?

    public init(
        store: (any DatabaseStore)? = nil,
        stats: [SponsorBlockStat] = [],
        videoTitles: [String: String] = [:]
    ) {
        self.store = store
        self.summary = SponsorBlockStatsAggregator.summarize(stats)
        self.videoTitles = videoTitles
    }

    public func load() async {
        guard let store else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let stats = try await store.fetchSponsorStats()
            let nextSummary = SponsorBlockStatsAggregator.summarize(stats, recentLimit: 50)

            let uniqueVideoIds = Array(Set(nextSummary.recentStats.map(\.videoId)))
            let nextTitles: [String: String]
            if !uniqueVideoIds.isEmpty {
                let videos = try await store.fetchVideos(ids: uniqueVideoIds)
                nextTitles = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0.title) })
            } else {
                nextTitles = [:]
            }
            summary = nextSummary
            videoTitles = nextTitles
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func title(for videoId: String) -> String {
        videoTitles[videoId] ?? videoId
    }
}

// MARK: - SponsorBlock Stats Dashboard View

/// macOS SponsorBlock analytics dashboard featuring a Hero Time Saved card,
/// category breakdown horizontal bars, and recent skip history log.
public struct SponsorBlockStatsView: View {
    public let viewModel: SponsorBlockStatsViewModel
    public let recentDisplayLimit: Int

    public init(
        viewModel: SponsorBlockStatsViewModel,
        recentDisplayLimit: Int = 50
    ) {
        self.viewModel = viewModel
        self.recentDisplayLimit = max(1, recentDisplayLimit)
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(BroadcastTheme.hairlineBorder)

            if let errorMessage = viewModel.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(BroadcastTheme.liveRed)
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(BroadcastTheme.liveRed.opacity(0.16))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    heroTimeSavedCard
                    categoryBreakdownCard
                    recentSkipHistoryCard
                }
                .padding(22)
                .frame(maxWidth: 960, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(BroadcastTheme.surfaceBackground)
        .task {
            await viewModel.load()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(hex: "#2ECC71"))

            VStack(alignment: .leading, spacing: 2) {
                Text("SponsorBlock Stats")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text("Cumulative skipped sponsor, intro, and intermission segments")
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            if viewModel.isLoading {
                ProgressView()
                    .controlSize(.small)
            }

            Button {
                Task { await viewModel.load() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(viewModel.isLoading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(BroadcastTheme.panelBackground)
    }

    // MARK: - Hero Card

    private var heroTimeSavedCard: some View {
        let summary = viewModel.summary

        return HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text("TOTAL TIME SAVED")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(hex: "#2ECC71"))

                Text(DurationFormatter.formatSavedTime(summary.totalSavedSec))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundStyle(BroadcastTheme.textPrimary)

                Text(summary.totalSkipCount == 1
                     ? "Across 1 automatically skipped segment"
                     : "Across \(summary.totalSkipCount.formatted()) automatically skipped segments")
                    .font(.system(size: 12))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            HStack(spacing: 16) {
                heroMetricTile(
                    title: "Segments Skipped",
                    value: "\(summary.totalSkipCount.formatted())",
                    accent: BroadcastTheme.accentBlue
                )

                heroMetricTile(
                    title: "Avg / Skip",
                    value: DurationFormatter.formatSavedTime(summary.averageSavedSecPerSkip),
                    accent: BroadcastTheme.premiumGold
                )

                if let top = summary.topCategory {
                    heroMetricTile(
                        title: "Top Category",
                        value: top.category.displayName,
                        accent: BroadcastTheme.sponsorColor(for: top.category)
                    )
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(hex: "#2ECC71").opacity(0.45), lineWidth: 1)
        )
    }

    private func heroMetricTile(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textMuted)
            Text(value)
                .font(.system(size: 15, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }

    // MARK: - Category Breakdown Card

    private var categoryBreakdownCard: some View {
        let breakdowns = viewModel.summary.byCategory

        return cardContainer(title: "Breakdown by Category", systemImage: "chart.bar.xaxis") {
            if breakdowns.isEmpty {
                emptyPlaceholder(
                    icon: "forward.end.alt",
                    title: "No Skips Recorded Yet",
                    subtitle: "Watch videos in Live Guide with SponsorBlock enabled to see category breakdowns here."
                )
            } else {
                VStack(spacing: 12) {
                    ForEach(breakdowns) { item in
                        let tint = BroadcastTheme.sponsorColor(for: item.category)
                        let pctText = String(format: "%.0f%%", item.percentageShare * 100.0)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(tint)
                                    .frame(width: 9, height: 9)

                                Text(item.category.displayName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(BroadcastTheme.textPrimary)

                                Text("\(item.skipCount) \(item.skipCount == 1 ? "skip" : "skips")")
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.textMuted)

                                Spacer()

                                Text(DurationFormatter.formatSavedTime(item.savedSec))
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textPrimary)

                                Text(pctText)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(tint)
                                    .frame(width: 38, alignment: .trailing)
                            }

                            GeometryReader { geo in
                                let width = max(1, geo.size.width)
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(BroadcastTheme.surfaceBackground)
                                    Capsule()
                                        .fill(tint)
                                        .frame(width: max(item.percentageShare > 0 ? 4 : 0, width * min(1.0, max(0.0, item.percentageShare))))
                                }
                            }
                            .frame(height: 8)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Recent Skip History Card

    private var recentSkipHistoryCard: some View {
        let recent = Array(viewModel.summary.recentStats.prefix(recentDisplayLimit))

        return cardContainer(title: "Recent Skips (\(viewModel.summary.recentStats.count))", systemImage: "clock.arrow.circlepath") {
            if recent.isEmpty {
                emptyPlaceholder(
                    icon: "clock",
                    title: "No Recent Skip Activity",
                    subtitle: "Skipped segments will appear chronologically as you watch."
                )
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(Array(recent.enumerated()), id: \.offset) { _, stat in
                        let tint = BroadcastTheme.sponsorColor(for: stat.category)
                        HStack(spacing: 12) {
                            Text(stat.category.displayName)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(tint.opacity(0.16), in: Capsule())
                                .frame(width: 130, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(viewModel.title(for: stat.videoId))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                                    .lineLimit(1)

                                Text(stat.videoId)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                            }

                            Spacer()

                            Text("+\(DurationFormatter.formatSavedTime(stat.savedSec))")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(hex: "#2ECC71"))

                            Text(Date(timeIntervalSince1970: TimeInterval(stat.skippedAt))
                                .formatted(date: .abbreviated, time: .shortened))
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                                .frame(width: 140, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func cardContainer<Content: View>(
        title: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.accentBlue)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
            }

            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }

    private func emptyPlaceholder(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 26))
                .foregroundStyle(BroadcastTheme.textMuted)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textPrimary)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(BroadcastTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}
