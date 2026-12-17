import Foundation
import Observation
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

// MARK: - Observable ViewModel

/// Main-actor ViewModel driving the Watch-History Theme Recommendations popup sheet.
@MainActor
@Observable
public final class RecommendedThemesViewModel {
    public var report: ThemeRecommendationReport = ThemeRecommendationReport()
    public var selectedIds: Set<String> = []
    public var addedIds: Set<String> = []
    public var isAnalyzing: Bool = false
    public var isAdding: Bool = false
    public var progressMessage: String?
    public var statusMessage: String?
    public var errorMessage: String?

    @ObservationIgnored private let store: any DatabaseStore
    @ObservationIgnored private let scheduler: any EPGScheduling
    @ObservationIgnored private let metadataEnricher: WatchHistoryMetadataEnricher
    @ObservationIgnored private let clock: any ClockProviding
    @ObservationIgnored private let onPrepareMetadata: (@MainActor () async -> Void)?
    @ObservationIgnored private let onThemesAdded: (@MainActor ([Theme]) async -> Void)?

    public init(
        store: any DatabaseStore,
        scheduler: any EPGScheduling,
        metadataEnricher: WatchHistoryMetadataEnricher = WatchHistoryMetadataEnricher(),
        clock: any ClockProviding = SystemClock(),
        onPrepareMetadata: (@MainActor () async -> Void)? = nil,
        onThemesAdded: (@MainActor ([Theme]) async -> Void)? = nil
    ) {
        self.store = store
        self.scheduler = scheduler
        self.metadataEnricher = metadataEnricher
        self.clock = clock
        self.onPrepareMetadata = onPrepareMetadata
        self.onThemesAdded = onThemesAdded
    }

    public var selectableRecommendations: [RecommendedTheme] {
        report.recommendations.filter { !$0.alreadyExists && !addedIds.contains($0.id) }
    }

    public var selectedCount: Int {
        selectableRecommendations.filter { selectedIds.contains($0.id) }.count
    }

