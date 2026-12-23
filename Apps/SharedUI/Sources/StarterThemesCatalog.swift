import Foundation
import TubeGuideDomain

/// Built-in starter TV channel lineup seeded on first launch (and restorable from Themes & Channels).
public enum StarterThemesCatalog: Sendable {
    public struct Definition: Sendable, Equatable {
        public let theme: Theme
        public let includeKeywords: [String]
        public let youtubeCategoryIds: Set<String>
        public let audioOverride: AudioNormalizationMode?
        public let includesAllSubscriptions: Bool

        public init(
            theme: Theme,
            includeKeywords: [String] = [],
            youtubeCategoryIds: Set<String> = [],
            audioOverride: AudioNormalizationMode? = nil,
            includesAllSubscriptions: Bool = false
        ) {
            self.theme = theme
            self.includeKeywords = includeKeywords
            self.youtubeCategoryIds = youtubeCategoryIds
            self.audioOverride = audioOverride
            self.includesAllSubscriptions = includesAllSubscriptions
        }
    }

    public static let allSubscriptionsThemeId = SpecialThemeIDs.allSubscriptions
    public static let forYouThemeId = SpecialThemeIDs.forYouFeed
    public static let watchLaterThemeId = SpecialThemeIDs.watchLater
    public static let smartFeedChannelsProvisionedKey = "smart_feed_channels_provisioned_v1"

    public static let definitions: [Definition] = [
        Definition(
            theme: Theme(
                themeId: allSubscriptionsThemeId,
                channelNumber: 2,
                name: "All Subscriptions",
                colorHex: "#3B82F6",
                iconName: "tv",
                isActive: true,
                minDurationSec: 120,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [],
                sortOrder: 2
            ),
            includesAllSubscriptions: true
        ),
        Definition(
            theme: Theme(
                themeId: "starter-tech-hardware",
                channelNumber: 4,
                name: "Tech & Hardware",
                colorHex: "#00CEC9",
                iconName: "cpu",
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [
                    "tech hardware review deep dive",
                    "computer engineering breakdown"
                ],
                topicTags: ["tech hardware", "computer engineering", "linux", "programming", "apple silicon", "ai engineering"],
                routingInstructions: "In-depth technology, computer hardware, semiconductors, software engineering, and AI breakdowns; exclude generic lifestyle vlogs and clickbait rumor clips.",
                sortOrder: 4
            ),
            includeKeywords: ["tech", "hardware", "cpu", "gpu", "apple", "linux", "programming", "software", "ai"],
            youtubeCategoryIds: ["28"]
        ),
        Definition(
            theme: Theme(
                themeId: "starter-science-space",
                channelNumber: 6,
                name: "Science & Space",
                colorHex: "#74B9FF",
                iconName: "atom",
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [
                    "science space documentary explainer",
                    "physics astronomy deep dive"
                ],
                topicTags: ["space exploration", "physics explainer", "astronomy", "engineering", "biology documentary"],
                routingInstructions: "Substantive science, spaceflight, physics, astronomy, biology, and engineering explainers; exclude pseudoscience or shallow trivia clips.",
                sortOrder: 6
            ),
            includeKeywords: ["science", "space", "physics", "astronomy", "nasa", "rocket", "biology", "math"],
            youtubeCategoryIds: ["28", "27"]
        ),
        Definition(
            theme: Theme(
                themeId: "starter-docs-essays",
                channelNumber: 8,
                name: "Documentaries & Essays",
                colorHex: "#2ECC71",
                iconName: "book.closed",
                isActive: true,
                minDurationSec: 300,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [
                    "video essay documentary history",
                    "longform investigative documentary"
                ],
                topicTags: ["video essay", "documentary", "history deep dive", "investigative journalism", "mystery explained"],
                routingInstructions: "Long-form documentaries, investigative stories, historical analyses, and well-researched video essays; exclude short reaction clips.",
                sortOrder: 8
            ),
            includeKeywords: ["documentary", "history", "essay", "explained", "deep dive", "mystery"],
            youtubeCategoryIds: ["27", "22"]
        ),
        Definition(
            theme: Theme(
                themeId: "starter-gaming",
                channelNumber: 10,
                name: "Gaming & Retro",
                colorHex: "#9B59B6",
                iconName: "gamecontroller",
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [
                    "gaming retrospective review essay",
                    "retro game history documentary"
                ],
                topicTags: ["gaming retrospective", "retro gaming", "game design", "rpg review", "video game history"],
                routingInstructions: "Game reviews, retrospectives, game design essays, and retro gaming history; exclude unedited raw stream dumps or clickbait drama.",
                sortOrder: 10
            ),
            includeKeywords: ["gaming", "game", "nintendo", "playstation", "xbox", "steam", "retro", "rpg"],
            youtubeCategoryIds: ["20"]
        ),
        Definition(
            theme: Theme(
                themeId: "starter-entertainment",
                channelNumber: 12,
                name: "Entertainment & Film",
                colorHex: "#F59E0B",
                iconName: "film",
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [
                    "film analysis cinema essay",
                    "comedy entertainment deep dive"
                ],
                topicTags: ["film analysis", "cinema essay", "movie breakdown", "comedy", "television criticism"],
                routingInstructions: "Film and television criticism, filmmaking craft, comedy specials, and thoughtful entertainment essays; exclude celebrity gossip clips.",
                sortOrder: 12
            ),
            includeKeywords: ["movie", "film", "cinema", "comedy", "review", "story"],
            youtubeCategoryIds: ["24", "23", "1"]
        ),
        Definition(
            theme: Theme(
                themeId: "starter-music",
                channelNumber: 14,
                name: "Music & Live",
                colorHex: "#E84393",
                iconName: "music.note",
                isActive: true,
                minDurationSec: 150,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [
                    "live concert session acoustic",
                    "music production breakdown"
                ],
                topicTags: ["live session", "acoustic concert", "music production", "album breakdown", "synth", "guitar"],
                routingInstructions: "Live music performances, studio sessions, songwriting, and music production breakdowns; exclude lyric-only slideshows or unrelated vlogs.",
                sortOrder: 14
            ),
            includeKeywords: ["music", "concert", "live session", "album", "guitar", "synth", "audio"],
            youtubeCategoryIds: ["10"],
            audioOverride: .attenuateOnly
        ),
        Definition(
            theme: Theme(
                themeId: "starter-news-world",
                channelNumber: 16,
                name: "News & World",
                colorHex: "#E53935",
                iconName: "newspaper",
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [
                    "world news analysis geopolitics",
                    "economics explainer journalism"
                ],
                topicTags: ["geopolitics analysis", "world news", "economics explainer", "investigative news", "global affairs"],
                routingInstructions: "Substantive world news reporting, geopolitics, economics, and policy analysis; exclude sensationalist rage-bait clips.",
                sortOrder: 16
            ),
            includeKeywords: ["news", "world", "economy", "geopolitics", "finance", "analysis"],
            youtubeCategoryIds: ["25"]
        ),
        // Appended after the original 8 starter channels so existing definition indices remain stable.
        Definition(
            theme: Theme(
                themeId: forYouThemeId,
                channelNumber: 1,
                name: "For You",
                colorHex: "#F59E0B",
                iconName: "sparkles",
                isActive: true,
                minDurationSec: 120,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: [],
                sortOrder: 1
            )
        ),
        Definition(
            theme: Theme(
                themeId: watchLaterThemeId,
                channelNumber: 3,
                name: "Watch Later",
                colorHex: "#14B8A6",
                iconName: "clock.badge.checkmark",
                isActive: true,
                minDurationSec: 60,
                maxDurationSec: 14400,
                allowShorts: false,
                discoveryQueries: [],
                sortOrder: 3
            )
        )
    ]

