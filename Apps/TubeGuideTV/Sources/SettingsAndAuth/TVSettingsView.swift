import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI
import TubeGuideTVLogic

/// 10-foot Apple TV (tvOS) Settings screen covering:
/// - Curation preferences (watched deduplication, recency window, view priority, tuning mode)
/// - Native CoreAudio `-16 LUFS` loudness normalization mode selector
/// - SponsorBlock category behavior matrix + cumulative time saved
/// - Private iCloud CloudKit sync status + manual Sync Now trigger
/// - tvOS `Library/Caches` Cache Resilience report + manual recovery trigger
/// - Connected Google account status + Sign Out
public struct TVSettingsView: View {
    public let settingsViewModel: SettingsViewModel
    public let totalSponsorTimeSavedSec: Double
    public let accountEmail: String?
    public let activeInnerTubeProfile: String
    public let recoveryReport: TVCacheRecoveryReport?
    public let onAudioModeChanged: (AudioNormalizationMode) -> Void
    public let onSyncCloudNow: () -> Void
    public let onRunCacheRecovery: () -> Void
    public let onSignOut: () -> Void

    private static let horizontalSafeInset: CGFloat = 60
    private static let verticalSafeInset: CGFloat = 90

    public init(
        settingsViewModel: SettingsViewModel,
        totalSponsorTimeSavedSec: Double,
        accountEmail: String?,
        activeInnerTubeProfile: String,
        recoveryReport: TVCacheRecoveryReport?,
        onAudioModeChanged: @escaping (AudioNormalizationMode) -> Void,
        onSyncCloudNow: @escaping () -> Void,
        onRunCacheRecovery: @escaping () -> Void,
        onSignOut: @escaping () -> Void
    ) {
        self.settingsViewModel = settingsViewModel
        self.totalSponsorTimeSavedSec = totalSponsorTimeSavedSec
        self.accountEmail = accountEmail
        self.activeInnerTubeProfile = activeInnerTubeProfile
        self.recoveryReport = recoveryReport
        self.onAudioModeChanged = onAudioModeChanged
        self.onSyncCloudNow = onSyncCloudNow
        self.onRunCacheRecovery = onRunCacheRecovery
        self.onSignOut = onSignOut
    }

