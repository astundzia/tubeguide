import Foundation

// MARK: - Core Entities (Section 4 SQLite Schema)

public struct Channel: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { channelId }
    public var channelId: String
    public var title: String
    public var handle: String?
    public var thumbnailURL: String?
    public var isSubscribed: Bool
    public var isBlocked: Bool
    public var medianViews: Int
    public var rssETag: String?
    public var rssLastModified: String?
    public var lastPolledAt: Int?

    public init(
        channelId: String,
        title: String,
        handle: String? = nil,
        thumbnailURL: String? = nil,
        isSubscribed: Bool = false,
        isBlocked: Bool = false,
        medianViews: Int = 0,
        rssETag: String? = nil,
        rssLastModified: String? = nil,
        lastPolledAt: Int? = nil
    ) {
        self.channelId = channelId
        self.title = title
        self.handle = handle
        self.thumbnailURL = thumbnailURL
        self.isSubscribed = isSubscribed
        self.isBlocked = isBlocked
        self.medianViews = medianViews
        self.rssETag = rssETag
        self.rssLastModified = rssLastModified
        self.lastPolledAt = lastPolledAt
    }
}

public struct Theme: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { themeId }
    public var themeId: String
    public var channelNumber: Int
    public var name: String
    public var colorHex: String
    public var iconName: String
    public var isActive: Bool
    public var minDurationSec: Int
    public var maxDurationSec: Int
    public var allowShorts: Bool
    public var discoveryQueries: [String]
    public var topicTags: [String]
    public var routingInstructions: String?
    public var sortOrder: Int

    public init(
        themeId: String = UUID().uuidString,
        channelNumber: Int,
        name: String,
        colorHex: String = "#3B82F6",
        iconName: String = "tv",
        isActive: Bool = true,
        minDurationSec: Int = 180,
        maxDurationSec: Int = 7200,
        allowShorts: Bool = false,
        discoveryQueries: [String] = [],
        topicTags: [String] = [],
        routingInstructions: String? = nil,
        sortOrder: Int = 0
    ) {
        self.themeId = themeId
        self.channelNumber = channelNumber
        self.name = name
        self.colorHex = colorHex
        self.iconName = iconName
        self.isActive = isActive
        self.minDurationSec = minDurationSec
        self.maxDurationSec = maxDurationSec
        self.allowShorts = allowShorts
        self.discoveryQueries = discoveryQueries
        self.topicTags = Self.normalizeTopicTags(topicTags)
        self.routingInstructions = Self.normalizeRoutingInstructions(routingInstructions)
        self.sortOrder = sortOrder
    }

    private enum CodingKeys: String, CodingKey {
        case themeId
        case channelNumber
        case name
        case colorHex
        case iconName
        case isActive
        case minDurationSec
        case maxDurationSec
        case allowShorts
        case discoveryQueries
        case topicTags
        case routingInstructions
        case sortOrder
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.themeId = try container.decode(String.self, forKey: .themeId)
        self.channelNumber = try container.decode(Int.self, forKey: .channelNumber)
        self.name = try container.decode(String.self, forKey: .name)
        self.colorHex = try container.decode(String.self, forKey: .colorHex)
        self.iconName = try container.decode(String.self, forKey: .iconName)
        self.isActive = try container.decode(Bool.self, forKey: .isActive)
        self.minDurationSec = try container.decode(Int.self, forKey: .minDurationSec)
        self.maxDurationSec = try container.decode(Int.self, forKey: .maxDurationSec)
        self.allowShorts = try container.decode(Bool.self, forKey: .allowShorts)
        self.discoveryQueries = try container.decodeIfPresent([String].self, forKey: .discoveryQueries) ?? []
        let rawTags = try container.decodeIfPresent([String].self, forKey: .topicTags) ?? []
        self.topicTags = Self.normalizeTopicTags(rawTags)
        let rawInstructions = try container.decodeIfPresent(String.self, forKey: .routingInstructions)
        self.routingInstructions = Self.normalizeRoutingInstructions(rawInstructions)
        self.sortOrder = try container.decode(Int.self, forKey: .sortOrder)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(themeId, forKey: .themeId)
        try container.encode(channelNumber, forKey: .channelNumber)
        try container.encode(name, forKey: .name)
        try container.encode(colorHex, forKey: .colorHex)
        try container.encode(iconName, forKey: .iconName)
        try container.encode(isActive, forKey: .isActive)
        try container.encode(minDurationSec, forKey: .minDurationSec)
        try container.encode(maxDurationSec, forKey: .maxDurationSec)
        try container.encode(allowShorts, forKey: .allowShorts)
        try container.encode(discoveryQueries, forKey: .discoveryQueries)
        // Omit empty optional fields to preserve byte-identical CloudSync v1 payload hashes on untouched themes.
        let normalizedTags = Self.normalizeTopicTags(topicTags)
        if !normalizedTags.isEmpty {
            try container.encode(normalizedTags, forKey: .topicTags)
        }
        let normalizedInstructions = Self.normalizeRoutingInstructions(routingInstructions)
        try container.encodeIfPresent(normalizedInstructions, forKey: .routingInstructions)
        try container.encode(sortOrder, forKey: .sortOrder)
    }

    /// Trims, collapses whitespace, deduplicates case-insensitively, and caps per-channel topic tags.
    public static func normalizeTopicTags(_ rawTags: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in rawTags {
            let collapsed = raw
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !collapsed.isEmpty else { continue }
            let trimmed = collapsed.count > 64 ? String(collapsed.prefix(64)) : collapsed
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
                if result.count >= ConfigConstants.maxTopicTagsPerTheme {
                    break
                }
            }
        }
        return result
    }

    /// Normalizes custom AI routing guidance, returning `nil` for blank strings and clamping length.
    public static func normalizeRoutingInstructions(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > ConfigConstants.geminiMaxRoutingInstructionsLength {
            return String(trimmed.prefix(ConfigConstants.geminiMaxRoutingInstructionsLength))
        }
        return trimmed
    }

    public var formattedChannelNumber: String {
        if channelNumber >= 0 && channelNumber < 10 {
            return "CH 0\(channelNumber)"
        }
        return "CH \(channelNumber)"
    }
}

public struct ThemeChannel: Sendable, Codable, Equatable, Hashable {
    public var themeId: String
    public var channelId: String

    public init(themeId: String, channelId: String) {
        self.themeId = themeId
        self.channelId = channelId
    }
}

public struct ThemeExcludedChannel: Sendable, Codable, Equatable, Hashable {
    public var themeId: String
    public var channelId: String
    public var excludedAt: Int

    public init(themeId: String, channelId: String, excludedAt: Int) {
        self.themeId = themeId
        self.channelId = channelId
        self.excludedAt = excludedAt
    }
}

public struct ThemeKeywordRule: Sendable, Codable, Equatable, Hashable, Identifiable {
    public enum RuleType: String, Sendable, Codable, CaseIterable {
        case include
        case exclude
    }

    public var id: Int64 { ruleId ?? -1 }
    public var ruleId: Int64?
    public var themeId: String
    public var ruleType: RuleType
    public var pattern: String

    public init(
        ruleId: Int64? = nil,
        themeId: String,
        ruleType: RuleType,
        pattern: String
    ) {
        self.ruleId = ruleId
        self.themeId = themeId
        self.ruleType = ruleType
        self.pattern = pattern
    }
}

public struct Video: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { videoId }
    public var videoId: String
    public var channelId: String
    public var title: String
    public var description: String?
    public var publishedAt: Int
    public var rawDurationSec: Int
    public var effectiveDurationSec: Int
    public var viewCount: Int
    public var likeCount: Int
    public var thumbnailURL: String?
    public var tags: [String]
    public var categoryId: String?
    public var isShort: Bool
    public var isLiveOrUpcoming: Bool
    public var isRecordedLivestream: Bool
    public var isUnavailable: Bool
    public var isDismissed: Bool
    public var discoveryThemeId: String?
    public var languageCode: String?
    public var fetchedAt: Int

    public init(
        videoId: String,
        channelId: String,
        title: String,
        description: String? = nil,
        publishedAt: Int,
        rawDurationSec: Int,
        effectiveDurationSec: Int? = nil,
        viewCount: Int = 0,
        likeCount: Int = 0,
        thumbnailURL: String? = nil,
        tags: [String] = [],
        categoryId: String? = nil,
        isShort: Bool = false,
        isLiveOrUpcoming: Bool = false,
        isRecordedLivestream: Bool = false,
        isUnavailable: Bool = false,
        isDismissed: Bool = false,
        discoveryThemeId: String? = nil,
        languageCode: String? = nil,
        fetchedAt: Int
    ) {
        self.videoId = videoId
        self.channelId = channelId
        self.title = title
        self.description = description
        self.publishedAt = publishedAt
        self.rawDurationSec = rawDurationSec
        self.effectiveDurationSec = effectiveDurationSec ?? rawDurationSec
        self.viewCount = viewCount
        self.likeCount = likeCount
        self.thumbnailURL = thumbnailURL
        self.tags = tags
        self.categoryId = categoryId
        self.isShort = isShort
        self.isLiveOrUpcoming = isLiveOrUpcoming
        self.isRecordedLivestream = isRecordedLivestream
        self.isUnavailable = isUnavailable
        self.isDismissed = isDismissed
        self.discoveryThemeId = discoveryThemeId
        self.languageCode = Self.normalizedLanguageCode(languageCode)
        self.fetchedAt = fetchedAt
    }

    private enum CodingKeys: String, CodingKey {
        case videoId
        case channelId
        case title
        case description
        case publishedAt
        case rawDurationSec
        case effectiveDurationSec
        case viewCount
        case likeCount
        case thumbnailURL
        case tags
        case categoryId
        case isShort
        case isLiveOrUpcoming
        case isRecordedLivestream
        case isUnavailable
        case isDismissed
        case discoveryThemeId
        case languageCode
        case fetchedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.videoId = try container.decode(String.self, forKey: .videoId)
        self.channelId = try container.decode(String.self, forKey: .channelId)
        self.title = try container.decode(String.self, forKey: .title)
        self.description = try container.decodeIfPresent(String.self, forKey: .description)
        self.publishedAt = try container.decode(Int.self, forKey: .publishedAt)
        self.rawDurationSec = try container.decode(Int.self, forKey: .rawDurationSec)
        self.effectiveDurationSec = try container.decode(Int.self, forKey: .effectiveDurationSec)
        self.viewCount = try container.decode(Int.self, forKey: .viewCount)
        self.likeCount = try container.decode(Int.self, forKey: .likeCount)
        self.thumbnailURL = try container.decodeIfPresent(String.self, forKey: .thumbnailURL)
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.categoryId = try container.decodeIfPresent(String.self, forKey: .categoryId)
        self.isShort = try container.decodeIfPresent(Bool.self, forKey: .isShort) ?? false
        self.isLiveOrUpcoming = try container.decodeIfPresent(Bool.self, forKey: .isLiveOrUpcoming) ?? false
        self.isRecordedLivestream = try container.decodeIfPresent(Bool.self, forKey: .isRecordedLivestream) ?? false
        self.isUnavailable = try container.decodeIfPresent(Bool.self, forKey: .isUnavailable) ?? false
        self.isDismissed = try container.decodeIfPresent(Bool.self, forKey: .isDismissed) ?? false
        self.discoveryThemeId = try container.decodeIfPresent(String.self, forKey: .discoveryThemeId)
        self.languageCode = Self.normalizedLanguageCode(try container.decodeIfPresent(String.self, forKey: .languageCode))
        self.fetchedAt = try container.decode(Int.self, forKey: .fetchedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(videoId, forKey: .videoId)
        try container.encode(channelId, forKey: .channelId)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encode(publishedAt, forKey: .publishedAt)
        try container.encode(rawDurationSec, forKey: .rawDurationSec)
        try container.encode(effectiveDurationSec, forKey: .effectiveDurationSec)
        try container.encode(viewCount, forKey: .viewCount)
        try container.encode(likeCount, forKey: .likeCount)
        try container.encodeIfPresent(thumbnailURL, forKey: .thumbnailURL)
        try container.encode(tags, forKey: .tags)
        try container.encodeIfPresent(categoryId, forKey: .categoryId)
        try container.encode(isShort, forKey: .isShort)
        try container.encode(isLiveOrUpcoming, forKey: .isLiveOrUpcoming)
        if isRecordedLivestream {
            try container.encode(isRecordedLivestream, forKey: .isRecordedLivestream)
        }
        try container.encode(isUnavailable, forKey: .isUnavailable)
        try container.encode(isDismissed, forKey: .isDismissed)
        try container.encodeIfPresent(discoveryThemeId, forKey: .discoveryThemeId)
        try container.encodeIfPresent(languageCode, forKey: .languageCode)
        try container.encode(fetchedAt, forKey: .fetchedAt)
    }

    /// Common ISO-639-2 (3-letter) to ISO-639-1 (2-letter) mappings returned by some metadata feeds.
    private static let iso639_2To1: [String: String] = [
        "eng": "en", "spa": "es", "fra": "fr", "fre": "fr",
        "deu": "de", "ger": "de", "por": "pt", "jpn": "ja",
        "kor": "ko", "zho": "zh", "chi": "zh", "hin": "hi",
        "ara": "ar", "ita": "it", "rus": "ru", "nld": "nl",
        "dut": "nl", "pol": "pl", "tur": "tr", "vie": "vi",
        "ind": "id", "ukr": "uk", "swe": "sv", "nor": "no",
        "nob": "no", "nno": "no", "dan": "da", "fin": "fi",
        "ces": "cs", "cze": "cs", "ell": "el", "gre": "el",
        "heb": "he", "tha": "th", "ron": "ro", "rum": "ro",
        "hun": "hu", "msa": "ms", "may": "ms", "fil": "tl",
        "tgl": "tl", "cat": "ca", "hrv": "hr", "srp": "sr",
        "slk": "sk", "slo": "sk", "bul": "bg", "ben": "bn",
        "tam": "ta", "tel": "te", "urd": "ur", "fas": "fa",
        "per": "fa"
    ]

    /// Normalizes a BCP-47 language tag (e.g. `"en-US"`, `"eng"`, `"es-419"`, `"zh-Hant"`) to its lowercase primary ISO-639 subtag.
    public static func normalizedLanguageCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let primary = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? trimmed
        guard primary.count >= 2, primary.count <= 3 else { return nil }
        // YouTube uses "zxx" (no linguistic content) / "und" (undetermined) / "mul" (multiple).
        if primary == "zxx" || primary == "und" || primary == "mul" {
            return nil
        }
        if primary.count == 3, let mapped = iso639_2To1[primary] {
            return mapped
        }
        return primary
    }
}

