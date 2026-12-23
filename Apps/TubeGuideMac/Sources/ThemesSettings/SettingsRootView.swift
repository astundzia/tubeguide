import AppKit
import Combine
import Foundation
import SwiftUI
import TubeGuideDomain
import TubeGuideMacHistorySync
import TubeGuideMacWebPlayer
import TubeGuideSharedUI
import UniformTypeIdentifiers

// MARK: - RSS Poll Interval Options

/// Standard RSS Atom feed polling intervals exposed in Settings -> General.
public enum RSSPollIntervalOption: Int, CaseIterable, Sendable, Hashable, Identifiable {
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case sixtyMinutes = 3600

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .fifteenMinutes: return "15 minutes"
        case .thirtyMinutes: return "30 minutes"
        case .sixtyMinutes: return "60 minutes"
        }
    }

    public var shortLabel: String {
        switch self {
        case .fifteenMinutes: return "15m"
        case .thirtyMinutes: return "30m"
        case .sixtyMinutes: return "60m"
        }
    }

    public static func closest(to seconds: Int) -> RSSPollIntervalOption {
        allCases.min { abs($0.rawValue - seconds) < abs($1.rawValue - seconds) } ?? .thirtyMinutes
    }
}

// MARK: - Quota Meter Metrics

/// Pure `Sendable` telemetry helper computing normalized daily YouTube Data API v3 quota ratios.
public struct QuotaProgressMetrics: Sendable, Equatable {
    public enum Severity: String, Sendable, Equatable {
        case normal
        case warning
        case critical
    }

    public let totalFraction: Double
    public let searchFraction: Double
    public let totalPercent: Int
    public let searchPercent: Int
    public let totalSeverity: Severity
    public let searchSeverity: Severity

    public init(status: DailyQuotaStatus) {
        let totalCap = max(1, status.maxDailyUnits)
        let searchCap = max(1, status.maxDailySearchUnits)
        let rawTotal = min(1.0, max(0.0, Double(status.totalUnitsUsed) / Double(totalCap)))
        let rawSearch = min(1.0, max(0.0, Double(status.searchUnitsUsed) / Double(searchCap)))

        self.totalFraction = rawTotal
        self.searchFraction = rawSearch
        self.totalPercent = Int((rawTotal * 100.0).rounded())
        self.searchPercent = Int((rawSearch * 100.0).rounded())
        self.totalSeverity = Self.severity(for: rawTotal)
        self.searchSeverity = Self.severity(for: rawSearch)
    }

    private static func severity(for fraction: Double) -> Severity {
        if fraction >= 0.90 {
            return .critical
        } else if fraction >= 0.75 {
            return .warning
        } else {
            return .normal
        }
    }
}

// MARK: - Native macOS File Panels

/// Native AppKit open/save panel helpers for SQLite database backups and Google Takeout JSON import.
@MainActor
public enum SettingsFilePanels {
    public static func defaultBackupFileName(for date: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 2026
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "tubeguide-backup-%04d-%02d-%02d.sqlite", year, month, day)
    }

    public static func chooseDatabaseBackupURL(defaultFileName: String? = nil) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Back Up TubeGuide Database"
        panel.message = "Choose a location to save a snapshot of your TubeGuide SQLite database."
        panel.nameFieldStringValue = defaultFileName ?? defaultBackupFileName()
        panel.allowedContentTypes = [UTType(filenameExtension: "sqlite") ?? .data]
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    public static func chooseTakeoutJSONURL() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Import Google Takeout Watch History"
        panel.message = "Select your watch-history.json file exported from Google Takeout."
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json]
        return panel.runModal() == .OK ? panel.url : nil
    }

    public static func chooseOAuthClientJSONURL() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Import Google OAuth Client JSON"
        panel.message = "Select your downloaded client_secret_*.json file from Google Cloud Console."
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json]
        return panel.runModal() == .OK ? panel.url : nil
    }
}

// MARK: - Remote REST API Settings Snapshot

/// Live status & configuration snapshot for the local bearer-authenticated REST API.
public struct RemoteAPISettingsSnapshot: Sendable, Equatable {
    public var isEnabled: Bool
    public var isRunning: Bool
    public var port: Int
    public var allowLAN: Bool
    public var bearerToken: String
    public var lastError: String?

    public init(
        isEnabled: Bool,
        isRunning: Bool,
        port: Int,
        allowLAN: Bool,
        bearerToken: String,
        lastError: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.isRunning = isRunning
        self.port = port
        self.allowLAN = allowLAN
        self.bearerToken = bearerToken
        self.lastError = lastError
    }

    public var bindHostLabel: String {
        allowLAN ? "0.0.0.0" : "127.0.0.1"
    }

    public var exampleBaseURL: String {
        let host = allowLAN ? "<mac-ip>" : "127.0.0.1"
        return "http://\(host):\(port)"
    }
}

// MARK: - Gemini Decisions Settings Snapshot

/// Read-only snapshot of optional local Google Gemini Decisions API state injected into `SettingsRootView`.
public struct GeminiRoutingSettingsSnapshot: Sendable, Equatable {
    public var hasAPIKey: Bool
    public var maskedAPIKey: String?
    public var keySourceLabel: String
    public var isRoutingInProgress: Bool
    public var isAuthInvalidated: Bool
    public var lastRunAt: Int?
    public var lastSummary: String?
    public var lastError: String?
    public var requestsUsedToday: Int
    public var dailyRequestBudget: Int
    public var estimatedCostTodayUSD: Double
    public var dailyCostCapUSD: Double
    public var estimatedCost30DaysUSD: Double
    public var inputTokens30Days: Int
    public var requests30Days: Int
    public var inputTokensToday: Int
    public var cachedTokensToday: Int
    public var cacheHitsToday: Int
    public var dateKey: String
    public var cachedDecisionCount: Int
    public var activeGeminiRoutedCount: Int

    public init(
        hasAPIKey: Bool = false,
        maskedAPIKey: String? = nil,
        keySourceLabel: String = "Not Configured",
        isRoutingInProgress: Bool = false,
        isAuthInvalidated: Bool = false,
        lastRunAt: Int? = nil,
        lastSummary: String? = nil,
        lastError: String? = nil,
        requestsUsedToday: Int = 0,
        dailyRequestBudget: Int = ConfigConstants.geminiDefaultDailyRequestBudget,
        estimatedCostTodayUSD: Double = 0.0,
        dailyCostCapUSD: Double = ConfigConstants.geminiDefaultDailyCostCapUSD,
        estimatedCost30DaysUSD: Double = 0.0,
        inputTokens30Days: Int = 0,
        requests30Days: Int = 0,
        inputTokensToday: Int = 0,
        cachedTokensToday: Int = 0,
        cacheHitsToday: Int = 0,
        dateKey: String = "",
        cachedDecisionCount: Int = 0,
        activeGeminiRoutedCount: Int = 0
    ) {
        self.hasAPIKey = hasAPIKey
        self.maskedAPIKey = maskedAPIKey
        self.keySourceLabel = keySourceLabel
        self.isRoutingInProgress = isRoutingInProgress
        self.isAuthInvalidated = isAuthInvalidated
        self.lastRunAt = lastRunAt
        self.lastSummary = lastSummary
        self.lastError = lastError
        self.requestsUsedToday = max(0, requestsUsedToday)
        self.dailyRequestBudget = max(1, dailyRequestBudget)
        self.estimatedCostTodayUSD = (estimatedCostTodayUSD.isFinite && estimatedCostTodayUSD > 0) ? estimatedCostTodayUSD : 0.0
        self.dailyCostCapUSD = (dailyCostCapUSD.isFinite && dailyCostCapUSD > 0) ? dailyCostCapUSD : 0.0
        self.estimatedCost30DaysUSD = (estimatedCost30DaysUSD.isFinite && estimatedCost30DaysUSD > 0) ? estimatedCost30DaysUSD : 0.0
        self.inputTokens30Days = max(0, inputTokens30Days)
        self.requests30Days = max(0, requests30Days)
        self.inputTokensToday = max(0, inputTokensToday)
        self.cachedTokensToday = max(0, cachedTokensToday)
        self.cacheHitsToday = max(0, cacheHitsToday)
        self.dateKey = dateKey
        self.cachedDecisionCount = max(0, cachedDecisionCount)
        self.activeGeminiRoutedCount = max(0, activeGeminiRoutedCount)
    }
}

// MARK: - Account & Sync Injected Context

/// Injected OAuth, history-sync, remote API, and file-panel hooks for `SettingsRootView`.
@MainActor
public struct SettingsAccountContext {
    public var oauthClientID: String?
    public var isOAuthSignedIn: Bool
    public var accountEmail: String?
    public var initialHistorySyncStatus: HistorySyncStatus
    public var initialFeedSyncStatus: FeedSyncStatus
    public var onSaveOAuthCredentials: (@MainActor (_ clientID: String, _ clientSecret: String?) async throws -> Void)?
    public var onImportOAuthClientJSON: (@MainActor (URL) async throws -> String)?
    public var onChooseOAuthJSONURL: @MainActor () -> URL?
    public var onOAuthSignIn: (@MainActor () async -> Void)?
    public var onCancelOAuthSignIn: (@MainActor () -> Void)?
    public var onOAuthSignOut: (@MainActor () async -> Void)?
    public var onSyncSubscriptionsAndBuildGuide: (@MainActor () async -> Void)?
    public var onOpenStartupLoginFlow: (@MainActor () -> Void)?
    public var onOpenThemeRecommendations: (@MainActor () -> Void)?
    public var onSyncWatchHistoryNow: (@MainActor () async throws -> Int)?
    public var onSyncYouTubeFeedsNow: (@MainActor () async throws -> String)?
    public var onChooseBackupURL: @MainActor () -> URL?
    public var onBackupCompleted: (@MainActor (URL) -> Void)?
    public var onChooseTakeoutURL: @MainActor () -> URL?
    public var onTakeoutImportCompleted: (@MainActor (URL) -> Void)?
    public var cloudSyncBackendName: String?
    public var availableCloudBackupSummary: String?
    public var hasSyncedCloudAuthSession: Bool
    public var onSyncICloudNow: (@MainActor () async -> Void)?
    public var onRestoreFromICloud: (@MainActor () async -> Void)?
    public var onClearCloudAuthSessions: (@MainActor () async -> Void)?
    public var onGuideDidChange: (@MainActor () async -> Void)?
    public var onMediaSessionHealthChanged: (@MainActor (MediaSessionHealth) async -> Void)?
    public var remoteAPI: RemoteAPISettingsSnapshot?
    public var onUpdateRemoteAPIConfig: (@MainActor (_ isEnabled: Bool, _ port: Int, _ allowLAN: Bool) async -> Void)?
    public var onRegenerateRemoteAPIToken: (@MainActor () async -> Void)?
    public var nativeAudioEngineStatusLabel: String?
    public var nativeAudioEngineDetailMessage: String?
    public var nativeAudioEngineDiagnosticsLine: String?
    public var nativeAudioEngineIsHealthyActive: Bool
    public var nativeAudioEngineIsUnavailable: Bool
    public var nativeAudioEngineNeedsPermission: Bool
    public var onRetryNativeAudioEngine: (@MainActor () -> Void)?
    public var gemini: GeminiRoutingSettingsSnapshot?
    public var onSaveGeminiAPIKey: (@MainActor (String) async throws -> Void)?
    public var onClearGeminiAPIKey: (@MainActor () async throws -> Void)?
    public var onTestGeminiConnection: (@MainActor (_ candidateKey: String?, _ model: String) async throws -> String)?
    public var onRerouteWithGeminiNow: (@MainActor () async throws -> String)?
    public var onClearGeminiCache: (@MainActor () async throws -> Int)?

