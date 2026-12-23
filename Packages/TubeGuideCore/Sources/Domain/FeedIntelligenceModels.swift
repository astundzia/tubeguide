import Foundation

// MARK: - Canonical Built-in Theme Identifiers

/// Well-known built-in starter & smart feed theme IDs shared across Domain, Scheduler, SharedUI, and Apps.
public enum SpecialThemeIDs: Sendable {
    /// CH 02 — All subscribed YouTube channels.
    public static let allSubscriptions = "starter-all-subscriptions"
    /// CH 01 — Personalized YouTube Home ("For You") + Topic Chips + Up Next feed channel.
    public static let forYouFeed = "starter-for-you"
    /// CH 03 — User's YouTube Watch Later (`VLWL`) queue as a playable TV channel.
    public static let watchLater = "starter-watch-later"

    /// Returns `true` when `themeId` is one of the dedicated feed-backed smart channels
    /// (`For You` or `Watch Later`) rather than a creator/topic theme.
    public static func isDedicatedFeedChannel(_ themeId: String) -> Bool {
        themeId == forYouFeed || themeId == watchLater
    }

    /// Returns `true` when `themeId` is a catch-all or feed channel that should not be a target
    /// of automatic semantic topic routing.
    public static func isExcludedFromSmartTopicRouting(_ themeId: String) -> Bool {
        themeId == allSubscriptions || themeId == forYouFeed || themeId == watchLater
    }
}

// MARK: - Feed Sources & Signals

/// Origin of a YouTube personalized feed observation stored in `feed_signals`.
public enum VideoFeedSource: String, Sendable, Codable, CaseIterable, Hashable {
    case homeFeed = "home_feed"
    case homeTopicChip = "home_topic_chip"
    case subscriptionsFeed = "subscriptions_feed"
    case watchLater = "watch_later"
    case likedVideos = "liked_videos"
    case relatedUpNext = "related_up_next"
    case channelTag = "channel_tag"

    public var shortBadge: String {
        switch self {
        case .homeFeed: return "For You"
        case .homeTopicChip: return "Topic Feed"
        case .subscriptionsFeed: return "Sub Feed"
        case .watchLater: return "Watch Later"
        case .likedVideos: return "Liked"
        case .relatedUpNext: return "Up Next"
        case .channelTag: return "Tag Feed"
        }
    }

    public var displayName: String {
        switch self {
        case .homeFeed: return "YouTube Home Feed"
        case .homeTopicChip: return "YouTube Topic Feed"
        case .subscriptionsFeed: return "Subscriptions Feed"
        case .watchLater: return "Watch Later"
        case .likedVideos: return "Liked Videos"
        case .relatedUpNext: return "Up Next Recommendation"
        case .channelTag: return "Channel Topic Tag"
        }
    }

    public var systemImage: String {
        switch self {
        case .homeFeed: return "sparkles"
        case .homeTopicChip: return "tag.fill"
        case .subscriptionsFeed: return "bell.badge.fill"
        case .watchLater: return "clock.badge.checkmark"
        case .likedVideos: return "hand.thumbsup.fill"
        case .relatedUpNext: return "arrow.triangle.branch"
        case .channelTag: return "number"
        }
    }

    /// Higher priority badges win when a video appears in multiple feeds.
    public var badgePriority: Int {
        switch self {
        case .watchLater: return 6
        case .homeFeed: return 5
        case .homeTopicChip: return 4
        case .channelTag: return 4
        case .relatedUpNext: return 3
        case .subscriptionsFeed: return 2
        case .likedVideos: return 1
        }
    }
}

/// Recorded observation of a video appearing on one of the user's personalized YouTube feeds.
public struct FeedSignal: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { "\(videoId):\(source.rawValue)" }
    public var videoId: String
    public var source: VideoFeedSource
    public var rank: Int
    public var topicLabel: String?
    public var sourceVideoId: String?
    public var seenAt: Int

    public init(
        videoId: String,
        source: VideoFeedSource,
        rank: Int = 0,
        topicLabel: String? = nil,
        sourceVideoId: String? = nil,
        seenAt: Int
    ) {
        self.videoId = videoId
        self.source = source
        self.rank = max(0, rank)
        self.topicLabel = topicLabel
        self.sourceVideoId = sourceVideoId
        self.seenAt = seenAt
    }
}

// MARK: - Smart Theme Routing Assignment

/// Engine that produced a `SmartThemeAssignment`.
public enum SmartThemeAssignmentSource: String, Sendable, Codable, CaseIterable, Hashable {
    case localHeuristic = "local_heuristic"
    case geminiDecisions = "gemini_decisions"
    case hybrid = "hybrid"

    public var isGeminiBacked: Bool {
        self == .geminiDecisions || self == .hybrid
    }
}

