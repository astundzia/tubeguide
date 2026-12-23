import CoreGraphics
import Foundation
import Observation
import TubeGuideDomain

/// Main-actor controller managing on-hover Quick Curation HUD visibility, auto-hide inactivity timing,
/// menu-open auto-hide lock, Full Screen channel-surf OSD banner, and 6-second Undo countdown progress.
@MainActor
@Observable
public final class HoverHUDController {
    /// Section 7.3 fade-in duration (`120ms` -> `0.12s`).
    public static let defaultFadeInDurationSec: Double = Double(ConfigConstants.hoverHUDFadeInMs) / 1000.0
    /// Section 7.3 pointer inactivity auto-hide delay (`2500ms` -> `2.5s`).
    public static let defaultAutoHideDelaySec: Double = Double(ConfigConstants.hoverHUDAutohideMs) / 1000.0
    /// Full Screen channel-surf retro OSD banner visibility duration (`3.0s`).
    public static let defaultChannelBannerDurationSec: Double = 3.0

    // MARK: - Timing Configuration

    public let fadeInDurationSec: Double
    public let autoHideDelaySec: Double
    public let channelBannerDurationSec: Double

    // MARK: - Observable HUD State

    public var isHUDVisible: Bool = false
    public var isPointerInside: Bool = false
    public var isSkipMenuPresented: Bool = false
    public var isBlockMenuPresented: Bool = false
    public var isOverflowMenuPresented: Bool = false
    public var isAirPlayMenuPresented: Bool = false
    public var isVolumeDragging: Bool = false
    public var isScrubDragging: Bool = false
    public var isChannelBannerVisible: Bool = false
    public var channelBannerTheme: Theme?

    /// Returns `true` whenever any HUD popover/dropdown menu is open or a slider is being dragged,
    /// locking auto-hide off.
    public var isAnyMenuPresented: Bool {
        isSkipMenuPresented
            || isBlockMenuPresented
            || isOverflowMenuPresented
            || isAirPlayMenuPresented
            || isVolumeDragging
            || isScrubDragging
    }

    // MARK: - Internal Timer Tasks

    @ObservationIgnored private var autoHideTask: Task<Void, Never>?
    @ObservationIgnored private var autoHideGeneration: UInt64 = 0
    @ObservationIgnored private var channelBannerTask: Task<Void, Never>?
    @ObservationIgnored private var channelBannerGeneration: UInt64 = 0
    @ObservationIgnored private var autoHideDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var lastPointerLocation: CGPoint?

    public init(
        fadeInDurationSec: Double = HoverHUDController.defaultFadeInDurationSec,
        autoHideDelaySec: Double = HoverHUDController.defaultAutoHideDelaySec,
        channelBannerDurationSec: Double = HoverHUDController.defaultChannelBannerDurationSec
    ) {
        self.fadeInDurationSec = max(0, fadeInDurationSec)
        self.autoHideDelaySec = max(0, autoHideDelaySec)
        self.channelBannerDurationSec = max(0, channelBannerDurationSec)
    }

    deinit {
        autoHideTask?.cancel()
        channelBannerTask?.cancel()
    }

    // MARK: - Pointer Tracking

    /// Called when the pointer enters the player surface; reveals the HUD and starts the auto-hide timer.
    public func handlePointerEntered() {
        if !isPointerInside { isPointerInside = true }
        if !isHUDVisible { isHUDVisible = true }
        scheduleAutoHideIfAllowed()
    }

    /// Called when the pointer moves inside the player surface; ensures HUD visibility and resets auto-hide.
    /// Zero `@Observable` mutation or `Task` respawn when already visible — only extends the deadline.
    public func handlePointerMoved() {
        if !isPointerInside { isPointerInside = true }
        if !isHUDVisible { isHUDVisible = true }
        scheduleAutoHideIfAllowed()
    }

    /// Coordinate-aware pointer hover handler ignoring stationary layout-induced `.active(samePoint)`
    /// callbacks (less than 2 pt delta) so layout shifts or Full Screen entry never falsely wake the HUD.
    public func handlePointerMoved(to location: CGPoint) {
        if let previous = lastPointerLocation {
            let distance = hypot(location.x - previous.x, location.y - previous.y)
            guard distance >= 2.0 else { return }
            lastPointerLocation = location
            handlePointerMoved()
        } else {
            lastPointerLocation = location
            if !isPointerInside { isPointerInside = true }
            if isHUDVisible {
                scheduleAutoHideIfAllowed()
            }
        }
    }

