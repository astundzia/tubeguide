import AppKit
import Foundation
import Observation
import SwiftUI
import TubeGuideDomain
import TubeGuideSharedUI

// MARK: - Watch History Item & Source Presentation

/// Watch history ledger row joined with cached video & channel metadata when available.
public struct WatchHistoryItem: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { entry.videoId }
    public var entry: WatchHistoryEntry
    public var videoTitle: String?
    public var channelTitle: String?
    public var rawDurationSec: Int?

    public init(
        entry: WatchHistoryEntry,
        videoTitle: String? = nil,
        channelTitle: String? = nil,
        rawDurationSec: Int? = nil
    ) {
        self.entry = entry
        self.videoTitle = videoTitle
        self.channelTitle = channelTitle
        self.rawDurationSec = rawDurationSec
    }

    public var displayTitle: String {
        if let videoTitle, !videoTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return videoTitle
        }
        return entry.videoId
    }
}

public extension WatchHistorySource {
    var displayLabel: String {
        switch self {
        case .local: return "Local"
        case .ytHistorySync: return "YouTube Sync"
        case .takeout: return "Takeout"
        case .manual: return "Manual"
        case .tvos: return "Apple TV"
        }
    }

    var badgeHex: String {
        switch self {
        case .local: return "#3B82F6"
        case .ytHistorySync: return "#2ECC71"
        case .takeout: return "#F59E0B"
        case .manual: return "#9B59B6"
        case .tvos: return "#00CEC9"
        }
    }
}

// MARK: - Watch History ViewModel

/// Main-actor observable ViewModel powering `WatchHistoryView` with SQLite joins,
/// source filtering, search, `Allow Replay` toggles, and entry deletion.
@MainActor
@Observable
public final class WatchHistoryViewModel {
    public var items: [WatchHistoryItem] = []
    public var searchQuery: String = ""
    public var selectedSourceFilter: WatchHistorySource? = nil
    public var isLoading: Bool = false
    public var errorMessage: String?

    @ObservationIgnored private let store: any DatabaseStore

    public init(store: any DatabaseStore) {
        self.store = store
    }

    /// Filter pills displayed in the macOS Watch History toolbar (`All`, `Local`, `YouTube Sync`, `Takeout`, `Manual`).
    public static let filterPills: [WatchHistorySource?] = [
        nil,
        .local,
        .ytHistorySync,
        .takeout,
        .manual
    ]

    public var filteredItems: [WatchHistoryItem] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        return items.filter { item in
            if let sourceFilter = selectedSourceFilter, item.entry.source != sourceFilter {
                return false
            }

            guard !trimmedQuery.isEmpty else { return true }

            return (item.videoTitle?.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
                || item.entry.videoId.localizedCaseInsensitiveContains(trimmedQuery)
                || (item.channelTitle?.localizedCaseInsensitiveContains(trimmedQuery) ?? false)
        }
    }

    public func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let entries = try await store.fetchAllWatchHistory()
            guard !entries.isEmpty else {
                items = []
                return
            }

