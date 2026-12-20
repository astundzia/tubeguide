import AppKit
import Combine
import SwiftUI
import TubeGuideAuth
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuideMacThemesSettings
import TubeGuideMacWebPlayer
import TubeGuideSharedUI

@MainActor
final class StartupLoginUIState: ObservableObject {
    @Published var draftClientID: String
    @Published var draftClientSecret: String = ""
    @Published var isEditingClientID: Bool = false
    @Published var isWorking: Bool = false
    @Published var statusNote: String?
    @Published var errorMessage: String?
    var oauthAttemptGeneration: UInt64 = 0
    var activeSignInTask: Task<Void, Never>?

    init(initialClientID: String) {
        self.draftClientID = initialClientID
    }

    func startOAuthAttempt(
        _ operation: @escaping @MainActor (UInt64) async -> Void
    ) {
        activeSignInTask?.cancel()
        oauthAttemptGeneration &+= 1
        let generation = oauthAttemptGeneration
        activeSignInTask = Task { @MainActor [weak self] in
            await operation(generation)
            if let self, self.oauthAttemptGeneration == generation {
                self.activeSignInTask = nil
            }
        }
    }

    func cancelActiveOAuthAttempt() {
        oauthAttemptGeneration &+= 1
        activeSignInTask?.cancel()
        activeSignInTask = nil
        isWorking = false
        statusNote = nil
    }
}

/// First-launch / unauthenticated Google Sign-In onboarding flow presented immediately on app start
/// so users sign in interactively without needing environment variables.
struct GoogleStartupLoginView: View {
    let container: AppContainer
    @StateObject private var uiState: StartupLoginUIState

