import AppKit
import SwiftUI
import TubeGuideAudioDSP
import TubeGuideDomain
import WebKit

/// Weak proxy registered with `WKUserContentController` to prevent a retain cycle between
/// `WKWebView` -> `WKUserContentController` -> `Coordinator`.
@MainActor
public final class WeakScriptMessageHandlerProxy: NSObject, WKScriptMessageHandler {
    public weak var delegate: (any WKScriptMessageHandler)?

    public init(delegate: (any WKScriptMessageHandler)?) {
        self.delegate = delegate
        super.init()
    }

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// Optional imperative command bridge allowing keyboard shortcuts and HUD buttons to drive
/// a mounted `YouTubeWebPlayerView` directly without forcing SwiftUI view invalidation.
@MainActor
public final class WebPlayerCommandDispatcher {
    fileprivate weak var coordinator: YouTubeWebPlayerView.Coordinator?
    private var pendingCommands: [WebPlayerCommand] = []

    public init() {}

    public func send(_ command: WebPlayerCommand) {
        if let coordinator {
            coordinator.execute(command)
        } else {
            // Do not queue stale state-mirroring or transient commands while unmounted;
            // Coordinator initializes and replays fresh props automatically on mount / `.ready`.
            switch command {
            case .loadVideo, .setChannelSubscribed, .setVideoRating:
                pendingCommands.append(command)
            default:
                break
            }
        }
    }

    @discardableResult
    public func confirmPromptedSponsorSkip() -> SponsorBlockDecision? {
        coordinator?.confirmPromptedSponsorSkip()
    }

    @discardableResult
    public func undoLastSponsorSkip() -> Double? {
        coordinator?.undoLastSponsorSkip()
    }

    internal func attach(to coordinator: YouTubeWebPlayerView.Coordinator) {
        self.coordinator = coordinator
        guard !pendingCommands.isEmpty else { return }
        let queued = pendingCommands
        pendingCommands.removeAll()
        for command in queued {
            coordinator.execute(command)
        }
    }

    internal func detach(from coordinator: YouTubeWebPlayerView.Coordinator) {
        if self.coordinator === coordinator {
            self.coordinator = nil
            self.pendingCommands.removeAll()
        }
    }
}

/// Chrome-stripped, YouTube Premium-authenticated macOS `WKWebView` player with injected
/// Web Audio DSP loudness normalization, 4 Hz telemetry bridge, SponsorBlock control, and AirPlay 2.
public struct YouTubeWebPlayerView: NSViewRepresentable {
    public let videoId: String
    public let startSeconds: Double
    public let playbackRequestId: UUID?
    public let jumpToLiveEdgeIfLive: Bool
    public let quality: VideoQualityPreference
    public let audioMode: AudioNormalizationMode
    public let useNativeCoreAudioDSP: Bool
    public let isNativeAudioEngineActive: Bool
    public let volume: Double
    public let isMuted: Bool
    public let sponsorSegments: [SponsorSegment]
    public let curationSettings: CurationSettings
    public let command: WebPlayerCommandRequest?
    public let dispatcher: WebPlayerCommandDispatcher?
    public let sessionStore: WebPlayerSessionStore
    public let audioDSPProvider: any AudioDSPProviding
    public let clock: any ClockProviding
    public let onTelemetry: (@MainActor (PlayerTelemetry) -> Void)?
    public let onSponsorDecision: (@MainActor (SponsorBlockDecision) -> Void)?
    public let onVideoEnded: (@MainActor () -> Void)?
    public let onReady: (@MainActor (String) -> Void)?
    public let onError: (@MainActor (String) -> Void)?
    public let onSubscriptionResult: (@MainActor (String, Bool, Bool, String) -> Void)?
    public let onRatingResult: (@MainActor (String, VideoRating, Bool, String) -> Void)?

