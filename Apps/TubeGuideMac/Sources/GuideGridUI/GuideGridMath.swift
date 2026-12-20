import CoreGraphics
import Foundation
import TubeGuideDomain

// MARK: - Timeline Window Geometry

/// Immutable time-to-pixel projection window for the horizontal EPG timeline.
public struct TimelineWindow: Sendable, Equatable, Hashable {
    public let startUnix: Int
    public let endUnix: Int
    public let pointsPerMinute: Double
    public let totalWidth: CGFloat

    public init(
        startUnix: Int,
        endUnix: Int,
        pointsPerMinute: Double,
        totalWidth: CGFloat? = nil
    ) {
        let clampedEnd = max(startUnix, endUnix)
        let safeZoom = (pointsPerMinute.isFinite && pointsPerMinute > 0)
            ? pointsPerMinute
            : ConfigConstants.defaultEPGZoomPointsPerMinute
        self.startUnix = startUnix
        self.endUnix = clampedEnd
        self.pointsPerMinute = safeZoom
        if let totalWidth, totalWidth.isFinite {
            self.totalWidth = max(0, totalWidth)
        } else {
            self.totalWidth = CGFloat((Double(clampedEnd - startUnix) / 60.0) * safeZoom)
        }
    }

    /// Total elapsed span covered by the timeline window in seconds.
    public var durationSeconds: Int {
        max(0, endUnix - startUnix)
    }

    /// Width of a single 30-minute ruler column in points.
    public var halfHourWidth: CGFloat {
        CGFloat(30.0 * pointsPerMinute)
    }
}

// MARK: - Pure EPG Grid Math

/// Pure, deterministic geometry engine mapping Unix timestamps and EPG slots to horizontal grid coordinates.
public enum GuideGridMath: Sendable {
    /// Standard EPG time-ruler interval (30 minutes = 1800 seconds).
    public static let halfHourSec: Int = 1800

    /// Aligns any Unix timestamp downward to the nearest 30-minute (`1800s`) boundary.
    public static func alignDownToHalfHour(_ timestamp: Int) -> Int {
        let remainder = timestamp % halfHourSec
        if remainder == 0 {
            return timestamp
        }
        if timestamp >= 0 {
            return timestamp - remainder
        }
        return timestamp - (halfHourSec + remainder)
    }

    /// Creates a `TimelineWindow` spanning `[alignDown(now - pastHorizonSec), now + futureHorizonSec]`.
    public static func makeWindow(
        now: Int,
        pastHorizonSec: Int = ConfigConstants.epgPastHorizonSec,
        futureHorizonSec: Int = ConfigConstants.epgFutureHorizonSec,
        pointsPerMinute: Double = ConfigConstants.defaultEPGZoomPointsPerMinute
    ) -> TimelineWindow {
        let clampedPast = max(0, pastHorizonSec)
        let clampedFuture = max(0, futureHorizonSec)
        let alignedStart = alignDownToHalfHour(now - clampedPast)
        let endUnix = max(alignedStart, now + clampedFuture)
        return TimelineWindow(
            startUnix: alignedStart,
            endUnix: endUnix,
            pointsPerMinute: pointsPerMinute
        )
    }

    /// Creates a future-only `TimelineWindow` starting strictly at `now` through `now + futureHorizonSec`
    /// so past programs never clutter the Live Guide timeline (`playheadX == 0`).
    public static func makeFutureWindow(
        now: Int,
        futureHorizonSec: Int = ConfigConstants.epgFutureHorizonSec,
        pointsPerMinute: Double = ConfigConstants.defaultEPGZoomPointsPerMinute
    ) -> TimelineWindow {
        let clampedFuture = max(0, futureHorizonSec)
        return TimelineWindow(
            startUnix: now,
            endUnix: now + clampedFuture,
            pointsPerMinute: pointsPerMinute
        )
    }

    /// Projects a Unix timestamp into horizontal points relative to `window.startUnix`.
    public static func xOffset(for timestamp: Int, in window: TimelineWindow) -> CGFloat {
        let deltaSeconds = Double(timestamp - window.startUnix)
        return CGFloat((deltaSeconds / 60.0) * window.pointsPerMinute)
    }

