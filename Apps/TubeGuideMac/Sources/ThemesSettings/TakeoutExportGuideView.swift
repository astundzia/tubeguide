import AppKit
import Combine
import SwiftUI
import TubeGuideSharedUI

/// Canonical step-by-step instructions for exporting ONLY YouTube watch history JSON from Google Takeout.
public enum TakeoutExportGuideContent: Sendable {
    public struct Step: Sendable, Equatable, Identifiable {
        public let id: Int
        public let title: String
        public let detail: String

        public init(id: Int, title: String, detail: String) {
            self.id = id
            self.title = title
            self.detail = detail
        }
    }

    public static let takeoutURL = URL(string: "https://takeout.google.com/")!
    public static let expectedArchiveRelativePath = "Takeout/YouTube and YouTube Music/history/watch-history.json"

    public static let steps: [Step] = [
        Step(
            id: 1,
            title: "Deselect all other Google services",
            detail: "Open takeout.google.com signed into your YouTube Google account and click \"Deselect all\" at the top of Select data to include."
        ),
        Step(
            id: 2,
            title: "Select only \"YouTube and YouTube Music\"",
            detail: "Scroll to the bottom of the list and check ONLY \"YouTube and YouTube Music\"."
        ),
        Step(
            id: 3,
            title: "Switch history format from HTML to JSON",
            detail: "Click \"Multiple formats\" under YouTube and YouTube Music, change the \"history\" dropdown from HTML to JSON, and click OK."
        ),
        Step(
            id: 4,
            title: "Include only Watch History (skip uploads & playlists)",
            detail: "Click \"All YouTube data included\", click \"Deselect all\", check ONLY \"history\", and click OK. This keeps the download tiny (usually a few MB) and ready in minutes."
        ),
        Step(
            id: 5,
            title: "Export, unzip, and import watch-history.json",
            detail: "Click Next step → Create export (one-time .zip). Download and unzip it, then click \"Import Takeout JSON...\" above and choose Takeout/YouTube and YouTube Music/history/watch-history.json."
        )
    ]
}

@MainActor
final class TakeoutExportGuideUIState: ObservableObject {
    @Published var isExpanded: Bool

    init(expandedByDefault: Bool) {
        self.isExpanded = expandedByDefault
    }
}

/// Collapsible in-app guide inside Settings -> Account & Sync showing how to export
/// YouTube-only `watch-history.json` from Google Takeout without downloading giant archives.
public struct TakeoutExportGuideView: View {
    @StateObject private var uiState: TakeoutExportGuideUIState

    public init(expandedByDefault: Bool = false) {
        self._uiState = StateObject(wrappedValue: TakeoutExportGuideUIState(expandedByDefault: expandedByDefault))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    uiState.isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "questionmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.accentBlue)
                        Text("How to export YouTube-only watch-history.json from Google Takeout")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Spacer()
                        Image(systemName: uiState.isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textMuted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    NSWorkspace.shared.open(TakeoutExportGuideContent.takeoutURL)
                } label: {
                    HStack(spacing: 4) {
                        Text("Open Takeout")
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 10))
                    }
                    .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if uiState.isExpanded {
                Divider().overlay(BroadcastTheme.hairlineBorder)

                VStack(alignment: .leading, spacing: 10) {
                    ForEach(TakeoutExportGuideContent.steps) { step in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(step.id)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(BroadcastTheme.accentBlue, in: Circle())
                                .padding(.top, 1)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(step.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                                Text(step.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.premiumGold)
                        Text("File to pick:")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Text(TakeoutExportGuideContent.expectedArchiveRelativePath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }
}
