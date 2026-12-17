import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

/// Non-blocking 6-second bottom curation toast showing the action message, live countdown
/// progress bar, one-click Undo button, and dismiss (`×`) button.
public struct UndoToastBanner: View {
    public let action: CurationUndoAction
    public let fixedNowUnix: Int?
    public let onUndo: () -> Void
    public let onDismiss: () -> Void
    public let onExpired: (() -> Void)?

    public init(
        action: CurationUndoAction,
        fixedNowUnix: Int? = nil,
        onUndo: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        onExpired: (() -> Void)? = nil
    ) {
        self.action = action
        self.fixedNowUnix = fixedNowUnix
        self.onUndo = onUndo
        self.onDismiss = onDismiss
        self.onExpired = onExpired
    }

    /// Returns the SF Symbol representing each curation action kind.
    public nonisolated static func iconName(for kind: CurationUndoAction.Kind) -> String {
        switch kind {
        case .skipVideo:
            return "forward.end.fill"
        case .dismissVideo:
            return "hand.thumbsdown.fill"
        case .hideCreatorFromTheme:
            return "eye.slash.fill"
        case .blockChannelGlobally:
            return "nosign"
        }
    }

    private var accentColor: Color {
        switch action.kind {
        case .skipVideo:
            return BroadcastTheme.accentBlue
        case .dismissVideo, .hideCreatorFromTheme:
            return BroadcastTheme.premiumGold
        case .blockChannelGlobally:
            return BroadcastTheme.liveRed
        }
    }

    public var body: some View {
        Group {
            if let fixedNowUnix {
                toastCard(
                    progress: HoverHUDController.undoRemainingProgress(action: action, now: fixedNowUnix),
                    remainingSeconds: HoverHUDController.undoRemainingSeconds(action: action, now: fixedNowUnix)
                )
            } else {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let nowSec = context.date.timeIntervalSince1970
                    toastCard(
                        progress: HoverHUDController.undoRemainingProgress(action: action, nowSeconds: nowSec),
                        remainingSeconds: HoverHUDController.undoRemainingSeconds(action: action, now: Int(nowSec.rounded(.down)))
                    )
                }
                .task(id: action.id) {
                    // Pad +100ms past `expiresAt` and re-check wall clock so monotonic-vs-wall rounding
                    // can never leave a permanent zombie toast stuck at "0s".
                    while !Task.isCancelled {
                        let remainingSec = Double(action.expiresAt) - Date().timeIntervalSince1970
                        if remainingSec <= -0.05 {
                            break
                        }
                        let sleepSec = max(0.08, remainingSec + 0.10)
                        let ns = UInt64((sleepSec * 1_000_000_000.0).rounded())
                        try? await Task.sleep(nanoseconds: ns)
                    }
                    guard !Task.isCancelled else { return }
                    if let onExpired {
                        onExpired()
                    } else {
                        onDismiss()
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(action.message)
    }

    private func toastCard(progress: Double, remainingSeconds: Int) -> some View {
        let clampedProgress = min(1.0, max(0.0, progress))

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: Self.iconName(for: action.kind))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accentColor)

                Text(action.message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .lineLimit(2)

                Spacer(minLength: 8)

                Text("\(remainingSeconds)s")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textMuted)

                Button {
                    onUndo()
                } label: {
                    Text("Undo")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(BroadcastTheme.accentBlue)
                        )
                }
                .buttonStyle(.plain)

                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss notification")
                .accessibilityLabel("Dismiss Undo Toast")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // Bottom 6-second countdown progress track
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(BroadcastTheme.surfaceBackground.opacity(0.9))

                    Rectangle()
                        .fill(accentColor)
                        .frame(width: geometry.size.width * clampedProgress)
                        .animation(.linear(duration: 0.1), value: clampedProgress)
                }
            }
            .frame(height: 3)
        }
        .frame(maxWidth: 520)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(BroadcastTheme.elevatedPanel.opacity(0.96))
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.55), radius: 14, y: 6)
    }
}