            let videoIds = entries.map(\.videoId)
            let videos = try await store.fetchVideos(ids: videoIds)
            let videoById = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })

            let channels = try await store.fetchAllChannels()
            let channelTitleById = Dictionary(uniqueKeysWithValues: channels.map { ($0.channelId, $0.title) })

            items = entries.map { entry in
                let video = videoById[entry.videoId]
                let channelTitle = video.flatMap { channelTitleById[$0.channelId] }
                return WatchHistoryItem(
                    entry: entry,
                    videoTitle: video?.title,
                    channelTitle: channelTitle,
                    rawDurationSec: video?.rawDurationSec
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func setAllowReplay(videoId: String, allowReplay: Bool) async {
        errorMessage = nil
        do {
            try await store.setAllowReplay(videoId: videoId, allowReplay: allowReplay)
            if let index = items.firstIndex(where: { $0.entry.videoId == videoId }) {
                items[index].entry.allowReplay = allowReplay
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleAllowReplay(videoId: String) async {
        guard let existing = items.first(where: { $0.entry.videoId == videoId }) else {
            return
        }
        await setAllowReplay(videoId: videoId, allowReplay: !existing.entry.allowReplay)
    }

    public func markAsFullyWatched(videoId: String) async {
        errorMessage = nil
        do {
            let existing = try await store.fetchWatchHistory(videoId: videoId)
            let video = try await store.fetchVideo(id: videoId)
            let now = Int(Date().timeIntervalSince1970)
            let progressSec = max(existing?.progressSec ?? 0, max(0, video?.rawDurationSec ?? 0))
            let updated = WatchHistoryEntry(
                videoId: videoId,
                watchedAt: existing?.watchedAt ?? now,
                progressSec: progressSec,
                percentWatched: 100,
                allowReplay: false,
                source: .manual
            )
            try await store.upsertWatchHistory(updated)
            await PausedWatchHistoryRegistry.remove(videoId: videoId, in: store, now: now)
            if let index = items.firstIndex(where: { $0.entry.videoId == videoId }) {
                items[index].entry = updated
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func deleteEntry(videoId: String) async {
        errorMessage = nil
        do {
            try await store.deleteWatchHistory(videoId: videoId)
            items.removeAll { $0.entry.videoId == videoId }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Watch History View

/// Searchable, source-filterable Watch History ledger with one-click Allow Replay toggle and deletion.
public struct WatchHistoryView: View {
    public let viewModel: WatchHistoryViewModel
    public let isRecordingWatchHistory: Bool
    public let onToggleRecordWatchHistory: (@MainActor () -> Void)?
    public let onSuggestThemes: (@MainActor () -> Void)?

    public init(
        viewModel: WatchHistoryViewModel,
        isRecordingWatchHistory: Bool = true,
        onToggleRecordWatchHistory: (@MainActor () -> Void)? = nil,
        onSuggestThemes: (@MainActor () -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.isRecordingWatchHistory = isRecordingWatchHistory
        self.onToggleRecordWatchHistory = onToggleRecordWatchHistory
        self.onSuggestThemes = onSuggestThemes
    }

    public var body: some View {
        let filtered = viewModel.filteredItems
        return VStack(spacing: 0) {
            headerBar(filteredCount: filtered.count)
            Divider().overlay(BroadcastTheme.hairlineBorder)
            filterToolbar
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
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(BroadcastTheme.liveRed.opacity(0.16))
            }

            contentList(items: filtered)
        }
        .background(BroadcastTheme.surfaceBackground)
        .task {
            if viewModel.items.isEmpty {
                await viewModel.load()
            }
        }
    }

    // MARK: - Header & Filter Bar

    private func headerBar(filteredCount: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(BroadcastTheme.accentBlue)

            VStack(alignment: .leading, spacing: 2) {
                Text("Watch History")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text("\(filteredCount) of \(viewModel.items.count) watched videos")
                    .font(.system(size: 11))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }

            Spacer()

            if viewModel.isLoading {
                ProgressView()
                    .controlSize(.small)
            }

            if let onToggleRecordWatchHistory {
                Button {
                    onToggleRecordWatchHistory()
                } label: {
                    Label(
                        isRecordingWatchHistory ? "Recording History" : "History Paused",
                        systemImage: isRecordingWatchHistory ? "record.circle" : "eye.slash.fill"
                    )
                    .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .tint(isRecordingWatchHistory ? Color(hex: "#2ECC71") : BroadcastTheme.premiumGold)
                .controlSize(.small)
                .help(
                    isRecordingWatchHistory
                        ? "Currently recording watch history. Click to switch to Don't Record Watch History."
                        : "Watch history recording is paused. Click to resume recording watched videos."
                )
            }

            if let onSuggestThemes {
                Button {
                    onSuggestThemes()
                } label: {
                    Label("Suggest Themes", systemImage: "wand.and.stars")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(BroadcastTheme.accentBlue)
                .controlSize(.small)
            }

            Button {
                Task { await viewModel.load() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(viewModel.isLoading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(BroadcastTheme.panelBackground)
    }

    private var filterToolbar: some View {
        let searchBinding = Binding<String>(
            get: { viewModel.searchQuery },
            set: { viewModel.searchQuery = $0 }
        )

        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                ForEach(Array(WatchHistoryViewModel.filterPills.enumerated()), id: \.offset) { _, source in
                    let isSelected = viewModel.selectedSourceFilter == source
                    let label = source?.displayLabel ?? "All"
                    Button {
                        viewModel.selectedSourceFilter = source
                    } label: {
                        Text(label)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? BroadcastTheme.textPrimary : BroadcastTheme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                Capsule()
                                    .fill(isSelected ? BroadcastTheme.accentBlue.opacity(0.28) : BroadcastTheme.surfaceBackground)
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        isSelected ? BroadcastTheme.accentBlue : BroadcastTheme.hairlineBorder,
                                        lineWidth: 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(BroadcastTheme.textMuted)
                TextField("Search title, channel, or video ID...", text: searchBinding)
                    .textFieldStyle(.plain)
                    .foregroundStyle(BroadcastTheme.textPrimary)
                if !viewModel.searchQuery.isEmpty {
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(BroadcastTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(width: 280)
            .background(BroadcastTheme.surfaceBackground, in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
            )
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(BroadcastTheme.panelBackground.opacity(0.75))
    }

    // MARK: - List Rows

    @ViewBuilder
    private func contentList(items: [WatchHistoryItem]) -> some View {
        if items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "film.stack")
                    .font(.system(size: 32))
                    .foregroundStyle(BroadcastTheme.textMuted)
                Text(viewModel.items.isEmpty ? "No Watch History Yet" : "No Matching History Entries")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(BroadcastTheme.textPrimary)
                Text(viewModel.items.isEmpty
                     ? "Videos played in TubeGuide, synced from YouTube, or imported from Takeout appear here."
                     : "Try adjusting your search query or source filter.")
                    .font(.system(size: 12))
                    .foregroundStyle(BroadcastTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(items) { item in
                        historyRow(item)
                    }
                }
                .padding(20)
                .frame(maxWidth: 1000, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private func historyRow(_ item: WatchHistoryItem) -> some View {
        let sourceColor = Color(hex: item.entry.source.badgeHex)
        let replayBinding = Binding<Bool>(
            get: { item.entry.allowReplay },
            set: { newValue in
                Task { await viewModel.setAllowReplay(videoId: item.entry.videoId, allowReplay: newValue) }
            }
        )
        let progressRatio = min(1.0, max(0.0, Double(item.entry.percentWatched) / 100.0))

        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(item.displayTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .lineLimit(1)

                    Text(item.entry.source.displayLabel)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(sourceColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(sourceColor.opacity(0.16), in: Capsule())
                }

                HStack(spacing: 10) {
                    if let channelTitle = item.channelTitle, !channelTitle.isEmpty {
                        Text(channelTitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(BroadcastTheme.textSecondary)
                    }

                    Text(item.entry.videoId)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textMuted)

                    Text("•")
                        .foregroundStyle(BroadcastTheme.textMuted)

                    Text(Date(timeIntervalSince1970: TimeInterval(item.entry.watchedAt))
                        .formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 11))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                }

                HStack(spacing: 8) {
                    GeometryReader { geo in
                        let width = max(1, geo.size.width)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(BroadcastTheme.surfaceBackground)
                            Capsule()
                                .fill(item.entry.allowReplay ? BroadcastTheme.premiumGold : BroadcastTheme.accentBlue)
                                .frame(width: max(progressRatio > 0 ? 4 : 0, width * progressRatio))
                        }
                    }
                    .frame(width: 120, height: 5)

                    Text("\(item.entry.percentWatched)% (\(DurationFormatter.formatDuration(item.entry.progressSec)))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(
                            item.entry.percentWatched >= 100
                                ? Color(hex: "#2ECC71")
                                : BroadcastTheme.textMuted
                        )
                }
            }

            Spacer(minLength: 8)

            if item.entry.percentWatched < 100 {
                Button {
                    Task { await viewModel.markAsFullyWatched(videoId: item.entry.videoId) }
                } label: {
                    Label("Mark 100%", systemImage: "checkmark.circle")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Mark this video as 100% watched")
            }

            Button {
                if let url = URL(string: "https://www.youtube.com/watch?v=\(item.entry.videoId)") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Image(systemName: "play.circle")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Open on YouTube")

            Toggle("Allow Replay", isOn: replayBinding)
                .toggleStyle(.switch)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(item.entry.allowReplay ? BroadcastTheme.premiumGold : BroadcastTheme.textSecondary)

            Button(role: .destructive) {
                Task { await viewModel.deleteEntry(videoId: item.entry.videoId) }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Delete History Entry")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(BroadcastTheme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 1)
        )
    }
}