// MARK: - SponsorBlock

public enum SponsorCategory: String, Sendable, Codable, CaseIterable, Hashable {
    case sponsor
    case selfpromo
    case interaction
    case intro
    case outro
    case preview
    case musicOfftopic = "music_offtopic"
    case filler

    public var displayName: String {
        switch self {
        case .sponsor: return "Sponsor"
        case .selfpromo: return "Self-Promo"
        case .interaction: return "Interaction"
        case .intro: return "Intro / Intermission"
        case .outro: return "Endcards / Outro"
        case .preview: return "Preview / Recap"
        case .musicOfftopic: return "Non-Music Section"
        case .filler: return "Filler Tangent"
        }
    }

    public var colorHex: String {
        switch self {
        case .sponsor: return "#2ECC71"
        case .selfpromo: return "#F1C40F"
        case .intro, .preview: return "#00CEC9"
        case .outro: return "#9B59B6"
        case .interaction: return "#E84393"
        case .musicOfftopic: return "#E67E22"
        case .filler: return "#74B9FF"
        }
    }
}

public enum SponsorActionType: String, Sendable, Codable, CaseIterable, Hashable {
    case skip
    case mute
    case full
    case poi
}

public enum SponsorCategoryBehavior: String, Sendable, Codable, CaseIterable, Hashable {
    case autoSkip = "auto_skip"
    case promptToSkip = "prompt_to_skip"
    case seekbarOnly = "seekbar_only"
    case off

    public var displayName: String {
        switch self {
        case .autoSkip: return "Auto-Skip"
        case .promptToSkip: return "Prompt to Skip"
        case .seekbarOnly: return "Seekbar Only"
        case .off: return "Off"
        }
    }
}

public struct SponsorSegment: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { segmentUUID }
    public var segmentUUID: String
    public var videoId: String
    public var category: SponsorCategory
    public var actionType: SponsorActionType
    public var startSec: Double
    public var endSec: Double
    public var votes: Int

    public init(
        segmentUUID: String,
        videoId: String,
        category: SponsorCategory,
        actionType: SponsorActionType = .skip,
        startSec: Double,
        endSec: Double,
        votes: Int = 0
    ) {
        self.segmentUUID = segmentUUID
        self.videoId = videoId
        self.category = category
        self.actionType = actionType
        self.startSec = startSec
        self.endSec = endSec
        self.votes = votes
    }

    public var durationSec: Double {
        max(0, endSec - startSec)
    }

    /// Whether this segment has a non-empty time span actionable for skip/mute/scrubbar rendering
    /// (excludes unhandled zero-span `.full` and `.poi` markers).
    public var isActionableRange: Bool {
        (actionType == .skip || actionType == .mute)
            && startSec.isFinite
            && endSec.isFinite
            && endSec > startSec
    }
}

/// Persisted SponsorBlock fetch metadata enabling TTL-based re-checks for recent uploads,
/// empty/404 responses, and legacy partial-category caches.
public struct SponsorSegmentFetchMetadata: Sendable, Codable, Equatable, Hashable {
    public var videoId: String
    public var fetchedAt: Int
    public var segmentCount: Int
    public var queriedAllCategories: Bool

    public init(
        videoId: String,
        fetchedAt: Int,
        segmentCount: Int,
        queriedAllCategories: Bool = true
    ) {
        self.videoId = videoId
        self.fetchedAt = fetchedAt
        self.segmentCount = max(0, segmentCount)
        self.queriedAllCategories = queriedAllCategories
    }
}

/// Shared SponsorBlock cache freshness policy used by macOS, tvOS, and EPG scheduling.
public enum SponsorBlockCachePolicy {
    /// Returns `true` when the video's SponsorBlock cache is absent, was fetched with an incomplete
    /// category subset, or has expired based on video age and whether segments were previously found.
    public static func shouldFetch(
        videoPublishedAt: Int,
        cachedSegments: [SponsorSegment],
        metadata: SponsorSegmentFetchMetadata?,
        now: Int
    ) -> Bool {
        guard let metadata else {
            return true
        }
        if !metadata.queriedAllCategories {
            return true
        }
        let ageSinceFetch = max(0, now - metadata.fetchedAt)
        let videoAge = max(0, now - videoPublishedAt)
        if videoPublishedAt > 0 && videoAge < ConfigConstants.sponsorBlockRecentUploadAgeSec {
            return ageSinceFetch >= ConfigConstants.sponsorBlockRecentUploadTTLSec
        }
        let hasActionableSegments = cachedSegments.contains(where: \.isActionableRange)
        if !hasActionableSegments || metadata.segmentCount == 0 {
            return ageSinceFetch >= ConfigConstants.sponsorBlockEmptyCacheTTLSec
        }
        return ageSinceFetch >= ConfigConstants.sponsorBlockPopulatedCacheTTLSec
    }
}

public struct TimeIntervalRange: Sendable, Codable, Equatable, Hashable {
    public var start: Double
    public var end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    public var duration: Double {
        max(0, end - start)
    }
}

public struct SponsorBlockStat: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: Int64 { statId ?? -1 }
    public var statId: Int64?
    public var videoId: String
    public var segmentUUID: String
    public var category: SponsorCategory
    public var savedSec: Double
    public var skippedAt: Int

    public init(
        statId: Int64? = nil,
        videoId: String,
        segmentUUID: String,
        category: SponsorCategory,
        savedSec: Double,
        skippedAt: Int
    ) {
        self.statId = statId
        self.videoId = videoId
        self.segmentUUID = segmentUUID
        self.category = category
        self.savedSec = savedSec
        self.skippedAt = skippedAt
    }
}

public struct SponsorSkipEvent: Sendable, Codable, Equatable, Identifiable {
    public var id: String { "\(segmentUUID)-\(skippedAt)" }
    public var videoId: String
    public var segmentUUID: String
    public var category: SponsorCategory
    public var startSec: Double
    public var endSec: Double
    public var savedSec: Double
    public var skippedAt: Int

    public init(
        videoId: String,
        segmentUUID: String,
        category: SponsorCategory,
        startSec: Double,
        endSec: Double,
        savedSec: Double,
        skippedAt: Int
    ) {
        self.videoId = videoId
        self.segmentUUID = segmentUUID
        self.category = category
        self.startSec = startSec
        self.endSec = endSec
        self.savedSec = savedSec
        self.skippedAt = skippedAt
    }
}

// MARK: - Watch History & EPG Schedule

public enum WatchHistorySource: String, Sendable, Codable, CaseIterable, Hashable {
    case local
    case ytHistorySync = "yt_history_sync"
    case takeout
    case manual
    case tvos
}

public struct WatchHistoryEntry: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { videoId }
    public var videoId: String
    public var watchedAt: Int
    public var progressSec: Int
    public var percentWatched: Int
    public var allowReplay: Bool
    public var source: WatchHistorySource

    public init(
        videoId: String,
        watchedAt: Int,
        progressSec: Int = 0,
        percentWatched: Int = 100,
        allowReplay: Bool = false,
        source: WatchHistorySource
    ) {
        self.videoId = videoId
        self.watchedAt = watchedAt
        self.progressSec = progressSec
        self.percentWatched = percentWatched
        self.allowReplay = allowReplay
        self.source = source
    }

    /// Canonical single-source-of-truth watched-video eligibility rule used across `CandidateFilter`,
    /// `EPGScheduler`, `GuideSnapshotCoordinator`, and `GuideViewModel`.
    public func isConsideredWatched(
        watchedThresholdPct: Int,
        minSeconds: Int = ConfigConstants.watchedMinSeconds
    ) -> Bool {
        guard !allowReplay else { return false }
        switch source {
        case .takeout, .manual:
            return true
        case .ytHistorySync:
            let ytSyncFloor = min(10, watchedThresholdPct)
            return percentWatched >= ytSyncFloor
        case .local, .tvos:
            return percentWatched >= watchedThresholdPct || progressSec >= minSeconds
        }
    }

    /// Convenience overload reading threshold from `CurationSettings`.
    public func isConsideredWatched(settings: CurationSettings) -> Bool {
        isConsideredWatched(
            watchedThresholdPct: settings.watchedThresholdPct,
            minSeconds: ConfigConstants.watchedMinSeconds
        )
    }
}

