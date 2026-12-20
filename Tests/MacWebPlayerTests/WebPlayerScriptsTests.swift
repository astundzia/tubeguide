import Foundation
import JavaScriptCore
import Testing
import TubeGuideAudioDSP
import TubeGuideDomain
import TubeGuideMacWebPlayer

@Suite("WebPlayerScripts JS Generation, JavaScriptCore Execution & Bridge Parsing")
struct WebPlayerScriptsTests {
    private let scripts = WebPlayerScripts()

    // MARK: - Watch URL Construction

    @Test("makeWatchURL constructs watch URL with optional integer start timestamp")
    func watchURLConstruction() throws {
        let baseURL = try #require(WebPlayerScripts.makeWatchURL(videoId: "dQw4w9WgXcQ"))
        #expect(baseURL.absoluteString == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")

        let offsetURL = try #require(scripts.makeWatchURL(videoId: "dQw4w9WgXcQ", startSeconds: 125.9))
        #expect(offsetURL.absoluteString == "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=125s")

        let zeroOffsetURL = try #require(WebPlayerScripts.makeWatchURL(videoId: "abc123", startSeconds: 0))
        #expect(zeroOffsetURL.absoluteString == "https://www.youtube.com/watch?v=abc123")

        let negativeOffsetURL = try #require(WebPlayerScripts.makeWatchURL(videoId: "abc123", startSeconds: -15))
        #expect(negativeOffsetURL.absoluteString == "https://www.youtube.com/watch?v=abc123")

        #expect(WebPlayerScripts.makeWatchURL(videoId: "   ") == nil)
    }

    // MARK: - Chrome Stripper Script

    @Test("Chrome stripper script parses cleanly in JSC, injects all required CSS rules, and is idempotent")
    func chromeStripperScriptExecutesInJSC() throws {
        let js = scripts.makeChromeStripperScript()
        let context = try makeMockDOMContext()

        context.evaluateScript(js)
        #expect(context.exception == nil, "Chrome stripper JS exception: \(String(describing: context.exception))")

        let appendedCount = context.evaluateScript("document.head.children.length")?.toInt32() ?? 0
        #expect(appendedCount == 1)

        let injectedCSS = try #require(
            context.evaluateScript("document.getElementById('tubeguide-chrome-stripper-style').textContent")?.toString()
        )
        #expect(injectedCSS.contains("html, body"))
        #expect(injectedCSS.contains("overflow: hidden !important"))
        #expect(injectedCSS.contains("background: #000 !important"))
        #expect(injectedCSS.contains("#masthead-container"))
        #expect(injectedCSS.contains("#secondary"))
        #expect(injectedCSS.contains("#below"))
        #expect(injectedCSS.contains("#comments"))
        #expect(injectedCSS.contains(".ytp-chrome-top"))
        #expect(injectedCSS.contains(".ytp-chrome-bottom"))
        #expect(injectedCSS.contains(".ytp-chrome-controls"))
        #expect(injectedCSS.contains(".ytp-progress-bar-container"))
        #expect(injectedCSS.contains(".ytp-gradient-bottom"))
        #expect(injectedCSS.contains(".ytp-bezel"))
        #expect(injectedCSS.contains(".ytp-settings-menu"))
        #expect(injectedCSS.contains(".ytp-contextmenu"))
        #expect(injectedCSS.contains("pointer-events: none !important"))
        #expect(!injectedCSS.contains(".ytp-caption-window-container"))
        #expect(injectedCSS.contains(".ytp-endscreen-content"))
        #expect(injectedCSS.contains(".ytp-ce-element"))
        #expect(injectedCSS.contains("#movie_player"))
        #expect(injectedCSS.contains("video.html5-main-video"))
        #expect(injectedCSS.contains("position: fixed !important"))
        #expect(injectedCSS.contains("inset: 0 !important"))
        #expect(injectedCSS.contains("width: 100vw !important"))
        #expect(injectedCSS.contains("height: 100vh !important"))
        #expect(injectedCSS.contains("z-index: 999999 !important"))

