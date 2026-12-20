import Foundation
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

/// Live sync progress & activity log sheet opened when clicking the bottom-left
/// status pill ("Refreshing Guide…" / "Premium Active").
public struct SyncActivitySheetView: View {
    @Environment(\.dismiss) private var dismiss

    public let tracker: SyncActivityTracker
    public let cachedVideoCount: Int
    public let cachedChannelCount: Int
    public let quotaStatus: DailyQuotaStatus
    public let cloudSyncStatus: CloudSyncStatus
    public let cloudBackendName: String
    public let isOAuthSignedIn: Bool
    public let onRunGuideSync: (@MainActor () -> Void)?
    public let onRegenerateGuide: (@MainActor () -> Void)?
    public let onRunICloudSync: (@MainActor () -> Void)?
    public let onOpenAccountSettings: (@MainActor () -> Void)?

    public init(
        tracker: SyncActivityTracker,
        cachedVideoCount: Int,
        cachedChannelCount: Int,
        quotaStatus: DailyQuotaStatus,
        cloudSyncStatus: CloudSyncStatus,
        cloudBackendName: String,
        isOAuthSignedIn: Bool,
        onRunGuideSync: (@MainActor () -> Void)? = nil,
        onRegenerateGuide: (@MainActor () -> Void)? = nil,
        onRunICloudSync: (@MainActor () -> Void)? = nil,
        onOpenAccountSettings: (@MainActor () -> Void)? = nil
    ) {
        self.tracker = tracker
        self.cachedVideoCount = cachedVideoCount
        self.cachedChannelCount = cachedChannelCount
        self.quotaStatus = quotaStatus
        self.cloudSyncStatus = cloudSyncStatus
        self.cloudBackendName = cloudBackendName
        self.isOAuthSignedIn = isOAuthSignedIn
        self.onRunGuideSync = onRunGuideSync
        self.onRegenerateGuide = onRegenerateGuide
        self.onRunICloudSync = onRunICloudSync
        self.onOpenAccountSettings = onOpenAccountSettings
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(BroadcastTheme.hairlineBorder)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusSummaryStrip

                    if !tracker.steps.isEmpty {
                        pipelineStepsCard
                    }

                    activityLogCard
                }
                .padding(18)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(BroadcastTheme.hairlineBorder)
            footerBar
        }
        .background(BroadcastTheme.surfaceBackground)
        .frame(minWidth: 640, idealWidth: 700, minHeight: 500, idealHeight: 560)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(statusTint.opacity(0.2))
                    .frame(width: 34, height: 34)
                if tracker.isSyncing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: tracker.lastError != nil ? "exclamationmark.triangle.fill" : "arrow.triangle.2.circlepath.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(statusTint)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(tracker.isSyncing ? "Sync & Guide Refresh in Progress" : "Sync & Guide Activity")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text(tracker.currentHeadline)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tracker.lastError != nil ? BroadcastTheme.liveRed : BroadcastTheme.textSecondary)
                    .lineLimit(2)
            }

            Spacer()

            if let progress = tracker.overallProgress, tracker.isSyncing {
                Text("\(Int((progress * 100).rounded()))%")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.accentBlue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(BroadcastTheme.accentBlue.opacity(0.14), in: Capsule())
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(BroadcastTheme.panelBackground)
    }

    private var statusTint: Color {
        if tracker.lastError != nil {
            return BroadcastTheme.liveRed
        }
        if tracker.isSyncing {
            return BroadcastTheme.premiumGold
        }
        return Color(hex: "#2ECC71")
    }

    // MARK: - Metrics Strip

    private var statusSummaryStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            if tracker.isSyncing {
                if let progress = tracker.overallProgress {
                    ProgressView(value: progress, total: 1.0)
                        .tint(BroadcastTheme.accentBlue)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(BroadcastTheme.accentBlue)
                }
            }

            HStack(spacing: 10) {
                metricBox(title: "Cached Videos", value: cachedVideoCount.formatted(), tint: Color(hex: "#2ECC71"))
                metricBox(title: "Stored Channels", value: cachedChannelCount.formatted(), tint: BroadcastTheme.accentBlue)
                metricBox(
                    title: "Daily API Quota",
                    value: "\(quotaStatus.totalUnitsUsed.formatted()) / \(quotaStatus.maxDailyUnits.formatted())",
                    tint: BroadcastTheme.textPrimary
                )
                metricBox(
                    title: "iCloud Sync",
                    value: cloudSyncStatus.accountAvailable ? cloudBackendName : "Unavailable",
                    tint: cloudSyncStatus.accountAvailable ? Color(hex: "#2ECC71") : BroadcastTheme.textMuted
                )
            }
        }
    }

    private func metricBox(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(BroadcastTheme.textMuted)
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }

    // MARK: - Pipeline Steps

    private var pipelineStepsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SYNC PIPELINE")
                .font(.system(size: 10, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(BroadcastTheme.textMuted)

            VStack(spacing: 8) {
                ForEach(tracker.steps) { step in
                    HStack(alignment: .top, spacing: 10) {
                        stepIcon(for: step.state)
                            .frame(width: 18, height: 18)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(step.state == .pending ? BroadcastTheme.textSecondary : BroadcastTheme.textPrimary)
                            if !step.detail.isEmpty {
                                Text(step.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(step.state == .failed ? BroadcastTheme.liveRed : BroadcastTheme.textSecondary)
                            }
                        }

                        Spacer()

                        Text(stepBadgeLabel(for: step.state))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(stepBadgeColor(for: step.state))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(step.state == .running ? BroadcastTheme.elevatedPanel : BroadcastTheme.surfaceBackground.opacity(0.65))
                    )
                }
            }
        }
        .padding(14)
        .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func stepIcon(for state: SyncActivityStep.StepState) -> some View {
        switch state {
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 13))
                .foregroundStyle(BroadcastTheme.textMuted)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(hex: "#2ECC71"))
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(BroadcastTheme.liveRed)
        }
    }

    private func stepBadgeLabel(for state: SyncActivityStep.StepState) -> String {
        switch state {
        case .pending: return "Queued"
        case .running: return "Running"
        case .completed: return "Done"
        case .failed: return "Failed"
        }
    }

    private func stepBadgeColor(for state: SyncActivityStep.StepState) -> Color {
        switch state {
        case .pending: return BroadcastTheme.textMuted
        case .running: return BroadcastTheme.premiumGold
        case .completed: return Color(hex: "#2ECC71")
        case .failed: return BroadcastTheme.liveRed
        }
    }

    // MARK: - Activity Log

    private var activityLogCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("RECENT ACTIVITY LOG")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(BroadcastTheme.textMuted)
                Spacer()
                if let lastCompleted = tracker.lastCompletedAt {
                    Text("Last finished \(Self.formatTime(lastCompleted))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }
            }

            if tracker.recentLogs.isEmpty {
                Text("No sync activity recorded yet in this session.")
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textMuted)
                    .padding(.vertical, 8)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(tracker.recentLogs.prefix(25)) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(Self.formatTime(entry.timestamp))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textMuted)
                                .frame(width: 62, alignment: .leading)

                            Text(entry.stage)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(entry.isError ? BroadcastTheme.liveRed : BroadcastTheme.accentBlue)
                                .frame(width: 118, alignment: .leading)
                                .lineLimit(1)

                            Text(entry.message)
                                .font(.system(size: 11))
                                .foregroundStyle(entry.isError ? BroadcastTheme.liveRed : BroadcastTheme.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
        .padding(14)
        .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let onOpenAccountSettings {
                Button("Account & Sync Settings") {
                    dismiss()
                    onOpenAccountSettings()
                }
                .buttonStyle(.bordered)
            }

            Spacer()

            if let onRunICloudSync, cloudSyncStatus.accountAvailable {
                Button {
                    onRunICloudSync()
                } label: {
                    Label("Sync iCloud", systemImage: "arrow.triangle.2.circlepath.icloud")
                }
                .buttonStyle(.bordered)
                .disabled(tracker.isSyncing)
            }

            if let onRegenerateGuide {
                Button {
                    onRegenerateGuide()
                } label: {
                    Label("New Lineup", systemImage: "shuffle")
                }
                .buttonStyle(.bordered)
                .disabled(tracker.isSyncing)
            }

            if let onRunGuideSync {
                Button {
                    onRunGuideSync()
                } label: {
                    Label(isOAuthSignedIn ? "Sync & Rebuild Guide" : "Rebuild Guide", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .tint(BroadcastTheme.accentBlue)
                .disabled(tracker.isSyncing)
            }

            Button("Close") {
                dismiss()
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(BroadcastTheme.panelBackground)
    }

    private static func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}