    /// Computes a clipped horizontal frame `(x, width)` for a program slot within `window`.
    /// When `maxEndX` is provided (e.g., the next adjacent slot's left edge), the slot width is
    /// capped at `maxEndX - x` so short slots never overlap or hijack clicks from adjacent cells.
    /// Returns `nil` when the slot is invalid (`endTime <= startTime`) or completely outside `[window.startUnix, window.endUnix]`.
    public static func slotFrame(
        startTime: Int,
        endTime: Int,
        in window: TimelineWindow,
        minimumWidth: CGFloat = 56,
        maxEndX: CGFloat? = nil
    ) -> (x: CGFloat, width: CGFloat)? {
        guard endTime > startTime else { return nil }
        guard endTime > window.startUnix, startTime < window.endUnix else { return nil }

        let clippedStart = max(startTime, window.startUnix)
        let clippedEnd = min(endTime, window.endUnix)
        guard clippedEnd > clippedStart else { return nil }

        let x = xOffset(for: clippedStart, in: window)
        let rawEndX = xOffset(for: clippedEnd, in: window)
        let rawWidth = max(0, rawEndX - x)
        let windowAvailableWidth = max(0, window.totalWidth - x)
        let availableWidth: CGFloat
        if let maxEndX, maxEndX.isFinite {
            availableWidth = min(windowAvailableWidth, max(0, maxEndX - x))
        } else {
            availableWidth = windowAvailableWidth
        }
        guard availableWidth > 0 else { return nil }

        let enforcedMin = minimumWidth.isFinite ? max(0, minimumWidth) : 0
        let width = min(availableWidth, max(enforcedMin, rawWidth))
        guard width > 0 else { return nil }

        return (x: x, width: width)
    }

    /// Convenience overload computing a clipped horizontal frame directly from an `EPGSlot`.
    public static func slotFrame(
        for slot: EPGSlot,
        in window: TimelineWindow,
        minimumWidth: CGFloat = 56,
        maxEndX: CGFloat? = nil
    ) -> (x: CGFloat, width: CGFloat)? {
        slotFrame(
            startTime: slot.startTime,
            endTime: slot.endTime,
            in: window,
            minimumWidth: minimumWidth,
            maxEndX: maxEndX
        )
    }

    /// Computes non-overlapping horizontal frames for an ordered row of slots, clamping each slot's
    /// right edge against the next visible slot's start coordinate so ZStack cells never overlap.
    public static func rowSlotFrames(
        for slots: [EPGSlot],
        in window: TimelineWindow,
        minimumWidth: CGFloat = 56
    ) -> [(slot: EPGSlot, x: CGFloat, width: CGFloat)] {
        let visible = slots
            .filter { $0.endTime > $0.startTime && $0.endTime > window.startUnix && $0.startTime < window.endUnix }
            .sorted { lhs, rhs in
                if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
                return lhs.videoId < rhs.videoId
            }
        var frames: [(slot: EPGSlot, x: CGFloat, width: CGFloat)] = []
        frames.reserveCapacity(visible.count)
        for index in visible.indices {
            let slot = visible[index]
            let nextStartX: CGFloat?
            if index + 1 < visible.count {
                let nextClippedStart = max(visible[index + 1].startTime, window.startUnix)
                nextStartX = xOffset(for: nextClippedStart, in: window)
            } else {
                nextStartX = nil
            }
            if let frame = slotFrame(
                for: slot,
                in: window,
                minimumWidth: minimumWidth,
                maxEndX: nextStartX
            ) {
                frames.append((slot: slot, x: frame.x, width: frame.width))
            }
        }
        return frames
    }

    /// Generates all 30-minute (`1800s`) ruler marker timestamps inside `[window.startUnix, window.endUnix)`.
    public static func halfHourMarkers(in window: TimelineWindow) -> [Int] {
        guard window.endUnix > window.startUnix else { return [] }

        let alignedStart = alignDownToHalfHour(window.startUnix)
        let firstMarker = alignedStart == window.startUnix ? alignedStart : alignedStart + halfHourSec
        guard firstMarker < window.endUnix else { return [] }

        let count = ((window.endUnix - 1 - firstMarker) / halfHourSec) + 1
        var markers: [Int] = []
        markers.reserveCapacity(count)

        var current = firstMarker
        while current < window.endUnix {
            markers.append(current)
            current += halfHourSec
        }
        return markers
    }

    /// Computes the horizontal position of the live red playhead clamped cleanly inside `[0, window.totalWidth]`.
    public static func playheadX(now: Int, in window: TimelineWindow) -> CGFloat {
        let raw = xOffset(for: now, in: window)
        return min(window.totalWidth, max(0, raw))
    }
}

// MARK: - 2-Digit Numeric Channel Surfer State Machine

/// Result of appending a keystroke to `NumericChannelTuner`.
public enum NumericTuneResolution: Sendable, Equatable {
    case pending(buffer: String)
    case tuned(Theme)
    case notFound(buffer: String)
}

/// Pure `Sendable` value state machine powering direct 2-digit keyboard channel surfing (`04` -> `CH 04`)
/// and single-digit timeout resolution (`4` + timeout -> `CH 04`).
public struct NumericChannelTuner: Sendable, Equatable {
    public private(set) var buffer: String

    public init(buffer: String = "") {
        self.buffer = buffer
    }

    /// Resets any pending partial channel number buffer.
    public mutating func reset() {
        buffer = ""
    }