public struct EPGSlot: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: Int64 { slotId ?? Int64(startTime) }
    public var slotId: Int64?
    public var themeId: String
    public var videoId: String
    public var startTime: Int
    public var endTime: Int
    public var curationScore: Double

    public init(
        slotId: Int64? = nil,
        themeId: String,
        videoId: String,
        startTime: Int,
        endTime: Int,
        curationScore: Double
    ) {
        self.slotId = slotId
        self.themeId = themeId
        self.videoId = videoId
        self.startTime = startTime
        self.endTime = endTime
        self.curationScore = curationScore
    }

    public var durationSec: Int {
        max(0, endTime - startTime)
    }

    public func isAiring(at timestamp: Int) -> Bool {
        startTime <= timestamp && timestamp < endTime
    }
}

public enum SlotProvenanceStyle: String, Sendable, Codable, Hashable {
    case feedSignal = "feed_signal"
    case tagFeed = "tag_feed"
    case localSmartMatch = "local_smart_match"
    case geminiDecision = "gemini_decision"
    case recentUpload = "recent_upload"
}

public struct EnrichedEPGSlot: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { "\(slot.themeId)-\(slot.startTime)-\(slot.videoId)" }
    public var slot: EPGSlot
    public var video: Video
    public var channel: Channel
    public var segments: [SponsorSegment]
    public var provenanceBadge: String?
    public var provenanceDetail: String?
    public var provenanceStyle: SlotProvenanceStyle?

    public init(
        slot: EPGSlot,
        video: Video,
        channel: Channel,
        segments: [SponsorSegment] = [],
        provenanceBadge: String? = nil,
        provenanceDetail: String? = nil,
        provenanceStyle: SlotProvenanceStyle? = nil
    ) {
        self.slot = slot
        self.video = video
        self.channel = channel
        self.segments = segments
        self.provenanceBadge = provenanceBadge
        self.provenanceDetail = provenanceDetail
        self.provenanceStyle = provenanceStyle
    }
}

// MARK: - Settings & Curation Preferences

public enum RecencyWindow: String, Sendable, Codable, CaseIterable, Hashable {
    case pastWeek = "7d"
    case pastMonth = "30d"
    case past6Months = "180d"
    case pastYear = "365d"
    case allTime = "all_time"

    public var displayName: String {
        switch self {
        case .pastWeek: return "Past Week"
        case .pastMonth: return "Past Month"
        case .past6Months: return "Past 6 Months"
        case .pastYear: return "Past Year"
        case .allTime: return "Anytime Classic"
        }
    }

    public var durationSeconds: Int? {
        switch self {
        case .pastWeek: return 7 * 86_400
        case .pastMonth: return 30 * 86_400
        case .past6Months: return 180 * 86_400
        case .pastYear: return 365 * 86_400
        case .allTime: return nil
        }
    }

    /// Half-life tau in days equals half of the active recency window (default 365 days for all_time).
    public var halfLifeDays: Double {
        switch self {
        case .pastWeek: return 3.5
        case .pastMonth: return 15.0
        case .past6Months: return 90.0
        case .pastYear: return 182.5
        case .allTime: return 365.0
        }
    }

    public var nextWiderTier: RecencyWindow? {
        switch self {
        case .pastWeek: return .pastMonth
        case .pastMonth: return .past6Months
        case .past6Months: return .pastYear
        case .pastYear: return .allTime
        case .allTime: return nil
        }
    }
}

public enum ViewPriorityLevel: Int, Sendable, Codable, CaseIterable, Hashable {
    case off = 0
    case low = 1
    case medium = 2
    case high = 3
    case maximum = 4

    public var weight: Double {
        Double(rawValue) * 0.5
    }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .low: return "Low Priority"
        case .medium: return "Balanced"
        case .high: return "High Priority"
        case .maximum: return "Maximum Priority"
        }
    }
}

public enum AudioNormalizationMode: String, Sendable, Codable, CaseIterable, Hashable {
    case off
    case standardBroadcast = "standard_broadcast"
    case lateNightBoost = "late_night_boost"
    case attenuateOnly = "attenuate_only"

    public var targetLUFS: Double {
        switch self {
        case .off: return -16.0
        case .standardBroadcast, .attenuateOnly: return ConfigConstants.audioNormTargetLUFS
        case .lateNightBoost: return ConfigConstants.audioNormNightTargetLUFS
        }
    }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .standardBroadcast: return "Standard Broadcast (-16 LUFS)"
        case .lateNightBoost: return "Late Night Boost (-14 LUFS)"
        case .attenuateOnly: return "Attenuate Only (Preserve Dynamics)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .off: return "Off"
        case .standardBroadcast: return "Norm ON"
        case .lateNightBoost: return "Night"
        case .attenuateOnly: return "Atten"
        }
    }

    /// Quick cycle for `Shift + A` and Hover HUD toggle (`-16 LUFS` -> `Night` -> `Off`).
    public var nextQuickToggle: AudioNormalizationMode {
        switch self {
        case .standardBroadcast: return .lateNightBoost
        case .lateNightBoost: return .off
        case .off, .attenuateOnly: return .standardBroadcast
        }
    }
}

/// Real-time AI speech restoration & noise reduction mode (macOS CoreAudio DSP with Apple's
/// on-device neural `AUSoundIsolation` + 5-band speech restoration EQ).
public enum SpeechEnhancementMode: String, Sendable, Codable, CaseIterable, Hashable, Identifiable {
    case off
    case voiceIsolation = "voice_isolation"
    case dialogueClarity = "dialogue_clarity"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .voiceIsolation: return "Voice Clean (AI Noise Reduction)"
        case .dialogueClarity: return "Dialogue Clarity (Interrogation / Room Mic Boost)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .off: return "Voice AI"
        case .voiceIsolation: return "Voice Clean"
        case .dialogueClarity: return "Dialogue AI"
        }
    }

    public var subtitle: String {
        switch self {
        case .off:
            return "Natural unmodified audio spectrum."
        case .voiceIsolation:
            return "Apple on-device ML voice isolation (60%) with gentle rumble cut and presence lift."
        case .dialogueClarity:
            return "Aggressive ML voice isolation (85%) + 5-band speech restoration EQ (cuts HVAC hum, room mud & hiss; boosts whispered dialogue)."
        }
    }

    /// Wet/dry mix percentage (`0...100`) for Apple's `AUSoundIsolation` neural Audio Unit.
    public var soundIsolationWetDryPercent: Float {
        switch self {
        case .off: return 0.0
        case .voiceIsolation: return 60.0
        case .dialogueClarity: return 85.0
        }
    }

    public var nextToggle: SpeechEnhancementMode {
        switch self {
        case .off: return .dialogueClarity
        case .dialogueClarity: return .voiceIsolation
        case .voiceIsolation: return .off
        }
    }
}

public enum VideoQualityPreference: String, Sendable, Codable, CaseIterable, Hashable {
    case hd1080Premium = "hd1080_premium"
    case hd1440 = "hd1440"
    case hd2160 = "hd2160"

    public var youtubeQualityToken: String {
        switch self {
        case .hd1080Premium: return "hd1080"
        case .hd1440: return "hd1440"
        case .hd2160: return "hd2160"
        }
    }

    public var prefersEnhancedBitrate: Bool {
        self == .hd1080Premium
    }

    public var displayName: String {
        switch self {
        case .hd1080Premium: return "1080p Enhanced Bitrate (YouTube Premium)"
        case .hd1440: return "1440p QHD"
        case .hd2160: return "2160p 4K"
        }
    }
}

/// Preferred video language filter applied across EPG candidate selection, smart routing, and discovery feeds.
public enum VideoLanguagePreference: String, Sendable, Codable, CaseIterable, Hashable, Identifiable {
    case any = "any"
    case english = "en"
    case spanish = "es"
    case french = "fr"
    case german = "de"
    case portuguese = "pt"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case chinese = "zh"
    case hindi = "hi"
    case russian = "ru"
    case arabic = "ar"
    case dutch = "nl"
    case polish = "pl"
    case turkish = "tr"
    case swedish = "sv"

    public var id: String { rawValue }

    /// Primary ISO-639-1 language code, or `nil` when `.any` (all languages allowed).
    public var isoCode: String? {
        self == .any ? nil : rawValue
    }

    public var displayName: String {
        switch self {
        case .any: return "All Languages"
        case .english: return "English"
        case .spanish: return "Spanish (Español)"
        case .french: return "French (Français)"
        case .german: return "German (Deutsch)"
        case .portuguese: return "Portuguese (Português)"
        case .italian: return "Italian (Italiano)"
        case .japanese: return "Japanese (日本語)"
        case .korean: return "Korean (한국어)"
        case .chinese: return "Chinese (中文)"
        case .hindi: return "Hindi (हिन्दी)"
        case .russian: return "Russian (Русский)"
        case .arabic: return "Arabic (العربية)"
        case .dutch: return "Dutch (Nederlands)"
        case .polish: return "Polish (Polski)"
        case .turkish: return "Turkish (Türkçe)"
        case .swedish: return "Swedish (Svenska)"
        }
    }

    public var englishName: String {
        switch self {
        case .any: return "Any"
        case .english: return "English"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .german: return "German"
        case .portuguese: return "Portuguese"
        case .italian: return "Italian"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .chinese: return "Chinese"
        case .hindi: return "Hindi"
        case .russian: return "Russian"
        case .arabic: return "Arabic"
        case .dutch: return "Dutch"
        case .polish: return "Polish"
        case .turkish: return "Turkish"
        case .swedish: return "Swedish"
        }
    }

    public var usesLatinScript: Bool {
        switch self {
        case .english, .spanish, .french, .german, .portuguese, .italian, .dutch, .polish, .turkish, .swedish:
            return true
        case .any, .japanese, .korean, .chinese, .hindi, .russian, .arabic:
            return false
        }
    }
}

public enum ChannelTuningMode: String, Sendable, Codable, CaseIterable, Hashable {
    case startFromBeginning = "start_from_zero"
    case syncToLiveClock = "sync_to_live_clock"

    public var displayName: String {
        switch self {
        case .startFromBeginning: return "Start from 0:00"
        case .syncToLiveClock: return "Sync to Live Guide Clock"
        }
    }
}

