import Foundation
import TubeGuideDomain

// MARK: - Recommended Theme Model

/// A personalized TV channel theme suggested from analyzing the user's watch history.
public struct RecommendedTheme: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let colorHex: String
    public let iconName: String
    public let matchedVideoCount: Int
    public let confidenceScore: Double
    public let matchedChannelIds: [String]
    public let sampleCreators: [String]
    public let sampleTitles: [String]
    public let suggestedKeywords: [String]
    public let discoveryQueries: [String]
    public let audioOverride: AudioNormalizationMode?
    public let alreadyExists: Bool

    public init(
        id: String,
        name: String,
        colorHex: String,
        iconName: String,
        matchedVideoCount: Int,
        confidenceScore: Double,
        matchedChannelIds: [String],
        sampleCreators: [String],
        sampleTitles: [String],
        suggestedKeywords: [String],
        discoveryQueries: [String],
        audioOverride: AudioNormalizationMode? = nil,
        alreadyExists: Bool = false
    ) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.iconName = iconName
        self.matchedVideoCount = matchedVideoCount
        self.confidenceScore = confidenceScore
        self.matchedChannelIds = matchedChannelIds
        self.sampleCreators = sampleCreators
        self.sampleTitles = sampleTitles
        self.suggestedKeywords = suggestedKeywords
        self.discoveryQueries = discoveryQueries
        self.audioOverride = audioOverride
        self.alreadyExists = alreadyExists
    }

    public var matchPercent: Int {
        min(99, max(10, Int((confidenceScore * 100.0).rounded())))
    }
}

/// Summary returned by `WatchHistoryThemeRecommender.analyze(...)`.
public struct ThemeRecommendationReport: Sendable, Equatable {
    public let totalWatchHistoryCount: Int
    public let analyzedVideoCount: Int
    public let recommendations: [RecommendedTheme]

    public init(
        totalWatchHistoryCount: Int = 0,
        analyzedVideoCount: Int = 0,
        recommendations: [RecommendedTheme] = []
    ) {
        self.totalWatchHistoryCount = totalWatchHistoryCount
        self.analyzedVideoCount = analyzedVideoCount
        self.recommendations = recommendations
    }
}

// MARK: - Zero-Quota Watch History Metadata Enricher (YouTube oEmbed)

/// Lightweight zero-quota metadata enricher for watched video IDs that do not yet have rows
/// in the local `videos` table (e.g. legacy `/feed/history` entries before title scraping).
/// Uses YouTube's public `oEmbed` endpoint (0 Data API quota, no OAuth required) with bounded concurrency.
public struct WatchHistoryMetadataEnricher: Sendable {
    private struct OEmbedResponse: Decodable {
        let title: String?
        let authorName: String?
        let authorUrl: String?
        let thumbnailUrl: String?

        enum CodingKeys: String, CodingKey {
            case title
            case authorName = "author_name"
            case authorUrl = "author_url"
            case thumbnailUrl = "thumbnail_url"
        }
    }

    private let session: URLSession
    private let maxConcurrency: Int
    private let oEmbedBaseURL: String

    public init(
        session: URLSession = .shared,
        maxConcurrency: Int = 8,
        oEmbedBaseURL: String = "https://www.youtube.com/oembed"
    ) {
        self.session = session
        self.maxConcurrency = max(1, maxConcurrency)
        self.oEmbedBaseURL = oEmbedBaseURL
    }

