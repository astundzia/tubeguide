import AppKit
import AVKit
import Foundation
import Testing
import TubeGuideAudioDSP
import TubeGuideDomain
@testable import TubeGuideMacWebPlayer
import TubeGuideTestSupport
import WebKit

@Suite("WebPlayerSessionStore, Weak Proxy & macOS View Configuration")
struct WebPlayerSessionAndViewsTests {
    // MARK: - Cookie Session Health Evaluation

    @Test("evaluateCookieSnapshots detects signed-in YouTube Premium session vs partial Google vs anonymous vs expired")
    func sessionCookieHealthEvaluation() {
        let now = Date(timeIntervalSince1970: 1_765_900_000)
        let future = now.addingTimeInterval(3600)
        let past = now.addingTimeInterval(-60)

        // 1. Full authenticated YouTube Premium cookie set
        let fullCookies = [
            SessionCookieSnapshot(name: "SID", value: "sid_val", domain: ".youtube.com", expiresDate: future),
            SessionCookieSnapshot(name: "SAPISID", value: "sapisid_val", domain: ".youtube.com", expiresDate: future),
            SessionCookieSnapshot(name: "__Secure-3PSID", value: "3psid_val", domain: ".youtube.com", expiresDate: future),
            SessionCookieSnapshot(name: "LOGIN_INFO", value: "AFmmF2swRQIhAL...", domain: ".youtube.com", expiresDate: future),
            SessionCookieSnapshot(name: "OTHER", value: "ignored", domain: ".example.com", expiresDate: future)
        ]
        let fullHealth = WebPlayerSessionStore.evaluateCookieSnapshots(fullCookies, at: now)
        #expect(fullHealth.isSignedIn == true)
        #expect(fullHealth.hasPremiumSessionCookies == true)
        #expect(fullHealth.cookieCount == 4)
        #expect(fullHealth.checkedAt == now)

        // 2. Partial Google-only cookie (not yet redirected to YouTube)
        let googleOnly = [
            SessionCookieSnapshot(name: "SID", value: "sid_google", domain: ".google.com", expiresDate: future)
        ]
        let googleHealth = WebPlayerSessionStore.evaluateCookieSnapshots(googleOnly, at: now)
        #expect(googleHealth.isSignedIn == true)
        #expect(googleHealth.hasPremiumSessionCookies == false)
        #expect(googleHealth.cookieCount == 1)

        // 3. Anonymous YouTube visitor cookies only
        let anonCookies = [
            SessionCookieSnapshot(name: "VISITOR_INFO1_LIVE", value: "xyz", domain: ".youtube.com", expiresDate: future),
            SessionCookieSnapshot(name: "YSC", value: "abc", domain: ".youtube.com", expiresDate: nil)
        ]
        let anonHealth = WebPlayerSessionStore.evaluateCookieSnapshots(anonCookies, at: now)
        #expect(anonHealth.isSignedIn == false)
        #expect(anonHealth.hasPremiumSessionCookies == false)
        #expect(anonHealth.cookieCount == 2)

        // 4. Expired session cookies are ignored
        let expiredCookies = [
            SessionCookieSnapshot(name: "SID", value: "old_sid", domain: ".youtube.com", expiresDate: past),
            SessionCookieSnapshot(name: "LOGIN_INFO", value: "old_login", domain: ".youtube.com", expiresDate: past)
        ]
        let expiredHealth = WebPlayerSessionStore.evaluateCookieSnapshots(expiredCookies, at: now)
        #expect(expiredHealth.isSignedIn == false)
        #expect(expiredHealth.hasPremiumSessionCookies == false)
        #expect(expiredHealth.cookieCount == 0)

        // 5. Empty cookie values do not count as signed in
        let emptyValues = [
            SessionCookieSnapshot(name: "SID", value: "   ", domain: ".youtube.com", expiresDate: future),
            SessionCookieSnapshot(name: "LOGIN_INFO", value: "", domain: ".youtube.com", expiresDate: future)
        ]
        let emptyHealth = WebPlayerSessionStore.evaluateCookieSnapshots(emptyValues, at: now)
        #expect(emptyHealth.isSignedIn == false)
        #expect(emptyHealth.hasPremiumSessionCookies == false)
        #expect(emptyHealth.cookieCount == 2)
    }

