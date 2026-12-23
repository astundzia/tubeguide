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
            case .loadVideo:
                pendingCommands.removeAll { if case .loadVideo = $0 { return true }; return false }
                pendingCommands.append(command)
            case .setChannelSubscribed(let cid, _):
                pendingCommands.removeAll {
                    if case .setChannelSubscribed(let existing, _) = $0 { return existing == cid }
                    return false
                }
                if pendingCommands.count >= 32 { pendingCommands.removeFirst() }
                pendingCommands.append(command)
            case .setVideoRating(let vid, _):
                pendingCommands.removeAll {
                    if case .setVideoRating(let existing, _) = $0 { return existing == vid }
                    return false
                }
                if pendingCommands.count >= 32 { pendingCommands.removeFirst() }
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

    /// Restores `<video>.volume` and clears `nativeAudioEngineActive` in the mounted `WKWebView`,
    /// invoking `completion` once JS evaluation settles (or immediately if no WebView is mounted).
    public func restoreWebVolumeAndDisableNativeAudio(
        volume: Double,
        isMuted: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        if let coordinator {
            coordinator.restoreWebVolumeAndDisableNativeAudio(
                volume: volume,
                isMuted: isMuted,
                completion: completion
            )
        } else {
            completion()
        }
    }

    internal var hasPendingLoadVideoCommand: Bool {
        pendingCommands.contains {
            if case .loadVideo = $0 { return true }
            return false
        }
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
        if self.coordinator == nil || self.coordinator === coordinator {
            self.coordinator = nil
            self.pendingCommands.removeAll()
        }
    }
}

/// Owns a single long-lived `WKWebView` + `Coordinator` across SwiftUI structural transitions
/// (such as toggling between Split-Deck and macOS Full Screen) so video playback never reloads,
/// resets position, drops audio, or loses SponsorBlock skip history.
@MainActor
public final class PersistentWebPlayerHost {
    public private(set) var webView: WKWebView?
    public private(set) var coordinator: YouTubeWebPlayerView.Coordinator?

    public init() {}

    fileprivate func ensureAttached(for view: YouTubeWebPlayerView, into container: NSView) {
        let activeWebView: WKWebView
        let activeCoordinator: YouTubeWebPlayerView.Coordinator

        if let existingWebView = self.webView, let existingCoordinator = self.coordinator {
            activeWebView = existingWebView
            activeCoordinator = existingCoordinator
            activeCoordinator.update(parent: view)
        } else {
            let newCoordinator = YouTubeWebPlayerView.Coordinator(parent: view)
            let configuration = YouTubeWebPlayerView.makeWebViewConfiguration(
                sessionStore: view.sessionStore,
                quality: view.quality,
                audioMode: view.useNativeCoreAudioDSP ? .off : view.audioMode,
                audioDSPProvider: view.audioDSPProvider,
                messageHandler: WeakScriptMessageHandlerProxy(delegate: newCoordinator)
            )
            let newWebView = WKWebView(frame: container.bounds, configuration: configuration)
            newWebView.navigationDelegate = newCoordinator
            newWebView.allowsBackForwardNavigationGestures = false
            newWebView.underPageBackgroundColor = .black
            newWebView.wantsLayer = true
            newWebView.layer?.backgroundColor = NSColor.black.cgColor
            newWebView.autoresizingMask = [.width, .height]

            newCoordinator.attach(webView: newWebView, parent: view)
            let hasQueuedLoad = view.dispatcher?.hasPendingLoadVideoCommand ?? false
            if !hasQueuedLoad, !view.videoId.isEmpty {
                newCoordinator.loadVideo(
                    videoId: view.videoId,
                    startSeconds: view.startSeconds,
                    segments: view.sponsorSegments
                )
            }
            view.dispatcher?.attach(to: newCoordinator)
            if let command = view.command {
                newCoordinator.handleCommandRequest(command)
            }

            self.webView = newWebView
            self.coordinator = newCoordinator
            activeWebView = newWebView
            activeCoordinator = newCoordinator
        }

        if activeWebView.superview !== container {
            activeWebView.removeFromSuperview()
            activeWebView.frame = container.bounds
            activeWebView.autoresizingMask = [.width, .height]
            container.addSubview(activeWebView)
        } else if activeWebView.frame != container.bounds {
            activeWebView.frame = container.bounds
        }

        _ = activeCoordinator
    }

    fileprivate func detachFromContainerIfCurrent(_ container: NSView) {
        guard let webView, webView.superview === container else { return }
        webView.removeFromSuperview()
    }

