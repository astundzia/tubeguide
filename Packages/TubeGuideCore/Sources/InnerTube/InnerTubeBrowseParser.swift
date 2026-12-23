import Foundation
import TubeGuideDomain

// MARK: - Parsed Browse Page Models

/// Parsed single page returned by quota-free InnerTube `/browse` (`FEhistory`).
public struct InnerTubeHistoryPage: Sendable, Equatable {
    public var entries: [WatchHistoryEntry]
    public var continuationToken: String?

    public init(entries: [WatchHistoryEntry], continuationToken: String? = nil) {
        self.entries = entries
        self.continuationToken = continuationToken
    }
}

/// Parsed single page returned by quota-free InnerTube `/browse` (`FEsubscriptions`).
public struct InnerTubeSubscriptionsPage: Sendable, Equatable {
    public var channels: [Channel]
    public var continuationToken: String?

    public init(channels: [Channel], continuationToken: String? = nil) {
        self.channels = channels
        self.continuationToken = continuationToken
    }
}

/// Parsed video item extracted from InnerTube `/browse` feeds (`FEwhat_to_watch`, `FEsubscriptions`, `VLWL`).
public struct InnerTubeFeedVideo: Sendable, Equatable, Hashable {
    public var videoId: String
    public var title: String
    public var channelId: String?
    public var channelTitle: String?
    public var durationSec: Int?
    public var viewCount: Int?
    public var thumbnailURL: String?
    public var isShort: Bool
    public var isLiveOrUpcoming: Bool
    public var publishedTimeText: String?
    public var estimatedPublishedAt: Int?
    public var rank: Int

    public init(
        videoId: String,
        title: String,
        channelId: String? = nil,
        channelTitle: String? = nil,
        durationSec: Int? = nil,
        viewCount: Int? = nil,
        thumbnailURL: String? = nil,
        isShort: Bool = false,
        isLiveOrUpcoming: Bool = false,
        publishedTimeText: String? = nil,
        estimatedPublishedAt: Int? = nil,
        rank: Int = 0
    ) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelTitle = channelTitle
        self.durationSec = durationSec
        self.viewCount = viewCount
        self.thumbnailURL = thumbnailURL
        self.isShort = isShort
        self.isLiveOrUpcoming = isLiveOrUpcoming
        self.publishedTimeText = publishedTimeText
        self.estimatedPublishedAt = estimatedPublishedAt
        self.rank = max(0, rank)
    }
}

/// Parsed single page of feed videos returned by InnerTube `/browse` (`FEwhat_to_watch`, `FEsubscriptions`).
public struct InnerTubeFeedPage: Sendable, Equatable {
    public var videos: [InnerTubeFeedVideo]
    public var continuationToken: String?

    public init(videos: [InnerTubeFeedVideo], continuationToken: String? = nil) {
        self.videos = videos
        self.continuationToken = continuationToken
    }
}

// MARK: - Pure InnerTube Browse Parser

/// Stateless parser extracting watch-history items (`FEhistory`), subscribed channels (`FEsubscriptions`),
/// and pagination `continuationCommand.token` values from YouTube InnerTube `/browse` JSON payloads.
public struct InnerTubeBrowseParser: Sendable {
    public init() {}

    public func parseHistoryPage(data: Data, syncedAt: Int) throws -> InnerTubeHistoryPage {
        try Self.parseHistoryPage(data: data, syncedAt: syncedAt)
    }

    public func parseSubscriptionsPage(data: Data) throws -> InnerTubeSubscriptionsPage {
        try Self.parseSubscriptionsPage(data: data)
    }

    public func parseFeedVideosPage(
        data: Data,
        syncedAt: Int,
        startingRank: Int = 0
    ) throws -> InnerTubeFeedPage {
        try Self.parseFeedVideosPage(data: data, syncedAt: syncedAt, startingRank: startingRank)
    }

    public static func parseHistoryPage(data: Data, syncedAt: Int) throws -> InnerTubeHistoryPage {
        let root = try decodeRootObject(from: data, context: "FEhistory")
        var collected: [WatchHistoryEntry] = []
        var continuations = ContinuationCollector()

        for node in browseContentRoots(from: root) {
            traverseHistoryNode(
                node,
                syncedAt: syncedAt,
                depth: 0,
                insideReloadContinuationData: false,
                insideContinuationItemRenderer: false,
                into: &collected,
                continuations: &continuations
            )
        }

        let entries = deduplicateHistoryEntries(collected)
        return InnerTubeHistoryPage(entries: entries, continuationToken: continuations.bestToken)
    }