    /// Enriches up to `limit` most-recent watched videos that lack a local `videos` row and stores
    /// their titles and creator names permanently in SQLite at 0 YouTube Data API quota cost.
    @discardableResult
    public func enrichMissingWatchedVideos(
        in store: any DatabaseStore,
        limit: Int = 45,
        now: Int = Int(Date().timeIntervalSince1970)
    ) async throws -> Int {
        guard limit > 0 else { return 0 }
        let history = try await store.fetchAllWatchHistory()
        guard !history.isEmpty else { return 0 }

        let recentSorted = history.sorted { $0.watchedAt > $1.watchedAt }
        let (doubledLimit, overflow) = limit.multipliedReportingOverflow(by: 2)
        let sampleCount = overflow ? recentSorted.count : max(doubledLimit, limit)
        let candidateSlice = Array(recentSorted.prefix(sampleCount))
        let existingVideos = try await store.fetchVideos(ids: candidateSlice.map(\.videoId))
        let existingVideoIds = Set(existingVideos.map(\.videoId))

        let missingEntries = Array(
            candidateSlice
                .filter { !existingVideoIds.contains($0.videoId) }
                .prefix(limit)
        )
        guard !missingEntries.isEmpty else { return 0 }

        let entriesArray = missingEntries
        let fetched: [(WatchHistoryEntry, OEmbedResponse)] = await withTaskGroup(
            of: (WatchHistoryEntry, OEmbedResponse)?.self
        ) { group in
            var results: [(WatchHistoryEntry, OEmbedResponse)] = []
            var nextIndex = 0
            let initialCount = min(maxConcurrency, entriesArray.count)

            for _ in 0..<initialCount {
                guard !Task.isCancelled else { break }
                let entry = entriesArray[nextIndex]
                nextIndex += 1
                group.addTask { [self] in
                    guard !Task.isCancelled else { return nil }
                    guard let response = await self.fetchOEmbed(videoId: entry.videoId) else {
                        return nil
                    }
                    return (entry, response)
                }
            }

            while let item = await group.next() {
                if let item {
                    results.append(item)
                }
                if nextIndex < entriesArray.count, !Task.isCancelled {
                    let entry = entriesArray[nextIndex]
                    nextIndex += 1
                    group.addTask { [self] in
                        guard !Task.isCancelled else { return nil }
                        guard let response = await self.fetchOEmbed(videoId: entry.videoId) else {
                            return nil
                        }
                        return (entry, response)
                    }
                }
            }
            return results
        }

        try Task.checkCancellation()
        guard !fetched.isEmpty else { return 0 }

        // Double-check against SQLite right before writing so an already-existing `videos` row
        // (e.g., concurrently inserted by YouTube Data API or RSS sync) is NEVER overwritten
        // with a 0s oEmbed stub.
        let fetchedVideoIds = Array(Set(fetched.map { $0.0.videoId }))
        let latestExistingVideos = try await store.fetchVideos(ids: fetchedVideoIds)
        var latestExistingVideoIds = Set(latestExistingVideos.map(\.videoId))

        let existingChannels = try await store.fetchAllChannels()
        var knownChannelIds = Set(existingChannels.map(\.channelId))
        var channelsToInsert: [Channel] = []
        var videosToInsert: [Video] = []

        for (entry, payload) in fetched {
            guard !latestExistingVideoIds.contains(entry.videoId) else { continue }
            guard let rawTitle = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTitle.isEmpty
            else {
                continue
            }

            latestExistingVideoIds.insert(entry.videoId)

            let authorName = payload.authorName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let channelTitle = (authorName?.isEmpty == false) ? authorName! : "YouTube Creator"
            let channelId = Self.extractChannelId(from: payload.authorUrl)
                ?? "oembed-ch-\(Self.slugify(channelTitle))"

            if knownChannelIds.insert(channelId).inserted {
                channelsToInsert.append(
                    Channel(
                        channelId: channelId,
                        title: channelTitle,
                        handle: Self.extractHandle(from: payload.authorUrl),
                        isSubscribed: false
                    )
                )
            }

            videosToInsert.append(
                Video(
                    videoId: entry.videoId,
                    channelId: channelId,
                    title: rawTitle,
                    publishedAt: entry.watchedAt,
                    rawDurationSec: 0,
                    effectiveDurationSec: 0,
                    thumbnailURL: payload.thumbnailUrl,
                    fetchedAt: now
                )
            )
        }

        if !channelsToInsert.isEmpty {
            try await store.upsertChannels(channelsToInsert)
        }
        if !videosToInsert.isEmpty {
            try await store.upsertVideos(videosToInsert)
        }
        return videosToInsert.count
    }

