import SwiftUI
import TubeGuideDomain

/// Interactive broadcast timeline scrub bar featuring color-coded SponsorBlock segment overlays
/// and elapsed / remaining time readouts.
public struct SponsorBlockScrubBar: View {
    public let currentTimeSec: Double
    public let durationSec: Double
    public let segments: [SponsorSegment]
    public let settings: CurationSettings
    public let isInteractive: Bool
    public let showTimeLabels: Bool
    public let onSeek: (Double) -> Void
    public let onDraggingChanged: (Bool) -> Void

    // Uses explicit `GestureState` / `State` storage (a `DynamicProperty`) so this module compiles
    // cleanly under both Xcode and Swift CommandLineTools without requiring SwiftUIMacros, AND
    // automatically resets cancelled drags when HUD auto-hides or focus/window changes.
    private var dragRatioState = GestureState<Double?>(initialValue: nil)
    private var isHoveringState = State<Bool>(initialValue: false)
    private var wasDraggingState = State<Bool>(initialValue: false)

    private var dragRatio: Double? {
        dragRatioState.wrappedValue
    }

    private var isHovering: Bool {
        get { isHoveringState.wrappedValue }
        nonmutating set { isHoveringState.wrappedValue = newValue }
    }

    private var wasDragging: Bool {
        get { wasDraggingState.wrappedValue }
        nonmutating set { wasDraggingState.wrappedValue = newValue }
    }

    public init(
        currentTimeSec: Double,
        durationSec: Double,
        segments: [SponsorSegment],
        settings: CurationSettings,
        isInteractive: Bool = true,
        showTimeLabels: Bool = true,
        onSeek: @escaping (Double) -> Void = { _ in },
        onDraggingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.currentTimeSec = currentTimeSec
        self.durationSec = durationSec
        self.segments = segments
        self.settings = settings
        self.isInteractive = isInteractive
        self.showTimeLabels = showTimeLabels
        self.onSeek = onSeek
        self.onDraggingChanged = onDraggingChanged
    }

    /// Filters segments to those visible on the scrub bar (SponsorBlock enabled, actionable range, and category rule != `.off`).
    nonisolated public static func visibleSegments(
        from segments: [SponsorSegment],
        settings: CurationSettings
    ) -> [SponsorSegment] {
        settings.visibleSponsorSegments(in: segments)
    }

    /// Projects a segment onto normalized `[0.0, 1.0]` track coordinates for rendering.
    nonisolated public static func normalizedRange(
        for segment: SponsorSegment,
        duration: Double
    ) -> ClosedRange<Double>? {
        guard duration.isFinite, duration > 0,
              segment.startSec.isFinite, segment.endSec.isFinite
        else {
            return nil
        }

        let start = min(1.0, max(0.0, segment.startSec / duration))
        let end = min(1.0, max(0.0, segment.endSec / duration))
        guard end > start else { return nil }
        return start...end
    }

    /// Converts a horizontal pointer coordinate into a clamped seek target in seconds.
    nonisolated public static func seekTime(
        atX x: Double,
        trackWidth: Double,
        duration: Double
    ) -> Double {
        guard trackWidth > 0, duration.isFinite, duration > 0 else { return 0 }
        let ratio = min(1.0, max(0.0, x / trackWidth))
        return ratio * duration
    }

    private var safeDuration: Double {
        (durationSec.isFinite && durationSec > 0) ? durationSec : 0
    }

    private var displayedProgress: Double {
        if let dragRatio {
            return min(1.0, max(0.0, dragRatio))
        }
        guard safeDuration > 0, currentTimeSec.isFinite else { return 0 }
        return min(1.0, max(0.0, currentTimeSec / safeDuration))
    }

    private var displayedCurrentTime: Double {
        if let dragRatio {
            return min(safeDuration, max(0, dragRatio * safeDuration))
        }
        return min(safeDuration, max(0, currentTimeSec.isFinite ? currentTimeSec : 0))
    }

    private var activeSegments: [SponsorSegment] {
        Self.visibleSegments(from: segments, settings: settings)
    }

    public var body: some View {
        VStack(spacing: 4) {
            let scrubTrack = GeometryReader { geometry in
                let trackWidth = max(1, geometry.size.width)
                let barHeight: CGFloat = (isHovering || dragRatio != nil) ? 8 : 6

                let track = ZStack(alignment: .leading) {
                    // Dark base track
                    Capsule()
                        .fill(BroadcastTheme.elevatedPanel)
                        .frame(height: barHeight)
                        .overlay(
                            Capsule()
                                .strokeBorder(BroadcastTheme.hairlineBorder, lineWidth: 0.5)
                        )

                    // Playback progress fill
                    Capsule()
                        .fill(BroadcastTheme.accentBlue)
                        .frame(width: trackWidth * displayedProgress, height: barHeight)

                    // SponsorBlock colored category overlays (clamped & clipped to capsule bounds)
                    ZStack(alignment: .leading) {
                        ForEach(activeSegments) { segment in
                            if let range = Self.normalizedRange(for: segment, duration: safeDuration) {
                                let segWidth = max(2, trackWidth * (range.upperBound - range.lowerBound))
                                let segX = min(max(0, trackWidth - segWidth), trackWidth * range.lowerBound)
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(BroadcastTheme.sponsorColor(for: segment.category).opacity(0.92))
                                    .frame(width: segWidth, height: barHeight)
                                    .offset(x: segX)
                            }
                        }
                    }
                    .frame(width: trackWidth, height: barHeight, alignment: .leading)
                    .clipShape(Capsule())

                    // Interactive playhead thumb
                    if safeDuration > 0 && (isHovering || dragRatio != nil) {
                        Circle()
                            .fill(BroadcastTheme.textPrimary)
                            .frame(width: 12, height: 12)
                            .shadow(color: Color.black.opacity(0.45), radius: 2, y: 1)
                            .offset(x: max(0, min(trackWidth - 12, (trackWidth * displayedProgress) - 6)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())

                #if !os(tvOS)
                track.gesture(
                    DragGesture(minimumDistance: 0)
                        .updating(dragRatioState) { value, state, _ in
                            guard isInteractive, safeDuration > 0 else { return }
                            state = min(1.0, max(0.0, value.location.x / trackWidth))
                        }
                        .onEnded { value in
                            guard isInteractive, safeDuration > 0 else {
                                return
                            }
                            let targetSec = Self.seekTime(
                                atX: value.location.x,
                                trackWidth: trackWidth,
                                duration: safeDuration
                            )
                            onSeek(targetSec)
                        }
                )
                .onChange(of: dragRatio != nil) { _, dragging in
                    if wasDragging != dragging {
                        wasDragging = dragging
                        onDraggingChanged(dragging)
                    }
                }
                .onDisappear {
                    if wasDragging {
                        wasDragging = false
                        onDraggingChanged(false)
                    }
                }
                #else
                track
                #endif
            }
            .frame(height: 16)

            #if !os(tvOS)
            scrubTrack.onHover { hovering in
                isHovering = hovering
            }
            #else
            scrubTrack
            #endif

            if showTimeLabels {
                HStack {
                    Text(DurationFormatter.formatDuration(displayedCurrentTime))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textSecondary)

                    Spacer()

                    Text(DurationFormatter.formatRemaining(elapsed: displayedCurrentTime, duration: safeDuration))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textMuted)
                }
            }
        }
    }
}