    public init(
        oauthClientID: String? = nil,
        isOAuthSignedIn: Bool = false,
        accountEmail: String? = nil,
        initialHistorySyncStatus: HistorySyncStatus = HistorySyncStatus(),
        initialFeedSyncStatus: FeedSyncStatus = FeedSyncStatus(),
        onSaveOAuthCredentials: (@MainActor (_ clientID: String, _ clientSecret: String?) async throws -> Void)? = nil,
        onImportOAuthClientJSON: (@MainActor (URL) async throws -> String)? = nil,
        onChooseOAuthJSONURL: @escaping @MainActor () -> URL? = { SettingsFilePanels.chooseOAuthClientJSONURL() },
        onOAuthSignIn: (@MainActor () async -> Void)? = nil,
        onCancelOAuthSignIn: (@MainActor () -> Void)? = nil,
        onOAuthSignOut: (@MainActor () async -> Void)? = nil,
        onSyncSubscriptionsAndBuildGuide: (@MainActor () async -> Void)? = nil,
        onOpenStartupLoginFlow: (@MainActor () -> Void)? = nil,
        onOpenThemeRecommendations: (@MainActor () -> Void)? = nil,
        onSyncWatchHistoryNow: (@MainActor () async throws -> Int)? = nil,
        onSyncYouTubeFeedsNow: (@MainActor () async throws -> String)? = nil,
        onChooseBackupURL: @escaping @MainActor () -> URL? = { SettingsFilePanels.chooseDatabaseBackupURL() },
        onBackupCompleted: (@MainActor (URL) -> Void)? = nil,
        onChooseTakeoutURL: @escaping @MainActor () -> URL? = { SettingsFilePanels.chooseTakeoutJSONURL() },
        onTakeoutImportCompleted: (@MainActor (URL) -> Void)? = nil,
        cloudSyncBackendName: String? = nil,
        availableCloudBackupSummary: String? = nil,
        hasSyncedCloudAuthSession: Bool = false,
        onSyncICloudNow: (@MainActor () async -> Void)? = nil,
        onRestoreFromICloud: (@MainActor () async -> Void)? = nil,
        onClearCloudAuthSessions: (@MainActor () async -> Void)? = nil,
        onGuideDidChange: (@MainActor () async -> Void)? = nil,
        onMediaSessionHealthChanged: (@MainActor (MediaSessionHealth) async -> Void)? = nil,
        remoteAPI: RemoteAPISettingsSnapshot? = nil,
        onUpdateRemoteAPIConfig: (@MainActor (_ isEnabled: Bool, _ port: Int, _ allowLAN: Bool) async -> Void)? = nil,
        onRegenerateRemoteAPIToken: (@MainActor () async -> Void)? = nil,
        nativeAudioEngineStatusLabel: String? = nil,
        nativeAudioEngineDetailMessage: String? = nil,
        nativeAudioEngineDiagnosticsLine: String? = nil,
        nativeAudioEngineIsHealthyActive: Bool = false,
        nativeAudioEngineIsUnavailable: Bool = false,
        nativeAudioEngineNeedsPermission: Bool = false,
        onRetryNativeAudioEngine: (@MainActor () -> Void)? = nil,
        gemini: GeminiRoutingSettingsSnapshot? = nil,
        onSaveGeminiAPIKey: (@MainActor (String) async throws -> Void)? = nil,
        onClearGeminiAPIKey: (@MainActor () async throws -> Void)? = nil,
        onTestGeminiConnection: (@MainActor (_ candidateKey: String?, _ model: String) async throws -> String)? = nil,
        onRerouteWithGeminiNow: (@MainActor () async throws -> String)? = nil,
        onClearGeminiCache: (@MainActor () async throws -> Int)? = nil
    ) {
        self.oauthClientID = oauthClientID
        self.isOAuthSignedIn = isOAuthSignedIn
        self.accountEmail = accountEmail
        self.initialHistorySyncStatus = initialHistorySyncStatus
        self.initialFeedSyncStatus = initialFeedSyncStatus
        self.onSaveOAuthCredentials = onSaveOAuthCredentials
        self.onImportOAuthClientJSON = onImportOAuthClientJSON
        self.onChooseOAuthJSONURL = onChooseOAuthJSONURL
        self.onOAuthSignIn = onOAuthSignIn
        self.onCancelOAuthSignIn = onCancelOAuthSignIn
        self.onOAuthSignOut = onOAuthSignOut
        self.onSyncSubscriptionsAndBuildGuide = onSyncSubscriptionsAndBuildGuide
        self.onOpenStartupLoginFlow = onOpenStartupLoginFlow
        self.onOpenThemeRecommendations = onOpenThemeRecommendations
        self.onSyncWatchHistoryNow = onSyncWatchHistoryNow
        self.onSyncYouTubeFeedsNow = onSyncYouTubeFeedsNow
        self.onChooseBackupURL = onChooseBackupURL
        self.onBackupCompleted = onBackupCompleted
        self.onChooseTakeoutURL = onChooseTakeoutURL
        self.onTakeoutImportCompleted = onTakeoutImportCompleted
        self.cloudSyncBackendName = cloudSyncBackendName
        self.availableCloudBackupSummary = availableCloudBackupSummary
        self.hasSyncedCloudAuthSession = hasSyncedCloudAuthSession
        self.onSyncICloudNow = onSyncICloudNow
        self.onRestoreFromICloud = onRestoreFromICloud
        self.onClearCloudAuthSessions = onClearCloudAuthSessions
        self.onGuideDidChange = onGuideDidChange
        self.onMediaSessionHealthChanged = onMediaSessionHealthChanged
        self.remoteAPI = remoteAPI
        self.onUpdateRemoteAPIConfig = onUpdateRemoteAPIConfig
        self.onRegenerateRemoteAPIToken = onRegenerateRemoteAPIToken
        self.nativeAudioEngineStatusLabel = nativeAudioEngineStatusLabel
        self.nativeAudioEngineDetailMessage = nativeAudioEngineDetailMessage
        self.nativeAudioEngineDiagnosticsLine = nativeAudioEngineDiagnosticsLine
        self.nativeAudioEngineIsHealthyActive = nativeAudioEngineIsHealthyActive
        self.nativeAudioEngineIsUnavailable = nativeAudioEngineIsUnavailable
        self.nativeAudioEngineNeedsPermission = nativeAudioEngineNeedsPermission
        self.onRetryNativeAudioEngine = onRetryNativeAudioEngine
        self.gemini = gemini
        self.onSaveGeminiAPIKey = onSaveGeminiAPIKey
        self.onClearGeminiAPIKey = onClearGeminiAPIKey
        self.onTestGeminiConnection = onTestGeminiConnection
        self.onRerouteWithGeminiNow = onRerouteWithGeminiNow
        self.onClearGeminiCache = onClearGeminiCache
    }

    public var hasConfiguredClientID: Bool {
        guard let oauthClientID else { return false }
        return !oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var maskedClientID: String? {
        guard let raw = oauthClientID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        guard raw.count > 16 else { return raw }
        return "\(raw.prefix(8))...\(raw.suffix(8))"
    }
}

// MARK: - Local UI State (ObservableObject — no @State macro)

@MainActor
final class SettingsRootUIState: ObservableObject {
    @Published var blockedSearchQuery: String = ""
    @Published var isPresentingSignInSheet: Bool = false
    @Published var mediaSessionHealth: MediaSessionHealth = MediaSessionHealth()
    @Published var isCheckingMediaSession: Bool = false
    @Published var historySyncStatus: HistorySyncStatus
    @Published var isSyncingWatchHistory: Bool = false
    @Published var historySyncFeedback: String?
    @Published var feedSyncStatus: FeedSyncStatus
    @Published var isSyncingYouTubeFeeds: Bool = false
    @Published var feedSyncFeedback: String?
    @Published var isPerformingOAuthAction: Bool = false
    var oauthActionGeneration: Int = 0
    @Published var isEditingOAuthClient: Bool = false
    @Published var draftOAuthClientID: String = ""
    @Published var draftOAuthClientSecret: String = ""
    @Published var oauthConfigFeedback: String?
    @Published var oauthConfigError: String?
    @Published var expandedCompletedSections: Set<String> = []
    @Published var revealRemoteAPIToken: Bool = false
    @Published var draftRemoteAPIPort: String = "17842"
    @Published var copiedRemoteToken: Bool = false
    @Published var copiedRemoteCurl: Bool = false
    @Published var isEditingGeminiAPIKey: Bool = false
    @Published var draftGeminiAPIKey: String = ""
    @Published var isSavingGeminiKey: Bool = false
    @Published var isTestingGeminiKey: Bool = false
    @Published var geminiTestFeedback: String?
    @Published var geminiTestError: String?
    @Published var isReroutingWithGemini: Bool = false
    @Published var geminiActionFeedback: String?
    @Published var geminiActionError: String?
    @Published var isClearingGeminiCache: Bool = false

    func isSectionExpanded(id: String, isCompleted: Bool) -> Bool {
        !isCompleted || expandedCompletedSections.contains(id)
    }

    func toggleCompletedSection(id: String) {
        if expandedCompletedSections.contains(id) {
            expandedCompletedSections.remove(id)
        } else {
            expandedCompletedSections.insert(id)
        }
    }

    init(
        initialHistorySyncStatus: HistorySyncStatus = HistorySyncStatus(),
        initialFeedSyncStatus: FeedSyncStatus = FeedSyncStatus(),
        initialClientID: String? = nil,
        initialRemoteAPIPort: Int = 17842
    ) {
        self.historySyncStatus = initialHistorySyncStatus
        self.feedSyncStatus = initialFeedSyncStatus
        self.draftOAuthClientID = initialClientID ?? ""
        self.draftRemoteAPIPort = "\(initialRemoteAPIPort)"
    }
}

// MARK: - 5-Tab Settings Window

/// Five-tab macOS Settings window (Section 7.4) with live auto-save and an explicit
/// **Save & Apply to Live Guide** rebuild trigger.
public struct SettingsRootView: View {
    public let viewModel: SettingsViewModel
    public let sessionStore: WebPlayerSessionStore
    public let historySyncService: BackgroundHistorySyncService?
    public let accountContext: SettingsAccountContext

    @StateObject private var uiState: SettingsRootUIState

    public init(
        viewModel: SettingsViewModel,
        sessionStore: WebPlayerSessionStore = .shared,
        historySyncService: BackgroundHistorySyncService? = nil,
        accountContext: SettingsAccountContext = SettingsAccountContext()
    ) {
        self.viewModel = viewModel
        self.sessionStore = sessionStore
        self.historySyncService = historySyncService
        self.accountContext = accountContext
        self._uiState = StateObject(
            wrappedValue: SettingsRootUIState(
                initialHistorySyncStatus: accountContext.initialHistorySyncStatus,
                initialFeedSyncStatus: accountContext.initialFeedSyncStatus,
                initialClientID: accountContext.oauthClientID,
                initialRemoteAPIPort: accountContext.remoteAPI?.port ?? 17842
            )
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            tabHeaderBar
            Divider().overlay(BroadcastTheme.hairlineBorder)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    activeTabContent
                }
                .padding(22)
                .frame(maxWidth: 920, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            Divider().overlay(BroadcastTheme.hairlineBorder)
            actionFooterBar
        }
        .background(BroadcastTheme.surfaceBackground)
        .task {
            await viewModel.load(preserveFeedback: true)
            await refreshMediaSessionHealth()
            await refreshHistorySyncStatus()
        }
        .sheet(isPresented: $uiState.isPresentingSignInSheet) {
            GoogleSignInSheetView(
                sessionStore: sessionStore,
                onSessionHealthChange: { health in
                    uiState.mediaSessionHealth = health
                    Task { await accountContext.onMediaSessionHealthChanged?(health) }
                },
                onDone: { health in
                    uiState.mediaSessionHealth = health
                    Task { await accountContext.onMediaSessionHealthChanged?(health) }
                }
            )
        }
    }

    // MARK: - Tab Navigation Bar

    private var tabHeaderBar: some View {
        HStack(spacing: 8) {
            ForEach(SettingsTab.allCases) { tab in
                let isSelected = viewModel.selectedTab == tab
                Button {
                    viewModel.selectedTab = tab
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 12, weight: .semibold))
                        Text(tab.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? BroadcastTheme.elevatedPanel : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isSelected ? BroadcastTheme.accentBlue.opacity(0.75) : Color.clear,
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(BroadcastTheme.panelBackground)
    }

    @ViewBuilder
    private var activeTabContent: some View {
        switch viewModel.selectedTab {
        case .general:
            generalTabView
        case .curation:
            curationTabView
        case .playbackAudio:
            playbackAudioTabView
        case .sponsorBlock:
            sponsorBlockTabView
        case .accountSync:
            accountSyncTabView
        }
    }

    // MARK: - Bottom Save & Apply Bar

    private var actionFooterBar: some View {
        HStack(spacing: 12) {
            if viewModel.isBusy {
                ProgressView()
                    .controlSize(.small)
            }

            if let errorMessage = viewModel.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(BroadcastTheme.liveRed)
                    .lineLimit(2)
            } else if let statusMessage = viewModel.statusMessage {
                Label(statusMessage, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(hex: "#2ECC71"))
                    .lineLimit(1)
            } else {
                Text("Changes auto-save locally. Rebuild the Live Guide to apply curation updates immediately.")
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textMuted)
            }

            Spacer()

            if viewModel.hasPendingRebuildChanges {
                HStack(spacing: 5) {
                    Circle()
                        .fill(BroadcastTheme.premiumGold)
                        .frame(width: 7, height: 7)
                    Text("Guide Rebuild Pending")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.premiumGold)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(BroadcastTheme.premiumGold.opacity(0.14), in: Capsule())
            }

            Button {
                Task {
                    await viewModel.saveAndApplyToLiveGuide()
                    if viewModel.errorMessage == nil {
                        await accountContext.onGuideDidChange?()
                    }
                }
            } label: {
                Label("Save & Apply to Live Guide", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.hasPendingRebuildChanges ? BroadcastTheme.premiumGold : BroadcastTheme.accentBlue)
            .disabled(viewModel.isBusy)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(BroadcastTheme.panelBackground)
    }

    // MARK: - Tab 1: General

    private var generalTabView: some View {
        let launchAtLoginBinding = settingBinding(\.launchAtLogin)
        let pollOptionBinding = Binding<RSSPollIntervalOption>(
            get: { RSSPollIntervalOption.closest(to: viewModel.settings.rssPollIntervalSec) },
            set: { newOption in
                autoSaveSetting { $0.rssPollIntervalSec = newOption.rawValue }
            }
        )
        let zoomBinding = Binding<Double>(
            get: { min(16.0, max(4.0, viewModel.settings.epgZoomPointsPerMinute)) },
            set: { newZoom in
                let snapped = (newZoom * 2.0).rounded() / 2.0
                autoSaveSetting { $0.epgZoomPointsPerMinute = min(16.0, max(4.0, snapped)) }
            }
        )
        let cloudKitBinding = settingBinding(\.cloudKitSyncEnabled)

        return VStack(alignment: .leading, spacing: 16) {
            tabTitleHeader(
                title: "General",
                subtitle: "Application startup, background feed refresh cadence, timeline density, iCloud sync, and backups."
            )

            settingsCard(title: "Startup & Background Refresh", systemImage: "power") {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle("Launch TubeGuide at login", isOn: launchAtLoginBinding)
                        .toggleStyle(.switch)
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("RSS Feed Poll Interval")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Quota-free YouTube Atom feed check frequency across subscribed channels.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                        Spacer()
                        Picker("RSS Poll Interval", selection: pollOptionBinding) {
                            ForEach(RSSPollIntervalOption.allCases) { option in
                                Text(option.shortLabel).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 190)
                    }
                }
            }

            settingsCard(title: "Live Guide Timeline Density", systemImage: "ruler") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("EPG Horizontal Zoom Scale")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Spacer()
                        Text(String(format: "%.1f pt/min", viewModel.settings.epgZoomPointsPerMinute))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.accentBlue)
                    }

                    Slider(value: zoomBinding, in: 4.0...16.0, step: 0.5)
                        .tint(BroadcastTheme.accentBlue)

                    HStack {
                        Text("Compact (4 pt/min)")
                            .font(.system(size: 10))
                            .foregroundStyle(BroadcastTheme.textMuted)
                        Spacer()
                        Text("Default (8 pt/min)")
                            .font(.system(size: 10))
                            .foregroundStyle(BroadcastTheme.textMuted)
                        Spacer()
                        Text("Expanded (16 pt/min)")
                            .font(.system(size: 10))
                            .foregroundStyle(BroadcastTheme.textMuted)
                    }
                }
            }

