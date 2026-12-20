import AppKit
import Foundation

/// Modifier flags normalized for TubeGuide keyboard shortcut routing.
public struct KeyModifiers: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt

    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    /// Creates normalized `KeyModifiers` from AppKit `NSEvent.ModifierFlags`,
    /// ignoring hardware flags like `.numericPad`, `.function`, and `.capsLock`.
    public init(eventFlags: NSEvent.ModifierFlags) {
        var result: KeyModifiers = []
        if eventFlags.contains(.shift) { result.insert(.shift) }
        if eventFlags.contains(.control) { result.insert(.control) }
        if eventFlags.contains(.option) { result.insert(.option) }
        if eventFlags.contains(.command) { result.insert(.command) }
        self = result
    }
}

/// Non-character special keys handled by the macOS player & Full Screen keyboard router.
public enum SpecialKey: Sendable, Equatable, Hashable {
    case upArrow
    case downArrow
    case leftArrow
    case rightArrow
    case space
    case escape
    case returnKey
}

/// Pure, platform-neutral input snapshot describing a macOS keyboard event and active player UI context.
public struct KeyEventInput: Sendable, Equatable {
    public var characters: String
    public var specialKey: SpecialKey?
    public var modifiers: KeyModifiers
    public var isFullScreen: Bool
    public var isTextInputFocused: Bool
    public var hasPendingSponsorPrompt: Bool
    public var hasUndoableSponsorSkip: Bool
    public var hasDismissibleOverlay: Bool
    public var isModalPresented: Bool
    public var isPlayerSurfaceActive: Bool

    public init(
        characters: String = "",
        specialKey: SpecialKey? = nil,
        modifiers: KeyModifiers = [],
        isFullScreen: Bool = false,
        isTextInputFocused: Bool = false,
        hasPendingSponsorPrompt: Bool = false,
        hasUndoableSponsorSkip: Bool = false,
        hasDismissibleOverlay: Bool = false,
        isModalPresented: Bool = false,
        isPlayerSurfaceActive: Bool = true
    ) {
        self.characters = characters
        self.specialKey = specialKey
        self.modifiers = modifiers
        self.isFullScreen = isFullScreen
        self.isTextInputFocused = isTextInputFocused
        self.hasPendingSponsorPrompt = hasPendingSponsorPrompt
        self.hasUndoableSponsorSkip = hasUndoableSponsorSkip
        self.hasDismissibleOverlay = hasDismissibleOverlay
        self.isModalPresented = isModalPresented
        self.isPlayerSurfaceActive = isPlayerSurfaceActive
    }

    /// Converts an AppKit `NSEvent` key event into a testable `KeyEventInput` value.
    @MainActor
    public static func from(
        nsEvent: NSEvent,
        isFullScreen: Bool,
        isTextInputFocused: Bool,
        hasPendingSponsorPrompt: Bool,
        hasUndoableSponsorSkip: Bool,
        hasDismissibleOverlay: Bool = false,
        isModalPresented: Bool = false,
        isPlayerSurfaceActive: Bool = true
    ) -> KeyEventInput {
        let isKeyEvent = nsEvent.type == .keyDown || nsEvent.type == .keyUp
        let rawChars = isKeyEvent ? (nsEvent.charactersIgnoringModifiers ?? nsEvent.characters ?? "") : ""
        let mappedSpecialKey: SpecialKey?

        if isKeyEvent {
            switch nsEvent.keyCode {
            case 53:
                mappedSpecialKey = .escape
            case 49:
                mappedSpecialKey = .space
            case 36, 76:
                mappedSpecialKey = .returnKey
            default:
                switch nsEvent.specialKey {
                case .upArrow:
                    mappedSpecialKey = .upArrow
                case .downArrow:
                    mappedSpecialKey = .downArrow
                case .leftArrow:
                    mappedSpecialKey = .leftArrow
                case .rightArrow:
                    mappedSpecialKey = .rightArrow
                default:
                    mappedSpecialKey = nil
                }
            }
        } else {
            mappedSpecialKey = nil
        }

        return KeyEventInput(
            characters: rawChars,
            specialKey: mappedSpecialKey,
            modifiers: KeyModifiers(eventFlags: nsEvent.modifierFlags),
            isFullScreen: isFullScreen,
            isTextInputFocused: isTextInputFocused,
            hasPendingSponsorPrompt: hasPendingSponsorPrompt,
            hasUndoableSponsorSkip: hasUndoableSponsorSkip,
            hasDismissibleOverlay: hasDismissibleOverlay,
            isModalPresented: isModalPresented,
            isPlayerSurfaceActive: isPlayerSurfaceActive
        )
    }

