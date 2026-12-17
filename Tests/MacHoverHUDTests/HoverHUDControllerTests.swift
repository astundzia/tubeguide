import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacHoverHUD
import TubeGuideTestSupport

@Suite("HoverHUDController", .serialized)
@MainActor
struct HoverHUDControllerTests {
    @Test("Default timings match exact Section 7.3 specification constants")
    func defaultSection73Timings() {
        let controller = HoverHUDController()
        #expect(abs(controller.fadeInDurationSec - 0.12) < 0.0001)
        #expect(abs(controller.autoHideDelaySec - 2.5) < 0.0001)
        #expect(abs(controller.channelBannerDurationSec - 3.0) < 0.0001)
        #expect(controller.isHUDVisible == false)
        #expect(controller.isPointerInside == false)
        #expect(controller.isBlockMenuPresented == false)
        #expect(controller.isOverflowMenuPresented == false)
        #expect(controller.isChannelBannerVisible == false)
        #expect(controller.channelBannerTheme == nil)
    }

    @Test("Pointer enter, move, and exit transitions update HUD visibility immediately")
    func pointerEnterMoveExitTransitions() {
        let controller = HoverHUDController(autoHideDelaySec: 5.0)

        controller.handlePointerEntered()
        #expect(controller.isPointerInside == true)
        #expect(controller.isHUDVisible == true)

        controller.handlePointerMoved()
        #expect(controller.isPointerInside == true)
        #expect(controller.isHUDVisible == true)

        controller.handlePointerExited()
        #expect(controller.isPointerInside == false)
        #expect(controller.isHUDVisible == false)

        controller.cancelAllTimers()
    }

    @Test("Auto-hide fades out HUD after inactivity delay and resets timer on pointer movement")
    func autoHideSchedulingAndResetOnMove() async {
        let controller = HoverHUDController(autoHideDelaySec: 0.50)

        controller.handlePointerEntered()
        #expect(controller.isHUDVisible == true)

        // Move midway through the window (at 250ms) -> timer resets for another 500ms (to ~750ms total)
        try? await Task.sleep(nanoseconds: 250_000_000)
        #expect(controller.isHUDVisible == true)
        controller.handlePointerMoved()

        // 320ms after reset (570ms total > original 500ms, well before reset ~750ms) -> HUD must still be visible!
        try? await Task.sleep(nanoseconds: 320_000_000)
        #expect(controller.isHUDVisible == true)

        // Wait until auto-hide fires (generous deadline for CI scheduler jitter)
        let deadline = ContinuousClock.now + .milliseconds(3000)
        while controller.isHUDVisible && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(controller.isHUDVisible == false)
        #expect(controller.isPointerInside == true)
    }

    @Test("Open dropdown menus lock HUD visible against both auto-hide and pointer exit")
    func menuOpenAutoHideLock() async {
        let controller = HoverHUDController(autoHideDelaySec: 0.05)

        controller.handlePointerEntered()
        controller.setBlockMenuPresented(true)

        // Wait well past the 50ms auto-hide window -> must stay visible
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(controller.isHUDVisible == true)
        #expect(controller.isBlockMenuPresented == true)

        // Pointer leaving player area into the popover must NOT hide the HUD
        controller.handlePointerExited()
        #expect(controller.isPointerInside == false)
        #expect(controller.isHUDVisible == true)

        // Opening overflow menu too, then closing block menu -> still locked by overflow menu
        controller.setOverflowMenuPresented(true)
        controller.setBlockMenuPresented(false)
        #expect(controller.isHUDVisible == true)
        #expect(controller.isAnyMenuPresented == true)

        // Closing the final open menu while pointer is outside immediately hides HUD
        controller.setOverflowMenuPresented(false)
        #expect(controller.isAnyMenuPresented == false)
        #expect(controller.isHUDVisible == false)
    }

