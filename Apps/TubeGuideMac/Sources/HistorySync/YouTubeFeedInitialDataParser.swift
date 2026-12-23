import Foundation
import TubeGuideDomain

// MARK: - Parsed Web Feed Models

/// Parsed video item extracted from YouTube's web `ytInitialData` or `/youtubei/v1/browse`
/// responses (`FEwhat_to_watch`, `FEsubscriptions`, `VLWL`, `VLLL`, topic chips).
public struct ParsedFeedVideo: Sendable, Equatable, Hashable {
    public var videoId: String
    public var title: String
    public var channelId: String?
    public var channelTitle: String?
    public var channelHandle: String?
    public var durationSec: Int?
    public var viewCount: Int?
    public var thumbnailURL: String?
    public var isShort: Bool
    public var isLiveOrUpcoming: Bool
    public var isRecordedLivestream: Bool
    public var publishedTimeText: String?
    public var estimatedPublishedAt: Int?
    public var rank: Int
    public var topicLabel: String?

    public init(
        videoId: String,
        title: String,
        channelId: String? = nil,
        channelTitle: String? = nil,
        channelHandle: String? = nil,
        durationSec: Int? = nil,
        viewCount: Int? = nil,
        thumbnailURL: String? = nil,
        isShort: Bool = false,
        isLiveOrUpcoming: Bool = false,
        isRecordedLivestream: Bool = false,
        publishedTimeText: String? = nil,
        estimatedPublishedAt: Int? = nil,
        rank: Int = 0,
        topicLabel: String? = nil
    ) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelTitle = channelTitle
        self.channelHandle = channelHandle
        self.durationSec = durationSec
        self.viewCount = viewCount
        self.thumbnailURL = thumbnailURL
        self.isShort = isShort
        self.isLiveOrUpcoming = isLiveOrUpcoming
        self.isRecordedLivestream = isRecordedLivestream
        self.publishedTimeText = publishedTimeText
        self.estimatedPublishedAt = estimatedPublishedAt
        self.rank = max(0, rank)
        self.topicLabel = topicLabel
    }
}

/// Personalized topic filter chip from YouTube Home (`feedFilterChipBarRenderer`).
public struct ParsedFeedTopicChip: Sendable, Equatable, Hashable {
    public var title: String
    public var continuationToken: String

    public init(title: String, continuationToken: String) {
        self.title = title
        self.continuationToken = continuationToken
    }
}

/// Single parsed page of videos, topic chips, and next continuation token from a YouTube web feed.
public struct ParsedFeedPage: Sendable, Equatable {
    public var videos: [ParsedFeedVideo]
    public var topicChips: [ParsedFeedTopicChip]
    public var continuationToken: String?

    public init(
        videos: [ParsedFeedVideo] = [],
        topicChips: [ParsedFeedTopicChip] = [],
        continuationToken: String? = nil
    ) {
        self.videos = videos
        self.topicChips = topicChips
        self.continuationToken = continuationToken
    }
}

// MARK: - YouTube Web Feed Parser

/// Pure, stateless parser extracting personalized video feeds (Home `FEwhat_to_watch`, Topic Chips,
/// Subscriptions `FEsubscriptions`, Watch Later `VLWL`, Liked `VLLL`) from YouTube `ytInitialData`
/// or `/youtubei/v1/browse` JSON payloads while filtering out ads, Shorts, mixes, and posts.
public struct YouTubeFeedInitialDataParser: Sendable {
    public init() {}

    public func parseFeedPage(
        from htmlOrJSON: String,
        topicLabel: String? = nil,
        syncedAt: Int,
        startingRank: Int = 0
    ) throws -> ParsedFeedPage {
        try Self.parseFeedPage(
            from: htmlOrJSON,
            topicLabel: topicLabel,
            syncedAt: syncedAt,
            startingRank: startingRank
        )
    }