    public static func parseSubscriptionsPage(data: Data) throws -> InnerTubeSubscriptionsPage {
        let root = try decodeRootObject(from: data, context: "FEsubscriptions")
        var collected: [Channel] = []
        var continuations = ContinuationCollector()

        for node in browseContentRoots(from: root) {
            traverseSubscriptionsNode(
                node,
                depth: 0,
                insideReloadContinuationData: false,
                insideContinuationItemRenderer: false,
                into: &collected,
                continuations: &continuations
            )
        }

        let channels = deduplicateChannels(collected)
        return InnerTubeSubscriptionsPage(channels: channels, continuationToken: continuations.bestToken)
    }

    public static func parseFeedVideosPage(
        data: Data,
        syncedAt: Int,
        startingRank: Int = 0
    ) throws -> InnerTubeFeedPage {
        let root = try decodeRootObject(from: data, context: "feed")
        var collected: [InnerTubeFeedVideo] = []
        var continuations = ContinuationCollector()
        var nextRank = max(0, startingRank)

        for node in browseContentRoots(from: root) {
            traverseFeedVideoNode(
                node,
                syncedAt: syncedAt,
                depth: 0,
                insideReloadContinuationData: false,
                insideContinuationItemRenderer: false,
                nextRank: &nextRank,
                into: &collected,
                continuations: &continuations
            )
        }

        let videos = deduplicateFeedVideos(collected)
        return InnerTubeFeedPage(videos: videos, continuationToken: continuations.bestToken)
    }

    // MARK: - Shared Validation & Duration Helpers

    /// Validates that a YouTube video ID is non-empty, <= 64 bytes, and uses `[A-Za-z0-9_-]`.
    public static func isValidVideoID(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate.utf8.count <= 64 else {
            return false
        }
        return hasOnlyIdentifierBytes(candidate)
    }

    /// Validates that a YouTube channel ID starts with `UC`, is <= 64 bytes, and uses `[A-Za-z0-9_-]`.
    public static func isValidChannelID(_ candidate: String) -> Bool {
        guard candidate.hasPrefix("UC"), candidate.utf8.count >= 3, candidate.utf8.count <= 64 else {
            return false
        }
        return hasOnlyIdentifierBytes(candidate)
    }

    /// Parses a YouTube display timestamp (`MM:SS` or `HH:MM:SS`) into total seconds with overflow safety.
    public static func parseDurationSeconds(from rawText: String) -> Int? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var numericParts: [Int] = []
        numericParts.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty,
                  part.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let value = Int(part)
            else {
                return nil
            }
            numericParts.append(value)
        }

        if numericParts.count == 2 {
            let (minutes, seconds) = (numericParts[0], numericParts[1])
            guard seconds < 60 else { return nil }
            let (mSec, ov1) = minutes.multipliedReportingOverflow(by: 60)
            guard !ov1 else { return nil }
            let (total, ov2) = mSec.addingReportingOverflow(seconds)
            return ov2 ? nil : total
        } else {
            let (hours, minutes, seconds) = (numericParts[0], numericParts[1], numericParts[2])
            guard minutes < 60, seconds < 60 else { return nil }
            let (hSec, ov1) = hours.multipliedReportingOverflow(by: 3600)
            guard !ov1 else { return nil }
            let (mSec, ov2) = minutes.multipliedReportingOverflow(by: 60)
            guard !ov2 else { return nil }
            let (hm, ov3) = hSec.addingReportingOverflow(mSec)
            guard !ov3 else { return nil }
            let (total, ov4) = hm.addingReportingOverflow(seconds)
            return ov4 ? nil : total
        }
    }

    internal static func deduplicateHistoryEntries(_ entries: [WatchHistoryEntry]) -> [WatchHistoryEntry] {
        var indexByVideoId: [String: Int] = [:]
        var deduped: [WatchHistoryEntry] = []
        deduped.reserveCapacity(entries.count)

        for entry in entries {
            if let existingIndex = indexByVideoId[entry.videoId] {
                let current = deduped[existingIndex]
                if entry.percentWatched > current.percentWatched
                    || (entry.percentWatched == current.percentWatched && entry.progressSec > current.progressSec)
                {
                    deduped[existingIndex] = entry
                }
            } else {
                indexByVideoId[entry.videoId] = deduped.count
                deduped.append(entry)
            }
        }
        return deduped
    }

    internal static func deduplicateChannels(_ channels: [Channel]) -> [Channel] {
        var indexByChannelId: [String: Int] = [:]
        var deduped: [Channel] = []
        deduped.reserveCapacity(channels.count)

        for channel in channels {
            if let existingIndex = indexByChannelId[channel.channelId] {
                var merged = deduped[existingIndex]
                if merged.title == merged.channelId, channel.title != channel.channelId {
                    merged.title = channel.title
                }
                if merged.handle == nil {
                    merged.handle = channel.handle
                }
                if merged.thumbnailURL == nil {
                    merged.thumbnailURL = channel.thumbnailURL
                }
                merged.isSubscribed = true
                deduped[existingIndex] = merged
            } else {
                indexByChannelId[channel.channelId] = deduped.count
                deduped.append(channel)
            }
        }
        return deduped
    }

    internal static func deduplicateFeedVideos(_ videos: [InnerTubeFeedVideo]) -> [InnerTubeFeedVideo] {
        var seen: Set<String> = []
        var deduped: [InnerTubeFeedVideo] = []
        deduped.reserveCapacity(videos.count)
        for video in videos where seen.insert(video.videoId).inserted {
            deduped.append(video)
        }
        return deduped
    }
}

