import Foundation
import TubeGuideDomain

/// Inputs required to evaluate the 7 hard candidate filtering rules (Section 5.1) for a theme.
public struct CandidateFilterContext: Sendable {
    public var theme: Theme
    public var videos: [Video]
    public var channelsById: [String: Channel]
    public var themeChannelIds: Set<String>
    public var excludedChannelIds: Set<String>
    public var keywordRules: [ThemeKeywordRule]
    public var watchHistoryByVideoId: [String: WatchHistoryEntry]
    public var scheduledVideoIds: Set<String>
    public var settings: CurationSettings
    public var now: Int
    /// Additional video IDs explicitly excluded for the current scheduling pass
    /// (e.g., an immediately skipped video when `doNotReplayWatched` is disabled).
    public var extraExcludedVideoIds: Set<String>

    public init(
        theme: Theme,
        videos: [Video],
        channelsById: [String: Channel],
        themeChannelIds: Set<String>,
        excludedChannelIds: Set<String> = [],
        keywordRules: [ThemeKeywordRule] = [],
        watchHistoryByVideoId: [String: WatchHistoryEntry] = [:],
        scheduledVideoIds: Set<String> = [],
        settings: CurationSettings = CurationSettings(),
        now: Int,
        extraExcludedVideoIds: Set<String> = []
    ) {
        self.theme = theme
        self.videos = videos
        self.channelsById = channelsById
        self.themeChannelIds = themeChannelIds
        self.excludedChannelIds = excludedChannelIds
        self.keywordRules = keywordRules
        self.watchHistoryByVideoId = watchHistoryByVideoId
        self.scheduledVideoIds = scheduledVideoIds
        self.settings = settings
        self.now = now
        self.extraExcludedVideoIds = extraExcludedVideoIds
    }
}

/// Output of `CandidateFilter`, carrying both the passing candidates and the effective
/// `RecencyWindow` after any automatic tier step-out so freshness decay uses the active half-life.
public struct CandidateFilterResult: Sendable, Equatable {
    public var candidates: [Video]
    public var effectiveRecencyWindow: RecencyWindow

    public init(candidates: [Video], effectiveRecencyWindow: RecencyWindow) {
        self.candidates = candidates
        self.effectiveRecencyWindow = effectiveRecencyWindow
    }
}

/// Evaluates all 7 hard candidate filtering rules from Section 5.1 of the TubeGuide specification.
public struct CandidateFilter: Sendable {
    public init() {}