public struct CurationSettings: Sendable, Codable, Equatable, Hashable {
    public var doNotReplayWatched: Bool
    public var recordWatchHistory: Bool
    public var watchedThresholdPct: Int
    public var viewPriority: ViewPriorityLevel
    public var preferSubscribedRatio: Double
    public var dynamicCreatorVariety: Bool
    public var recencyWindow: RecencyWindow
    public var defaultQuality: VideoQualityPreference
    public var audioNormalizationMode: AudioNormalizationMode
    public var speechEnhancementMode: SpeechEnhancementMode
    public var perThemeAudioOverrides: [String: AudioNormalizationMode]
    public var launchFullScreenOnSelect: Bool
    public var continuousPlay: Bool
    public var channelTuningMode: ChannelTuningMode
    public var sponsorBlockEnabled: Bool
    public var sponsorBlockCategoryRules: [SponsorCategory: SponsorCategoryBehavior]
    public var rssPollIntervalSec: Int
    public var epgZoomPointsPerMinute: Double
    public var launchAtLogin: Bool
    public var cloudKitSyncEnabled: Bool
    public var syncAuthSessionsViaICloud: Bool
    public var resumePartiallyWatchedVideos: Bool
    public var skipEndScreenEnabled: Bool
    public var skipEndScreenLeadSeconds: Int
    public var skipEndScreenLeadMs: Int
    public var maxNormalizationBoostDb: Double
    public var syncYouTubeHomeFeed: Bool
    public var syncWatchLaterFeed: Bool
    public var harvestUpNextRecommendations: Bool
    public var autoRouteFeedVideosToThemes: Bool
    public var personalizationStrength: Double
    public var pollImplicitFavoriteCreators: Bool
    /// Strictly optional: OFF by default. Never stores the API key (key stays local in `GeminiAPIKeyStore`).
    public var geminiDecisionsEnabled: Bool
    public var geminiDecisionsModel: String
    public var geminiRoutingMode: GeminiRoutingMode
    public var geminiMinProbability: Double
    public var geminiQualityFilterEnabled: Bool
    public var geminiIncludeThumbnails: Bool
    public var geminiDailyRequestBudget: Int
    public var geminiDailyCostCapUSD: Double
    public var geminiMaxCandidatesPerRun: Int
    public var preferredVideoLanguage: VideoLanguagePreference
    public var avoidDuplicateStoriesSameDay: Bool
    public var filterSyntheticAndFakeStories: Bool
    public var avoidLivestreamsAndReplays: Bool
    /// Explicit per-channel frequency-reduction levels (`1...3`) triggered via "Show Less from This Channel".
    public var channelShowLessLevels: [String: Int]

    /// Default end-screen skip lead time in milliseconds (400 ms trims only the final fraction of a second).
    public static let defaultSkipEndScreenLeadMs: Int = 400
    public static let minSkipEndScreenLeadMs: Int = 100
    public static let maxSkipEndScreenLeadMs: Int = 15_000

    public static let defaultSponsorBlockRules: [SponsorCategory: SponsorCategoryBehavior] = [
        .sponsor: .autoSkip,
        .selfpromo: .autoSkip,
        .interaction: .seekbarOnly,
        .intro: .autoSkip,
        .outro: .autoSkip,
        .preview: .seekbarOnly,
        .musicOfftopic: .promptToSkip,
        .filler: .seekbarOnly
    ]

    public init(
        doNotReplayWatched: Bool = true,
        recordWatchHistory: Bool = true,
        watchedThresholdPct: Int = ConfigConstants.watchedProgressThresholdPct,
        viewPriority: ViewPriorityLevel = .high,
        preferSubscribedRatio: Double = 0.80,
        dynamicCreatorVariety: Bool = true,
        recencyWindow: RecencyWindow = .past6Months,
        defaultQuality: VideoQualityPreference = .hd1080Premium,
        audioNormalizationMode: AudioNormalizationMode = .standardBroadcast,
        speechEnhancementMode: SpeechEnhancementMode = .off,
        perThemeAudioOverrides: [String: AudioNormalizationMode] = [:],
        launchFullScreenOnSelect: Bool = false,
        continuousPlay: Bool = true,
        channelTuningMode: ChannelTuningMode = .syncToLiveClock,
        sponsorBlockEnabled: Bool = true,
        sponsorBlockCategoryRules: [SponsorCategory: SponsorCategoryBehavior] = CurationSettings.defaultSponsorBlockRules,
        rssPollIntervalSec: Int = ConfigConstants.rssPollIntervalSec,
        epgZoomPointsPerMinute: Double = ConfigConstants.defaultEPGZoomPointsPerMinute,
        launchAtLogin: Bool = false,
        cloudKitSyncEnabled: Bool = true,
        syncAuthSessionsViaICloud: Bool = false,
        resumePartiallyWatchedVideos: Bool = true,
        skipEndScreenEnabled: Bool = true,
        skipEndScreenLeadSeconds: Int? = nil,
        skipEndScreenLeadMs: Int? = nil,
        maxNormalizationBoostDb: Double = 6.0,
        syncYouTubeHomeFeed: Bool = true,
        syncWatchLaterFeed: Bool = true,
        harvestUpNextRecommendations: Bool = true,
        autoRouteFeedVideosToThemes: Bool = true,
        personalizationStrength: Double = 0.70,
        pollImplicitFavoriteCreators: Bool = true,
        geminiDecisionsEnabled: Bool = false,
        geminiDecisionsModel: String = ConfigConstants.geminiDefaultModel,
        geminiRoutingMode: GeminiRoutingMode = .hybrid,
        geminiMinProbability: Double = ConfigConstants.geminiDefaultMinProbability,
        geminiQualityFilterEnabled: Bool = true,
        geminiIncludeThumbnails: Bool = false,
        geminiDailyRequestBudget: Int = ConfigConstants.geminiDefaultDailyRequestBudget,
        geminiDailyCostCapUSD: Double = ConfigConstants.geminiDefaultDailyCostCapUSD,
        geminiMaxCandidatesPerRun: Int = ConfigConstants.geminiDefaultMaxCandidatesPerRun,
        preferredVideoLanguage: VideoLanguagePreference = .any,
        avoidDuplicateStoriesSameDay: Bool = true,
        filterSyntheticAndFakeStories: Bool = true,
        avoidLivestreamsAndReplays: Bool = true,
        channelShowLessLevels: [String: Int] = [:]
    ) {
        self.doNotReplayWatched = doNotReplayWatched
        self.recordWatchHistory = recordWatchHistory
        self.watchedThresholdPct = min(100, max(5, watchedThresholdPct))
        self.viewPriority = viewPriority
        let safeRatio = preferSubscribedRatio.isFinite ? preferSubscribedRatio : 0.80
        self.preferSubscribedRatio = min(1.0, max(0.0, safeRatio))
        self.dynamicCreatorVariety = dynamicCreatorVariety
        self.recencyWindow = recencyWindow
        self.defaultQuality = defaultQuality
        self.audioNormalizationMode = audioNormalizationMode
        self.speechEnhancementMode = speechEnhancementMode
        self.perThemeAudioOverrides = perThemeAudioOverrides
        self.launchFullScreenOnSelect = launchFullScreenOnSelect
        self.continuousPlay = continuousPlay
        self.channelTuningMode = channelTuningMode
        self.sponsorBlockEnabled = sponsorBlockEnabled
        self.sponsorBlockCategoryRules = sponsorBlockCategoryRules
        self.rssPollIntervalSec = min(86_400, max(60, rssPollIntervalSec))
        let safeZoom = epgZoomPointsPerMinute.isFinite ? epgZoomPointsPerMinute : ConfigConstants.defaultEPGZoomPointsPerMinute
        self.epgZoomPointsPerMinute = min(ConfigConstants.maxEPGZoomPointsPerMinute, max(ConfigConstants.minEPGZoomPointsPerMinute, safeZoom))
        self.launchAtLogin = launchAtLogin
        self.cloudKitSyncEnabled = cloudKitSyncEnabled
        self.syncAuthSessionsViaICloud = syncAuthSessionsViaICloud
        self.resumePartiallyWatchedVideos = resumePartiallyWatchedVideos
        self.skipEndScreenEnabled = skipEndScreenEnabled
        let resolvedLeadMs: Int
        if let skipEndScreenLeadMs {
            resolvedLeadMs = skipEndScreenLeadMs
        } else if let skipEndScreenLeadSeconds {
            let safeSec = min(15, max(0, skipEndScreenLeadSeconds))
            resolvedLeadMs = safeSec * 1000
        } else {
            resolvedLeadMs = Self.defaultSkipEndScreenLeadMs
        }
        self.skipEndScreenLeadMs = min(Self.maxSkipEndScreenLeadMs, max(Self.minSkipEndScreenLeadMs, resolvedLeadMs))
        let resolvedLeadSec = skipEndScreenLeadSeconds ?? max(1, Int((Double(self.skipEndScreenLeadMs) / 1000.0).rounded()))
        self.skipEndScreenLeadSeconds = min(15, max(1, resolvedLeadSec))
        let safeMaxBoost = maxNormalizationBoostDb.isFinite ? maxNormalizationBoostDb : 6.0
        self.maxNormalizationBoostDb = min(ConfigConstants.audioNormMaxMakeupGainDb, max(0.0, safeMaxBoost))
        self.syncYouTubeHomeFeed = syncYouTubeHomeFeed
        self.syncWatchLaterFeed = syncWatchLaterFeed
        self.harvestUpNextRecommendations = harvestUpNextRecommendations
        self.autoRouteFeedVideosToThemes = autoRouteFeedVideosToThemes
        let safePersonalization = personalizationStrength.isFinite ? personalizationStrength : 0.70
        self.personalizationStrength = min(1.0, max(0.0, safePersonalization))
        self.pollImplicitFavoriteCreators = pollImplicitFavoriteCreators
        self.geminiDecisionsEnabled = geminiDecisionsEnabled
        let trimmedModel = geminiDecisionsModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.geminiDecisionsModel = trimmedModel.isEmpty ? ConfigConstants.geminiDefaultModel : trimmedModel
        self.geminiRoutingMode = geminiRoutingMode
        let safeGeminiProb = geminiMinProbability.isFinite ? geminiMinProbability : ConfigConstants.geminiDefaultMinProbability
        self.geminiMinProbability = min(0.95, max(0.50, safeGeminiProb))
        self.geminiQualityFilterEnabled = geminiQualityFilterEnabled
        self.geminiIncludeThumbnails = geminiIncludeThumbnails
        self.geminiDailyRequestBudget = min(5_000, max(10, geminiDailyRequestBudget))
        self.geminiDailyCostCapUSD = geminiDailyCostCapUSD.isFinite
            ? min(50.0, max(0.0, geminiDailyCostCapUSD))
            : ConfigConstants.geminiDefaultDailyCostCapUSD
        self.geminiMaxCandidatesPerRun = min(200, max(10, geminiMaxCandidatesPerRun))
        self.preferredVideoLanguage = preferredVideoLanguage
        self.avoidDuplicateStoriesSameDay = avoidDuplicateStoriesSameDay
        self.filterSyntheticAndFakeStories = filterSyntheticAndFakeStories
        self.avoidLivestreamsAndReplays = avoidLivestreamsAndReplays
        self.channelShowLessLevels = Self.normalizedShowLessLevels(channelShowLessLevels)
    }

    public static func normalizedShowLessLevels(_ raw: [String: Int]) -> [String: Int] {
        var result: [String: Int] = [:]
        result.reserveCapacity(raw.count)
        for (channelId, level) in raw {
            let trimmed = channelId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, level > 0 else { continue }
            result[trimmed] = min(ConfigConstants.showLessMaxLevel, level)
        }
        return result
    }

    public func showLessLevel(for channelId: String) -> Int {
        min(ConfigConstants.showLessMaxLevel, max(0, channelShowLessLevels[channelId] ?? 0))
    }