    /// Destroys the underlying `WKWebView` completely (called on untune, tab exit, or app shutdown).
    public func teardown() {
        guard let webView else { return }
        let coord = coordinator
        self.webView = nil
        self.coordinator = nil
        YouTubeWebPlayerView.teardownWebView(webView, coordinator: coord)
        webView.removeFromSuperview()
    }
}

/// Lightweight container `NSView` that either hosts a shared `PersistentWebPlayerHost` `WKWebView`
/// or directly owns a standalone `WKWebView` (for previews/tests without a host).
public final class WebPlayerContainerNSView: NSView {
    fileprivate var ownedWebView: WKWebView?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layout() {
        super.layout()
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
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
    public let persistentHost: PersistentWebPlayerHost?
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
    public let onRelatedVideos: (@MainActor (String, [RelatedVideoStub]) -> Void)?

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
        persistentHost: PersistentWebPlayerHost? = nil,
        sessionStore: WebPlayerSessionStore = .shared,
        audioDSPProvider: any AudioDSPProviding = WebAudioDSPProvider(),
        clock: any ClockProviding = SystemClock(),
        onTelemetry: (@MainActor (PlayerTelemetry) -> Void)? = nil,
        onSponsorDecision: (@MainActor (SponsorBlockDecision) -> Void)? = nil,
        onVideoEnded: (@MainActor () -> Void)? = nil,
        onReady: (@MainActor (String) -> Void)? = nil,
        onError: (@MainActor (String) -> Void)? = nil,
        onSubscriptionResult: (@MainActor (String, Bool, Bool, String) -> Void)? = nil,
        onRatingResult: (@MainActor (String, VideoRating, Bool, String) -> Void)? = nil,
        onRelatedVideos: (@MainActor (String, [RelatedVideoStub]) -> Void)? = nil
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
        self.persistentHost = persistentHost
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
        self.onRelatedVideos = onRelatedVideos
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> WebPlayerContainerNSView {
        let container = WebPlayerContainerNSView(frame: .zero)
        if let persistentHost {
            persistentHost.ensureAttached(for: self, into: container)
            return container
        }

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
        webView.autoresizingMask = [.width, .height]

        container.ownedWebView = webView
        container.addSubview(webView)

        context.coordinator.attach(webView: webView, parent: self)
        let hasQueuedLoad = dispatcher?.hasPendingLoadVideoCommand ?? false
        if !hasQueuedLoad, !videoId.isEmpty {
            context.coordinator.loadVideo(videoId: videoId, startSeconds: startSeconds, segments: sponsorSegments)
        }
        dispatcher?.attach(to: context.coordinator)
        if let command {
            context.coordinator.handleCommandRequest(command)
        }

        return container
    }

    public func updateNSView(_ nsView: WebPlayerContainerNSView, context: Context) {
        if let persistentHost {
            persistentHost.ensureAttached(for: self, into: nsView)
        } else {
            context.coordinator.update(parent: self)
        }
    }

    public static func dismantleNSView(_ nsView: WebPlayerContainerNSView, coordinator: Coordinator) {
        if let ownedWebView = nsView.ownedWebView {
            Self.teardownWebView(ownedWebView, coordinator: coordinator)
            ownedWebView.removeFromSuperview()
            nsView.ownedWebView = nil
        } else {
            coordinator.parent.persistentHost?.detachFromContainerIfCurrent(nsView)
        }
    }

    fileprivate static func teardownWebView(_ webView: WKWebView, coordinator: Coordinator?) {
        coordinator?.restoreTemporaryMuteIfNeeded(on: webView)
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.evaluateJavaScript("window.__tubeguideTeardown?.();", completionHandler: nil)
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: WebPlayerScripts.bridgeHandlerName
        )
        webView.configuration.userContentController.removeAllUserScripts()
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        coordinator?.detach()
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

        fileprivate var parent: YouTubeWebPlayerView
        private var loadedVideoId: String = ""
        private var lastHandledPlaybackRequestID: UUID?
        private var lastAppliedQuality: VideoQualityPreference
        private var lastAppliedAudioMode: AudioNormalizationMode
        private var lastAppliedNativeAudioActive: Bool
        private var lastAppliedVolume: Double
        private var lastAppliedMuted: Bool
        private var lastHandledCommandID: UUID?
        private var didAttemptLiveEdgeJump: Bool = false
        private var isPageReady: Bool = false
        private var queuedReadyCommands: [WebPlayerCommand] = []
        private var decisionGeneration: UInt64 = 0
        private var processTerminationTimestamps: [TimeInterval] = []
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
            self.skipController.recordManualMute(isMuted: parent.isMuted)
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
            let previousUseNative = self.parent.useNativeCoreAudioDSP
            self.parent = parent

            if previousDispatcher !== parent.dispatcher {
                previousDispatcher?.detach(from: self)
                parent.dispatcher?.attach(to: self)
            }

            let previousSettings = skipController.settings
            skipController.settings = parent.curationSettings
            let settingsChanged = previousSettings != parent.curationSettings

            var needsUserScriptRefresh = (previousUseNative != parent.useNativeCoreAudioDSP)
            if parent.quality != lastAppliedQuality {
                lastAppliedQuality = parent.quality
                needsUserScriptRefresh = true
                execute(.setQuality(parent.quality))
            }

            if parent.audioMode != lastAppliedAudioMode {
                lastAppliedAudioMode = parent.audioMode
                needsUserScriptRefresh = true
                execute(.setAudioMode(parent.audioMode))
            }

            if needsUserScriptRefresh {
                refreshInjectedUserScripts()
            }

            let requestChanged = parent.playbackRequestId != nil && parent.playbackRequestId != lastHandledPlaybackRequestID
            if (parent.videoId != loadedVideoId || requestChanged) && !parent.videoId.isEmpty {
                lastHandledPlaybackRequestID = parent.playbackRequestId
                loadVideo(
                    videoId: parent.videoId,
                    startSeconds: parent.startSeconds,
                    segments: parent.sponsorSegments
                )
            } else if skipController.segments != parent.sponsorSegments {
                updateSponsorSegments(parent.sponsorSegments, deferDecisionCallbacks: true)
            } else if settingsChanged {
                reevaluateSponsorDecisions(deferDecisionCallbacks: true)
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
            let hadSponsorMute = skipController.didInitiateMute
            decisionGeneration &+= 1
            loadedVideoId = videoId
            isPageReady = false
            didAttemptLiveEdgeJump = false
            didReloadAfterProcessTerminationForCurrentVideo = false
            processTerminationTimestamps.removeAll()
            skipController.reset(for: videoId, segments: segments ?? parent.sponsorSegments, expectedStartSeconds: startSeconds)
            if hadSponsorMute {
                let gen = decisionGeneration
                Task { @MainActor [weak self] in
                    guard let self, self.decisionGeneration == gen else { return }
                    self.parent.onSponsorDecision?(.setMuted(false, segment: nil))
                }
            }
            webView?.load(URLRequest(url: url))
        }

        private func refreshInjectedUserScripts() {
            guard let controller = webView?.configuration.userContentController else { return }
            let effectiveAudioMode: AudioNormalizationMode = parent.useNativeCoreAudioDSP ? .off : lastAppliedAudioMode
            controller.removeAllUserScripts()
            controller.addUserScript(
                WKUserScript(
                    source: WebPlayerScripts.makeChromeStripperScript(),
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
            controller.addUserScript(
                WKUserScript(
                    source: parent.audioDSPProvider.makeInjectionJavaScript(mode: effectiveAudioMode),
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true
                )
            )
            controller.addUserScript(
                WKUserScript(
                    source: WebPlayerScripts.makeTelemetryAndControlBridgeScript(),
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true
                )
            )
            controller.addUserScript(
                WKUserScript(
                    source: WebPlayerScripts.makeQualityEnforcementScript(quality: lastAppliedQuality),
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true
                )
            )
        }

        /// Updates segments for the currently loaded video and immediately evaluates against the latest
        /// valid telemetry snapshot so late-arriving SponsorBlock data skips without waiting for the next poll.
        public func updateSponsorSegments(
            _ segments: [SponsorSegment],
            deferDecisionCallbacks: Bool = false
        ) {
            skipController.updateSegments(segments)
            reevaluateSponsorDecisions(deferDecisionCallbacks: deferDecisionCallbacks)
        }

        /// Updates SponsorBlock curation settings and immediately re-evaluates active playback state.
        public func updateCurationSettings(
            _ settings: CurationSettings,
            deferDecisionCallbacks: Bool = false
        ) {
            skipController.settings = settings
            reevaluateSponsorDecisions(deferDecisionCallbacks: deferDecisionCallbacks)
        }

        private func reevaluateSponsorDecisions(deferDecisionCallbacks: Bool) {
            let now = parent.clock.nowDate.timeIntervalSince1970
            let decisions = skipController.reevaluateLastTelemetry(now: now)
            guard !decisions.isEmpty else { return }
            decisionGeneration &+= 1
            let capturedGeneration = decisionGeneration
            for decision in decisions {
                applySponsorDecision(decision)
            }
            if deferDecisionCallbacks {
                let capturedVideoId = expectedVideoId
                Task { @MainActor [weak self] in
                    guard let self,
                          self.expectedVideoId == capturedVideoId,
                          self.decisionGeneration == capturedGeneration else { return }
                    for decision in decisions {
                        self.parent.onSponsorDecision?(decision)
                    }
                }
            } else {
                for decision in decisions {
                    parent.onSponsorDecision?(decision)
                }
            }
        }

        public func execute(_ command: WebPlayerCommand) {
            switch command {
            case .loadVideo(let videoId, let startSeconds):
                let matchingSegments = (videoId == parent.videoId) ? parent.sponsorSegments : []
                loadVideo(videoId: videoId, startSeconds: startSeconds, segments: matchingSegments)
            case .seek(let seconds):
                let now = parent.clock.nowDate.timeIntervalSince1970
                decisionGeneration &+= 1
                didAttemptLiveEdgeJump = true
                skipController.recordManualScrub(to: seconds, now: now)
                performProgrammaticSeek(to: seconds)
            case .restartFromBeginning:
                let now = parent.clock.nowDate.timeIntervalSince1970
                decisionGeneration &+= 1
                didAttemptLiveEdgeJump = true
                skipController.recordManualScrub(to: 0, now: now)
                performProgrammaticSeek(to: 0)
            case .setMuted(let muted):
                lastAppliedMuted = muted
                decisionGeneration &+= 1
                let wasSponsorMuted = skipController.didInitiateMute
                skipController.recordManualMute(isMuted: muted)
                if !muted && wasSponsorMuted {
                    performTemporarySponsorMute(false)
                    parent.onSponsorDecision?(.setMuted(false, segment: nil))
                }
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
            case .setChannelSubscribed, .setVideoRating:
                if !isPageReady {
                    if queuedReadyCommands.count >= 16 { queuedReadyCommands.removeFirst() }
                    queuedReadyCommands.append(command)
                    return
                }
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

        internal func restoreWebVolumeAndDisableNativeAudio(
            volume: Double,
            isMuted: Bool,
            completion: @escaping @MainActor () -> Void
        ) {
            let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
            lastAppliedVolume = clamped
            lastAppliedNativeAudioActive = false
            if isMuted {
                lastAppliedMuted = true
            }
            guard let webView else {
                completion()
                return
            }
            let volScript = WebPlayerScripts.makeCommandJavaScript(
                for: .setVolume(clamped),
                audioDSPProvider: parent.audioDSPProvider
            ) ?? ""
            let nativeScript = WebPlayerScripts.makeCommandJavaScript(
                for: .setNativeAudioEngineActive(false),
                audioDSPProvider: parent.audioDSPProvider
            ) ?? ""
            let muteScript = isMuted
                ? (WebPlayerScripts.makeCommandJavaScript(
                    for: .setMuted(true),
                    audioDSPProvider: parent.audioDSPProvider
                ) ?? "")
                : ""
            let combined = "\(volScript)\n\(nativeScript)\n\(muteScript)"
            webView.evaluateJavaScript(combined) { _, _ in
                Task { @MainActor in
                    completion()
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
                if !decisions.isEmpty {
                    decisionGeneration &+= 1
                }
                for decision in decisions {
                    applySponsorDecision(decision)
                    parent.onSponsorDecision?(decision)
                }

            case .userScrub(let timeSec, let videoId):
                guard matchesCurrentVideo(videoId) else { return }
                decisionGeneration &+= 1
                didAttemptLiveEdgeJump = true
                skipController.recordManualScrub(to: timeSec, now: now)

            case .ended(let videoId):
                guard matchesCurrentVideo(videoId) else { return }
                parent.onVideoEnded?()

            case .ready(let videoId):
                guard matchesCurrentVideo(videoId) else { return }
                isPageReady = true
                execute(.setQuality(lastAppliedQuality))
                execute(.setAudioMode(lastAppliedAudioMode))
                // Apply mute BEFORE volume so YouTube's `player.setVolume(>0)` never causes an audible blip when muted.
                if !skipController.didInitiateMute {
                    execute(.setMuted(lastAppliedMuted))
                }
                execute(.setVolume(lastAppliedVolume))
                execute(.setNativeAudioEngineActive(lastAppliedNativeAudioActive))
                if parent.jumpToLiveEdgeIfLive && !didAttemptLiveEdgeJump {
                    didAttemptLiveEdgeJump = true
                    execute(.jumpToLiveEdge)
                }
                if !queuedReadyCommands.isEmpty {
                    let pending = queuedReadyCommands
                    queuedReadyCommands.removeAll()
                    for cmd in pending {
                        execute(cmd)
                    }
                }
                parent.onReady?(videoId)

            case .error(let message, let videoId):
                guard videoId.isEmpty || matchesCurrentVideo(videoId) else { return }
                parent.onError?(message)

            case .subscriptionResult(let channelId, let subscribed, let ok, let message):
                parent.onSubscriptionResult?(channelId, subscribed, ok, message)

            case .ratingResult(let videoId, let rating, let ok, let message):
                parent.onRatingResult?(videoId, rating, ok, message)

            case .relatedVideos(let sourceVideoId, let items):
                guard matchesCurrentVideo(sourceVideoId), !items.isEmpty else { return }
                parent.onRelatedVideos?(sourceVideoId, items)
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
                if let url = navigationAction.request.url {
                    let scheme = url.scheme?.lowercased() ?? ""
                    decisionHandler((scheme == "https" || url.absoluteString.lowercased() == "about:blank") ? .allow : .cancel)
                } else {
                    decisionHandler(.cancel)
                }
                return
            }
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            guard Self.isAllowedMainFrameNavigationURL(url) else {
                decisionHandler(.cancel)
                return
            }
            // Prevent YouTube's built-in endscreen autoplay or redirects from hijacking to another video or homepage.
            if !loadedVideoId.isEmpty {
                let hostLower = (url.host ?? "").lowercased()
                if hostLower == "accounts.google.com" {
                    parent.onError?("YouTube requested sign-in to play this video.")
                    decisionHandler(.cancel)
                    return
                }
                if url.path == "/watch",
                   let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                   let targetVid = comps.queryItems?.first(where: { $0.name == "v" })?.value,
                   !targetVid.isEmpty,
                   targetVid != loadedVideoId {
                    decisionHandler(.cancel)
                    return
                }
                if url.path.hasPrefix("/shorts/") {
                    let shortId = String(url.path.dropFirst("/shorts/".count))
                        .split(separator: "/").first.map(String.init) ?? ""
                    if !shortId.isEmpty && shortId != loadedVideoId {
                        decisionHandler(.cancel)
                        return
                    }
                }
                if url.path == "/" && Self.isAllowedYouTubeHost(hostLower) {
                    decisionHandler(.cancel)
                    return
                }
            }
            decisionHandler(.allow)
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
            guard !loadedVideoId.isEmpty else { return }
            let now = parent.clock.nowDate.timeIntervalSince1970
            processTerminationTimestamps = processTerminationTimestamps.filter { (now - $0) < 60.0 }
            guard processTerminationTimestamps.count < 2 else {
                didReloadAfterProcessTerminationForCurrentVideo = true
                return
            }
            processTerminationTimestamps.append(now)
            didReloadAfterProcessTerminationForCurrentVideo = true
            isPageReady = false
            didAttemptLiveEdgeJump = false
            let resumeSeconds = skipController.lastObservedTimeSec ?? parent.startSeconds
            let hadSponsorMute = skipController.didInitiateMute
            skipController.resetTransientPlaybackStateForReload(expectedStartSeconds: resumeSeconds)
            if hadSponsorMute {
                parent.onSponsorDecision?(.setMuted(false, segment: nil))
            }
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
            if expected.isEmpty { return true }
            guard !incomingVideoId.isEmpty else { return false }
            return incomingVideoId == expected
        }

        private func performProgrammaticSeek(to seconds: Double, verifySponsorSeek: Bool = false) {
            guard let script = WebPlayerScripts.makeCommandJavaScript(
                for: .seek(seconds),
                audioDSPProvider: parent.audioDSPProvider
            ) else {
                return
            }
            guard verifySponsorSeek, let webView else {
                evaluateJavaScript(script)
                return
            }
            let expectedVideo = expectedVideoId
            let seekToken = skipController.activePendingSeekToken
            webView.evaluateJavaScript(script) { [weak self] result, error in
                let succeeded = (error == nil) && ((result as? Bool) == true)
                guard !succeeded else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.expectedVideoId == expectedVideo else { return }
                    self.skipController.handlePendingSeekFailed(token: seekToken)
                }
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
                performProgrammaticSeek(to: seconds, verifySponsorSeek: true)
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