    /// Enriches any uncached watched video titles (0 YouTube Data API quota) and runs topic analysis.
    public func analyze(enrichMissingMetadata: Bool = true) async {
        guard !isAnalyzing else { return }
        isAnalyzing = true
        errorMessage = nil
        statusMessage = nil
        progressMessage = "Scanning your watch history…"
        defer {
            isAnalyzing = false
            progressMessage = nil
        }

        do {
            let initialReport = try await WatchHistoryThemeRecommender.analyze(in: store)
            var finalReport = initialReport
            if enrichMissingMetadata
                && initialReport.totalWatchHistoryCount > 0
                && initialReport.analyzedVideoCount < min(30, initialReport.totalWatchHistoryCount)
            {
                if let onPrepareMetadata {
                    progressMessage = "Refreshing watch history titles…"
                    await onPrepareMetadata()
                }
                progressMessage = "Fetching titles for recent watched videos (0 API quota)…"
                _ = try await metadataEnricher.enrichMissingWatchedVideos(
                    in: store,
                    limit: 50,
                    now: clock.nowUnix
                )
                progressMessage = "Clustering topics & favorite creators…"
                finalReport = try await WatchHistoryThemeRecommender.analyze(in: store)
            }

            self.report = finalReport

            // Pre-select up to 4 top brand-new recommendations so the user can add in one click.
            let defaultSelection = finalReport.recommendations
                .filter { !$0.alreadyExists && !addedIds.contains($0.id) }
                .prefix(4)
                .map(\.id)
            self.selectedIds = Set(defaultSelection)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleSelection(_ id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    public func selectAllNew() {
        selectedIds = Set(selectableRecommendations.map(\.id))
    }

    public func clearSelection() {
        selectedIds.removeAll()
    }

    @discardableResult
    public func addSingleTheme(_ recommendation: RecommendedTheme) async -> [Theme] {
        await addThemes([recommendation])
    }

    @discardableResult
    public func addSelectedThemes() async -> [Theme] {
        let chosen = selectableRecommendations.filter { selectedIds.contains($0.id) }
        return await addThemes(chosen)
    }

    private func addThemes(_ chosen: [RecommendedTheme]) async -> [Theme] {
        guard !chosen.isEmpty else { return [] }
        isAdding = true
        errorMessage = nil
        statusMessage = nil
        defer { isAdding = false }

        do {
            let created = try await WatchHistoryThemeRecommender.addRecommendedThemes(
                chosen,
                in: store,
                scheduler: scheduler,
                now: clock.nowUnix
            )
            for rec in chosen {
                addedIds.insert(rec.id)
                selectedIds.remove(rec.id)
            }
            if let onThemesAdded {
                await onThemesAdded(created)
            }
            let noun = created.count == 1 ? "theme" : "themes"
            statusMessage = "Added \(created.count) \(noun) and rebuilt the Live Guide."
            return created
        } catch {
            errorMessage = error.localizedDescription
            return []
        }
    }
}

// MARK: - Popup Sheet View

/// Interactive popup sheet presenting watch-history-derived theme recommendations with
/// multi-select checkboxes, per-card `+ Add Theme` buttons, and bulk `+ Add Selected Themes`.
public struct RecommendedThemesSheetView: View {
    @Environment(\.dismiss) private var dismiss

    public let viewModel: RecommendedThemesViewModel
    public let autoAnalyzeOnAppear: Bool

    public init(
        viewModel: RecommendedThemesViewModel,
        autoAnalyzeOnAppear: Bool = true
    ) {
        self.viewModel = viewModel
        self.autoAnalyzeOnAppear = autoAnalyzeOnAppear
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
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(BroadcastTheme.liveRed.opacity(0.16))
            } else if let statusMessage = viewModel.statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color(hex: "#2ECC71"))
                    Text(statusMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color(hex: "#2ECC71").opacity(0.14))
            }

            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(BroadcastTheme.hairlineBorder)
            footerActionBar
        }
        .background(BroadcastTheme.surfaceBackground)
        .frame(minWidth: 720, idealWidth: 780, minHeight: 560, idealHeight: 640)
        .task {
            if autoAnalyzeOnAppear && viewModel.report.recommendations.isEmpty && !viewModel.isAnalyzing {
                await viewModel.analyze()
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(BroadcastTheme.accentBlue.opacity(0.2))
                    .frame(width: 34, height: 34)
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.accentBlue)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Recommended Themes from Your Watch History")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text(headerSubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            Button {
                Task { await viewModel.analyze() }
            } label: {
                Label("Re-Analyze", systemImage: "arrow.clockwise")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.isAnalyzing || viewModel.isAdding)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(BroadcastTheme.panelBackground)
    }

    private var headerSubtitle: String {
        if viewModel.isAnalyzing {
            return viewModel.progressMessage ?? "Analyzing your watch history…"
        }
        if viewModel.report.totalWatchHistoryCount == 0 {
            return "Sync YouTube Watch History or import Google Takeout JSON to discover personalized themes."
        }
        return "Analyzed \(viewModel.report.analyzedVideoCount) of \(viewModel.report.totalWatchHistoryCount) watched videos • Found \(viewModel.report.recommendations.count) recommended channels"
    }

    // MARK: - Content

    @ViewBuilder
    private var contentArea: some View {
        if viewModel.isAnalyzing {
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text(viewModel.progressMessage ?? "Analyzing watch history…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text("Extracting recurring topics, favorite creators, and keywords locally.")
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.report.recommendations.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "sparkles.tv")
                    .font(.system(size: 32))
                    .foregroundStyle(BroadcastTheme.textMuted)
                Text(viewModel.report.totalWatchHistoryCount == 0
                     ? "No Watch History Yet"
                     : "Not Enough Video Titles Analyzed Yet")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text(viewModel.report.totalWatchHistoryCount == 0
                     ? "Sign in to YouTube Media Session (for /feed/history sync) or import watch-history.json from Google Takeout, then click Re-Analyze."
                     : "Try syncing your YouTube Watch History or connecting Google OAuth so TubeGuide can analyze titles and categories.")
                    .font(.system(size: 12))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(viewModel.report.recommendations) { rec in
                        recommendationCard(rec)
                    }
                }
                .padding(18)
            }
        }
    }

    private func recommendationCard(_ rec: RecommendedTheme) -> some View {
        let isAlreadyAdded = rec.alreadyExists || viewModel.addedIds.contains(rec.id)
        let isSelected = !isAlreadyAdded && viewModel.selectedIds.contains(rec.id)
        let tint = Color(hex: rec.colorHex)

        return HStack(alignment: .top, spacing: 12) {
            // Selection checkbox
            Button {
                guard !isAlreadyAdded else { return }
                viewModel.toggleSelection(rec.id)
            } label: {
                Image(systemName: isAlreadyAdded
                      ? "checkmark.circle.fill"
                      : (isSelected ? "checkmark.square.fill" : "square"))
                    .font(.system(size: 18))
                    .foregroundStyle(isAlreadyAdded
                                     ? Color(hex: "#2ECC71")
                                     : (isSelected ? BroadcastTheme.accentBlue : BroadcastTheme.textMuted))
            }
            .buttonStyle(.plain)
            .disabled(isAlreadyAdded || viewModel.isAdding)
            .padding(.top, 2)

            // Theme icon swatch
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(tint.opacity(0.22))
                    .frame(width: 38, height: 38)
                Image(systemName: rec.iconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            }

            // Details
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(rec.name)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(BroadcastTheme.textPrimary)

                    Text("\(rec.matchedVideoCount) watched • \(rec.matchPercent)% match")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(tint.opacity(0.14), in: Capsule())

                    if rec.audioOverride == .attenuateOnly {
                        Text("Music Dynamics")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(BroadcastTheme.surfaceBackground, in: Capsule())
                    }
                }

                if !rec.sampleCreators.isEmpty {
                    Text("Creators you watched: \(rec.sampleCreators.joined(separator: ", "))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }

                if let topTitle = rec.sampleTitles.first {
                    Text("Example: “\(topTitle)”")
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textMuted)
                        .lineLimit(1)
                }

                if !rec.suggestedKeywords.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(rec.suggestedKeywords.prefix(5), id: \.self) { kw in
                            Text("#\(kw)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(BroadcastTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            // Individual + Add Theme action
            if isAlreadyAdded {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text(viewModel.addedIds.contains(rec.id) ? "Added" : "In Guide")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Color(hex: "#2ECC71"))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(hex: "#2ECC71").opacity(0.14), in: Capsule())
            } else {
                Button {
                    Task { _ = await viewModel.addSingleTheme(rec) }
                } label: {
                    Label("Add Theme", systemImage: "plus")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(viewModel.isAdding)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? BroadcastTheme.elevatedPanel : BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isSelected ? tint.opacity(0.65) : BroadcastTheme.hairlineBorder,
                    lineWidth: isSelected ? 1.5 : 1
                )
        )
    }

    // MARK: - Footer

    private var footerActionBar: some View {
        HStack(spacing: 10) {
            if !viewModel.selectableRecommendations.isEmpty {
                Button("Select All New") {
                    viewModel.selectAllNew()
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isAnalyzing || viewModel.isAdding)

                Button("Clear") {
                    viewModel.clearSelection()
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.selectedCount == 0 || viewModel.isAdding)
            }

            Spacer()

            Button("Done") {
                dismiss()
            }
            .buttonStyle(.bordered)

            Button {
                Task {
                    let added = await viewModel.addSelectedThemes()
                    if !added.isEmpty && viewModel.selectableRecommendations.isEmpty {
                        dismiss()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if viewModel.isAdding {
                        ProgressView().controlSize(.small)
                    }
                    Image(systemName: "plus.circle.fill")
                    Text(viewModel.selectedCount > 0
                         ? "Add \(viewModel.selectedCount) Selected \(viewModel.selectedCount == 1 ? "Theme" : "Themes")"
                         : "Add Selected Themes")
                        .font(.system(size: 12, weight: .semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(BroadcastTheme.accentBlue)
            .disabled(viewModel.selectedCount == 0 || viewModel.isAnalyzing || viewModel.isAdding)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(BroadcastTheme.panelBackground)
    }
}