    /// Feeds a single character into the tuner.
    /// Non-ASCII or non-digit characters are ignored without mutating `buffer`.
    /// Upon receiving the 2nd digit, resolves immediately against active themes and clears `buffer`.
    public mutating func append(digit: Character, themes: [Theme]) -> NumericTuneResolution {
        guard digit.isASCII, digit.isNumber else {
            return .pending(buffer: buffer)
        }

        if buffer.count >= 2 {
            buffer = ""
        }
        buffer.append(digit)

        guard buffer.count == 2 else {
            return .pending(buffer: buffer)
        }

        let completed = buffer
        buffer = ""

        if let channelNumber = Int(completed),
           let matched = resolveTheme(channelNumber: channelNumber, in: themes) {
            return .tuned(matched)
        }
        return .notFound(buffer: completed)
    }

    /// Commits a pending 1-digit (or 2-digit) buffer on timeout or explicit confirm, resetting `buffer`.
    public mutating func commit(themes: [Theme]) -> Theme? {
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        guard !trimmed.isEmpty, let channelNumber = Int(trimmed) else {
            return nil
        }
        return resolveTheme(channelNumber: channelNumber, in: themes)
    }

    private func resolveTheme(channelNumber: Int, in themes: [Theme]) -> Theme? {
        themes.first { $0.isActive && $0.channelNumber == channelNumber }
    }
}

// MARK: - Presentation Formatting Helpers

/// Pure presentation formatters shared across macOS guide chrome and split-deck views.
public enum GuideGridFormatting: Sendable {
    /// Formats the live audio normalization badge displayed in the *Now Airing* telemetry card.
    /// Examples: `"Norm: +4.2 dB • -16 LUFS"`, `"Night: +3.0 dB • -14 LUFS"`, `"Audio Norm: Off"`.
    public static func audioNormalizationBadge(
        mode: AudioNormalizationMode,
        telemetry: PlayerTelemetry
    ) -> String {
        guard mode != .off else {
            return "Audio Norm: Off"
        }

        let gain = telemetry.loudnessGainDb.isFinite ? telemetry.loudnessGainDb : 0.0
        let normalizedGain = abs(gain) < 0.05 ? 0.0 : gain
        let gainText = String(format: "%+.1f dB", normalizedGain)

        let lufsValue: Double
        if !telemetry.videoId.isEmpty, telemetry.estimatedLUFS.isFinite {
            lufsValue = telemetry.estimatedLUFS
        } else {
            lufsValue = mode.targetLUFS
        }
        let lufsInt = Int(lufsValue.rounded())

        let prefix: String
        switch mode {
        case .off:
            return "Audio Norm: Off"
        case .standardBroadcast:
            prefix = "Norm"
        case .lateNightBoost:
            prefix = "Night"
        case .attenuateOnly:
            prefix = "Atten"
        }

        return "\(prefix): \(gainText) • \(lufsInt) LUFS"
    }

    /// Formats the translucent 2-digit channel surfer OSD label (`"CH 04"` or `"CH 4_"` while awaiting 2nd digit).
    public static func numericOSDLabel(for buffer: String) -> String {
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count == 1 {
            return "CH \(trimmed)_"
        }
        return "CH \(trimmed)"
    }

    /// Summarizes global footer sync state from Premium authentication and iCloud sync status.
    public static func footerSyncLabel(
        isPremiumSignedIn: Bool,
        syncStatus: CloudSyncStatus,
        isLoading: Bool
    ) -> String {
        if isLoading {
            return "Refreshing Guide…"
        }
        if let error = syncStatus.lastError, !error.isEmpty {
            return "Sync Error"
        }
        if !isPremiumSignedIn {
            return "Sign In for Premium"
        }
        if syncStatus.isEnabled && syncStatus.accountAvailable {
            if syncStatus.pendingChangesCount > 0 {
                return "Syncing (\(syncStatus.pendingChangesCount))"
            }
            return "Premium & iCloud Synced"
        }
        return "Premium Active"
    }

    /// Formats the bottom-left footer text, avoiding redundant "Refreshing Guide…" prefixes
    /// when a live sync activity subtitle is already displayed.
    public static func footerStatusDisplayText(
        isPremiumSignedIn: Bool,
        syncStatus: CloudSyncStatus,
        isLoading: Bool,
        syncActivitySubtitle: String?
    ) -> String {
        let trimmedSubtitle = syncActivitySubtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedSubtitle.isEmpty {
            if isLoading {
                return trimmedSubtitle
            }
            let base = footerSyncLabel(
                isPremiumSignedIn: isPremiumSignedIn,
                syncStatus: syncStatus,
                isLoading: false
            )
            return "\(base) • \(trimmedSubtitle)"
        }
        return footerSyncLabel(
            isPremiumSignedIn: isPremiumSignedIn,
            syncStatus: syncStatus,
            isLoading: isLoading
        )
    }
}
