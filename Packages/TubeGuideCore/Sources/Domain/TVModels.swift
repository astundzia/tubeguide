import Foundation

// MARK: - InnerTube Stream Resolution Contract (tvOS Standalone Player)

/// Client profile identity used by `InnerTubeClient` (`VISIONOS` primary, `IOS` fallback).
public enum InnerTubeClientProfileID: String, Sendable, Codable, CaseIterable, Hashable {
    case visionOS = "VISIONOS"
    case iOS = "IOS"
}

/// Resolved adaptive HLS stream + telemetry tracking metadata returned by InnerTube `/player`.
public struct StreamResolution: Sendable, Codable, Equatable, Hashable {
    public var videoId: String
    public var hlsManifestURL: URL
    public var durationSec: Int
    public var loudnessDb: Double?
    public var playbackTrackingURL: URL?
    public var watchtimeTrackingURL: URL?
    public var cpn: String
    public var isLive: Bool
    public var profileUsed: InnerTubeClientProfileID
    public var resolvedAt: Int

    public init(
        videoId: String,
        hlsManifestURL: URL,
        durationSec: Int,
        loudnessDb: Double? = nil,
        playbackTrackingURL: URL? = nil,
        watchtimeTrackingURL: URL? = nil,
        cpn: String,
        isLive: Bool = false,
        profileUsed: InnerTubeClientProfileID = .visionOS,
        resolvedAt: Int = Int(Date().timeIntervalSince1970)
    ) {
        self.videoId = videoId
        self.hlsManifestURL = hlsManifestURL
        self.durationSec = durationSec
        self.loudnessDb = loudnessDb
        self.playbackTrackingURL = playbackTrackingURL
        self.watchtimeTrackingURL = watchtimeTrackingURL
        self.cpn = cpn
        self.isLive = isLive
        self.profileUsed = profileUsed
        self.resolvedAt = resolvedAt
    }
}

/// Protocol for resolving direct playable YouTube HLS streams on tvOS without `WKWebView`.
public protocol StreamResolving: Sendable {
    func resolveStream(videoId: String) async throws -> StreamResolution
}

/// Protocol for reporting `/api/stats/playback` and `/api/stats/watchtime` heartbeats from native `AVPlayer`.
public protocol WatchtimeHeartbeatReporting: Sendable {
    func reportPlaybackStart(resolution: StreamResolution, currentTimeSec: Double) async
    func reportWatchtimeHeartbeat(
        resolution: StreamResolution,
        startSec: Double,
        endSec: Double,
        isPlaying: Bool
    ) async
}

// MARK: - tvOS Top Shelf & Deep Link Models

/// Deep link routes handled by TubeGuide (`tubeguide://tune/ch/04`).
public enum TubeGuideDeepLink: Sendable, Equatable, Hashable {
    case tuneChannelNumber(Int)
    case tuneThemeId(String)

    public var url: URL? {
        switch self {
        case .tuneChannelNumber(let number):
            let clamped = max(0, number)
            let formatted = clamped < 10 ? "0\(clamped)" : "\(clamped)"
            return URL(string: "tubeguide://tune/ch/\(formatted)")
        case .tuneThemeId(let themeId):
            guard !themeId.isEmpty else { return nil }
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "/")
            guard let encoded = themeId.addingPercentEncoding(withAllowedCharacters: allowed),
                  !encoded.isEmpty else {
                return nil
            }
            var components = URLComponents()
            components.scheme = "tubeguide"
            components.host = "tune"
            components.percentEncodedPath = "/theme/\(encoded)"
            return components.url
        }
    }

    public static func parse(_ url: URL) -> TubeGuideDeepLink? {
        guard url.scheme?.lowercased() == "tubeguide",
              url.host?.lowercased() == "tune"
        else {
            return nil
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let rawSegments = components.percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard rawSegments.count == 2 else { return nil }
        switch rawSegments[0].lowercased() {
        case "ch":
            guard let num = Int(rawSegments[1]), num >= 0 else { return nil }
            return .tuneChannelNumber(num)
        case "theme":
            guard let decoded = rawSegments[1].removingPercentEncoding, !decoded.isEmpty else {
                return nil
            }
            return .tuneThemeId(decoded)
        default:
            return nil
        }
    }
}

/// Lightweight `ON NOW` card cached in the shared App Group (`group.com.astundzia.tubeguide`)
/// so `TubeGuideTVTopShelf` displays live channel cards with zero SQLite locking contention.
public struct TopShelfChannelCard: Sendable, Codable, Equatable, Hashable, Identifiable {
    public var id: String { "\(themeId)-\(videoId)" }
    public var themeId: String
    public var channelNumber: Int
    public var themeName: String
    public var themeColorHex: String
    public var videoId: String
    public var videoTitle: String
    public var creatorTitle: String
    public var thumbnailURL: String?
    public var startTime: Int
    public var endTime: Int

    public init(
        themeId: String,
        channelNumber: Int,
        themeName: String,
        themeColorHex: String,
        videoId: String,
        videoTitle: String,
        creatorTitle: String,
        thumbnailURL: String? = nil,
        startTime: Int,
        endTime: Int
    ) {
        self.themeId = themeId
        self.channelNumber = channelNumber
        self.themeName = themeName
        self.themeColorHex = themeColorHex
        self.videoId = videoId
        self.videoTitle = videoTitle
        self.creatorTitle = creatorTitle
        self.thumbnailURL = thumbnailURL
        self.startTime = startTime
        self.endTime = endTime
    }

    public var formattedChannelNumber: String {
        if channelNumber >= 0 && channelNumber < 10 {
            return "CH 0\(channelNumber)"
        }
        return "CH \(channelNumber)"
    }

    public var deepLinkURL: URL? {
        TubeGuideDeepLink.tuneChannelNumber(channelNumber).url
    }
}

/// Snapshot persisted to the App Group container for `TubeGuideTVTopShelf`.
public struct TopShelfSnapshot: Sendable, Codable, Equatable {
    public static let appGroupIdentifier = "group.com.astundzia.tubeguide"
    public static let snapshotFileName = "topshelf-on-now-v1.json"

    public var generatedAt: Int
    public var cards: [TopShelfChannelCard]

    public init(generatedAt: Int, cards: [TopShelfChannelCard]) {
        self.generatedAt = generatedAt
        self.cards = cards
    }
}