    /// Clears the cached pointer location (e.g. on Full Screen / Split-Deck transitions).
    public func resetPointerLocation() {
        lastPointerLocation = nil
    }

    /// Called when the pointer exits the player surface; hides HUD immediately unless a menu popover is open.
    public func handlePointerExited() {
        lastPointerLocation = nil
        if isPointerInside { isPointerInside = false }
        cancelAutoHideTimer()
        if !isAnyMenuPresented, isHUDVisible {
            isHUDVisible = false
        }
    }

    /// Temporarily reveals the HUD (e.g., via keyboard shortcut) and schedules auto-hide if no menu is open.
    public func revealHUDTemporarily() {
        if !isHUDVisible { isHUDVisible = true }
        scheduleAutoHideIfAllowed()
    }

    // MARK: - Menu Popover Locks

    /// Updates presentation state for the TubeGuide-only Skip duration popover.
    public func setSkipMenuPresented(_ presented: Bool) {
        if isSkipMenuPresented != presented { isSkipMenuPresented = presented }
        reconcileAfterMenuStateChange(presented: presented)
    }

    /// Updates presentation state for the "Don't Show Channel" split dropdown.
    /// The HUD never auto-hides while this menu is presented.
    public func setBlockMenuPresented(_ presented: Bool) {
        if isBlockMenuPresented != presented { isBlockMenuPresented = presented }
        reconcileAfterMenuStateChange(presented: presented)
    }

    /// Updates presentation state for the `•••` overflow menu.
    /// The HUD never auto-hides while this menu is presented.
    /// Dismissing the overflow popover also resets the nested moderation disclosure (`isBlockMenuPresented`)
    /// so dismissing outside the popover can never orphan `isAnyMenuPresented`.
    public func setOverflowMenuPresented(_ presented: Bool) {
        if isOverflowMenuPresented != presented { isOverflowMenuPresented = presented }
        if !presented, isBlockMenuPresented {
            isBlockMenuPresented = false
        }
        reconcileAfterMenuStateChange(presented: presented)
    }

    /// Updates presentation state for the AirPlay route picker popover.
    /// The HUD never auto-hides while this route picker is presented.
    public func setAirPlayMenuPresented(_ presented: Bool) {
        if isAirPlayMenuPresented != presented { isAirPlayMenuPresented = presented }
        reconcileAfterMenuStateChange(presented: presented)
    }

    /// Locks HUD auto-hide off while the user is actively dragging the on-video volume slider.
    public func setVolumeDragging(_ dragging: Bool) {
        if isVolumeDragging != dragging { isVolumeDragging = dragging }
        reconcileAfterMenuStateChange(presented: dragging)
    }

    /// Locks HUD auto-hide off while the user is actively dragging the timeline scrub bar.
    public func setScrubDragging(_ dragging: Bool) {
        if isScrubDragging != dragging { isScrubDragging = dragging }
        reconcileAfterMenuStateChange(presented: dragging)
    }

    /// Dismisses all open HUD menus and either resumes auto-hide (if pointer inside) or hides HUD.
    public func dismissAllMenus() {
        if isSkipMenuPresented { isSkipMenuPresented = false }
        if isBlockMenuPresented { isBlockMenuPresented = false }
        if isOverflowMenuPresented { isOverflowMenuPresented = false }
        if isAirPlayMenuPresented { isAirPlayMenuPresented = false }
        if isVolumeDragging { isVolumeDragging = false }
        if isScrubDragging { isScrubDragging = false }
        if isPointerInside {
            scheduleAutoHideIfAllowed()
        } else {
            cancelAutoHideTimer()
            if isHUDVisible { isHUDVisible = false }
        }
    }

    // MARK: - Full Screen Channel-Surf Banner OSD

    /// Displays the retro upper-left channel banner OSD (`CH 04 • SCIENCE & SPACE`) for `channelBannerDurationSec` (`3.0s`).
    public func showChannelSurfBanner(for theme: Theme) {
        channelBannerTheme = theme
        isChannelBannerVisible = true

        channelBannerTask?.cancel()
        channelBannerGeneration &+= 1
        let generation = channelBannerGeneration
        let delaySec = channelBannerDurationSec

        channelBannerTask = Task { [weak self] in
            if delaySec > 0 {
                let ns = UInt64((delaySec * 1_000_000_000.0).rounded())
                try? await Task.sleep(nanoseconds: ns)
            }
            guard !Task.isCancelled, let self, self.channelBannerGeneration == generation else {
                return
            }
            self.isChannelBannerVisible = false
        }
    }