    /// Evaluates whether an AppKit responder represents an active text input or embedded WebView
    /// (including `NSTextView`, `NSTextInputClient`, and `WKWebView`/`WKContentView`), optionally
    /// excluding a specific view subtree (such as the embedded YouTube playback `WKWebView`) so
    /// focusing the video player never silences playback shortcuts or `Esc`.
    @MainActor
    public static func isResponderTextOrWebInput(
        _ responder: NSResponder?,
        excludingView: NSView? = nil
    ) -> Bool {
        guard let responder else { return false }
        if let excluded = excludingView, let view = responder as? NSView {
            if view === excluded || view.isDescendant(of: excluded) {
                return false
            }
        }
        if responder is NSTextView || responder is NSTextInputClient {
            return true
        }
        if let textField = responder as? NSTextField, textField.isEditable {
            return true
        }
        let className = NSStringFromClass(type(of: responder))
        if className.contains("WKWebView") || className.contains("WKContentView") {
            return true
        }
        if let view = responder as? NSView {
            var current: NSView? = view.superview
            while let ancestor = current {
                let ancestorClass = NSStringFromClass(type(of: ancestor))
                if ancestorClass.contains("WKWebView") {
                    return true
                }
                current = ancestor.superview
            }
        }
        return false
    }
}

/// High-level player & broadcast navigation actions mapped from Section 9's macOS Keyboard Input Matrix.
public enum PlayerShortcutAction: Sendable, Equatable {
    case toggleFullScreen
    case togglePlayPause
    case toggleMute
    case toggleCaptions
    case surfPreviousChannel
    case surfNextChannel
    case appendChannelDigit(Character)
    case toggleMiniGuide
    case skipCurrentVideo
    case openBlockChannelMenu
    case cycleAudioNormalization
    case cycleSpeechEnhancement
    case confirmSponsorSkip
    case undoSponsorSkip
    case dismissOverlayOrExitFullScreen
}

/// Pure, deterministic keyboard shortcut router implementing every macOS shortcut in Section 9.
public struct KeyboardShortcutRouter: Sendable {
    public init() {}

    /// Routes `input` to a `PlayerShortcutAction` or `nil` when no shortcut matches.
    public func route(_ input: KeyEventInput) -> PlayerShortcutAction? {
        Self.route(input)
    }

