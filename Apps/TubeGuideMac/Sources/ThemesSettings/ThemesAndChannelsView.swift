import Combine
import Foundation
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

// MARK: - Presets & Audio Override Selection

/// Curated dark-broadcast theme swatches and SF Symbol choices for virtual TV channels.
public enum ThemeEditorPresets: Sendable {
    public struct ColorSwatch: Sendable, Equatable, Hashable, Identifiable {
        public var id: String { hex }
        public let name: String
        public let hex: String

        public init(name: String, hex: String) {
            self.name = name
            self.hex = hex
        }
    }

    public static let colorSwatches: [ColorSwatch] = [
        ColorSwatch(name: "Broadcast Blue", hex: "#3B82F6"),
        ColorSwatch(name: "Signal Red", hex: "#E53935"),
        ColorSwatch(name: "Emerald", hex: "#2ECC71"),
        ColorSwatch(name: "Premium Gold", hex: "#F59E0B"),
        ColorSwatch(name: "Cyan Pulse", hex: "#00CEC9"),
        ColorSwatch(name: "Violet", hex: "#9B59B6"),
        ColorSwatch(name: "Magenta", hex: "#E84393"),
        ColorSwatch(name: "Amber Flame", hex: "#E67E22"),
        ColorSwatch(name: "Sky Blue", hex: "#74B9FF"),
        ColorSwatch(name: "Teal Mint", hex: "#10B981"),
        ColorSwatch(name: "Coral", hex: "#F97316"),
        ColorSwatch(name: "Slate", hex: "#64748B")
    ]

    public static let sfSymbols: [String] = [
        "tv",
        "cpu",
        "atom",
        "book.closed",
        "music.note",
        "gamecontroller",
        "film",
        "newspaper",
        "terminal",
        "wrench.and.screwdriver",
        "globe",
        "car",
        "paintbrush",
        "graduationcap",
        "sportscourt",
        "leaf",
        "waveform",
        "camera",
        "flame",
        "sparkles"
    ]
}

/// Five-option per-theme audio loudness normalization selector (`Inherit Global` + all 4 modes).
public enum ThemeAudioOverrideOption: String, CaseIterable, Sendable, Hashable, Identifiable {
    case inheritGlobal
    case off
    case standardBroadcast
    case lateNightBoost
    case attenuateOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .inheritGlobal: return "Inherit Global"
        case .off: return "Off"
        case .standardBroadcast: return "Standard -16 LUFS"
        case .lateNightBoost: return "Night -14 LUFS"
        case .attenuateOnly: return "Attenuate Only"
        }
    }

    public var audioMode: AudioNormalizationMode? {
        switch self {
        case .inheritGlobal: return nil
        case .off: return .off
        case .standardBroadcast: return .standardBroadcast
        case .lateNightBoost: return .lateNightBoost
        case .attenuateOnly: return .attenuateOnly
        }
    }

    public init(audioMode: AudioNormalizationMode?) {
        switch audioMode {
        case nil: self = .inheritGlobal
        case .off: self = .off
        case .standardBroadcast: self = .standardBroadcast
        case .lateNightBoost: self = .lateNightBoost
        case .attenuateOnly: self = .attenuateOnly
        }
    }
}

// MARK: - Local Draft State (ObservableObject — no @State macro)

@MainActor
final class ThemeEditorUIState: ObservableObject {
    @Published var loadedThemeId: String?
    @Published var draftName: String = ""
    @Published var draftChannelNumber: Int = 1
    @Published var draftColorHex: String = BroadcastTheme.accentBlueHex
    @Published var draftIconName: String = "tv"
    @Published var draftIsActive: Bool = true
    @Published var draftMinDurationMinutes: Int = 3
    @Published var draftMaxDurationMinutes: Int = 120
    @Published var draftAllowShorts: Bool = false
    @Published var draftDiscoveryQueries: [String] = []
    @Published var draftTopicTags: [String] = []
    @Published var draftRoutingInstructions: String = ""

    @Published var newDiscoveryQuery: String = ""
    @Published var newTopicTag: String = ""
    @Published var isFetchingChannelTags: Bool = false
    @Published var channelTagFeedback: String?
    @Published var channelTagError: String?
    @Published var isReroutingChannelWithGemini: Bool = false
    @Published var geminiRerouteFeedback: String?
    @Published var geminiRerouteError: String?
    @Published var newKeywordType: ThemeKeywordRule.RuleType = .include
    @Published var newKeywordPattern: String = ""
    @Published var subscribedChannelsOnly: Bool = true

    @Published var isPresentingNewThemeSheet: Bool = false
    @Published var newThemeName: String = ""
    @Published var newThemeColorHex: String = BroadcastTheme.accentBlueHex
    @Published var newThemeIconName: String = "tv"
    @Published var themeIdPendingDelete: String?

