import Foundation
import TubeGuideDomain

/// Display row representing a per-theme excluded creator paired with its resolved channel and theme names.
public struct ThemeExclusionRow: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { "\(exclusion.themeId)::\(exclusion.channelId)" }
    public var exclusion: ThemeExcludedChannel
    public var channelTitle: String
    public var themeName: String

    public init(
        exclusion: ThemeExcludedChannel,
        channelTitle: String,
        themeName: String
    ) {
        self.exclusion = exclusion
        self.channelTitle = channelTitle
        self.themeName = themeName
    }
}

/// Display row representing a creator marked "Show Less" via the Skip menu.
public struct ShowLessChannelRow: Sendable, Equatable, Hashable, Identifiable {
    public var id: String { channelId }
    public var channelId: String
    public var channelTitle: String
    public var handle: String?
    public var level: Int

    public init(
        channelId: String,
        channelTitle: String,
        handle: String? = nil,
        level: Int
    ) {
        self.channelId = channelId
        self.channelTitle = channelTitle
        self.handle = handle
        self.level = min(ConfigConstants.showLessMaxLevel, max(1, level))
    }

    public var levelBadgeLabel: String {
        switch level {
        case 1: return "Showing Less"
        case 2: return "Much Less (2×)"
        default: return "Rarely (3×)"
        }
    }
}

/// Pure, `Sendable` searchable filter helper for the Blocked, Theme-Muted & Reduced Channels Manager.
public enum BlockedChannelsFilter: Sendable {
    public struct Result: Sendable, Equatable {
        public var blockedChannels: [Channel]
        public var themeExclusions: [ThemeExclusionRow]
        public var showLessChannels: [ShowLessChannelRow]

        public init(
            blockedChannels: [Channel],
            themeExclusions: [ThemeExclusionRow],
            showLessChannels: [ShowLessChannelRow] = []
        ) {
            self.blockedChannels = blockedChannels
            self.themeExclusions = themeExclusions
            self.showLessChannels = showLessChannels
        }

        public var totalCount: Int {
            blockedChannels.count + themeExclusions.count + showLessChannels.count
        }

        public var isEmpty: Bool {
            blockedChannels.isEmpty && themeExclusions.isEmpty && showLessChannels.isEmpty
        }
    }

    /// Filters globally blocked channels by channel title, handle, or channel ID (case-insensitive).
    public static func filterBlockedChannels(
        _ channels: [Channel],
        query: String
    ) -> [Channel] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return channels }

        return channels.filter { channel in
            channel.title.localizedCaseInsensitiveContains(trimmed)
                || (channel.handle?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || channel.channelId.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Filters per-theme excluded creators by channel title, theme name, channel ID, or theme ID (case-insensitive).
    public static func filterThemeExclusions(
        _ exclusions: [ThemeExclusionRow],
        query: String
    ) -> [ThemeExclusionRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return exclusions }

        return exclusions.filter { item in
            item.channelTitle.localizedCaseInsensitiveContains(trimmed)
                || item.themeName.localizedCaseInsensitiveContains(trimmed)
                || item.exclusion.channelId.localizedCaseInsensitiveContains(trimmed)
                || item.exclusion.themeId.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Convenience overload accepting `SettingsViewModel.themeExclusions` tuples directly.
    public static func filterThemeExclusions(
        _ exclusions: [(exclusion: ThemeExcludedChannel, channelTitle: String, themeName: String)],
        query: String
    ) -> [ThemeExclusionRow] {
        let rows = exclusions.map {
            ThemeExclusionRow(
                exclusion: $0.exclusion,
                channelTitle: $0.channelTitle,
                themeName: $0.themeName
            )
        }
        return filterThemeExclusions(rows, query: query)
    }

    /// Filters creators marked "Show Less" by title, handle, or channel ID (case-insensitive).
    public static func filterShowLessChannels(
        _ rows: [(channelId: String, channelTitle: String, handle: String?, level: Int)],
        query: String
    ) -> [ShowLessChannelRow] {
        let mapped = rows.map {
            ShowLessChannelRow(
                channelId: $0.channelId,
                channelTitle: $0.channelTitle,
                handle: $0.handle,
                level: $0.level
            )
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return mapped }
        return mapped.filter { row in
            row.channelTitle.localizedCaseInsensitiveContains(trimmed)
                || (row.handle?.localizedCaseInsensitiveContains(trimmed) ?? false)
                || row.channelId.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Filters globally blocked channels, per-theme exclusions, and "Show Less" channels against a single search query.
    public static func filter(
        blockedChannels: [Channel],
        themeExclusions: [(exclusion: ThemeExcludedChannel, channelTitle: String, themeName: String)],
        showLessChannels: [(channelId: String, channelTitle: String, handle: String?, level: Int)] = [],
        query: String
    ) -> Result {
        Result(
            blockedChannels: filterBlockedChannels(blockedChannels, query: query),
            themeExclusions: filterThemeExclusions(themeExclusions, query: query),
            showLessChannels: filterShowLessChannels(showLessChannels, query: query)
        )
    }

    /// Filters both globally blocked channels and `ThemeExclusionRow` values against a single search query.
    public static func filter(
        blockedChannels: [Channel],
        themeExclusionRows: [ThemeExclusionRow],
        query: String
    ) -> Result {
        Result(
            blockedChannels: filterBlockedChannels(blockedChannels, query: query),
            themeExclusions: filterThemeExclusions(themeExclusionRows, query: query)
        )
    }
}