    /// Seeds all starter themes on first launch when the database has zero themes.
    @discardableResult
    public static func seedIfEmpty(in store: any DatabaseStore, now: Int) async throws -> [Theme] {
        let existing = try await store.fetchAllThemes()
        guard existing.isEmpty else { return existing }
        return try await restoreStarterThemes(in: store, now: now)
    }

    /// Inserts any missing starter themes (avoiding channel-number collisions with custom themes),
    /// adds their default include keyword rules, and configures the Music `.attenuateOnly` audio override.
    @discardableResult
    public static func restoreStarterThemes(in store: any DatabaseStore, now: Int) async throws -> [Theme] {
        let existing = try await store.fetchAllThemes()
        let existingIds = Set(existing.map(\.themeId))
        var usedChannelNumbers = Set(existing.map(\.channelNumber))

        var settings = try await store.fetchCurationSettings()
        var settingsModified = false
        var inserted: [Theme] = []

        for def in definitions {
            guard !existingIds.contains(def.theme.themeId) else { continue }

            var theme = def.theme
            if usedChannelNumbers.contains(theme.channelNumber) {
                var candidate = 2
                while usedChannelNumbers.contains(candidate) && candidate < 99 {
                    candidate += 1
                }
                theme.channelNumber = candidate
                theme.sortOrder = candidate
            }
            usedChannelNumbers.insert(theme.channelNumber)

            try await store.upsertTheme(theme)
            inserted.append(theme)

            let existingRules = try await store.fetchKeywordRules(forTheme: theme.themeId)
            let existingPatterns = Set(existingRules.map { $0.pattern.lowercased() })
            for keyword in def.includeKeywords where !existingPatterns.contains(keyword.lowercased()) {
                _ = try await store.addKeywordRule(
                    ThemeKeywordRule(themeId: theme.themeId, ruleType: .include, pattern: keyword)
                )
            }

            if let override = def.audioOverride, settings.perThemeAudioOverrides[theme.themeId] == nil {
                settings.perThemeAudioOverrides[theme.themeId] = override
                settingsModified = true
            }
        }

        if settingsModified {
            try await store.saveCurationSettings(settings, updatedAt: now)
        }

        return try await store.fetchAllThemes()
    }