    public static func parseFeedPage(
        from htmlOrJSON: String,
        topicLabel: String? = nil,
        syncedAt: Int,
        startingRank: Int = 0
    ) throws -> ParsedFeedPage {
        let jsonData = try YouTubeInitialDataParser.extractInitialDataJSON(from: htmlOrJSON)
        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: jsonData)
        } catch {
            throw DomainError.decodingError("Failed to parse YouTube feed JSON: \(error.localizedDescription)")
        }
        guard let root = parsedObject as? [String: Any] else {
            throw DomainError.decodingError("YouTube feed JSON root must be an object.")
        }

        var collected: [ParsedFeedVideo] = []
        var chips: [ParsedFeedTopicChip] = []
        var continuationToken: String?
        var nextRank = max(0, startingRank)

        let roots: [Any] = {
            let keys = ["contents", "onResponseReceivedActions", "onResponseReceivedEndpoints", "onResponseReceivedCommands", "items"]
            let found = keys.compactMap { root[$0] }
            return found.isEmpty ? [root] : found
        }()

        for node in roots {
            traverseNode(
                node,
                topicLabel: topicLabel,
                syncedAt: syncedAt,
                depth: 0,
                insideReloadContinuationData: false,
                insideContinuationItemRenderer: false,
                nextRank: &nextRank,
                into: &collected,
                chips: &chips,
                continuationToken: &continuationToken
            )
        }

        return ParsedFeedPage(
            videos: deduplicateVideos(collected),
            topicChips: deduplicateChips(chips),
            continuationToken: continuationToken
        )
    }

    // MARK: - View Count & Relative Time Parsers

    public static func parseViewCount(from raw: String) -> Int? {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return nil }
        if lower.contains("no views") { return 0 }
        guard lower.contains("view") || lower.contains("watching") else { return nil }
        let cleaned = lower
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "views", with: "")
            .replacingOccurrences(of: "view", with: "")
            .replacingOccurrences(of: "watching", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = cleaned.split(separator: " ").first.map(String.init), !token.isEmpty else {
            return nil
        }
        let multiplier: Double
        let numberPart: String
        if token.hasSuffix("b") {
            multiplier = 1_000_000_000
            numberPart = String(token.dropLast())
        } else if token.hasSuffix("m") {
            multiplier = 1_000_000
            numberPart = String(token.dropLast())
        } else if token.hasSuffix("k") {
            multiplier = 1_000
            numberPart = String(token.dropLast())
        } else {
            multiplier = 1
            numberPart = token
        }
        guard let value = Double(numberPart), value.isFinite, value >= 0 else { return nil }
        let scaled = value * multiplier
        guard scaled <= Double(Int.max / 2) else { return nil }
        return Int(scaled.rounded())
    }

    public static func parseEstimatedPublishedAt(from raw: String, now: Int) -> Int? {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return nil }
        if lower.contains("just now") { return now }
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        for i in 0..<tokens.count {
            guard let count = Int(tokens[i]), i + 1 < tokens.count else { continue }
            let unit = tokens[i + 1]
            let unitSec: Int?
            if unit.hasPrefix("second") { unitSec = 1 }
            else if unit.hasPrefix("minute") { unitSec = 60 }
            else if unit.hasPrefix("hour") { unitSec = 3_600 }
            else if unit.hasPrefix("day") { unitSec = 86_400 }
            else if unit.hasPrefix("week") { unitSec = 7 * 86_400 }
            else if unit.hasPrefix("month") { unitSec = 30 * 86_400 }
            else if unit.hasPrefix("year") { unitSec = 365 * 86_400 }
            else { unitSec = nil }
            if let unitSec {
                return max(0, now - count * unitSec)
            }
        }
        return nil
    }

    // MARK: - Private Traversal & Renderer Parsing

    private static let maxDepth = 128

    private static let ignoredContainerKeys: Set<String> = [
        "adSlotRenderer",
        "inFeedAdLayoutRenderer",
        "promotedSparklesWebRenderer",
        "displayAdRenderer",
        "reelShelfRenderer",
        "reelItemRenderer",
        "shortsLockupViewModel",
        "radioRenderer",
        "compactRadioRenderer",
        "backstagePostRenderer",
        "backstagePostThreadRenderer",
        "richShelfRenderer",
        "topbar",
        "responseContext",
        "trackingParams"
    ]

    private static let skippedTopicChipTitles: Set<String> = [
        "all",
        "live",
        "shorts",
        "posts",
        "watched"
    ]

    private static func traverseNode(
        _ node: Any,
        topicLabel: String?,
        syncedAt: Int,
        depth: Int,
        insideReloadContinuationData: Bool,
        insideContinuationItemRenderer: Bool,
        nextRank: inout Int,
        into results: inout [ParsedFeedVideo],
        chips: inout [ParsedFeedTopicChip],
        continuationToken: inout String?
    ) {
        guard depth <= maxDepth else { return }
        if let array = node as? [Any] {
            for element in array {
                traverseNode(
                    element,
                    topicLabel: topicLabel,
                    syncedAt: syncedAt,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData,
                    insideContinuationItemRenderer: insideContinuationItemRenderer,
                    nextRank: &nextRank,
                    into: &results,
                    chips: &chips,
                    continuationToken: &continuationToken
                )
            }
            return
        }
        guard let dict = node as? [String: Any] else { return }

        if continuationToken == nil,
           !insideReloadContinuationData,
           insideContinuationItemRenderer,
           let command = dict["continuationCommand"] as? [String: Any],
           let tok = nonEmptyTrimmed(command["token"] as? String) {
            continuationToken = tok
        }

        if let chipRenderer = dict["chipCloudChipRenderer"] as? [String: Any] {
            if let chip = parseTopicChip(chipRenderer) {
                chips.append(chip)
            }
            return
        }

        // Skip Shelves that are specifically Shorts, Playables, Breaking News Ads, or Community Posts,
        // while keeping standard video shelves ("Latest posts" skipped, "Recommended" kept).
        if let richShelf = dict["richShelfRenderer"] as? [String: Any] {
            let shelfTitle = (extractDisplayText(from: richShelf["title"]) ?? "").lowercased()
            let isNoiseShelf = shelfTitle.contains("shorts")
                || shelfTitle.contains("playables")
                || shelfTitle.contains("posts")
                || shelfTitle.contains("courses")
                || shelfTitle.contains("primetime")
            if !isNoiseShelf, let shelfContent = richShelf["contents"] {
                traverseNode(
                    shelfContent,
                    topicLabel: topicLabel,
                    syncedAt: syncedAt,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData,
                    insideContinuationItemRenderer: insideContinuationItemRenderer,
                    nextRank: &nextRank,
                    into: &results,
                    chips: &chips,
                    continuationToken: &continuationToken
                )
            }
            return
        }

        var handledKeys: Set<String> = []
        for key in ["videoRenderer", "gridVideoRenderer", "compactVideoRenderer", "playlistVideoRenderer"] {
            if let renderer = dict[key] as? [String: Any] {
                handledKeys.insert(key)
                if let item = parseStandardVideoRenderer(
                    renderer,
                    topicLabel: topicLabel,
                    syncedAt: syncedAt,
                    rank: nextRank
                ) {
                    results.append(item)
                    nextRank += 1
                }
            }
        }
        if let lockup = dict["lockupViewModel"] as? [String: Any] {
            handledKeys.insert("lockupViewModel")
            if let item = parseLockupViewModel(
                lockup,
                topicLabel: topicLabel,
                syncedAt: syncedAt,
                rank: nextRank
            ) {
                results.append(item)
                nextRank += 1
            }
        }

        for key in dict.keys.sorted() where !handledKeys.contains(key) && !ignoredContainerKeys.contains(key) {
            if let child = dict[key] {
                traverseNode(
                    child,
                    topicLabel: topicLabel,
                    syncedAt: syncedAt,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData || key == "reloadContinuationData",
                    insideContinuationItemRenderer: insideContinuationItemRenderer || key == "continuationItemRenderer",
                    nextRank: &nextRank,
                    into: &results,
                    chips: &chips,
                    continuationToken: &continuationToken
                )
            }
        }
    }

    private static func parseTopicChip(_ renderer: [String: Any]) -> ParsedFeedTopicChip? {
        guard let title = extractDisplayText(from: renderer["text"]) else { return nil }
        if skippedTopicChipTitles.contains(title.lowercased()) {
            return nil
        }
        guard let nav = renderer["navigationEndpoint"] as? [String: Any],
              let cont = nav["continuationCommand"] as? [String: Any],
              let token = nonEmptyTrimmed(cont["token"] as? String)
        else {
            return nil
        }
        return ParsedFeedTopicChip(title: title, continuationToken: token)
    }

    private static func parseStandardVideoRenderer(
        _ renderer: [String: Any],
        topicLabel: String?,
        syncedAt: Int,
        rank: Int
    ) -> ParsedFeedVideo? {
        guard let videoId = renderer["videoId"] as? String,
              YouTubeInitialDataParser.isValidVideoID(videoId)
        else {
            return nil
        }

        let nav = renderer["navigationEndpoint"] as? [String: Any]
        if nav?["reelWatchEndpoint"] != nil {
            return nil
        }

        guard let title = extractDisplayText(from: renderer["title"]), !title.isEmpty else {
            return nil
        }

        let (channelId, channelTitle, channelHandle) = extractChannelInfo(from: renderer)
        let durationSec = extractDurationSeconds(from: renderer)
        let isShort = detectShort(renderer: renderer, title: title, durationSec: durationSec)
        let isLive = detectLiveOrUpcoming(renderer: renderer)
        guard !isShort, !isLive else { return nil }
        let viewText = extractDisplayText(from: renderer["viewCountText"])
            ?? extractDisplayText(from: renderer["shortViewCountText"])
        let viewCount = viewText.flatMap(parseViewCount)
        let publishedText = extractDisplayText(from: renderer["publishedTimeText"])
        let isRecordedLivestream = Self.isStreamedPublishedTimeText(publishedText)
        let estimatedPublishedAt = publishedText.flatMap { parseEstimatedPublishedAt(from: $0, now: syncedAt) }
        let thumbURL = extractBestThumbnailURL(from: renderer["thumbnail"])

        return ParsedFeedVideo(
            videoId: videoId,
            title: title,
            channelId: channelId,
            channelTitle: channelTitle,
            channelHandle: channelHandle,
            durationSec: durationSec,
            viewCount: viewCount,
            thumbnailURL: thumbURL,
            isShort: isShort,
            isLiveOrUpcoming: isLive,
            isRecordedLivestream: isRecordedLivestream,
            publishedTimeText: publishedText,
            estimatedPublishedAt: estimatedPublishedAt,
            rank: rank,
            topicLabel: topicLabel
        )
    }

    private static func parseLockupViewModel(
        _ lockup: [String: Any],
        topicLabel: String?,
        syncedAt: Int,
        rank: Int
    ) -> ParsedFeedVideo? {
        if let contentType = lockup["contentType"] as? String {
            let upper = contentType.uppercased()
            guard upper.contains("VIDEO") || upper.contains("CLIP") else { return nil }
            if upper.contains("SHORT") || upper.contains("PLAYLIST") || upper.contains("RADIO") {
                return nil
            }
        }
        guard let videoId = extractLockupVideoID(from: lockup),
              YouTubeInitialDataParser.isValidVideoID(videoId)
        else {
            return nil
        }

        let lockupMeta = (lockup["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
        guard let title = extractDisplayText(from: lockupMeta?["title"]) ?? extractDisplayText(from: lockup["title"]),
              !title.isEmpty
        else {
            return nil
        }

        var channelTitle: String?
        var channelId: String?
        var channelHandle: String?
        var viewCount: Int?
        var publishedText: String?

        if let contentMeta = (lockupMeta?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any],
           let rows = contentMeta["metadataRows"] as? [[String: Any]] {
            for (rowIndex, row) in rows.enumerated() {
                guard let parts = row["metadataParts"] as? [[String: Any]] else { continue }
                for part in parts {
                    if rowIndex == 0 && channelId == nil,
                       let textObj = part["text"] as? [String: Any],
                       let runs = textObj["commandRuns"] as? [[String: Any]] {
                        for run in runs {
                            if let onTap = run["onTap"] as? [String: Any],
                               let inner = onTap["innertubeCommand"] as? [String: Any],
                               let browse = inner["browseEndpoint"] as? [String: Any],
                               let browseId = nonEmptyTrimmed(browse["browseId"] as? String),
                               browseId.hasPrefix("UC") {
                                channelId = browseId
                                if channelHandle == nil {
                                    channelHandle = extractHandle(from: browse["canonicalBaseUrl"] as? String)
                                }
                                break
                            }
                        }
                    }
                    guard let text = extractDisplayText(from: part["text"]) else { continue }
                    if rowIndex == 0 && channelTitle == nil {
                        channelTitle = text
                    } else if viewCount == nil, let parsedViews = parseViewCount(from: text) {
                        viewCount = parsedViews
                    } else if publishedText == nil, text.lowercased().contains("ago") {
                        publishedText = text
                    }
                }
            }
        }

        if let image = lockupMeta?["image"] as? [String: Any],
           let avatar = image["decoratedAvatarViewModel"] as? [String: Any],
           let ctx = avatar["rendererContext"] as? [String: Any],
           let cmdCtx = ctx["commandContext"] as? [String: Any],
           let onTap = cmdCtx["onTap"] as? [String: Any],
           let inner = onTap["innertubeCommand"] as? [String: Any],
           let browse = inner["browseEndpoint"] as? [String: Any] {
            if let browseId = nonEmptyTrimmed(browse["browseId"] as? String), browseId.hasPrefix("UC") {
                channelId = browseId
            }
            channelHandle = extractHandle(from: browse["canonicalBaseUrl"] as? String)
        }

        let durationSec = extractDurationSeconds(from: lockup)
            ?? findFirst(in: lockup["contentImage"]) { dict -> Int? in
                if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any],
                   let text = extractDisplayText(from: badge["text"]) {
                    return YouTubeInitialDataParser.parseDurationSeconds(from: text)
                }
                if let status = dict["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let text = extractDisplayText(from: status["text"]) {
                    return YouTubeInitialDataParser.parseDurationSeconds(from: text)
                }
                return nil
            }

        let isLive = findFirst(in: lockup["contentImage"]) { dict -> Bool? in
            if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any] {
                let style = (badge["badgeStyle"] as? String)?.uppercased() ?? ""
                let text = (extractDisplayText(from: badge["text"]) ?? "").uppercased()
                if style.contains("LIVE") || text == "LIVE" || text == "UPCOMING" || text == "PREMIERE" {
                    return true
                }
            }
            return nil
        } ?? false

        let thumbURL = findFirst(in: lockup["contentImage"]) { dict -> String? in
            if let sources = dict["sources"] as? [[String: Any]] {
                var bestURL: String?
                var bestWidth = -1
                for item in sources {
                    guard let raw = nonEmptyTrimmed(item["url"] as? String) else { continue }
                    let normalized = raw.hasPrefix("//") ? "https:\(raw)" : raw
                    let width = (item["width"] as? NSNumber)?.intValue ?? 0
                    if bestURL == nil || width >= bestWidth {
                        bestURL = normalized
                        bestWidth = width
                    }
                }
                return bestURL
            }
            return nil
        } ?? extractBestThumbnailURL(from: lockup["thumbnail"])

        let isMembersOnly = findFirst(in: lockup) { dict -> Bool? in
            if let badge = dict["metadataBadgeRenderer"] as? [String: Any] {
                let style = (badge["style"] as? String)?.uppercased() ?? ""
                let label = (badge["label"] as? String)?.uppercased() ?? ""
                if style.contains("MEMBERS_ONLY") || label.contains("MEMBERS ONLY") || label == "BUY OR RENT" {
                    return true
                }
            }
            if let badge = dict["badgeViewModel"] as? [String: Any] {
                let text = (badge["badgeText"] as? String)?.uppercased() ?? ""
                if text.contains("MEMBERS ONLY") || text == "BUY OR RENT" {
                    return true
                }
            }
            return nil
        } ?? false
        guard !isMembersOnly else { return nil }

        let hasShortsEndpointOrBadge = findFirst(in: lockup) { dict -> Bool? in
            if dict["reelWatchEndpoint"] != nil { return true }
            if let url = dict["url"] as? String, url.contains("/shorts/") { return true }
            if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any] {
                let text = (extractDisplayText(from: badge["text"]) ?? "").uppercased()
                if text == "SHORTS" { return true }
            }
            return nil
        } ?? false
        let isShort = hasShortsEndpointOrBadge || (durationSec ?? 61) <= 60
        guard !isShort, !isLive else { return nil }
        let isRecordedLivestream = Self.isStreamedPublishedTimeText(publishedText)
        let estimatedPublishedAt = publishedText.flatMap { parseEstimatedPublishedAt(from: $0, now: syncedAt) }

        return ParsedFeedVideo(
            videoId: videoId,
            title: title,
            channelId: channelId,
            channelTitle: channelTitle,
            channelHandle: channelHandle,
            durationSec: durationSec,
            viewCount: viewCount,
            thumbnailURL: thumbURL,
            isShort: isShort,
            isLiveOrUpcoming: isLive,
            isRecordedLivestream: isRecordedLivestream,
            publishedTimeText: publishedText,
            estimatedPublishedAt: estimatedPublishedAt,
            rank: rank,
            topicLabel: topicLabel
        )
    }

    private static func isStreamedPublishedTimeText(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("streamed ")
    }

    private static func extractLockupVideoID(from lockup: [String: Any]) -> String? {
        if let direct = lockup["videoId"] as? String, YouTubeInitialDataParser.isValidVideoID(direct) {
            return direct
        }
        if let contentId = lockup["contentId"] as? String, YouTubeInitialDataParser.isValidVideoID(contentId) {
            return contentId
        }
        if let ctx = lockup["rendererContext"] as? [String: Any],
           let cmdCtx = ctx["commandContext"] as? [String: Any],
           let onTap = cmdCtx["onTap"] as? [String: Any],
           let cmd = onTap["innertubeCommand"] as? [String: Any],
           let watch = cmd["watchEndpoint"] as? [String: Any],
           let vid = watch["videoId"] as? String,
           YouTubeInitialDataParser.isValidVideoID(vid) {
            return vid
        }
        return nil
    }

    private static func extractChannelInfo(from renderer: [String: Any]) -> (String?, String?, String?) {
        let candidates: [Any?] = [
            renderer["ownerText"],
            renderer["longBylineText"],
            renderer["shortBylineText"]
        ]
        for candidate in candidates {
            guard let dict = candidate as? [String: Any] else { continue }
            let title = extractDisplayText(from: dict)
            var channelId: String?
            var handle: String?
            if let runs = dict["runs"] as? [[String: Any]] {
                for run in runs {
                    if let nav = run["navigationEndpoint"] as? [String: Any],
                       let browse = nav["browseEndpoint"] as? [String: Any] {
                        if let browseId = nonEmptyTrimmed(browse["browseId"] as? String), browseId.hasPrefix("UC") {
                            channelId = browseId
                        }
                        if handle == nil {
                            handle = extractHandle(from: browse["canonicalBaseUrl"] as? String)
                        }
                        if channelId != nil { break }
                    }
                }
            }
            if title != nil || channelId != nil {
                return (channelId, title, handle)
            }
        }
        return (nil, nil, nil)
    }

    private static func extractDurationSeconds(from renderer: [String: Any]) -> Int? {
        if let lengthSecStr = renderer["lengthSeconds"] as? String, let parsed = Int(lengthSecStr), parsed > 0 {
            return parsed
        }
        if let lengthText = extractDisplayText(from: renderer["lengthText"]),
           let parsed = YouTubeInitialDataParser.parseDurationSeconds(from: lengthText) {
            return parsed
        }
        if let overlays = renderer["thumbnailOverlays"] as? [[String: Any]] {
            for overlay in overlays {
                if let status = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let text = extractDisplayText(from: status["text"]),
                   let parsed = YouTubeInitialDataParser.parseDurationSeconds(from: text) {
                    return parsed
                }
            }
        }
        return nil
    }

    private static func detectShort(renderer: [String: Any], title: String, durationSec: Int?) -> Bool {
        if let overlays = renderer["thumbnailOverlays"] as? [[String: Any]] {
            for overlay in overlays {
                if let status = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let style = (status["style"] as? String)?.uppercased(),
                   style == "SHORTS" {
                    return true
                }
            }
        }
        if let nav = renderer["navigationEndpoint"] as? [String: Any],
           let meta = (nav["commandMetadata"] as? [String: Any])?["webCommandMetadata"] as? [String: Any],
           let url = meta["url"] as? String,
           url.hasPrefix("/shorts/") {
            return true
        }
        if let durationSec, durationSec > 0, durationSec <= 60 {
            let lower = title.lowercased()
            if lower.contains("#shorts") || lower.contains("#short") {
                return true
            }
        }
        return false
    }

    private static func detectLiveOrUpcoming(renderer: [String: Any]) -> Bool {
        if renderer["upcomingEventData"] != nil { return true }
        if let badges = renderer["badges"] as? [[String: Any]] {
            for badge in badges {
                if let meta = badge["metadataBadgeRenderer"] as? [String: Any] {
                    let style = (meta["style"] as? String)?.uppercased() ?? ""
                    let label = (meta["label"] as? String)?.uppercased() ?? ""
                    if style.contains("LIVE") || label == "LIVE" || label == "UPCOMING" || label == "PREMIERE" {
                        return true
                    }
                }
            }
        }
        if let overlays = renderer["thumbnailOverlays"] as? [[String: Any]] {
            for overlay in overlays {
                if let status = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any] {
                    let style = (status["style"] as? String)?.uppercased() ?? ""
                    let text = (extractDisplayText(from: status["text"]) ?? "").uppercased()
                    if style == "LIVE" || style == "UPCOMING" || text == "LIVE" || text == "UPCOMING" {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func extractDisplayText(from value: Any?) -> String? {
        if let str = value as? String {
            return nonEmptyTrimmed(str)
        }
        guard let dict = value as? [String: Any] else { return nil }
        if let simple = nonEmptyTrimmed(dict["simpleText"] as? String) { return simple }
        if let content = nonEmptyTrimmed(dict["content"] as? String) { return content }
        if let runs = dict["runs"] as? [[String: Any]] {
            let joined = runs.compactMap { $0["text"] as? String }.joined()
            return nonEmptyTrimmed(joined)
        }
        return nil
    }

    private static func extractHandle(from canonicalBaseURL: String?) -> String? {
        guard let trimmed = nonEmptyTrimmed(canonicalBaseURL) else { return nil }
        if trimmed.hasPrefix("/@") {
            let handle = String(trimmed.dropFirst())
            return handle.count > 1 ? handle : nil
        }
        if trimmed.hasPrefix("@") {
            return trimmed.count > 1 ? trimmed : nil
        }
        return nil
    }

    private static func extractBestThumbnailURL(from value: Any?) -> String? {
        guard let dict = value as? [String: Any],
              let thumbnails = dict["thumbnails"] as? [[String: Any]],
              !thumbnails.isEmpty
        else {
            return nil
        }
        var bestURL: String?
        var bestWidth = -1
        for item in thumbnails {
            guard let raw = nonEmptyTrimmed(item["url"] as? String) else { continue }
            let normalized = raw.hasPrefix("//") ? "https:\(raw)" : raw
            let width = (item["width"] as? NSNumber)?.intValue ?? 0
            if bestURL == nil || width >= bestWidth {
                bestURL = normalized
                bestWidth = width
            }
        }
        return bestURL
    }

    private static func findFirst<Value>(
        in node: Any?,
        depth: Int = 0,
        match: ([String: Any]) -> Value?
    ) -> Value? {
        guard depth <= maxDepth, let node else { return nil }
        if let array = node as? [Any] {
            for element in array {
                if let found = findFirst(in: element, depth: depth + 1, match: match) {
                    return found
                }
            }
            return nil
        }
        guard let dict = node as? [String: Any] else { return nil }
        if let matched = match(dict) { return matched }
        for key in dict.keys.sorted() {
            if let found = findFirst(in: dict[key], depth: depth + 1, match: match) {
                return found
            }
        }
        return nil
    }

    private static func deduplicateVideos(_ videos: [ParsedFeedVideo]) -> [ParsedFeedVideo] {
        var seen: Set<String> = []
        var deduped: [ParsedFeedVideo] = []
        deduped.reserveCapacity(videos.count)
        for video in videos where seen.insert(video.videoId).inserted {
            deduped.append(video)
        }
        return deduped
    }

    private static func deduplicateChips(_ chips: [ParsedFeedTopicChip]) -> [ParsedFeedTopicChip] {
        var seenTitles: Set<String> = []
        var deduped: [ParsedFeedTopicChip] = []
        for chip in chips {
            let key = chip.title.lowercased()
            if seenTitles.insert(key).inserted {
                deduped.append(chip)
            }
        }
        return deduped
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }
}