    /// Filters `context.videos` against hard rules 1–6 (never relaxed) and applies Rule 7
    /// (recency window with step-out when fewer than `ConfigConstants.minCandidatePoolSize` pass).
    public func filter(_ context: CandidateFilterContext) -> CandidateFilterResult {
        let includeRules = context.keywordRules
            .filter { $0.ruleType == .include }
            .compactMap { CompiledKeywordRule(pattern: $0.pattern) }
        let excludeRules = context.keywordRules
            .filter { $0.ruleType == .exclude }
            .compactMap { CompiledKeywordRule(pattern: $0.pattern) }

        var hardPassed: [Video] = []

        for video in context.videos {
            // Rule 1: Availability & Dismissal
            guard !video.isUnavailable, !video.isLiveOrUpcoming, !video.isDismissed else {
                continue
            }

            // Rule 2: Channel Blocklist Filter (global blocklist + per-theme exclusion)
            guard let channel = context.channelsById[video.channelId], !channel.isBlocked else {
                continue
            }
            guard !context.excludedChannelIds.contains(video.channelId) else {
                continue
            }
            // In subscribed-only mode (p_sub >= 1.0), exclude non-subscribed videos before
            // Rule 7 windowing so they cannot satisfy minCandidatePoolSize and block step-out.
            if context.settings.preferSubscribedRatio >= 1.0, !channel.isSubscribed {
                continue
            }

            // Rule 3: Duration Bounds & Shorts
            guard video.rawDurationSec >= context.theme.minDurationSec,
                  video.rawDurationSec <= context.theme.maxDurationSec else {
                continue
            }
            guard context.theme.allowShorts || !video.isShort else {
                continue
            }

            // Rule 5: Watch Filter (`doNotReplayWatched`) using canonical TubeGuideDomain eligibility.
            // Evaluated ahead of keyword/regex matching as an O(1) dictionary lookup.
            if context.settings.doNotReplayWatched,
               let watchEntry = context.watchHistoryByVideoId[video.videoId],
               watchEntry.isConsideredWatched(settings: context.settings) {
                continue
            }

            // Rule 6: Cross-Theme 72h Schedule Deduplication (+ explicit pass exclusions).
            // Evaluated ahead of keyword/regex matching as O(1) set lookups.
            if context.scheduledVideoIds.contains(video.videoId)
                || context.extraExcludedVideoIds.contains(video.videoId) {
                continue
            }

            // Rule 4: Theme Membership & Keyword Rules
            let isIncluded = context.themeChannelIds.contains(video.channelId)
                || video.discoveryThemeId == context.theme.themeId
                || includeRules.contains { $0.matches(video: video) }
            guard isIncluded else {
                continue
            }
            let isExcludedByKeyword = excludeRules.contains { $0.matches(video: video) }
            guard !isExcludedByKeyword else {
                continue
            }

            hardPassed.append(video)
        }

        // Canonical deterministic ordering before recency windowing.
        hardPassed.sort { lhs, rhs in
            if lhs.publishedAt != rhs.publishedAt {
                return lhs.publishedAt > rhs.publishedAt
            }
            return lhs.videoId < rhs.videoId
        }

        // Rule 7: Recency Window with tier step-out (NEVER relaxes Rules 1–6).
        var activeWindow = context.settings.recencyWindow
        while true {
            let windowed: [Video]
            if let windowSec = activeWindow.durationSeconds {
                let cutoff = context.now - windowSec
                windowed = hardPassed.filter { $0.publishedAt >= cutoff }
            } else {
                windowed = hardPassed
            }

            if windowed.count >= ConfigConstants.minCandidatePoolSize || activeWindow.nextWiderTier == nil {
                return CandidateFilterResult(
                    candidates: windowed,
                    effectiveRecencyWindow: activeWindow
                )
            }

            guard let nextTier = activeWindow.nextWiderTier else {
                return CandidateFilterResult(
                    candidates: windowed,
                    effectiveRecencyWindow: activeWindow
                )
            }
            activeWindow = nextTier
        }
    }

    /// Evaluates whether a single keyword rule pattern matches `title` or any entry in `tags`.
    ///
    /// Plain patterns match case-insensitively as substrings; patterns wrapped in `/.../`
    /// evaluate as case-insensitive regular expressions.
    public static func matchesKeywordPattern(
        _ pattern: String,
        in title: String,
        tags: [String]
    ) -> Bool {
        guard let compiled = CompiledKeywordRule(pattern: pattern) else {
            return false
        }
        if compiled.matches(title) {
            return true
        }
        return tags.contains { compiled.matches($0) }
    }
}

private enum CompiledKeywordRule {
    static let maxRegexPatternLength = 256

    case substring(String)
    case regex(NSRegularExpression)

    init?(pattern: String) {
        guard !pattern.isEmpty else { return nil }
        if pattern.count >= 2 && pattern.hasPrefix("/") && pattern.hasSuffix("/") {
            let inner = String(pattern.dropFirst().dropLast())
            guard !inner.isEmpty,
                  inner.count <= Self.maxRegexPatternLength,
                  let expression = try? NSRegularExpression(pattern: inner, options: [.caseInsensitive]) else {
                return nil
            }
            self = .regex(expression)
        } else {
            self = .substring(pattern)
        }
    }

    func matches(_ text: String) -> Bool {
        switch self {
        case .substring(let needle):
            return text.range(of: needle, options: [.caseInsensitive]) != nil
        case .regex(let expression):
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return expression.firstMatch(in: text, options: [], range: range) != nil
        }
    }

    func matches(video: Video) -> Bool {
        if matches(video.title) {
            return true
        }
        for tag in video.tags where matches(tag) {
            return true
        }
        return false
    }
}
