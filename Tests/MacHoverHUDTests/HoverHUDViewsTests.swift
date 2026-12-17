import AppKit
import SwiftUI
import Testing
import TubeGuideDomain
import TubeGuideMacHoverHUD
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("HoverHUD SwiftUI Views")
@MainActor
struct HoverHUDViewsTests {
    @Test("PlayerHoverHUDOverlay formatting helpers produce exact spec labels and URLs")
    func hoverHUDFormattingHelpers() {
        let scienceTheme = TestFixtures.theme(id: "t-sci", channelNumber: 4, name: "Science & Space")

        #expect(
            PlayerHoverHUDOverlay.hideCreatorOptionTitle(creatorName: "Veritasium", theme: scienceTheme)
                == "Hide \"Veritasium\" from this Theme (CH 04)"
        )
        #expect(
            PlayerHoverHUDOverlay.hideCreatorOptionTitle(creatorName: "", theme: nil)
                == "Hide \"Creator\" from this Theme (Active Channel)"
        )
        #expect(
            PlayerHoverHUDOverlay.blockCreatorOptionTitle(creatorName: "Veritasium")
                == "Block \"Veritasium\" Across All Channels"
        )

        #expect(PlayerHoverHUDOverlay.formatAudioGainTelemetry(gainDb: 4.24) == "+4.2 dB")
        #expect(PlayerHoverHUDOverlay.formatAudioGainTelemetry(gainDb: -1.56) == "-1.6 dB")
        #expect(PlayerHoverHUDOverlay.formatAudioGainTelemetry(gainDb: 0.0) == "+0.0 dB")
        #expect(PlayerHoverHUDOverlay.formatAudioGainTelemetry(gainDb: -0.02) == "+0.0 dB")
        #expect(PlayerHoverHUDOverlay.formatAudioGainTelemetry(gainDb: .nan) == "+0.0 dB")

        let segment = SponsorSegment(
            segmentUUID: "seg-1",
            videoId: "abc12345678",
            category: .musicOfftopic,
            startSec: 40,
            endSec: 75
        )
        #expect(PlayerHoverHUDOverlay.sponsorPromptLabel(for: segment) == "Skip Non-Music Section [S]")

        #expect(
            PlayerHoverHUDOverlay.youtubeWatchURL(for: "dQw4w9WgXcQ")?.absoluteString
                == "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        )
        #expect(PlayerHoverHUDOverlay.youtubeWatchURL(for: "   ") == nil)
    }

    @Test("PlayerHoverHUDOverlay constructs and hosts cleanly across HUD, menu, and SponsorBlock prompt states")
    func playerHoverHUDOverlayConstructionSanity() {
        let vm = HoverHUDTestFactory.makePopulatedGuideViewModel()
        let controller = HoverHUDController()
        controller.handlePointerEntered()
        vm.pendingSponsorPrompt = SponsorSegment(
            segmentUUID: "prompt-1",
            videoId: vm.activeSlot?.video.videoId ?? "vid_1",
            category: .sponsor,
            startSec: 60,
            endSec: 120
        )

        let overlay = PlayerHoverHUDOverlay(
            guideViewModel: vm,
            controller: controller
        )
        let hostingView = NSHostingView(rootView: overlay)
        hostingView.frame = NSRect(x: 0, y: 0, width: 960, height: 540)
        hostingView.layoutSubtreeIfNeeded()

        #expect(hostingView.frame.width == 960)
        #expect(hostingView.frame.height == 540)
        controller.cancelAllTimers()
    }

    @Test("UndoToastBanner constructs cleanly for every CurationUndoAction.Kind")
    func undoToastBannerConstructionSanity() {
        let kinds: [CurationUndoAction.Kind] = [
            .skipVideo,
            .dismissVideo,
            .hideCreatorFromTheme,
            .blockChannelGlobally
        ]

        for kind in kinds {
            #expect(!UndoToastBanner.iconName(for: kind).isEmpty)

            let action = CurationUndoAction(
                kind: kind,
                message: "Action \(kind.rawValue) completed",
                themeId: "theme-1",
                channelId: "UC_1",
                videoId: "vid_1",
                createdAt: 1_000,
                expiresAt: 1_006
            )

            let banner = UndoToastBanner(
                action: action,
                fixedNowUnix: 1_002,
                onUndo: {},
                onDismiss: {}
            )
            let hostingView = NSHostingView(rootView: banner)
            let size = hostingView.fittingSize
            #expect(size.width > 0)
            #expect(size.height > 0)
        }
    }

    @Test("MiniGuideDrawerView constructs cleanly for empty, 2-theme, and 10-theme lineups")
    func miniGuideDrawerViewConstructionSanity() {
        for count in [0, 2, 10] {
            let vm = HoverHUDTestFactory.makePopulatedGuideViewModel(themeCount: count)
            if count >= 5 {
                vm.activeThemeId = vm.themes[4].themeId
            }

            let drawer = MiniGuideDrawerView(guideViewModel: vm)
            let hostingView = NSHostingView(rootView: drawer)
            hostingView.frame = NSRect(x: 0, y: 0, width: 920, height: 320)
            hostingView.layoutSubtreeIfNeeded()

            let size = hostingView.fittingSize
            #expect(size.width > 0)
            #expect(size.height > 0)
        }
    }

    @Test("FullScreenPlayerView constructs cleanly with OSD banner, HUD, scrub bar, undo toast, and Mini-Guide")
    func fullScreenPlayerViewConstructionSanity() {
        let vm = HoverHUDTestFactory.makePopulatedGuideViewModel(themeCount: 8)
        let controller = HoverHUDController(autoHideDelaySec: 10.0, channelBannerDurationSec: 10.0)
        let scienceTheme = TestFixtures.theme(id: "theme-2", channelNumber: 4, name: "Science & Space")

        #expect(FullScreenPlayerView<EmptyView>.channelBannerHeadline(for: scienceTheme) == "CH 04 • SCIENCE & SPACE")
        #expect(FullScreenPlayerView<EmptyView>.numericBufferReadout(for: "0") == "CH 0_")
        #expect(FullScreenPlayerView<EmptyView>.numericBufferReadout(for: "04") == "CH 04")

        controller.handlePointerEntered()
        controller.showChannelSurfBanner(for: scienceTheme)
        vm.isFullScreen = true
        vm.numericTuneBuffer = "0"
        vm.activeUndoAction = CurationUndoAction(
            kind: .hideCreatorFromTheme,
            message: "Hidden Creator from CH 04",
            themeId: scienceTheme.themeId,
            channelId: "UC_1",
            createdAt: vm.nowUnix,
            expiresAt: vm.nowUnix + ConfigConstants.curationActionUndoWindowSec
        )
        vm.pendingSponsorPrompt = SponsorSegment(
            segmentUUID: "seg-prompt",
            videoId: vm.activeSlot?.video.videoId ?? "vid_1",
            category: .selfpromo,
            startSec: 20,
            endSec: 45
        )

        // State A: Full screen with scrub bar visible (Mini-Guide hidden)
        vm.isMiniGuideVisible = false
        let fullScreenWithScrub = FullScreenPlayerView(
            guideViewModel: vm,
            controller: controller
        ) {
            Color.black
        }
        let hostA = NSHostingView(rootView: fullScreenWithScrub)
        hostA.frame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        hostA.layoutSubtreeIfNeeded()
        #expect(hostA.frame.width == 1280)

        // State B: Full screen with slide-up Mini-Guide drawer visible
        vm.isMiniGuideVisible = true
        let fullScreenWithMiniGuide = FullScreenPlayerView(
            guideViewModel: vm,
            controller: controller
        ) {
            Color.black
        }
        let hostB = NSHostingView(rootView: fullScreenWithMiniGuide)
        hostB.frame = NSRect(x: 0, y: 0, width: 1280, height: 720)
        hostB.layoutSubtreeIfNeeded()
        #expect(hostB.frame.height == 720)

        controller.cancelAllTimers()
    }

    @Test("PlayerVideoRatingPill hosts cleanly and GuideViewModel toggles and rolls back video ratings")
    func videoRatingPillAndToggleLifecycle() {
        for rating in VideoRating.allCases {
            let pill = PlayerVideoRatingPill(rating: rating, isBusy: rating == .dislike) { _ in }
            let host = NSHostingView(rootView: pill)
            let size = host.fittingSize
            #expect(size.width > 0)
            #expect(size.height > 0)
        }

        let vm = HoverHUDTestFactory.makePopulatedGuideViewModel()
        let videoId = vm.activeSlot?.video.videoId ?? ""
        #expect(!videoId.isEmpty)
        #expect(vm.currentVideoRating == .none)

        // Like -> optimistic .like, confirm ok
        let likeReq = vm.beginToggleCurrentVideoRating(.like)
        #expect(likeReq?.videoId == videoId)
        #expect(likeReq?.rating == .like)
        #expect(vm.currentVideoRating == .like)
        #expect(vm.isUpdatingVideoRating == true)
        vm.finishVideoRatingResult(videoId: videoId, rating: .like, ok: true)
        #expect(vm.currentVideoRating == .like)
        #expect(vm.isUpdatingVideoRating == false)

        // Like again -> toggles off to .none
        let clearReq = vm.beginToggleCurrentVideoRating(.like)
        #expect(clearReq?.rating == VideoRating.none)
        #expect(vm.currentVideoRating == .none)
        vm.finishVideoRatingResult(videoId: videoId, rating: .none, ok: true)
        #expect(vm.currentVideoRating == .none)

        // Dislike fails -> rolls back cleanly to .none
        let dislikeReq = vm.beginToggleCurrentVideoRating(.dislike)
        #expect(dislikeReq?.rating == .dislike)
        #expect(vm.currentVideoRating == .dislike)
        vm.finishVideoRatingResult(videoId: videoId, rating: .dislike, ok: false)
        #expect(vm.currentVideoRating == .none)
        #expect(vm.isUpdatingVideoRating == false)
    }
}
