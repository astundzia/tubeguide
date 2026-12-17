import Foundation

/// Deterministic, Sendable formatting utilities for broadcast clocks, video durations,
/// remaining time, and cumulative SponsorBlock time saved.
public enum DurationFormatter: Sendable {
    private static let maxFormattableSeconds: Double = 86_400.0 * 365.0 * 100.0

    /// Formats a duration in seconds as `M:SS` / `MM:SS` (under 1 hour) or `H:MM:SS` (1 hour or more).
    ///
    /// Examples:
    /// - `905` -> `"15:05"`
    /// - `4210` -> `"1:10:10"`
    /// - `0` or negative -> `"0:00"`
    public static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return "0:00"
        }
        let clamped = min(seconds, maxFormattableSeconds)
        return formatDuration(Int(clamped.rounded(.down)))
    }

    /// Formats an integer duration in seconds as `M:SS` / `MM:SS` or `H:MM:SS`.
    public static func formatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        let secPad = secs < 10 ? "0" : ""

        if hours > 0 {
            let minPad = minutes < 10 ? "0" : ""
            return "\(hours):\(minPad)\(minutes):\(secPad)\(secs)"
        } else {
            return "\(minutes):\(secPad)\(secs)"
        }
    }

    /// Alias for `formatDuration(_:)` when rendering player elapsed timestamps.
    public static func formatPlaybackTime(_ seconds: Double) -> String {
        formatDuration(seconds)
    }

    /// Formats remaining duration with a leading minus sign (e.g. `"-4:55"` or `"-1:02:10"`).
    public static func formatRemaining(elapsed: Double, duration: Double) -> String {
        let safeDuration = (duration.isFinite && duration > 0) ? duration : 0
        let safeElapsed = (elapsed.isFinite && elapsed > 0) ? elapsed : 0
        let remaining = max(0, safeDuration - safeElapsed)
        return "-\(formatDuration(remaining))"
    }

    /// Formats cumulative SponsorBlock saved time concisely (e.g. `"45s"`, `"12m 30s"`, `"2h 14m"`).
    public static func formatSavedTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return "0s"
        }

        let clamped = min(seconds, maxFormattableSeconds)
        let totalSeconds = Int(clamped.rounded(.down))
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }

        if totalSeconds < 3600 {
            let minutes = totalSeconds / 60
            let remSeconds = totalSeconds % 60
            if remSeconds == 0 {
                return "\(minutes)m"
            }
            return "\(minutes)m \(remSeconds)s"
        }

        let hours = totalSeconds / 3600
        let remMinutes = (totalSeconds % 3600) / 60
        if remMinutes == 0 {
            return "\(hours)h"
        }
        return "\(hours)h \(remMinutes)m"
    }

    /// Formats a Unix timestamp as a compact 12-hour broadcast time label (e.g. `"8:30 PM"`).
    /// Zero-allocation integer arithmetic (no `Calendar` or `String(format:)` bridging on hot EPG scroll paths).
    public static func formatClockTime(unix: Int, timeZone: TimeZone = .current) -> String {
        let offsetSec = timeZone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(unix)))
        let localSec = Int64(unix) + Int64(offsetSec)
        let secOfDay = Int(((localSec % 86_400) + 86_400) % 86_400)
        let hour24 = secOfDay / 3600
        let minute = (secOfDay % 3600) / 60
        let isPM = hour24 >= 12
        let hour12 = hour24 % 12 == 0 ? 12 : hour24 % 12
        let minPad = minute < 10 ? "0" : ""
        return "\(hour12):\(minPad)\(minute) \(isPM ? "PM" : "AM")"
    }
}