    private enum CodingKeys: String, CodingKey {
        case doNotReplayWatched
        case recordWatchHistory
        case watchedThresholdPct
        case viewPriority
        case preferSubscribedRatio
        case dynamicCreatorVariety
        case recencyWindow
        case defaultQuality
        case audioNormalizationMode
        case speechEnhancementMode
        case perThemeAudioOverrides
        case launchFullScreenOnSelect
        case continuousPlay
        case channelTuningMode
        case sponsorBlockEnabled
        case sponsorBlockCategoryRules
        case rssPollIntervalSec
        case epgZoomPointsPerMinute
        case launchAtLogin
        case cloudKitSyncEnabled
        case syncAuthSessionsViaICloud
        case resumePartiallyWatchedVideos
        case skipEndScreenEnabled
        case skipEndScreenLeadSeconds
        case skipEndScreenLeadMs
        case maxNormalizationBoostDb
        case syncYouTubeHomeFeed
        case syncWatchLaterFeed
        case harvestUpNextRecommendations
        case autoRouteFeedVideosToThemes
        case personalizationStrength
        case pollImplicitFavoriteCreators
        case geminiDecisionsEnabled
        case geminiDecisionsModel
        case geminiRoutingMode
        case geminiMinProbability
        case geminiQualityFilterEnabled
        case geminiIncludeThumbnails
        case geminiDailyRequestBudget
        case geminiDailyCostCapUSD
        case geminiMaxCandidatesPerRun
        case preferredVideoLanguage
        case avoidDuplicateStoriesSameDay
        case filterSyntheticAndFakeStories
        case avoidLivestreamsAndReplays
        case channelShowLessLevels
    }

    private static func decodeLossyEnum<E: RawRepresentable>(
        _ type: E.Type,
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        default fallback: E
    ) -> E where E.RawValue == String {
        guard container.contains(key) else { return fallback }
        guard let raw = try? container.decodeIfPresent(String.self, forKey: key),
              let parsed = E(rawValue: raw) else {
            return fallback
        }
        return parsed
    }

    private static func decodeLossyIntEnum<E: RawRepresentable>(
        _ type: E.Type,
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
        default fallback: E
    ) -> E where E.RawValue == Int {
        guard container.contains(key) else { return fallback }
        guard let raw = try? container.decodeIfPresent(Int.self, forKey: key),
              let parsed = E(rawValue: raw) else {
            return fallback
        }
        return parsed
    }

    private static func decodeLossyAudioOverrides(
        from container: KeyedDecodingContainer<CodingKeys>,
        default fallback: [String: AudioNormalizationMode]
    ) -> [String: AudioNormalizationMode] {
        guard container.contains(.perThemeAudioOverrides) else { return fallback }
        guard let rawMap = try? container.decodeIfPresent([String: String].self, forKey: .perThemeAudioOverrides) else {
            return fallback
        }
        var result: [String: AudioNormalizationMode] = [:]
        result.reserveCapacity(rawMap.count)
        for (themeId, rawMode) in rawMap {
            if let mode = AudioNormalizationMode(rawValue: rawMode) {
                result[themeId] = mode
            }
        }
        return result
    }