    public init(
        videoId: String,
        startSeconds: Double = 0,
        playbackRequestId: UUID? = nil,
        jumpToLiveEdgeIfLive: Bool = true,
        quality: VideoQualityPreference = .hd1080Premium,
        audioMode: AudioNormalizationMode = .standardBroadcast,
        useNativeCoreAudioDSP: Bool = true,
        isNativeAudioEngineActive: Bool = false,
        volume: Double = 1.0,
        isMuted: Bool = false,
        sponsorSegments: [SponsorSegment] = [],
        curationSettings: CurationSettings = CurationSettings(),
        command: WebPlayerCommandRequest? = nil,
        dispatcher: WebPlayerCommandDispatcher? = nil,
        sessionStore: WebPlayerSessionStore = .shared,
        audioDSPProvider: any AudioDSPProviding = WebAudioDSPProvider(),
        clock: any ClockProviding = SystemClock(),
        onTelemetry: (@MainActor (PlayerTelemetry) -> Void)? = nil,
        onSponsorDecision: (@MainActor (SponsorBlockDecision) -> Void)? = nil,
        onVideoEnded: (@MainActor () -> Void)? = nil,
        onReady: (@MainActor (String) -> Void)? = nil,
        onError: (@MainActor (String) -> Void)? = nil,
        onSubscriptionResult: (@MainActor (String, Bool, Bool, String) -> Void)? = nil,
        onRatingResult: (@MainActor (String, VideoRating, Bool, String) -> Void)? = nil
    ) {
        self.videoId = videoId
        self.startSeconds = startSeconds
        self.playbackRequestId = playbackRequestId
        self.jumpToLiveEdgeIfLive = jumpToLiveEdgeIfLive
        self.quality = quality
        self.audioMode = audioMode
        self.useNativeCoreAudioDSP = useNativeCoreAudioDSP
        self.isNativeAudioEngineActive = isNativeAudioEngineActive
        self.volume = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
        self.isMuted = isMuted
        self.sponsorSegments = sponsorSegments
        self.curationSettings = curationSettings
        self.command = command
        self.dispatcher = dispatcher
        self.sessionStore = sessionStore
        self.audioDSPProvider = audioDSPProvider
        self.clock = clock
        self.onTelemetry = onTelemetry
        self.onSponsorDecision = onSponsorDecision
        self.onVideoEnded = onVideoEnded
        self.onReady = onReady
        self.onError = onError
        self.onSubscriptionResult = onSubscriptionResult
        self.onRatingResult = onRatingResult
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> WKWebView {
        let configuration = Self.makeWebViewConfiguration(
            sessionStore: sessionStore,
            quality: quality,
            audioMode: useNativeCoreAudioDSP ? .off : audioMode,
            audioDSPProvider: audioDSPProvider,
            messageHandler: WeakScriptMessageHandlerProxy(delegate: context.coordinator)
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.underPageBackgroundColor = .black
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.black.cgColor

        context.coordinator.attach(webView: webView, parent: self)
        dispatcher?.attach(to: context.coordinator)

        if !videoId.isEmpty {
            context.coordinator.loadVideo(videoId: videoId, startSeconds: startSeconds, segments: sponsorSegments)
        }
        if let command {
            context.coordinator.handleCommandRequest(command)
        }

        return webView
    }

    public func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.update(parent: self)
    }

    public static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.restoreTemporaryMuteIfNeeded(on: nsView)
        nsView.evaluateJavaScript(
            "if (window.__tubeguideBridgeTimer) { clearInterval(window.__tubeguideBridgeTimer); window.__tubeguideBridgeTimer = null; }",
            completionHandler: nil
        )
        nsView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebPlayerScripts.bridgeHandlerName
        )
        nsView.configuration.userContentController.removeAllUserScripts()
        nsView.navigationDelegate = nil
        nsView.stopLoading()
        nsView.loadHTMLString("", baseURL: nil)
        coordinator.detach()
    }

