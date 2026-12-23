import Foundation

/// Zero-dependency filter identifying active/upcoming YouTube live streams and recorded
/// livestream replays (VODs) using authoritative YouTube API `liveStreamingDetails` /
/// web-feed `"Streamed X ago"` flags plus conservative word-boundary metadata heuristics
/// for pre-v10 cached catalog videos (while preserving Music concerts and finished Premieres).
public enum LivestreamFilter: Sendable {
    /// Unambiguous multi-word or single-word livestream replay markers matched on word boundaries.
    private static let livestreamPhrases: [[String]] = compilePhrases([
        "livestream",
        "livestreams",
        "live stream",
        "live streams",
        "livestream replay",
        "live stream replay",
        "full livestream",
        "full live stream",
        "full stream",
        "stream vod",
        "twitch vod",
        "kick vod",
        "stream archive",
        "stream replay",
        "streamed live",
        "live broadcast",
        "live coverage",
        "live q&a",
        "live qa",
        "live podcast",
        "members livestream",
        "members only livestream",
        "24/7 live",
        "live now",
        "live watch along",
        "live watchalong",
        "watch along live",
        "live reaction stream"
    ])

    /// Normalized hashtags/tags strongly indicating an archived livestream replay.
    private static let livestreamTags: Set<String> = [
        "livestream",
        "livestreams",
        "live stream",
        "streamvod",
        "twitchvod",
        "kickvod",
        "streamarchive",
        "streamreplay",
        "fullstream",
        "livereplay",
        "vod",
        "vods"
    ]

    /// Markers indicating a musical live performance/concert/session (not a casual talk/gaming livestream).
    private static let musicLiveExemptPhrases: [[String]] = compilePhrases([
        "live performance",
        "live concert",
        "live session",
        "tiny desk",
        "official live",
        "acoustic live",
        "unplugged",
        "live album",
        "live orchestra",
        "live symphony",
        "live studio session"
    ])

    /// Returns `true` when `video` is an active/upcoming livestream OR a recorded livestream replay (VOD).
    public static func isLivestreamOrReplay(video: Video) -> Bool {
        if video.isLiveOrUpcoming || video.isRecordedLivestream {
            return true
        }
        return isLikelyRecordedLivestreamMetadata(
            title: video.title,
            tags: video.tags,
            categoryId: video.categoryId
        )
    }

    /// Evaluates title and tags for unambiguous livestream-replay markers (used both for pre-v10 cached
    /// videos and to distinguish scheduled livestreams from normal YouTube Premieres when `liveStreamingDetails`
    /// is present on shorter videos).
    public static func isLikelyRecordedLivestreamMetadata(
        title: String,
        tags: [String],
        categoryId: String? = nil
    ) -> Bool {
        let titleTokens = tokenize(title)

        // Music concerts/performances (category 10 or explicit concert/session phrasing) are exempt
        // from heuristic text matching unless explicitly flagged via `isRecordedLivestream` / `isLiveOrUpcoming`.
        if categoryId == "10" {
            let hasExplicitStreamTag = tags.contains { raw in
                let norm = normalizeTag(raw)
                return norm == "livestream" || norm == "streamvod" || norm == "twitchvod"
            }
            if !hasExplicitStreamTag && !containsPhrase(["livestream"], in: titleTokens) && !containsPhrase(["live", "stream"], in: titleTokens) {
                return false
            }
        }
        if containsAnyPhrase(musicLiveExemptPhrases, in: titleTokens) {
            return false
        }

        if containsAnyPhrase(livestreamPhrases, in: titleTokens) {
            return true
        }

        for rawTag in tags {
            let norm = normalizeTag(rawTag)
            if livestreamTags.contains(norm) {
                return true
            }
        }
        return false
    }

    // MARK: - Word-Boundary Tokenization Helpers

    private static func compilePhrases(_ phrases: [String]) -> [[String]] {
        phrases.map { tokenize($0) }.filter { !$0.isEmpty }
    }

    private static func normalizeTag(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        return cleaned
    }

    private static func tokenize(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        var tokens: [String] = []
        var current = ""
        current.reserveCapacity(16)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if (0x41...0x5A).contains(v) {
                current.unicodeScalars.append(Unicode.Scalar(v + 32)!)
            } else if (0x61...0x7A).contains(v) || (0x30...0x39).contains(v) || v == 0x26 || v == 0x2F {
                // Keep `&` (q&a) and `/` (24/7) inside tokens when surrounded by alphanumerics.
                current.unicodeScalars.append(scalar)
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                current.append(String(scalar).lowercased())
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func containsAnyPhrase(_ phrases: [[String]], in tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return false }
        for phrase in phrases {
            if containsPhrase(phrase, in: tokens) {
                return true
            }
        }
        return false
    }

    private static func containsPhrase(_ phrase: [String], in tokens: [String]) -> Bool {
        let m = phrase.count
        guard m > 0, tokens.count >= m else { return false }
        let limit = tokens.count - m
        for i in 0...limit {
            if tokens[i] != phrase[0] { continue }
            var matched = true
            var j = 1
            while j < m {
                if tokens[i + j] != phrase[j] {
                    matched = false
                    break
                }
                j += 1
            }
            if matched {
                return true
            }
        }
        return false
    }
}