    public var body: some View {
        ZStack {
            BroadcastTheme.surfaceBackground
                .ignoresSafeArea()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 36) {
                    headerSection
                    statusBannerIfNeeded
                    audioNormalizationSection
                    curationSection
                    sponsorBlockSection
                    cloudSyncSection
                    cacheResilienceSection
                    accountSection
                }
                .padding(.horizontal, Self.horizontalSafeInset)
                .padding(.vertical, Self.verticalSafeInset)
            }
        }
    }

    // MARK: - Header & Feedback

    private var headerSection: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 8) {
                Text("SETTINGS")
                    .font(.system(size: 38, weight: .heavy, design: .rounded))
                    .foregroundStyle(BroadcastTheme.textPrimary)

                Text("Standalone Apple TV Preferences • Synced via Private iCloud")
                    .font(.system(size: 29, weight: .regular))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            if settingsViewModel.hasPendingRebuildChanges {
                Button {
                    Task { await settingsViewModel.saveAndApplyToLiveGuide() }
                } label: {
                    TVSettingsActionButtonLabel(
                        title: "Apply & Rebuild Guide",
                        systemImage: "sparkles.tv",
                        tint: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    @ViewBuilder
    private var statusBannerIfNeeded: some View {
        if let error = settingsViewModel.errorMessage, !error.isEmpty {
            HStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(BroadcastTheme.liveRed)
                Text(error)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(BroadcastTheme.liveRed.opacity(0.22))
            )
        } else if let status = settingsViewModel.statusMessage, !status.isEmpty {
            HStack(spacing: 16) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(BroadcastTheme.sponsorColor(for: .sponsor))
                Text(status)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(BroadcastTheme.panelBackground)
            )
        }
    }

    // MARK: - Section 1: Audio Loudness Normalization

    private var audioNormalizationSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                title: "Audio Loudness Normalization",
                subtitle: "Native CoreAudio MTAudioProcessingTap real-time dynamics chain",
                systemImage: "waveform.path.ecg"
            )

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 20),
                    GridItem(.flexible(), spacing: 20)
                ],
                spacing: 20
            ) {
                ForEach(AudioNormalizationMode.allCases, id: \.self) { mode in
                    let isSelected = settingsViewModel.settings.audioNormalizationMode == mode
                    Button {
                        settingsViewModel.settings.audioNormalizationMode = mode
                        onAudioModeChanged(mode)
                        Task { await settingsViewModel.saveSettings() }
                    } label: {
                        TVSettingsOptionCard(
                            title: mode.displayName,
                            detail: audioModeDescription(mode),
                            badge: isSelected ? "ACTIVE" : nil,
                            accentColor: isSelected ? BroadcastTheme.accentBlue : BroadcastTheme.hairlineBorder
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Section 2: Curation Preferences

    private var curationSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                title: "Guide & Content Curation",
                subtitle: "Controls how TubeGuide packs your 24-hour themed TV channels",
                systemImage: "slider.horizontal.3"
            )

            VStack(spacing: 16) {
                Button {
                    settingsViewModel.settings.doNotReplayWatched.toggle()
                    Task { await settingsViewModel.saveSettings() }
                } label: {
                    TVSettingsRowCard(
                        title: "Do Not Replay Watched Videos",
                        subtitle: "Automatically filter videos watched on Mac, iPhone, or Apple TV",
                        value: settingsViewModel.settings.doNotReplayWatched ? "ON" : "OFF",
                        accentColor: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)

                Button {
                    let levels = RecencyWindow.allCases
                    if let idx = levels.firstIndex(of: settingsViewModel.settings.recencyWindow) {
                        settingsViewModel.settings.recencyWindow = levels[(idx + 1) % levels.count]
                    }
                    Task { await settingsViewModel.saveSettings() }
                } label: {
                    TVSettingsRowCard(
                        title: "Upload Recency Window",
                        subtitle: "Press Select to cycle preferred video freshness",
                        value: settingsViewModel.settings.recencyWindow.displayName,
                        accentColor: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)

                Button {
                    let priorities = ViewPriorityLevel.allCases
                    if let idx = priorities.firstIndex(of: settingsViewModel.settings.viewPriority) {
                        settingsViewModel.settings.viewPriority = priorities[(idx + 1) % priorities.count]
                    }
                    Task { await settingsViewModel.saveSettings() }
                } label: {
                    TVSettingsRowCard(
                        title: "Popularity & View Weighting",
                        subtitle: "Balances high-performing videos against niche creator uploads",
                        value: settingsViewModel.settings.viewPriority.displayName,
                        accentColor: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)

                Button {
                    settingsViewModel.settings.channelTuningMode =
                        settingsViewModel.settings.channelTuningMode == .syncToLiveClock
                        ? .startFromBeginning
                        : .syncToLiveClock
                    Task { await settingsViewModel.saveSettings() }
                } label: {
                    TVSettingsRowCard(
                        title: "Channel Tuning Start Position",
                        subtitle: "Join live in progress like cable TV or always start at 0:00",
                        value: settingsViewModel.settings.channelTuningMode.displayName,
                        accentColor: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)

                Button {
                    settingsViewModel.settings.continuousPlay.toggle()
                    Task { await settingsViewModel.saveSettings() }
                } label: {
                    TVSettingsRowCard(
                        title: "Continuous Broadcast Play",
                        subtitle: "Automatically advance to the next scheduled program when a video ends",
                        value: settingsViewModel.settings.continuousPlay ? "ON" : "OFF",
                        accentColor: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Section 3: SponsorBlock Category Rules

    private var sponsorBlockSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                title: "SponsorBlock (On-Device Native Skip)",
                subtitle: "Total Time Saved: \(DurationFormatter.formatSavedTime(totalSponsorTimeSavedSec)) • Press Select to cycle category behavior",
                systemImage: "shield.lefthalf.filled"
            )

            Button {
                settingsViewModel.settings.sponsorBlockEnabled.toggle()
                Task { await settingsViewModel.saveSettings() }
            } label: {
                TVSettingsRowCard(
                    title: "Enable Native SponsorBlock Engine",
                    subtitle: "SHA-256 hash-prefix lookup with zero-tolerance AVPlayer skips",
                    value: settingsViewModel.settings.sponsorBlockEnabled ? "ENABLED" : "DISABLED",
                    accentColor: BroadcastTheme.sponsorColor(for: .sponsor)
                )
            }
            .buttonStyle(.plain)

            if settingsViewModel.settings.sponsorBlockEnabled {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 18),
                        GridItem(.flexible(), spacing: 18)
                    ],
                    spacing: 16
                ) {
                    ForEach(SponsorCategory.allCases, id: \.self) { category in
                        let currentRule = settingsViewModel.settings.sponsorBlockCategoryRules[category] ?? .off
                        Button {
                            let allBehaviors = SponsorCategoryBehavior.allCases
                            let nextIndex = ((allBehaviors.firstIndex(of: currentRule) ?? 0) + 1) % allBehaviors.count
                            settingsViewModel.settings.sponsorBlockCategoryRules[category] = allBehaviors[nextIndex]
                            Task { await settingsViewModel.saveSettings() }
                        } label: {
                            TVSponsorCategoryCard(
                                category: category,
                                behavior: currentRule
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Section 4: CloudKit Sync

    private var cloudSyncSection: some View {
        let sync = settingsViewModel.cloudSyncStatus
        return VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                title: "iCloud CloudKit Sync",
                subtitle: "Container: \(ConfigConstants.cloudKitContainerId)",
                systemImage: "icloud.fill"
            )

            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(sync.accountAvailable ? BroadcastTheme.sponsorColor(for: .sponsor) : BroadcastTheme.premiumGold)
                            .frame(width: 14, height: 14)

                        Text(sync.accountAvailable ? "Private iCloud Connected" : "iCloud Account Unavailable")
                            .font(.system(size: 29, weight: .bold))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                    }

                    let lastSyncedText = sync.lastSyncedAt.map {
                        "Last synced at \(DurationFormatter.formatClockTime(unix: $0))"
                    } ?? "Not synced yet on this Apple TV"

                    Text("\(lastSyncedText) • \(sync.pendingChangesCount) pending change(s)")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    if let lastError = sync.lastError, !lastError.isEmpty {
                        Text(lastError)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(BroadcastTheme.liveRed)
                    }
                }

                Spacer()

                Button(action: onSyncCloudNow) {
                    TVSettingsActionButtonLabel(
                        title: settingsViewModel.isBusy ? "Syncing…" : "Sync Now",
                        systemImage: "arrow.triangle.2.circlepath.icloud",
                        tint: BroadcastTheme.accentBlue
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(28)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(BroadcastTheme.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
            )
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Section 5: tvOS Cache Resilience

    private var cacheResilienceSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                title: "tvOS Cache Resilience",
                subtitle: "Ephemeral Library/Caches SQLite auto-rebuilds from CloudKit & InnerTube if purged by tvOS",
                systemImage: "externaldrive.badge.checkmark"
            )

            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    if let report = recoveryReport {
                        Text(report.wasCacheEvicted ? "Recovered After Cache Eviction" : "Local Cache Healthy")
                            .font(.system(size: 29, weight: .bold))
                            .foregroundStyle(BroadcastTheme.textPrimary)

                        Text("\(report.restoredThemesCount) themes • \(report.scheduledSlotsCount) EPG slots • \(report.topShelfCardsWritten) Top Shelf cards • \(report.syncedHistoryCount) FEhistory items")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    } else {
                        Text("Local Cache Active")
                            .font(.system(size: 29, weight: .bold))
                            .foregroundStyle(BroadcastTheme.textPrimary)

                        Text("\(settingsViewModel.cachedChannelCount) channels • \(settingsViewModel.cachedVideoCount) videos cached")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }
                }

                Spacer()

                Button(action: onRunCacheRecovery) {
                    TVSettingsActionButtonLabel(
                        title: "Rebuild Cache & Top Shelf",
                        systemImage: "arrow.clockwise.circle",
                        tint: BroadcastTheme.elevatedPanel
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(28)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(BroadcastTheme.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
            )
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Section 6: Account & Sign Out

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                title: "Google Account & Stream Engine",
                subtitle: "Standalone InnerTube Profile: \(activeInnerTubeProfile)",
                systemImage: "person.crop.circle.badge.checkmark"
            )

            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(accountEmail ?? "Signed in with Google Device OAuth")
                        .font(.system(size: 29, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    Text("OAuth credentials stored securely in Apple TV Keychain.")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }

                Spacer()

                Button(action: onSignOut) {
                    TVSettingsActionButtonLabel(
                        title: "Sign Out",
                        systemImage: "rectangle.portrait.and.arrow.right",
                        tint: BroadcastTheme.liveRed
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(28)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(BroadcastTheme.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 2)
            )
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    // MARK: - Helpers

    private func sectionHeader(title: String, subtitle: String, systemImage: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(BroadcastTheme.accentBlue)
                Text(title)
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
            }
            Text(subtitle)
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(BroadcastTheme.textSecondary)
        }
    }

    private func audioModeDescription(_ mode: AudioNormalizationMode) -> String {
        switch mode {
        case .standardBroadcast:
            return "Even TV loudness at -16 LUFS with -1.0 dBFS peak limiter"
        case .lateNightBoost:
            return "Dialogue boost at -14 LUFS with tighter dynamic compression"
        case .attenuateOnly:
            return "Prevents loud spikes without boosting quiet concert dynamics"
        case .off:
            return "Bypass loudness processing and pass through native HLS audio"
        }
    }
}

// MARK: - 10-Foot Focusable Setting Cards

private struct TVSettingsOptionCard: View {
    let title: String
    let detail: String
    let badge: String?
    let accentColor: Color

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.system(size: 29, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .lineLimit(1)

                Spacer()

                if let badge {
                    Text(badge)
                        .font(.system(size: 18, weight: .heavy, design: .monospaced))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(BroadcastTheme.accentBlue))
                }
            }

            Text(detail)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(BroadcastTheme.textSecondary)
                .lineLimit(2)
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? BroadcastTheme.elevatedPanel : BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isFocused ? Color.white : accentColor, lineWidth: isFocused ? 4 : 2)
        )
        .scaleEffect(isFocused ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

private struct TVSettingsRowCard: View {
    let title: String
    let subtitle: String
    let value: String
    let accentColor: Color

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 29, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)

                Text(subtitle)
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            Text(value)
                .font(.system(size: 26, weight: .bold, design: .monospaced))
                .foregroundStyle(isFocused ? Color.black : Color.white)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(isFocused ? Color.white : accentColor.opacity(0.32))
                )
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(isFocused ? BroadcastTheme.elevatedPanel : BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isFocused ? Color.white : BroadcastTheme.hairlineBorder, lineWidth: isFocused ? 4 : 2)
        )
        .scaleEffect(isFocused ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

private struct TVSponsorCategoryCard: View {
    let category: SponsorCategory
    let behavior: SponsorCategoryBehavior

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 16) {
            Circle()
                .fill(BroadcastTheme.sponsorColor(for: category))
                .frame(width: 18, height: 18)

            Text(category.displayName)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(BroadcastTheme.textPrimary)
                .lineLimit(1)

            Spacer()

            Text(behavior.displayName)
                .font(.system(size: 22, weight: .bold, design: .monospaced))
                .foregroundStyle(isFocused ? Color.black : BroadcastTheme.textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(isFocused ? Color.white : BroadcastTheme.elevatedPanel)
                )
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isFocused ? BroadcastTheme.elevatedPanel : BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isFocused ? Color.white : BroadcastTheme.hairlineBorder, lineWidth: isFocused ? 4 : 2)
        )
        .scaleEffect(isFocused ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}

private struct TVSettingsActionButtonLabel: View {
    let title: String
    let systemImage: String
    let tint: Color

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
                .fill(isFocused ? Color.white : tint)
        )
        .overlay(
            Capsule()
                .strokeBorder(isFocused ? Color.white : BroadcastTheme.hairlineBorder, lineWidth: isFocused ? 4 : 2)
        )
        .scaleEffect(isFocused ? 1.05 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isFocused)
    }
}