    /// Immediately hides the channel-surf OSD banner and cancels its dismissal timer.
    public func hideChannelSurfBanner() {
        channelBannerTask?.cancel()
        channelBannerTask = nil
        channelBannerGeneration &+= 1
        isChannelBannerVisible = false
    }

    /// Cancels all active auto-hide and banner timers without mutating current visibility flags.
    public func cancelAllTimers() {
        cancelAutoHideTimer()
        channelBannerTask?.cancel()
        channelBannerTask = nil
        channelBannerGeneration &+= 1
    }

    // MARK: - 6-Second Curation Undo Countdown Progress

    /// Returns normalized remaining progress in `0.0...1.0` over the Undo window (`ConfigConstants.curationActionUndoWindowSec = 6s`).
    public func undoRemainingProgress(action: CurationUndoAction, now: Int) -> Double {
        Self.undoRemainingProgress(action: action, now: now)
    }

    /// Pure static helper computing remaining Undo progress in `0.0...1.0` at integer Unix timestamp `now`.
    public nonisolated static func undoRemainingProgress(action: CurationUndoAction, now: Int) -> Double {
        undoRemainingProgress(action: action, nowSeconds: Double(now))
    }

    /// Pure static helper computing remaining Undo progress in `0.0...1.0` at fractional Unix timestamp `nowSeconds`.
    public nonisolated static func undoRemainingProgress(action: CurationUndoAction, nowSeconds: Double) -> Double {
        guard nowSeconds.isFinite else { return 0.0 }
        let explicitWindow = Double(action.expiresAt - action.createdAt)
        let totalWindow = explicitWindow > 0
            ? explicitWindow
            : Double(ConfigConstants.curationActionUndoWindowSec)
        guard totalWindow > 0 else { return 0.0 }

        let remaining = Double(action.expiresAt) - nowSeconds
        return min(1.0, max(0.0, remaining / totalWindow))
    }

    /// Returns whole seconds remaining until `action` expires (clamped to `>= 0`).
    public nonisolated static func undoRemainingSeconds(action: CurationUndoAction, now: Int) -> Int {
        max(0, action.expiresAt - now)
    }

    // MARK: - Private Helpers

    private func reconcileAfterMenuStateChange(presented: Bool) {
        if presented {
            isHUDVisible = true
            cancelAutoHideTimer()
        } else if !isAnyMenuPresented {
            if isPointerInside {
                scheduleAutoHideIfAllowed()
            } else {
                cancelAutoHideTimer()
                isHUDVisible = false
            }
        }
    }

    private func scheduleAutoHideIfAllowed() {
        guard !isAnyMenuPresented else {
            cancelAutoHideTimer()
            return
        }

        let clock = ContinuousClock()
        let nextDeadline = clock.now.advanced(by: .seconds(autoHideDelaySec))
        autoHideDeadline = nextDeadline

        // Reuse the existing auto-hide loop instead of cancelling & respawning Tasks at 60-120 Hz.
        guard autoHideTask == nil else { return }

        let generation = autoHideGeneration
        autoHideTask = Task { [weak self] in
            let clock = ContinuousClock()
            while !Task.isCancelled {
                guard let self, self.autoHideGeneration == generation else { return }
                guard let deadline = self.autoHideDeadline else { break }
                let now = clock.now
                if now >= deadline {
                    break
                }
                let remaining = now.duration(to: deadline)
                try? await clock.sleep(for: remaining)
            }
            guard !Task.isCancelled, let self, self.autoHideGeneration == generation else {
                return
            }
            self.autoHideTask = nil
            self.autoHideDeadline = nil
            guard !self.isAnyMenuPresented else {
                return
            }
            if self.isHUDVisible {
                self.isHUDVisible = false
            }
        }
    }

    private func cancelAutoHideTimer() {
        autoHideTask?.cancel()
        autoHideTask = nil
        autoHideDeadline = nil
        autoHideGeneration &+= 1
    }
}