/// Automatic high-confidence mapping of a video (e.g. from Home Feed, Tag Feed, or Up Next) into a user theme.
public struct SmartThemeAssignment: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { "\(videoId):\(themeId)" }
    public var videoId: String
    public var themeId: String
    public var confidence: Double
    public var reason: String
    public var assignedAt: Int
    public var source: SmartThemeAssignmentSource
    public var modelName: String?
    public var modelConfidence: Double?

    public init(
        videoId: String,
        themeId: String,
        confidence: Double,
        reason: String,
        assignedAt: Int,
        source: SmartThemeAssignmentSource = .localHeuristic,
        modelName: String? = nil,
        modelConfidence: Double? = nil
    ) {
        self.videoId = videoId
        self.themeId = themeId
        self.confidence = confidence.isFinite ? min(1.0, max(0.0, confidence)) : 0.0
        self.reason = reason
        self.assignedAt = assignedAt
        self.source = source
        self.modelName = modelName
        self.modelConfidence = modelConfidence.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case videoId
        case themeId
        case confidence
        case reason
        case assignedAt
        case source
        case modelName
        case modelConfidence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let videoId = try container.decode(String.self, forKey: .videoId)
        let themeId = try container.decode(String.self, forKey: .themeId)
        let confidence = try container.decode(Double.self, forKey: .confidence)
        let reason = try container.decode(String.self, forKey: .reason)
        let assignedAt = try container.decode(Int.self, forKey: .assignedAt)
        let source = (try? container.decodeIfPresent(SmartThemeAssignmentSource.self, forKey: .source)) ?? .localHeuristic
        let modelName = try container.decodeIfPresent(String.self, forKey: .modelName)
        let modelConfidence = try container.decodeIfPresent(Double.self, forKey: .modelConfidence)
        self.init(
            videoId: videoId,
            themeId: themeId,
            confidence: confidence,
            reason: reason,
            assignedAt: assignedAt,
            source: source,
            modelName: modelName,
            modelConfidence: modelConfidence
        )
    }
}

// MARK: - Local Taste / Interaction Signals

/// User interaction events feeding local creator affinity & duration preference learning.
public enum VideoInteractionKind: String, Sendable, Codable, CaseIterable, Hashable {
    case like
    case dislike
    case quickSkip = "quick_skip"
    case snooze
    case dismiss
    case finish
    case showLess = "show_less"
}

public struct VideoInteractionSignal: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { "\(videoId):\(kind.rawValue)" }
    public var videoId: String
    public var channelId: String
    public var kind: VideoInteractionKind
    public var recordedAt: Int

    public init(
        videoId: String,
        channelId: String,
        kind: VideoInteractionKind,
        recordedAt: Int
    ) {
        self.videoId = videoId
        self.channelId = channelId
        self.kind = kind
        self.recordedAt = recordedAt
    }
}

// MARK: - Passive Up Next / Related Video Stub

/// Lightweight related-video metadata harvested passively from `window.ytInitialData` on a `/watch` page.
public struct RelatedVideoStub: Sendable, Codable, Equatable, Hashable {
    public var videoId: String
    public var title: String
    public var channelId: String?
    public var channelTitle: String?
    public var durationSec: Int?
    public var viewCount: Int?
    public var thumbnailURL: String?
    public var rank: Int

    public init(
        videoId: String,
        title: String,
        channelId: String? = nil,
        channelTitle: String? = nil,
        durationSec: Int? = nil,
        viewCount: Int? = nil,
        thumbnailURL: String? = nil,
        rank: Int = 0
    ) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelTitle = channelTitle
        self.durationSec = durationSec
        self.viewCount = viewCount
        self.thumbnailURL = thumbnailURL
        self.rank = max(0, rank)
    }
}

// MARK: - Feed Sync Runtime Status

/// Snapshot of the background YouTube Home / Subscriptions / Watch Later feed sync service.
public struct FeedSyncStatus: Sendable, Codable, Equatable {
    public var isRunning: Bool
    public var lastSyncAt: Int?
    public var homeFeedCount: Int
    public var subscriptionsFeedCount: Int
    public var watchLaterCount: Int
    public var tagFeedCount: Int
    public var routedVideoCount: Int
    public var lastError: String?

    public init(
        isRunning: Bool = false,
        lastSyncAt: Int? = nil,
        homeFeedCount: Int = 0,
        subscriptionsFeedCount: Int = 0,
        watchLaterCount: Int = 0,
        tagFeedCount: Int = 0,
        routedVideoCount: Int = 0,
        lastError: String? = nil
    ) {
        self.isRunning = isRunning
        self.lastSyncAt = lastSyncAt
        self.homeFeedCount = max(0, homeFeedCount)
        self.subscriptionsFeedCount = max(0, subscriptionsFeedCount)
        self.watchLaterCount = max(0, watchLaterCount)
        self.tagFeedCount = max(0, tagFeedCount)
        self.routedVideoCount = max(0, routedVideoCount)
        self.lastError = lastError
    }

    public var totalSyncedFeedVideos: Int {
        homeFeedCount + subscriptionsFeedCount + watchLaterCount + tagFeedCount
    }
}