    @Test("Closing a menu while pointer remains inside resumes auto-hide scheduling")
    func closingMenuWhilePointerInsideResumesAutoHide() async {
        let controller = HoverHUDController(autoHideDelaySec: 0.05)

        controller.handlePointerEntered()
        controller.setOverflowMenuPresented(true)
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(controller.isHUDVisible == true)

        // Close menu while pointer is still inside -> stays visible briefly, then auto-hides
        controller.setOverflowMenuPresented(false)
        #expect(controller.isHUDVisible == true)

        let deadline = ContinuousClock.now + .milliseconds(3000)
        while controller.isHUDVisible && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.isHUDVisible == false)
    }

    @Test("AirPlay popover and dismissAllMenus respect auto-hide lock semantics")
    func airPlayLockAndDismissAllMenus() async {
        let controller = HoverHUDController(autoHideDelaySec: 0.05)

        controller.handlePointerEntered()
        controller.setAirPlayMenuPresented(true)
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(controller.isHUDVisible == true)

        controller.handlePointerExited()
        #expect(controller.isHUDVisible == true)

        controller.dismissAllMenus()
        #expect(controller.isAnyMenuPresented == false)
        #expect(controller.isHUDVisible == false)

        // Skip menu popover also locks auto-hide until dismissed
        controller.setSkipMenuPresented(true)
        #expect(controller.isAnyMenuPresented == true)
        #expect(controller.isHUDVisible == true)
        controller.dismissAllMenus()
        #expect(controller.isSkipMenuPresented == false)
        #expect(controller.isAnyMenuPresented == false)
    }

    @Test("showChannelSurfBanner shows theme OSD, resets on rapid surf, and auto-hides after duration")
    func channelSurfBannerShowAndAutoHide() async {
        let controller = HoverHUDController(channelBannerDurationSec: 0.16)
        let techTheme = TestFixtures.theme(id: "t-tech", channelNumber: 2, name: "Tech & Hardware")
        let scienceTheme = TestFixtures.theme(id: "t-sci", channelNumber: 4, name: "Science & Space")

        controller.showChannelSurfBanner(for: techTheme)
        #expect(controller.isChannelBannerVisible == true)
        #expect(controller.channelBannerTheme == techTheme)

        // Rapid channel surf after 80ms updates theme and extends banner duration
        try? await Task.sleep(nanoseconds: 80_000_000)
        controller.showChannelSurfBanner(for: scienceTheme)
        #expect(controller.isChannelBannerVisible == true)
        #expect(controller.channelBannerTheme == scienceTheme)

        // 100ms after second surf (180ms total > first 160ms) -> still visible
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(controller.isChannelBannerVisible == true)

        // Wait until auto-hide fires (generous deadline for CI scheduler jitter)
        let deadline = ContinuousClock.now + .milliseconds(3000)
        while controller.isChannelBannerVisible && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.isChannelBannerVisible == false)
        #expect(controller.channelBannerTheme == scienceTheme)

        // Explicit hide cancels immediately
        controller.showChannelSurfBanner(for: techTheme)
        #expect(controller.isChannelBannerVisible == true)
        controller.hideChannelSurfBanner()
        #expect(controller.isChannelBannerVisible == false)
    }

    @Test("undoRemainingProgress computes clamped 0.0...1.0 progress across the 6-second Undo window")
    func undoRemainingProgressMath() {
        let controller = HoverHUDController()
        let action = CurationUndoAction(
            kind: .blockChannelGlobally,
            message: "Blocked creator across all channels",
            themeId: "theme-tech",
            channelId: "UC_123",
            videoId: "vid_1",
            createdAt: 1_000,
            expiresAt: 1_000 + ConfigConstants.curationActionUndoWindowSec
        )

        #expect(abs(controller.undoRemainingProgress(action: action, now: 1_000) - 1.0) < 0.0001)
        #expect(abs(controller.undoRemainingProgress(action: action, now: 1_003) - 0.5) < 0.0001)
        #expect(abs(controller.undoRemainingProgress(action: action, now: 1_005) - (1.0 / 6.0)) < 0.0001)
        #expect(controller.undoRemainingProgress(action: action, now: 1_006) == 0.0)
        #expect(controller.undoRemainingProgress(action: action, now: 1_020) == 0.0)
        #expect(controller.undoRemainingProgress(action: action, now: 990) == 1.0)

        // Fractional seconds for smooth TimelineView progress
        #expect(abs(HoverHUDController.undoRemainingProgress(action: action, nowSeconds: 1_001.5) - 0.75) < 0.0001)
        #expect(HoverHUDController.undoRemainingProgress(action: action, nowSeconds: .nan) == 0.0)

        // Whole remaining seconds helper
        #expect(HoverHUDController.undoRemainingSeconds(action: action, now: 1_000) == 6)
        #expect(HoverHUDController.undoRemainingSeconds(action: action, now: 1_004) == 2)
        #expect(HoverHUDController.undoRemainingSeconds(action: action, now: 1_010) == 0)

        // Degenerate zero-duration action falls back safely without NaN
        let degenerate = CurationUndoAction(
            kind: .skipVideo,
            message: "Skipped",
            createdAt: 1_000,
            expiresAt: 1_000
        )
        #expect(controller.undoRemainingProgress(action: degenerate, now: 1_000) == 0.0)
    }

    @Test("Dismissing overflow popover while block menu disclosure is expanded resets isBlockMenuPresented and resumes auto-hide")
    func dismissingOverflowResetsBlockMenuAndResumesAutoHide() async {
        let controller = HoverHUDController(autoHideDelaySec: 0.05)

        // Case 1: Pointer exits while overflow + inline block section are open, then overflow dismisses.
        controller.handlePointerEntered()
        controller.setOverflowMenuPresented(true)
        controller.setBlockMenuPresented(true)
        #expect(controller.isAnyMenuPresented == true)

        controller.handlePointerExited()
        #expect(controller.isHUDVisible == true)

        controller.setOverflowMenuPresented(false)
        #expect(controller.isOverflowMenuPresented == false)
        #expect(controller.isBlockMenuPresented == false)
        #expect(controller.isAnyMenuPresented == false)
        #expect(controller.isHUDVisible == false)

        // Case 2: Pointer remains inside when overflow dismisses -> auto-hide resumes cleanly.
        controller.handlePointerEntered()
        controller.setOverflowMenuPresented(true)
        controller.setBlockMenuPresented(true)
        controller.setOverflowMenuPresented(false)
        #expect(controller.isBlockMenuPresented == false)
        #expect(controller.isHUDVisible == true)

        let deadline = ContinuousClock.now + .milliseconds(3000)
        while controller.isHUDVisible && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.isHUDVisible == false)
    }

    @Test("Volume slider drag locks HUD auto-hide, formatting helpers and M mute hotkey behave accurately")
    func volumeSliderHUDLockAndFormatting() async {
        let controller = HoverHUDController(autoHideDelaySec: 0.05)
        controller.handlePointerEntered()
        controller.setVolumeDragging(true)
        #expect(controller.isAnyMenuPresented == true)

        controller.handlePointerExited()
        #expect(controller.isHUDVisible == true)

        controller.setVolumeDragging(false)
        #expect(controller.isAnyMenuPresented == false)
        #expect(controller.isHUDVisible == false)

        // Speaker icon & percentage helpers
        #expect(PlayerVolumeControlPill.speakerSymbolName(volume: 0.8, isMuted: true) == "speaker.slash.fill")
        #expect(PlayerVolumeControlPill.speakerSymbolName(volume: 0.0, isMuted: false) == "speaker.slash.fill")
        #expect(PlayerVolumeControlPill.speakerSymbolName(volume: 0.2, isMuted: false) == "speaker.wave.1.fill")
        #expect(PlayerVolumeControlPill.speakerSymbolName(volume: 0.5, isMuted: false) == "speaker.wave.2.fill")
        #expect(PlayerVolumeControlPill.speakerSymbolName(volume: 0.9, isMuted: false) == "speaker.wave.3.fill")
        #expect(PlayerVolumeControlPill.formattedPercentage(volume: 0.654, isMuted: false) == "65%")
        #expect(PlayerVolumeControlPill.formattedPercentage(volume: 0.8, isMuted: true) == "0%")

        // M shortcut routes to toggleMute
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "m", isFullScreen: false)) == .toggleMute)
        #expect(KeyboardShortcutRouter.route(KeyEventInput(characters: "M", isFullScreen: true)) == .toggleMute)
    }
}