    func hydrate(from theme: Theme?) {
        guard let theme else {
            loadedThemeId = nil
            return
        }
        loadedThemeId = theme.themeId
        draftName = theme.name
        draftChannelNumber = min(99, max(1, theme.channelNumber))
        draftColorHex = theme.colorHex
        draftIconName = theme.iconName
        draftIsActive = theme.isActive
        draftMinDurationMinutes = max(0, theme.minDurationSec / 60)
        draftMaxDurationMinutes = max(draftMinDurationMinutes, theme.maxDurationSec / 60)
        draftAllowShorts = theme.allowShorts
        draftDiscoveryQueries = theme.discoveryQueries
        draftTopicTags = theme.topicTags
        draftRoutingInstructions = theme.routingInstructions ?? ""
        channelTagFeedback = nil
        channelTagError = nil
        geminiRerouteFeedback = nil
        geminiRerouteError = nil
    }

    func buildTheme(updating base: Theme) -> Theme {
        let clampedMin = max(0, draftMinDurationMinutes)
        let clampedMax = max(clampedMin, draftMaxDurationMinutes)
        let validHex = HexColorParser.rgb(from: draftColorHex) != nil
            ? normalizedHex(draftColorHex)
            : base.colorHex

        var updated = base
        updated.name = draftName
        updated.channelNumber = min(99, max(1, draftChannelNumber))
        updated.colorHex = validHex
        updated.iconName = draftIconName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "tv"
            : draftIconName.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.isActive = draftIsActive
        updated.minDurationSec = clampedMin * 60
        updated.maxDurationSec = clampedMax * 60
        updated.allowShorts = draftAllowShorts
        updated.discoveryQueries = draftDiscoveryQueries
        updated.topicTags = Theme.normalizeTopicTags(draftTopicTags)
        updated.routingInstructions = Theme.normalizeRoutingInstructions(draftRoutingInstructions)
        return updated
    }

    func hasUnsavedChanges(comparedTo base: Theme) -> Bool {
        let built = buildTheme(updating: base)
        return built != base
    }

    var isCustomHexValid: Bool {
        HexColorParser.rgb(from: draftColorHex) != nil
    }

    private func normalizedHex(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            return trimmed.uppercased()
        }
        return "#\(trimmed.uppercased())"
    }
}

// MARK: - Themes & Channels Manager View

/// Split master-detail manager for virtual TV channel themes, channel assignments,
/// discovery queries, include/exclude keyword rules, and per-theme audio loudness overrides.
public struct ThemesAndChannelsView: View {
    public let viewModel: ThemeEditorViewModel
    public let onSuggestThemes: (@MainActor () -> Void)?
    public let isGeminiRoutingActive: Bool
    public let onOpenGeminiSettings: (@MainActor () -> Void)?
    public let onFetchChannelTagsNow: (@MainActor (String) async throws -> String)?
    public let onRerouteThemeWithGemini: (@MainActor (String) async throws -> String)?
    public let isWatchLaterHiddenInGuide: Bool?
    @StateObject private var uiState = ThemeEditorUIState()

    public init(
        viewModel: ThemeEditorViewModel,
        onSuggestThemes: (@MainActor () -> Void)? = nil,
        isGeminiRoutingActive: Bool = false,
        onOpenGeminiSettings: (@MainActor () -> Void)? = nil,
        onFetchChannelTagsNow: (@MainActor (String) async throws -> String)? = nil,
        onRerouteThemeWithGemini: (@MainActor (String) async throws -> String)? = nil,
        isWatchLaterHiddenInGuide: Bool? = nil
    ) {
        self.viewModel = viewModel
        self.onSuggestThemes = onSuggestThemes
        self.isGeminiRoutingActive = isGeminiRoutingActive
        self.onOpenGeminiSettings = onOpenGeminiSettings
        self.onFetchChannelTagsNow = onFetchChannelTagsNow
        self.onRerouteThemeWithGemini = onRerouteThemeWithGemini
        self.isWatchLaterHiddenInGuide = isWatchLaterHiddenInGuide
    }