// MARK: - Continuation & Generic Tree Helpers

private extension InnerTubeBrowseParser {
    static let maxDepth = 128

    struct ContinuationCollector {
        var fromItemRenderer: String?
        var fromCommand: String?
        var fromNextContinuationData: String?

        var bestToken: String? {
            fromItemRenderer ?? fromCommand ?? fromNextContinuationData
        }

        mutating func inspect(
            _ dict: [String: Any],
            insideReloadContinuationData: Bool,
            insideContinuationItemRenderer: Bool
        ) {
            if !insideReloadContinuationData,
               let command = dict["continuationCommand"] as? [String: Any],
               let token = InnerTubeBrowseParser.nonEmptyTrimmed(command["token"] as? String)
            {
                if insideContinuationItemRenderer, fromItemRenderer == nil {
                    fromItemRenderer = token
                }
                if fromCommand == nil {
                    fromCommand = token
                }
            }
            if fromNextContinuationData == nil,
               let nextData = dict["nextContinuationData"] as? [String: Any],
               let token = InnerTubeBrowseParser.nonEmptyTrimmed(nextData["continuation"] as? String)
            {
                fromNextContinuationData = token
            }
        }
    }

    static func decodeRootObject(from data: Data, context: String) throws -> [String: Any] {
        guard !data.isEmpty else {
            throw DomainError.decodingError("Empty InnerTube \(context) response payload.")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw DomainError.decodingError("Failed to parse InnerTube \(context) JSON: \(error.localizedDescription)")
        }
        guard let root = parsed as? [String: Any] else {
            throw DomainError.decodingError("InnerTube \(context) JSON root must be an object.")
        }
        return root
    }

    static func browseContentRoots(from root: [String: Any]) -> [Any] {
        let candidateKeys = ["contents", "onResponseReceivedActions", "onResponseReceivedEndpoints", "items"]
        let roots = candidateKeys.compactMap { root[$0] }
        return roots.isEmpty ? [root] : roots
    }

    static func findFirst<Value>(
        in node: Any?,
        excludingKey: String? = nil,
        depth: Int = 0,
        match: ([String: Any]) -> Value?
    ) -> Value? {
        guard depth <= maxDepth, let node else { return nil }
        if let array = node as? [Any] {
            for element in array {
                if let found = findFirst(in: element, excludingKey: excludingKey, depth: depth + 1, match: match) {
                    return found
                }
            }
            return nil
        }
        guard let dict = node as? [String: Any] else { return nil }
        if let matched = match(dict) {
            return matched
        }
        for key in dict.keys.sorted() where key != excludingKey {
            if let found = findFirst(in: dict[key], excludingKey: excludingKey, depth: depth + 1, match: match) {
                return found
            }
        }
        return nil
    }
}

// MARK: - FEhistory & FEsubscriptions Renderers