            settingsCard(title: "iCloud (CloudKit) Synchronization", systemImage: "icloud") {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Enable private iCloud sync across devices", isOn: cloudKitBinding)
                        .toggleStyle(.switch)
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(viewModel.cloudSyncStatus.accountAvailable ? Color(hex: "#2ECC71") : BroadcastTheme.textMuted)
                                    .frame(width: 8, height: 8)
                                Text(viewModel.cloudSyncStatus.accountAvailable ? "iCloud Account Connected" : "iCloud Unavailable")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                            }
                            Text(formattedLastSyncText(unix: viewModel.cloudSyncStatus.lastSyncedAt))
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }

                        Spacer()

                        Button {
                            Task {
                                if let onSync = accountContext.onSyncICloudNow {
                                    await onSync()
                                } else {
                                    await viewModel.triggerCloudSync()
                                }
                            }
                        } label: {
                            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath.icloud")
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isBusy || !viewModel.settings.cloudKitSyncEnabled)
                    }
                }
            }

            settingsCard(title: "Database Backup", systemImage: "externaldrive.badge.timemachine") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Export Local SQLite Database")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Text("Create a portable backup of themes, watch history, curation settings, and SponsorBlock stats.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    Spacer()

                    Button {
                        if let destinationURL = accountContext.onChooseBackupURL() {
                            Task {
                                await viewModel.backupDatabase(to: destinationURL)
                                if viewModel.errorMessage == nil {
                                    accountContext.onBackupCompleted?(destinationURL)
                                }
                            }
                        }
                    } label: {
                        Label("Back Up Database...", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .disabled(viewModel.isBusy)
                }
            }

            if let remoteAPI = accountContext.remoteAPI {
                remoteControlAPICard(remoteAPI)
            }
        }
    }

    private func remoteControlAPICard(_ remoteAPI: RemoteAPISettingsSnapshot) -> some View {
        let maskedToken: String = {
            guard remoteAPI.bearerToken.count > 10 else { return "••••••••" }
            return "\(remoteAPI.bearerToken.prefix(6))••••••••••••••••\(remoteAPI.bearerToken.suffix(4))"
        }()
        let sampleCurl = """
        curl -X POST "\(remoteAPI.exampleBaseURL)/api/v1/player/skip" \\
          -H "Authorization: Bearer \(remoteAPI.bearerToken)" \\
          -H "Content-Type: application/json" \\
          -d '{"scope":"once"}'
        """

        return settingsCard(title: "Remote Control REST API (Bearer Auth)", systemImage: "network") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(
                            remoteAPI.isRunning
                                ? Color(hex: "#2ECC71")
                                : (remoteAPI.isEnabled ? BroadcastTheme.premiumGold : BroadcastTheme.textMuted)
                        )
                        .frame(width: 8, height: 8)
                    Text(
                        remoteAPI.isRunning
                            ? "Listening on \(remoteAPI.bindHostLabel):\(remoteAPI.port)"
                            : (remoteAPI.isEnabled ? "Starting on \(remoteAPI.bindHostLabel):\(remoteAPI.port)…" : "Disabled")
                    )
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    Spacer()
                }

                if let err = remoteAPI.lastError, !err.isEmpty {
                    Text("REST API error: \(err)")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.liveRed)
                }

                Toggle(isOn: Binding(
                    get: { remoteAPI.isEnabled },
                    set: { enabled in
                        Task {
                            await accountContext.onUpdateRemoteAPIConfig?(enabled, remoteAPI.port, remoteAPI.allowLAN)
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Enable local HTTP REST API")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Text("Control skip, block, channel change, pause/play, mute, and volume from scripts, Shortcuts, or Stream Deck.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }
                }
                .toggleStyle(.switch)

                Toggle(isOn: Binding(
                    get: { remoteAPI.allowLAN },
                    set: { allowLAN in
                        Task {
                            await accountContext.onUpdateRemoteAPIConfig?(remoteAPI.isEnabled, remoteAPI.port, allowLAN)
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow Private Local Network (LAN) access")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Text("Off by default (localhost 127.0.0.1 only). Restricted to private RFC 1918 / RFC 4193 / link-local peers; public IPs are rejected.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }
                }
                .toggleStyle(.switch)
                .disabled(!remoteAPI.isEnabled)

                if remoteAPI.isEnabled && remoteAPI.allowLAN {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Color(hex: "#F39C12"))
                            .padding(.top, 1)
                        Text("Plaintext HTTP LAN warning: Bearer tokens and commands travel unencrypted over your local network. Enable only on a private, trusted home LAN.")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(hex: "#F5B041"))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .background(Color(hex: "#F39C12").opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                Divider().overlay(BroadcastTheme.hairlineBorder)

                HStack(spacing: 10) {
                    Text("Port")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    TextField("17842", text: $uiState.draftRemoteAPIPort)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 90)
                        .disabled(!remoteAPI.isEnabled)

                    Button("Apply Port") {
                        if let parsed = Int(uiState.draftRemoteAPIPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                           (1024...65535).contains(parsed) {
                            Task {
                                await accountContext.onUpdateRemoteAPIConfig?(remoteAPI.isEnabled, parsed, remoteAPI.allowLAN)
                            }
                        } else {
                            uiState.draftRemoteAPIPort = "\(remoteAPI.port)"
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!remoteAPI.isEnabled)

                    Spacer()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("BEARER TOKEN (STORED LOCALLY WITH 0600 PERMISSIONS — NEVER SYNCED TO ICLOUD)")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(BroadcastTheme.textMuted)

                    HStack(spacing: 8) {
                        Text(uiState.revealRemoteAPIToken ? remoteAPI.bearerToken : maskedToken)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(BroadcastTheme.surfaceBackground)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                            )

                        Button(uiState.revealRemoteAPIToken ? "Hide" : "Reveal") {
                            uiState.revealRemoteAPIToken.toggle()
                        }
                        .buttonStyle(.bordered)

                        Button(uiState.copiedRemoteToken ? "Copied" : "Copy Token") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(remoteAPI.bearerToken, forType: .string)
                            uiState.copiedRemoteToken = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                uiState.copiedRemoteToken = false
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("Regenerate") {
                            Task {
                                await accountContext.onRegenerateRemoteAPIToken?()
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Endpoints: GET /api/v1/status, /channels • POST /api/v1/player/{channel/next, channel/previous, channel/<#>, untune, skip, skip/30d, skip/forever, skip/show-less, mark-watched, record-history, pause, play, toggle-play, mute, volume/up, volume/down, captions, audio-norm, voice-enhance, subscribe, block}")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                            .lineLimit(2)
                        Spacer()
                        Button(uiState.copiedRemoteCurl ? "Copied curl" : "Copy curl Example") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(sampleCurl, forType: .string)
                            uiState.copiedRemoteCurl = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                uiState.copiedRemoteCurl = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Guide & Content Curation

    private var curationTabView: some View {
        let recordHistoryBinding = settingBinding(\.recordWatchHistory)
        let doNotReplayBinding = settingBinding(\.doNotReplayWatched)
        let thresholdBinding = Binding<Int>(
            get: { min(95, max(5, viewModel.settings.watchedThresholdPct)) },
            set: { newValue in
                autoSaveSetting { $0.watchedThresholdPct = min(95, max(5, newValue)) }
            }
        )
        let viewPriorityBinding = Binding<Double>(
            get: { Double(viewModel.settings.viewPriority.rawValue) },
            set: { newValue in
                let raw = min(4, max(0, Int(newValue.rounded())))
                if let level = ViewPriorityLevel(rawValue: raw) {
                    autoSaveSetting { $0.viewPriority = level }
                }
            }
        )
        let subscribedPctBinding = Binding<Double>(
            get: { (viewModel.settings.preferSubscribedRatio * 100.0).rounded() },
            set: { newPct in
                let stepped = (min(100.0, max(0.0, newPct)) / 5.0).rounded() * 5.0
                autoSaveSetting { $0.preferSubscribedRatio = stepped / 100.0 }
            }
        )
        let varietyBinding = settingBinding(\.dynamicCreatorVariety)
        let avoidDuplicateStoriesBinding = settingBinding(\.avoidDuplicateStoriesSameDay)
        let filterSyntheticBinding = settingBinding(\.filterSyntheticAndFakeStories)
        let avoidLivestreamsBinding = settingBinding(\.avoidLivestreamsAndReplays)
        let recencyBinding = settingBinding(\.recencyWindow)
        let preferredLanguageBinding = settingBinding(\.preferredVideoLanguage)
        let syncHomeFeedBinding = settingBinding(\.syncYouTubeHomeFeed)
        let syncWatchLaterBinding = settingBinding(\.syncWatchLaterFeed)
        let harvestUpNextBinding = settingBinding(\.harvestUpNextRecommendations)
        let autoRouteThemesBinding = settingBinding(\.autoRouteFeedVideosToThemes)
        let pollImplicitCreatorsBinding = settingBinding(\.pollImplicitFavoriteCreators)
        let personalizationPctBinding = Binding<Double>(
            get: { (viewModel.settings.personalizationStrength * 100.0).rounded() },
            set: { newPct in
                let stepped = (min(100.0, max(0.0, newPct)) / 5.0).rounded() * 5.0
                autoSaveSetting { $0.personalizationStrength = stepped / 100.0 }
            }
        )

        let subscribedPercent = Int((viewModel.settings.preferSubscribedRatio * 100.0).rounded())
        let personalizationPercent = Int((viewModel.settings.personalizationStrength * 100.0).rounded())
        let discoveryPaused = subscribedPercent >= 100

        return VStack(alignment: .leading, spacing: 16) {
            tabTitleHeader(
                title: "Guide & Content Curation",
                subtitle: "Control how TubeGuide selects, ranks, and schedules videos across every virtual TV channel."
            )

            settingsCard(title: "Watch History Protection", systemImage: "eye.slash") {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: recordHistoryBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Record Watch History")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Turn off (Don't Record Watch History) when leaving TubeGuide on unattended so background playback does not mark videos as watched.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    Toggle("Do not re-play already watched content", isOn: doNotReplayBinding)
                        .toggleStyle(.switch)
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Watched Progress Threshold")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Videos played past this percentage are marked watched and excluded from future slots.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }

                        Spacer()

                        Stepper(value: thresholdBinding, in: 5...95, step: 5) {
                            Text("\(viewModel.settings.watchedThresholdPct)%")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.accentBlue)
                        }
                        .disabled(!viewModel.settings.doNotReplayWatched)
                    }
                }
            }

            settingsCard(title: "Ranking, Subscriptions & Variety", systemImage: "slider.horizontal.3") {
                VStack(alignment: .leading, spacing: 16) {
                    // 5-stop View Priority Slider
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Prefer higher viewed content")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Spacer()
                            Text(viewModel.settings.viewPriority.displayName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(BroadcastTheme.accentBlue)
                        }

                        Slider(value: viewPriorityBinding, in: 0...4, step: 1)
                            .tint(BroadcastTheme.accentBlue)

                        HStack {
                            ForEach(ViewPriorityLevel.allCases, id: \.self) { level in
                                Text(level.displayName)
                                    .font(.system(size: 10, weight: viewModel.settings.viewPriority == level ? .bold : .regular))
                                    .foregroundStyle(
                                        viewModel.settings.viewPriority == level
                                            ? BroadcastTheme.textPrimary
                                            : BroadcastTheme.textMuted
                                    )
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    // Stepped Subscribed Channels Slider (0-100%)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Prefer subscribed channels")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Spacer()
                            Text("\(subscribedPercent)% Subscribed • \(100 - subscribedPercent)% Discovery")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(discoveryPaused ? BroadcastTheme.premiumGold : BroadcastTheme.accentBlue)
                        }

                        Slider(value: subscribedPctBinding, in: 0...100, step: 5)
                            .tint(discoveryPaused ? BroadcastTheme.premiumGold : BroadcastTheme.accentBlue)

                        if discoveryPaused {
                            HStack(spacing: 6) {
                                Image(systemName: "pause.circle.fill")
                                    .foregroundStyle(BroadcastTheme.premiumGold)
                                Text("Discovery paused at 100%: only subscribed channels will schedule and background search.list queries are disabled.")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(BroadcastTheme.premiumGold)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(BroadcastTheme.premiumGold.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    Toggle(isOn: varietyBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Dynamic mix of creator variety")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Enforces a \(ConfigConstants.creatorCooldownSlots)-slot creator cooldown per theme so no single channel dominates back-to-back slots.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: avoidDuplicateStoriesBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Avoid duplicate stories from different YouTube creators on the same day")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Prevents showing different creators' videos covering the same specific crime story or event on the same day. Uses on-device entity matching automatically, plus Gemini Decisions API verification when enabled below.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: filterSyntheticBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Filter AI-generated, fake crime & hypothetical stories")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Hides AI-generated \"real\" stories, fictional/simulated bodycams and interrogations, and hypothetical crime scenarios (without filtering legitimate tech/AI explainers). Uses on-device detection plus Gemini Decisions authenticity checks when enabled.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: avoidLivestreamsBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Avoid live streams & recorded livestreams")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Excludes active/upcoming streams and archived livestream replays (VODs) from channel lineups (Watch Later is exempt; normal edited YouTube Premieres are preserved).")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Content Recency Window")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Widens automatically if fewer than \(ConfigConstants.minCandidatePoolSize) candidates qualify.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }

                        Spacer()

                        Picker("Content Recency Window", selection: recencyBinding) {
                            ForEach(RecencyWindow.allCases, id: \.self) { window in
                                Text(window.displayName).tag(window)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 190)
                    }

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Preferred Video Language")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Filters channel lineups using YouTube language metadata and on-device detection, and biases discovery & topic tag searches toward this language.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }

                        Spacer()

                        Picker("Preferred Video Language", selection: preferredLanguageBinding) {
                            ForEach(VideoLanguagePreference.allCases, id: \.self) { lang in
                                Text(lang.displayName).tag(lang)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 190)
                    }
                }
            }

            settingsCard(title: "Intelligent Feeds & Personalization", systemImage: "sparkles") {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Personalization Strength")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Spacer()
                            Text(personalizationPercent == 0 ? "Off (Classic Ranking)" : "\(personalizationPercent)%")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(personalizationPercent == 0 ? BroadcastTheme.textMuted : BroadcastTheme.premiumGold)
                        }

                        Slider(value: personalizationPctBinding, in: 0...100, step: 5)
                            .tint(BroadcastTheme.premiumGold)

                        Text("Blends your watch completion affinity, Thumbs Up/Down, skips, YouTube Home/Watch Later prominence, and early view velocity for brand-new uploads.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    Toggle(isOn: syncHomeFeedBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sync YouTube Home & Subscriptions feeds (For You)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Uses your signed-in YouTube web session to pull personalized Home recommendations, topic chips, and real-time Subscriptions feed videos.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: syncWatchLaterBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sync Watch Later playlist (Watch Later)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Turns your saved YouTube Watch Later queue into a dedicated channel (hidden while empty) and boosts saved videos across matching themes.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: harvestUpNextBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Learn from \"Up Next\" recommendations while watching")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Passively collects related videos from videos you finish or thumbs-up, with zero extra background page loads.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: autoRouteThemesBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-route feed videos into matching themed channels")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("On-device semantic matching routes Home, Topic Chip, Watch Later, and Up Next videos into your relevant topic channels.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: pollImplicitCreatorsBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auto-follow frequently watched unsubscribed creators")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Silently polls zero-quota RSS feeds for up to \(ConfigConstants.implicitFavoriteMaxChannels) unsubscribed creators you watch repeatedly.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    if let onSyncFeeds = accountContext.onSyncYouTubeFeedsNow {
                        Divider().overlay(BroadcastTheme.hairlineBorder)

                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                if let feedback = uiState.feedSyncFeedback {
                                    Text(feedback)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color(hex: "#2ECC71"))
                                } else if let err = uiState.feedSyncStatus.lastError, !err.isEmpty {
                                    Text(err)
                                        .font(.system(size: 11))
                                        .foregroundStyle(BroadcastTheme.liveRed)
                                        .lineLimit(2)
                                } else {
                                    let status = uiState.feedSyncStatus
                                    let tagSuffix = status.tagFeedCount > 0 ? " • Tags: \(status.tagFeedCount)" : ""
                                    let countsText = status.totalSyncedFeedVideos > 0
                                        ? "Home: \(status.homeFeedCount) • Subs: \(status.subscriptionsFeedCount) • Watch Later: \(status.watchLaterCount)\(tagSuffix) • Routed: \(status.routedVideoCount)"
                                        : "Pulls your YouTube Home, Subscriptions, Watch Later, and Channel Tag feeds right now."
                                    Text(countsText)
                                        .font(.system(size: 11))
                                        .foregroundStyle(BroadcastTheme.textSecondary)
                                }
                                Text(formattedLastSyncText(unix: uiState.feedSyncStatus.lastSyncAt))
                                    .font(.system(size: 10))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                            }

                            Spacer()

                            Button {
                                Task {
                                    uiState.isSyncingYouTubeFeeds = true
                                    uiState.feedSyncFeedback = nil
                                    defer { uiState.isSyncingYouTubeFeeds = false }
                                    do {
                                        let summary = try await onSyncFeeds()
                                        uiState.feedSyncFeedback = summary
                                        uiState.feedSyncStatus.lastSyncAt = Int(Date().timeIntervalSince1970)
                                        uiState.feedSyncStatus.lastError = nil
                                    } catch {
                                        uiState.feedSyncStatus.lastError = error.localizedDescription
                                    }
                                }
                            } label: {
                                if uiState.isSyncingYouTubeFeeds {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.mini)
                                        Text("Syncing Feeds…")
                                    }
                                } else {
                                    Label("Sync YouTube Feeds Now", systemImage: "sparkles")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(uiState.isSyncingYouTubeFeeds || viewModel.isBusy)
                        }
                    }
                }
            }

            geminiDecisionsRoutingCard

            blockedAndMutedChannelsCard
        }
    }

    @ViewBuilder
    private var geminiDecisionsRoutingCard: some View {
        let geminiSnapshot = accountContext.gemini ?? GeminiRoutingSettingsSnapshot()
        let enabledBinding = settingBinding(\.geminiDecisionsEnabled)
        let modelBinding = settingBinding(\.geminiDecisionsModel)
        let modeBinding = settingBinding(\.geminiRoutingMode)
        let qualityFilterBinding = settingBinding(\.geminiQualityFilterEnabled)
        let thumbnailsBinding = settingBinding(\.geminiIncludeThumbnails)
        let dailyBudgetBinding = settingBinding(\.geminiDailyRequestBudget)
        let maxCandidatesBinding = settingBinding(\.geminiMaxCandidatesPerRun)
        let minProbPercent = Int((viewModel.settings.geminiMinProbability * 100.0).rounded())
        let minProbBinding = Binding<Double>(
            get: { (viewModel.settings.geminiMinProbability * 100.0).rounded() },
            set: { newPct in
                let clamped = min(0.95, max(0.50, newPct / 100.0))
                guard abs(viewModel.settings.geminiMinProbability - clamped) > 0.001 else { return }
                autoSaveSetting { $0.geminiMinProbability = clamped }
            }
        )
        let controlsActive = viewModel.settings.geminiDecisionsEnabled && geminiSnapshot.hasAPIKey

        let statusIndicator: (color: Color, label: String) = {
            if geminiSnapshot.isRoutingInProgress || uiState.isReroutingWithGemini {
                return (Color(hex: "#38BDF8"), "Routing…")
            }
            if !viewModel.settings.geminiDecisionsEnabled {
                return (BroadcastTheme.textMuted, "Off (Optional)")
            }
            if !geminiSnapshot.hasAPIKey {
                return (BroadcastTheme.premiumGold, "API Key Needed on This Mac")
            }
            if geminiSnapshot.isAuthInvalidated {
                return (BroadcastTheme.liveRed, "API Key Rejected")
            }
            if !viewModel.settings.autoRouteFeedVideosToThemes {
                return (BroadcastTheme.premiumGold, "Paused • Feed Auto-Routing Off")
            }
            if viewModel.settings.geminiDailyCostCapUSD > 0
                && geminiSnapshot.estimatedCostTodayUSD >= viewModel.settings.geminiDailyCostCapUSD {
                return (BroadcastTheme.premiumGold, "Daily Spend Cap Reached")
            }
            if geminiSnapshot.requestsUsedToday >= viewModel.settings.geminiDailyRequestBudget {
                return (BroadcastTheme.premiumGold, "Daily Request Cap Reached")
            }
            return (Color(hex: "#2ECC71"), "Ready • \(geminiSnapshot.keySourceLabel)")
        }()

        settingsCard(title: "AI Topic Routing (Google Gemini Decisions — Optional)", systemImage: "sparkles.rectangle.stack") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusIndicator.color)
                        .frame(width: 8, height: 8)
                    Text(statusIndicator.label)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(statusIndicator.color)
                    Spacer()
                    Text("0 Output Tokens • $0.10 / 1M Input")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }

                Toggle(isOn: enabledBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Use Google Gemini Decisions API for channel routing")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Text("Optional calibrated classification for borderline/unrouted Home, Topic Chip, Tag, and Up Next videos. Stays completely off unless enabled here with your own local API key.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }
                }
                .toggleStyle(.switch)

                if viewModel.settings.geminiDecisionsEnabled && !viewModel.settings.autoRouteFeedVideosToThemes {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.premiumGold)
                        Text("Turn on \"Auto-route feed videos into matching themed channels\" above for Gemini routing to run.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.premiumGold)
                    }
                }

                if viewModel.settings.geminiDecisionsEnabled || uiState.isEditingGeminiAPIKey || geminiSnapshot.hasAPIKey {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(hex: "#F39C12"))
                            .padding(.top, 2)
                        Text("Optional third-party API: Candidate video titles, channel names, tags, short descriptions, and your channel routing descriptions are sent to Google's Gemini Decisions API (generativelanguage.googleapis.com) using your own key. Enabling thumbnail analysis also sends thumbnails. Your API key is stored locally only and is never synced to iCloud or included in database backups.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }
                    .padding(10)
                    .background(Color(hex: "#F39C12").opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color(hex: "#F39C12").opacity(0.32), lineWidth: 1)
                    )
                }

                Divider().overlay(BroadcastTheme.hairlineBorder)

                // Local API Key Management
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("GEMINI API KEY (LOCAL ONLY — NEVER SYNCED TO ICLOUD)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.textMuted)
                        Spacer()
                        if let studioURL = URL(string: "https://aistudio.google.com/apikey") {
                            Link("Get API Key…", destination: studioURL)
                                .font(.system(size: 11, weight: .medium))
                        }
                    }

                    if geminiSnapshot.hasAPIKey && !uiState.isEditingGeminiAPIKey {
                        HStack(spacing: 8) {
                            Text(geminiSnapshot.maskedAPIKey ?? "••••")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                                )

                            Text(geminiSnapshot.keySourceLabel)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textSecondary)

                            Spacer()

                            Button("Change Key") {
                                uiState.draftGeminiAPIKey = ""
                                uiState.geminiTestFeedback = nil
                                uiState.geminiTestError = nil
                                uiState.isEditingGeminiAPIKey = true
                            }
                            .buttonStyle(.bordered)

                            if let onTest = accountContext.onTestGeminiConnection {
                                Button {
                                    Task {
                                        uiState.isTestingGeminiKey = true
                                        uiState.geminiTestFeedback = nil
                                        uiState.geminiTestError = nil
                                        defer { uiState.isTestingGeminiKey = false }
                                        do {
                                            uiState.geminiTestFeedback = try await onTest(nil, viewModel.settings.geminiDecisionsModel)
                                        } catch {
                                            uiState.geminiTestError = error.localizedDescription
                                        }
                                    }
                                } label: {
                                    if uiState.isTestingGeminiKey {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text("Test Connection")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(uiState.isTestingGeminiKey)
                            }

                            if let onClear = accountContext.onClearGeminiAPIKey {
                                Button("Clear Key", role: .destructive) {
                                    Task {
                                        uiState.geminiTestFeedback = nil
                                        uiState.geminiTestError = nil
                                        do {
                                            try await onClear()
                                            uiState.geminiTestFeedback = "Removed local Gemini API key."
                                        } catch {
                                            uiState.geminiTestError = error.localizedDescription
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            SecureField("Paste Gemini API key (AIza…)", text: $uiState.draftGeminiAPIKey)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))

                            if let onSave = accountContext.onSaveGeminiAPIKey {
                                Button("Save Key") {
                                    let candidate = uiState.draftGeminiAPIKey
                                    Task {
                                        uiState.isSavingGeminiKey = true
                                        uiState.geminiTestFeedback = nil
                                        uiState.geminiTestError = nil
                                        defer { uiState.isSavingGeminiKey = false }
                                        do {
                                            try await onSave(candidate)
                                            uiState.draftGeminiAPIKey = ""
                                            uiState.isEditingGeminiAPIKey = false
                                            uiState.geminiTestFeedback = "Saved Gemini API key locally."
                                        } catch {
                                            uiState.geminiTestError = error.localizedDescription
                                        }
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(BroadcastTheme.accentBlue)
                                .disabled(uiState.draftGeminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || uiState.isSavingGeminiKey)
                            }

                            if let onTest = accountContext.onTestGeminiConnection {
                                Button {
                                    let candidate = uiState.draftGeminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                                    Task {
                                        uiState.isTestingGeminiKey = true
                                        uiState.geminiTestFeedback = nil
                                        uiState.geminiTestError = nil
                                        defer { uiState.isTestingGeminiKey = false }
                                        do {
                                            uiState.geminiTestFeedback = try await onTest(
                                                candidate.isEmpty ? nil : candidate,
                                                viewModel.settings.geminiDecisionsModel
                                            )
                                        } catch {
                                            uiState.geminiTestError = error.localizedDescription
                                        }
                                    }
                                } label: {
                                    if uiState.isTestingGeminiKey {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Text("Test")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(uiState.draftGeminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || uiState.isTestingGeminiKey)
                            }

                            if uiState.isEditingGeminiAPIKey {
                                Button("Cancel") {
                                    uiState.draftGeminiAPIKey = ""
                                    uiState.isEditingGeminiAPIKey = false
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }

                    if let okMsg = uiState.geminiTestFeedback {
                        Text(okMsg)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(hex: "#2ECC71"))
                    }
                    if let errMsg = uiState.geminiTestError {
                        Text(errMsg)
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.liveRed)
                    }
                }

                // Classification Controls (disabled until opt-in ON + local key present)
                VStack(alignment: .leading, spacing: 12) {
                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Decision Model")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Calibrated probability models (no generative text tokens).")
                                .font(.system(size: 10.5))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                        Spacer()
                        Picker("Model", selection: modelBinding) {
                            ForEach(GeminiDecisionModel.allCases) { model in
                                Text(model.displayName).tag(model.rawValue)
                            }
                            if GeminiDecisionModel(rawValue: viewModel.settings.geminiDecisionsModel) == nil {
                                Text(viewModel.settings.geminiDecisionsModel).tag(viewModel.settings.geminiDecisionsModel)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 240)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Routing Strategy")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Picker("Routing Mode", selection: modeBinding) {
                            ForEach(GeminiRoutingMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text(viewModel.settings.geminiRoutingMode.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Minimum Match Probability")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Spacer()
                            Text("\(minProbPercent)%")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color(hex: "#38BDF8"))
                        }
                        Slider(value: minProbBinding, in: 50...95, step: 5)
                            .tint(Color(hex: "#38BDF8"))
                        Text("Adjusting this threshold re-filters cached Gemini probabilities immediately on Guide Rebuild (0 API calls).")
                            .font(.system(size: 10.5))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    Toggle(isOn: qualityFilterBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Filter low-effort / clickbait tag videos (4-tier quality score)")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Evaluates informational depth alongside channel fit in the exact same Decisions API forward pass for unsubscribed/tag videos.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Toggle(isOn: thumbnailsBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Include video thumbnails (Multimodal)")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Sends compact JPEG/WebP thumbnails for vague titles. Increases token usage and batches up to \(ConfigConstants.geminiMaxVideosPerMultimodalBatch) videos per request.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    let costCapPresets: [Double] = {
                        let base = GeminiDecisionsPricing.dailyCostCapPresetsUSD
                        let current = viewModel.settings.geminiDailyCostCapUSD
                        if base.contains(where: { abs($0 - current) < 0.0001 }) {
                            return base
                        }
                        return [current] + base
                    }()
                    let snappedCostCapBinding = Binding<Double>(
                        get: {
                            let current = viewModel.settings.geminiDailyCostCapUSD
                            return costCapPresets.first(where: { abs($0 - current) < 0.0001 }) ?? current
                        },
                        set: { newValue in
                            guard abs(viewModel.settings.geminiDailyCostCapUSD - newValue) > 0.0001 else { return }
                            autoSaveSetting { $0.geminiDailyCostCapUSD = newValue }
                        }
                    )

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Daily Spend Cap")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Stops Gemini calls automatically once estimated paid-tier spend reaches this cap (resets midnight Pacific).")
                                .font(.system(size: 10.5))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                        Spacer()
                        Picker("Daily Spend Cap", selection: snappedCostCapBinding) {
                            ForEach(costCapPresets, id: \.self) { preset in
                                Text(GeminiDecisionsPricing.formattedCapPreset(preset)).tag(preset)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 130)
                    }

                    HStack(spacing: 16) {
                        Stepper(value: dailyBudgetBinding, in: 10...5000, step: 25) {
                            Text("Daily Request Cap: \(viewModel.settings.geminiDailyRequestBudget)")
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                        }
                        Spacer()
                        Picker("Max Videos / Run", selection: maxCandidatesBinding) {
                            Text("20 / run").tag(20)
                            Text("40 / run").tag(40)
                            Text("80 / run").tag(80)
                            Text("150 / run").tag(150)
                        }
                        .pickerStyle(.menu)
                        .frame(width: 130)
                    }
                }
                .opacity(controlsActive ? 1.0 : 0.48)
                .disabled(!controlsActive)

                // Usage meters & cache/run controls remain readable even when Gemini is toggled off
                VStack(alignment: .leading, spacing: 12) {
                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    let activeCostCap = viewModel.settings.geminiDailyCostCapUSD
                    let costFraction = activeCostCap > 0
                        ? min(1.0, max(0.0, geminiSnapshot.estimatedCostTodayUSD / activeCostCap))
                        : 0.0
                    let costSeverity: QuotaProgressMetrics.Severity = activeCostCap > 0
                        ? (costFraction >= 0.90 ? .critical : (costFraction >= 0.75 ? .warning : .normal))
                        : .normal
                    let costTint: Color = {
                        switch costSeverity {
                        case .normal: return Color(hex: "#2ECC71")
                        case .warning: return BroadcastTheme.premiumGold
                        case .critical: return BroadcastTheme.liveRed
                        }
                    }()

                    geminiSpendMeterRow(
                        label: "Est. API Spend Today (\(geminiSnapshot.dateKey.isEmpty ? "Pacific" : geminiSnapshot.dateKey))",
                        spentUSD: geminiSnapshot.estimatedCostTodayUSD,
                        capUSD: activeCostCap,
                        fraction: costFraction,
                        severity: costSeverity
                    )

                    let budgetMax = max(1, viewModel.settings.geminiDailyRequestBudget)
                    let budgetFraction = min(1.0, max(0.0, Double(geminiSnapshot.requestsUsedToday) / Double(budgetMax)))
                    let budgetSeverity: QuotaProgressMetrics.Severity = budgetFraction >= 0.90
                        ? .critical
                        : (budgetFraction >= 0.75 ? .warning : .normal)
                    quotaMeterRow(
                        label: "API Calls Today (\(geminiSnapshot.dateKey.isEmpty ? "Pacific" : geminiSnapshot.dateKey))",
                        used: geminiSnapshot.requestsUsedToday,
                        maximum: budgetMax,
                        fraction: budgetFraction,
                        severity: budgetSeverity,
                        unitLabel: "calls"
                    )

                    HStack(spacing: 10) {
                        summaryStatPill(
                            title: "Est. Cost Today",
                            value: GeminiDecisionsPricing.formattedUSD(geminiSnapshot.estimatedCostTodayUSD),
                            tint: costTint
                        )
                        summaryStatPill(
                            title: "Input Tokens Today",
                            value: geminiSnapshot.inputTokensToday.formatted(),
                            tint: Color(hex: "#38BDF8")
                        )
                        summaryStatPill(
                            title: "Cached Decisions",
                            value: geminiSnapshot.cachedDecisionCount.formatted(),
                            tint: Color(hex: "#2ECC71")
                        )
                        summaryStatPill(
                            title: "Gemini-Routed",
                            value: geminiSnapshot.activeGeminiRoutedCount.formatted(),
                            tint: BroadcastTheme.premiumGold
                        )
                    }

                    let thirtyDaySummary: String = {
                        if geminiSnapshot.requests30Days > 0 || geminiSnapshot.inputTokens30Days > 0 {
                            let cost30 = GeminiDecisionsPricing.formattedUSD(geminiSnapshot.estimatedCost30DaysUSD)
                            return "30-day est.: \(cost30) (\(geminiSnapshot.requests30Days.formatted()) calls • \(geminiSnapshot.inputTokens30Days.formatted()) tokens) • Paid tier $0.10 / 1M input tokens (Free tier $0)."
                        }
                        return "Estimated at Google's paid-tier rate of $0.10 / 1M input tokens (0 output tokens; Free-tier keys are $0). Resets midnight Pacific."
                    }()
                    Text(thirtyDaySummary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(BroadcastTheme.textMuted)

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            if let actionErr = uiState.geminiActionError, !actionErr.isEmpty {
                                Text(actionErr)
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.liveRed)
                                    .lineLimit(3)
                            } else if let feedback = uiState.geminiActionFeedback {
                                Text(feedback)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color(hex: "#2ECC71"))
                            } else if let lastErr = geminiSnapshot.lastError, !lastErr.isEmpty {
                                Text(lastErr)
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.liveRed)
                                    .lineLimit(2)
                            } else if let lastSummary = geminiSnapshot.lastSummary, !lastSummary.isEmpty {
                                Text(lastSummary)
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                            } else {
                                Text("Cached positive and negative decisions prevent re-evaluating unchanged videos.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                            }
                            if let lastRun = geminiSnapshot.lastRunAt {
                                Text(formattedLastSyncText(unix: lastRun))
                                    .font(.system(size: 10))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                            }
                        }

                        Spacer()

                        if let onClearCache = accountContext.onClearGeminiCache {
                            Button("Clear Cache") {
                                Task {
                                    uiState.isClearingGeminiCache = true
                                    uiState.geminiActionFeedback = nil
                                    uiState.geminiActionError = nil
                                    defer { uiState.isClearingGeminiCache = false }
                                    do {
                                        let removed = try await onClearCache()
                                        uiState.geminiActionFeedback = "Cleared \(removed) cached Gemini decision(s)."
                                    } catch {
                                        uiState.geminiActionError = error.localizedDescription
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(
                                geminiSnapshot.cachedDecisionCount == 0
                                    || uiState.isClearingGeminiCache
                                    || uiState.isReroutingWithGemini
                                    || geminiSnapshot.isRoutingInProgress
                            )
                        }

                        if let onReroute = accountContext.onRerouteWithGeminiNow {
                            Button {
                                Task {
                                    uiState.isReroutingWithGemini = true
                                    uiState.geminiActionFeedback = nil
                                    uiState.geminiActionError = nil
                                    defer { uiState.isReroutingWithGemini = false }
                                    do {
                                        uiState.geminiActionFeedback = try await onReroute()
                                    } catch {
                                        uiState.geminiActionError = error.localizedDescription
                                    }
                                }
                            } label: {
                                if uiState.isReroutingWithGemini || geminiSnapshot.isRoutingInProgress {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.mini)
                                        Text("Routing…")
                                    }
                                } else {
                                    Label("Re-route with Gemini", systemImage: "sparkles")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(hex: "#0284C7"))
                            .disabled(
                                !controlsActive
                                    || !viewModel.settings.autoRouteFeedVideosToThemes
                                    || uiState.isReroutingWithGemini
                                    || geminiSnapshot.isRoutingInProgress
                            )
                        }
                    }
                }
            }
        }
    }

    private var blockedAndMutedChannelsCard: some View {
        let filtered = BlockedChannelsFilter.filter(
            blockedChannels: viewModel.blockedChannels,
            themeExclusions: viewModel.themeExclusions,
            showLessChannels: viewModel.showLessChannels,
            query: uiState.blockedSearchQuery
        )
        let totalRawCount = viewModel.blockedChannels.count
            + viewModel.themeExclusions.count
            + viewModel.showLessChannels.count

        return settingsCard(
            title: "Blocked, Muted & Reduced Channels (\(totalRawCount))",
            systemImage: "hand.raised.slash"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(BroadcastTheme.textMuted)
                    TextField("Search blocked, muted, or reduced channels...", text: $uiState.blockedSearchQuery)
                        .textFieldStyle(.plain)
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    if !uiState.blockedSearchQuery.isEmpty {
                        Button {
                            uiState.blockedSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(BroadcastTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                )

                if totalRawCount == 0 {
                    Text("No globally blocked, theme-muted, or reduced-frequency channels. Creators hidden or marked \"Show Less\" via the player appear here.")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textMuted)
                } else if filtered.isEmpty {
                    Text("No blocked, muted, or reduced entries match \"\(uiState.blockedSearchQuery)\".")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textMuted)
                } else {
                    if !filtered.blockedChannels.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Globally Blocked Channels (\(filtered.blockedChannels.count))")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(BroadcastTheme.liveRed)

                            ForEach(filtered.blockedChannels) { channel in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(channel.title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(BroadcastTheme.textPrimary)
                                        Text(channel.handle ?? channel.channelId)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(BroadcastTheme.textMuted)
                                    }

                                    Spacer()

                                    Button("Unblock") {
                                        Task { await viewModel.unblockChannel(channel.channelId) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.isBusy)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                            }
                        }
                    }

                    if !filtered.themeExclusions.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Theme-Muted Creators (\(filtered.themeExclusions.count))")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(BroadcastTheme.premiumGold)

                            ForEach(filtered.themeExclusions) { row in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.channelTitle)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(BroadcastTheme.textPrimary)
                                        HStack(spacing: 6) {
                                            Text("Muted in \(row.themeName)")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(BroadcastTheme.premiumGold)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(BroadcastTheme.premiumGold.opacity(0.14), in: Capsule())

                                            Text(formattedUnixDate(row.exclusion.excludedAt))
                                                .font(.system(size: 10))
                                                .foregroundStyle(BroadcastTheme.textMuted)
                                        }
                                    }

                                    Spacer()

                                    Button("Restore to Theme") {
                                        Task {
                                            await viewModel.unmuteChannel(
                                                row.exclusion.channelId,
                                                fromTheme: row.exclusion.themeId
                                            )
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.isBusy)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                            }
                        }
                    }

                    if !filtered.showLessChannels.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Showing Less From (\(filtered.showLessChannels.count))")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color(hex: "#F97316"))

                            ForEach(filtered.showLessChannels) { row in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.channelTitle)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(BroadcastTheme.textPrimary)
                                        HStack(spacing: 6) {
                                            Text(row.levelBadgeLabel)
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(Color(hex: "#F97316"))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color(hex: "#F97316").opacity(0.14), in: Capsule())

                                            Text(row.handle ?? row.channelId)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(BroadcastTheme.textMuted)
                                        }
                                    }

                                    Spacer()

                                    Button("Reset Frequency") {
                                        Task {
                                            await viewModel.resetShowLessChannel(row.channelId)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(viewModel.isBusy)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 3: Playback, Audio & Full Screen

    private var playbackAudioTabView: some View {
        let qualityBinding = settingBinding(\.defaultQuality)
        let audioModeBinding = settingBinding(\.audioNormalizationMode)
        let maxBoostBinding = settingBinding(\.maxNormalizationBoostDb)
        let speechModeBinding = settingBinding(\.speechEnhancementMode)
        let fullScreenBinding = settingBinding(\.launchFullScreenOnSelect)
        let continuousPlayBinding = settingBinding(\.continuousPlay)
        let resumePartialBinding = settingBinding(\.resumePartiallyWatchedVideos)
        let skipEndScreenBinding = settingBinding(\.skipEndScreenEnabled)
        let skipEndLeadMsBinding = settingBinding(\.skipEndScreenLeadMs)
        let tuningModeBinding = settingBinding(\.channelTuningMode)

        return VStack(alignment: .leading, spacing: 16) {
            tabTitleHeader(
                title: "Playback, Audio & Full Screen",
                subtitle: "Stream quality enforcement, native macOS CoreAudio loudness normalization, AI speech restoration, and channel tuning."
            )

            settingsCard(title: "Video Stream Quality", systemImage: "4k.tv") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Default Video Quality")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        Text("YouTube Premium accounts prefer enhanced bitrate 1080p streams when selected.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    Spacer()

                    Picker("Default Video Quality", selection: qualityBinding) {
                        ForEach(VideoQualityPreference.allCases, id: \.self) { quality in
                            Text(quality.displayName).tag(quality)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 280)
                }
            }

            settingsCard(title: "Audio Loudness Normalization", systemImage: "speaker.wave.3") {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Audio Loudness Normalization", selection: audioModeBinding) {
                        ForEach(AudioNormalizationMode.allCases, id: \.self) { mode in
                            Text(mode.shortBadge == "Off" ? "Off" : mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Max Amplification Boost Cap")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Spacer()
                            Text(String(format: "+%.0f dB", viewModel.settings.maxNormalizationBoostDb))
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.accentBlue)
                        }
                        Slider(value: maxBoostBinding, in: 0.0...12.0, step: 1.0)
                            .tint(BroadcastTheme.accentBlue)
                        Text("Caps how much quiet videos can be boosted (default +6 dB) to prevent over-amplifying room noise or degrading vocal quality.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    let overrideCount = viewModel.settings.perThemeAudioOverrides.count
                    Text(overrideCount > 0
                         ? "\(overrideCount) theme\(overrideCount == 1 ? "" : "s") currently override global audio normalization in Themes & Channels."
                         : "Per-theme overrides (e.g., Attenuate Only for music channels) can be set in Themes & Channels.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }
            }

            settingsCard(title: "AI Speech Restoration & Noise Reduction", systemImage: "person.wave.2") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Uses macOS CoreAudio with Apple's on-device neural Voice Isolation model, a 5-band speech restoration EQ (removes HVAC hum, boxy room reverb, and camera hiss while lifting vocal clarity), and dynamic speech leveling. Ideal for noisy police interrogations, bodycam footage, and distant room microphones.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    Picker("AI Speech Restoration", selection: speechModeBinding) {
                        ForEach(SpeechEnhancementMode.allCases) { mode in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(mode.displayName)
                            }
                            .tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    if let statusLabel = accountContext.nativeAudioEngineStatusLabel {
                        Divider().overlay(BroadcastTheme.hairlineBorder)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(
                                        accountContext.nativeAudioEngineIsHealthyActive
                                            ? Color(hex: "#2ECC71")
                                            : (accountContext.nativeAudioEngineIsUnavailable
                                                ? BroadcastTheme.liveRed
                                                : (accountContext.nativeAudioEngineNeedsPermission
                                                    ? BroadcastTheme.premiumGold
                                                    : BroadcastTheme.textMuted))
                                    )
                                    .frame(width: 7, height: 7)
                                Text("CoreAudio Studio Engine: \(statusLabel)")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                                Spacer()
                                if accountContext.nativeAudioEngineNeedsPermission {
                                    Button("Open Privacy Settings") {
                                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
                                            NSWorkspace.shared.open(url)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button("Retry") {
                                        accountContext.onRetryNativeAudioEngine?()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }

                            if let detail = accountContext.nativeAudioEngineDetailMessage, !detail.isEmpty {
                                Text(detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(
                                        accountContext.nativeAudioEngineIsUnavailable
                                            ? BroadcastTheme.liveRed
                                            : BroadcastTheme.premiumGold
                                    )
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            if let diag = accountContext.nativeAudioEngineDiagnosticsLine, !diag.isEmpty {
                                Text(diag)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }

            settingsCard(title: "Full Screen & Channel Tuning", systemImage: "arrow.up.left.and.arrow.down.right") {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle(isOn: fullScreenBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Launch full screen directly on video selection")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Clicking a program in the EPG grid opens full-screen lean-back viewing immediately.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    Toggle(isOn: continuousPlayBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Continuous Play (Auto-Play Next)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Automatically advance to the next scheduled program on the active themed channel.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    Toggle(isOn: resumePartialBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Resume Partially Watched Videos")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Automatically pick up where you left off on unfinished videos, including after restarting the app or returning months later.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(isOn: skipEndScreenBinding) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Skip End-Screen (\"Recommended for you\")")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                                Text("Advance cleanly in the final milliseconds before YouTube's end-screen appears, mark it 100% watched, and start the next video.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                            }
                        }
                        .toggleStyle(.switch)

                        if viewModel.settings.skipEndScreenEnabled {
                            HStack {
                                Text("Skip before end:")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                                Spacer()
                                Picker("Skip Lead Milliseconds", selection: skipEndLeadMsBinding) {
                                    ForEach([200, 400, 750, 1500, 3000, 5000], id: \.self) { ms in
                                        Text(formatEndScreenLeadLabel(ms)).tag(ms)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 340)
                            }
                        }
                    }

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Channel Tuning Mode")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Choose whether tuning into a channel starts from 0:00 or joins mid-broadcast at the live EPG clock.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }

                        Spacer()

                        Picker("Channel Tuning Mode", selection: tuningModeBinding) {
                            ForEach(ChannelTuningMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 280)
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: SponsorBlock

    private var sponsorBlockTabView: some View {
        let masterToggleBinding = settingBinding(\.sponsorBlockEnabled)

        return VStack(alignment: .leading, spacing: 16) {
            tabTitleHeader(
                title: "SponsorBlock",
                subtitle: "Privacy-preserving SHA-256 hash-prefix lookup and per-category skipping rules."
            )

            settingsCard(title: "Master SponsorBlock Control", systemImage: "shield.lefthalf.filled") {
                HStack {
                    Toggle(isOn: masterToggleBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Enable SponsorBlock Auto-Skip & Scrub Bar Markers")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Auto-Skip segments also shorten EPG slot durations to reflect true watched runtime.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Spacer()

                    Button("Reset Defaults") {
                        autoSaveSetting {
                            $0.sponsorBlockEnabled = true
                            $0.sponsorBlockCategoryRules = CurationSettings.defaultSponsorBlockRules
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            settingsCard(title: "Per-Category Behavior Matrix", systemImage: "list.bullet.rectangle") {
                VStack(spacing: 10) {
                    ForEach(SponsorCategory.allCases, id: \.self) { category in
                        let ruleBinding = Binding<SponsorCategoryBehavior>(
                            get: { viewModel.settings.sponsorBlockCategoryRules[category] ?? .off },
                            set: { newBehavior in
                                autoSaveSetting { $0.sponsorBlockCategoryRules[category] = newBehavior }
                            }
                        )

                        HStack(spacing: 12) {
                            Circle()
                                .fill(BroadcastTheme.sponsorColor(for: category))
                                .frame(width: 10, height: 10)

                            Text(category.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                                .frame(width: 170, alignment: .leading)

                            Spacer()

                            Picker(category.displayName, selection: ruleBinding) {
                                ForEach(SponsorCategoryBehavior.allCases, id: \.self) { behavior in
                                    Text(behavior.displayName).tag(behavior)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 380)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                        .opacity(viewModel.settings.sponsorBlockEnabled ? 1.0 : 0.45)
                        .disabled(!viewModel.settings.sponsorBlockEnabled)
                    }
                }
            }
        }
    }

    // MARK: - Tab 5: Account & Sync

    private var accountSyncTabView: some View {
        let quotaMetrics = QuotaProgressMetrics(status: viewModel.quotaStatus)

        return VStack(alignment: .leading, spacing: 16) {
            tabTitleHeader(
                title: "Account & Sync",
                subtitle: "Google OAuth API credentials, YouTube Premium media session, daily quota telemetry, Takeout import, and sync diagnostics."
            )

            // 1. Google OAuth Desktop App Client ID & Sign-In (auto-collapses once signed in)
            let oauthSummary = accountContext.accountEmail.map { "Signed in as \($0)" } ?? "Connected to YouTube Data API"
            let oauthActionBadge = accountContext.hasConfiguredClientID ? "Next Step: Sign In" : "Action Needed"
            collapsibleAccountSection(
                id: "oauth",
                title: "Google OAuth 2.0 (YouTube Data API v3)",
                systemImage: "key.fill",
                isCompleted: accountContext.isOAuthSignedIn,
                completedSummary: oauthSummary,
                incompleteBadge: oauthActionBadge
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(accountContext.isOAuthSignedIn ? Color(hex: "#2ECC71") : BroadcastTheme.premiumGold)
                                    .frame(width: 8, height: 8)
                                Text(accountContext.isOAuthSignedIn
                                     ? "Connected to YouTube Data API"
                                     : (accountContext.hasConfiguredClientID
                                        ? "Client ID Saved — Click Sign In with Google to Finish"
                                        : "Desktop App Client ID Not Configured"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                            }
                            if let masked = accountContext.maskedClientID {
                                Text("Client ID: \(masked)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                            }
                            if accountContext.isOAuthSignedIn {
                                Text("Signed in as \(accountContext.accountEmail ?? "Authenticated Google Account")")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color(hex: "#2ECC71"))
                            } else if accountContext.hasConfiguredClientID {
                                Text("Click the blue Sign In with Google button to authorize read-only YouTube subscription & video sync.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                            } else {
                                Text("Import client_secret_*.json or paste your Desktop OAuth Client ID below.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.textSecondary)
                            }
                        }

                        Spacer()

                        if accountContext.isOAuthSignedIn {
                            if let onSyncSubs = accountContext.onSyncSubscriptionsAndBuildGuide {
                                Button {
                                    Task {
                                        uiState.isPerformingOAuthAction = true
                                        defer { uiState.isPerformingOAuthAction = false }
                                        await onSyncSubs()
                                    }
                                } label: {
                                    Label(uiState.isPerformingOAuthAction ? "Syncing…" : "Sync Subscriptions & Build Guide", systemImage: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(BroadcastTheme.accentBlue)
                                .disabled(uiState.isPerformingOAuthAction)
                            }

                            Button("Sign Out") {
                                guard let onSignOut = accountContext.onOAuthSignOut else { return }
                                Task {
                                    uiState.isPerformingOAuthAction = true
                                    defer { uiState.isPerformingOAuthAction = false }
                                    await onSignOut()
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(uiState.isPerformingOAuthAction || accountContext.onOAuthSignOut == nil)
                        } else {
                            if uiState.isPerformingOAuthAction {
                                Button("Cancel") {
                                    uiState.oauthActionGeneration &+= 1
                                    uiState.isPerformingOAuthAction = false
                                    accountContext.onCancelOAuthSignIn?()
                                }
                                .buttonStyle(.bordered)
                            } else if let onOpenFlow = accountContext.onOpenStartupLoginFlow {
                                Button("Google Login Wizard") {
                                    onOpenFlow()
                                }
                                .buttonStyle(.bordered)
                            }

                            Button(uiState.isPerformingOAuthAction ? "Waiting for Browser…" : "Sign In with Google") {
                                guard let onSignIn = accountContext.onOAuthSignIn else { return }
                                uiState.oauthActionGeneration &+= 1
                                let gen = uiState.oauthActionGeneration
                                Task {
                                    uiState.isPerformingOAuthAction = true
                                    defer {
                                        if uiState.oauthActionGeneration == gen {
                                            uiState.isPerformingOAuthAction = false
                                        }
                                    }
                                    await onSignIn()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(BroadcastTheme.accentBlue)
                            .disabled(uiState.isPerformingOAuthAction || accountContext.onOAuthSignIn == nil || !accountContext.hasConfiguredClientID)
                        }
                    }

                    if let status = viewModel.statusMessage, !status.isEmpty {
                        Text(status)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(hex: "#2ECC71"))
                    }
                    if let error = viewModel.errorMessage, !error.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.liveRed)
                            Text(error)
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.liveRed)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(BroadcastTheme.liveRed.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    }

                    if accountContext.onSaveOAuthCredentials != nil || accountContext.onImportOAuthClientJSON != nil {
                        Divider().overlay(BroadcastTheme.hairlineBorder)

                        HStack(spacing: 10) {
                            if let onImport = accountContext.onImportOAuthClientJSON {
                                Button {
                                    guard let url = accountContext.onChooseOAuthJSONURL() else { return }
                                    Task {
                                        uiState.isPerformingOAuthAction = true
                                        uiState.oauthConfigError = nil
                                        uiState.oauthConfigFeedback = nil
                                        defer { uiState.isPerformingOAuthAction = false }
                                        do {
                                            let savedId = try await onImport(url)
                                            uiState.draftOAuthClientID = savedId
                                            uiState.oauthConfigFeedback = "Imported and saved Google OAuth client to Keychain."
                                        } catch {
                                            uiState.oauthConfigError = error.localizedDescription
                                        }
                                    }
                                } label: {
                                    Label("Import client_secret.json…", systemImage: "doc.badge.plus")
                                }
                                .buttonStyle(.bordered)
                                .disabled(uiState.isPerformingOAuthAction)
                            }

                            Button(uiState.isEditingOAuthClient ? "Hide Client ID Form" : (accountContext.hasConfiguredClientID ? "Edit Client ID" : "Enter Client ID")) {
                                uiState.isEditingOAuthClient.toggle()
                            }
                            .buttonStyle(.bordered)
                            .disabled(uiState.isPerformingOAuthAction)

                            Spacer()
                        }

                        if uiState.isEditingOAuthClient || !accountContext.hasConfiguredClientID {
                            OAuthClientSetupGuideView(
                                expandedByDefault: !accountContext.hasConfiguredClientID,
                                isBusy: uiState.isPerformingOAuthAction,
                                onImportJSONFile: accountContext.onImportOAuthClientJSON == nil ? nil : { @MainActor fileURL in
                                    guard let onImport = accountContext.onImportOAuthClientJSON else { return }
                                    Task {
                                        uiState.isPerformingOAuthAction = true
                                        uiState.oauthConfigError = nil
                                        uiState.oauthConfigFeedback = nil
                                        defer { uiState.isPerformingOAuthAction = false }
                                        do {
                                            let savedId = try await onImport(fileURL)
                                            uiState.draftOAuthClientID = savedId
                                            uiState.oauthConfigFeedback = "Imported \(fileURL.lastPathComponent) and saved to Keychain."
                                            uiState.isEditingOAuthClient = false
                                        } catch {
                                            uiState.oauthConfigError = error.localizedDescription
                                        }
                                    }
                                },
                                onChooseJSONFile: accountContext.onImportOAuthClientJSON == nil ? nil : { @MainActor in
                                    guard let onImport = accountContext.onImportOAuthClientJSON,
                                          let url = accountContext.onChooseOAuthJSONURL() else { return }
                                    Task {
                                        uiState.isPerformingOAuthAction = true
                                        uiState.oauthConfigError = nil
                                        uiState.oauthConfigFeedback = nil
                                        defer { uiState.isPerformingOAuthAction = false }
                                        do {
                                            let savedId = try await onImport(url)
                                            uiState.draftOAuthClientID = savedId
                                            uiState.oauthConfigFeedback = "Imported \(url.lastPathComponent) and saved to Keychain."
                                            uiState.isEditingOAuthClient = false
                                        } catch {
                                            uiState.oauthConfigError = error.localizedDescription
                                        }
                                    }
                                }
                            )

                            VStack(alignment: .leading, spacing: 8) {
                                TextField("Google OAuth Desktop Client ID (*.apps.googleusercontent.com) or pasted JSON", text: $uiState.draftOAuthClientID)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))

                                SecureField("Optional Client Secret (auto-filled when importing client_secret_*.json)", text: $uiState.draftOAuthClientSecret)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))

                                HStack {
                                    Text("Saved securely in macOS Keychain — no environment variables needed.")
                                        .font(.system(size: 11))
                                        .foregroundStyle(BroadcastTheme.textMuted)
                                    Spacer()
                                    if let onSave = accountContext.onSaveOAuthCredentials {
                                        Button("Save Credentials") {
                                            Task {
                                                uiState.isPerformingOAuthAction = true
                                                uiState.oauthConfigError = nil
                                                uiState.oauthConfigFeedback = nil
                                                defer { uiState.isPerformingOAuthAction = false }
                                                do {
                                                    let secret = uiState.draftOAuthClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                                                    try await onSave(uiState.draftOAuthClientID, secret.isEmpty ? nil : secret)
                                                    uiState.oauthConfigFeedback = "Saved Google OAuth Client ID to Keychain."
                                                    uiState.isEditingOAuthClient = false
                                                } catch {
                                                    uiState.oauthConfigError = error.localizedDescription
                                                }
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(BroadcastTheme.accentBlue)
                                        .disabled(uiState.isPerformingOAuthAction || uiState.draftOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                    }
                                }
                            }
                            .padding(12)
                            .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 8))
                        }

                        if let feedback = uiState.oauthConfigFeedback {
                            Text(feedback)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color(hex: "#2ECC71"))
                        }
                        if let err = uiState.oauthConfigError {
                            Text(err)
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.liveRed)
                        }
                    }
                }
            }

            // 2. Media Session (WKWebsiteDataStore) Health & GoogleSignInSheetView (auto-collapses once ready)
            collapsibleAccountSection(
                id: "media_session",
                title: "YouTube Media Session (WKWebsiteDataStore)",
                systemImage: "play.tv",
                isCompleted: uiState.mediaSessionHealth.hasPremiumSessionCookies,
                completedSummary: "YouTube Premium Ready • \(uiState.mediaSessionHealth.cookieCount) cookies",
                incompleteBadge: "Action Needed"
            ) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            mediaSessionBadge
                            Text("\(uiState.mediaSessionHealth.cookieCount) active session cookies")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textMuted)
                        }

                        Text("Shared persistent WebKit session powering ad-free YouTube Premium playback and background history sync.")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    Spacer()

                    Button {
                        Task { await refreshMediaSessionHealth() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(uiState.isCheckingMediaSession)
                    .help("Refresh Media Session Status")

                    if uiState.mediaSessionHealth.hasPremiumSessionCookies {
                        Button("Re-Sign In to YouTube") {
                            uiState.isPresentingSignInSheet = true
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button("Sign In to YouTube (Media Session)") {
                            uiState.isPresentingSignInSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(BroadcastTheme.accentBlue)
                    }
                }
            }

            // 3. Live YouTube Data API v3 Daily Quota Meter
            settingsCard(title: "YouTube Data API v3 Daily Quota Meter", systemImage: "gauge.with.dots.needle.67percent") {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Quota Ledger Day (UTC)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Spacer()
                        Text(viewModel.quotaStatus.dateKey)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                    }

                    quotaMeterRow(
                        label: "Total Daily API Budget",
                        used: viewModel.quotaStatus.totalUnitsUsed,
                        maximum: viewModel.quotaStatus.maxDailyUnits,
                        fraction: quotaMetrics.totalFraction,
                        severity: quotaMetrics.totalSeverity
                    )

                    quotaMeterRow(
                        label: "Discovery Search Budget (search.list)",
                        used: viewModel.quotaStatus.searchUnitsUsed,
                        maximum: viewModel.quotaStatus.maxDailySearchUnits,
                        fraction: quotaMetrics.searchFraction,
                        severity: quotaMetrics.searchSeverity
                    )

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    HStack(spacing: 14) {
                        summaryStatPill(
                            title: "Stored Videos (Local Cache)",
                            value: "\(viewModel.cachedVideoCount.formatted())",
                            tint: Color(hex: "#2ECC71")
                        )
                        summaryStatPill(
                            title: "Stored Channels",
                            value: "\(viewModel.cachedChannelCount.formatted())",
                            tint: BroadcastTheme.accentBlue
                        )
                    }
                    .padding(10)
                    .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 8))
                }
            }

            // 4. Google Takeout Watch History Importer (auto-collapses once imported)
            let takeoutCompleted = (viewModel.lastTakeoutSummary?.importedCount ?? 0) > 0
            let takeoutSummaryText = viewModel.lastTakeoutSummary.map {
                "Imported \($0.importedCount.formatted()) entries"
            } ?? "Optional"
            collapsibleAccountSection(
                id: "takeout",
                title: "Google Takeout Watch History Importer",
                systemImage: "doc.badge.arrow.up",
                isCompleted: takeoutCompleted,
                completedSummary: takeoutSummaryText,
                incompleteBadge: "Optional"
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Import watch-history.json")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Bulk-seed historical watched videos so TubeGuide avoids replaying videos you already saw and can suggest personalized themes.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }

                        Spacer()

                        if let onSuggestThemes = accountContext.onOpenThemeRecommendations {
                            Button {
                                onSuggestThemes()
                            } label: {
                                Label("Suggest Themes", systemImage: "wand.and.stars")
                            }
                            .buttonStyle(.bordered)
                        }

                        Button {
                            if let fileURL = accountContext.onChooseTakeoutURL() {
                                Task {
                                    await viewModel.importTakeout(from: fileURL)
                                    if viewModel.errorMessage == nil {
                                        accountContext.onTakeoutImportCompleted?(fileURL)
                                    }
                                }
                            }
                        } label: {
                            Label("Import Takeout JSON...", systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isBusy)
                    }

                    if let summary = viewModel.lastTakeoutSummary {
                        HStack(spacing: 14) {
                            summaryStatPill(title: "Total Entries", value: "\(summary.totalEntries)", tint: BroadcastTheme.textPrimary)
                            summaryStatPill(title: "Imported", value: "\(summary.importedCount)", tint: Color(hex: "#2ECC71"))
                            summaryStatPill(title: "Duplicates Skipped", value: "\(summary.skippedDuplicates)", tint: BroadcastTheme.accentBlue)
                            summaryStatPill(title: "Malformed", value: "\(summary.malformedCount)", tint: BroadcastTheme.premiumGold)
                        }
                        .padding(10)
                        .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 8))
                    }

                    TakeoutExportGuideView(expandedByDefault: false)
                }
            }

            // 5. Offscreen /feed/history Background Sync (auto-collapses once synced cleanly)
            let historySyncCompleted = uiState.historySyncStatus.lastSyncedCount > 0
                && (uiState.historySyncStatus.lastError?.isEmpty ?? true)
            collapsibleAccountSection(
                id: "history_sync",
                title: "Offscreen YouTube Watch History Sync (/feed/history)",
                systemImage: "clock.arrow.2.circlepath",
                isCompleted: historySyncCompleted,
                completedSummary: "Synced \(uiState.historySyncStatus.lastSyncedCount) videos",
                incompleteBadge: uiState.mediaSessionHealth.hasPremiumSessionCookies ? "Ready" : "Needs Media Session"
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(uiState.historySyncStatus.isRunning ? Color(hex: "#2ECC71") : BroadcastTheme.textMuted)
                                    .frame(width: 8, height: 8)
                                Text(uiState.historySyncStatus.isRunning ? "Background Sync Active" : "Background Sync Idle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                            }
                            Text("\(formattedLastSyncText(unix: uiState.historySyncStatus.lastSyncAt)) • Last batch: \(uiState.historySyncStatus.lastSyncedCount) videos")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)

                            if let lastError = uiState.historySyncStatus.lastError, !lastError.isEmpty {
                                Text(lastError)
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.liveRed)
                            } else if let feedback = uiState.historySyncFeedback {
                                Text(feedback)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(hex: "#2ECC71"))
                            }
                        }

                        Spacer()

                        if let onSuggestThemes = accountContext.onOpenThemeRecommendations {
                            Button {
                                onSuggestThemes()
                            } label: {
                                Label("Suggest Themes", systemImage: "wand.and.stars")
                            }
                            .buttonStyle(.bordered)
                        }

                        Button {
                            Task { await triggerWatchHistorySync() }
                        } label: {
                            Label("Sync Watch History Now", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .disabled(uiState.isSyncingWatchHistory || (historySyncService == nil && accountContext.onSyncWatchHistoryNow == nil))
                    }
                }
            }

            // 6. iCloud Sync (CloudKit / iCloud Drive — auto-collapses once synced cleanly)
            let cloudBackendLabel = accountContext.cloudSyncBackendName ?? ConfigConstants.cloudKitContainerId
            let cloudSyncCompleted = viewModel.cloudSyncStatus.accountAvailable
                && viewModel.cloudSyncStatus.lastSyncedAt != nil
                && (viewModel.cloudSyncStatus.lastError?.isEmpty ?? true)
            let cloudCompletedSummary = viewModel.cloudSyncStatus.lastSyncedAt.map {
                "Synced via \(cloudBackendLabel) • \(formattedUnixDate($0))"
            } ?? "Synced via \(cloudBackendLabel)"

            collapsibleAccountSection(
                id: "icloud_sync",
                title: "iCloud Sync",
                systemImage: "icloud.and.arrow.up",
                isCompleted: cloudSyncCompleted,
                completedSummary: cloudCompletedSummary,
                incompleteBadge: viewModel.cloudSyncStatus.accountAvailable ? "Ready" : "Unavailable"
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        diagnosticColumn(title: "Backend", value: cloudBackendLabel, monospace: false)
                        diagnosticColumn(
                            title: "Status",
                            value: viewModel.cloudSyncStatus.accountAvailable ? "Available" : "Unavailable",
                            monospace: false
                        )
                        diagnosticColumn(
                            title: "Pending Deltas",
                            value: "\(viewModel.cloudSyncStatus.pendingChangesCount)",
                            monospace: true
                        )
                        diagnosticColumn(
                            title: "Last Synced",
                            value: viewModel.cloudSyncStatus.lastSyncedAt.map(formattedUnixDate) ?? "Never",
                            monospace: false
                        )
                    }

                    if let backupSummary = accountContext.availableCloudBackupSummary, !backupSummary.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "icloud.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(hex: "#2ECC71"))
                            Text("Stored in iCloud: \(backupSummary)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }

                    if let cloudErr = viewModel.cloudSyncStatus.lastError, !cloudErr.isEmpty {
                        Text("Last iCloud error: \(cloudErr)")
                            .font(.system(size: 11))
                            .foregroundStyle(BroadcastTheme.liveRed)
                    }

                    Divider().overlay(BroadcastTheme.hairlineBorder)

                    Toggle(isOn: Binding(
                        get: { viewModel.settings.syncAuthSessionsViaICloud },
                        set: { newValue in
                            viewModel.settings.syncAuthSessionsViaICloud = newValue
                            Task {
                                await viewModel.saveSettings()
                                if newValue, let onSync = accountContext.onSyncICloudNow {
                                    await onSync()
                                }
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sync Google & YouTube Sign-In via iCloud Drive (Opt-In, Encrypted)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                            Text("Off by default. Encrypts OAuth tokens and .youtube.com cookies with AES-256-GCM using a key stored in iCloud Keychain (requires a signed build).")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(!viewModel.settings.cloudKitSyncEnabled)

                    HStack(spacing: 10) {
                        if let onClear = accountContext.onClearCloudAuthSessions,
                           accountContext.hasSyncedCloudAuthSession {
                            Button(role: .destructive) {
                                Task { await onClear() }
                            } label: {
                                Label("Clear Cloud Sessions", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .disabled(viewModel.isBusy)
                        }

                        Spacer()

                        if let onRestore = accountContext.onRestoreFromICloud,
                           accountContext.availableCloudBackupSummary != nil {
                            Button {
                                Task { await onRestore() }
                            } label: {
                                Label("Restore from iCloud", systemImage: "icloud.and.arrow.down")
                            }
                            .buttonStyle(.bordered)
                            .disabled(viewModel.isBusy || !viewModel.cloudSyncStatus.accountAvailable)
                        }

                        Button {
                            Task {
                                if let onSync = accountContext.onSyncICloudNow {
                                    await onSync()
                                } else {
                                    await viewModel.triggerCloudSync()
                                }
                            }
                        } label: {
                            Label("Run iCloud Sync Now", systemImage: "arrow.triangle.2.circlepath.icloud")
                        }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.isBusy || !viewModel.settings.cloudKitSyncEnabled)
                    }
                }
            }
        }
    }

    // MARK: - Subcomponents & Helpers

    private func collapsibleAccountSection<Content: View>(
        id: String,
        title: String,
        systemImage: String,
        isCompleted: Bool,
        completedSummary: String,
        incompleteBadge: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let expanded = uiState.isSectionExpanded(id: id, isCompleted: isCompleted)
        let badgeTint: Color = isCompleted
            ? Color(hex: "#2ECC71")
            : (incompleteBadge == "Optional" || incompleteBadge == "Ready" ? BroadcastTheme.textSecondary : BroadcastTheme.premiumGold)

        return VStack(alignment: .leading, spacing: 12) {
            Button {
                if isCompleted {
                    uiState.toggleCompletedSection(id: id)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isCompleted ? "checkmark.circle.fill" : systemImage)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isCompleted ? Color(hex: "#2ECC71") : BroadcastTheme.accentBlue)

                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    if isCompleted {
                        Text(completedSummary)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(hex: "#2ECC71"))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(hex: "#2ECC71").opacity(0.14), in: Capsule())
                    } else {
                        Text(incompleteBadge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(badgeTint)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(badgeTint.opacity(0.15), in: Capsule())
                    }

                    Spacer()

                    if isCompleted {
                        HStack(spacing: 4) {
                            Text(expanded ? "Hide" : "Manage")
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(BroadcastTheme.textMuted)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                content()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BroadcastTheme.panelBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isCompleted ? Color(hex: "#2ECC71").opacity(0.32) : BroadcastTheme.hairlineBorder,
                    lineWidth: 1
                )
        )
    }

    private var mediaSessionBadge: some View {
        let color: Color
        let label: String
        if uiState.mediaSessionHealth.hasPremiumSessionCookies {
            color = Color(hex: "#2ECC71")
            label = "YouTube Premium Ready"
        } else if uiState.mediaSessionHealth.isSignedIn {
            color = BroadcastTheme.premiumGold
            label = "Google Session Partial"
        } else {
            color = BroadcastTheme.textMuted
            label = "Not Signed In"
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
    }

    private func geminiSpendMeterRow(
        label: String,
        spentUSD: Double,
        capUSD: Double,
        fraction: Double,
        severity: QuotaProgressMetrics.Severity
    ) -> some View {
        let barColor: Color
        switch severity {
        case .normal: barColor = Color(hex: "#2ECC71")
        case .warning: barColor = BroadcastTheme.premiumGold
        case .critical: barColor = BroadcastTheme.liveRed
        }
        let spentLabel = GeminiDecisionsPricing.formattedUSD(spentUSD)
        let rightReadout = capUSD > 0
            ? "\(spentLabel) / \(GeminiDecisionsPricing.formattedUSD(capUSD, showSubCentPrecision: false))"
            : "\(spentLabel) (no cap)"

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Spacer()
                Text(rightReadout)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(barColor)
            }

            if capUSD > 0 {
                GeometryReader { geo in
                    let width = max(1, geo.size.width)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(BroadcastTheme.surfaceBackground)
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(fraction > 0 ? 4 : 0, width * fraction))
                    }
                }
                .frame(height: 8)
                .overlay(
                    Capsule()
                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 0.75)
                )
            }
        }
    }

    private func quotaMeterRow(
        label: String,
        used: Int,
        maximum: Int,
        fraction: Double,
        severity: QuotaProgressMetrics.Severity,
        unitLabel: String = "units"
    ) -> some View {
        let barColor: Color
        switch severity {
        case .normal: barColor = BroadcastTheme.accentBlue
        case .warning: barColor = BroadcastTheme.premiumGold
        case .critical: barColor = BroadcastTheme.liveRed
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Spacer()
                Text("\(used.formatted()) / \(maximum.formatted()) \(unitLabel)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(barColor)
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(BroadcastTheme.surfaceBackground)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(fraction > 0 ? 4 : 0, width * fraction))
                }
            }
            .frame(height: 8)
            .overlay(
                Capsule()
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 0.75)
            )
        }
    }

    private func summaryStatPill(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(BroadcastTheme.textMuted)
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diagnosticColumn(title: String, value: String, monospace: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textMuted)
            Text(value)
                .font(monospace ? .system(size: 11, design: .monospaced) : .system(size: 11, weight: .medium))
                .foregroundStyle(BroadcastTheme.textPrimary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tabTitleHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(BroadcastTheme.textPrimary)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(BroadcastTheme.textSecondary)
        }
    }

    private func settingsCard<Content: View>(
        title: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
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

    private func settingBinding<Value: Equatable>(
        _ keyPath: WritableKeyPath<CurationSettings, Value>
    ) -> Binding<Value> {
        Binding(
            get: { viewModel.settings[keyPath: keyPath] },
            set: { newValue in
                guard viewModel.settings[keyPath: keyPath] != newValue else { return }
                autoSaveSetting { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    private func autoSaveSetting(_ mutate: (inout CurationSettings) -> Void) {
        let before = viewModel.settings
        var updated = before
        mutate(&updated)
        guard updated != before else { return }
        viewModel.settings = updated
        Task { await viewModel.saveSettings() }
    }

    private func refreshMediaSessionHealth() async {
        uiState.isCheckingMediaSession = true
        defer { uiState.isCheckingMediaSession = false }
        let health = await sessionStore.checkYouTubeSessionHealth()
        uiState.mediaSessionHealth = health
        await accountContext.onMediaSessionHealthChanged?(health)
    }

    private func refreshHistorySyncStatus() async {
        guard let historySyncService else { return }
        uiState.historySyncStatus = await historySyncService.status()
    }

    private func triggerWatchHistorySync() async {
        uiState.isSyncingWatchHistory = true
        uiState.historySyncFeedback = nil
        defer { uiState.isSyncingWatchHistory = false }

        do {
            if let customSync = accountContext.onSyncWatchHistoryNow {
                let count = try await customSync()
                uiState.historySyncFeedback = "Synced \(count) watch history entries."
                if let historySyncService {
                    uiState.historySyncStatus = await historySyncService.status()
                } else {
                    uiState.historySyncStatus.lastSyncedCount = count
                    uiState.historySyncStatus.lastSyncAt = Int(Date().timeIntervalSince1970)
                    uiState.historySyncStatus.lastError = nil
                }
            } else if let historySyncService {
                let count = try await historySyncService.syncWatchHistoryNow()
                uiState.historySyncStatus = await historySyncService.status()
                uiState.historySyncFeedback = "Synced \(count) watch history entries."
            }
        } catch {
            if let historySyncService {
                uiState.historySyncStatus = await historySyncService.status()
            } else {
                uiState.historySyncStatus.lastError = error.localizedDescription
            }
        }
    }

    private func formatEndScreenLeadLabel(_ ms: Int) -> String {
        if ms < 1000 {
            return "\(ms) ms"
        }
        if ms % 1000 == 0 {
            return "\(ms / 1000)s"
        }
        return String(format: "%.1fs", Double(ms) / 1000.0)
    }

    private func formattedLastSyncText(unix: Int?) -> String {
        guard let unix else { return "Last synced: Never" }
        return "Last synced: \(formattedUnixDate(unix))"
    }

    private func formattedUnixDate(_ unix: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix))
            .formatted(date: .abbreviated, time: .shortened)
    }
}
