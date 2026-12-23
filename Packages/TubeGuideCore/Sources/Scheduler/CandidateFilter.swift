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
    /// Active YouTube feed signals keyed by `videoId` (for dedicated smart channels like For You & Watch Later).
    public var feedSignalsByVideoId: [String: [FeedSignal]]
    /// Video IDs automatically routed into this theme by `SmartThemeRouter`.
    public var smartAssignedVideoIds: Set<String>
    /// Video IDs flagged by Gemini Decisions as AI-generated slop, fake crime, or hypothetical scenarios.
    public var syntheticFlaggedVideoIds: Set<String>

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
        extraExcludedVideoIds: Set<String> = [],
        feedSignalsByVideoId: [String: [FeedSignal]] = [:],
        smartAssignedVideoIds: Set<String> = [],
        syntheticFlaggedVideoIds: Set<String> = []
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
        self.feedSignalsByVideoId = feedSignalsByVideoId
        self.smartAssignedVideoIds = smartAssignedVideoIds
        self.syntheticFlaggedVideoIds = syntheticFlaggedVideoIds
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

        let isForYouChannel = context.theme.themeId == SpecialThemeIDs.forYouFeed
        let isWatchLaterChannel = context.theme.themeId == SpecialThemeIDs.watchLater
        let isDedicatedFeedChannel = isForYouChannel || isWatchLaterChannel

        var hardPassed: [Video] = []

        for video in context.videos {
            // Rule 1: Availability, Dismissal & Livestreams / Recorded Livestream Replays (Watch Later exempt from replay filter)
            guard !video.isUnavailable, !video.isLiveOrUpcoming, !video.isDismissed else {
                continue
            }
            if context.settings.avoidLivestreamsAndReplays,
               !isWatchLaterChannel,
               LivestreamFilter.isLivestreamOrReplay(video: video) {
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
            // Rule 7 windowing on regular channels so they cannot satisfy minCandidatePoolSize.
            // Dedicated smart feed channels (For You & Watch Later) intentionally surface
            // personalized YouTube recommendations and user-saved Watch Later items.
            if !isDedicatedFeedChannel, context.settings.preferSubscribedRatio >= 1.0, !channel.isSubscribed {
                continue
            }

            // Rule 3: Duration Bounds & Shorts (unenriched 0-second stubs are never eligible)
            guard video.rawDurationSec > 0,
                  video.rawDurationSec >= context.theme.minDurationSec,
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

            // Rule 4: Theme Membership, Smart Feed Membership & Keyword Rules
            let isIncluded: Bool
            if isForYouChannel {
                let signals = context.feedSignalsByVideoId[video.videoId] ?? []
                let hasForYouSignal = signals.contains { signal in
                    signal.source == .homeFeed
                        || signal.source == .homeTopicChip
                        || signal.source == .relatedUpNext
                }
                isIncluded = hasForYouSignal
                    || context.themeChannelIds.contains(video.channelId)
                    || video.discoveryThemeId == context.theme.themeId
                    || includeRules.contains { $0.matches(video: video) }
            } else if isWatchLaterChannel {
                let signals = context.feedSignalsByVideoId[video.videoId] ?? []
                let isInWatchLater = signals.contains { $0.source == .watchLater }
                isIncluded = isInWatchLater
                    || context.themeChannelIds.contains(video.channelId)
                    || includeRules.contains { $0.matches(video: video) }
            } else {
                let isSmartAssigned = context.settings.autoRouteFeedVideosToThemes
                    && context.smartAssignedVideoIds.contains(video.videoId)
                isIncluded = context.themeChannelIds.contains(video.channelId)
                    || video.discoveryThemeId == context.theme.themeId
                    || isSmartAssigned
                    || includeRules.contains { $0.matches(video: video) }
            }
            guard isIncluded else {
                continue
            }
            let isExcludedByKeyword = excludeRules.contains { $0.matches(video: video) }
            guard !isExcludedByKeyword else {
                continue
            }

            // Rule 4b: Preferred Video Language Filter (uses YouTube API languageCode + on-device detection).
            // Watch Later intentionally preserves user-saved videos regardless of language.
            if !isWatchLaterChannel,
               context.settings.preferredVideoLanguage != .any,
               !VideoLanguageFilter.matches(video: video, preferredLanguage: context.settings.preferredVideoLanguage) {
                continue
            }

            // Rule 4c: AI-Generated / Fake Crime / Hypothetical Story Filter (on-device + optional Gemini flags).
            // Exempts Watch Later, explicitly subscribed creators, and creators explicitly assigned to this theme.
            if context.settings.filterSyntheticAndFakeStories,
               !isWatchLaterChannel,
               !channel.isSubscribed,
               !context.themeChannelIds.contains(video.channelId) {
                if context.syntheticFlaggedVideoIds.contains(video.videoId)
                    || SyntheticStoryFilter.isLikelySyntheticOrFakeStory(
                        video: video,
                        channelTitle: channel.title,
                        theme: context.theme
                    ) {
                    continue
                }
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

        // Watch Later intentionally surfaces user-saved videos regardless of original upload age.
        if isWatchLaterChannel {
            return CandidateFilterResult(
                candidates: hardPassed,
                effectiveRecencyWindow: .allTime
            )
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
    /// Plain patterns match case-insensitively on word/token boundaries (so short keywords like
    /// `"ai"` never match `"explained"` or `"trailer"`); patterns wrapped in `/.../` evaluate
    /// as case-insensitive regular expressions.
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

/// Precompiled keyword/regex matcher shared by `CandidateFilter` and `SmartThemeRouter`.
public enum CompiledKeywordRule: Sendable {
    static let maxRegexPatternLength = 256
    static let maxRegexProgressSteps = 10_000
    static let maxRegexMatchDuration: Duration = .milliseconds(15)

    case keyword(needle: String, requireLeftBoundary: Bool, requireRightBoundary: Bool, allowTrailingPluralS: Bool)
    case regex(NSRegularExpression)

    public init?(pattern: String) {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count >= 2 && trimmed.hasPrefix("/") && trimmed.hasSuffix("/") {
            let inner = String(trimmed.dropFirst().dropLast())
            guard !inner.isEmpty,
                  inner.count <= Self.maxRegexPatternLength,
                  !Self.hasUnsafeRegexConstruct(inner),
                  let expression = try? NSRegularExpression(pattern: inner, options: [.caseInsensitive]) else {
                return nil
            }
            self = .regex(expression)
        } else {
            let firstIsWord = trimmed.unicodeScalars.first.map(Self.isWordScalar) ?? false
            let lastIsWord = trimmed.unicodeScalars.last.map(Self.isWordScalar) ?? false
            let allowPluralS = lastIsWord && trimmed.count >= 3 && !trimmed.lowercased().hasSuffix("s")
            self = .keyword(
                needle: trimmed,
                requireLeftBoundary: firstIsWord,
                requireRightBoundary: lastIsWord,
                allowTrailingPluralS: allowPluralS
            )
        }
    }

    public func matches(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        switch self {
        case .keyword(let needle, let requireLeft, let requireRight, let allowPluralS):
            var searchRange = text.startIndex..<text.endIndex
            while let found = text.range(of: needle, options: [.caseInsensitive], range: searchRange) {
                let leftOK: Bool
                if requireLeft && found.lowerBound > text.startIndex {
                    let prevIdx = text.index(before: found.lowerBound)
                    leftOK = !text[prevIdx].unicodeScalars.allSatisfy(Self.isWordScalar)
                } else {
                    leftOK = true
                }

                let rightOK: Bool
                if requireRight && found.upperBound < text.endIndex {
                    let nextChar = text[found.upperBound]
                    if !nextChar.unicodeScalars.allSatisfy(Self.isWordScalar) {
                        rightOK = true
                    } else if allowPluralS && (nextChar == "s" || nextChar == "S") {
                        let afterS = text.index(after: found.upperBound)
                        rightOK = afterS == text.endIndex
                            || !text[afterS].unicodeScalars.allSatisfy(Self.isWordScalar)
                    } else {
                        rightOK = false
                    }
                } else {
                    rightOK = true
                }

                if leftOK && rightOK {
                    return true
                }
                if found.upperBound >= text.endIndex {
                    break
                }
                searchRange = text.index(after: found.lowerBound)..<text.endIndex
            }
            return false
        case .regex(let expression):
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            let deadline = ContinuousClock.now.advanced(by: Self.maxRegexMatchDuration)
            var didMatch = false
            var progressChecks = 0
            expression.enumerateMatches(
                in: text,
                options: [.reportProgress],
                range: range
            ) { result, flags, stop in
                if result != nil {
                    didMatch = true
                    stop.pointee = true
                    return
                }
                if flags.contains(.progress) {
                    progressChecks += 1
                    if progressChecks >= Self.maxRegexProgressSteps
                        || Task.isCancelled
                        || ContinuousClock.now >= deadline {
                        stop.pointee = true
                    }
                }
            }
            return didMatch
        }
    }

    public func matches(video: Video) -> Bool {
        if matches(video.title) {
            return true
        }
        for tag in video.tags where matches(tag) {
            return true
        }
        return false
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    /// Rejects common catastrophic-backtracking (ReDoS) regex constructs at compile time:
    /// backreferences (`\1`–`\9`, `\k<...>`) and quantified groups containing inner quantifiers
    /// or alternations (e.g. `(.+)+`, `(a+)+`, `(a|aa)+`, `(?:[a-z]+){2,}`).
    static func hasUnsafeRegexConstruct(_ pattern: String) -> Bool {
        let chars = Array(pattern)
        var inCharClass = false
        var groupHasQuantifierOrAlternation: [Bool] = []
        var i = 0

        func isRepeatingQuantifier(at idx: Int) -> (repeats: Bool, endIndex: Int) {
            guard idx < chars.count else { return (false, idx) }
            let ch = chars[idx]
            if ch == "+" || ch == "*" {
                return (true, idx)
            }
            if ch == "{" {
                var j = idx + 1
                var digits = ""
                var hasComma = false
                var secondDigits = ""
                while j < chars.count && chars[j] != "}" {
                    let c = chars[j]
                    if c == "," && !hasComma {
                        hasComma = true
                    } else if c.isASCII && c.isNumber {
                        if hasComma {
                            secondDigits.append(c)
                        } else {
                            digits.append(c)
                        }
                    } else {
                        return (false, idx)
                    }
                    j += 1
                }
                guard j < chars.count, chars[j] == "}", !digits.isEmpty else {
                    return (false, idx)
                }
                let minCount = Int(digits) ?? 0
                if !hasComma {
                    return (minCount > 1, j)
                }
                if secondDigits.isEmpty {
                    return (true, j)
                }
                let maxCount = Int(secondDigits) ?? 0
                return (maxCount > 1, j)
            }
            return (false, idx)
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                let nextIdx = i + 1
                if nextIdx < chars.count {
                    let escaped = chars[nextIdx]
                    if !inCharClass {
                        if (escaped >= "1" && escaped <= "9") || escaped == "k" {
                            return true
                        }
                    }
                    i += 2
                    continue
                }
                i += 1
                continue
            }

            if inCharClass {
                if ch == "]" {
                    inCharClass = false
                }
                i += 1
                continue
            }

            if ch == "[" {
                inCharClass = true
                i += 1
                continue
            }

            if ch == "(" {
                groupHasQuantifierOrAlternation.append(false)
                i += 1
                continue
            }

            if ch == ")" {
                let hadInnerRisk = groupHasQuantifierOrAlternation.popLast() ?? false
                let q = isRepeatingQuantifier(at: i + 1)
                if q.repeats {
                    if hadInnerRisk {
                        return true
                    }
                    if !groupHasQuantifierOrAlternation.isEmpty {
                        groupHasQuantifierOrAlternation[groupHasQuantifierOrAlternation.count - 1] = true
                    }
                    i = q.endIndex + 1
                    continue
                }
                if hadInnerRisk && !groupHasQuantifierOrAlternation.isEmpty {
                    groupHasQuantifierOrAlternation[groupHasQuantifierOrAlternation.count - 1] = true
                }
                i += 1
                continue
            }

            if ch == "|" {
                if !groupHasQuantifierOrAlternation.isEmpty {
                    groupHasQuantifierOrAlternation[groupHasQuantifierOrAlternation.count - 1] = true
                }
                i += 1
                continue
            }

            let q = isRepeatingQuantifier(at: i)
            if q.repeats {
                if !groupHasQuantifierOrAlternation.isEmpty {
                    groupHasQuantifierOrAlternation[groupHasQuantifierOrAlternation.count - 1] = true
                }
                i = q.endIndex + 1
                continue
            }

            i += 1
        }

        return false
    }
}