    public var body: some View {
        HSplitView {
            themeSidebarPane
                .frame(minWidth: 250, idealWidth: 280, maxWidth: 340)

            themeDetailPane
                .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(BroadcastTheme.surfaceBackground)
        .task {
            if viewModel.themes.isEmpty && viewModel.allChannels.isEmpty {
                await viewModel.load()
            }
            uiState.hydrate(from: viewModel.selectedTheme)
        }
        .onChange(of: viewModel.selectedTheme) { oldTheme, newTheme in
            guard let newTheme else {
                uiState.hydrate(from: nil)
                return
            }
            if uiState.loadedThemeId != newTheme.themeId {
                uiState.hydrate(from: newTheme)
            } else if let oldTheme, !uiState.hasUnsavedChanges(comparedTo: oldTheme) {
                uiState.hydrate(from: newTheme)
            } else if let oldTheme {
                if oldTheme.discoveryQueries != newTheme.discoveryQueries {
                    uiState.draftDiscoveryQueries = newTheme.discoveryQueries
                }
                if oldTheme.topicTags != newTheme.topicTags {
                    uiState.draftTopicTags = newTheme.topicTags
                }
            }
        }
        .sheet(isPresented: $uiState.isPresentingNewThemeSheet) {
            newThemeSheet
        }
        .confirmationDialog(
            "Delete Channel Theme?",
            isPresented: Binding(
                get: { uiState.themeIdPendingDelete != nil },
                set: { presented in
                    if !presented {
                        uiState.themeIdPendingDelete = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Theme", role: .destructive) {
                if let idToDelete = uiState.themeIdPendingDelete {
                    uiState.themeIdPendingDelete = nil
                    Task { await viewModel.deleteTheme(idToDelete) }
                }
            }
            Button("Cancel", role: .cancel) {
                uiState.themeIdPendingDelete = nil
            }
        } message: {
            let pendingName = viewModel.themes.first { $0.themeId == uiState.themeIdPendingDelete }?.name ?? "this theme"
            Text("This removes \"\(pendingName)\", its keyword rules, channel assignments, and scheduled EPG slots. This cannot be undone.")
        }
    }

    // MARK: - Left Master Pane

    private var themeSidebarPane: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Themes & Channels")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Text("\(viewModel.themes.count) virtual channels")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }

                Spacer()

                HStack(spacing: 6) {
                    if let onSuggestThemes {
                        Button {
                            onSuggestThemes()
                        } label: {
                            Image(systemName: "wand.and.stars")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Suggest Themes from Watch History")
                    }

                    Button {
                        Task { await viewModel.restoreStarterThemes() }
                    } label: {
                        Image(systemName: "sparkles")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Add missing Starter TV Channels (Tech, Science, Docs, Gaming, Entertainment, Music, News)")

                    Button {
                        uiState.newThemeName = ""
                        uiState.newThemeColorHex = ThemeEditorPresets.colorSwatches[
                            viewModel.themes.count % ThemeEditorPresets.colorSwatches.count
                        ].hex
                        uiState.newThemeIconName = "tv"
                        uiState.isPresentingNewThemeSheet = true
                    } label: {
                        Label("New Theme", systemImage: "plus")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BroadcastTheme.accentBlue)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(BroadcastTheme.panelBackground)

            Divider().overlay(BroadcastTheme.hairlineBorder)

            if viewModel.themes.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tv.badge.wifi")
                        .font(.system(size: 28))
                        .foregroundStyle(BroadcastTheme.textMuted)
                    Text("No Themes Configured")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Text("Create a themed channel or load the built-in starter channels.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("Load Starter Themes") {
                        Task { await viewModel.restoreStarterThemes() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BroadcastTheme.accentBlue)
                    .controlSize(.small)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(viewModel.themes) { theme in
                            themeSidebarRow(theme)
                        }
                    }
                    .padding(10)
                }
            }

            Divider().overlay(BroadcastTheme.hairlineBorder)

            HStack {
                if let selected = viewModel.selectedTheme {
                    Button(role: .destructive) {
                        uiState.themeIdPendingDelete = selected.themeId
                    } label: {
                        Label("Delete Theme", systemImage: "trash")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                Button {
                    Task { await viewModel.load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(BroadcastTheme.textSecondary)
                .help("Reload Themes & Channels")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(BroadcastTheme.panelBackground)
        }
        .background(BroadcastTheme.surfaceBackground)
    }

    private func themeSidebarRow(_ theme: Theme) -> some View {
        let isSelected = viewModel.selectedThemeId == theme.themeId

        return Button {
            Task { await viewModel.selectTheme(theme.themeId) }
        } label: {
            HStack(spacing: 10) {
                ChannelBadgeView(theme: theme, size: .compact)

                VStack(alignment: .leading, spacing: 2) {
                    Text(theme.name)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(1)

                    Text("\(theme.minDurationSec / 60)–\(theme.maxDurationSec / 60)m\(theme.allowShorts ? " • Shorts" : "")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }

                Spacer(minLength: 4)

                let showWatchLaterHidden = theme.themeId == SpecialThemeIDs.watchLater
                    && theme.isActive
                    && (isWatchLaterHiddenInGuide ?? viewModel.isWatchLaterEmpty)
                if showWatchLaterHidden {
                    Text("Hidden while empty")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textMuted)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(BroadcastTheme.surfaceBackground, in: Capsule())
                        .help("Watch Later is automatically hidden from the Live Guide while its queue is empty.")
                }

                Circle()
                    .fill(theme.isActive ? (showWatchLaterHidden ? BroadcastTheme.premiumGold : Color(hex: "#2ECC71")) : BroadcastTheme.textMuted.opacity(0.45))
                    .frame(width: 8, height: 8)
                    .help(
                        !theme.isActive
                            ? "Inactive"
                            : (showWatchLaterHidden ? "Active (hidden in Live Guide while empty)" : "Active in Live Guide")
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? BroadcastTheme.elevatedPanel : BroadcastTheme.panelBackground.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color(hex: theme.colorHex).opacity(0.8) : BroadcastTheme.hairlineBorder,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Detail Pane

    private var themeDetailPane: some View {
        VStack(spacing: 0) {
            if let errorMessage = viewModel.errorMessage {
                errorBanner(errorMessage)
            }

            if let selectedTheme = viewModel.selectedTheme {
                detailHeader(for: selectedTheme)
                Divider().overlay(BroadcastTheme.hairlineBorder)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        identityAndAppearanceCard
                        durationAndAudioCard(for: selectedTheme)
                        topicTagsCard(for: selectedTheme)
                        aiRoutingInstructionsCard(for: selectedTheme)
                        discoveryQueriesCard(for: selectedTheme)
                        keywordRulesCard
                        subscribedChannelsCard
                    }
                    .padding(20)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 36))
                        .foregroundStyle(BroadcastTheme.textMuted)
                    Text("Select a Theme to Configure")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Text("Pick a channel theme on the left or click + New Theme to create one.")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(BroadcastTheme.surfaceBackground)
    }

    private func detailHeader(for theme: Theme) -> some View {
        let dirty = uiState.hasUnsavedChanges(comparedTo: theme)

        return HStack(spacing: 12) {
            ChannelBadgeView(
                channelNumber: uiState.draftChannelNumber,
                colorHex: uiState.isCustomHexValid ? uiState.draftColorHex : theme.colorHex,
                iconName: uiState.draftIconName,
                title: uiState.draftName.isEmpty ? theme.name : uiState.draftName,
                size: .standard,
                themeId: theme.themeId
            )

            Spacer()

            if dirty {
                Text("Unsaved Changes")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.premiumGold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(BroadcastTheme.premiumGold.opacity(0.14), in: Capsule())

                Button("Revert") {
                    uiState.hydrate(from: theme)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                let updated = uiState.buildTheme(updating: theme)
                Task { await viewModel.saveTheme(updated) }
            } label: {
                Label("Save Theme", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(dirty ? BroadcastTheme.accentBlue : BroadcastTheme.elevatedPanel)
            .controlSize(.regular)
            .disabled(!uiState.isCustomHexValid || uiState.draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(BroadcastTheme.panelBackground)
    }

    // MARK: - Section Cards

    private var identityAndAppearanceCard: some View {
        sectionCard(title: "Channel Identity & Appearance", systemImage: "tv") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Theme Name")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        TextField("e.g. Tech & Hardware", text: $uiState.draftName)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Channel Number")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Stepper(value: $uiState.draftChannelNumber, in: 1...99) {
                            Text(String(format: "CH %02d", uiState.draftChannelNumber))
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                        }
                    }
                    .frame(width: 170)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Guide Visibility")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Toggle("Active", isOn: $uiState.draftIsActive)
                            .toggleStyle(.switch)
                            .foregroundStyle(BroadcastTheme.textPrimary)
                    }
                    .frame(width: 110)
                }

                // Color Swatches & Custom Hex
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Broadcast Accent Color")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(hex: uiState.draftColorHex))
                                .frame(width: 14, height: 14)
                                .overlay(Circle().strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1))
                            TextField("#3B82F6", text: $uiState.draftColorHex)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 100)
                            if !uiState.isCustomHexValid {
                                Text("Invalid hex")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(BroadcastTheme.liveRed)
                            }
                        }
                    }

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 12), spacing: 8) {
                        ForEach(ThemeEditorPresets.colorSwatches) { swatch in
                            let selected = uiState.draftColorHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
                            Button {
                                uiState.draftColorHex = swatch.hex
                            } label: {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color(hex: swatch.hex))
                                    .frame(height: 24)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                selected ? Color.white : Color.black.opacity(0.35),
                                                lineWidth: selected ? 2 : 1
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                            .help("\(swatch.name) (\(swatch.hex))")
                        }
                    }
                }

                // SF Symbol Icon Selector
                VStack(alignment: .leading, spacing: 8) {
                    Text("Channel Icon (SF Symbol)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 10), spacing: 8) {
                        ForEach(ThemeEditorPresets.sfSymbols, id: \.self) { symbol in
                            let isSelected = uiState.draftIconName == symbol
                            Button {
                                uiState.draftIconName = symbol
                            } label: {
                                Image(systemName: symbol)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(
                                        isSelected ? Color(hex: uiState.draftColorHex) : BroadcastTheme.textSecondary
                                    )
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 30)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isSelected ? BroadcastTheme.elevatedPanel : BroadcastTheme.surfaceBackground)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? Color(hex: uiState.draftColorHex) : BroadcastTheme.hairlineBorder,
                                                lineWidth: isSelected ? 1.5 : 1
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(symbol)
                        }
                    }
                }
            }
        }
    }

    private func durationAndAudioCard(for theme: Theme) -> some View {
        let minBinding = Binding<Int>(
            get: { uiState.draftMinDurationMinutes },
            set: { newValue in
                let clamped = min(600, max(0, newValue))
                uiState.draftMinDurationMinutes = clamped
                if uiState.draftMaxDurationMinutes < clamped {
                    uiState.draftMaxDurationMinutes = clamped
                }
            }
        )
        let maxBinding = Binding<Int>(
            get: { uiState.draftMaxDurationMinutes },
            set: { newValue in
                let clamped = min(720, max(1, newValue))
                uiState.draftMaxDurationMinutes = clamped
                if uiState.draftMinDurationMinutes > clamped {
                    uiState.draftMinDurationMinutes = clamped
                }
            }
        )
        let audioOverrideBinding = Binding<ThemeAudioOverrideOption>(
            get: { ThemeAudioOverrideOption(audioMode: viewModel.selectedThemeAudioOverride) },
            set: { option in
                Task { await viewModel.setThemeAudioOverride(option.audioMode) }
            }
        )

        return sectionCard(title: "Duration Bounds & Audio Override", systemImage: "waveform.path.ecg") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Minimum Duration")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Stepper(value: minBinding, in: 0...600, step: 1) {
                            Text("\(uiState.draftMinDurationMinutes) min")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Maximum Duration")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Stepper(value: maxBinding, in: 1...720, step: 5) {
                            Text("\(uiState.draftMaxDurationMinutes) min")
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textPrimary)
                        }
                    }