    private func fetchOEmbed(videoId: String) async -> OEmbedResponse? {
        guard var components = URLComponents(string: oEmbedBaseURL) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(videoId)"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3.5
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(OEmbedResponse.self, from: data)
        } catch {
            return nil
        }
    }

    private static func extractChannelId(from authorURL: String?) -> String? {
        guard let authorURL, let url = URL(string: authorURL) else { return nil }
        let parts = url.pathComponents
        if let idx = parts.firstIndex(of: "channel"), idx + 1 < parts.count {
            let id = parts[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty { return id }
        }
        return nil
    }

    private static func extractHandle(from authorURL: String?) -> String? {
        guard let authorURL, let url = URL(string: authorURL) else { return nil }
        if let last = url.pathComponents.last, last.hasPrefix("@") {
            return last
        }
        return nil
    }

    private static func slugify(_ text: String) -> String {
        let lower = text.lowercased()
        let mapped = lower.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let collapsed = String(mapped).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "unknown" : String(collapsed.prefix(48))
    }
}

// MARK: - Watch-History Theme Recommendation Engine

/// Deterministic multi-signal recommender that extracts candidate TV channel themes from
/// the user's watch history (titles, tags, YouTube categories, and frequently watched creators).
public enum WatchHistoryThemeRecommender: Sendable {
    private struct TopicArchetype: Sendable {
        let id: String
        let name: String
        let colorHex: String
        let iconName: String
        let categoryIds: Set<String>
        let strongKeywords: [String]
        let discoveryQueries: [String]
        let audioOverride: AudioNormalizationMode?
    }

