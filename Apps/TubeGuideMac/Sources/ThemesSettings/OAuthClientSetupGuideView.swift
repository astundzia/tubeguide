import AppKit
import Combine
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI
import UniformTypeIdentifiers

// MARK: - Pure Testable Setup Guide Content

/// Canonical step-by-step instructions and direct Google Cloud Console links for creating and
/// importing `client_secret_*.json` inside TubeGuide without environment variables.
public enum OAuthSetupGuideContent: Sendable {
    public struct Step: Sendable, Equatable, Identifiable {
        public let id: Int
        public let title: String
        public let detail: String
        public let note: String?
        public let actionLabel: String?
        public let actionURL: URL?

        public init(
            id: Int,
            title: String,
            detail: String,
            note: String? = nil,
            actionLabel: String? = nil,
            actionURL: URL? = nil
        ) {
            self.id = id
            self.title = title
            self.detail = detail
            self.note = note
            self.actionLabel = actionLabel
            self.actionURL = actionURL
        }
    }

    public static let requiredScope = "https://www.googleapis.com/auth/youtube.readonly"

    public static let cloudProjectURL = URL(string: "https://console.cloud.google.com/projectcreate")!
    public static let youtubeAPILibraryURL = URL(string: "https://console.cloud.google.com/apis/library/youtube.googleapis.com")!
    public static let authDataAccessURL = URL(string: "https://console.cloud.google.com/auth/scopes")!
    public static let authBrandingURL = URL(string: "https://console.cloud.google.com/auth/branding")!
    public static let authConsentURL = URL(string: "https://console.cloud.google.com/auth/overview")!
    public static let credentialsURL = URL(string: "https://console.cloud.google.com/apis/credentials")!

    public static let sampleJSONSnippet = """
    {
      "installed": {
        "client_id": "1234567890-xxxx.apps.googleusercontent.com",
        "client_secret": "GOCSPX-xxxxxxxxxxxxxxxxxxxx",
        "auth_uri": "https://accounts.google.com/o/oauth2/auth",
        "token_uri": "https://oauth2.googleapis.com/token"
      }
    }
    """

    public static let steps: [Step] = [
        Step(
            id: 1,
            title: "Create a Personal Google Cloud Project",
            detail: "Sign in to Google Cloud Console and create a free personal project (e.g. \"TubeGuide Personal\").",
            actionLabel: "Open Cloud Console",
            actionURL: cloudProjectURL
        ),
        Step(
            id: 2,
            title: "Enable YouTube Data API v3",
            detail: "Make sure your project is selected in the top-left picker, open YouTube Data API v3 in the API Library, and click Enable (10,000 free daily quota units).",
            actionLabel: "Enable YouTube API",
            actionURL: youtubeAPILibraryURL
        ),
        Step(
            id: 3,
            title: "Add Read-Only YouTube Scope (Data Access)",
            detail: "Open Google Auth Platform → Data Access → Add or remove scopes. In the right drawer, type \"youtube.readonly\" in the Filter box (or scroll to Manually add scopes, paste the scope below, and click Add to table). Check \".../auth/youtube.readonly\" (View your YouTube account), click Update, then click Save.",
            note: "Refresh the Data Access page if YouTube scopes don't appear immediately after Step 2.",
            actionLabel: "Open Data Access",
            actionURL: authDataAccessURL
        ),
        Step(
            id: 4,
            title: "Finish Branding & Audience (Internal, Production, or Test User)",
            detail: "Google Workspace accounts: select Internal under Audience and skip Branding/Publishing completely (no expiry, no verification warning). Personal @gmail.com accounts (External): open Branding and fill in App name (\"TubeGuide\"), User support email, Application home page URL, Privacy policy URL, Authorized domain, and Developer contact email → Save, then under Audience click Publish app.",
            note: "Personal @gmail.com Quick Start: If you don't have a homepage/privacy URL handy, leave Publishing status in Testing, open Audience → Test users → + Add users, and add your own Google email (works right away; Testing refresh tokens expire every 7 days). In Production, no public Google verification is needed—click \"Advanced → Go to TubeGuide\" once during sign-in.",
            actionLabel: "Open Branding",
            actionURL: authBrandingURL
        ),
        Step(
            id: 5,
            title: "Create a \"Desktop app\" OAuth Client & Download JSON",
            detail: "Open Credentials (or Clients in Google Auth Platform) → + Create Credentials → OAuth client ID → Application type: Desktop app → Create → click Download JSON (saves client_secret_*.json).",
            note: "Desktop app clients automatically support TubeGuide's localhost (127.0.0.1) callback—no redirect URIs need to be configured.",
            actionLabel: "Open Credentials",
            actionURL: credentialsURL
        ),
        Step(
            id: 6,
            title: "Import client_secret_*.json into TubeGuide",
            detail: "Drag and drop the downloaded JSON file above or click \"Browse JSON…\". TubeGuide reads client_id & client_secret, stores them locally on this Mac, and launches Google Sign-In.",
            note: "Stored in macOS Keychain for signed builds or a local 0600 private file for ad-hoc builds (plus optional private iCloud Drive sync if enabled in Settings)."
        )
    ]
}

// MARK: - Local UI State (No @State macro for CLT SDK compatibility)