    /// Builds a configured `WKWebViewConfiguration` with the persistent data store, AirPlay 2,
    /// autoplay permission, all 4 injected user scripts, and the weak bridge message handler.
    public static func makeWebViewConfiguration(
        sessionStore: WebPlayerSessionStore = .shared,
        quality: VideoQualityPreference = .hd1080Premium,
        audioMode: AudioNormalizationMode = .off,
        audioDSPProvider: any AudioDSPProviding = WebAudioDSPProvider(),
        messageHandler: any WKScriptMessageHandler
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = sessionStore.dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let controller = configuration.userContentController

        // 1. Chrome Stripper CSS (atDocumentStart)
        controller.addUserScript(
            WKUserScript(
                source: WebPlayerScripts.makeChromeStripperScript(),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )

        // 2. Web Audio 3-Stage Loudness Normalization DSP (atDocumentEnd)
        controller.addUserScript(
            WKUserScript(
                source: audioDSPProvider.makeInjectionJavaScript(mode: audioMode),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )

        // 3. 4 Hz Telemetry & Bidirectional Control Bridge (atDocumentEnd)
        controller.addUserScript(
            WKUserScript(
                source: WebPlayerScripts.makeTelemetryAndControlBridgeScript(),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )

        // 4. Quality & 1080p Premium Enhanced Bitrate Enforcement (atDocumentEnd)
        controller.addUserScript(
            WKUserScript(
                source: WebPlayerScripts.makeQualityEnforcementScript(quality: quality),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )

        controller.add(messageHandler, name: WebPlayerScripts.bridgeHandlerName)
        return configuration
    }

    // MARK: - Coordinator

    @MainActor
    public final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        public private(set) weak var webView: WKWebView?
        public var skipController: SponsorBlockSkipController

        private var parent: YouTubeWebPlayerView
        private var loadedVideoId: String = ""
        private var lastHandledPlaybackRequestID: UUID?
        private var lastAppliedQuality: VideoQualityPreference
        private var lastAppliedAudioMode: AudioNormalizationMode
        private var lastAppliedNativeAudioActive: Bool
        private var lastAppliedVolume: Double
        private var lastAppliedMuted: Bool
        private var lastHandledCommandID: UUID?
        private var didAttemptLiveEdgeJump: Bool = false
        private var didReloadAfterProcessTerminationForCurrentVideo: Bool = false

        /// Returns `true` when `host` is a YouTube origin (`youtube.com` or `youtube-nocookie.com`).
        public nonisolated static func isAllowedYouTubeHost(_ host: String) -> Bool {
            let normalized = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, !normalized.hasPrefix(".") else { return false }
            return normalized == "youtube.com"
                || normalized.hasSuffix(".youtube.com")
                || normalized == "youtube-nocookie.com"
                || normalized.hasSuffix(".youtube-nocookie.com")
        }

        /// Validates that a `WKScriptMessage` originates from the HTTPS main frame of a YouTube host.
        public nonisolated static func isTrustedBridgeFrame(
            isMainFrame: Bool,
            scheme: String,
            host: String
        ) -> Bool {
            guard isMainFrame else { return false }
            guard scheme.lowercased() == "https" else { return false }
            return isAllowedYouTubeHost(host)
        }

        /// Validates main-frame navigations allowed in the embedded player WebView.
        public nonisolated static func isAllowedMainFrameNavigationURL(_ url: URL) -> Bool {
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "about" {
                return url.absoluteString.lowercased() == "about:blank"
            }
            guard scheme == "https", let host = url.host else {
                return false
            }
            if isAllowedYouTubeHost(host) {
                return true
            }
            let normalizedHost = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            return normalizedHost == "accounts.google.com"
        }

        public init(parent: YouTubeWebPlayerView) {
            self.parent = parent
            self.lastHandledPlaybackRequestID = parent.playbackRequestId
            self.lastAppliedQuality = parent.quality
            self.lastAppliedAudioMode = parent.audioMode
            self.lastAppliedNativeAudioActive = parent.isNativeAudioEngineActive
            self.lastAppliedVolume = parent.volume
            self.lastAppliedMuted = parent.isMuted
            self.skipController = SponsorBlockSkipController(
                videoId: parent.videoId,
                segments: parent.sponsorSegments,
                settings: parent.curationSettings
            )
            super.init()
        }

        fileprivate func attach(webView: WKWebView, parent: YouTubeWebPlayerView) {
            self.webView = webView
            self.parent = parent
        }

        fileprivate func detach() {
            parent.dispatcher?.detach(from: self)
            webView = nil
        }

        fileprivate func update(parent: YouTubeWebPlayerView) {
            let previousDispatcher = self.parent.dispatcher
            self.parent = parent

            if previousDispatcher !== parent.dispatcher {
                previousDispatcher?.detach(from: self)
                parent.dispatcher?.attach(to: self)
            }

            skipController.settings = parent.curationSettings

            let requestChanged = parent.playbackRequestId != nil && parent.playbackRequestId != lastHandledPlaybackRequestID
            if (parent.videoId != loadedVideoId || requestChanged) && !parent.videoId.isEmpty {
                lastHandledPlaybackRequestID = parent.playbackRequestId
                loadVideo(
                    videoId: parent.videoId,
                    startSeconds: parent.startSeconds,
                    segments: parent.sponsorSegments
                )
            } else if skipController.segments != parent.sponsorSegments {
                skipController.updateSegments(parent.sponsorSegments)
            }

            if parent.quality != lastAppliedQuality {
                lastAppliedQuality = parent.quality
                execute(.setQuality(parent.quality))
            }

            if parent.audioMode != lastAppliedAudioMode {
                lastAppliedAudioMode = parent.audioMode
                execute(.setAudioMode(parent.audioMode))
            }

            if parent.isNativeAudioEngineActive != lastAppliedNativeAudioActive {
                lastAppliedNativeAudioActive = parent.isNativeAudioEngineActive
                execute(.setNativeAudioEngineActive(parent.isNativeAudioEngineActive))
            }

            if abs(parent.volume - lastAppliedVolume) > 0.0001 {
                lastAppliedVolume = parent.volume
                execute(.setVolume(parent.volume))
            }

            if parent.isMuted != lastAppliedMuted {
                lastAppliedMuted = parent.isMuted
                execute(.setMuted(parent.isMuted))
            }

            if let request = parent.command {
                handleCommandRequest(request)
            }
        }

        public func handleCommandRequest(_ request: WebPlayerCommandRequest) {
            guard request.id != lastHandledCommandID else { return }
            lastHandledCommandID = request.id
            execute(request.command)
        }

        public func loadVideo(
            videoId: String,
            startSeconds: Double,
            segments: [SponsorSegment]? = nil
        ) {
            guard let url = WebPlayerScripts.makeWatchURL(videoId: videoId, startSeconds: startSeconds) else {
                return
            }
            if let webView {
                restoreTemporaryMuteIfNeeded(on: webView)
            }
            loadedVideoId = videoId
            didAttemptLiveEdgeJump = false
            didReloadAfterProcessTerminationForCurrentVideo = false
            skipController.reset(for: videoId, segments: segments ?? parent.sponsorSegments)
            webView?.load(URLRequest(url: url))
        }

        public func execute(_ command: WebPlayerCommand) {
            switch command {
            case .loadVideo(let videoId, let startSeconds):
                loadVideo(videoId: videoId, startSeconds: startSeconds, segments: parent.sponsorSegments)
            case .seek(let seconds):
                let now = parent.clock.nowDate.timeIntervalSince1970
                didAttemptLiveEdgeJump = true
                skipController.recordManualScrub(to: seconds, now: now)
                performProgrammaticSeek(to: seconds)
            case .restartFromBeginning:
                didAttemptLiveEdgeJump = true
                performProgrammaticSeek(to: 0)
            case .setMuted(let muted):
                lastAppliedMuted = muted
                skipController.recordManualMute(isMuted: muted)
                if let script = WebPlayerScripts.makeCommandJavaScript(
                    for: command,
                    audioDSPProvider: parent.audioDSPProvider
                ) {
                    evaluateJavaScript(script)
                }
            case .setVolume(let volume):
                let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
                lastAppliedVolume = clamped
                if let script = WebPlayerScripts.makeCommandJavaScript(
                    for: .setVolume(clamped),
                    audioDSPProvider: parent.audioDSPProvider
                ) {
                    evaluateJavaScript(script)
                }
            case .setQuality(let quality):
                lastAppliedQuality = quality
                if let script = WebPlayerScripts.makeCommandJavaScript(
                    for: command,
                    audioDSPProvider: parent.audioDSPProvider
                ) {
                    evaluateJavaScript(script)
                }
            case .setAudioMode(let mode):
                lastAppliedAudioMode = mode
                if !parent.useNativeCoreAudioDSP,
                   let script = WebPlayerScripts.makeCommandJavaScript(
                       for: command,
                       audioDSPProvider: parent.audioDSPProvider
                   ) {
                    evaluateJavaScript(script)
                }
            case .setNativeAudioEngineActive(let active):
                lastAppliedNativeAudioActive = active
                if let script = WebPlayerScripts.makeCommandJavaScript(
                    for: command,
                    audioDSPProvider: parent.audioDSPProvider
                ) {
                    evaluateJavaScript(script)
                }
            default:
                if let script = WebPlayerScripts.makeCommandJavaScript(
                    for: command,
                    audioDSPProvider: parent.audioDSPProvider
                ) {
                    evaluateJavaScript(script)
                }
            }
        }

        /// Confirms the active prompted SponsorBlock skip, performs the seek, and returns the
        /// resulting decision without double-invoking `onSponsorDecision` (callers handle the return value).
        @discardableResult
        public func confirmPromptedSponsorSkip() -> SponsorBlockDecision? {
            let now = parent.clock.nowDate.timeIntervalSince1970
            guard let decision = skipController.confirmPromptedSkip(now: now) else {
                return nil
            }
            applySponsorDecision(decision)
            return decision
        }

        @discardableResult
        public func undoLastSponsorSkip() -> Double? {
            let now = parent.clock.nowDate.timeIntervalSince1970
            guard let startSec = skipController.undoLastSkip(now: now) else {
                return nil
            }
            performProgrammaticSeek(to: startSec)
            return startSec
        }

        // MARK: - WKScriptMessageHandler

        public func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == WebPlayerScripts.bridgeHandlerName,
                  Self.isTrustedBridgeFrame(
                      isMainFrame: message.frameInfo.isMainFrame,
                      scheme: message.frameInfo.securityOrigin.`protocol`,
                      host: message.frameInfo.securityOrigin.host
                  ),
                  let event = WebPlayerScripts.parseBridgeMessage(message.body)
            else {
                return
            }
            handleBridgeEvent(event)
        }

        public func handleBridgeEvent(_ event: WebPlayerBridgeEvent) {
            let now = parent.clock.nowDate.timeIntervalSince1970
            switch event {
            case .telemetry(let telemetry):
                guard matchesCurrentVideo(telemetry.videoId) else { return }
                parent.onTelemetry?(telemetry)
                if parent.jumpToLiveEdgeIfLive && !didAttemptLiveEdgeJump && telemetry.durationSec > 0 {
                    didAttemptLiveEdgeJump = true
                    execute(.jumpToLiveEdge)
                }
                let decisions = skipController.evaluate(telemetry: telemetry, now: now)
                for decision in decisions {
                    applySponsorDecision(decision)
                    parent.onSponsorDecision?(decision)
                }

            case .userScrub(let timeSec, let videoId):
                guard matchesCurrentVideo(videoId) else { return }
                didAttemptLiveEdgeJump = true
                skipController.recordManualScrub(to: timeSec, now: now)

            case .ended(let videoId):
                guard matchesCurrentVideo(videoId) else { return }
                parent.onVideoEnded?()

            case .ready(let videoId):
                guard matchesCurrentVideo(videoId) else { return }
                didReloadAfterProcessTerminationForCurrentVideo = false
                execute(.setQuality(lastAppliedQuality))
                execute(.setAudioMode(lastAppliedAudioMode))
                execute(.setVolume(lastAppliedVolume))
                execute(.setNativeAudioEngineActive(lastAppliedNativeAudioActive))
                if !skipController.didInitiateMute {
                    execute(.setMuted(lastAppliedMuted))
                }
                if parent.jumpToLiveEdgeIfLive && !didAttemptLiveEdgeJump {
                    didAttemptLiveEdgeJump = true
                    execute(.jumpToLiveEdge)
                }
                parent.onReady?(videoId)

            case .error(let message, let videoId):
                guard matchesCurrentVideo(videoId) else { return }
                parent.onError?(message)

            case .subscriptionResult(let channelId, let subscribed, let ok, let message):
                parent.onSubscriptionResult?(channelId, subscribed, ok, message)

            case .ratingResult(let videoId, let rating, let ok, let message):
                parent.onRatingResult?(videoId, rating, ok, message)
            }
        }

        // MARK: - WKNavigationDelegate

        public func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let targetFrame = navigationAction.targetFrame else {
                decisionHandler(.cancel)
                return
            }
            guard targetFrame.isMainFrame else {
                decisionHandler(.allow)
                return
            }
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(Self.isAllowedMainFrameNavigationURL(url) ? .allow : .cancel)
        }

        public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            guard nsError.code != NSURLErrorCancelled else { return }
            parent.onError?(error.localizedDescription)
        }

        public func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            let nsError = error as NSError
            guard nsError.code != NSURLErrorCancelled else { return }
            parent.onError?(error.localizedDescription)
        }