    /// One-time automatic provisioning of `CH 01 • For You` and `CH 03 • Watch Later` for existing
    /// installations once personalized YouTube feed data arrives. Tracked by a persistent setting
    /// flag so if a user later deletes either smart channel, TubeGuide respects that choice.
    @discardableResult
    public static func ensureSmartFeedChannelsOnce(
        in store: any DatabaseStore,
        includeForYou: Bool,
        includeWatchLater: Bool,
        now: Int
    ) async throws -> [Theme] {
        guard includeForYou || includeWatchLater else { return [] }

        let existingFlag = (try? await store.fetchSetting(key: smartFeedChannelsProvisionedKey))?.valueJSON ?? ""
        var provisionedSet = Set(existingFlag.split(separator: ",").map(String.init))

        let existingThemes = try await store.fetchAllThemes()
        let existingIds = Set(existingThemes.map(\.themeId))
        var usedChannelNumbers = Set(existingThemes.map(\.channelNumber))

        var targets: [String] = []
        if includeForYou && !provisionedSet.contains(forYouThemeId) {
            targets.append(forYouThemeId)
        }
        if includeWatchLater && !provisionedSet.contains(watchLaterThemeId) {
            targets.append(watchLaterThemeId)
        }
        guard !targets.isEmpty else { return [] }

        var inserted: [Theme] = []
        for targetId in targets {
            provisionedSet.insert(targetId)
            guard !existingIds.contains(targetId),
                  let def = definitions.first(where: { $0.theme.themeId == targetId }) else {
                continue
            }
            var theme = def.theme
            if usedChannelNumbers.contains(theme.channelNumber) {
                var candidate = 1
                while usedChannelNumbers.contains(candidate) && candidate < 99 {
                    candidate += 1
                }
                theme.channelNumber = candidate
                theme.sortOrder = candidate
            }
            usedChannelNumbers.insert(theme.channelNumber)
            try await store.upsertTheme(theme)
            inserted.append(theme)
        }

        let serialized = provisionedSet.sorted().joined(separator: ",")
        try await store.saveSetting(
            key: smartFeedChannelsProvisionedKey,
            valueJSON: serialized,
            updatedAt: now
        )
        return inserted
    }

    /// Returns built-in starter AI routing guidance keyed by `themeId` so pre-v7 installations
    /// automatically get crisp default Gemini routing hints without overwriting user edits.
    public static func defaultRoutingInstructionsMap() -> [String: String] {
        var map: [String: String] = [:]
        for def in definitions {
            if let instructions = def.theme.routingInstructions, !instructions.isEmpty {
                map[def.theme.themeId] = instructions
            }
        }
        return map
    }

    public static func defaultRoutingInstructions(forThemeId themeId: String) -> String? {
        definitions.first(where: { $0.theme.themeId == themeId })?.theme.routingInstructions
    }

    public static func defaultTopicTags(forThemeId themeId: String) -> [String] {
        definitions.first(where: { $0.theme.themeId == themeId })?.theme.topicTags ?? []
    }

    /// Maps subscribed channels into `CH 02 • All Subscriptions` and matches channels into
    /// starter category themes based on their enriched videos' YouTube `categoryId` in one SQLite transaction.
    public static func assignSubscribedChannels(
        _ subscribedChannels: [Channel],
        videos: [Video],
        in store: any DatabaseStore
    ) async throws {
        guard !subscribedChannels.isEmpty else { return }

        let existingThemes = try await store.fetchAllThemes()
        let existingThemeIds = Set(existingThemes.map(\.themeId))
        var pairsToAssign: [(channelId: String, themeId: String)] = []

        if existingThemeIds.contains(allSubscriptionsThemeId) {
            for channel in subscribedChannels {
                pairsToAssign.append((channelId: channel.channelId, themeId: allSubscriptionsThemeId))
            }
        }

        let subscribedIds = Set(subscribedChannels.map(\.channelId))
        var categoriesByChannel: [String: Set<String>] = [:]
        for video in videos where subscribedIds.contains(video.channelId) {
            if let cat = video.categoryId, !cat.isEmpty {
                categoriesByChannel[video.channelId, default: []].insert(cat)
            }
        }

        for def in definitions where !def.includesAllSubscriptions && !def.youtubeCategoryIds.isEmpty {
            guard existingThemeIds.contains(def.theme.themeId) else { continue }
            for (channelId, cats) in categoriesByChannel {
                if !cats.isDisjoint(with: def.youtubeCategoryIds) {
                    pairsToAssign.append((channelId: channelId, themeId: def.theme.themeId))
                }
            }
        }

        if !pairsToAssign.isEmpty {
            try await store.assignChannels(pairsToAssign)
        }
    }
}