private extension InnerTubeBrowseParser {
    static func traverseHistoryNode(
        _ node: Any,
        syncedAt: Int,
        depth: Int,
        insideReloadContinuationData: Bool,
        insideContinuationItemRenderer: Bool,
        into results: inout [WatchHistoryEntry],
        continuations: inout ContinuationCollector
    ) {
        guard depth <= maxDepth else { return }
        if let array = node as? [Any] {
            for element in array {
                traverseHistoryNode(
                    element,
                    syncedAt: syncedAt,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData,
                    insideContinuationItemRenderer: insideContinuationItemRenderer,
                    into: &results,
                    continuations: &continuations
                )
            }
            return
        }
        guard let dict = node as? [String: Any] else { return }

        continuations.inspect(
            dict,
            insideReloadContinuationData: insideReloadContinuationData,
            insideContinuationItemRenderer: insideContinuationItemRenderer
        )

        var handledKeys: Set<String> = []
        for key in ["videoRenderer", "compactVideoRenderer"] {
            if let renderer = dict[key] as? [String: Any] {
                handledKeys.insert(key)
                if let entry = parseStandardVideoRenderer(renderer, syncedAt: syncedAt) {
                    results.append(entry)
                }
            }
        }
        if let lockup = dict["lockupViewModel"] as? [String: Any] {
            handledKeys.insert("lockupViewModel")
            if let entry = parseLockupViewModel(lockup, syncedAt: syncedAt) {
                results.append(entry)
            }
        }

        for key in dict.keys.sorted() where !handledKeys.contains(key) {
            if let child = dict[key] {
                traverseHistoryNode(
                    child,
                    syncedAt: syncedAt,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData || key == "reloadContinuationData",
                    insideContinuationItemRenderer: insideContinuationItemRenderer || key == "continuationItemRenderer",
                    into: &results,
                    continuations: &continuations
                )
            }
        }
    }

    static func parseStandardVideoRenderer(_ renderer: [String: Any], syncedAt: Int) -> WatchHistoryEntry? {
        guard let videoId = renderer["videoId"] as? String, isValidVideoID(videoId) else {
            return nil
        }

        let percentWatched = extractResumePercent(fromOverlays: renderer["thumbnailOverlays"]) ?? 100
        let durationSec = extractDurationSeconds(fromRenderer: renderer)
        let progressSec = computeProgressSeconds(totalSeconds: durationSec, percentWatched: percentWatched)

        return WatchHistoryEntry(
            videoId: videoId,
            watchedAt: syncedAt,
            progressSec: progressSec,
            percentWatched: percentWatched,
            allowReplay: false,
            source: .ytHistorySync
        )
    }

    static func parseLockupViewModel(_ lockup: [String: Any], syncedAt: Int) -> WatchHistoryEntry? {
        if let contentType = lockup["contentType"] as? String {
            let upper = contentType.uppercased()
            guard upper.contains("VIDEO") || upper.contains("CLIP") else {
                return nil
            }
        }

        guard let videoId = extractLockupVideoID(from: lockup), isValidVideoID(videoId) else {
            return nil
        }

        let percentWatched = extractResumePercent(fromOverlays: lockup["thumbnailOverlays"])
            ?? findFirst(in: lockup["contentImage"]) { dict -> Int? in
                if let bar = dict["thumbnailOverlayProgressBarViewModel"] as? [String: Any] {
                    return extractClampedPercent(bar["startPercent"])
                }
                if let resume = dict["thumbnailOverlayResumePlaybackRenderer"] as? [String: Any] {
                    return extractClampedPercent(resume["percentDurationWatched"])
                }
                return nil
            }
            ?? 100

        let durationSec = extractDurationSeconds(fromRenderer: lockup)
            ?? findFirst(in: lockup["contentImage"]) { dict -> Int? in
                if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any],
                   let text = extractText(from: badge["text"])
                {
                    return parseDurationSeconds(from: text)
                }
                if let status = dict["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let text = extractText(from: status["text"])
                {
                    return parseDurationSeconds(from: text)
                }
                return nil
            }

        let progressSec = computeProgressSeconds(totalSeconds: durationSec, percentWatched: percentWatched)
        return WatchHistoryEntry(
            videoId: videoId,
            watchedAt: syncedAt,
            progressSec: progressSec,
            percentWatched: percentWatched,
            allowReplay: false,
            source: .ytHistorySync
        )
    }

