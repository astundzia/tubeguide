import Foundation
import TubeGuideDomain
import TubeGuideSharedUI

/// Precomputed display model for one row in the translucent 4-row Mini-Guide drawer.
public struct MiniGuideRowSummary: Sendable, Equatable, Identifiable {
    public var id: String { theme.themeId }
    public let theme: Theme
    public let isActive: Bool
    public let currentSlot: EnrichedEPGSlot?
    public let nextSlot: EnrichedEPGSlot?
    public let remainingSeconds: Int
    public let progressRatio: Double

    public init(
        theme: Theme,
        isActive: Bool,
        currentSlot: EnrichedEPGSlot?,
        nextSlot: EnrichedEPGSlot?,
        remainingSeconds: Int,
        progressRatio: Double
    ) {
        self.theme = theme
        self.isActive = isActive
        self.currentSlot = currentSlot
        self.nextSlot = nextSlot
        self.remainingSeconds = max(0, remainingSeconds)
        self.progressRatio = min(1.0, max(0.0, progressRatio))
    }

    /// Compact remaining time label for the airing slot (e.g., `"14:20 left"`), or `nil` when off-air.
    public var remainingLabel: String? {
        guard currentSlot != nil else { return nil }
        return "\(DurationFormatter.formatDuration(remainingSeconds)) left"
    }
}

/// Pure windowing and slot-summary logic for the translucent 4-row Full Screen Mini-Guide drawer.
public enum MiniGuideWindowing: Sendable {
    public static let defaultMaxRows: Int = 4

    /// Computes a contiguous slice of up to `maxRows` (default `4`) themes centered around `activeThemeId`,
    /// clamping cleanly at the top and bottom of the list and handling fewer than `maxRows` themes.
    public static func visibleThemes(
        allThemes: [Theme],
        activeThemeId: String?,
        maxRows: Int = defaultMaxRows
    ) -> [Theme] {
        guard maxRows > 0, !allThemes.isEmpty else {
            return []
        }

        guard allThemes.count > maxRows else {
            return allThemes
        }

        let activeIndex = activeThemeId.flatMap { targetId in
            allThemes.firstIndex(where: { $0.themeId == targetId })
        } ?? 0

        let leadingOffset = (maxRows - 1) / 2
        let maxStartIndex = allThemes.count - maxRows
        let startIndex = min(maxStartIndex, max(0, activeIndex - leadingOffset))
        return Array(allThemes[startIndex..<(startIndex + maxRows)])
    }

    /// Resolves the live/upcoming airing slot and immediate `Next up` slot for a theme at timestamp `now`.
    public static func resolveCurrentAndNextSlot(
        in slots: [EnrichedEPGSlot],
        at now: Int
    ) -> (current: EnrichedEPGSlot?, next: EnrichedEPGSlot?) {
        guard !slots.isEmpty else { return (nil, nil) }

        let currentIndex: Int
        if let airingIdx = slots.firstIndex(where: { $0.slot.isAiring(at: now) }) {
            currentIndex = airingIdx
        } else if let upcomingIdx = slots.firstIndex(where: { $0.slot.endTime > now }) {
            currentIndex = upcomingIdx
        } else {
            currentIndex = slots.count - 1
        }

        let current = slots[currentIndex]
        let next = (currentIndex + 1 < slots.count) ? slots[currentIndex + 1] : nil
        return (current, next)
    }

    /// Builds up to `maxRows` `MiniGuideRowSummary` entries ready for rendering in `MiniGuideDrawerView`.
    public static func rowSummaries(
        allThemes: [Theme],
        slotsByTheme: [String: [EnrichedEPGSlot]],
        activeThemeId: String?,
        now: Int,
        maxRows: Int = defaultMaxRows
    ) -> [MiniGuideRowSummary] {
        let slice = visibleThemes(allThemes: allThemes, activeThemeId: activeThemeId, maxRows: maxRows)
        return slice.map { theme in
            let slots = slotsByTheme[theme.themeId] ?? []
            let resolved = resolveCurrentAndNextSlot(in: slots, at: now)

            let remainingSec: Int
            let progress: Double
            if let current = resolved.current {
                let totalDuration = max(1, current.slot.durationSec)
                if current.slot.isAiring(at: now) {
                    remainingSec = max(0, current.slot.endTime - now)
                    progress = Double(max(0, now - current.slot.startTime)) / Double(totalDuration)
                } else {
                    remainingSec = current.slot.durationSec
                    progress = 0.0
                }
            } else {
                remainingSec = 0
                progress = 0.0
            }

            return MiniGuideRowSummary(
                theme: theme,
                isActive: theme.themeId == activeThemeId,
                currentSlot: resolved.current,
                nextSlot: resolved.next,
                remainingSeconds: remainingSec,
                progressRatio: progress
            )
        }
    }
}