        public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.onError?("Web player process terminated unexpectedly.")
            guard !loadedVideoId.isEmpty, !didReloadAfterProcessTerminationForCurrentVideo else {
                return
            }
            didReloadAfterProcessTerminationForCurrentVideo = true
            let resumeSeconds = max(parent.startSeconds, skipController.lastObservedTimeSec ?? 0)
            if let url = WebPlayerScripts.makeWatchURL(videoId: loadedVideoId, startSeconds: resumeSeconds) {
                webView.load(URLRequest(url: url))
            }
        }

        // MARK: - Private Helpers

        private var expectedVideoId: String {
            !loadedVideoId.isEmpty ? loadedVideoId : parent.videoId
        }

        private func matchesCurrentVideo(_ incomingVideoId: String) -> Bool {
            let expected = expectedVideoId
            guard !expected.isEmpty, !incomingVideoId.isEmpty else { return true }
            return incomingVideoId == expected
        }

        private func performProgrammaticSeek(to seconds: Double) {
            if let script = WebPlayerScripts.makeCommandJavaScript(
                for: .seek(seconds),
                audioDSPProvider: parent.audioDSPProvider
            ) {
                evaluateJavaScript(script)
            }
        }

        private func performTemporarySponsorMute(_ muted: Bool, on targetWebView: WKWebView? = nil) {
            if !muted && lastAppliedMuted { return }
            let script = WebPlayerScripts.makeTemporaryMuteJavaScript(muted: muted)
            (targetWebView ?? webView)?.evaluateJavaScript(script, completionHandler: nil)
        }

        fileprivate func restoreTemporaryMuteIfNeeded(on targetWebView: WKWebView) {
            guard skipController.didInitiateMute else { return }
            performTemporarySponsorMute(false, on: targetWebView)
        }

        private func applySponsorDecision(_ decision: SponsorBlockDecision) {
            switch decision {
            case .seekTo(let seconds, _):
                performProgrammaticSeek(to: seconds)
            case .setMuted(let muted, _):
                performTemporarySponsorMute(muted)
            case .promptSkip, .clearPrompt, .confirmUnplayable:
                break
            }
        }

        private func evaluateJavaScript(_ script: String) {
            webView?.evaluateJavaScript(script, completionHandler: nil)
        }
    }
}
