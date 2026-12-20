import AppKit
import Testing
import TubeGuideMacHoverHUD
import WebKit

@Suite("KeyboardShortcutRouter (Section 9 Matrix)")
struct KeyboardShortcutRouterTests {
    // MARK: - Global & Playback Controls

    @Test("F toggles Full Screen in both windowed Guide and Full Screen contexts")
    func fTogglesFullScreen() {
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "f", isFullScreen: false)) == .toggleFullScreen)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "F", isFullScreen: true)) == .toggleFullScreen)
        #expect(KeyboardShortcutRouter().route(KeyEventInput(characters: "f", isFullScreen: true)) == .toggleFullScreen)
    }

    @Test("Space and K toggle play/pause in both windowed and Full Screen contexts")
    func spaceAndKTogglePlayPause() {
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .space, isFullScreen: false)) == .togglePlayPause)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .space, isFullScreen: true)) == .togglePlayPause)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: " ", isFullScreen: false)) == .togglePlayPause)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "k", isFullScreen: false)) == .togglePlayPause)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "K", isFullScreen: true)) == .togglePlayPause)
    }

    // MARK: - Full Screen Channel Surfing & Mini-Guide

    @Test("Up and Down arrows surf channels ONLY in Full Screen Mode")
    func upDownSurfOnlyInFullScreen() {
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .upArrow, isFullScreen: true)) == .surfPreviousChannel)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .downArrow, isFullScreen: true)) == .surfNextChannel)

        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .upArrow, isFullScreen: false)) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .downArrow, isFullScreen: false)) == nil)
    }

    @Test("G toggles the 4-row Mini-Guide ONLY in Full Screen Mode")
    func gTogglesMiniGuideOnlyInFullScreen() {
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "g", isFullScreen: true)) == .toggleMiniGuide)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "G", isFullScreen: true)) == .toggleMiniGuide)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "g", isFullScreen: false)) == nil)
    }

    // MARK: - Numeric Channel Tuning

    @Test("Digits 0 through 9 route to appendChannelDigit in both Guide and Full Screen")
    func numericDigitsRouteToChannelTuning() {
        for digit in "0123456789" {
            let guideResult = KeyboardShortcutRouter.route(
                KeyEventInput(characters: String(digit), isFullScreen: false)
            )
            let fullScreenResult = KeyboardShortcutRouter.route(
                KeyEventInput(characters: String(digit), isFullScreen: true)
            )
            #expect(guideResult == .appendChannelDigit(digit))
            #expect(fullScreenResult == .appendChannelDigit(digit))
        }
    }

    // MARK: - Mid-Stream Curation & Audio Normalization

    @Test("W and N skip current video immediately")
    func wAndNSkipCurrentVideo() {
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "w", isFullScreen: false)) == .skipCurrentVideo)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "W", isFullScreen: true)) == .skipCurrentVideo)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "n", isFullScreen: false)) == .skipCurrentVideo)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "N", isFullScreen: true)) == .skipCurrentVideo)
    }

    @Test("Shift+B opens Block Channel menu; unmodified B does nothing")
    func shiftBOpensBlockChannelMenu() {
        #expect(
            KeyboardShortcutRouter.route(KeyEventInput(characters: "B", modifiers: [.shift], isFullScreen: false))
                == .openBlockChannelMenu
        )
        #expect(
            KeyboardShortcutRouter.route(KeyEventInput(characters: "b", modifiers: [.shift], isFullScreen: true))
                == .openBlockChannelMenu
        )
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "b", modifiers: [])) == nil)
    }

    @Test("Shift+A cycles Audio Normalization mode; unmodified A does nothing")
    func shiftACyclesAudioNormalization() {
        #expect(
            KeyboardShortcutRouter.route(KeyEventInput(characters: "A", modifiers: [.shift], isFullScreen: false))
                == .cycleAudioNormalization
        )
        #expect(
            KeyboardShortcutRouter.route(KeyEventInput(characters: "a", modifiers: [.shift], isFullScreen: true))
                == .cycleAudioNormalization
        )
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "a", modifiers: [])) == nil)
    }

    // MARK: - SponsorBlock Confirm / Undo (S)

    @Test("S confirms prompted SponsorBlock skip, falls back to undo skip, or returns nil when idle")
    func sHandlesSponsorPromptAndUndo() {
        // Pending prompt takes priority even if undoable skip also exists
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "s", hasPendingSponsorPrompt: true, hasUndoableSponsorSkip: true)
            ) == .confirmSponsorSkip
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "S", hasPendingSponsorPrompt: true, hasUndoableSponsorSkip: false)
            ) == .confirmSponsorSkip
        )

        // No pending prompt + undoable skip -> undo
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "s", hasPendingSponsorPrompt: false, hasUndoableSponsorSkip: true)
            ) == .undoSponsorSkip
        )

        // Neither active -> nil
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "s", hasPendingSponsorPrompt: false, hasUndoableSponsorSkip: false)
            ) == nil
        )
    }

    // MARK: - Escape & Text-Input Focus Suppression

    @Test("Escape routes to dismissOverlayOrExitFullScreen ONLY when Full Screen or a player overlay is active and no modal or text input is focused")
    func escapeRoutesOnlyWhenOverlayOrFullScreenActive() {
        // Active Full Screen with no text input focused -> routes Escape
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .escape, isFullScreen: true, isTextInputFocused: false)
            ) == .dismissOverlayOrExitFullScreen
        )
        // Text input focused -> NEVER hijack Escape even in Full Screen (lets search/fields cancel cleanly)
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "\u{1B}", isFullScreen: true, isTextInputFocused: true)
            ) == nil
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .escape, isFullScreen: false, isTextInputFocused: true, hasDismissibleOverlay: true)
            ) == nil
        )

        // Windowed mode with a dismissible HUD menu / Mini-Guide overlay -> routes Escape
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .escape, isFullScreen: false, hasDismissibleOverlay: true)
            ) == .dismissOverlayOrExitFullScreen
        )

        // Windowed mode with NO active overlay (e.g. search popover, alerts, normal browsing) -> nil so SwiftUI/AppKit handles Esc natively
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .escape, isFullScreen: false, isTextInputFocused: false, hasDismissibleOverlay: false)
            ) == nil
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .escape, isFullScreen: false, isTextInputFocused: true, hasDismissibleOverlay: false)
            ) == nil
        )

        // Non-player surface (Settings, Themes, History tabs) -> suppresses all player shortcuts when not Full Screen
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .space, isFullScreen: false, isPlayerSurfaceActive: false)
            ) == nil
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "f", isFullScreen: false, isPlayerSurfaceActive: false)
            ) == nil
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "4", isFullScreen: false, isPlayerSurfaceActive: false)
            ) == nil
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .escape, isFullScreen: false, hasDismissibleOverlay: true, isPlayerSurfaceActive: false)
            ) == nil
        )

        // Modal sheet or alert presented -> NEVER hijack Escape or player hotkeys
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .escape, isFullScreen: true, hasDismissibleOverlay: true, isModalPresented: true)
            ) == nil
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(characters: "f", isFullScreen: false, isModalPresented: true)
            ) == nil
        )
        #expect(
            KeyboardShortcutRouter.route(
                KeyEventInput(specialKey: .space, isFullScreen: false, isModalPresented: true)
            ) == nil
        )
    }

    @Test("isResponderTextOrWebInput identifies NSTextView, NSTextField, and WKWebView descendants")
    @MainActor
    func responderTextOrWebInputDetection() {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        let webChild = NSView(frame: NSRect(x: 0, y: 0, width: 50, height: 50))
        webView.addSubview(webChild)
        let plainView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        #expect(KeyEventInput.isResponderTextOrWebInput(textView) == true)
        #expect(KeyEventInput.isResponderTextOrWebInput(textField) == true)
        #expect(KeyEventInput.isResponderTextOrWebInput(webView) == true)
        #expect(KeyEventInput.isResponderTextOrWebInput(webChild) == true)
        #expect(KeyEventInput.isResponderTextOrWebInput(plainView) == false)
        #expect(KeyEventInput.isResponderTextOrWebInput(nil) == false)
    }

    @Test("Text input focus suppresses all non-Escape player shortcuts")
    func textInputFocusSuppressesAllShortcutsExceptEscape() {
        let suppressedInputs: [KeyEventInput] = [
            KeyEventInput(characters: "f", isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(specialKey: .space, isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "k", isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(specialKey: .upArrow, isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(specialKey: .downArrow, isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "4", isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "g", isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "w", isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "n", isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "B", modifiers: [.shift], isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "A", modifiers: [.shift], isFullScreen: true, isTextInputFocused: true),
            KeyEventInput(characters: "s", isFullScreen: true, isTextInputFocused: true, hasPendingSponsorPrompt: true),
            KeyEventInput(characters: "s", isFullScreen: true, isTextInputFocused: true, hasUndoableSponsorSkip: true)
        ]

        for input in suppressedInputs {
            #expect(KeyboardShortcutRouter.route(input) == nil)
        }
    }

    // MARK: - Modifier Filtering & Unmapped Keys

    @Test("Command, Control, Option chords and unmapped keys return nil")
    func systemModifiersAndUnmappedKeysIgnored() {
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "k", modifiers: [.command])) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "w", modifiers: [.command])) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "f", modifiers: [.command])) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "n", modifiers: [.control])) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "s", modifiers: [.option], hasPendingSponsorPrompt: true)) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "B", modifiers: [.command, .shift])) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "F", modifiers: [.shift])) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "x")) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "ff")) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "")) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .leftArrow, isFullScreen: true)) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .rightArrow, isFullScreen: true)) == nil)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(specialKey: .returnKey, isFullScreen: true)) == nil)
    }

    @Test("KeyModifiers normalizes NSEvent.ModifierFlags ignoring hardware flags")
    func normalizesNSEventModifierFlags() {
        let arrowFlags: NSEvent.ModifierFlags = [.numericPad, .function, .capsLock]
        #expect(KeyModifiers(eventFlags: arrowFlags) == [])

        let shiftBFlags: NSEvent.ModifierFlags = [.shift, .capsLock]
        #expect(KeyModifiers(eventFlags: shiftBFlags) == [.shift])

        let cmdShiftFlags: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
        #expect(KeyModifiers(eventFlags: cmdShiftFlags) == [.command, .shift, .option, .control])
    }

    @Test("KeyEventInput.from(nsEvent:) extracts characters, special keys, and modifiers")
    @MainActor
    func convertsNSEventToKeyEventInput() throws {
        let keyDownEscape = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: 53
            )
        )
        let escapeInputFocused = KeyEventInput.from(
            nsEvent: keyDownEscape,
            isFullScreen: true,
            isTextInputFocused: true,
            hasPendingSponsorPrompt: false,
            hasUndoableSponsorSkip: false
        )
        #expect(escapeInputFocused.specialKey == .escape)
        #expect(KeyboardShortcutRouter.route(escapeInputFocused) == nil)

        let escapeInputUnfocused = KeyEventInput.from(
            nsEvent: keyDownEscape,
            isFullScreen: true,
            isTextInputFocused: false,
            hasPendingSponsorPrompt: false,
            hasUndoableSponsorSkip: false
        )
        #expect(escapeInputUnfocused.specialKey == .escape)
        #expect(KeyboardShortcutRouter.route(escapeInputUnfocused) == .dismissOverlayOrExitFullScreen)

        let shiftBEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.shift],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "B",
                charactersIgnoringModifiers: "B",
                isARepeat: false,
                keyCode: 11
            )
        )
        let shiftBInput = KeyEventInput.from(
            nsEvent: shiftBEvent,
            isFullScreen: false,
            isTextInputFocused: false,
            hasPendingSponsorPrompt: false,
            hasUndoableSponsorSkip: false
        )
        #expect(shiftBInput.modifiers == [.shift])
        #expect(KeyboardShortcutRouter.route(shiftBInput) == .openBlockChannelMenu)
    }

    @Test("C toggles closed captions and Shift+V cycles AI speech enhancement")
    func captionsAndSpeechEnhancementShortcuts() {
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "c")) == .toggleCaptions)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "C", modifiers: [])) == .toggleCaptions)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "v", modifiers: [.shift])) == .cycleSpeechEnhancement)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "V", modifiers: [.shift])) == .cycleSpeechEnhancement)
        // Ignored when typing in text fields
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "c", isTextInputFocused: true)) == nil)
    }

    @Test("ScrollWheelVolumeMapper normalizes Natural Scrolling for discrete mouse wheels and trackpads")
    func scrollWheelVolumeMapping() {
        // Discrete wheel up (Natural OFF): +1 -> +0.05
        let wheelUpStandard = ScrollWheelVolumeMapper.volumeDelta(
            scrollingDeltaY: 1.0,
            hasPreciseScrollingDeltas: false,
            isDirectionInvertedFromDevice: false
        )
        #expect(wheelUpStandard == 0.05)

        // Discrete wheel up (Natural ON): -1 with inverted=true -> still +0.05
        let wheelUpNatural = ScrollWheelVolumeMapper.volumeDelta(
            scrollingDeltaY: -1.0,
            hasPreciseScrollingDeltas: false,
            isDirectionInvertedFromDevice: true
        )
        #expect(wheelUpNatural == 0.05)

        // Discrete wheel down (Natural ON): +1 with inverted=true -> -0.05
        let wheelDownNatural = ScrollWheelVolumeMapper.volumeDelta(
            scrollingDeltaY: 1.0,
            hasPreciseScrollingDeltas: false,
            isDirectionInvertedFromDevice: true
        )
        #expect(wheelDownNatural == -0.05)

        // Trackpad momentum tail is ignored so volume does not coast
        let momentumIgnored = ScrollWheelVolumeMapper.volumeDelta(
            scrollingDeltaY: -12.0,
            hasPreciseScrollingDeltas: true,
            isDirectionInvertedFromDevice: true,
            isMomentum: true
        )
        #expect(momentumIgnored == nil)

        // Horizontal-dominant swipe is ignored
        let horizontalIgnored = ScrollWheelVolumeMapper.volumeDelta(
            scrollingDeltaY: 2.0,
            scrollingDeltaX: 15.0,
            hasPreciseScrollingDeltas: true,
            isDirectionInvertedFromDevice: true
        )
        #expect(horizontalIgnored == nil)
    }

    @Test("isResponderTextOrWebInput excludes the embedded playback WebView subtree while still flagging other inputs")
    @MainActor
    func responderTextInputExcludesPlaybackSubtree() {
        let playerContainer = NSView()
        let nestedResponder = NSTextView()
        playerContainer.addSubview(nestedResponder)

        let searchTextView = NSTextView()

        // Without exclusion, any NSTextView / NSTextInputClient is treated as text input
        #expect(KeyEventInput.isResponderTextOrWebInput(nestedResponder) == true)
        #expect(KeyEventInput.isResponderTextOrWebInput(searchTextView) == true)

        // Excluding the embedded playback view keeps shortcuts active when player has focus
        #expect(KeyEventInput.isResponderTextOrWebInput(playerContainer, excludingView: playerContainer) == false)
        #expect(KeyEventInput.isResponderTextOrWebInput(nestedResponder, excludingView: playerContainer) == false)

        // Separate text fields (Search, Settings, Login sheet) remain protected
        #expect(KeyEventInput.isResponderTextOrWebInput(searchTextView, excludingView: playerContainer) == true)
    }
}