    private static func decodeLossySponsorBlockRules(
        from container: KeyedDecodingContainer<CodingKeys>,
        default fallback: [SponsorCategory: SponsorCategoryBehavior]
    ) -> [SponsorCategory: SponsorCategoryBehavior] {
        guard container.contains(.sponsorBlockCategoryRules) else { return fallback }
        // Support both flat alternating JSON array (Swift's default `[Enum: Enum]` wire format)
        // and JSON object `[String: String]`, skipping any unknown future enum cases cleanly.
        if let flatPairs = try? container.decodeIfPresent([String].self, forKey: .sponsorBlockCategoryRules) {
            var rules: [SponsorCategory: SponsorCategoryBehavior] = [:]
            var idx = 0
            while idx + 1 < flatPairs.count {
                if let category = SponsorCategory(rawValue: flatPairs[idx]),
                   let behavior = SponsorCategoryBehavior(rawValue: flatPairs[idx + 1]) {
                    rules[category] = behavior
                }
                idx += 2
            }
            return rules
        }
        if let rawDict = try? container.decodeIfPresent([String: String].self, forKey: .sponsorBlockCategoryRules) {
            var rules: [SponsorCategory: SponsorCategoryBehavior] = [:]
            for (rawCat, rawBehavior) in rawDict {
                if let category = SponsorCategory(rawValue: rawCat),
                   let behavior = SponsorCategoryBehavior(rawValue: rawBehavior) {
                    rules[category] = behavior
                }
            }
            return rules
        }
        return fallback
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = CurationSettings()
        self.doNotReplayWatched = try container.decodeIfPresent(Bool.self, forKey: .doNotReplayWatched) ?? defaults.doNotReplayWatched
        self.recordWatchHistory = try container.decodeIfPresent(Bool.self, forKey: .recordWatchHistory) ?? defaults.recordWatchHistory
        let rawThreshold = try container.decodeIfPresent(Int.self, forKey: .watchedThresholdPct) ?? defaults.watchedThresholdPct
        self.watchedThresholdPct = min(100, max(5, rawThreshold))
        self.viewPriority = Self.decodeLossyIntEnum(ViewPriorityLevel.self, from: container, forKey: .viewPriority, default: defaults.viewPriority)
        let ratio = try container.decodeIfPresent(Double.self, forKey: .preferSubscribedRatio) ?? defaults.preferSubscribedRatio
        self.preferSubscribedRatio = ratio.isFinite ? min(1.0, max(0.0, ratio)) : defaults.preferSubscribedRatio
        self.dynamicCreatorVariety = try container.decodeIfPresent(Bool.self, forKey: .dynamicCreatorVariety) ?? defaults.dynamicCreatorVariety
        self.recencyWindow = Self.decodeLossyEnum(RecencyWindow.self, from: container, forKey: .recencyWindow, default: defaults.recencyWindow)
        self.defaultQuality = Self.decodeLossyEnum(VideoQualityPreference.self, from: container, forKey: .defaultQuality, default: defaults.defaultQuality)
        self.audioNormalizationMode = Self.decodeLossyEnum(
            AudioNormalizationMode.self,
            from: container,
            forKey: .audioNormalizationMode,
            default: defaults.audioNormalizationMode
        )
        self.speechEnhancementMode = Self.decodeLossyEnum(
            SpeechEnhancementMode.self,
            from: container,
            forKey: .speechEnhancementMode,
            default: defaults.speechEnhancementMode
        )
        self.perThemeAudioOverrides = Self.decodeLossyAudioOverrides(from: container, default: defaults.perThemeAudioOverrides)
        self.launchFullScreenOnSelect = try container.decodeIfPresent(Bool.self, forKey: .launchFullScreenOnSelect) ?? defaults.launchFullScreenOnSelect
        self.continuousPlay = try container.decodeIfPresent(Bool.self, forKey: .continuousPlay) ?? defaults.continuousPlay
        self.channelTuningMode = Self.decodeLossyEnum(ChannelTuningMode.self, from: container, forKey: .channelTuningMode, default: defaults.channelTuningMode)
        self.sponsorBlockEnabled = try container.decodeIfPresent(Bool.self, forKey: .sponsorBlockEnabled) ?? defaults.sponsorBlockEnabled
        self.sponsorBlockCategoryRules = Self.decodeLossySponsorBlockRules(from: container, default: defaults.sponsorBlockCategoryRules)
        let rawPoll = try container.decodeIfPresent(Int.self, forKey: .rssPollIntervalSec) ?? defaults.rssPollIntervalSec
        self.rssPollIntervalSec = min(86_400, max(60, rawPoll))
        let rawZoom = try container.decodeIfPresent(Double.self, forKey: .epgZoomPointsPerMinute) ?? defaults.epgZoomPointsPerMinute
        self.epgZoomPointsPerMinute = rawZoom.isFinite
            ? min(ConfigConstants.maxEPGZoomPointsPerMinute, max(ConfigConstants.minEPGZoomPointsPerMinute, rawZoom))
            : defaults.epgZoomPointsPerMinute
        self.launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        self.cloudKitSyncEnabled = try container.decodeIfPresent(Bool.self, forKey: .cloudKitSyncEnabled) ?? defaults.cloudKitSyncEnabled
        self.syncAuthSessionsViaICloud = try container.decodeIfPresent(Bool.self, forKey: .syncAuthSessionsViaICloud) ?? defaults.syncAuthSessionsViaICloud
        self.resumePartiallyWatchedVideos = try container.decodeIfPresent(Bool.self, forKey: .resumePartiallyWatchedVideos) ?? defaults.resumePartiallyWatchedVideos
        self.skipEndScreenEnabled = try container.decodeIfPresent(Bool.self, forKey: .skipEndScreenEnabled) ?? defaults.skipEndScreenEnabled
        if let rawLeadMs = try container.decodeIfPresent(Int.self, forKey: .skipEndScreenLeadMs) {
            self.skipEndScreenLeadMs = min(Self.maxSkipEndScreenLeadMs, max(Self.minSkipEndScreenLeadMs, rawLeadMs))
            let rawLeadSec = try container.decodeIfPresent(Int.self, forKey: .skipEndScreenLeadSeconds)
                ?? max(1, Int((Double(self.skipEndScreenLeadMs) / 1000.0).rounded()))
            self.skipEndScreenLeadSeconds = min(15, max(1, rawLeadSec))
        } else {
            // Migrate legacy settings JSON (which stored the old 5s default without millisecond precision)
            // cleanly to the default millisecond lead so videos no longer lose their final seconds.
            self.skipEndScreenLeadMs = Self.defaultSkipEndScreenLeadMs
            self.skipEndScreenLeadSeconds = 1
        }
        let rawMaxBoost = try container.decodeIfPresent(Double.self, forKey: .maxNormalizationBoostDb) ?? defaults.maxNormalizationBoostDb
        self.maxNormalizationBoostDb = rawMaxBoost.isFinite
            ? min(ConfigConstants.audioNormMaxMakeupGainDb, max(0.0, rawMaxBoost))
            : defaults.maxNormalizationBoostDb
        self.syncYouTubeHomeFeed = try container.decodeIfPresent(Bool.self, forKey: .syncYouTubeHomeFeed) ?? defaults.syncYouTubeHomeFeed
        self.syncWatchLaterFeed = try container.decodeIfPresent(Bool.self, forKey: .syncWatchLaterFeed) ?? defaults.syncWatchLaterFeed
        self.harvestUpNextRecommendations = try container.decodeIfPresent(Bool.self, forKey: .harvestUpNextRecommendations) ?? defaults.harvestUpNextRecommendations
        self.autoRouteFeedVideosToThemes = try container.decodeIfPresent(Bool.self, forKey: .autoRouteFeedVideosToThemes) ?? defaults.autoRouteFeedVideosToThemes
        let rawPersonalization = try container.decodeIfPresent(Double.self, forKey: .personalizationStrength) ?? defaults.personalizationStrength
        self.personalizationStrength = rawPersonalization.isFinite
            ? min(1.0, max(0.0, rawPersonalization))
            : defaults.personalizationStrength
        self.pollImplicitFavoriteCreators = try container.decodeIfPresent(Bool.self, forKey: .pollImplicitFavoriteCreators) ?? defaults.pollImplicitFavoriteCreators
        self.geminiDecisionsEnabled = try container.decodeIfPresent(Bool.self, forKey: .geminiDecisionsEnabled) ?? defaults.geminiDecisionsEnabled
        let rawModel = (try container.decodeIfPresent(String.self, forKey: .geminiDecisionsModel) ?? defaults.geminiDecisionsModel)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.geminiDecisionsModel = rawModel.isEmpty ? defaults.geminiDecisionsModel : rawModel
        self.geminiRoutingMode = Self.decodeLossyEnum(
            GeminiRoutingMode.self,
            from: container,
            forKey: .geminiRoutingMode,
            default: defaults.geminiRoutingMode
        )
        let rawGeminiProb = try container.decodeIfPresent(Double.self, forKey: .geminiMinProbability) ?? defaults.geminiMinProbability
        self.geminiMinProbability = rawGeminiProb.isFinite ? min(0.95, max(0.50, rawGeminiProb)) : defaults.geminiMinProbability
        self.geminiQualityFilterEnabled = try container.decodeIfPresent(Bool.self, forKey: .geminiQualityFilterEnabled) ?? defaults.geminiQualityFilterEnabled
        self.geminiIncludeThumbnails = try container.decodeIfPresent(Bool.self, forKey: .geminiIncludeThumbnails) ?? defaults.geminiIncludeThumbnails
        let rawGeminiBudget = try container.decodeIfPresent(Int.self, forKey: .geminiDailyRequestBudget) ?? defaults.geminiDailyRequestBudget
        self.geminiDailyRequestBudget = min(5_000, max(10, rawGeminiBudget))
        let rawGeminiCostCap = try container.decodeIfPresent(Double.self, forKey: .geminiDailyCostCapUSD) ?? defaults.geminiDailyCostCapUSD
        self.geminiDailyCostCapUSD = rawGeminiCostCap.isFinite ? min(50.0, max(0.0, rawGeminiCostCap)) : defaults.geminiDailyCostCapUSD
        let rawGeminiMaxCandidates = try container.decodeIfPresent(Int.self, forKey: .geminiMaxCandidatesPerRun) ?? defaults.geminiMaxCandidatesPerRun
        self.geminiMaxCandidatesPerRun = min(200, max(10, rawGeminiMaxCandidates))
        self.preferredVideoLanguage = Self.decodeLossyEnum(
            VideoLanguagePreference.self,
            from: container,
            forKey: .preferredVideoLanguage,
            default: defaults.preferredVideoLanguage
        )
        self.avoidDuplicateStoriesSameDay = try container.decodeIfPresent(Bool.self, forKey: .avoidDuplicateStoriesSameDay) ?? defaults.avoidDuplicateStoriesSameDay
        self.filterSyntheticAndFakeStories = try container.decodeIfPresent(Bool.self, forKey: .filterSyntheticAndFakeStories) ?? defaults.filterSyntheticAndFakeStories
        self.avoidLivestreamsAndReplays = try container.decodeIfPresent(Bool.self, forKey: .avoidLivestreamsAndReplays) ?? defaults.avoidLivestreamsAndReplays
        let rawShowLess = (try? container.decodeIfPresent([String: Int].self, forKey: .channelShowLessLevels)) ?? defaults.channelShowLessLevels
        self.channelShowLessLevels = Self.normalizedShowLessLevels(rawShowLess)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(doNotReplayWatched, forKey: .doNotReplayWatched)
        try container.encode(recordWatchHistory, forKey: .recordWatchHistory)
        try container.encode(watchedThresholdPct, forKey: .watchedThresholdPct)
        try container.encode(viewPriority, forKey: .viewPriority)
        try container.encode(preferSubscribedRatio, forKey: .preferSubscribedRatio)
        try container.encode(dynamicCreatorVariety, forKey: .dynamicCreatorVariety)
        try container.encode(recencyWindow, forKey: .recencyWindow)
        try container.encode(defaultQuality, forKey: .defaultQuality)
        try container.encode(audioNormalizationMode, forKey: .audioNormalizationMode)
        try container.encode(speechEnhancementMode, forKey: .speechEnhancementMode)
        try container.encode(perThemeAudioOverrides, forKey: .perThemeAudioOverrides)
        try container.encode(launchFullScreenOnSelect, forKey: .launchFullScreenOnSelect)
        try container.encode(continuousPlay, forKey: .continuousPlay)
        try container.encode(channelTuningMode, forKey: .channelTuningMode)
        try container.encode(sponsorBlockEnabled, forKey: .sponsorBlockEnabled)
        // Encode deterministically sorted by SponsorCategory.rawValue as an alternating
        // [category, behavior] JSON array so output is byte-for-byte stable across runs
        // and 100% wire-compatible with older Swift Dictionary Codable builds.
        let sortedRules = sponsorBlockCategoryRules.sorted { $0.key.rawValue < $1.key.rawValue }
        var flatRules: [String] = []
        flatRules.reserveCapacity(sortedRules.count * 2)
        for (category, behavior) in sortedRules {
            flatRules.append(category.rawValue)
            flatRules.append(behavior.rawValue)
        }
        try container.encode(flatRules, forKey: .sponsorBlockCategoryRules)
        try container.encode(rssPollIntervalSec, forKey: .rssPollIntervalSec)
        try container.encode(epgZoomPointsPerMinute, forKey: .epgZoomPointsPerMinute)
        try container.encode(launchAtLogin, forKey: .launchAtLogin)
        try container.encode(cloudKitSyncEnabled, forKey: .cloudKitSyncEnabled)
        try container.encode(syncAuthSessionsViaICloud, forKey: .syncAuthSessionsViaICloud)
        try container.encode(resumePartiallyWatchedVideos, forKey: .resumePartiallyWatchedVideos)
        try container.encode(skipEndScreenEnabled, forKey: .skipEndScreenEnabled)
        try container.encode(skipEndScreenLeadSeconds, forKey: .skipEndScreenLeadSeconds)
        try container.encode(skipEndScreenLeadMs, forKey: .skipEndScreenLeadMs)
        try container.encode(maxNormalizationBoostDb, forKey: .maxNormalizationBoostDb)
        try container.encode(syncYouTubeHomeFeed, forKey: .syncYouTubeHomeFeed)
        try container.encode(syncWatchLaterFeed, forKey: .syncWatchLaterFeed)
        try container.encode(harvestUpNextRecommendations, forKey: .harvestUpNextRecommendations)
        try container.encode(autoRouteFeedVideosToThemes, forKey: .autoRouteFeedVideosToThemes)
        try container.encode(personalizationStrength, forKey: .personalizationStrength)
        try container.encode(pollImplicitFavoriteCreators, forKey: .pollImplicitFavoriteCreators)
        // Omit v1.2+ optional curation & Gemini fields when at their default values to preserve
        // byte-identical CloudSync v1 payload hashes across untouched settings.
        let defaults = CurationSettings()
        if geminiDecisionsEnabled != defaults.geminiDecisionsEnabled {
            try container.encode(geminiDecisionsEnabled, forKey: .geminiDecisionsEnabled)
        }
        if geminiDecisionsModel != defaults.geminiDecisionsModel {
            try container.encode(geminiDecisionsModel, forKey: .geminiDecisionsModel)
        }
        if geminiRoutingMode != defaults.geminiRoutingMode {
            try container.encode(geminiRoutingMode, forKey: .geminiRoutingMode)
        }
        if geminiMinProbability != defaults.geminiMinProbability {
            try container.encode(geminiMinProbability, forKey: .geminiMinProbability)
        }
        if geminiQualityFilterEnabled != defaults.geminiQualityFilterEnabled {
            try container.encode(geminiQualityFilterEnabled, forKey: .geminiQualityFilterEnabled)
        }
        if geminiIncludeThumbnails != defaults.geminiIncludeThumbnails {
            try container.encode(geminiIncludeThumbnails, forKey: .geminiIncludeThumbnails)
        }
        if geminiDailyRequestBudget != defaults.geminiDailyRequestBudget {
            try container.encode(geminiDailyRequestBudget, forKey: .geminiDailyRequestBudget)
        }
        if geminiDailyCostCapUSD != defaults.geminiDailyCostCapUSD {
            try container.encode(geminiDailyCostCapUSD, forKey: .geminiDailyCostCapUSD)
        }
        if geminiMaxCandidatesPerRun != defaults.geminiMaxCandidatesPerRun {
            try container.encode(geminiMaxCandidatesPerRun, forKey: .geminiMaxCandidatesPerRun)
        }
        if preferredVideoLanguage != defaults.preferredVideoLanguage {
            try container.encode(preferredVideoLanguage, forKey: .preferredVideoLanguage)
        }
        if avoidDuplicateStoriesSameDay != defaults.avoidDuplicateStoriesSameDay {
            try container.encode(avoidDuplicateStoriesSameDay, forKey: .avoidDuplicateStoriesSameDay)
        }
        if filterSyntheticAndFakeStories != defaults.filterSyntheticAndFakeStories {
            try container.encode(filterSyntheticAndFakeStories, forKey: .filterSyntheticAndFakeStories)
        }
        if avoidLivestreamsAndReplays != defaults.avoidLivestreamsAndReplays {
            try container.encode(avoidLivestreamsAndReplays, forKey: .avoidLivestreamsAndReplays)
        }
        if !channelShowLessLevels.isEmpty {
            try container.encode(Self.normalizedShowLessLevels(channelShowLessLevels), forKey: .channelShowLessLevels)
        }
    }

    public func effectiveAudioMode(for themeId: String?) -> AudioNormalizationMode {
        if let themeId, let override = perThemeAudioOverrides[themeId] {
            return override
        }
        return audioNormalizationMode
    }

    public var autoSkipCategories: Set<SponsorCategory> {
        guard sponsorBlockEnabled else { return [] }
        return Set(sponsorBlockCategoryRules.compactMap { category, behavior in
            behavior == .autoSkip ? category : nil
        })
    }

    public var activeSponsorBlockCategories: [SponsorCategory] {
        guard sponsorBlockEnabled else { return [] }
        return SponsorCategory.allCases.filter { category in
            (sponsorBlockCategoryRules[category] ?? .off) != .off
        }
    }

    /// Segments visible in EPG badges and timeline scrub bars under the current SponsorBlock rules
    /// (excludes `.off` categories, disabled SponsorBlock, and non-ranged `.full`/`.poi` markers).
    public func visibleSponsorSegments(in segments: [SponsorSegment]) -> [SponsorSegment] {
        guard sponsorBlockEnabled else { return [] }
        return segments.filter { segment in
            segment.isActionableRange
                && (sponsorBlockCategoryRules[segment.category] ?? .off) != .off
        }
    }

    public func hasVisibleSponsorSegments(in segments: [SponsorSegment]) -> Bool {
        guard sponsorBlockEnabled else { return false }
        return segments.contains { segment in
            segment.isActionableRange
                && (sponsorBlockCategoryRules[segment.category] ?? .off) != .off
        }
    }
}

/// Persisted registry of video IDs played in TubeGuide while "Don't Record Watch History"
/// is active, so background YouTube `/feed/history` sync does not retroactively count those
/// unattended plays as watched once watch history recording is resumed.
public enum PausedWatchHistoryRegistry {
    public static let settingKey = "paused_watch_ignored_video_ids"
    public static let maxStoredEntries = 2_000

