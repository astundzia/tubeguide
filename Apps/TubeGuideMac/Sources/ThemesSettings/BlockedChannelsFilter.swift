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

/// Pure, `Sendable` searchable filter helper for the Blocked & Theme-Muted Channels Manager.
public enum BlockedChannelsFilter: Sendable {
    public struct Result: Sendable, Equatable {
        public var blockedChannels: [Channel]
        public var themeExclusions: [ThemeExclusionRow]

        public init(
            blockedChannels: [Channel],
            themeExclusions: [ThemeExclusionRow]
        ) {
            self.blockedChannels = blockedChannels
            self.themeExclusions = themeExclusions
        }

        public var totalCount: Int {
            blockedChannels.count + themeExclusions.count
        }

        public var isEmpty: Bool {
            blockedChannels.isEmpty && themeExclusions.isEmpty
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

    /// Filters both globally blocked channels and per-theme exclusions against a single search query.
    public static func filter(
        blockedChannels: [Channel],
        themeExclusions: [(exclusion: ThemeExcludedChannel, channelTitle: String, themeName: String)],
        query: String
    ) -> Result {
        Result(
            blockedChannels: filterBlockedChannels(blockedChannels, query: query),
            themeExclusions: filterThemeExclusions(themeExclusions, query: query)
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