                    Spacer()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Vertical Shorts")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Toggle("Allow Shorts", isOn: $uiState.draftAllowShorts)
                            .toggleStyle(.switch)
                            .foregroundStyle(BroadcastTheme.textPrimary)
                    }
                }

                Divider().overlay(BroadcastTheme.hairlineBorder)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Per-Theme Audio Normalization Override")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                        Spacer()
                        Text(audioOverrideBinding.wrappedValue.displayName)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(BroadcastTheme.accentBlue)
                    }

                    Picker("Audio Normalization Override", selection: audioOverrideBinding) {
                        ForEach(ThemeAudioOverrideOption.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    Text("Use Attenuate Only for music or live concert channels to preserve musical dynamics.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }
            }
        }
    }

    private func discoveryQueriesCard(for theme: Theme) -> some View {
        sectionCard(title: "Discovery Search Queries", systemImage: "magnifyingglass") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("Add search query (e.g. \"FPGA architecture deep dive\")", text: $uiState.newDiscoveryQuery)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            addDiscoveryQuery(for: theme)
                        }

                    Button("Add") {
                        addDiscoveryQuery(for: theme)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BroadcastTheme.accentBlue)
                    .disabled(uiState.newDiscoveryQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if uiState.draftDiscoveryQueries.isEmpty {
                    Text("No discovery queries. Add queries to blend non-subscribed videos when Prefer Subscribed Channels is below 100%.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textMuted)
                } else {
                    VStack(spacing: 6) {
                        ForEach(Array(uiState.draftDiscoveryQueries.enumerated()), id: \.offset) { index, query in
                            HStack {
                                Image(systemName: "sparkle.magnifyingglass")
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.accentBlue)
                                Text(query)
                                    .font(.system(size: 12))
                                    .foregroundStyle(BroadcastTheme.textPrimary)
                                Spacer()
                                Button {
                                    removeDiscoveryQuery(at: index, for: theme)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(BroadcastTheme.textMuted)
                                }
                                .buttonStyle(.plain)
                                .help("Remove Query")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func topicTagsCard(for theme: Theme) -> some View {
        if !SpecialThemeIDs.isExcludedFromSmartTopicRouting(theme.themeId) {
            sectionCard(title: "Topic Tags (Zero-Quota YouTube Feeds)", systemImage: "number") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Add hashtags or topic phrases (e.g. #aviation, bodycam analysis, retro hardware) to pull quality YouTube videos for this channel at 0 Search API quota and match personalized YouTube Home topic chips.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    HStack(spacing: 8) {
                        TextField("Add tag or comma-separated tags (e.g. #woodworking, maker build)", text: $uiState.newTopicTag)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                addDraftTopicTags(for: theme)
                            }

                        Button("Add Tag") {
                            addDraftTopicTags(for: theme)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(hex: "#14B8A6"))
                        .disabled(uiState.newTopicTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if uiState.draftTopicTags.isEmpty {
                        HStack(spacing: 8) {
                            Text("No custom tags yet.")
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.textMuted)
                            let starterTags = StarterThemesCatalog.defaultTopicTags(forThemeId: theme.themeId)
                            if !starterTags.isEmpty {
                                Button("Add Starter Tags") {
                                    let normalized = Theme.normalizeTopicTags(starterTags)
                                    uiState.draftTopicTags = normalized
                                    Task { await viewModel.updateTopicTags(forTheme: theme.themeId, tags: normalized) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 115, maximum: 220), spacing: 6)],
                            alignment: .leading,
                            spacing: 6
                        ) {
                            ForEach(Array(uiState.draftTopicTags.enumerated()), id: \.offset) { index, tag in
                                HStack(spacing: 5) {
                                    Image(systemName: tag.hasPrefix("#") ? "number" : "tag.fill")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color(hex: "#14B8A6"))
                                    Text(tag)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(BroadcastTheme.textPrimary)
                                        .lineLimit(1)
                                    Spacer(minLength: 2)
                                    Button {
                                        removeDraftTopicTag(at: index, for: theme)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(BroadcastTheme.textMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove Tag")
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color(hex: "#14B8A6").opacity(0.12), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color(hex: "#14B8A6").opacity(0.32), lineWidth: 1)
                                )
                            }
                        }
                    }

                    if let onFetchTags = onFetchChannelTagsNow {
                        HStack(spacing: 8) {
                            if let tagErr = uiState.channelTagError {
                                Text(tagErr)
                                    .font(.system(size: 11))
                                    .foregroundStyle(BroadcastTheme.liveRed)
                                    .lineLimit(3)
                            } else if let feedback = uiState.channelTagFeedback {
                                Text(feedback)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color(hex: "#2ECC71"))
                                    .lineLimit(2)
                            } else {
                                Text("\(uiState.draftTopicTags.count) / \(ConfigConstants.maxTopicTagsPerTheme) tags")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(BroadcastTheme.textMuted)
                            }
                            Spacer()
                            Button {
                                let targetId = theme.themeId
                                Task {
                                    uiState.isFetchingChannelTags = true
                                    uiState.channelTagFeedback = nil
                                    uiState.channelTagError = nil
                                    defer { uiState.isFetchingChannelTags = false }
                                    do {
                                        if Theme.normalizeTopicTags(uiState.draftTopicTags) != theme.topicTags {
                                            await viewModel.updateTopicTags(forTheme: targetId, tags: uiState.draftTopicTags)
                                        }
                                        let result = try await onFetchTags(targetId)
                                        if uiState.loadedThemeId == targetId {
                                            uiState.channelTagFeedback = result
                                        }
                                    } catch {
                                        if uiState.loadedThemeId == targetId {
                                            uiState.channelTagError = error.localizedDescription
                                        }
                                    }
                                }
                            } label: {
                                if uiState.isFetchingChannelTags {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.mini)
                                        Text("Fetching Tags…")
                                    }
                                } else {
                                    Label("Fetch Tag Videos Now", systemImage: "arrow.down.circle")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(uiState.isFetchingChannelTags || (uiState.draftTopicTags.isEmpty && theme.discoveryQueries.isEmpty))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func aiRoutingInstructionsCard(for theme: Theme) -> some View {
        if !SpecialThemeIDs.isExcludedFromSmartTopicRouting(theme.themeId) {
            let maxLen = ConfigConstants.geminiMaxRoutingInstructionsLength
            let charCount = uiState.draftRoutingInstructions.count
            let starterHint = StarterThemesCatalog.defaultRoutingInstructions(forThemeId: theme.themeId)

            sectionCard(title: "AI Routing Description & Rules (Optional)", systemImage: "sparkles") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(isGeminiRoutingActive ? Color(hex: "#38BDF8") : BroadcastTheme.textMuted)
                                .frame(width: 7, height: 7)
                            Text(isGeminiRoutingActive ? "Gemini Decisions Active" : "Optional • Gemini Decisions Off")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(isGeminiRoutingActive ? Color(hex: "#38BDF8") : BroadcastTheme.textMuted)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (isGeminiRoutingActive ? Color(hex: "#38BDF8") : BroadcastTheme.textMuted).opacity(0.14),
                            in: Capsule()
                        )

                        Spacer()

                        if !isGeminiRoutingActive, let onOpenGeminiSettings {
                            Button("Configure Gemini…") {
                                onOpenGeminiSettings()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11, weight: .medium))
                        }
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $uiState.draftRoutingInstructions)
                            .font(.system(size: 12))
                            .foregroundStyle(BroadcastTheme.textPrimary)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 72, maxHeight: 108)
                            .padding(6)
                            .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                            )

                        if uiState.draftRoutingInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Describe what belongs on this channel and what to exclude (e.g., \"Long-form police bodycam & interrogation breakdowns; exclude true-crime podcasts and short clips\").")
                                .font(.system(size: 11.5))
                                .foregroundStyle(BroadcastTheme.textMuted)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 12)
                                .allowsHitTesting(false)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("\(charCount) / \(maxLen)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(charCount > maxLen ? BroadcastTheme.liveRed : (charCount >= maxLen - 80 ? BroadcastTheme.premiumGold : BroadcastTheme.textMuted))

                        if let starterHint, uiState.draftRoutingInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button("Use Starter Hint") {
                                uiState.draftRoutingInstructions = starterHint
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if !uiState.draftRoutingInstructions.isEmpty {
                            Button("Clear") {
                                uiState.draftRoutingInstructions = ""
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Spacer()

                        if let rerouteErr = uiState.geminiRerouteError {
                            Text(rerouteErr)
                                .font(.system(size: 11))
                                .foregroundStyle(BroadcastTheme.liveRed)
                                .lineLimit(3)
                        } else if let feedback = uiState.geminiRerouteFeedback {
                            Text(feedback)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color(hex: "#38BDF8"))
                                .lineLimit(2)
                        }

                        if isGeminiRoutingActive, let onReroute = onRerouteThemeWithGemini {
                            Button {
                                let targetId = theme.themeId
                                Task {
                                    uiState.isReroutingChannelWithGemini = true
                                    uiState.geminiRerouteFeedback = nil
                                    uiState.geminiRerouteError = nil
                                    defer { uiState.isReroutingChannelWithGemini = false }
                                    do {
                                        if uiState.hasUnsavedChanges(comparedTo: theme) {
                                            await viewModel.saveTheme(uiState.buildTheme(updating: theme))
                                        }
                                        let result = try await onReroute(targetId)
                                        if uiState.loadedThemeId == targetId {
                                            uiState.geminiRerouteFeedback = result
                                        }
                                    } catch {
                                        if uiState.loadedThemeId == targetId {
                                            uiState.geminiRerouteError = error.localizedDescription
                                        }
                                    }
                                }
                            } label: {
                                if uiState.isReroutingChannelWithGemini {
                                    HStack(spacing: 5) {
                                        ProgressView().controlSize(.mini)
                                        Text("Routing…")
                                    }
                                } else {
                                    Label("Re-route Channel with Gemini", systemImage: "sparkles")
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(uiState.isReroutingChannelWithGemini)
                        }
                    }
                }
            }
        }
    }

    private func addDraftTopicTags(for theme: Theme) {
        let rawParts = uiState.newTopicTag
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawParts.isEmpty else { return }
        let updatedTags = Theme.normalizeTopicTags(uiState.draftTopicTags + rawParts)
        uiState.draftTopicTags = updatedTags
        uiState.newTopicTag = ""
        Task { await viewModel.updateTopicTags(forTheme: theme.themeId, tags: updatedTags) }
    }

    private func removeDraftTopicTag(at index: Int, for theme: Theme) {
        guard uiState.draftTopicTags.indices.contains(index) else { return }
        uiState.draftTopicTags.remove(at: index)
        let updatedTags = uiState.draftTopicTags
        Task { await viewModel.updateTopicTags(forTheme: theme.themeId, tags: updatedTags) }
    }

    private var keywordRulesCard: some View {
        sectionCard(title: "Keyword Include / Exclude Rules", systemImage: "line.3.horizontal.decrease.circle") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Picker("Rule Type", selection: $uiState.newKeywordType) {
                        Text("Include").tag(ThemeKeywordRule.RuleType.include)
                        Text("Exclude").tag(ThemeKeywordRule.RuleType.exclude)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)

                    TextField("Keyword or tag pattern", text: $uiState.newKeywordPattern)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            submitKeywordRule()
                        }

                    Button("Add Rule") {
                        submitKeywordRule()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(BroadcastTheme.accentBlue)
                    .disabled(uiState.newKeywordPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if viewModel.keywordRules.isEmpty {
                    Text("No keyword rules. Include rules pull matching videos across your catalog; Exclude rules block matching titles/tags from this channel.")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textMuted)
                } else {
                    VStack(spacing: 6) {
                        ForEach(viewModel.keywordRules) { rule in
                            let isInclude = rule.ruleType == .include
                            HStack(spacing: 10) {
                                Text(isInclude ? "INCLUDE" : "EXCLUDE")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(isInclude ? Color(hex: "#2ECC71") : BroadcastTheme.liveRed)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        (isInclude ? Color(hex: "#2ECC71") : BroadcastTheme.liveRed).opacity(0.16),
                                        in: Capsule()
                                    )

                                Text(rule.pattern)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(BroadcastTheme.textPrimary)

                                Spacer()

                                if let ruleId = rule.ruleId {
                                    Button {
                                        Task { await viewModel.deleteKeywordRule(ruleId) }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 11))
                                            .foregroundStyle(BroadcastTheme.textMuted)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete Rule")
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
    }

    private var subscribedChannelsCard: some View {
        let searchBinding = Binding<String>(
            get: { viewModel.channelSearchQuery },
            set: { viewModel.channelSearchQuery = $0 }
        )

        let displayedChannels = viewModel.filteredChannels.filter { channel in
            if uiState.subscribedChannelsOnly {
                return channel.isSubscribed || viewModel.assignedChannelIds.contains(channel.channelId)
            }
            return true
        }

        return sectionCard(
            title: "Assigned Subscribed Channels (\(viewModel.assignedChannelIds.count))",
            systemImage: "person.2.wave.2"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(BroadcastTheme.textMuted)
                        TextField("Search channels by name or @handle...", text: searchBinding)
                            .textFieldStyle(.plain)
                            .foregroundStyle(BroadcastTheme.textPrimary)
                        if !viewModel.channelSearchQuery.isEmpty {
                            Button {
                                viewModel.channelSearchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(BroadcastTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
                    )

                    Toggle("Subscribed Only", isOn: $uiState.subscribedChannelsOnly)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }

                if displayedChannels.isEmpty {
                    Text(viewModel.allChannels.isEmpty
                         ? "No channels synced yet. Sign in and sync your YouTube subscriptions in Settings."
                         : "No channels match your filter.")
                        .font(.system(size: 12))
                        .foregroundStyle(BroadcastTheme.textMuted)
                        .padding(.vertical, 8)
                } else {
                    LazyVStack(spacing: 6) {
                        ForEach(displayedChannels) { channel in
                            let isAssigned = viewModel.assignedChannelIds.contains(channel.channelId)
                            let isToggleInFlight = viewModel.inFlightChannelToggleIds.contains(channel.channelId)
                            let toggleBinding = Binding<Bool>(
                                get: { isAssigned },
                                set: { _ in
                                    Task { await viewModel.toggleChannelAssignment(channel.channelId) }
                                }
                            )

                            HStack(spacing: 10) {
                                Toggle("", isOn: toggleBinding)
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                    .disabled(isToggleInFlight)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(channel.title)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(BroadcastTheme.textPrimary)
                                        if channel.isBlocked {
                                            Text("BLOCKED")
                                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                .foregroundStyle(BroadcastTheme.liveRed)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(BroadcastTheme.liveRed.opacity(0.15), in: Capsule())
                                        }
                                    }

                                    if let handle = channel.handle, !handle.isEmpty {
                                        Text(handle)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(BroadcastTheme.textMuted)
                                    }
                                }

                                Spacer()

                                if isAssigned {
                                    Text("Assigned")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color(hex: "#2ECC71"))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                isAssigned ? BroadcastTheme.elevatedPanel.opacity(0.75) : BroadcastTheme.surfaceBackground,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - New Theme Sheet

    private var newThemeSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Create New Virtual Channel Theme")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Spacer()
                ChannelBadgeView(
                    channelNumber: viewModel.suggestedNextChannelNumber(),
                    colorHex: uiState.newThemeColorHex,
                    iconName: uiState.newThemeIconName,
                    size: .standard
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Theme Name")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                TextField("e.g. Science & Space", text: $uiState.newThemeName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Color")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                    ForEach(ThemeEditorPresets.colorSwatches) { swatch in
                        let selected = uiState.newThemeColorHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
                        Button {
                            uiState.newThemeColorHex = swatch.hex
                        } label: {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(hex: swatch.hex))
                                .frame(height: 24)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(selected ? Color.white : Color.clear, lineWidth: 2)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Icon")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 10), spacing: 8) {
                    ForEach(ThemeEditorPresets.sfSymbols, id: \.self) { symbol in
                        let selected = uiState.newThemeIconName == symbol
                        Button {
                            uiState.newThemeIconName = symbol
                        } label: {
                            Image(systemName: symbol)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(selected ? Color(hex: uiState.newThemeColorHex) : BroadcastTheme.textSecondary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(selected ? BroadcastTheme.elevatedPanel : BroadcastTheme.surfaceBackground)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let errorMessage = viewModel.errorMessage {
                errorBanner(errorMessage)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    uiState.isPresentingNewThemeSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Create Theme") {
                    let name = uiState.newThemeName
                    let hex = uiState.newThemeColorHex
                    let icon = uiState.newThemeIconName
                    Task {
                        if await viewModel.createTheme(name: name, colorHex: hex, iconName: icon) != nil {
                            uiState.isPresentingNewThemeSheet = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(BroadcastTheme.accentBlue)
                .keyboardShortcut(.defaultAction)
                .disabled(uiState.newThemeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(BroadcastTheme.panelBackground)
    }

    // MARK: - Actions & Shared Layout Helpers

    private func addDiscoveryQuery(for theme: Theme) {
        let trimmed = uiState.newDiscoveryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !uiState.draftDiscoveryQueries.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            uiState.draftDiscoveryQueries.append(trimmed)
        }
        uiState.newDiscoveryQuery = ""
        let queries = uiState.draftDiscoveryQueries
        Task { await viewModel.updateDiscoveryQueries(forTheme: theme.themeId, queries: queries) }
    }

    private func removeDiscoveryQuery(at index: Int, for theme: Theme) {
        guard uiState.draftDiscoveryQueries.indices.contains(index) else { return }
        uiState.draftDiscoveryQueries.remove(at: index)
        let queries = uiState.draftDiscoveryQueries
        Task { await viewModel.updateDiscoveryQueries(forTheme: theme.themeId, queries: queries) }
    }

    private func submitKeywordRule() {
        let pattern = uiState.newKeywordPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return }
        let ruleType = uiState.newKeywordType
        uiState.newKeywordPattern = ""
        Task { await viewModel.addKeywordRule(type: ruleType, pattern: pattern) }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(BroadcastTheme.liveRed)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(BroadcastTheme.textPrimary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(BroadcastTheme.liveRed.opacity(0.16))
    }

    private func sectionCard<Content: View>(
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
}