    static func extractLockupVideoID(from lockup: [String: Any]) -> String? {
        if let direct = lockup["videoId"] as? String, isValidVideoID(direct) {
            return direct
        }
        if let contentId = lockup["contentId"] as? String, isValidVideoID(contentId) {
            return contentId
        }
        if let rendererContext = lockup["rendererContext"] as? [String: Any],
           let commandContext = rendererContext["commandContext"] as? [String: Any],
           let onTap = commandContext["onTap"] as? [String: Any],
           let command = onTap["innertubeCommand"] as? [String: Any],
           let watchEndpoint = command["watchEndpoint"] as? [String: Any],
           let endpointVideoId = watchEndpoint["videoId"] as? String,
           isValidVideoID(endpointVideoId)
        {
            return endpointVideoId
        }
        return nil
    }

    static func traverseSubscriptionsNode(
        _ node: Any,
        depth: Int,
        insideReloadContinuationData: Bool,
        insideContinuationItemRenderer: Bool,
        into results: inout [Channel],
        continuations: inout ContinuationCollector
    ) {
        guard depth <= maxDepth else { return }
        if let array = node as? [Any] {
            for element in array {
                traverseSubscriptionsNode(
                    element,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData,
                    insideContinuationItemRenderer: insideContinuationItemRenderer,
                    into: &results,
                    continuations: &continuations
                )
            }
            return
        }
        guard let dict = node as? [String: Any] else { return }

        continuations.inspect(
            dict,
            insideReloadContinuationData: insideReloadContinuationData,
            insideContinuationItemRenderer: insideContinuationItemRenderer
        )

        var handledKeys: Set<String> = []
        for key in ["channelRenderer", "gridChannelRenderer"] {
            if let renderer = dict[key] as? [String: Any] {
                handledKeys.insert(key)
                if let channel = parseChannelRenderer(renderer) {
                    results.append(channel)
                }
            }
        }
        if let guideEntry = dict["guideEntryRenderer"] as? [String: Any] {
            handledKeys.insert("guideEntryRenderer")
            if let channel = parseGuideEntryRenderer(guideEntry) {
                results.append(channel)
            }
        }

        for key in dict.keys.sorted() where !handledKeys.contains(key) {
            if let child = dict[key] {
                traverseSubscriptionsNode(
                    child,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData || key == "reloadContinuationData",
                    insideContinuationItemRenderer: insideContinuationItemRenderer || key == "continuationItemRenderer",
                    into: &results,
                    continuations: &continuations
                )
            }
        }
    }