    private static let archetypes: [TopicArchetype] = [
        TopicArchetype(
            id: "rec-ai-ml",
            name: "AI & Machine Learning",
            colorHex: "#00CEC9",
            iconName: "sparkles",
            categoryIds: [],
            strongKeywords: ["ai", "llm", "gpt", "claude", "gemini", "openai", "anthropic", "deepmind", "machine learning", "neural", "agent", "agentic", "transformer", "copilot", "vibe coding"],
            discoveryQueries: ["ai llm deep dive engineering", "machine learning research explained"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-software-dev",
            name: "Software & Coding",
            colorHex: "#3B82F6",
            iconName: "terminal",
            categoryIds: [],
            strongKeywords: ["swift", "swiftui", "python", "rust", "typescript", "javascript", "react", "coding", "programming", "developer", "software", "devops", "kubernetes", "docker", "linux", "vim", "neovim", "git", "database", "architecture"],
            discoveryQueries: ["software engineering architecture deep dive", "programming systems tutorial"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-tech-hardware",
            name: "Tech & Hardware",
            colorHex: "#0EA5E9",
            iconName: "cpu",
            categoryIds: ["28"],
            strongKeywords: ["hardware", "gpu", "cpu", "apple", "macbook", "mac studio", "iphone", "ipad", "nvidia", "amd", "intel", "benchmark", "teardown", "homelab", "nas", "server", "router", "3d print", "laptop", "silicon"],
            discoveryQueries: ["tech hardware review benchmark", "homelab computer hardware breakdown"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-science-space",
            name: "Science & Space",
            colorHex: "#74B9FF",
            iconName: "atom",
            categoryIds: ["28"],
            strongKeywords: ["space", "nasa", "spacex", "starship", "rocket", "physics", "quantum", "astronomy", "universe", "black hole", "biology", "chemistry", "science", "math", "mathematics", "telescope"],
            discoveryQueries: ["space physics documentary explainer", "astronomy science deep dive"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-history-docs",
            name: "History & Documentaries",
            colorHex: "#2ECC71",
            iconName: "book.closed",
            categoryIds: ["27"],
            strongKeywords: ["history", "documentary", "ancient", "empire", "civilization", "explained", "video essay", "essay", "timeline", "mystery", "investigative", "deep dive", "untold", "cold war"],
            discoveryQueries: ["history documentary longform essay", "investigative documentary explained"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-finance-econ",
            name: "Finance & Economics",
            colorHex: "#10B981",
            iconName: "graduationcap",
            categoryIds: [],
            strongKeywords: ["finance", "investing", "stock", "economy", "economics", "market", "real estate", "crypto", "bitcoin", "startup", "business", "wall street", "inflation", "money"],
            discoveryQueries: ["economics business documentary analysis", "finance market explainer"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-gaming-retro",
            name: "Gaming & Retro",
            colorHex: "#9B59B6",
            iconName: "gamecontroller",
            categoryIds: ["20"],
            strongKeywords: ["gaming", "game", "nintendo", "playstation", "xbox", "steam", "retro", "rpg", "minecraft", "zelda", "elden ring", "speedrun", "esports", "playthrough", "boss", "indie game"],
            discoveryQueries: ["gaming retrospective review essay", "retro game history documentary"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-film-tv-anime",
            name: "Film, TV & Anime",
            colorHex: "#F59E0B",
            iconName: "film",
            categoryIds: ["1", "24"],
            strongKeywords: ["movie", "film", "cinema", "trailer", "anime", "series", "episode", "screenplay", "director", "ending explained", "breakdown", "scene", "soundtrack"],
            discoveryQueries: ["film analysis cinema video essay", "movie breakdown documentary"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-comedy-podcasts",
            name: "Comedy & Podcasts",
            colorHex: "#F97316",
            iconName: "tv",
            categoryIds: ["23"],
            strongKeywords: ["podcast", "interview", "comedy", "standup", "stand-up", "sketch", "late night", "roast", "talk show", "conversation", "clip", "funny"],
            discoveryQueries: ["comedy podcast interview highlights", "standup comedy sketch"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-music-live",
            name: "Music & Live Sessions",
            colorHex: "#E84393",
            iconName: "music.note",
            categoryIds: ["10"],
            strongKeywords: ["music", "concert", "live session", "tiny desk", "album", "guitar", "piano", "synth", "synthesizer", "mix", "beats", "lofi", "lo-fi", "cover", "acoustic", "official video", "audio"],
            discoveryQueries: ["live concert acoustic session", "music production synth breakdown"],
            audioOverride: .attenuateOnly
        ),
        TopicArchetype(
            id: "rec-cooking-food",
            name: "Cooking & Food",
            colorHex: "#E67E22",
            iconName: "flame",
            categoryIds: [],
            strongKeywords: ["recipe", "cooking", "chef", "kitchen", "steak", "pasta", "baking", "bbq", "smoked", "ramen", "street food", "restaurant", "taste test", "coffee", "espresso", "sourdough"],
            discoveryQueries: ["chef cooking recipe technique", "culinary food documentary"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-cars-aviation",
            name: "Cars, Aviation & Engineering",
            colorHex: "#38BDF8",
            iconName: "car",
            categoryIds: ["2"],
            strongKeywords: ["car", "porsche", "ferrari", "tesla", "f1", "formula 1", "motorcycle", "aviation", "flight", "airplane", "boeing", "airbus", "engine", "restoration", "drift", "track", "ev"],
            discoveryQueries: ["automotive car review engineering", "aviation flight documentary"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-diy-maker",
            name: "DIY, Maker & Woodworking",
            colorHex: "#14B8A6",
            iconName: "wrench.and.screwdriver",
            categoryIds: ["26"],
            strongKeywords: ["diy", "woodworking", "maker", "workshop", "cnc", "electronics", "arduino", "esp32", "soldering", "renovation", "home improvement", "carpentry", "machining", "lathe"],
            discoveryQueries: ["woodworking maker build project", "diy electronics workshop"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-sports-fitness",
            name: "Sports & Fitness",
            colorHex: "#EF4444",
            iconName: "sportscourt",
            categoryIds: ["17"],
            strongKeywords: ["nba", "nfl", "soccer", "football", "ufc", "mma", "golf", "tennis", "workout", "fitness", "gym", "running", "cycling", "highlights", "baseball", "hockey"],
            discoveryQueries: ["sports analysis highlights breakdown", "fitness training science"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-travel-outdoors",
            name: "Travel & Outdoors",
            colorHex: "#22C55E",
            iconName: "globe",
            categoryIds: ["19"],
            strongKeywords: ["travel", "japan", "tokyo", "europe", "camping", "hiking", "backpacking", "vanlife", "road trip", "adventure", "nature", "national park", "overlanding", "bushcraft"],
            discoveryQueries: ["travel documentary outdoors adventure", "camping hiking nature film"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-news-geopolitics",
            name: "News & Geopolitics",
            colorHex: "#E53935",
            iconName: "newspaper",
            categoryIds: ["25"],
            strongKeywords: ["news", "geopolitics", "politics", "world", "breaking", "report", "election", "policy", "journalism", "conflict", "diplomacy", "briefing"],
            discoveryQueries: ["world news geopolitics analysis", "global affairs explainer"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-photo-cinema",
            name: "Photography & Filmmaking",
            colorHex: "#A855F7",
            iconName: "camera",
            categoryIds: [],
            strongKeywords: ["camera", "sony", "canon", "fuji", "fujifilm", "leica", "lens", "photography", "cinematography", "color grading", "davinci", "filmmaking", "videography", "lighting"],
            discoveryQueries: ["photography cinematography gear essay", "filmmaking color grading breakdown"],
            audioOverride: nil
        ),
        TopicArchetype(
            id: "rec-design-art",
            name: "Design, Art & Architecture",
            colorHex: "#EC4899",
            iconName: "paintbrush",
            categoryIds: [],
            strongKeywords: ["design", "architecture", "interior", "art", "drawing", "illustration", "ui", "ux", "blender", "3d", "animation", "typography", "industrial design"],
            discoveryQueries: ["architecture industrial design documentary", "digital art 3d design essay"],
            audioOverride: nil
        )
    ]

    /// Loads watch history, videos, channels, and existing themes from SQLite and generates ranked recommendations.
    public static func analyze(
        in store: any DatabaseStore,
        maxRecommendations: Int = 10
    ) async throws -> ThemeRecommendationReport {
        let history = try await store.fetchAllWatchHistory()
        guard !history.isEmpty else {
            return ThemeRecommendationReport(totalWatchHistoryCount: 0, analyzedVideoCount: 0, recommendations: [])
        }

        let watchedIds = history.map(\.videoId)
        let videos = try await store.fetchVideos(ids: watchedIds)
        let channels = try await store.fetchAllChannels()
        let existingThemes = try await store.fetchAllThemes()

        return analyze(
            watchHistory: history,
            videos: videos,
            channels: channels,
            existingThemes: existingThemes,
            maxRecommendations: maxRecommendations
        )
    }

    /// Pure deterministic recommendation analyzer (100% offline unit-testable).
    public static func analyze(
        watchHistory: [WatchHistoryEntry],
        videos: [Video],
        channels: [Channel],
        existingThemes: [Theme],
        maxRecommendations: Int = 10
    ) -> ThemeRecommendationReport {
        guard !watchHistory.isEmpty else {
            return ThemeRecommendationReport(totalWatchHistoryCount: 0, analyzedVideoCount: 0, recommendations: [])
        }

        let videoById = Dictionary(uniqueKeysWithValues: videos.map { ($0.videoId, $0) })
        let channelById = Dictionary(uniqueKeysWithValues: channels.map { ($0.channelId, $0) })
        let existingThemeNames = Set(existingThemes.map { normalizeName($0.name) })

        struct WatchedContext {
            let entry: WatchHistoryEntry
            let video: Video
            let channel: Channel?
            let haystackLower: String
            let tokens: Set<String>
        }

        let contexts: [WatchedContext] = watchHistory.compactMap { entry in
            guard let video = videoById[entry.videoId] else { return nil }
            let channel = channelById[video.channelId]
            let combined = [
                video.title,
                video.tags.joined(separator: " "),
                channel?.title ?? ""
            ].joined(separator: " ").lowercased()
            let tokens = tokenize(combined)
            return WatchedContext(
                entry: entry,
                video: video,
                channel: channel,
                haystackLower: combined,
                tokens: tokens
            )
        }

        guard !contexts.isEmpty else {
            return ThemeRecommendationReport(
                totalWatchHistoryCount: watchHistory.count,
                analyzedVideoCount: 0,
                recommendations: []
            )
        }

        var scoredTopics: [(archetype: TopicArchetype, matches: [WatchedContext], matchedKeywords: [String: Int], score: Double)] = []

        for archetype in archetypes {
            var matched: [WatchedContext] = []
            var keywordHits: [String: Int] = [:]
            var totalSignal = 0.0

            for ctx in contexts {
                var itemSignal = 0.0
                for kw in archetype.strongKeywords {
                    if matchesKeyword(kw, haystack: ctx.haystackLower, tokens: ctx.tokens) {
                        itemSignal += (kw.contains(" ") ? 1.5 : 1.0)
                        keywordHits[kw, default: 0] += 1
                    }
                }
                if let cat = ctx.video.categoryId, archetype.categoryIds.contains(cat) {
                    itemSignal += 0.65
                }
                if itemSignal >= 0.65 {
                    matched.append(ctx)
                    totalSignal += min(3.0, itemSignal)
                }
            }

            let minMatches = contexts.count >= 12 ? 2 : 1
            if matched.count >= minMatches {
                scoredTopics.append((archetype, matched, keywordHits, totalSignal))
            }
        }

        let maxSignal = max(1.0, scoredTopics.map(\.score).max() ?? 1.0)
        var recommendations: [RecommendedTheme] = scoredTopics
            .sorted { lhs, rhs in
                if lhs.matches.count != rhs.matches.count {
                    return lhs.matches.count > rhs.matches.count
                }
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.archetype.name < rhs.archetype.name
            }
            .prefix(maxRecommendations)
            .map { item in
                let creatorCounts = Dictionary(grouping: item.matches, by: \.video.channelId)
                    .mapValues(\.count)
                let sortedChannelIds = creatorCounts
                    .sorted { lhs, rhs in
                        if lhs.value != rhs.value { return lhs.value > rhs.value }
                        return lhs.key < rhs.key
                    }
                    .map(\.key)

                let sampleCreators = sortedChannelIds
                    .compactMap { channelById[$0]?.title }
                    .filter { $0 != "YouTube Creator" }
                    .prefix(4)

                let sampleTitles = item.matches
                    .sorted { $0.entry.watchedAt > $1.entry.watchedAt }
                    .map(\.video.title)
                    .prefix(3)

                let topKeywords = item.matchedKeywords
                    .sorted { lhs, rhs in
                        if lhs.value != rhs.value { return lhs.value > rhs.value }
                        return lhs.key < rhs.key
                    }
                    .map(\.key)
                    .prefix(6)

                let keywordsFinal = topKeywords.isEmpty
                    ? Array(item.archetype.strongKeywords.prefix(5))
                    : Array(topKeywords)

                let coverageRatio = Double(item.matches.count) / Double(max(1, contexts.count))
                let normalizedScore = min(0.99, max(0.35, 0.45 * (item.score / maxSignal) + 0.55 * min(1.0, coverageRatio * 4.0)))
                let exists = existingThemeNames.contains(normalizeName(item.archetype.name))

                return RecommendedTheme(
                    id: item.archetype.id,
                    name: item.archetype.name,
                    colorHex: item.archetype.colorHex,
                    iconName: item.archetype.iconName,
                    matchedVideoCount: item.matches.count,
                    confidenceScore: normalizedScore,
                    matchedChannelIds: Array(sortedChannelIds.prefix(15)),
                    sampleCreators: Array(sampleCreators),
                    sampleTitles: Array(sampleTitles),
                    suggestedKeywords: keywordsFinal,
                    discoveryQueries: item.archetype.discoveryQueries,
                    audioOverride: item.archetype.audioOverride,
                    alreadyExists: exists
                )
            }

        // Emergent favorite-creator channel suggestion if a heavily watched creator (>= 3 videos)
        // isn't already covered or if fewer than 4 topic clusters matched.
        if recommendations.count < maxRecommendations {
            let groupedByChannel = Dictionary(grouping: contexts, by: \.video.channelId)
            let topCreators = groupedByChannel
                .filter { $0.value.count >= 3 }
                .sorted { lhs, rhs in
                    if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
                    return lhs.key < rhs.key
                }

            for (channelId, items) in topCreators.prefix(3) {
                guard recommendations.count < maxRecommendations else { break }
                guard let creatorName = channelById[channelId]?.title,
                      !creatorName.isEmpty,
                      creatorName != "YouTube Creator"
                else {
                    continue
                }

                let themeName = "\(creatorName) Mix"
                guard !recommendations.contains(where: { normalizeName($0.name) == normalizeName(themeName) }) else {
                    continue
                }

                let exists = existingThemeNames.contains(normalizeName(themeName))
                let sampleTitles = items
                    .sorted { $0.entry.watchedAt > $1.entry.watchedAt }
                    .map(\.video.title)
                    .prefix(3)

                recommendations.append(
                    RecommendedTheme(
                        id: "rec-creator-\(channelId)",
                        name: themeName,
                        colorHex: "#64748B",
                        iconName: "person.crop.rectangle.stack",
                        matchedVideoCount: items.count,
                        confidenceScore: min(0.95, 0.55 + Double(items.count) * 0.05),
                        matchedChannelIds: [channelId],
                        sampleCreators: [creatorName],
                        sampleTitles: Array(sampleTitles),
                        suggestedKeywords: [creatorName.lowercased()],
                        discoveryQueries: ["\(creatorName) deep dive"],
                        audioOverride: nil,
                        alreadyExists: exists
                    )
                )
            }
        }

        return ThemeRecommendationReport(
            totalWatchHistoryCount: watchHistory.count,
            analyzedVideoCount: contexts.count,
            recommendations: recommendations
        )
    }

    /// Creates one or more selected `RecommendedTheme`s in SQLite, assigns matched channels,
    /// inserts keyword include rules, saves any audio override, and rebuilds the EPG schedule.
    @discardableResult
    public static func addRecommendedThemes(
        _ recommendations: [RecommendedTheme],
        in store: any DatabaseStore,
        scheduler: any EPGScheduling,
        now: Int
    ) async throws -> [Theme] {
        guard !recommendations.isEmpty else { return [] }

        let existingThemes = try await store.fetchAllThemes()
        var usedNumbers = Set(existingThemes.map(\.channelNumber))
        let existingChannels = Set((try await store.fetchAllChannels()).map(\.channelId))
        var settings = try await store.fetchCurationSettings()
        var settingsChanged = false
        var createdThemes: [Theme] = []

        for rec in recommendations {
            var channelNumber = 2
            while usedNumbers.contains(channelNumber) && channelNumber < 99 {
                channelNumber += 2
            }
            if usedNumbers.contains(channelNumber) {
                channelNumber = 1
                while usedNumbers.contains(channelNumber) && channelNumber < 99 {
                    channelNumber += 1
                }
            }
            usedNumbers.insert(channelNumber)

            let theme = Theme(
                themeId: "theme-\(UUID().uuidString.lowercased())",
                channelNumber: channelNumber,
                name: rec.name,
                colorHex: rec.colorHex,
                iconName: rec.iconName,
                isActive: true,
                minDurationSec: 180,
                maxDurationSec: 7200,
                allowShorts: false,
                discoveryQueries: rec.discoveryQueries,
                sortOrder: channelNumber
            )

            try await store.upsertTheme(theme)
            createdThemes.append(theme)

            for channelId in rec.matchedChannelIds
                where existingChannels.contains(channelId)
                    && !channelId.hasPrefix("oembed-ch-")
                    && !channelId.hasPrefix("history-ch-") {
                try await store.assignChannel(channelId, toTheme: theme.themeId)
            }

            for keyword in rec.suggestedKeywords {
                let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                _ = try await store.addKeywordRule(
                    ThemeKeywordRule(themeId: theme.themeId, ruleType: .include, pattern: trimmed)
                )
            }

            if let override = rec.audioOverride {
                settings.perThemeAudioOverrides[theme.themeId] = override
                settingsChanged = true
            }
        }

        if settingsChanged {
            try await store.saveCurationSettings(settings, updatedAt: now)
        }

        try await scheduler.rebuildSchedule(now: now)
        return createdThemes
    }

    // MARK: - Tokenization & Matching Helpers

    private static func tokenize(_ text: String) -> Set<String> {
        var result: Set<String> = []
        var current = ""
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.append(Character(scalar))
            } else if !current.isEmpty {
                result.insert(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            result.insert(current)
        }
        return result
    }

    private static func matchesKeyword(_ keyword: String, haystack: String, tokens: Set<String>) -> Bool {
        if keyword.contains(" ") || keyword.contains("-") {
            return haystack.contains(keyword)
        }
        // Short keywords (<= 3 chars like "ai", "gpu", "cpu", "car", "nba", "f1") require whole-word match
        // so "ai" never matches "daily" or "train", and "car" never matches "card"!
        if keyword.count <= 4 {
            return tokens.contains(keyword)
        }
        return tokens.contains(keyword) || haystack.contains(keyword)
    }

    private static func normalizeName(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: "&", with: "and")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
