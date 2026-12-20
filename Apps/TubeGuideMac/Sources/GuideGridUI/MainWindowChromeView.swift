import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

/// Global macOS dark broadcast shell (Section 7.1) hosting the top bar, `220 pt` navigation sidebar
/// with `ACTIVE THEMES` quick-jump pills, main destination router, and `28 pt` status footer.
public struct MainWindowChromeView<
    LiveGuideContent: View,
    ThemesContent: View,
    StatsContent: View,
    HistoryContent: View,
    SettingsContent: View,
    AirPlayBadge: View
>: View {
    public let guideViewModel: GuideViewModel
    public let selectedDestination: Binding<AppDestination>
    public let isPremiumSignedIn: Bool
    public let accountEmail: String?
    public let syncStatus: CloudSyncStatus
    public let syncActivitySubtitle: String?
    public let onToggleFullScreen: (() -> Void)?
    public let onRebuildGuide: (() -> Void)?
    public let onRegenerateGuide: (() -> Void)?
    public let onToggleRecordWatchHistory: (() -> Void)?
    public let onSelectSearchSlot: ((EnrichedEPGSlot) -> Void)?
    public let onSelectActiveTheme: ((Theme) -> Void)?
    public let onAccountBadgeTap: (() -> Void)?
    public let onSyncStatusTap: (() -> Void)?

    private let liveGuideContent: () -> LiveGuideContent
    private let themesContent: () -> ThemesContent
    private let statsContent: () -> StatsContent
    private let historyContent: () -> HistoryContent
    private let settingsContent: () -> SettingsContent
    private let airPlayBadge: () -> AirPlayBadge

    // Explicit `DynamicProperty` storage avoids SwiftUI macro dependencies under CLT SDKs.
    private var searchFocusedState = FocusState<Bool>()
    private var isSearchDropdownDismissedState = State<Bool>(initialValue: false)

    private var isSearchDropdownDismissed: Bool {
        get { isSearchDropdownDismissedState.wrappedValue }
        nonmutating set { isSearchDropdownDismissedState.wrappedValue = newValue }
    }

    public init(
        guideViewModel: GuideViewModel,
        selectedDestination: Binding<AppDestination>,
        isPremiumSignedIn: Bool = false,
        accountEmail: String? = nil,
        syncStatus: CloudSyncStatus = CloudSyncStatus(),
        syncActivitySubtitle: String? = nil,
        onToggleFullScreen: (() -> Void)? = nil,
        onRebuildGuide: (() -> Void)? = nil,
        onRegenerateGuide: (() -> Void)? = nil,
        onToggleRecordWatchHistory: (() -> Void)? = nil,
        onSelectSearchSlot: ((EnrichedEPGSlot) -> Void)? = nil,
        onSelectActiveTheme: ((Theme) -> Void)? = nil,
        onAccountBadgeTap: (() -> Void)? = nil,
        onSyncStatusTap: (() -> Void)? = nil,
        @ViewBuilder liveGuide: @escaping () -> LiveGuideContent,
        @ViewBuilder themes: @escaping () -> ThemesContent,
        @ViewBuilder stats: @escaping () -> StatsContent,
        @ViewBuilder history: @escaping () -> HistoryContent,
        @ViewBuilder settings: @escaping () -> SettingsContent,
        @ViewBuilder airPlayBadge: @escaping () -> AirPlayBadge
    ) {
        self.guideViewModel = guideViewModel
        self.selectedDestination = selectedDestination
        self.isPremiumSignedIn = isPremiumSignedIn
        self.accountEmail = accountEmail
        self.syncStatus = syncStatus
        self.syncActivitySubtitle = syncActivitySubtitle
        self.onToggleFullScreen = onToggleFullScreen
        self.onRebuildGuide = onRebuildGuide
        self.onRegenerateGuide = onRegenerateGuide
        self.onToggleRecordWatchHistory = onToggleRecordWatchHistory
        self.onSelectSearchSlot = onSelectSearchSlot
        self.onSelectActiveTheme = onSelectActiveTheme
        self.onAccountBadgeTap = onAccountBadgeTap
        self.onSyncStatusTap = onSyncStatusTap
        self.liveGuideContent = liveGuide
        self.themesContent = themes
        self.statsContent = stats
        self.historyContent = history
        self.settingsContent = settings
        self.airPlayBadge = airPlayBadge
    }

    private var trimmedSearchQuery: String {
        guideViewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shouldShowSearchPopover: Bool {
        !trimmedSearchQuery.isEmpty && !isSearchDropdownDismissed
    }

    private var themeById: [String: Theme] {
        Dictionary(uniqueKeysWithValues: guideViewModel.themes.map { ($0.themeId, $0) })
    }

    public var body: some View {
        @Bindable var bindableGuide = guideViewModel

        VStack(spacing: 0) {
            topBar(bindableGuide: $bindableGuide)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 1)

            HStack(spacing: 0) {
                leftSidebar

                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(width: 1)

                mainContentSurface
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 1)

            statusFooter
        }
        .background(BroadcastTheme.surfaceBackground)
        .frame(
            minWidth: BroadcastTheme.minWindowWidth,
            minHeight: BroadcastTheme.minWindowHeight
        )
        .overlay(alignment: .topTrailing) {
            if shouldShowSearchPopover {
                ZStack(alignment: .topTrailing) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            isSearchDropdownDismissed = true
                            searchFocusedState.wrappedValue = false
                        }

                    searchResultsPopover
                        .padding(.top, 50)
                        .padding(.trailing, 152)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                .onExitCommand {
                    isSearchDropdownDismissed = true
                    searchFocusedState.wrappedValue = false
                }
                .zIndex(50)
            }
        }
        .background(
            // Global Cmd+K shortcut to focus the top-bar search field
            Button(action: focusGlobalSearch) {
                EmptyView()
            }
            .keyboardShortcut("k", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        )
        .onChange(of: guideViewModel.searchQuery) { _, newValue in
            if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                isSearchDropdownDismissed = false
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Top Bar

    @ViewBuilder
    private func topBar(bindableGuide: Bindable<GuideViewModel>) -> some View {
        HStack(spacing: 12) {
            // Brand Header
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(BroadcastTheme.accentBlue.opacity(0.2))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(BroadcastTheme.accentBlue.opacity(0.55), lineWidth: 1)
                        )
                        .frame(width: 26, height: 26)

                    Image(systemName: "tv.inset.filled")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(BroadcastTheme.accentBlue)
                }

                Text("TubeGuide")
                    .font(.system(size: 15, weight: .bold, design: .default))
                    .foregroundStyle(BroadcastTheme.textPrimary)
            }

            // Verified YouTube Premium Pill Badge
            Button(action: handleAccountBadgeTap) {
                HStack(spacing: 5) {
                    Image(systemName: isPremiumSignedIn ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isPremiumSignedIn ? BroadcastTheme.premiumGold : BroadcastTheme.textMuted)

                    Text(isPremiumSignedIn ? "YouTube Premium" : "Sign In Required")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isPremiumSignedIn ? BroadcastTheme.premiumGold : BroadcastTheme.textSecondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(
                            isPremiumSignedIn
                                ? BroadcastTheme.premiumGold.opacity(0.14)
                                : BroadcastTheme.elevatedPanel
                        )
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isPremiumSignedIn
                                ? BroadcastTheme.premiumGold.opacity(0.45)
                                : BroadcastTheme.hairlineBorder,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPremiumSignedIn ? "Verified YouTube Premium account" : "YouTube sign-in required")

            // Signed-in Account Email / Status Indicator
            Button(action: handleAccountBadgeTap) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isPremiumSignedIn ? Color(hex: "#2ECC71") : BroadcastTheme.textMuted)
                        .frame(width: 7, height: 7)

                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    Text(accountStatusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(BroadcastTheme.surfaceBackground.opacity(0.7))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 12)

            // Global Search Field (Cmd+K focusable)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textMuted)

                TextField("Search programs, creators, channels…", text: bindableGuide.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .focused(searchFocusedState.projectedValue)
                    .onSubmit {
                        if let firstMatch = guideViewModel.searchResults.first {
                            handleSelectSearchSlot(firstMatch)
                        }
                    }
                    .onExitCommand {
                        isSearchDropdownDismissed = true
                        searchFocusedState.wrappedValue = false
                    }

                if trimmedSearchQuery.isEmpty {
                    Text("⌘K")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(BroadcastTheme.elevatedPanel)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                        )
                } else {
                    Button {
                        guideViewModel.searchQuery = ""
                        isSearchDropdownDismissed = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(BroadcastTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(width: 236)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(BroadcastTheme.surfaceBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        searchFocusedState.wrappedValue
                            ? BroadcastTheme.accentBlue.opacity(0.85)
                            : BroadcastTheme.hairlineBorder,
                        lineWidth: 1
                    )
            )

            // Watch History Recording Toggle (Record Watch History / Don't Record Watch History)
            Button {
                if let onToggleRecordWatchHistory {
                    onToggleRecordWatchHistory()
                } else {
                    Task { await guideViewModel.toggleRecordWatchHistory() }
                }
            } label: {
                let isRecording = guideViewModel.settings.recordWatchHistory
                HStack(spacing: 6) {
                    Image(systemName: isRecording ? "record.circle" : "eye.slash.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isRecording ? Color(hex: "#2ECC71") : BroadcastTheme.premiumGold)

                    Text(isRecording ? "Record History" : "History Paused")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isRecording ? BroadcastTheme.textPrimary : BroadcastTheme.premiumGold)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            isRecording
                                ? BroadcastTheme.elevatedPanel
                                : BroadcastTheme.premiumGold.opacity(0.16)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            isRecording
                                ? BroadcastTheme.hairlineBorder
                                : BroadcastTheme.premiumGold.opacity(0.55),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .help(
                guideViewModel.settings.recordWatchHistory
                    ? "Recording watch history. Click to switch to Don't Record Watch History when leaving YouTube on unattended."
                    : "Watch history recording is paused (Don't Record Watch History). Click to resume recording watched videos."
            )
            .accessibilityLabel(
                guideViewModel.settings.recordWatchHistory
                    ? "Record Watch History Enabled"
                    : "Watch History Recording Paused"
            )

            // New Lineup (Fresh Videos) Action
            Button(action: triggerRegenerateGuide) {
                HStack(spacing: 6) {
                    if guideViewModel.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "shuffle")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.accentBlue)
                    }

                    Text("New Lineup")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(BroadcastTheme.textPrimary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(BroadcastTheme.accentBlue.opacity(0.16))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(BroadcastTheme.accentBlue.opacity(0.45), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(guideViewModel.isLoading)
            .help("Generate a completely new list of videos across all channels (fetches fresh uploads and shuffles out current videos)")
            .accessibilityLabel("New Lineup")

            // Rebuild Guide Action
            Button(action: triggerRebuildGuide) {
                HStack(spacing: 6) {
                    if guideViewModel.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                    }

                    Text("Rebuild Guide")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(BroadcastTheme.textPrimary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(BroadcastTheme.elevatedPanel)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(guideViewModel.isLoading)
            .accessibilityLabel("Rebuild Guide")
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(BroadcastTheme.panelBackground)
    }

    // MARK: - Search Results Popover

    private var searchResultsPopover: some View {
        let allResults = guideViewModel.searchResults
        let results = Array(allResults.prefix(12))
        let themesLookup = themeById

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("MATCHING PROGRAMS (\(allResults.count))")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(BroadcastTheme.textMuted)

                Spacer()

                Button {
                    isSearchDropdownDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(BroadcastTheme.elevatedPanel)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 1)

            if results.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18))
                        .foregroundStyle(BroadcastTheme.textMuted)
                    Text("No scheduled programs match \"\(trimmedSearchQuery)\"")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 12)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { enriched in
                            Button {
                                handleSelectSearchSlot(enriched)
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    if let theme = themesLookup[enriched.slot.themeId] {
                                        ChannelBadgeView(theme: theme, size: .compact)
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(enriched.video.title)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(BroadcastTheme.textPrimary)
                                            .lineLimit(1)

                                        HStack(spacing: 6) {
                                            Text(enriched.channel.title)
                                                .font(.system(size: 11))
                                                .foregroundStyle(BroadcastTheme.textSecondary)
                                                .lineLimit(1)

                                            Text("•")
                                                .font(.system(size: 10))
                                                .foregroundStyle(BroadcastTheme.textMuted)

                                            Text(DurationFormatter.formatClockTime(unix: enriched.slot.startTime))
                                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                                .foregroundStyle(BroadcastTheme.textMuted)
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    Text(DurationFormatter.formatDuration(enriched.video.effectiveDurationSec))
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(BroadcastTheme.textSecondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Rectangle()
                                .fill(BroadcastTheme.hairlineBorder.opacity(0.6))
                                .frame(height: 1)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 420)
        .background(BroadcastTheme.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.55), radius: 18, y: 8)
    }

    // MARK: - Left Sidebar (220 pt fixed width)

    private var leftSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Primary Navigation
            VStack(alignment: .leading, spacing: 4) {
                sidebarNavButton(destination: .liveGuide)
                sidebarNavButton(destination: .themesAndChannels)
                sidebarNavButton(destination: .sponsorBlockStats)

                // Full Screen Mode (F) Trigger Button
                Button(action: handleToggleFullScreen) {
                    HStack(spacing: 9) {
                        Image(systemName: guideViewModel.isFullScreen
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right"
                        )
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.accentBlue)
                        .frame(width: 18)

                        Text("Full Screen Mode")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text("F")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(BroadcastTheme.surfaceBackground)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                            )
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(
                                guideViewModel.isFullScreen
                                    ? BroadcastTheme.accentBlue.opacity(0.18)
                                    : BroadcastTheme.elevatedPanel.opacity(0.55)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                guideViewModel.isFullScreen
                                    ? BroadcastTheme.accentBlue.opacity(0.55)
                                    : BroadcastTheme.hairlineBorder.opacity(0.75),
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Full Screen Mode (F)")

                sidebarNavButton(destination: .watchHistory)
                sidebarNavButton(destination: .settings)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(height: 1)

            // ACTIVE THEMES Quick-Jump Pills
            HStack {
                Text("ACTIVE THEMES")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(BroadcastTheme.textMuted)

                Spacer()

                Text("\(guideViewModel.themes.count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if guideViewModel.themes.isEmpty {
                Text("No active themes configured.")
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                Spacer()
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(guideViewModel.themes) { theme in
                            activeThemeQuickJumpPill(theme)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
            }
        }
        .frame(width: BroadcastTheme.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(BroadcastTheme.panelBackground)
    }

    private func sidebarNavButton(destination: AppDestination) -> some View {
        let isSelected = selectedDestination.wrappedValue == destination

        return Button {
            selectedDestination.wrappedValue = destination
        } label: {
            HStack(spacing: 9) {
                Image(systemName: destination.systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isSelected ? BroadcastTheme.accentBlue : BroadcastTheme.textSecondary)
                    .frame(width: 18)

                Text(destination.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? BroadcastTheme.elevatedPanel : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isSelected ? BroadcastTheme.hairlineBorder : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(destination.title)
    }

    private func activeThemeQuickJumpPill(_ theme: Theme) -> some View {
        let isActiveChannel = theme.themeId == guideViewModel.activeThemeId
        let themeColor = Color(hex: theme.colorHex)

        return Button {
            handleSelectActiveTheme(theme)
        } label: {
            HStack(spacing: 7) {
                ChannelBadgeView(theme: theme, size: .compact)

                Text(theme.name)
                    .font(.system(size: 12, weight: isActiveChannel ? .semibold : .medium))
                    .foregroundStyle(isActiveChannel ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if isActiveChannel {
                    Circle()
                        .fill(BroadcastTheme.liveRed)
                        .frame(width: 7, height: 7)
                        .shadow(color: BroadcastTheme.liveRed.opacity(0.75), radius: 3)
                        .accessibilityLabel("Live active channel")
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActiveChannel ? BroadcastTheme.elevatedPanel : BroadcastTheme.surfaceBackground.opacity(0.45))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isActiveChannel ? themeColor.opacity(0.6) : BroadcastTheme.hairlineBorder.opacity(0.6),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.formattedChannelNumber) \(theme.name)")
    }

    // MARK: - Main Content Router

    private var mainContentSurface: some View {
        VStack(spacing: 0) {
            if let errorMessage = guideViewModel.errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.premiumGold)

                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(1)

                    Spacer()

                    Button("Dismiss") {
                        guideViewModel.errorMessage = nil
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.accentBlue)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(BroadcastTheme.elevatedPanel)

                Rectangle()
                    .fill(BroadcastTheme.hairlineBorder)
                    .frame(height: 1)
            }

            Group {
                switch selectedDestination.wrappedValue {
                case .liveGuide:
                    liveGuideContent()
                case .themesAndChannels:
                    themesContent()
                case .sponsorBlockStats:
                    statsContent()
                case .watchHistory:
                    historyContent()
                case .settings:
                    settingsContent()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(BroadcastTheme.surfaceBackground)
    }

    // MARK: - Status Footer (28 pt height)

    private var statusFooter: some View {
        let trimmedSubtitle = syncActivitySubtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isActivelyRefreshing = guideViewModel.isLoading || !trimmedSubtitle.isEmpty
        let displayedStatusLabel = GuideGridFormatting.footerStatusDisplayText(
            isPremiumSignedIn: isPremiumSignedIn,
            syncStatus: syncStatus,
            isLoading: guideViewModel.isLoading,
            syncActivitySubtitle: syncActivitySubtitle
        )

        return HStack(spacing: 12) {
            // Clickable Sync Status Pill -> opens Sync & Activity Progress sheet
            Button {
                onSyncStatusTap?()
            } label: {
                HStack(spacing: 6) {
                    if isActivelyRefreshing {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                    } else {
                        Circle()
                            .fill(syncIndicatorColor)
                            .frame(width: 7, height: 7)
                    }

                    Text(displayedStatusLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isActivelyRefreshing ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if onSyncStatusTap != nil {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(BroadcastTheme.textMuted)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isActivelyRefreshing ? BroadcastTheme.elevatedPanel : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Click to view live sync progress and activity log")
            .frame(maxWidth: 480, alignment: .leading)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(width: 1, height: 14)

            // Keyboard Shortcut Hints
            Text("F Fullscreen • G Mini-Guide • N Skip • Shift+A Audio")
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textMuted)
                .lineLimit(1)

            Spacer(minLength: 8)

            // Injected AirPlay Badge
            airPlayBadge()
                .frame(maxHeight: 20)

            Rectangle()
                .fill(BroadcastTheme.hairlineBorder)
                .frame(width: 1, height: 14)

            // Live SponsorBlock Time-Saved Counter
            HStack(spacing: 5) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.sponsorColor(for: .sponsor))

                Text("Saved \(DurationFormatter.formatSavedTime(guideViewModel.totalTimeSavedSec))")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: BroadcastTheme.footerHeight)
        .background(BroadcastTheme.panelBackground)
    }

    // MARK: - Helpers & Actions

    private var accountStatusText: String {
        if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            return email
        }
        return isPremiumSignedIn ? "Google Account Connected" : "Not Signed In"
    }

    private var syncIndicatorColor: Color {
        if let error = syncStatus.lastError, !error.isEmpty {
            return BroadcastTheme.liveRed
        }
        if guideViewModel.isLoading || syncStatus.pendingChangesCount > 0 {
            return BroadcastTheme.premiumGold
        }
        if isPremiumSignedIn {
            return Color(hex: "#2ECC71")
        }
        return BroadcastTheme.textMuted
    }

    private func focusGlobalSearch() {
        isSearchDropdownDismissed = false
        searchFocusedState.wrappedValue = true
    }

    private func triggerRebuildGuide() {
        if let onRebuildGuide {
            onRebuildGuide()
        } else {
            Task {
                await guideViewModel.rebuildGuide()
            }
        }
    }

    private func triggerRegenerateGuide() {
        if let onRegenerateGuide {
            onRegenerateGuide()
        } else {
            Task {
                await guideViewModel.regenerateGuide()
            }
        }
    }

    private func handleToggleFullScreen() {
        if let onToggleFullScreen {
            onToggleFullScreen()
        } else {
            guideViewModel.isFullScreen.toggle()
        }
    }

    private func handleAccountBadgeTap() {
        if let onAccountBadgeTap {
            onAccountBadgeTap()
        } else {
            selectedDestination.wrappedValue = .settings
        }
    }

    private func handleSelectSearchSlot(_ slot: EnrichedEPGSlot) {
        isSearchDropdownDismissed = true
        guideViewModel.searchQuery = ""
        searchFocusedState.wrappedValue = false
        selectedDestination.wrappedValue = .liveGuide
        if let onSelectSearchSlot {
            onSelectSearchSlot(slot)
        } else {
            Task {
                await guideViewModel.selectSlot(slot, startFromBeginning: false)
            }
        }
    }

    private func handleSelectActiveTheme(_ theme: Theme) {
        if let onSelectActiveTheme {
            onSelectActiveTheme(theme)
        } else {
            selectedDestination.wrappedValue = .liveGuide
            Task {
                await guideViewModel.selectTheme(theme.themeId)
            }
        }
    }
}