    /// Routes `input` to a `PlayerShortcutAction` or `nil` when no shortcut matches.
    public static func route(_ input: KeyEventInput) -> PlayerShortcutAction? {
        // System/app chord modifiers (Cmd, Ctrl, Option) are reserved for menu/search shortcuts (e.g. Cmd+K).
        if !input.modifiers.intersection([.command, .control, .option]).isEmpty {
            return nil
        }

        // Never intercept any key (including Escape) while a modal sheet/alert is presented
        // or while typing in a text field / WKWebView input (e.g., Search field or Google Sign-In).
        if input.isModalPresented || input.isTextInputFocused {
            return nil
        }

        // Only route playback shortcuts when the player surface (Live Guide or Full Screen) is active.
        guard input.isPlayerSurfaceActive || input.isFullScreen else {
            return nil
        }

        // Escape routes to player overlay dismissal / Full Screen exit ONLY when a HUD menu,
        // Mini-Guide, or Full Screen player is actually active.
        if input.specialKey == .escape || input.characters == "\u{1B}" {
            guard input.isFullScreen || input.hasDismissibleOverlay else {
                return nil
            }
            return .dismissOverlayOrExitFullScreen
        }

        // Handle explicit special keys first.
        if let specialKey = input.specialKey {
            guard input.modifiers.isEmpty else { return nil }
            switch specialKey {
            case .upArrow:
                return input.isFullScreen ? .surfPreviousChannel : nil
            case .downArrow:
                return input.isFullScreen ? .surfNextChannel : nil
            case .space:
                return .togglePlayPause
            case .escape:
                return .dismissOverlayOrExitFullScreen
            case .leftArrow, .rightArrow, .returnKey:
                return nil
            }
        }

        // Character-based shortcuts require a single character.
        guard input.characters.count == 1, let ch = input.characters.first else {
            return nil
        }

        let normalized = String(ch).lowercased()

        // Shift-modified shortcuts: Shift+B, Shift+A, Shift+V.
        if input.modifiers == [.shift] {
            switch normalized {
            case "b":
                return .openBlockChannelMenu
            case "a":
                return .cycleAudioNormalization
            case "v":
                return .cycleSpeechEnhancement
            default:
                return nil
            }
        }

        // All remaining shortcuts require no modifier keys.
        guard input.modifiers.isEmpty else {
            return nil
        }

        // Direct numeric channel tuning (0-9).
        if ch.isASCII && ch.isNumber {
            return .appendChannelDigit(ch)
        }

        switch normalized {
        case "f":
            return .toggleFullScreen
        case "k", " ":
            return .togglePlayPause
        case "m":
            return .toggleMute
        case "c":
            return .toggleCaptions
        case "g":
            return input.isFullScreen ? .toggleMiniGuide : nil
        case "w", "n":
            return .skipCurrentVideo
        case "s":
            if input.hasPendingSponsorPrompt {
                return .confirmSponsorSkip
            } else if input.hasUndoableSponsorSkip {
                return .undoSponsorSkip
            }
            return nil
        default:
            return nil
        }
    }
}

/// Pure, deterministic volume-delta mapper for mouse wheel & trackpad scroll events over the
/// Full Screen video player. Normalizes macOS Natural Scrolling so rolling the wheel up always
/// increases volume and rolling down always decreases volume.
public struct ScrollWheelVolumeMapper: Sendable {
    public static let discreteStepPerNotch: Double = 0.05
    public static let preciseScalePerPoint: Double = 0.004

    public static func volumeDelta(
        scrollingDeltaY: Double,
        scrollingDeltaX: Double = 0.0,
        hasPreciseScrollingDeltas: Bool,
        isDirectionInvertedFromDevice: Bool,
        isMomentum: Bool = false
    ) -> Double? {
        guard scrollingDeltaY.isFinite, abs(scrollingDeltaY) > 0.0001 else {
            return nil
        }
        // Ignore horizontal-dominant gestures and trackpad inertial coasting.
        if abs(scrollingDeltaX) > abs(scrollingDeltaY) {
            return nil
        }
        if hasPreciseScrollingDeltas && isMomentum {
            return nil
        }

        // Normalize macOS Natural Scrolling so physical wheel-up / finger-up always turns volume up.
        let physicalY = isDirectionInvertedFromDevice ? -scrollingDeltaY : scrollingDeltaY
        guard abs(physicalY) > 0.0001 else { return nil }

        if hasPreciseScrollingDeltas {
            let delta = physicalY * preciseScalePerPoint
            return min(0.15, max(-0.15, delta))
        } else {
            let sign: Double = physicalY > 0 ? 1.0 : -1.0
            let notches = min(3.0, max(1.0, abs(physicalY).rounded()))
            return sign * notches * discreteStepPerNotch
        }
    }
}
