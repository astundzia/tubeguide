import Foundation
import TubeGuideDomain

/// Formatted video publication age and freshness metadata for Full Screen, windowed hover HUD, and Split-Deck UI.
public struct VideoPublishAgeDisplay: Sendable, Equatable, Hashable {
    /// Human-readable relative age (`"Just now"`, `"18m ago"`, `"6h ago"`, `"4d ago"`) or exact date (`"Nov 14, 2026"`).
    public let label: String
    /// Full localized calendar date for tooltips and accessibility (e.g., `"Dec 23, 2026"`).
    public let exactDateLabel: String
    /// `true` when the video was published within `ConfigConstants.newVideoBadgeMaxAgeSec` (default 72 hours).
    public let isNew: Bool
    /// `true` when `label` displays the exact calendar date rather than relative hours/days.
    public let isExactDate: Bool

    public init(
        label: String,
        exactDateLabel: String,
        isNew: Bool,
        isExactDate: Bool
    ) {
        self.label = label
        self.exactDateLabel = exactDateLabel
        self.isNew = isNew
        self.isExactDate = isExactDate
    }
}

/// Pure, deterministic formatter turning a video's Unix `publishedAt` timestamp into:
/// - `< 1 min` → `"Just now"`
/// - `1–59 min` → `"Xm ago"`
/// - `1–23 hours` → `"Xh ago"`
/// - `1–13 days` → `"Xd ago"`
/// - `>= 14 days` → exact publish date (e.g. `"Nov 14, 2026"`)
public enum VideoPublishAgeFormatter: Sendable {
    public static func format(
        publishedAt: Int,
        now: Int,
        newBadgeMaxAgeSec: Int = ConfigConstants.newVideoBadgeMaxAgeSec,
        exactDateThresholdDays: Int = ConfigConstants.videoAgeExactDateThresholdDays,
        timeZone: TimeZone = .current,
        locale: Locale = Locale(identifier: "en_US_POSIX")
    ) -> VideoPublishAgeDisplay? {
        // Ignore missing/uninitialized epoch timestamps.
        guard publishedAt > 946_684_800 else { // > 2000-01-01 UTC
            return nil
        }

        let publishedDate = Date(timeIntervalSince1970: TimeInterval(publishedAt))
        let exactDate = formatExactDate(publishedDate, timeZone: timeZone, locale: locale)
        let ageSec = max(0, now - publishedAt)
        let isNew = ageSec <= max(0, newBadgeMaxAgeSec)

        if ageSec < 60 {
            return VideoPublishAgeDisplay(
                label: "Just now",
                exactDateLabel: exactDate,
                isNew: isNew,
                isExactDate: false
            )
        }
        if ageSec < 3_600 {
            let minutes = ageSec / 60
            return VideoPublishAgeDisplay(
                label: "\(minutes)m ago",
                exactDateLabel: exactDate,
                isNew: isNew,
                isExactDate: false
            )
        }
        if ageSec < 86_400 {
            let hours = ageSec / 3_600
            return VideoPublishAgeDisplay(
                label: "\(hours)h ago",
                exactDateLabel: exactDate,
                isNew: isNew,
                isExactDate: false
            )
        }

        let days = ageSec / 86_400
        if days < max(1, exactDateThresholdDays) {
            return VideoPublishAgeDisplay(
                label: "\(days)d ago",
                exactDateLabel: exactDate,
                isNew: isNew,
                isExactDate: false
            )
        }

        return VideoPublishAgeDisplay(
            label: exactDate,
            exactDateLabel: exactDate,
            isNew: isNew,
            isExactDate: true
        )
    }

    private static func formatExactDate(_ date: Date, timeZone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d, yyyy"
        return formatter.string(from: date)
    }
}