@MainActor
final class OAuthSetupGuideUIState: ObservableObject {
    @Published var isExpanded: Bool
    @Published var didCopyScope: Bool = false
    @Published var isShowingSampleJSON: Bool = false
    @Published var isDropTargeted: Bool = false

    init(expandedByDefault: Bool) {
        self.isExpanded = expandedByDefault
    }
}

// MARK: - Reusable Setup Guide & Drag-and-Drop Import View

/// Detailed, interactive in-app guide explaining how to create, download, and import
/// Google Cloud Console's `client_secret_*.json` file (with direct Console links, 1-click scope copy,
/// and drag-and-drop JSON file import).
public struct OAuthClientSetupGuideView: View {
    public let isBusy: Bool
    public let onImportJSONFile: (@MainActor (URL) -> Void)?
    public let onChooseJSONFile: (@MainActor () -> Void)?

    @StateObject private var uiState: OAuthSetupGuideUIState

    public init(
        expandedByDefault: Bool = true,
        isBusy: Bool = false,
        onImportJSONFile: (@MainActor (URL) -> Void)? = nil,
        onChooseJSONFile: (@MainActor () -> Void)? = nil
    ) {
        self.isBusy = isBusy
        self.onImportJSONFile = onImportJSONFile
        self.onChooseJSONFile = onChooseJSONFile
        self._uiState = StateObject(wrappedValue: OAuthSetupGuideUIState(expandedByDefault: expandedByDefault))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Optional drag-and-drop target for client_secret_*.json
            if onImportJSONFile != nil || onChooseJSONFile != nil {
                dropZoneCard
            }

            // Expandable step-by-step walkthrough
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    uiState.isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "questionmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.accentBlue)
                        Text("How to create & download client_secret_*.json (6 quick steps)")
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

                if uiState.isExpanded {
                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(OAuthSetupGuideContent.steps) { step in
                            stepRow(step)
                        }

                        scopeCopyBar
                        sampleJSONDisclosure
                    }
                    .padding(.top, 2)
                }
            }
            .padding(14)
            .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
            )
        }
    }

    // MARK: - Drag & Drop Zone

    private var dropZoneCard: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill((uiState.isDropTargeted ? BroadcastTheme.accentBlue : BroadcastTheme.elevatedPanel).opacity(0.28))
                    .frame(width: 44, height: 44)
                Image(systemName: uiState.isDropTargeted ? "arrow.down.doc.fill" : "doc.badge.plus")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(uiState.isDropTargeted ? BroadcastTheme.accentBlue : BroadcastTheme.textPrimary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(uiState.isDropTargeted ? "Drop client_secret_*.json to import" : "Drop client_secret_*.json here")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text("Accepts Google Cloud Console Desktop (\"installed\") or Web OAuth JSON files downloaded from Credentials.")
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            if let onChooseJSONFile {
                Button {
                    onChooseJSONFile()
                } label: {
                    Label("Browse JSON…", systemImage: "folder")
                }
                .buttonStyle(.borderedProminent)
                .tint(BroadcastTheme.accentBlue)
                .disabled(isBusy)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(uiState.isDropTargeted ? BroadcastTheme.accentBlue.opacity(0.14) : BroadcastTheme.elevatedPanel.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    uiState.isDropTargeted ? BroadcastTheme.accentBlue : BroadcastTheme.hairlineBorder,
                    style: StrokeStyle(lineWidth: uiState.isDropTargeted ? 2 : 1.25, dash: [6, 4])
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $uiState.isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
    }

    // MARK: - Step Row

    private func stepRow(_ step: OAuthSetupGuideContent.Step) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(step.id)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(BroadcastTheme.accentBlue, in: Circle())
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(step.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Spacer()
                    if let actionLabel = step.actionLabel, let actionURL = step.actionURL {
                        Button {
                            NSWorkspace.shared.open(actionURL)
                        } label: {
                            HStack(spacing: 3) {
                                Text(actionLabel)
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 10))
                            }
                            .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                Text(step.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let note = step.note {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(BroadcastTheme.premiumGold)
                            .padding(.top, 2)
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    // MARK: - Scope Copy Bar & Sample JSON

    private var scopeCopyBar: some View {
        HStack(spacing: 8) {
            Text("Required Scope:")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textSecondary)
            Text(OAuthSetupGuideContent.requiredScope)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(OAuthSetupGuideContent.requiredScope, forType: .string)
                uiState.didCopyScope = true
            } label: {
                Label(uiState.didCopyScope ? "Copied" : "Copy Scope", systemImage: uiState.didCopyScope ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 0.75)
        )
    }

    private var sampleJSONDisclosure: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                uiState.isShowingSampleJSON.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: uiState.isShowingSampleJSON ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Expected client_secret_*.json format")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(BroadcastTheme.textSecondary)
            }
            .buttonStyle(.plain)

            if uiState.isShowingSampleJSON {
                Text(OAuthSetupGuideContent.sampleJSONSnippet)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    // MARK: - Drop Handler

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard let onImportJSONFile,
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) })
        else {
            return false
        }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let resolvedURL: URL?
            if let data = item as? Data {
                resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                resolvedURL = url
            } else if let nsURL = item as? NSURL {
                resolvedURL = nsURL as URL
            } else {
                resolvedURL = nil
            }

            guard let fileURL = resolvedURL else { return }
            Task { @MainActor in
                onImportJSONFile(fileURL)
            }
        }
        return true
    }
}