    private static func decodeIds(from valueJSON: String?) -> (ids: [String], wasCorrupt: Bool) {
        guard let valueJSON, !valueJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ([], false)
        }
        guard let data = valueJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return ([], true)
        }
        return (decoded, false)
    }

    private static func loadStrict(from store: any SettingsRepository) async throws -> [String] {
        guard let row = try await store.fetchSetting(key: settingKey),
              !row.valueJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        guard let data = row.valueJSON.data(using: .utf8) else {
            throw DomainError.decodingError("Invalid UTF-8 in paused watch registry.")
        }
        return try JSONDecoder().decode([String].self, from: data)
    }

    public static func load(from store: any SettingsRepository) async -> [String] {
        (try? await loadStrict(from: store)) ?? []
    }

    public static func loadSet(from store: any SettingsRepository) async -> Set<String> {
        Set(await load(from: store))
    }

    @discardableResult
    public static func addStrict(videoId: String, in store: any SettingsRepository, now: Int) async throws -> Set<String> {
        let trimmed = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resultingJSON = try await store.updateSetting(key: settingKey, now: now) { existingJSON in
            var (ids, wasCorrupt) = decodeIds(from: existingJSON)
            var changed = wasCorrupt
            if !trimmed.isEmpty, !ids.contains(trimmed) {
                ids.append(trimmed)
                if ids.count > maxStoredEntries {
                    ids.removeFirst(ids.count - maxStoredEntries)
                }
                changed = true
            }
            guard changed else { return nil }
            let data = try JSONEncoder().encode(ids)
            guard let json = String(data: data, encoding: .utf8) else {
                throw DomainError.persistenceError("Failed to encode paused watch registry.")
            }
            return json
        }
        return Set(decodeIds(from: resultingJSON).ids)
    }

    @discardableResult
    public static func removeStrict(videoId: String, in store: any SettingsRepository, now: Int) async throws -> Set<String> {
        let trimmed = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resultingJSON = try await store.updateSetting(key: settingKey, now: now) { existingJSON in
            var (ids, wasCorrupt) = decodeIds(from: existingJSON)
            let before = ids.count
            ids.removeAll { $0 == trimmed }
            let changed = wasCorrupt || ids.count != before
            guard changed else { return nil }
            let data = try JSONEncoder().encode(ids)
            guard let json = String(data: data, encoding: .utf8) else {
                throw DomainError.persistenceError("Failed to encode paused watch registry.")
            }
            return json
        }
        return Set(decodeIds(from: resultingJSON).ids)
    }

    @discardableResult
    public static func add(
        videoId: String,
        in store: any SettingsRepository,
        now: Int,
        preserving fallback: Set<String> = []
    ) async -> Set<String> {
        do {
            return try await addStrict(videoId: videoId, in: store, now: now)
        } catch {
            return fallback
        }
    }

    @discardableResult
    public static func remove(
        videoId: String,
        in store: any SettingsRepository,
        now: Int,
        preserving fallback: Set<String> = []
    ) async -> Set<String> {
        do {
            return try await removeStrict(videoId: videoId, in: store, now: now)
        } catch {
            return fallback
        }
    }
}

/// Persisted snapshot of the user's last active unfinished playback position so reopening
/// TubeGuide restores the exact TV Guide channel, video at the front of the timeline, and timestamp.
public struct LastPlaybackSession: Sendable, Codable, Equatable {
    public static let settingKey = "last_playback_session"

    public var themeId: String
    public var videoId: String
    public var positionSec: Double
    public var durationSec: Double
    public var savedAt: Int

    public init(
        themeId: String,
        videoId: String,
        positionSec: Double,
        durationSec: Double,
        savedAt: Int
    ) {
        self.themeId = themeId
        self.videoId = videoId
        self.positionSec = positionSec.isFinite ? max(0, positionSec) : 0
        self.durationSec = durationSec.isFinite ? max(0, durationSec) : 0
        self.savedAt = savedAt
    }

    public static func load(from store: any SettingsRepository) async -> LastPlaybackSession? {
        guard let row = try? await store.fetchSetting(key: settingKey),
              !row.valueJSON.isEmpty,
              let data = row.valueJSON.data(using: .utf8),
              let session = try? JSONDecoder().decode(LastPlaybackSession.self, from: data),
              !session.videoId.isEmpty,
              !session.themeId.isEmpty else {
            return nil
        }
        return session
    }

    public static func save(_ session: LastPlaybackSession, in store: any SettingsRepository) async {
        guard let data = try? JSONEncoder().encode(session),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        try? await store.saveSetting(key: settingKey, valueJSON: json, updatedAt: session.savedAt)
    }

    public static func clear(in store: any SettingsRepository, now: Int) async {
        try? await store.saveSetting(key: settingKey, valueJSON: "", updatedAt: now)
    }
}

/// Bounded durable store of partial playback positions keyed by YouTube `videoId`,
/// allowing previously started unfinished videos to resume where the user left off
/// (even months later) without polluting `watch_history` before the watched threshold.
public enum PlaybackResumeStore: Sendable {
    public static let settingKey = "playback_resume_positions_v1"
    public static let maxEntries = 2_000

    public struct Entry: Sendable, Codable, Equatable {
        public var positionSec: Int
        public var durationSec: Int
        public var updatedAt: Int

        public init(positionSec: Int, durationSec: Int, updatedAt: Int) {
            self.positionSec = max(0, positionSec)
            self.durationSec = max(0, durationSec)
            self.updatedAt = updatedAt
        }
    }

    private static func decodeMap(from valueJSON: String?) -> (map: [String: Entry], wasCorrupt: Bool) {
        guard let valueJSON, !valueJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ([:], false)
        }
        guard let data = valueJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return ([:], true)
        }
        return (decoded, false)
    }

    public static func loadAll(from store: any SettingsRepository) async -> [String: Entry] {
        (try? await loadAllStrict(from: store)) ?? [:]
    }

    private static func loadAllStrict(from store: any SettingsRepository) async throws -> [String: Entry] {
        guard let row = try await store.fetchSetting(key: settingKey),
              !row.valueJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = row.valueJSON.data(using: .utf8) else {
            return [:]
        }
        return try JSONDecoder().decode([String: Entry].self, from: data)
    }

    public static func positionSeconds(for videoId: String, in store: any SettingsRepository) async -> Int? {
        guard !videoId.isEmpty else { return nil }
        return await loadAll(from: store)[videoId]?.positionSec
    }

    public static func save(
        videoId: String,
        positionSec: Int,
        durationSec: Int,
        now: Int,
        in store: any SettingsRepository
    ) async {
        guard !videoId.isEmpty, positionSec >= 5 else { return }
        _ = try? await store.updateSetting(key: settingKey, now: now) { existingJSON in
            var (map, _) = decodeMap(from: existingJSON)
            map[videoId] = Entry(positionSec: positionSec, durationSec: durationSec, updatedAt: now)
            if map.count > maxEntries {
                let sortedKeys = map.sorted { $0.value.updatedAt > $1.value.updatedAt }
                map = Dictionary(uniqueKeysWithValues: sortedKeys.prefix(maxEntries).map { ($0.key, $0.value) })
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(map)
            guard let json = String(data: data, encoding: .utf8) else {
                throw DomainError.persistenceError("Failed to encode playback resume store.")
            }
            return json
        }
    }

    public static func remove(videoId: String, now: Int, in store: any SettingsRepository) async {
        guard !videoId.isEmpty else { return }
        _ = try? await store.updateSetting(key: settingKey, now: now) { existingJSON in
            var (map, wasCorrupt) = decodeMap(from: existingJSON)
            let removed = map.removeValue(forKey: videoId) != nil
            guard removed || wasCorrupt else { return nil }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(map)
            guard let json = String(data: data, encoding: .utf8) else {
                throw DomainError.persistenceError("Failed to encode playback resume store.")
            }
            return json
        }
    }
}

// MARK: - Operational Models (Auth, Quota, Ingestion, Playback, Sync, Undo)

public struct OAuthTokenSet: Sendable, Codable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Int
    public var tokenType: String
    public var scope: String?
    public var accountEmail: String?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Int,
        tokenType: String = "Bearer",
        scope: String? = nil,
        accountEmail: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.tokenType = tokenType
        self.scope = scope
        self.accountEmail = accountEmail
    }

    public func isExpired(at timestamp: Int, leewaySec: Int = 60) -> Bool {
        timestamp + leewaySec >= expiresAt
    }
}

/// Serializable HTTP cookie representation used for optional owner-only (`0600`) YouTube/Google
/// media session sync across the user's own Macs via private iCloud Drive.
public struct SyncedHTTPCookie: Sendable, Codable, Equatable, Hashable {
    public var name: String
    public var value: String
    public var domain: String
    public var path: String
    public var expiresAt: Double?
    public var isSecure: Bool
    public var isHTTPOnly: Bool
    public var sameSitePolicy: String?

    public init(
        name: String,
        value: String,
        domain: String,
        path: String = "/",
        expiresAt: Double? = nil,
        isSecure: Bool = true,
        isHTTPOnly: Bool = false,
        sameSitePolicy: String? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expiresAt = expiresAt
        self.isSecure = isSecure
        self.isHTTPOnly = isHTTPOnly
        self.sameSitePolicy = sameSitePolicy
    }

    /// Strict RFC DNS hostname allowlist ensuring ONLY `.youtube.com` / `youtube.com` cookies
    /// are ever exported or imported (never `.google.com` or malformed domains).
    public static func normalizedAllowedYouTubeDomain(_ domain: String) -> String? {
        guard !domain.isEmpty, domain == domain.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        let lowercased = domain.lowercased()
        let hasLeadingDot = lowercased.hasPrefix(".")
        let host = hasLeadingDot ? String(lowercased.dropFirst()) : lowercased
        guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."), host.utf8.count <= 253 else {
            return nil
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= 63 else { return nil }
            guard let first = label.utf8.first, let last = label.utf8.last,
                  first != 0x2D, last != 0x2D else { // no leading/trailing '-'
                return nil
            }
            for byte in label.utf8 {
                let isLowerAlpha = (byte >= 0x61 && byte <= 0x7A)
                let isDigit = (byte >= 0x30 && byte <= 0x39)
                let isHyphen = (byte == 0x2D)
                guard isLowerAlpha || isDigit || isHyphen else { return nil }
            }
        }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else {
            return nil
        }
        return hasLeadingDot ? ".\(host)" : host
    }

    public static func isAllowedYouTubeSessionDomain(_ domain: String) -> Bool {
        normalizedAllowedYouTubeDomain(domain) != nil
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        guard expiresAt.isFinite else { return true }
        return expiresAt <= now.timeIntervalSince1970
    }
}

/// Shared canonical CloudSync record-name formatter so `SQLiteDatabaseStore` dirty-timestamp
/// tracking and `CloudSyncRecordEnvelope` always produce identical keys.
public enum SyncRecordKeyFormatter: Sendable {
    public static let curationSettingsRecordName = "settings:curation_settings"

    public static func themeRecordName(themeId: String) -> String {
        "theme:\(escapeIdentifier(themeId))"
    }

    public static func themeChannelRecordName(themeId: String, channelId: String) -> String {
        "themeChannel:\(escapeIdentifier(themeId)):\(escapeIdentifier(channelId))"
    }

    public static func blockedChannelRecordName(channelId: String) -> String {
        "blockedChannel:\(escapeIdentifier(channelId))"
    }