    @Test("WebPlayerSessionStore reads and clears cookies from an isolated WKWebsiteDataStore")
    @MainActor
    func sessionStoreReadsAndClearsNonPersistentStore() async throws {
        let store = WebPlayerSessionStore(dataStore: .nonPersistent())

        let initial = await store.checkYouTubeSessionHealth()
        #expect(initial.isSignedIn == false)
        #expect(initial.hasPremiumSessionCookies == false)

        let future = Date().addingTimeInterval(3600)
        let sid = try #require(
            HTTPCookie(properties: [
                .domain: ".youtube.com",
                .path: "/",
                .name: "SID",
                .value: "test_sid_token",
                .expires: future
            ])
        )
        let loginInfo = try #require(
            HTTPCookie(properties: [
                .domain: ".youtube.com",
                .path: "/",
                .name: "LOGIN_INFO",
                .value: "test_login_info",
                .expires: future
            ])
        )

        await store.dataStore.httpCookieStore.setCookie(sid)
        await store.dataStore.httpCookieStore.setCookie(loginInfo)

        let signedInHealth = await store.checkYouTubeSessionHealth()
        #expect(signedInHealth.isSignedIn == true)
        #expect(signedInHealth.hasPremiumSessionCookies == true)
        #expect(signedInHealth.cookieCount >= 2)

        await store.clearYouTubeSessionCookies()
        let clearedHealth = await store.checkYouTubeSessionHealth()
        #expect(clearedHealth.isSignedIn == false)
        #expect(clearedHealth.cookieCount == 0)
    }

    // MARK: - Weak Script Message Handler Proxy (No Retain Cycle)

    @Test("WeakScriptMessageHandlerProxy does not strongly retain its delegate")
    @MainActor
    func weakProxyAvoidsRetainCycle() {
        final class DummyHandler: NSObject, WKScriptMessageHandler {
            func userContentController(
                _ userContentController: WKUserContentController,
                didReceive message: WKScriptMessage
            ) {}
        }

        weak var weakHandler: DummyHandler?
        var proxy: WeakScriptMessageHandlerProxy?

        do {
            let handler = DummyHandler()
            weakHandler = handler
            proxy = WeakScriptMessageHandlerProxy(delegate: handler)
            #expect(proxy?.delegate === handler)
        }

        #expect(weakHandler == nil)
        #expect(proxy?.delegate == nil)
    }

    // MARK: - WKWebView Configuration & Coordinator Event Forwarding

    @Test("YouTubeWebPlayerView configures WKWebView with AirPlay 2, autoplay, and all 4 injected user scripts")
    @MainActor
    func webViewConfigurationInjectsAllFourScripts() {
        let store = WebPlayerSessionStore(dataStore: .nonPersistent())
        let dummy = WeakScriptMessageHandlerProxy(delegate: nil)
        let config = YouTubeWebPlayerView.makeWebViewConfiguration(
            sessionStore: store,
            quality: .hd1080Premium,
            audioMode: .standardBroadcast,
            audioDSPProvider: WebAudioDSPProvider(),
            messageHandler: dummy
        )

        #expect(config.websiteDataStore === store.dataStore)
        #expect(config.allowsAirPlayForMediaPlayback == true)
        #expect(config.mediaTypesRequiringUserActionForPlayback == [])

        let scripts = config.userContentController.userScripts
        #expect(scripts.count == 4)
        #expect(scripts[0].injectionTime == .atDocumentStart)
        #expect(scripts[0].source.contains("#masthead-container"))
        #expect(scripts[1].injectionTime == .atDocumentEnd)
        #expect(scripts[1].source.contains("window.__tubeguideAudio"))
        #expect(scripts[2].injectionTime == .atDocumentEnd)
        #expect(scripts[2].source.contains("window.__tubeguidePlayer"))
        #expect(scripts[3].injectionTime == .atDocumentEnd)
        #expect(scripts[3].source.contains("setPlaybackQualityRange"))
    }

    @Test("YouTubeWebPlayerView Coordinator forwards telemetry, SponsorBlock decisions, user scrubs, and video ended events")
    @MainActor
    func coordinatorEventForwardingPipeline() throws {
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let segment = SponsorSegment(
            segmentUUID: "coord-seg-1",
            videoId: "vid_coord_1",
            category: .sponsor,
            actionType: .skip,
            startSec: 15.0,
            endSec: 45.0
        )

        var receivedTelemetry: [PlayerTelemetry] = []
        var receivedDecisions: [SponsorBlockDecision] = []
        var endedCount = 0
        var readyVideoId: String?
        var errorMessage: String?

        let view = YouTubeWebPlayerView(
            videoId: "vid_coord_1",
            sponsorSegments: [segment],
            sessionStore: WebPlayerSessionStore(dataStore: .nonPersistent()),
            clock: clock,
            onTelemetry: { receivedTelemetry.append($0) },
            onSponsorDecision: { receivedDecisions.append($0) },
            onVideoEnded: { endedCount += 1 },
            onReady: { readyVideoId = $0 },
            onError: { errorMessage = $0 }
        )

        let coordinator = view.makeCoordinator()
        coordinator.handleBridgeEvent(.ready(videoId: "vid_coord_1"))
        #expect(readyVideoId == "vid_coord_1")

        let telemetry = PlayerTelemetry(
            videoId: "vid_coord_1",
            currentTimeSec: 20.0,
            durationSec: 300.0,
            isPlaying: true
        )
        coordinator.handleBridgeEvent(.telemetry(telemetry))
        #expect(receivedTelemetry == [telemetry])
        #expect(receivedDecisions.count == 1)
        if case .seekTo(let target, let event) = try #require(receivedDecisions.first) {
            #expect(target == 45.0)
            #expect(event.segmentUUID == "coord-seg-1")
        } else {
            Issue.record("Expected .seekTo decision")
        }

        // Undo skip returns start time and suppresses immediate re-skip
        let undoStart = coordinator.undoLastSponsorSkip()
        #expect(undoStart == 15.0)
        clock.advance(by: 1)
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(videoId: "vid_coord_1", currentTimeSec: 16.0, durationSec: 300.0, isPlaying: true)))
        #expect(receivedDecisions.count == 1)

        coordinator.handleBridgeEvent(.ended(videoId: "vid_coord_1"))
        #expect(endedCount == 1)

        coordinator.handleBridgeEvent(.error(message: "Transient error"))
        #expect(errorMessage == "Transient error")
    }

    @Test("Bridge origin validation restricts messages to HTTPS main-frame YouTube hosts and filters stale video events")
    @MainActor
    func bridgeOriginValidationAndStaleVideoFiltering() throws {
        // 1. Frame & origin security checks (#46)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "https", host: "www.youtube.com") == true)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "https", host: "youtube.com") == true)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "https", host: "www.youtube-nocookie.com") == true)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "https", host: "youtube-nocookie.com") == true)

        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: false, scheme: "https", host: "www.youtube.com") == false)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "http", host: "www.youtube.com") == false)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "https", host: "evil-youtube.com") == false)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "https", host: "youtube.com.attacker.test") == false)
        #expect(YouTubeWebPlayerView.Coordinator.isTrustedBridgeFrame(isMainFrame: true, scheme: "https", host: "accounts.google.com") == false)

        // Navigation allowlist
        #expect(YouTubeWebPlayerView.Coordinator.isAllowedMainFrameNavigationURL(try #require(URL(string: "https://www.youtube.com/watch?v=abc"))) == true)
        #expect(YouTubeWebPlayerView.Coordinator.isAllowedMainFrameNavigationURL(try #require(URL(string: "https://www.youtube-nocookie.com/embed/abc"))) == true)
        #expect(YouTubeWebPlayerView.Coordinator.isAllowedMainFrameNavigationURL(try #require(URL(string: "about:blank"))) == true)
        #expect(YouTubeWebPlayerView.Coordinator.isAllowedMainFrameNavigationURL(try #require(URL(string: "https://evil.example.com/phish"))) == false)
        #expect(YouTubeWebPlayerView.Coordinator.isAllowedMainFrameNavigationURL(try #require(URL(string: "file:///etc/passwd"))) == false)

        // 2. Stale cross-video events ignored while active video is loaded (#46)
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let segment = SponsorSegment(
            segmentUUID: "seg-active",
            videoId: "vid_new",
            category: .sponsor,
            actionType: .skip,
            startSec: 10.0,
            endSec: 40.0
        )

        var telemetryCount = 0
        var decisionCount = 0
        var endedCount = 0
        var readyCount = 0
        var errorCount = 0

        let view = YouTubeWebPlayerView(
            videoId: "vid_new",
            sponsorSegments: [segment],
            sessionStore: WebPlayerSessionStore(dataStore: .nonPersistent()),
            clock: clock,
            onTelemetry: { _ in telemetryCount += 1 },
            onSponsorDecision: { _ in decisionCount += 1 },
            onVideoEnded: { endedCount += 1 },
            onReady: { _ in readyCount += 1 },
            onError: { _ in errorCount += 1 }
        )
        let coordinator = view.makeCoordinator()
        coordinator.loadVideo(videoId: "vid_new", startSeconds: 0, segments: [segment])

        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(videoId: "vid_old", currentTimeSec: 15.0, durationSec: 300.0, isPlaying: true)))
        coordinator.handleBridgeEvent(.ended(videoId: "vid_old"))
        coordinator.handleBridgeEvent(.userScrub(timeSec: 15.0, videoId: "vid_old"))
        coordinator.handleBridgeEvent(.ready(videoId: "vid_old"))
        coordinator.handleBridgeEvent(.error(message: "Old video error", videoId: "vid_old"))

        #expect(telemetryCount == 0)
        #expect(decisionCount == 0)
        #expect(endedCount == 0)
        #expect(readyCount == 0)
        #expect(errorCount == 0)
        #expect(coordinator.skipController.skippedSegmentUUIDs.isEmpty)

        // Matching video events still deliver normally.
        coordinator.handleBridgeEvent(.ended(videoId: "vid_new"))
        #expect(endedCount == 1)
    }

    @Test("confirmPromptedSponsorSkip returns decision once without double-invoking onSponsorDecision")
    @MainActor
    func confirmPromptedSponsorSkipDoesNotDoubleFireCallback() throws {
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let promptSegment = SponsorSegment(
            segmentUUID: "seg-music-confirm",
            videoId: "vid_prompt",
            category: .musicOfftopic,
            actionType: .skip,
            startSec: 50.0,
            endSec: 90.0
        )

        let dispatcher = WebPlayerCommandDispatcher()
        var recordedDecisions: [SponsorBlockDecision] = []

        let view = YouTubeWebPlayerView(
            videoId: "vid_prompt",
            sponsorSegments: [promptSegment],
            dispatcher: dispatcher,
            sessionStore: WebPlayerSessionStore(dataStore: .nonPersistent()),
            clock: clock,
            onSponsorDecision: { decision in
                recordedDecisions.append(decision)
            }
        )
        let coordinator = view.makeCoordinator()
        dispatcher.attach(to: coordinator)

        // Entering prompted segment emits .promptSkip via onSponsorDecision once.
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_prompt",
            currentTimeSec: 55.0,
            durationSec: 300.0,
            isPlaying: true
        )))
        #expect(recordedDecisions == [.promptSkip(promptSegment)])

        // Caller pattern from TubeGuideApp / AppContainer:
        // if let decision = dispatcher.confirmPromptedSponsorSkip() { handleSponsorDecision(decision) }
        if let decision = dispatcher.confirmPromptedSponsorSkip() {
            recordedDecisions.append(decision)
        } else {
            Issue.record("Expected confirmPromptedSponsorSkip to return .seekTo decision")
        }

        // Must contain exactly ONE .seekTo decision (never duplicated by Coordinator calling onSponsorDecision).
        let seekDecisions = recordedDecisions.filter {
            if case .seekTo = $0 { return true }
            return false
        }
        #expect(seekDecisions.count == 1)
        if case .seekTo(let target, let event) = try #require(seekDecisions.first) {
            #expect(target == 90.0)
            #expect(event.segmentUUID == "seg-music-confirm")
        }
    }

    @Test("Scrubbing via WebPlayerCommand.seek registers manual grace lock so playback does not bounce out of sponsor segment")
    @MainActor
    func externalSeekRegistersManualScrubGraceLock() {
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let sponsor = SponsorSegment(
            segmentUUID: "seg-scrub-target",
            videoId: "vid_scrub",
            category: .sponsor,
            actionType: .skip,
            startSec: 40.0,
            endSec: 80.0
        )

        let dispatcher = WebPlayerCommandDispatcher()
        var skipDecisions: [SponsorBlockDecision] = []

        let view = YouTubeWebPlayerView(
            videoId: "vid_scrub",
            sponsorSegments: [sponsor],
            dispatcher: dispatcher,
            sessionStore: WebPlayerSessionStore(dataStore: .nonPersistent()),
            clock: clock,
            onSponsorDecision: { skipDecisions.append($0) }
        )
        let coordinator = view.makeCoordinator()
        dispatcher.attach(to: coordinator)

        // User scrubs via TubeGuide's SponsorBlockScrubBar straight into [40, 80].
        dispatcher.send(.seek(45.0))

        // Subsequent telemetry ticks inside the 10s manual grace lock must NOT immediately re-skip.
        clock.advance(by: 1)
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_scrub",
            currentTimeSec: 46.0,
            durationSec: 300.0,
            isPlaying: true
        )))
        clock.advance(by: 5)
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_scrub",
            currentTimeSec: 51.0,
            durationSec: 300.0,
            isPlaying: true
        )))
        #expect(skipDecisions.isEmpty)

        // Once the 10s manual grace window expires, auto-skip resumes normally.
        clock.advance(by: 5)
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_scrub",
            currentTimeSec: 56.0,
            durationSec: 300.0,
            isPlaying: true
        )))
        #expect(skipDecisions.count == 1)
    }

    @Test("Explicit user setMuted command clears TubeGuide mute ownership so exiting mute segment preserves user choice")
    @MainActor
    func userSetMutedOverridesSponsorBlockMuteOwnership() {
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let muteSeg = SponsorSegment(
            segmentUUID: "seg-mute-coord",
            videoId: "vid_mute",
            category: .sponsor,
            actionType: .mute,
            startSec: 30.0,
            endSec: 50.0
        )

        let dispatcher = WebPlayerCommandDispatcher()
        var decisions: [SponsorBlockDecision] = []

        let view = YouTubeWebPlayerView(
            videoId: "vid_mute",
            sponsorSegments: [muteSeg],
            dispatcher: dispatcher,
            sessionStore: WebPlayerSessionStore(dataStore: .nonPersistent()),
            clock: clock,
            onSponsorDecision: { decisions.append($0) }
        )
        let coordinator = view.makeCoordinator()
        dispatcher.attach(to: coordinator)

        // Enter mute segment while unmuted -> TubeGuide initiates mute.
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_mute",
            currentTimeSec: 32.0,
            durationSec: 300.0,
            isPlaying: true,
            isMuted: false
        )))
        #expect(decisions == [.setMuted(true, segment: muteSeg)])
        #expect(coordinator.skipController.didInitiateMute == true)

        // User explicitly invokes Mute command -> TubeGuide relinquishes mute ownership.
        dispatcher.send(.setMuted(true))
        #expect(coordinator.skipController.didInitiateMute == false)

        // Exiting mute segment must NOT emit .setMuted(false, segment: nil).
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_mute",
            currentTimeSec: 52.0,
            durationSec: 300.0,
            isPlaying: true,
            isMuted: true
        )))
        #expect(decisions.count == 1)
    }

    @Test("Mid-playback updateSponsorSegments skips immediately and explicit unmute clears sponsor mute cleanly")
    @MainActor
    func lateSponsorSegmentsAndExplicitUnmuteDuringMuteSegment() throws {
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let dispatcher = WebPlayerCommandDispatcher()
        var decisions: [SponsorBlockDecision] = []

        let view = YouTubeWebPlayerView(
            videoId: "vid_dynamic",
            sponsorSegments: [],
            dispatcher: dispatcher,
            sessionStore: WebPlayerSessionStore(dataStore: .nonPersistent()),
            clock: clock,
            onSponsorDecision: { decisions.append($0) }
        )
        let coordinator = view.makeCoordinator()
        dispatcher.attach(to: coordinator)

        // Video is already playing at 45s with no segments yet.
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_dynamic",
            currentTimeSec: 45.0,
            durationSec: 300.0,
            isPlaying: true,
            isMuted: false
        )))
        #expect(decisions.isEmpty)

        // Segments finish downloading while already inside [40, 80] -> immediate skip!
        let sponsor = SponsorSegment(
            segmentUUID: "seg-dynamic-skip",
            videoId: "vid_dynamic",
            category: .sponsor,
            actionType: .skip,
            startSec: 40.0,
            endSec: 80.0
        )
        let muteSeg = SponsorSegment(
            segmentUUID: "seg-dynamic-mute",
            videoId: "vid_dynamic",
            category: .selfpromo,
            actionType: .mute,
            startSec: 120.0,
            endSec: 140.0
        )
        coordinator.updateSponsorSegments([sponsor, muteSeg])
        guard case .seekTo(let target, _) = try #require(decisions.first) else {
            Issue.record("Expected immediate .seekTo when late segments arrive mid-segment")
            return
        }
        #expect(target == 80.0)

        // Later enter mute segment, then explicit setMuted(false) MUST emit .setMuted(false, segment: nil)
        // so native audio engine sponsor mute is never stranded.
        decisions.removeAll()
        coordinator.handleBridgeEvent(.telemetry(PlayerTelemetry(
            videoId: "vid_dynamic",
            currentTimeSec: 125.0,
            durationSec: 300.0,
            isPlaying: true,
            isMuted: false
        )))
        #expect(decisions == [.setMuted(true, segment: muteSeg)])
        #expect(coordinator.skipController.didInitiateMute == true)

        dispatcher.send(.setMuted(false))
        #expect(coordinator.skipController.didInitiateMute == false)
        #expect(decisions.last == .setMuted(false, segment: nil))
    }

    // MARK: - Google Sign-In & AirPlay Picker Configuration

    @Test("GoogleSignInSheetView targets Google YouTube ServiceLogin URL and AirPlayRoutePickerView configures dark broadcast tint")
    @MainActor
    func signInURLAndAirPlayStyling() {
        #expect(GoogleSignInSheetView.signInURL.absoluteString == "https://accounts.google.com/ServiceLogin?service=youtube")

        let pickerView = AirPlayRoutePickerView()
        let avPicker = AVRoutePickerView(frame: .zero)
        pickerView.applyBroadcastStyling(to: avPicker)

        #expect(avPicker.isRoutePickerButtonBordered == false)
        #expect(avPicker.appearance?.name == .darkAqua)
        #expect(avPicker.routePickerButtonColor(for: .normal) == AirPlayRoutePickerView.defaultNormalTint)
        #expect(avPicker.routePickerButtonColor(for: .active) == AirPlayRoutePickerView.defaultActiveTint)
    }

    @Test("WebPlayerSessionStore serializes and reconstructs allowlisted YouTube/Google cookies while rejecting third-party and expired cookies")
    func syncedCookieSerializeAndReconstructRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_766_200_000)
        let validYouTube = try #require(HTTPCookie(properties: [
            .name: "LOGIN_INFO",
            .value: "abc123",
            .domain: ".youtube.com",
            .path: "/",
            .secure: "TRUE",
            HTTPCookiePropertyKey("HttpOnly"): "TRUE",
            .expires: now.addingTimeInterval(3600)
        ]))
        let validGoogle = try #require(HTTPCookie(properties: [
            .name: "SID",
            .value: "sid_google",
            .domain: ".google.com",
            .path: "/",
            .secure: "TRUE",
            .expires: now.addingTimeInterval(3600)
        ]))
        let expiredCookie = try #require(HTTPCookie(properties: [
            .name: "OLD",
            .value: "stale",
            .domain: ".youtube.com",
            .path: "/",
            .expires: now.addingTimeInterval(-60)
        ]))
        let thirdPartyCookie = try #require(HTTPCookie(properties: [
            .name: "AD",
            .value: "tracker",
            .domain: ".doubleclick.net",
            .path: "/",
            .expires: now.addingTimeInterval(3600)
        ]))

        let serialized = WebPlayerSessionStore.serializeYouTubeSessionCookies(
            [validYouTube, validGoogle, expiredCookie, thirdPartyCookie],
            now: now
        )
        // Strictly `.youtube.com` cookies are synced; `.google.com`, expired, and third-party cookies are rejected.
        #expect(serialized.count == 1)
        #expect(Set(serialized.map(\.name)) == ["LOGIN_INFO"])

        let reconstructed = serialized.compactMap { WebPlayerSessionStore.makeHTTPCookie(from: $0, now: now) }
        #expect(reconstructed.count == 1)
        let loginCookie = try #require(reconstructed.first { $0.name == "LOGIN_INFO" })
        #expect(loginCookie.isSecure == true)
        #expect(loginCookie.isHTTPOnly == true)
        #expect(loginCookie.domain == ".youtube.com")

        // Reject untrusted and `.google.com` domains on import directly
        let untrusted = SyncedHTTPCookie(name: "SID", value: "evil", domain: ".attacker.example", expiresAt: now.timeIntervalSince1970 + 3600)
        #expect(WebPlayerSessionStore.makeHTTPCookie(from: untrusted, now: now) == nil)
        let googleDomain = SyncedHTTPCookie(name: "SID", value: "g", domain: ".google.com", expiresAt: now.timeIntervalSince1970 + 3600)
        #expect(WebPlayerSessionStore.makeHTTPCookie(from: googleDomain, now: now) == nil)
    }
}
