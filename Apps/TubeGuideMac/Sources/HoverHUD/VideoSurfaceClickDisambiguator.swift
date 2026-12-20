import AppKit
import CoreGraphics
import Foundation

/// Disambiguates single clicks (play/pause) from double clicks (Full Screen toggle)
/// on the video player surface without delaying double-click responsiveness.
@MainActor
public final class VideoSurfaceClickDisambiguator {
    /// Maximum pointer movement in points allowed between two taps of a double-click.
    public static let defaultMaxDoubleClickDistancePt: CGFloat = 24.0

    /// Clamped platform double-click interval so single-click play/pause stays snappy
    /// while remaining comfortable for double-clicking.
    public static var platformDoubleClickWindowSec: Double {
        min(0.28, max(0.20, NSEvent.doubleClickInterval))
    }

    public let doubleClickWindowSec: Double
    public let maxDoubleClickDistancePt: CGFloat

    public var hasPendingSingleTap: Bool {
        pendingTap != nil
    }

    private struct PendingTap {
        let location: CGPoint
        let generation: UInt64
    }

    private var pendingTap: PendingTap?
    private var pendingTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    public init(
        doubleClickWindowSec: Double = VideoSurfaceClickDisambiguator.platformDoubleClickWindowSec,
        maxDoubleClickDistancePt: CGFloat = VideoSurfaceClickDisambiguator.defaultMaxDoubleClickDistancePt
    ) {
        self.doubleClickWindowSec = max(0, doubleClickWindowSec)
        self.maxDoubleClickDistancePt = max(0, maxDoubleClickDistancePt)
    }

    deinit {
        pendingTask?.cancel()
    }

    /// Registers a tap at `location`. A second tap within `doubleClickWindowSec` and
    /// `maxDoubleClickDistancePt` fires `onDoubleTap` immediately and suppresses `onSingleTap`.
    public func registerTap(
        at location: CGPoint,
        onSingleTap: @escaping @MainActor () -> Void,
        onDoubleTap: @escaping @MainActor () -> Void
    ) {
        if let pending = pendingTap,
           hypot(location.x - pending.location.x, location.y - pending.location.y) <= maxDoubleClickDistancePt {
            pendingTask?.cancel()
            pendingTask = nil
            pendingTap = nil
            generation &+= 1
            onDoubleTap()
            return
        }

        pendingTask?.cancel()
        pendingTask = nil
        generation &+= 1
        let currentGen = generation
        pendingTap = PendingTap(location: location, generation: currentGen)

        if doubleClickWindowSec <= 0 {
            pendingTap = nil
            onSingleTap()
            return
        }

        let delaySec = doubleClickWindowSec
        pendingTask = Task { [weak self] in
            let nanos = UInt64((delaySec * 1_000_000_000.0).rounded())
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled,
                  let self,
                  self.generation == currentGen,
                  self.pendingTap?.generation == currentGen else {
                return
            }
            self.pendingTap = nil
            self.pendingTask = nil
            onSingleTap()
        }
    }

    /// Cancels any pending single-tap action.
    public func cancel() {
        pendingTask?.cancel()
        pendingTask = nil
        pendingTap = nil
        generation &+= 1
    }
}
