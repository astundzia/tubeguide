import Foundation

/// Extracts YouTube video identifiers from standard watch, mobile, YouTube Music,
/// short (`youtu.be`), Shorts, embed, and live URLs.
public struct YouTubeURLVideoIDExtractor: Sendable {
    private static let youtubeHosts: Set<String> = [
        "youtube.com",
        "www.youtube.com",
        "m.youtube.com",
        "music.youtube.com",
        "youtube-nocookie.com",
        "www.youtube-nocookie.com"
    ]

    private static let shortHosts: Set<String> = [
        "youtu.be",
        "www.youtu.be"
    ]

    private static let reservedShortHostPaths: Set<String> = [
        "watch",
        "playlist",
        "shorts",
        "embed",
        "channel",
        "user",
        "feed",
        "results",
        "live",
        "post"
    ]

    public init() {}

    /// Extracts a valid YouTube video ID from a URL string, or returns `nil` if the URL
    /// is not a supported YouTube video URL.
    public func extractVideoID(from urlString: String) -> String? {
        Self.extractVideoID(from: urlString)
    }

    /// Extracts a valid YouTube video ID from a `URL`, or returns `nil` if the URL
    /// is not a supported YouTube video URL.
    public func extractVideoID(from url: URL) -> String? {
        Self.extractVideoID(from: url)
    }

    /// Extracts a valid YouTube video ID from a `URL`, or returns `nil` if the URL
    /// is not a supported YouTube video URL.
    public static func extractVideoID(from url: URL) -> String? {
        extractVideoID(from: url.absoluteString)
    }

    /// Extracts a valid YouTube video ID from a URL string, or returns `nil` if the URL
    /// is not a supported YouTube video URL.
    public static func extractVideoID(from urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host?.lowercased()
        else {
            return nil
        }

        let pathSegments = components.percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        if shortHosts.contains(host) {
            return extractFromShortHost(pathSegments: pathSegments, queryItems: components.queryItems)
        }

        guard youtubeHosts.contains(host) else {
            return nil
        }

        return extractFromYouTubeHost(pathSegments: pathSegments, queryItems: components.queryItems)
    }

    /// Validates that a candidate video ID is non-empty and consists strictly of ASCII
    /// alphanumeric characters, hyphens (`-`), or underscores (`_`).
    public static func isValidVideoID(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate.utf8.count <= 64 else {
            return false
        }

        for byte in candidate.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isUpper = byte >= 0x41 && byte <= 0x5A
            let isLower = byte >= 0x61 && byte <= 0x7A
            let isAllowedSymbol = byte == 0x2D || byte == 0x5F // '-' or '_'
            if !(isDigit || isUpper || isLower || isAllowedSymbol) {
                return false
            }
        }
        return true
    }

    private static func extractFromShortHost(
        pathSegments: [String],
        queryItems: [URLQueryItem]?
    ) -> String? {
        guard pathSegments.count == 1 else {
            return nil
        }

        let segment = pathSegments[0]
        let lowercased = segment.lowercased()
        if lowercased == "watch" {
            return extractQueryVideoID(from: queryItems)
        }

        guard !reservedShortHostPaths.contains(lowercased), isValidVideoID(segment) else {
            return nil
        }

        return segment
    }

    private static func extractFromYouTubeHost(
        pathSegments: [String],
        queryItems: [URLQueryItem]?
    ) -> String? {
        guard let first = pathSegments.first?.lowercased() else {
            return nil
        }

        switch first {
        case "watch":
            guard pathSegments.count == 1 else { return nil }
            return extractQueryVideoID(from: queryItems)

        case "shorts", "live":
            guard pathSegments.count == 2 else { return nil }
            let candidate = pathSegments[1]
            return isValidVideoID(candidate) ? candidate : nil

        case "embed":
            guard pathSegments.count == 2 else { return nil }
            let candidate = pathSegments[1]
            guard candidate.lowercased() != "videoseries", isValidVideoID(candidate) else {
                return nil
            }
            return candidate

        default:
            return nil
        }
    }

    private static func extractQueryVideoID(from queryItems: [URLQueryItem]?) -> String? {
        guard let value = queryItems?.first(where: { $0.name == "v" })?.value,
              isValidVideoID(value)
        else {
            return nil
        }
        return value
    }
}
