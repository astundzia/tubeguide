import Foundation

/// Discrete Siri Remote inputs handled by TubeGuide's Apple TV (tvOS) 10-foot interface
/// (Sections 8.6 and 9 of the TubeGuide Technical Specification).
public enum TVRemoteInput: String, Sendable, Equatable, Hashable, CaseIterable {
    case moveUp
    case moveDown
    case swipeUp
    case swipeDown
    case select
    case playPause
    case longPressPlayPause
    case menuBack
}

/// Snapshot of the tvOS playback surface and overlay visibility used to deterministically
/// route Siri Remote commands without coupling to SwiftUI/UIKit runtime state.
public struct TVPlayerSurfaceContext: Sendable, Equatable, Hashable {
    public var isFullScreen: Bool
    public var isMiniGuideVisible: Bool
    public var isQuickActionBarVisible: Bool
    public var hasActiveSponsorUndoToast: Bool
    public var hasPendingSponsorPrompt: Bool

    public init(
        isFullScreen: Bool = false,
        isMiniGuideVisible: Bool = false,
        isQuickActionBarVisible: Bool = false,
        hasActiveSponsorUndoToast: Bool = false,
        hasPendingSponsorPrompt: Bool = false
    ) {
        self.isFullScreen = isFullScreen
        self.isMiniGuideVisible = isMiniGuideVisible
        self.isQuickActionBarVisible = isQuickActionBarVisible
        self.hasActiveSponsorUndoToast = hasActiveSponsorUndoToast
        self.hasPendingSponsorPrompt = hasPendingSponsorPrompt
    }

    public var hasVisibleOverlayDrawer: Bool {
        isMiniGuideVisible || isQuickActionBarVisible
    }
}

/// High-level semantic actions emitted by `TVRemoteCommandRouter`.
public enum TVRemoteAction: Sendable, Equatable, Hashable {
    case surfChannel(delta: Int)
    case toggleMiniGuide(Bool)
    case toggleQuickActionBar(Bool)
    case togglePlayPause
    case markWatchedAndSkip
    case confirmSponsorSkip
    case undoSponsorSkip
    case exitFullScreen
    case openFullScreen
    case none
}

/// Pure, deterministic Siri Remote command router implementing Sections 8.6 & 9.
public struct TVRemoteCommandRouter: Sendable {
    public init() {}

    /// Routes a Siri Remote `input` given the active tvOS surface `context`.
    public func route(
        _ input: TVRemoteInput,
        context: TVPlayerSurfaceContext
    ) -> TVRemoteAction {
        Self.route(input, context: context)
    }

    /// Routes a Siri Remote `input` given the active tvOS surface `context`.
    public static func route(
        _ input: TVRemoteInput,
        context: TVPlayerSurfaceContext
    ) -> TVRemoteAction {
        switch input {
        case .moveUp:
            guard context.isFullScreen, !context.hasVisibleOverlayDrawer else {
                return .none
            }
            return .surfChannel(delta: -1)

        case .moveDown:
            guard context.isFullScreen, !context.hasVisibleOverlayDrawer else {
                return .none
            }
            return .surfChannel(delta: 1)

        case .swipeUp:
            guard context.isFullScreen else {
                return .none
            }
            return .toggleMiniGuide(true)

        case .swipeDown:
            guard context.isFullScreen else {
                return .none
            }
            return .toggleQuickActionBar(true)

        case .select:
            if context.hasPendingSponsorPrompt {
                return .confirmSponsorSkip
            }
            if !context.isFullScreen {
                return .openFullScreen
            }
            return .none

        case .playPause:
            return .togglePlayPause

        case .longPressPlayPause:
            return .markWatchedAndSkip

        case .menuBack:
            // Priority stack:
            // 1. Dismiss Quick Curation & Audio Bar
            // 2. Dismiss 4-row Mini-Guide Drawer
            // 3. Undo active SponsorBlock skip toast
            // 4. Exit Full Screen back to the 10-foot EPG Guide
            if context.isQuickActionBarVisible {
                return .toggleQuickActionBar(false)
            }
            if context.isMiniGuideVisible {
                return .toggleMiniGuide(false)
            }
            if context.hasActiveSponsorUndoToast {
                return .undoSponsorSkip
            }
            if context.isFullScreen {
                return .exitFullScreen
            }
            return .none
        }
    }

    /// Computes the next `TVPlayerSurfaceContext` after applying `action`, enforcing
    /// mutual exclusion between the top Quick Action Bar and bottom Mini-Guide Drawer.
    public static func nextContext(
        after action: TVRemoteAction,
        from context: TVPlayerSurfaceContext
    ) -> TVPlayerSurfaceContext {
        var updated = context
        switch action {
        case .toggleMiniGuide(let visible):
            updated.isMiniGuideVisible = visible
            if visible {
                updated.isQuickActionBarVisible = false
            }

        case .toggleQuickActionBar(let visible):
            updated.isQuickActionBarVisible = visible
            if visible {
                updated.isMiniGuideVisible = false
            }

        case .confirmSponsorSkip:
            updated.hasPendingSponsorPrompt = false

        case .undoSponsorSkip:
            updated.hasActiveSponsorUndoToast = false

        case .surfChannel:
            updated.hasPendingSponsorPrompt = false
            updated.hasActiveSponsorUndoToast = false

        case .exitFullScreen:
            updated.isFullScreen = false
            updated.isMiniGuideVisible = false
            updated.isQuickActionBarVisible = false

        case .openFullScreen:
            updated.isFullScreen = true
            updated.isMiniGuideVisible = false
            updated.isQuickActionBarVisible = false

        case .togglePlayPause, .markWatchedAndSkip, .none:
            break
        }
        return updated
    }
}