        // Re-running should be idempotent and never append a second <style> node.
        context.evaluateScript(js)
        #expect(context.exception == nil)
        #expect(context.evaluateScript("document.head.children.length")?.toInt32() == 1)
    }

    // MARK: - Quality Enforcement Script

    @Test("Quality enforcement script sets playback range for all VideoQualityPreference cases and prefers 1080p Premium")
    func qualityEnforcementScriptExecutesForAllQualities() throws {
        // 1. 1080p Premium enhanced bitrate track selection when available
        do {
            let context = try makeMockDOMContext()
            context.evaluateScript("""
            window.__mockPlayer.getAvailableQualityData = function() {
              return [
                { quality: 'hd1080', qualityLabel: '1080p60 Premium', isPlayable: true, formatId: 356 },
                { quality: 'hd1080', qualityLabel: '1080p60', isPlayable: true, formatId: 299 }
              ];
            };
            """)

            context.evaluateScript(scripts.makeQualityEnforcementScript(quality: .hd1080Premium))
            #expect(context.exception == nil, "JS exception: \(String(describing: context.exception))")

            let callJSON = try #require(
                context.evaluateScript("JSON.stringify(window.__mockCalls.qualityRangeCalls)")?.toString()
            )
            #expect(callJSON.contains("hd1080"))
            #expect(callJSON.contains("356"))
            #expect(context.evaluateScript("window.__tubeguideQualityState.selectedLabel")?.toString() == "1080p60 Premium")
        }

        // 2. 1440p and 2160p call setPlaybackQualityRange(token, token) directly
        for quality in [VideoQualityPreference.hd1440, VideoQualityPreference.hd2160] {
            let context = try makeMockDOMContext()
            context.evaluateScript(WebPlayerScripts.makeQualityEnforcementScript(quality: quality))
            #expect(context.exception == nil, "JS exception for \(quality): \(String(describing: context.exception))")

            let callsCount = context.evaluateScript("window.__mockCalls.qualityRangeCalls.length")?.toInt32() ?? 0
            #expect(callsCount == 1)
            let arg0 = context.evaluateScript("window.__mockCalls.qualityRangeCalls[0][0]")?.toString()
            let arg1 = context.evaluateScript("window.__mockCalls.qualityRangeCalls[0][1]")?.toString()
            #expect(arg0 == quality.youtubeQualityToken)
            #expect(arg1 == quality.youtubeQualityToken)
        }
    }

    // MARK: - Telemetry & Control Bridge Script

    @Test("Telemetry and control bridge polls at 4 Hz, exposes window.__tubeguidePlayer, and posts typed bridge messages")
    func telemetryAndControlBridgeExecutesInJSC() throws {
        let context = try makeMockDOMContext()
        context.evaluateScript("""
        window.__tubeguideAudio = {
          getTelemetry: function() {
            return { gainDb: 4.25, estimatedLUFS: -15.8, mode: 'standard_broadcast' };
          }
        };
        """)

        let bridgeJS = scripts.makeTelemetryAndControlBridgeScript()
        context.evaluateScript(bridgeJS)
        #expect(context.exception == nil, "Bridge JS exception: \(String(describing: context.exception))")

        // Verify 4 Hz (250ms) poll interval registered
        #expect(context.evaluateScript("window.__mockTimers.length")?.toInt32() == 1)
        #expect(context.evaluateScript("window.__mockTimers[0].intervalMs")?.toInt32() == 250)

        // Initial poll should have posted `ready` and `telemetry`
        let messages = try extractPostedMessages(from: context)
        let parsedEvents = messages.compactMap { WebPlayerScripts.parseBridgeMessage($0) }
        #expect(parsedEvents.contains(.ready(videoId: "vid_mock_01")))

        let telemetryEvent = parsedEvents.compactMap { event -> PlayerTelemetry? in
            if case .telemetry(let t) = event { return t }
            return nil
        }.last
        let telemetry = try #require(telemetryEvent)
        #expect(telemetry.videoId == "vid_mock_01")
        #expect(telemetry.currentTimeSec == 42.5)
        #expect(telemetry.durationSec == 600.0)
        #expect(telemetry.isPlaying == true)
        #expect(telemetry.isMuted == false)
        #expect(telemetry.qualityLabel == "1080p60 Premium")
        #expect(abs(telemetry.loudnessGainDb - 4.25) < 0.001)
        #expect(abs(telemetry.estimatedLUFS - (-15.8)) < 0.001)
        #expect(telemetry.isUnavailable == false)

        // Control API: pause, togglePlay, setMuted, seekTo (programmatic seek must NOT emit userScrub)
        context.evaluateScript("window.__postedMessages = [];")
        context.evaluateScript("window.__tubeguidePlayer.pause();")
        #expect(context.evaluateScript("window.__mockVideo.paused")?.toBool() == true)

        context.evaluateScript("window.__tubeguidePlayer.togglePlay();")
        #expect(context.evaluateScript("window.__mockVideo.paused")?.toBool() == false)

        context.evaluateScript("window.__tubeguidePlayer.setMuted(true);")
        #expect(context.evaluateScript("window.__mockVideo.muted")?.toBool() == true)

        context.evaluateScript("window.__tubeguidePlayer.seekTo(120.0);")
        context.evaluateScript("window.__mockVideo._emit('seeking');")
        #expect(context.evaluateScript("window.__mockVideo.currentTime")?.toDouble() == 120.0)

        let afterProgrammaticSeek = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        let emittedScrubForProgrammatic = afterProgrammaticSeek.contains {
            if case .userScrub = $0 { return true }
            return false
        }
        #expect(emittedScrubForProgrammatic == false)

        // Manual user scrub far away from programmatic target MUST emit userScrub with videoId
        context.evaluateScript("window.__mockVideo.currentTime = 245.5; window.__mockVideo._emit('seeking');")
        let afterManualScrub = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        #expect(afterManualScrub.contains(.userScrub(timeSec: 245.5, videoId: "vid_mock_01")))

        // Video ended MUST emit .ended once with videoId
        context.evaluateScript("window.__postedMessages = []; window.__mockVideo.ended = true; window.__mockVideo._emit('ended'); window.__mockVideo._emit('ended');")
        let endedEvents = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }.filter { $0 == .ended(videoId: "vid_mock_01") }
        #expect(endedEvents.count == 1)

        // Unavailable playability status MUST set isUnavailable = true and emit .error with videoId
        context.evaluateScript("""
        window.__postedMessages = [];
        window.__mockPlayer.getPlayerResponse = function() {
          return { playabilityStatus: { status: 'UNPLAYABLE', reason: 'Video unavailable' } };
        };
        window.__tubeguidePlayer._pollTelemetry();
        """)
        let unavailableEvents = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        #expect(unavailableEvents.contains(.error(message: "Video unavailable", videoId: "vid_mock_01")))
        let unavailableTelemetry = unavailableEvents.compactMap { event -> PlayerTelemetry? in
            if case .telemetry(let t) = event { return t }
            return nil
        }.last
        #expect(unavailableTelemetry?.isUnavailable == true)

        // setQuality on __tubeguidePlayer works cleanly
        context.evaluateScript("window.__tubeguidePlayer.setQuality('hd2160', false);")
        #expect(context.exception == nil)
        #expect(context.evaluateScript("window.__mockCalls.qualityRangeCalls.slice(-1)[0][0]")?.toString() == "hd2160")
    }

    @Test("All generated WebPlayerCommand JavaScript snippets parse and execute with zero errors in JSC")
    func commandScriptsExecuteCleanlyInJSC() throws {
        let context = try makeMockDOMContext()
        let audioDSP = WebAudioDSPProvider()
        context.evaluateScript(audioDSP.makeInjectionJavaScript(mode: .standardBroadcast))
        context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        #expect(context.exception == nil)

        let commands: [WebPlayerCommand] = [
            .play,
            .pause,
            .togglePlay,
            .seek(88.5),
            .setMuted(true),
            .setMuted(false),
            .setQuality(.hd1080Premium),
            .setQuality(.hd2160),
            .setAudioMode(.lateNightBoost),
            .setAudioMode(.off),
            .restartFromBeginning
        ]

        for command in commands {
            let js = try #require(WebPlayerScripts.makeCommandJavaScript(for: command, audioDSPProvider: audioDSP))
            context.evaluateScript(js)
            #expect(context.exception == nil, "Command \(command) threw JS exception: \(String(describing: context.exception))")
        }

        #expect(WebPlayerScripts.makeCommandJavaScript(for: .loadVideo(videoId: "abc", startSeconds: 10)) == nil)
    }

    @Test("Scripts execute safely without throwing even in a bare minimal JSContext without DOM")
    func scriptsSafeInMinimalContext() throws {
        let context = try #require(JSContext())
        context.evaluateScript("var window = this;")

        for script in [
            WebPlayerScripts.makeChromeStripperScript(),
            WebPlayerScripts.makeQualityEnforcementScript(quality: .hd1080Premium),
            WebPlayerScripts.makeTelemetryAndControlBridgeScript()
        ] {
            context.evaluateScript(script)
            #expect(context.exception == nil, "Minimal context exception: \(String(describing: context.exception))")
        }
    }

    // MARK: - parseBridgeMessage Tests

    @Test("parseBridgeMessage parses telemetry, ended, userScrub, ready, and error payloads accurately")
    func parseBridgeMessageValidPayloads() {
        let telemetryPayload: [String: Any] = [
            "type": "telemetry",
            "videoId": "abc123XYZ",
            "currentTimeSec": NSNumber(value: 102.25),
            "durationSec": NSNumber(value: 900.0),
            "isPlaying": NSNumber(value: true),
            "isMuted": NSNumber(value: false),
            "qualityLabel": "1080p Premium",
            "loudnessGainDb": NSNumber(value: -2.4),
            "estimatedLUFS": NSNumber(value: -16.1),
            "isUnavailable": NSNumber(value: false)
        ]

        let expectedTelemetry = PlayerTelemetry(
            videoId: "abc123XYZ",
            currentTimeSec: 102.25,
            durationSec: 900.0,
            isPlaying: true,
            isMuted: false,
            qualityLabel: "1080p Premium",
            loudnessGainDb: -2.4,
            estimatedLUFS: -16.1,
            isUnavailable: false
        )
        #expect(scripts.parseBridgeMessage(telemetryPayload) == .telemetry(expectedTelemetry))

        #expect(WebPlayerScripts.parseBridgeMessage(["type": "ended"]) == .ended())
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "ended", "videoId": "vid_99"]) == .ended(videoId: "vid_99"))
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "userScrub", "timeSec": 75.5]) == .userScrub(timeSec: 75.5))
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "userScrub", "timeSec": 75.5, "videoId": "vid_99"]) == .userScrub(timeSec: 75.5, videoId: "vid_99"))
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "ready", "videoId": "vid_99"]) == .ready(videoId: "vid_99"))
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "error", "message": "Playback blocked"]) == .error(message: "Playback blocked"))
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "error", "message": "Playback blocked", "videoId": "vid_99"]) == .error(message: "Playback blocked", videoId: "vid_99"))

        // JSON string fallback also parses cleanly
        let jsonString = #"{"type":"ready","videoId":"json_vid"}"#
        #expect(WebPlayerScripts.parseBridgeMessage(jsonString) == .ready(videoId: "json_vid"))
    }

    @Test("jumpToLiveEdge fires at most once per video, prefers seekToLiveHead, and clamps fallback safely")
    func liveEdgeJumpSingleFireAndSafeFallback() throws {
        // 1. Prefer player.seekToLiveHead() and fire only once per video load.
        do {
            let context = try makeMockDOMContext()
            context.evaluateScript("""
            window.__liveHeadCalls = 0;
            window.__mockPlayer.getVideoData = function() { return { video_id: 'live_vid_1', isLive: true }; };
            window.__mockPlayer.seekToLiveHead = function() { window.__liveHeadCalls++; };
            """)
            context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
            #expect(context.exception == nil)

            #expect(context.evaluateScript("window.__tubeguidePlayer.jumpToLiveEdge(false)")?.toBool() == true)
            #expect(context.evaluateScript("window.__liveHeadCalls")?.toInt32() == 1)
            #expect(context.evaluateScript("window.__mockCalls.seekCalls.length")?.toInt32() == 0)

            // Second non-forced call for the same video must be a guarded no-op.
            #expect(context.evaluateScript("window.__tubeguidePlayer.jumpToLiveEdge(false)")?.toBool() == false)
            #expect(context.evaluateScript("window.__liveHeadCalls")?.toInt32() == 1)
        }

        // 2. Fallback without seekToLiveHead/badge clamps within video.seekable.end - 2.0 (never slams past live head).
        do {
            let context = try makeMockDOMContext()
            context.evaluateScript("""
            window.__mockPlayer.getVideoData = function() { return { video_id: 'live_vid_2', isLive: true }; };
            window.__mockPlayer.getDuration = function() { return 1050.0; };
            window.__mockVideo.seekable = {
              length: 1,
              end: function() { return 1000.0; }
            };
            """)
            context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
            #expect(context.exception == nil)

            #expect(context.evaluateScript("window.__tubeguidePlayer.jumpToLiveEdge(false)")?.toBool() == true)
            #expect(context.evaluateScript("window.__mockCalls.seekCalls.length")?.toInt32() == 1)
            #expect(context.evaluateScript("window.__mockCalls.seekCalls[0]")?.toDouble() == 998.0)

            // Repeated call for same video does not double-seek.
            #expect(context.evaluateScript("window.__tubeguidePlayer.jumpToLiveEdge(false)")?.toBool() == false)
            #expect(context.evaluateScript("window.__mockCalls.seekCalls.length")?.toInt32() == 1)
        }
    }

    @Test("Async seekTo uses player.seekTo without raw currentTime override and suppresses false userScrub polls")
    func asyncSeekToSuppressesSpuriousUserScrub() throws {
        let context = try makeMockDOMContext()
        // Simulate asynchronous MSE seek: player.seekTo records request, video.currentTime remains at pre-seek time on next poll.
        context.evaluateScript("""
        window.__rawTimeWrites = 0;
        var backingTime = 42.5;
        Object.defineProperty(window.__mockVideo, 'currentTime', {
          get: function() { return backingTime; },
          set: function(v) { window.__rawTimeWrites++; backingTime = v; }
        });
        window.__mockPlayer.seekTo = function(sec) {
          window.__mockCalls.seekCalls.push(sec);
        };
        """)
        context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        #expect(context.exception == nil)

        context.evaluateScript("window.__postedMessages = [];")
        context.evaluateScript("window.__tubeguidePlayer.seekTo(120.0);")
        // Must invoke player.seekTo without fighting MSE via raw video.currentTime write.
        #expect(context.evaluateScript("window.__mockCalls.seekCalls.length")?.toInt32() == 1)
        #expect(context.evaluateScript("window.__rawTimeWrites")?.toInt32() == 0)

        // Poll while seek is still settling (currentTime still 42.5, or snapped to keyframe 118.0) must NOT emit userScrub.
        context.evaluateScript("window.__tubeguidePlayer._pollTelemetry();")
        context.evaluateScript("window.__mockVideo.currentTime = 118.0; window.__tubeguidePlayer._pollTelemetry();")

        let events = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        let hasSpuriousScrub = events.contains {
            if case .userScrub = $0 { return true }
            return false
        }
        #expect(hasSpuriousScrub == false)
    }

    @Test("setTemporaryMuted toggles only video.muted without calling persisted YouTube player.mute()")
    func setTemporaryMutedDoesNotCallPersistedPlayerMute() throws {
        let context = try makeMockDOMContext()
        context.evaluateScript("""
        window.__playerMuteCalls = 0;
        window.__playerUnMuteCalls = 0;
        window.__mockPlayer.mute = function() { window.__playerMuteCalls++; window.__mockVideo.muted = true; };
        window.__mockPlayer.unMute = function() { window.__playerUnMuteCalls++; window.__mockVideo.muted = false; };
        """)
        context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        #expect(context.exception == nil)

        context.evaluateScript(WebPlayerScripts.makeTemporaryMuteJavaScript(muted: true))
        #expect(context.evaluateScript("window.__mockVideo.muted")?.toBool() == true)
        #expect(context.evaluateScript("window.__playerMuteCalls")?.toInt32() == 0)

        context.evaluateScript(WebPlayerScripts.makeTemporaryMuteJavaScript(muted: false))
        #expect(context.evaluateScript("window.__mockVideo.muted")?.toBool() == false)
        #expect(context.evaluateScript("window.__playerUnMuteCalls")?.toInt32() == 0)
    }

    @Test("parseBridgeMessage rejects invalid, unknown, and malformed payloads cleanly")
    func parseBridgeMessageInvalidPayloads() {
        #expect(WebPlayerScripts.parseBridgeMessage("not-json") == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(42) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage([String: Any]()) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "unknownEvent"]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "telemetry", "videoId": "v1"]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "telemetry", "videoId": "v1", "currentTimeSec": Double.nan]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "telemetry", "videoId": "v1", "currentTimeSec": -5.0]) == nil)
        // NSNumber boolean must not be mistaken for numeric currentTimeSec
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "telemetry", "videoId": "v1", "currentTimeSec": NSNumber(value: true)]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "userScrub"]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "userScrub", "timeSec": -1.0]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "userScrub", "timeSec": Double.infinity]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "ready", "videoId": ""]) == nil)
        #expect(WebPlayerScripts.parseBridgeMessage(["type": "error", "message": ""]) == nil)
    }

    // MARK: - JSC Mock Helpers

    private func makeMockDOMContext() throws -> JSContext {
        let context = try #require(JSContext())
        context.evaluateScript("""
        var window = this;
        window.location = { search: '?v=vid_mock_01' };
        window.__postedMessages = [];
        window.__mockTimers = [];
        window.__mockCalls = {
          qualityRangeCalls: [],
          qualityCalls: [],
          seekCalls: [],
          playCalls: 0,
          pauseCalls: 0
        };

        window.webkit = {
          messageHandlers: {
            tubeguide: {
              postMessage: function(msg) {
                window.__postedMessages.push(msg);
              }
            }
          }
        };

        function setInterval(fn, ms) {
          var id = window.__mockTimers.length + 1;
          window.__mockTimers.push({ id: id, fn: fn, intervalMs: ms });
          return id;
        }
        function clearInterval(id) {
          window.__mockTimers = window.__mockTimers.filter(function(t) { return t.id !== id; });
        }

        window.__mockVideo = {
          currentTime: 42.5,
          duration: 600.0,
          paused: false,
          ended: false,
          muted: false,
          readyState: 4,
          error: null,
          _listeners: {},
          addEventListener: function(name, cb) {
            if (!this._listeners[name]) this._listeners[name] = [];
            this._listeners[name].push(cb);
          },
          _emit: function(name) {
            var list = this._listeners[name] || [];
            for (var i = 0; i < list.length; i++) list[i]();
          },
          play: function() { this.paused = false; window.__mockCalls.playCalls++; },
          pause: function() { this.paused = true; window.__mockCalls.pauseCalls++; }
        };

        window.__mockPlayer = {
          getVideoData: function() { return { video_id: 'vid_mock_01' }; },
          getCurrentTime: function() { return window.__mockVideo.currentTime; },
          getDuration: function() { return window.__mockVideo.duration; },
          getPlayerState: function() {
            if (window.__mockVideo.ended) return 0;
            return window.__mockVideo.paused ? 2 : 1;
          },
          isMuted: function() { return window.__mockVideo.muted; },
          mute: function() { window.__mockVideo.muted = true; },
          unMute: function() { window.__mockVideo.muted = false; },
          playVideo: function() { window.__mockVideo.paused = false; window.__mockCalls.playCalls++; },
          pauseVideo: function() { window.__mockVideo.paused = true; window.__mockCalls.pauseCalls++; },
          seekTo: function(sec) {
            window.__mockVideo.currentTime = sec;
            window.__mockCalls.seekCalls.push(sec);
          },
          getPlaybackQualityLabel: function() { return '1080p60 Premium'; },
          getPlaybackQuality: function() { return 'hd1080'; },
          setPlaybackQualityRange: function() {
            window.__mockCalls.qualityRangeCalls.push(Array.prototype.slice.call(arguments));
          },
          setPlaybackQuality: function(q) {
            window.__mockCalls.qualityCalls.push(q);
          },
          getPlayerResponse: function() {
            return { playabilityStatus: { status: 'OK' } };
          }
        };

        var elementsById = { movie_player: window.__mockPlayer };
        var headNode = {
          children: [],
          appendChild: function(el) {
            this.children.push(el);
            if (el && el.id) elementsById[el.id] = el;
            return el;
          }
        };

        var document = {
          head: headNode,
          documentElement: headNode,
          body: headNode,
          createElement: function(tag) {
            return { tagName: tag.toUpperCase(), id: '', type: '', textContent: '' };
          },
          getElementById: function(id) {
            return elementsById[id] || null;
          },
          querySelector: function(selector) {
            if (selector === 'video.html5-main-video' || selector === 'video') return window.__mockVideo;
            if (selector === '.html5-video-player') return window.__mockPlayer;
            return null;
          },
          addEventListener: function() {}
        };
        window.document = document;
        window.addEventListener = function() {};
        """)
        #expect(context.exception == nil)
        return context
    }

    @Test("setVolume command clamps levels and respects native CoreAudio engine active state")
    func setVolumeCommandCoordinatesWithAudioDSP() throws {
        let jsNormal = try #require(WebPlayerScripts.makeCommandJavaScript(for: .setVolume(0.65)))
        #expect(jsNormal == "window.__tubeguidePlayer?.setVolume(0.65);")
        let jsHigh = try #require(WebPlayerScripts.makeCommandJavaScript(for: .setVolume(1.5)))
        #expect(jsHigh == "window.__tubeguidePlayer?.setVolume(1.0);")
        let jsLow = try #require(WebPlayerScripts.makeCommandJavaScript(for: .setVolume(-0.2)))
        #expect(jsLow == "window.__tubeguidePlayer?.setVolume(0.0);")

        // Case 1: Native browser playback (CoreAudio tap inactive) -> ALWAYS updates player.setVolume & video.volume
        let ctx = try makeMockDOMContext()
        ctx.evaluateScript("""
        window.__mockVideo.volume = 1.0;
        window.__mockPlayerVolume = 100;
        window.__mockPlayer.setVolume = function(pct) { window.__mockPlayerVolume = pct; };
        window.__tubeguideAudio = {
          _attached: true,
          _outVol: 1.0,
          isGraphAttached: function() { return this._attached; },
          setOutputVolume: function(v) { this._outVol = v; },
          getTelemetry: function() { return { gainDb: 0, estimatedLUFS: -16, contentLoudnessDb: -22.5, mode: 'off' }; }
        };
        """)
        ctx.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        ctx.evaluateScript(jsNormal)
        #expect(ctx.exception == nil)
        #expect(abs((ctx.evaluateScript("window.__mockVideo.volume")?.toDouble() ?? -1) - 0.65) < 1e-6)
        #expect(ctx.evaluateScript("window.__mockPlayerVolume")?.toInt32() == 65)

        // Case 2: Native macOS CoreAudio studio DSP tap IS active -> keeps video.volume = 1.0 so tap gets full-scale input
        let enableNativeJS = try #require(WebPlayerScripts.makeCommandJavaScript(for: .setNativeAudioEngineActive(true)))
        ctx.evaluateScript(enableNativeJS)
        #expect(ctx.exception == nil)
        #expect(abs((ctx.evaluateScript("window.__mockVideo.volume")?.toDouble() ?? -1) - 1.0) < 1e-6)
        #expect(ctx.evaluateScript("window.__mockPlayerVolume")?.toInt32() == 100)

        // Case 3: Native CoreAudio tap turns off -> restores previously selected 0.65 volume immediately
        let disableNativeJS = try #require(WebPlayerScripts.makeCommandJavaScript(for: .setNativeAudioEngineActive(false)))
        ctx.evaluateScript(disableNativeJS)
        #expect(ctx.exception == nil)
        #expect(abs((ctx.evaluateScript("window.__mockVideo.volume")?.toDouble() ?? -1) - 0.65) < 1e-6)
        #expect(ctx.evaluateScript("window.__mockPlayerVolume")?.toInt32() == 65)
    }

    @Test("Closed Captions commands toggle .ytp-subtitles-button and telemetry reports isCaptionsEnabled + contentLoudnessDb")
    func captionsToggleAndTelemetryForwarding() throws {
        let toggleJS = try #require(WebPlayerScripts.makeCommandJavaScript(for: .toggleCaptions))
        #expect(toggleJS == "window.__tubeguidePlayer?.toggleCaptions();")
        let enableJS = try #require(WebPlayerScripts.makeCommandJavaScript(for: .setCaptionsEnabled(true)))
        #expect(enableJS == "window.__tubeguidePlayer?.setCaptionsEnabled(true);")
        let subJS = try #require(WebPlayerScripts.makeCommandJavaScript(for: .setChannelSubscribed(channelId: "UC_TEST", subscribed: true)))
        #expect(subJS == "window.__tubeguidePlayer?.setChannelSubscribed(\"UC_TEST\", true);")

        let ctx = try makeMockDOMContext()
        ctx.evaluateScript("""
        window.__ccPressed = false;
        window.__ccBtn = {
          getAttribute: function(name) { return name === 'aria-pressed' ? (window.__ccPressed ? 'true' : 'false') : null; },
          click: function() { window.__ccPressed = !window.__ccPressed; }
        };
        var origQS = document.querySelector;
        document.querySelector = function(sel) {
          if (sel === '.ytp-subtitles-button') return window.__ccBtn;
          return origQS(sel);
        };
        window.__tubeguideAudio = {
          getTelemetry: function() { return { gainDb: 1.5, estimatedLUFS: -16.0, contentLoudnessDb: -24.2, mode: 'off' }; }
        };
        """)
        ctx.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        ctx.evaluateScript(enableJS)
        #expect(ctx.exception == nil)
        #expect(ctx.evaluateScript("window.__ccPressed")?.toBool() == true)

        let msgs = try extractPostedMessages(from: ctx)
        let lastTelemetry = try #require(msgs.reversed().first { ($0["type"] as? String) == "telemetry" })
        let parsed = try #require(WebPlayerScripts.parseBridgeMessage(lastTelemetry))
        guard case .telemetry(let tel) = parsed else {
            Issue.record("Expected telemetry event")
            return
        }
        #expect(tel.isCaptionsEnabled == true)
        #expect(abs((tel.contentLoudnessDb ?? 0) - (-24.2)) < 0.01)

        // Parse subscriptionResult bridge payload cleanly
        let subEvent = WebPlayerScripts.parseBridgeMessage([
            "type": "subscriptionResult",
            "channelId": "UC_TEST",
            "subscribed": true,
            "ok": true,
            "message": "Subscribed on YouTube."
        ])
        #expect(subEvent == .subscriptionResult(channelId: "UC_TEST", subscribed: true, ok: true, message: "Subscribed on YouTube."))
    }

    @Test("Video rating commands generate valid JS, telemetry detects DOM & ytInitialData ratings, and bridge parses ratingResult")
    func videoRatingCommandsTelemetryAndBridgeParsing() throws {
        #expect(
            WebPlayerScripts.makeCommandJavaScript(for: .setVideoRating(videoId: "dQw4w9WgXcQ", rating: .like))
                == "window.__tubeguidePlayer?.setVideoRating(\"dQw4w9WgXcQ\", \"like\");"
        )
        #expect(
            WebPlayerScripts.makeCommandJavaScript(for: .setVideoRating(videoId: "dQw4w9WgXcQ", rating: .dislike))
                == "window.__tubeguidePlayer?.setVideoRating(\"dQw4w9WgXcQ\", \"dislike\");"
        )
        #expect(
            WebPlayerScripts.makeCommandJavaScript(for: .setVideoRating(videoId: "dQw4w9WgXcQ", rating: .none))
                == "window.__tubeguidePlayer?.setVideoRating(\"dQw4w9WgXcQ\", \"none\");"
        )

        let ctx = try makeMockDOMContext()
        ctx.evaluateScript("""
        window.__likePressed = true;
        window.__dislikePressed = false;
        var origQS = document.querySelector;
        document.querySelector = function(sel) {
          if (sel === 'like-button-view-model button[aria-pressed]') {
            return { getAttribute: function(n) { return n === 'aria-pressed' ? (window.__likePressed ? 'true' : 'false') : null; } };
          }
          if (sel === 'dislike-button-view-model button[aria-pressed]') {
            return { getAttribute: function(n) { return n === 'aria-pressed' ? (window.__dislikePressed ? 'true' : 'false') : null; } };
          }
          return origQS(sel);
        };
        """)
        ctx.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        #expect(ctx.exception == nil)

        var msgs = try extractPostedMessages(from: ctx)
        var lastTel = try #require(msgs.reversed().first { ($0["type"] as? String) == "telemetry" })
        if case .telemetry(let tel) = WebPlayerScripts.parseBridgeMessage(lastTel) {
            #expect(tel.videoRating == .like)
        } else {
            Issue.record("Expected telemetry with videoRating == .like")
        }

        // Flip DOM state to disliked and re-poll
        ctx.evaluateScript("window.__likePressed = false; window.__dislikePressed = true; window.__tubeguidePlayer._pollTelemetry();")
        msgs = try extractPostedMessages(from: ctx)
        lastTel = try #require(msgs.reversed().first { ($0["type"] as? String) == "telemetry" })
        if case .telemetry(let tel) = WebPlayerScripts.parseBridgeMessage(lastTel) {
            #expect(tel.videoRating == .dislike)
        } else {
            Issue.record("Expected telemetry with videoRating == .dislike")
        }

        // Parse ratingResult bridge payload cleanly
        let ratingEvent = WebPlayerScripts.parseBridgeMessage([
            "type": "ratingResult",
            "videoId": "dQw4w9WgXcQ",
            "rating": "like",
            "ok": true,
            "message": "Liked video on YouTube."
        ])
        #expect(ratingEvent == .ratingResult(videoId: "dQw4w9WgXcQ", rating: .like, ok: true, message: "Liked video on YouTube."))
    }

    @Test("Throttled setInterval wall-clock delta does not emit false userScrub, while genuine jumps do")
    func throttledIntervalWallClockDoesNotTriggerFalseUserScrub() throws {
        let context = try makeMockDOMContext()
        context.evaluateScript("""
        var mockNow = 1000000;
        Date.now = function() { return mockNow; };
        window.__mockVideo.currentTime = 29.0;
        window.__mockVideo.playbackRate = 1.0;
        """)
        context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        #expect(context.exception == nil)

        // Simulate WebKit throttling background setInterval to 3.0s while video plays 3.0s forward (29 -> 32).
        context.evaluateScript("""
        window.__postedMessages = [];
        mockNow += 3000;
        window.__mockVideo.currentTime = 32.0;
        window.__tubeguidePlayer._pollTelemetry();
        """)
        let throttledEvents = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        let falseScrub = throttledEvents.contains {
            if case .userScrub = $0 { return true }
            return false
        }
        #expect(falseScrub == false)

        // Genuine user scrub forward by 25s in 250ms MUST emit userScrub.
        context.evaluateScript("""
        window.__postedMessages = [];
        mockNow += 250;
        window.__mockVideo.currentTime = 57.0;
        window.__tubeguidePlayer._pollTelemetry();
        """)
        let realScrubEvents = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        #expect(realScrubEvents.contains(.userScrub(timeSec: 57.0, videoId: "vid_mock_01")))
    }

    @Test("Quality enforcement, ad playback, hidden live badge, captions fallback, and explicit unmute behave safely")
    func qualityGuardAdsHiddenLiveBadgeCaptionsFallbackAndExplicitUnmute() throws {
        let context = try makeMockDOMContext()
        context.evaluateScript("""
        window.__captionTrackSet = null;
        window.__captionModuleLoaded = false;
        window.__mockPlayer.classList = {
          _set: {},
          add: function(c) { this._set[c] = true; },
          remove: function(c) { delete this._set[c]; },
          contains: function(c) { return Boolean(this._set[c]); }
        };
        window.__mockPlayer.loadModule = function(m) { if (m === 'captions') window.__captionModuleLoaded = true; };
        window.__mockPlayer.getOption = function(m, k) {
          if (m === 'captions' && k === 'tracklist') return [{ languageCode: 'en' }];
          if (m === 'captions' && k === 'track') return window.__captionTrackSet;
          return null;
        };
        window.__mockPlayer.setOption = function(m, k, v) {
          if (m === 'captions' && k === 'track') window.__captionTrackSet = v;
        };
        var origQS = document.querySelector;
        window.__isLiveTimeDisplay = false;
        document.querySelector = function(sel) {
          if (sel === '.ytp-time-display.ytp-live') {
            return window.__isLiveTimeDisplay ? {} : null;
          }
          if (sel === '.ytp-live-badge') {
            return {
              offsetWidth: 0,
              disabled: false,
              style: { display: '' },
              textContent: 'Live',
              getAttribute: function() { return null; },
              hasAttribute: function() { return false; }
            };
          }
          if (sel === '.ytp-subtitles-button') {
            // Hidden button whose click is a no-op and aria-pressed stays stale 'false' -> forces player API fallback
            return { getAttribute: function() { return 'false'; }, click: function() {} };
          }
          return origQS(sel);
        };
        """)
        context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        context.evaluateScript(scripts.makeQualityEnforcementScript(quality: .hd1080Premium))
        #expect(context.exception == nil)

        // 1. Quality enforcement arms internal seek guard so immediate MSE `seeking` does NOT emit userScrub
        context.evaluateScript("window.__postedMessages = []; window.__mockVideo._emit('seeking');")
        let qualitySeekingEvents = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        #expect(!qualitySeekingEvents.contains { if case .userScrub = $0 { return true }; return false })

        // 2. Normal VOD with hidden `.ytp-live-badge` (`offsetWidth === 0`) MUST NOT falsely classify as live!
        #expect(context.evaluateScript("window.__tubeguidePlayer.isLiveBroadcast()")?.toBool() == false)
        // Actual live stream (`.ytp-time-display.ytp-live`) IS detected even while `.ytp-chrome-bottom` is hidden!
        context.evaluateScript("window.__isLiveTimeDisplay = true;")
        #expect(context.evaluateScript("window.__tubeguidePlayer.isLiveBroadcast()")?.toBool() == true)

        // 3. Captions toggle falls back to player API AND telemetry reports `isCaptionsEnabled == true`
        //    even when hidden `.ytp-subtitles-button` keeps stale `aria-pressed="false"`.
        context.evaluateScript("window.__postedMessages = [];")
        #expect(context.evaluateScript("window.__tubeguidePlayer.setCaptionsEnabled(true)")?.toBool() == true)
        #expect(context.evaluateScript("window.__captionModuleLoaded")?.toBool() == true)
        #expect(context.evaluateScript("window.__captionTrackSet.languageCode")?.toString() == "en")
        let captionsTelemetry = try extractPostedMessages(from: context).compactMap { msg -> PlayerTelemetry? in
            if case .telemetry(let t) = WebPlayerScripts.parseBridgeMessage(msg) { return t }
            return nil
        }.last
        #expect(captionsTelemetry?.isCaptionsEnabled == true)

        // 4. Ad-showing state sets `isAdPlaying: true` and suppresses `onSeeking` userScrub
        context.evaluateScript("""
        window.__postedMessages = [];
        window.__tubeguideInternalSeekUntilMs = 0;
        window.__mockPlayer.classList.add('ad-showing');
        window.__mockVideo.currentTime = 5.0;
        window.__mockVideo._emit('seeking');
        window.__tubeguidePlayer._pollTelemetry();
        """)
        let adEvents = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        #expect(!adEvents.contains { if case .userScrub = $0 { return true }; return false })
        let adTelemetry = adEvents.compactMap { event -> PlayerTelemetry? in
            if case .telemetry(let t) = event { return t }
            return nil
        }.last
        #expect(adTelemetry?.isAdPlaying == true)

        // 5. Explicit `setMuted(false)` clears `temporarySponsorMuted` so audio always restores
        context.evaluateScript(WebPlayerScripts.makeTemporaryMuteJavaScript(muted: true))
        #expect(context.evaluateScript("window.__mockVideo.muted")?.toBool() == true)
        context.evaluateScript("window.__tubeguidePlayer.setMuted(false);")
        #expect(context.evaluateScript("window.__mockVideo.muted")?.toBool() == false)
    }

    @Test("Ad completion never emits ended, hidden .ytp-error does not false-trigger unavailable, 1080p Premium formatId is not clobbered, and captions disable never wedges")
    func adEndedHiddenErrorQualityFormatIdAndCaptionsDisable() throws {
        let context = try makeMockDOMContext()
        context.evaluateScript("""
        window.__mockPlayer.classList = {
          _set: {},
          add: function(c) { this._set[c] = true; },
          remove: function(c) { delete this._set[c]; },
          contains: function(c) { return Boolean(this._set[c]); }
        };
        window.__mockPlayer.getAvailableQualityData = function() {
          return [{ quality: 'hd1080', qualityLabel: '1080p60 Premium', isPlayable: true, formatId: 356 }];
        };
        window.__mockPlayer.getOption = function(m, k) {
          if (m === 'captions' && k === 'track') return window.__captionTrackObj;
          if (m === 'captions' && k === 'tracklist') return [{ languageCode: 'en' }];
          return null;
        };
        window.__mockPlayer.setOption = function(m, k, v) {
          if (m === 'captions' && k === 'track') window.__captionTrackObj = v;
        };
        window.__captionTrackObj = { languageCode: 'en' };
        var hiddenErrNode = { hidden: true, textContent: 'Old hidden error', closest: function() { return null; } };
        var staleCapBtn = {
          getAttribute: function(a) { return a === 'aria-pressed' ? 'true' : null; },
          click: function() {}
        };
        var origQS = document.querySelector;
        document.querySelector = function(sel) {
          if (sel === '.ytp-error') return hiddenErrNode;
          if (sel === '.ytp-subtitles-button') return staleCapBtn;
          return origQS(sel);
        };
        """)

        let scripts = WebPlayerScripts()
        context.evaluateScript(scripts.makeTelemetryAndControlBridgeScript())
        context.evaluateScript(scripts.makeQualityEnforcementScript(quality: .hd1080Premium))
        #expect(context.exception == nil)

        // 1. 1080p Premium with formatId uses setPlaybackQualityRange(3 args) WITHOUT clobbering via setPlaybackQuality!
        #expect(context.evaluateScript("window.__mockCalls.qualityRangeCalls.length")?.toInt32() == 1)
        #expect(context.evaluateScript("window.__mockCalls.qualityCalls.length")?.toInt32() == 0)

        // 2. Pre-roll ad ending MUST NOT emit `.ended` for the main video
        context.evaluateScript("""
        window.__postedMessages = [];
        window.__mockPlayer.classList.add('ad-showing');
        window.__mockVideo.ended = true;
        window.__mockVideo._emit('ended');
        window.__tubeguidePlayer._pollTelemetry();
        """)
        #expect(context.exception == nil)
        let adEndedEvents = try extractPostedMessages(from: context).compactMap {
            WebPlayerScripts.parseBridgeMessage($0)
        }
        #expect(!adEndedEvents.contains { if case .ended = $0 { return true }; return false })

        // 3. Hidden `.ytp-error` node while paused MUST NOT trigger `isUnavailable: true`
        context.evaluateScript("""
        window.__postedMessages = [];
        window.__mockPlayer.classList.remove('ad-showing');
        window.__mockVideo.ended = false;
        window.__mockVideo.paused = true;
        window.__tubeguidePlayer._pollTelemetry();
        """)
        #expect(context.exception == nil)
        let pausedTelemetry = try extractPostedMessages(from: context).compactMap { msg -> PlayerTelemetry? in
            if case .telemetry(let t) = WebPlayerScripts.parseBridgeMessage(msg) { return t }
            return nil
        }.last
        #expect(pausedTelemetry?.isUnavailable == false)

        // 4. Disabling captions via player API (`track = {}`) MUST report `isCaptionsEnabled == false`
        //    even when hidden `.ytp-subtitles-button` keeps stale `aria-pressed="true"`.
        context.evaluateScript("window.__postedMessages = []; window.__tubeguidePlayer.setCaptionsEnabled(false);")
        let disabledCapTelemetry = try extractPostedMessages(from: context).compactMap { msg -> PlayerTelemetry? in
            if case .telemetry(let t) = WebPlayerScripts.parseBridgeMessage(msg) { return t }
            return nil
        }.last
        #expect(disabledCapTelemetry?.isCaptionsEnabled == false)
    }

    private func extractPostedMessages(from context: JSContext) throws -> [[String: Any]] {
        let arrayValue = try #require(context.evaluateScript("window.__postedMessages"))
        let raw = arrayValue.toArray() ?? []
        return raw.compactMap { $0 as? [String: Any] }
    }
}