    static func parseChannelRenderer(_ renderer: [String: Any]) -> Channel? {
        let browseEndpoint = (renderer["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
        let candidateId = nonEmptyTrimmed(renderer["channelId"] as? String)
            ?? nonEmptyTrimmed(browseEndpoint?["browseId"] as? String)
        guard let channelId = candidateId, isValidChannelID(channelId) else {
            return nil
        }

        return Channel(
            channelId: channelId,
            title: extractText(from: renderer["title"]) ?? channelId,
            handle: extractHandle(from: browseEndpoint?["canonicalBaseUrl"] as? String),
            thumbnailURL: extractBestThumbnailURL(from: renderer["thumbnail"]),
            isSubscribed: true
        )
    }

    static func parseGuideEntryRenderer(_ renderer: [String: Any]) -> Channel? {
        let browseEndpoint = (renderer["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
        guard let browseId = nonEmptyTrimmed(browseEndpoint?["browseId"] as? String),
              isValidChannelID(browseId)
        else {
            return nil
        }

        let title = extractText(from: renderer["formattedTitle"])
            ?? extractText(from: renderer["title"])
            ?? browseId

        return Channel(
            channelId: browseId,
            title: title,
            handle: extractHandle(from: browseEndpoint?["canonicalBaseUrl"] as? String),
            thumbnailURL: extractBestThumbnailURL(from: renderer["thumbnail"]),
            isSubscribed: true
        )
    }

    // MARK: - Feed Video Renderers (`FEwhat_to_watch`, `FEsubscriptions`, `VLWL`)

    static let ignoredFeedContainerKeys: Set<String> = [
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
        "topbar",
        "header",
        "responseContext",
        "trackingParams"
    ]

    static func traverseFeedVideoNode(
        _ node: Any,
        syncedAt: Int,
        depth: Int,
        insideReloadContinuationData: Bool,
        insideContinuationItemRenderer: Bool,
        nextRank: inout Int,
        into results: inout [InnerTubeFeedVideo],
        continuations: inout ContinuationCollector
    ) {
        guard depth <= maxDepth else { return }
        if let array = node as? [Any] {
            for element in array {
                traverseFeedVideoNode(
                    element,
                    syncedAt: syncedAt,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData,
                    insideContinuationItemRenderer: insideContinuationItemRenderer,
                    nextRank: &nextRank,
                    into: &results,
                    continuations: &continuations
                )
            }
            return
        }
        guard let dict = node as? [String: Any] else { return }

        continuations.inspect(
            dict,
            insideReloadContinuationData: insideReloadContinuationData,
            insideContinuationItemRenderer: insideContinuationItemRenderer
        )

        var handledKeys: Set<String> = []
        for key in ["videoRenderer", "gridVideoRenderer", "compactVideoRenderer", "playlistVideoRenderer"] {
            if let renderer = dict[key] as? [String: Any] {
                handledKeys.insert(key)
                if let item = parseFeedVideoRenderer(renderer, syncedAt: syncedAt, rank: nextRank) {
                    results.append(item)
                    nextRank += 1
                }
            }
        }
        if let lockup = dict["lockupViewModel"] as? [String: Any] {
            handledKeys.insert("lockupViewModel")
            if let item = parseFeedLockupViewModel(lockup, syncedAt: syncedAt, rank: nextRank) {
                results.append(item)
                nextRank += 1
            }
        }

        for key in dict.keys.sorted() where !handledKeys.contains(key) && !ignoredFeedContainerKeys.contains(key) {
            if let child = dict[key] {
                traverseFeedVideoNode(
                    child,
                    syncedAt: syncedAt,
                    depth: depth + 1,
                    insideReloadContinuationData: insideReloadContinuationData || key == "reloadContinuationData",
                    insideContinuationItemRenderer: insideContinuationItemRenderer || key == "continuationItemRenderer",
                    nextRank: &nextRank,
                    into: &results,
                    continuations: &continuations
                )
            }
        }
    }

    static func parseFeedVideoRenderer(
        _ renderer: [String: Any],
        syncedAt: Int,
        rank: Int
    ) -> InnerTubeFeedVideo? {
        guard let videoId = renderer["videoId"] as? String, isValidVideoID(videoId) else {
            return nil
        }
        let nav = renderer["navigationEndpoint"] as? [String: Any]
        if nav?["reelWatchEndpoint"] != nil {
            return nil
        }
        let title = extractText(from: renderer["title"]) ?? ""
        guard !title.isEmpty else { return nil }

        let (channelId, channelTitle) = extractFeedChannelInfo(from: renderer)
        let durationSec = extractDurationSeconds(fromRenderer: renderer)
        let isShort = isShortRenderer(renderer, durationSec: durationSec)
        let isLive = isLiveOrUpcomingRenderer(renderer)
        guard !isShort, !isLive else { return nil }
        let viewText = extractText(from: renderer["viewCountText"]) ?? extractText(from: renderer["shortViewCountText"])
        let viewCount = viewText.flatMap(parseApproximateViewCount)
        let publishedText = extractText(from: renderer["publishedTimeText"])
        let estimatedPublishedAt = publishedText.flatMap { parseApproximatePublishedAt(from: $0, now: syncedAt) }

        return InnerTubeFeedVideo(
            videoId: videoId,
            title: title,
            channelId: channelId,
            channelTitle: channelTitle,
            durationSec: durationSec,
            viewCount: viewCount,
            thumbnailURL: extractBestThumbnailURL(from: renderer["thumbnail"]),
            isShort: isShort,
            isLiveOrUpcoming: isLive,
            publishedTimeText: publishedText,
            estimatedPublishedAt: estimatedPublishedAt,
            rank: rank
        )
    }

    static func parseFeedLockupViewModel(
        _ lockup: [String: Any],
        syncedAt: Int,
        rank: Int
    ) -> InnerTubeFeedVideo? {
        if let contentType = lockup["contentType"] as? String {
            let upper = contentType.uppercased()
            guard upper.contains("VIDEO") || upper.contains("CLIP") else { return nil }
            if upper.contains("SHORT") || upper.contains("PLAYLIST") || upper.contains("RADIO") {
                return nil
            }
        }
        guard let videoId = extractLockupVideoID(from: lockup), isValidVideoID(videoId) else {
            return nil
        }

        let lockupMeta = (lockup["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
        let title = extractText(from: lockupMeta?["title"]) ?? extractText(from: lockup["title"]) ?? ""
        guard !title.isEmpty else { return nil }

        var channelTitle: String?
        var channelId: String?
        var viewCount: Int?
        var publishedText: String?

        if let contentMeta = (lockupMeta?["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any],
           let rows = contentMeta["metadataRows"] as? [[String: Any]] {
            for (rowIndex, row) in rows.enumerated() {
                guard let parts = row["metadataParts"] as? [[String: Any]] else { continue }
                for part in parts {
                    guard let text = extractText(from: part["text"]) else { continue }
                    if rowIndex == 0 && channelTitle == nil {
                        channelTitle = text
                    } else if viewCount == nil, let parsedViews = parseApproximateViewCount(text) {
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
           let browse = inner["browseEndpoint"] as? [String: Any],
           let browseId = browse["browseId"] as? String,
           isValidChannelID(browseId) {
            channelId = browseId
        }

        let durationSec = extractDurationSeconds(fromRenderer: lockup)
            ?? findFirst(in: lockup["contentImage"]) { dict -> Int? in
                if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any],
                   let text = extractText(from: badge["text"]) {
                    return parseDurationSeconds(from: text)
                }
                if let status = dict["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let text = extractText(from: status["text"]) {
                    return parseDurationSeconds(from: text)
                }
                return nil
            }

        let isLive: Bool = findFirst(in: lockup["contentImage"]) { dict -> Bool? in
            if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any] {
                let style = (badge["badgeStyle"] as? String)?.uppercased() ?? ""
                let text = extractText(from: badge["text"])?.uppercased() ?? ""
                if style.contains("LIVE") || text == "LIVE" || text == "UPCOMING" || text == "PREMIERE" {
                    return true
                }
            }
            return nil
        } ?? false

        let thumbnailURL: String? = findFirst(in: lockup["contentImage"]) { dict -> String? in
            if let sources = dict["sources"] as? [[String: Any]] {
                var bestURL: String?
                var bestWidth = -1
                for source in sources {
                    guard let raw = nonEmptyTrimmed(source["url"] as? String) else { continue }
                    let normalized = raw.hasPrefix("//") ? "https:\(raw)" : raw
                    let width = (source["width"] as? NSNumber)?.intValue ?? 0
                    if bestURL == nil || width >= bestWidth {
                        bestURL = normalized
                        bestWidth = width
                    }
                }
                return bestURL
            }
            return nil
        } ?? extractBestThumbnailURL(from: lockup["thumbnail"])

        let isShort = (durationSec ?? 61) <= 60 && title.lowercased().contains("#shorts")
        guard !isShort, !isLive else { return nil }
        let estimatedPublishedAt = publishedText.flatMap { parseApproximatePublishedAt(from: $0, now: syncedAt) }

        return InnerTubeFeedVideo(
            videoId: videoId,
            title: title,
            channelId: channelId,
            channelTitle: channelTitle,
            durationSec: durationSec,
            viewCount: viewCount,
            thumbnailURL: thumbnailURL,
            isShort: isShort,
            isLiveOrUpcoming: isLive,
            publishedTimeText: publishedText,
            estimatedPublishedAt: estimatedPublishedAt,
            rank: rank
        )
    }

    static func extractFeedChannelInfo(from renderer: [String: Any]) -> (String?, String?) {
        let candidates: [Any?] = [
            renderer["ownerText"],
            renderer["longBylineText"],
            renderer["shortBylineText"]
        ]
        for candidate in candidates {
            guard let dict = candidate as? [String: Any] else { continue }
            let title = extractText(from: dict)
            var channelId: String?
            if let runs = dict["runs"] as? [[String: Any]] {
                for run in runs {
                    if let nav = run["navigationEndpoint"] as? [String: Any],
                       let browse = nav["browseEndpoint"] as? [String: Any],
                       let browseId = nonEmptyTrimmed(browse["browseId"] as? String),
                       isValidChannelID(browseId) {
                        channelId = browseId
                        break
                    }
                }
            }
            if title != nil || channelId != nil {
                return (channelId, title)
            }
        }
        return (nil, nil)
    }

    static func isShortRenderer(_ renderer: [String: Any], durationSec: Int?) -> Bool {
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
            let title = (extractText(from: renderer["title"]) ?? "").lowercased()
            if title.contains("#shorts") || title.contains("#short") {
                return true
            }
        }
        return false
    }

    static func isLiveOrUpcomingRenderer(_ renderer: [String: Any]) -> Bool {
        if renderer["upcomingEventData"] != nil {
            return true
        }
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
                    let text = (extractText(from: status["text"]) ?? "").uppercased()
                    if style == "LIVE" || style == "UPCOMING" || text == "LIVE" || text == "UPCOMING" {
                        return true
                    }
                }
            }
        }
        return false
    }

    static func parseApproximateViewCount(_ raw: String) -> Int? {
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

    static func parseApproximatePublishedAt(from raw: String, now: Int) -> Int? {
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
}

// MARK: - Primitive Extraction Helpers

private extension InnerTubeBrowseParser {
    static func extractResumePercent(fromOverlays overlaysAny: Any?) -> Int? {
        guard let overlays = overlaysAny as? [[String: Any]] else { return nil }
        for overlay in overlays {
            if let resume = overlay["thumbnailOverlayResumePlaybackRenderer"] as? [String: Any],
               let percent = extractClampedPercent(resume["percentDurationWatched"])
            {
                return percent
            }
        }
        return nil
    }

    static func extractDurationSeconds(fromRenderer renderer: [String: Any]) -> Int? {
        if let lengthText = extractText(from: renderer["lengthText"]),
           let parsed = parseDurationSeconds(from: lengthText)
        {
            return parsed
        }
        if let overlays = renderer["thumbnailOverlays"] as? [[String: Any]] {
            for overlay in overlays {
                if let timeStatus = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let text = extractText(from: timeStatus["text"]),
                   let parsed = parseDurationSeconds(from: text)
                {
                    return parsed
                }
            }
        }
        return nil
    }

    static func extractText(from value: Any?) -> String? {
        if let string = value as? String {
            return nonEmptyTrimmed(string)
        }
        guard let dict = value as? [String: Any] else { return nil }
        if let simple = nonEmptyTrimmed(dict["simpleText"] as? String) {
            return simple
        }
        if let content = nonEmptyTrimmed(dict["content"] as? String) {
            return content
        }
        if let runs = dict["runs"] as? [[String: Any]] {
            let combined = runs.compactMap { $0["text"] as? String }.joined()
            return nonEmptyTrimmed(combined)
        }
        return nil
    }

    static func extractHandle(from canonicalBaseURL: String?) -> String? {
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

    static func extractBestThumbnailURL(from thumbnailValue: Any?) -> String? {
        guard let dict = thumbnailValue as? [String: Any],
              let thumbnails = dict["thumbnails"] as? [[String: Any]],
              !thumbnails.isEmpty
        else {
            return nil
        }

        var bestURL: String?
        var bestWidth = -1
        for item in thumbnails {
            guard let rawURL = nonEmptyTrimmed(item["url"] as? String) else { continue }
            let normalized = rawURL.hasPrefix("//") ? "https:\(rawURL)" : rawURL
            let width = (item["width"] as? NSNumber)?.intValue ?? 0
            if bestURL == nil || width >= bestWidth {
                bestURL = normalized
                bestWidth = width
            }
        }
        return bestURL
    }

    static func extractClampedPercent(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite else { return nil }
            if doubleValue <= 0 { return 0 }
            if doubleValue >= 100 { return 100 }
            return Int(doubleValue)
        }
        if let string = value as? String,
           let parsed = Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            return min(100, max(0, parsed))
        }
        return nil
    }

    static func computeProgressSeconds(totalSeconds: Int?, percentWatched: Int) -> Int {
        guard let totalSeconds, totalSeconds > 0 else { return 0 }
        let clampedPercent = min(100, max(0, percentWatched))
        let (quotient, remainder) = totalSeconds.quotientAndRemainder(dividingBy: 100)
        return quotient * clampedPercent + (remainder * clampedPercent) / 100
    }

    static func hasOnlyIdentifierBytes(_ string: String) -> Bool {
        for byte in string.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isUpper = byte >= 0x41 && byte <= 0x5A
            let isLower = byte >= 0x61 && byte <= 0x7A
            let isSymbol = byte == 0x2D || byte == 0x5F
            if !(isDigit || isUpper || isLower || isSymbol) {
                return false
            }
        }
        return true
    }

    static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }
}