    public static func themeExclusionRecordName(themeId: String, channelId: String) -> String {
        "themeExclusion:\(escapeIdentifier(themeId)):\(escapeIdentifier(channelId))"
    }

    public static func watchLedgerRecordName(videoId: String) -> String {
        "watchLedger:\(escapeIdentifier(videoId))"
    }

    /// Escapes delimiter (`:`), percent (`%`), and non-ASCII/control characters so composite
    /// record names are injective and always satisfy CloudKit's ASCII record-name constraints.
    public static func escapeIdentifier(_ raw: String) -> String {
        var result = String()
        result.reserveCapacity(raw.utf8.count)
        for byte in raw.utf8 {
            let isSafeUnescaped =
                (byte >= 0x30 && byte <= 0x39) || // 0-9
                (byte >= 0x41 && byte <= 0x5A) || // A-Z
                (byte >= 0x61 && byte <= 0x7A) || // a-z
                byte == 0x2D || // -
                byte == 0x5F || // _
                byte == 0x2E    // .
            if isSafeUnescaped {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append("%")
                let hex = String(byte, radix: 16, uppercase: true)
                if hex.count == 1 {
                    result.append("0")
                }
                result.append(hex)
            }
        }
        return result.isEmpty ? "empty" : result
    }
}

public struct DailyQuotaStatus: Sendable, Codable, Equatable {
    public var dateKey: String
    public var totalUnitsUsed: Int
    public var searchUnitsUsed: Int
    public var maxDailyUnits: Int
    public var maxDailySearchUnits: Int

    public init(
        dateKey: String,
        totalUnitsUsed: Int = 0,
        searchUnitsUsed: Int = 0,
        maxDailyUnits: Int = ConfigConstants.maxDailyTotalQuotaUnits,
        maxDailySearchUnits: Int = ConfigConstants.maxDailySearchQuotaUnits
    ) {
        self.dateKey = dateKey
        self.totalUnitsUsed = totalUnitsUsed
        self.searchUnitsUsed = searchUnitsUsed
        self.maxDailyUnits = maxDailyUnits
        self.maxDailySearchUnits = maxDailySearchUnits
    }

    public var remainingTotalUnits: Int {
        max(0, maxDailyUnits - totalUnitsUsed)
    }

    public var remainingSearchUnits: Int {
        max(0, maxDailySearchUnits - searchUnitsUsed)
    }
}

public struct RSSVideoStub: Sendable, Codable, Equatable, Hashable {
    public var videoId: String
    public var channelId: String
    public var title: String
    public var publishedAt: Int
    public var thumbnailURL: String?
    public var description: String?

    public init(
        videoId: String,
        channelId: String,
        title: String,
        publishedAt: Int,
        thumbnailURL: String? = nil,
        description: String? = nil
    ) {
        self.videoId = videoId
        self.channelId = channelId
        self.title = title
        self.publishedAt = publishedAt
        self.thumbnailURL = thumbnailURL
        self.description = description
    }
}

public struct RSSPollResult: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case notModified
        case updated(videos: [RSSVideoStub], etag: String?, lastModified: String?)
        case failed(String)
    }

    public var channelId: String
    public var status: Status
    public var polledAt: Int

    public init(channelId: String, status: Status, polledAt: Int) {
        self.channelId = channelId
        self.status = status
        self.polledAt = polledAt
    }
}

public enum VideoRating: String, Sendable, Codable, Equatable, Hashable, CaseIterable {
    case none
    case like
    case dislike
}

public struct PlayerTelemetry: Sendable, Codable, Equatable {
    public var videoId: String
    public var currentTimeSec: Double
    public var durationSec: Double
    public var isPlaying: Bool
    public var isMuted: Bool
    public var isCaptionsEnabled: Bool
    public var videoRating: VideoRating
    public var qualityLabel: String
    public var loudnessGainDb: Double
    public var estimatedLUFS: Double
    public var contentLoudnessDb: Double?
    public var isUnavailable: Bool
    public var isAdPlaying: Bool

    public init(
        videoId: String = "",
        currentTimeSec: Double = 0,
        durationSec: Double = 0,
        isPlaying: Bool = false,
        isMuted: Bool = false,
        isCaptionsEnabled: Bool = false,
        videoRating: VideoRating = .none,
        qualityLabel: String = "",
        loudnessGainDb: Double = 0,
        estimatedLUFS: Double = ConfigConstants.audioNormTargetLUFS,
        contentLoudnessDb: Double? = nil,
        isUnavailable: Bool = false,
        isAdPlaying: Bool = false
    ) {
        self.videoId = videoId
        self.currentTimeSec = currentTimeSec
        self.durationSec = durationSec
        self.isPlaying = isPlaying
        self.isMuted = isMuted
        self.isCaptionsEnabled = isCaptionsEnabled
        self.videoRating = videoRating
        self.qualityLabel = qualityLabel
        self.loudnessGainDb = loudnessGainDb
        self.estimatedLUFS = estimatedLUFS
        self.contentLoudnessDb = contentLoudnessDb
        self.isUnavailable = isUnavailable
        self.isAdPlaying = isAdPlaying
    }

    private enum CodingKeys: String, CodingKey {
        case videoId
        case currentTimeSec
        case durationSec
        case isPlaying
        case isMuted
        case isCaptionsEnabled
        case videoRating
        case qualityLabel
        case loudnessGainDb
        case estimatedLUFS
        case contentLoudnessDb
        case isUnavailable
        case isAdPlaying
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.videoId = try container.decodeIfPresent(String.self, forKey: .videoId) ?? ""
        self.currentTimeSec = try container.decodeIfPresent(Double.self, forKey: .currentTimeSec) ?? 0
        self.durationSec = try container.decodeIfPresent(Double.self, forKey: .durationSec) ?? 0
        self.isPlaying = try container.decodeIfPresent(Bool.self, forKey: .isPlaying) ?? false
        self.isMuted = try container.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        self.isCaptionsEnabled = try container.decodeIfPresent(Bool.self, forKey: .isCaptionsEnabled) ?? false
        self.videoRating = try container.decodeIfPresent(VideoRating.self, forKey: .videoRating) ?? .none
        self.qualityLabel = try container.decodeIfPresent(String.self, forKey: .qualityLabel) ?? ""
        self.loudnessGainDb = try container.decodeIfPresent(Double.self, forKey: .loudnessGainDb) ?? 0
        self.estimatedLUFS = try container.decodeIfPresent(Double.self, forKey: .estimatedLUFS) ?? ConfigConstants.audioNormTargetLUFS
        self.contentLoudnessDb = try container.decodeIfPresent(Double.self, forKey: .contentLoudnessDb)
        self.isUnavailable = try container.decodeIfPresent(Bool.self, forKey: .isUnavailable) ?? false
        self.isAdPlaying = try container.decodeIfPresent(Bool.self, forKey: .isAdPlaying) ?? false
    }

    public var percentWatched: Int {
        guard durationSec.isFinite, durationSec > 0, currentTimeSec.isFinite else { return 0 }
        let ratio = min(1.0, max(0.0, currentTimeSec / durationSec))
        return min(100, max(0, Int(ratio * 100.0)))
    }
}

public enum VideoSkipScope: String, Sendable, Codable, Equatable, CaseIterable, Identifiable {
    case once
    case thirtyDays
    case forever
    case showLessFromChannel

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .once: return "Skip Video"
        case .thirtyDays: return "Skip for 30 Days"
        case .forever: return "Skip Forever"
        case .showLessFromChannel: return "Show Less from This Channel"
        }
    }

    public var subtitle: String {
        switch self {
        case .once: return "Skip this airing now and play the next video."
        case .thirtyDays: return "Hide this video in TubeGuide for 30 days."
        case .forever: return "Never schedule this video again in TubeGuide."
        case .showLessFromChannel: return "Skip this video and schedule this creator much less often."
        }
    }
}

public struct CurationUndoAction: Sendable, Codable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case skipVideo
        case dismissVideo
        case hideCreatorFromTheme
        case blockChannelGlobally
    }

    public var id: UUID
    public var kind: Kind
    public var message: String
    public var themeId: String?
    public var channelId: String?
    public var videoId: String?
    public var previousSlotsSnapshot: [EPGSlot]
    public var createdAt: Int
    public var expiresAt: Int

    public init(
        id: UUID = UUID(),
        kind: Kind,
        message: String,
        themeId: String? = nil,
        channelId: String? = nil,
        videoId: String? = nil,
        previousSlotsSnapshot: [EPGSlot] = [],
        createdAt: Int,
        expiresAt: Int
    ) {
        self.id = id
        self.kind = kind
        self.message = message
        self.themeId = themeId
        self.channelId = channelId
        self.videoId = videoId
        self.previousSlotsSnapshot = previousSlotsSnapshot
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

public struct CloudSyncStatus: Sendable, Codable, Equatable {
    public var isEnabled: Bool
    public var accountAvailable: Bool
    public var lastSyncedAt: Int?
    public var pendingChangesCount: Int
    public var lastError: String?

    public init(
        isEnabled: Bool = true,
        accountAvailable: Bool = false,
        lastSyncedAt: Int? = nil,
        pendingChangesCount: Int = 0,
        lastError: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.accountAvailable = accountAvailable
        self.lastSyncedAt = lastSyncedAt
        self.pendingChangesCount = pendingChangesCount
        self.lastError = lastError
    }
}

public struct TakeoutImportSummary: Sendable, Codable, Equatable {
    public var totalEntries: Int
    public var importedCount: Int
    public var skippedDuplicates: Int
    public var malformedCount: Int

    public init(
        totalEntries: Int = 0,
        importedCount: Int = 0,
        skippedDuplicates: Int = 0,
        malformedCount: Int = 0
    ) {
        self.totalEntries = totalEntries
        self.importedCount = importedCount
        self.skippedDuplicates = skippedDuplicates
        self.malformedCount = malformedCount
    }
}

public struct DiscoveryCacheEntry: Sendable, Codable, Equatable {
    public var queryKey: String
    public var themeId: String
    public var videoIds: [String]
    public var cachedAt: Int

    public init(queryKey: String, themeId: String, videoIds: [String], cachedAt: Int) {
        self.queryKey = queryKey
        self.themeId = themeId
        self.videoIds = videoIds
        self.cachedAt = cachedAt
    }
}

public enum DomainError: Error, Sendable, Equatable, LocalizedError {
    case persistenceError(String)
    case notFound(String)
    case invalidInput(String)
    case authenticationRequired
    case authenticationFailed(String)
    case quotaExceeded(operation: String, remaining: Int)
    case networkError(String)
    case decodingError(String)
    case syncError(String)

    public var errorDescription: String? {
        switch self {
        case .persistenceError(let msg): return "Persistence error: \(msg)"
        case .notFound(let msg): return "Not found: \(msg)"
        case .invalidInput(let msg): return "Invalid input: \(msg)"
        case .authenticationRequired: return "Google sign-in is required."
        case .authenticationFailed(let msg): return "Authentication failed: \(msg)"
        case .quotaExceeded(let op, let rem): return "YouTube API quota exceeded for \(op) (remaining: \(rem))."
        case .networkError(let msg): return "Network error: \(msg)"
        case .decodingError(let msg): return "Decoding error: \(msg)"
        case .syncError(let msg): return "Cloud sync error: \(msg)"
        }
    }
}