    init(container: AppContainer) {
        self.container = container
        self._uiState = StateObject(
            wrappedValue: StartupLoginUIState(initialClientID: container.configuredOAuthClientID ?? "")
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            onboardingHeader
            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 1)

            Group {
                switch container.startupAuthStep {
                case .checkingSession:
                    checkingSessionBody
                case .googleMediaSignIn:
                    mediaSignInStepBody
                case .googleOAuthConnect:
                    oauthConnectStepBody
                case .ready:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(BroadcastTheme.surfaceBackground)
    }

    // MARK: - Top Brand & Step Indicator

    private var onboardingHeader: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(BroadcastTheme.accentBlue)
                        .frame(width: 32, height: 32)
                    Image(systemName: "tv.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to TubeGuide")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Text("Sign in with your Google account to unlock YouTube Premium playback and live TV channels.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }
            }

            Spacer()

            HStack(spacing: 10) {
                stepBadge(
                    number: 1,
                    title: "Google & YouTube",
                    isActive: container.startupAuthStep == .googleMediaSignIn,
                    isCompleted: container.isPremiumSignedIn
                )
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textMuted)
                stepBadge(
                    number: 2,
                    title: "Sync Subscriptions",
                    isActive: container.startupAuthStep == .googleOAuthConnect,
                    isCompleted: container.isOAuthSignedIn
                )
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(BroadcastTheme.panelBackground)
    }

    private func stepBadge(number: Int, title: String, isActive: Bool, isCompleted: Bool) -> some View {
        let tint: Color = isCompleted
            ? Color(hex: "#2ECC71")
            : (isActive ? BroadcastTheme.accentBlue : BroadcastTheme.textMuted)

        return HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(tint.opacity(isActive || isCompleted ? 0.22 : 0.12))
                    .frame(width: 22, height: 22)
                if isCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(tint)
                } else {
                    Text("\(number)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(tint)
                }
            }
            Text(title)
                .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive || isCompleted ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isActive ? BroadcastTheme.elevatedPanel : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isActive ? tint.opacity(0.6) : BroadcastTheme.hairlineBorder.opacity(0.6), lineWidth: 1)
        )
    }

    // MARK: - Checking Session

    private var checkingSessionBody: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text("Checking saved Google session…")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(BroadcastTheme.textSecondary)
        }
    }

    // MARK: - Step 1: Google / YouTube Premium Media Session Sign-In (Zero Client ID Required)

    private var mediaSignInStepBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(mediaStatusColor)
                        .frame(width: 9, height: 9)
                    Text(mediaStatusMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                }

                Spacer()

                Button {
                    Task { await container.refreshMediaSessionForOnboarding(autoAdvance: true) }
                } label: {
                    Label("Check Sign-In", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)

                if container.isPremiumSignedIn {
                    Button("Continue to Subscription Sync →") {
                        container.advanceFromMediaSignIn()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BroadcastTheme.accentBlue)
                } else {
                    Button("Skip for Now") {
                        Task { await container.enterAppWithoutFullSignIn() }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(BroadcastTheme.elevatedPanel)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 1)

            if container.syncStatus.accountAvailable || container.availableCloudBackup != nil {
                initialSetupICloudStrip
                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(height: 1)
            }

            if let status = uiState.statusNote {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color(hex: "#2ECC71"))
                    Text(status)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(hex: "#2ECC71"))
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
                .background(Color(hex: "#2ECC71").opacity(0.08))

                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(height: 1)
            }

            if let error = uiState.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(BroadcastTheme.liveRed)
                    Text(error)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(BroadcastTheme.liveRed)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
                .background(BroadcastTheme.liveRed.opacity(0.12))

                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(height: 1)
            }

            GoogleEmbeddedSignInWebView(
                url: GoogleSignInSheetView.signInURL,
                sessionStore: container.sessionStore,
                onNavigationFinished: {
                    Task { await container.refreshMediaSessionForOnboarding(autoAdvance: true) }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var mediaStatusColor: Color {
        if container.mediaSessionHealth.hasPremiumSessionCookies {
            return Color(hex: "#2ECC71")
        }
        if container.mediaSessionHealth.isSignedIn {
            return BroadcastTheme.premiumGold
        }
        return BroadcastTheme.textMuted
    }

    private var mediaStatusMessage: String {
        if container.mediaSessionHealth.hasPremiumSessionCookies {
            return "Google & YouTube Premium session detected (\(container.mediaSessionHealth.cookieCount) cookies)."
        }
        if container.mediaSessionHealth.isSignedIn {
            return "Google account detected — finish redirecting to YouTube to complete Step 1."
        }
        return "Sign in to your Google account below to enable ad-free YouTube Premium playback."
    }

    // MARK: - Step 2: Google OAuth Subscription Sync (In-App Keychain Setup — No Env Var)

    private var oauthConnectStepBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Status summary banner
                HStack(spacing: 12) {
                    Image(systemName: container.isPremiumSignedIn ? "checkmark.seal.fill" : "play.tv")
                        .font(.system(size: 22))
                        .foregroundStyle(container.isPremiumSignedIn ? Color(hex: "#2ECC71") : BroadcastTheme.accentBlue)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(container.isPremiumSignedIn ? "YouTube Premium Media Session Connected" : "Connect Your YouTube Subscriptions")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Text("Authorize read-only YouTube Data API access (`youtube.readonly`) so TubeGuide can import your subscriptions and build 24-hour theme channels.")
                            .font(.system(size: 12))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    Spacer()

                    if !container.isPremiumSignedIn {
                        Button("← Back to YouTube Sign-In") {
                            container.startupAuthStep = .googleMediaSignIn
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(16)
                .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                )

                // Optional iCloud Sync / Restore card during initial setup
                if container.syncStatus.accountAvailable || container.availableCloudBackup != nil {
                    initialSetupICloudCard
                }

                // OAuth Login & In-App Client Configuration Card
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Label("Google OAuth 2.0 Sign-In", systemImage: "person.badge.key.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Spacer()
                        if container.hasConfiguredOAuthClient {
                            Text("Saved in Keychain")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color(hex: "#2ECC71"))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color(hex: "#2ECC71").opacity(0.14), in: Capsule())
                        }
                    }

                    if container.hasConfiguredOAuthClient && !uiState.isEditingClientID {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Click below to open Google Sign-In in your default browser and approve read-only YouTube access.")
                                .font(.system(size: 12))
                                .foregroundStyle(BroadcastTheme.textSecondary)

                            if let clientId = container.configuredOAuthClientID {
                                Text("Client ID: \(clientId)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            HStack(spacing: 12) {
                                Button {
                                    uiState.startOAuthAttempt { attemptGen in
                                        await runGoogleOAuthSignIn(attemptGen: attemptGen)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        if uiState.isWorking {
                                            ProgressView().controlSize(.small)
                                        }
                                        Text(uiState.isWorking ? "Waiting for Google Sign-In…" : "Sign in with Google")
                                            .font(.system(size: 13, weight: .semibold))
                                    }
                                    .padding(.horizontal, 8)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(BroadcastTheme.accentBlue)
                                .controlSize(.large)
                                .disabled(uiState.isWorking)

                                if uiState.isWorking {
                                    Button("Cancel") {
                                        container.cancelGoogleOAuthSignIn()
                                        uiState.cancelActiveOAuthAttempt()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.large)
                                } else {
                                    Button("Change OAuth Client…") {
                                        uiState.draftClientID = container.configuredOAuthClientID ?? ""
                                        uiState.isEditingClientID = true
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("Import your Google Desktop OAuth JSON file (`client_secret_*.json`) or enter your Client ID once. TubeGuide saves it locally on this Mac and launches Google Sign-In immediately.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                                if container.hasConfiguredOAuthClient {
                                    Spacer()
                                    Button("Cancel Edit") {
                                        uiState.isEditingClientID = false
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }

                            OAuthClientSetupGuideView(
                                expandedByDefault: !container.hasConfiguredOAuthClient,
                                isBusy: uiState.isWorking,
                                onImportJSONFile: { fileURL in
                                    uiState.startOAuthAttempt { attemptGen in
                                        await importOAuthJSONAndSignIn(from: fileURL, attemptGen: attemptGen)
                                    }
                                },
                                onChooseJSONFile: {
                                    guard let url = SettingsFilePanels.chooseOAuthClientJSONURL() else { return }
                                    uiState.startOAuthAttempt { attemptGen in
                                        await importOAuthJSONAndSignIn(from: url, attemptGen: attemptGen)
                                    }
                                }
                            )

                            Divider().overlay(BroadcastTheme.hairlineBorder)

                            Text("Or paste your Client ID (or raw JSON contents) manually:")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(BroadcastTheme.textMuted)

                            TextField("Google Desktop OAuth Client ID (*.apps.googleusercontent.com) or pasted JSON", text: $uiState.draftClientID)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))

                            SecureField("Optional Client Secret (auto-filled when importing client_secret_*.json)", text: $uiState.draftClientSecret)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))

                            HStack(spacing: 12) {
                                Button {
                                    uiState.startOAuthAttempt { attemptGen in
                                        await saveManualCredentialsAndSignIn(attemptGen: attemptGen)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        if uiState.isWorking {
                                            ProgressView().controlSize(.small)
                                        }
                                        Text(uiState.isWorking ? "Opening Google Sign-In…" : "Save & Sign in with Google")
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(BroadcastTheme.accentBlue)
                                .disabled(
                                    uiState.isWorking
                                        || uiState.draftClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                )

                                if uiState.isWorking {
                                    Button("Cancel") {
                                        container.cancelGoogleOAuthSignIn()
                                        uiState.cancelActiveOAuthAttempt()
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    }

                    if let status = uiState.statusNote {
                        Text(status)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(hex: "#2ECC71"))
                    }

                    if let error = uiState.errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(BroadcastTheme.liveRed)
                            Text(error)
                                .font(.system(size: 12))
                                .foregroundStyle(BroadcastTheme.liveRed)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(BroadcastTheme.liveRed.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(20)
                .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                )

                // Secondary escape hatch so Media-Session-only users are never blocked
                HStack {
                    Text("You can always connect or update Google OAuth later in Settings → Account & Sync.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textMuted)
                    Spacer()
                    Button("Continue to TubeGuide Without API Sync") {
                        Task { await container.skipOAuthDuringOnboarding() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(uiState.isWorking)
                }
            }
            .padding(28)
            .frame(maxWidth: 740)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Initial Setup iCloud Sync & Restore

    private var initialSetupICloudStrip: some View {
        HStack(spacing: 12) {
            Image(systemName: container.didRestoreFromICloudInOnboarding ? "checkmark.icloud.fill" : "icloud.and.arrow.down.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(container.didRestoreFromICloudInOnboarding ? Color(hex: "#2ECC71") : BroadcastTheme.accentBlue)

            VStack(alignment: .leading, spacing: 2) {
                if container.didRestoreFromICloudInOnboarding {
                    Text("Synced & Restored from \(container.cloudSyncBackendName)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(hex: "#2ECC71"))
                    Text("Your themes, settings, watch history, and OAuth Client ID are loaded on this Mac.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                } else if let backup = container.availableCloudBackup {
                    Text("TubeGuide Backup Found in \(backup.backendName)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Text("Restore \(backup.compactDescription) before signing in.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                } else {
                    Text("iCloud Sync Available (\(container.cloudSyncBackendName))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Text("Your themes, settings, and watch history will automatically stay synced across Macs.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }
            }

            Spacer()

            if !container.didRestoreFromICloudInOnboarding && container.availableCloudBackup != nil {
                Button {
                    Task { await runRestoreFromICloud() }
                } label: {
                    HStack(spacing: 6) {
                        if container.isSyncingICloud {
                            ProgressView().controlSize(.small)
                        }
                        Label("Sync from iCloud", systemImage: "icloud.and.arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(BroadcastTheme.accentBlue)
                .disabled(container.isSyncingICloud || uiState.isWorking)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(BroadcastTheme.accentBlue.opacity(0.08))
    }

    private var initialSetupICloudCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: container.didRestoreFromICloudInOnboarding ? "checkmark.icloud.fill" : "icloud.and.arrow.down.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(container.didRestoreFromICloudInOnboarding ? Color(hex: "#2ECC71") : BroadcastTheme.accentBlue)

                VStack(alignment: .leading, spacing: 3) {
                    Text(container.didRestoreFromICloudInOnboarding
                         ? "Restored from iCloud"
                         : (container.availableCloudBackup != nil ? "Restore Existing Setup from iCloud" : "Sync with iCloud"))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    if let backup = container.availableCloudBackup {
                        Text("\(backup.backendName) • \(backup.compactDescription)")
                            .font(.system(size: 12))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    } else {
                        Text("Connected to \(container.cloudSyncBackendName). Pull from another Mac or enable automatic sync across devices.")
                            .font(.system(size: 12))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }
                }

                Spacer()

                if container.didRestoreFromICloudInOnboarding {
                    Text("Synced")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(hex: "#2ECC71"))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color(hex: "#2ECC71").opacity(0.14), in: Capsule())
                } else {
                    Button {
                        Task { await runRestoreFromICloud() }
                    } label: {
                        HStack(spacing: 6) {
                            if container.isSyncingICloud {
                                ProgressView().controlSize(.small)
                            }
                            Label(
                                container.availableCloudBackup != nil ? "Sync from iCloud" : "Check & Sync from iCloud",
                                systemImage: "icloud.and.arrow.down"
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BroadcastTheme.accentBlue)
                    .disabled(container.isSyncingICloud || uiState.isWorking)
                }
            }
        }
        .padding(16)
        .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(
                    (container.didRestoreFromICloudInOnboarding ? Color(hex: "#2ECC71") : BroadcastTheme.accentBlue).opacity(0.45),
                    lineWidth: 1
                )
        )
    }

    // MARK: - Actions

    private func runRestoreFromICloud() async {
        uiState.errorMessage = nil
        uiState.statusNote = "Syncing themes, live guide, sign-in sessions, settings, and watch history from iCloud…"
        do {
            _ = try await container.restoreFromICloud()
            if container.startupAuthStep == .ready {
                uiState.statusNote = "Restored everything from iCloud—entering your Live Guide!"
                return
            }
            let slotCount = container.guideViewModel.slotsByTheme.values.reduce(0) { $0 + $1.count }
            let guideSuffix = slotCount > 0 ? " and \(slotCount) live guide slots" : ""
            if let restoredClientId = container.configuredOAuthClientID, !restoredClientId.isEmpty {
                uiState.draftClientID = restoredClientId
                uiState.isEditingClientID = false
                uiState.statusNote = "Restored from iCloud (OAuth Client ID\(guideSuffix))! Complete sign-in below."
            } else {
                uiState.statusNote = "Restored your TubeGuide themes, settings, watch history\(guideSuffix) from iCloud."
            }
        } catch {
            uiState.statusNote = nil
            uiState.errorMessage = error.localizedDescription
        }
    }

    private func runGoogleOAuthSignIn(attemptGen: UInt64) async {
        uiState.isWorking = true
        uiState.errorMessage = nil
        uiState.statusNote = "Opening Google Sign-In in your browser…"
        defer {
            if uiState.oauthAttemptGeneration == attemptGen {
                uiState.isWorking = false
            }
        }

        do {
            try await container.performGoogleOAuthSignIn()
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.statusNote = "Signed in and synced subscriptions!"
        } catch is CancellationError {
            if uiState.oauthAttemptGeneration == attemptGen {
                uiState.statusNote = nil
            }
        } catch {
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.statusNote = nil
            uiState.errorMessage = error.localizedDescription
        }
    }

    private func importOAuthJSONAndSignIn(from url: URL, attemptGen: UInt64) async {
        uiState.isWorking = true
        uiState.errorMessage = nil
        uiState.statusNote = "Importing \(url.lastPathComponent) and launching Google Sign-In…"
        defer {
            if uiState.oauthAttemptGeneration == attemptGen {
                uiState.isWorking = false
            }
        }

        do {
            let clientId = try await container.importOAuthClientJSON(from: url)
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.draftClientID = clientId
            uiState.isEditingClientID = false
            try await container.performGoogleOAuthSignIn()
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.statusNote = "Signed in and synced subscriptions!"
        } catch is CancellationError {
            if uiState.oauthAttemptGeneration == attemptGen {
                uiState.statusNote = nil
            }
        } catch {
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.statusNote = nil
            uiState.errorMessage = error.localizedDescription
        }
    }

    private func saveManualCredentialsAndSignIn(attemptGen: UInt64) async {
        uiState.isWorking = true
        uiState.errorMessage = nil
        uiState.statusNote = "Saving credentials to Keychain and opening Google Sign-In…"
        defer {
            if uiState.oauthAttemptGeneration == attemptGen {
                uiState.isWorking = false
            }
        }

        do {
            let trimmedSecret = uiState.draftClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
            try await container.saveOAuthCredentials(
                clientID: uiState.draftClientID,
                clientSecret: trimmedSecret.isEmpty ? nil : trimmedSecret
            )
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.isEditingClientID = false
            try await container.performGoogleOAuthSignIn()
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.statusNote = "Signed in and synced subscriptions!"
        } catch is CancellationError {
            if uiState.oauthAttemptGeneration == attemptGen {
                uiState.statusNote = nil
            }
        } catch {
            guard uiState.oauthAttemptGeneration == attemptGen else { return }
            uiState.statusNote = nil
            uiState.errorMessage = error.localizedDescription
        }
    }
}
