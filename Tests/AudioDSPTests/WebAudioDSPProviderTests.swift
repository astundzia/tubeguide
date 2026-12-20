import Foundation
import JavaScriptCore
import Testing
import TubeGuideAudioDSP
import TubeGuideDomain

@Suite("WebAudioDSPProvider JavaScript Generation & Runtime")
struct WebAudioDSPProviderTests {
    private let provider = WebAudioDSPProvider()

    // MARK: - Structural Inspection Tests

    @Test("Injection script contains all 3 DSP stages, Web Audio nodes, and window.__tubeguideAudio API")
    func injectionScriptContainsAllThreeStages() {
        let script = provider.makeInjectionJavaScript(mode: .standardBroadcast)

        // Attachment & lifecycle
        #expect(script.contains("video.html5-main-video"))
        #expect(script.contains("AudioContext"))
        #expect(script.contains("createMediaElementSource"))
        #expect(script.contains("MutationObserver"))
        #expect(script.contains("audioCtx.resume"))

        // Stage 1: YouTube telemetry pre-gain
        #expect(script.contains("getStatsForNerds"))
        #expect(script.contains("contentLoudnessDb"))
        #expect(script.contains("preGainNode"))

        // Stage 2: Rolling 400ms/3000ms RMS follower (AudioWorkletNode + AnalyserNode fallback)
        #expect(script.contains("AudioWorkletNode"))
        #expect(script.contains("AudioWorkletProcessor"))
        #expect(script.contains("AnalyserNode"))
        #expect(script.contains("createAnalyser"))
        #expect(script.contains("400"))
        #expect(script.contains("3000"))

        // Stage 3: Two-stage DynamicsCompressorNode chain
        #expect(script.contains("DynamicsCompressorNode"))
        #expect(script.contains("createDynamicsCompressor"))
        #expect(script.contains("levelingCompressor"))
        #expect(script.contains("brickwallLimiter"))
        #expect(script.contains("audioCtx.destination"))

        // Public JS API
        #expect(script.contains("window.__tubeguideAudio"))
        #expect(script.contains("setMode"))
        #expect(script.contains("getTelemetry"))
        #expect(script.contains("applyCreatorPreGain"))
    }

    @Test("Mode update script embeds JSON-encoded AudioDSPProfile for every mode")
    func modeUpdateJavaScriptEncodesProfileJSON() throws {
        let decoder = JSONDecoder()

        for mode in AudioNormalizationMode.allCases {
            let js = provider.makeModeUpdateJavaScript(mode: mode)
            #expect(js.hasPrefix("window.__tubeguideAudio?.setMode("))
            #expect(js.hasSuffix(");"))

            let jsonStart = js.index(js.startIndex, offsetBy: "window.__tubeguideAudio?.setMode(".count)
            let jsonEnd = js.index(js.endIndex, offsetBy: -2)
            let jsonPayload = String(js[jsonStart..<jsonEnd])
            let decoded = try decoder.decode(AudioDSPProfile.self, from: Data(jsonPayload.utf8))
            #expect(decoded == AudioDSPProfile.profile(for: mode))
        }
    }

    // MARK: - Live JavaScriptCore Syntax & Behavioral Execution Tests

    @Test("Injection and mode-update scripts parse and execute with zero JS exceptions in WebKit JSC")
    func executesCleanlyInJavaScriptCoreForAllModes() throws {
        for mode in AudioNormalizationMode.allCases {
            let context = try makeMockBrowserContext()
            let script = provider.makeInjectionJavaScript(mode: mode)
            context.evaluateScript(script)

            #expect(context.exception == nil, "JS exception for mode \(mode): \(String(describing: context.exception))")

            let telemetryJSON = try #require(
                context.evaluateScript("JSON.stringify(window.__tubeguideAudio.getTelemetry())")?.toString()
            )
            let telemetry = try JSONDecoder().decode(AudioDSPTelemetry.self, from: Data(telemetryJSON.utf8))
            #expect(telemetry.mode == mode)
            #expect(telemetry.gainDb == 0.0)
            #expect(abs(telemetry.estimatedLUFS - AudioDSPProfile.profile(for: mode).targetLUFS) < 1e-6)
        }
    }

    @Test("Inline AudioWorkletProcessor source parses with valid syntax and processes audio quanta")
    func inlineAudioWorkletSourceIsValidAndProcessesQuanta() throws {
        let context = try makeMockBrowserContext()
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)

        let workletSource = try #require(
            context.evaluateScript("window.__tubeguideAudio._workletSource")?.toString()
        )
        #expect(workletSource.contains("AudioWorkletProcessor"))
        #expect(workletSource.contains("registerProcessor"))

        // Evaluate the extracted AudioWorkletProcessor code inside a mocked worklet scope
        let workletContext = try #require(JSContext())
        workletContext.evaluateScript("""
        var sampleRate = 48000;
        var registeredName = null;
        var RegisteredClass = null;
        var postedMessages = [];
        class AudioWorkletProcessor {
          constructor() {
            this.port = {
              onmessage: null,
              postMessage: function(msg) { postedMessages.push(msg); }
            };
          }
        }
        function registerProcessor(name, cls) {
          registeredName = name;
          RegisteredClass = cls;
        }
        """)
        workletContext.evaluateScript(workletSource)
        #expect(workletContext.exception == nil, "Worklet JS exception: \(String(describing: workletContext.exception))")

        let name = workletContext.evaluateScript("registeredName")?.toString()
        #expect(name == "tubeguide-loudness-processor")

        // Feed 25 render quanta (~66ms) of constant 0.1 amplitude (-20 dBFS) and verify telemetry message
        workletContext.evaluateScript("""
        var proc = new RegisteredClass({ processorOptions: { momentaryWindowMs: 400, shortTermWindowMs: 3000 } });
        var block = new Float32Array(128);
        for (var i = 0; i < 128; i++) block[i] = 0.1;
        for (var q = 0; q < 25; q++) {
          proc.process([[block]]);
        }
        """)
        #expect(workletContext.exception == nil)

        let messageCount = workletContext.evaluateScript("postedMessages.length")?.toInt32() ?? 0
        #expect(messageCount >= 1)
        let momentaryDb = workletContext.evaluateScript("postedMessages[0].momentaryRmsDbfs")?.toDouble() ?? -999
        #expect(abs(momentaryDb - (-20.0)) < 0.05)
    }

    @Test("Injection script is idempotent and never calls createMediaElementSource twice on the same video")
    func injectionIsIdempotent() throws {
        let context = try makeMockBrowserContext()
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)
        #expect(context.evaluateScript("globalThis.__mockStats.mediaElementSourceCalls")?.toInt32() == 1)

        // Re-inject with a different mode: should update mode without re-creating source node
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .lateNightBoost))
        #expect(context.exception == nil)
        #expect(context.evaluateScript("globalThis.__mockStats.mediaElementSourceCalls")?.toInt32() == 1)
        #expect(context.evaluateScript("window.__tubeguideAudio.getTelemetry().mode")?.toString() == "late_night_boost")
    }

    @Test("Runtime setMode and applyCreatorPreGain match Swift DSP math across all modes")
    func runtimeModeUpdatesAndPreGainParity() throws {
        let context = try makeMockBrowserContext()
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)

        // Quiet -24 LUFS creator -> +8.0 dB pre-gain in Standard Broadcast
        context.evaluateScript(provider.makeApplyPreGainJavaScript(contentLoudnessDb: -24.0))
        #expect(context.exception == nil)
        var gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - 8.0) < 1e-3)

        // Switch live to Late Night Boost (-14 LUFS) -> +10.0 dB pre-gain and tighter compressor params
        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .lateNightBoost))
        #expect(context.exception == nil)
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - 10.0) < 1e-3)
        let nightRatio = context.evaluateScript("globalThis.__mockStats.compressors[0].ratio.value")?.toDouble() ?? 0
        #expect(abs(nightRatio - 5.0) < 1e-6)
        let limiterThreshold = context.evaluateScript("globalThis.__mockStats.compressors[1].threshold.value")?.toDouble() ?? 0
        #expect(abs(limiterThreshold - (-1.0)) < 1e-6)

        // Switch to Attenuate Only -> quiet video clamped to 0 dB, loud -6 LUFS video attenuated to -10 dB
        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .attenuateOnly))
        #expect(context.exception == nil)
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - 0.0) < 1e-3)

        context.evaluateScript(provider.makeApplyPreGainJavaScript(contentLoudnessDb: -6.0))
        #expect(context.exception == nil)
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - (-10.0)) < 1e-3)

        // Switch to Off -> full bypass at 0 dB
        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .off))
        #expect(context.exception == nil)
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(gainDb == 0.0)
        #expect(context.evaluateScript("window.__tubeguideAudio.getTelemetry().mode")?.toString() == "off")
    }

    @Test("JS AnalyserNode fallback respects noise gate freeze, 1.5 dB/sec slew rate, and +12 dB cap")
    func runtimeAnalyserFallbackBehavior() throws {
        let context = try makeMockBrowserContext()
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)

        // Feed silence (0.0 amplitude, -120 dBFS < -50 dBFS noise gate)
        context.evaluateScript("""
        globalThis.__mockAudioAmplitude = 0.0;
        for (var i = 0; i < 20; i++) {
          window.__tubeguideAudio._sampleAnalyserFallback(0.1);
        }
        """)
        #expect(context.exception == nil)
        var gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(gainDb == 0.0)

        // Feed very quiet -40 dBFS signal (amplitude = 0.01) for 1 second -> slews by +1.5 dB
        context.evaluateScript("""
        globalThis.__mockAudioAmplitude = 0.01;
        for (var i = 0; i < 10; i++) {
          window.__tubeguideAudio._sampleAnalyserFallback(0.1);
        }
        """)
        #expect(context.exception == nil)
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - 1.5) < 0.05)

        // Continue feeding -40 dBFS signal for 15 seconds -> capped cleanly at +12.0 dB
        context.evaluateScript("""
        for (var i = 0; i < 150; i++) {
          window.__tubeguideAudio._sampleAnalyserFallback(0.1);
        }
        """)
        #expect(context.exception == nil)
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - 12.0) < 0.05)
    }

    @Test("YouTube getStatsForNerds telemetry automatically sets initial pre-gain")
    func youtubeStatsForNerdsAutoPreGain() throws {
        let context = try makeMockBrowserContext(
            videoId: "quietVid123",
            statsVolumeString: "100% / 100% (content loudness -10.0dB)"
        )
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)

        // -14 LUFS + (-10 dB) = -24 LUFS -> +8.0 dB makeup pre-gain toward -16 LUFS
        let gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - 8.0) < 1e-3)
    }

    @Test("Off mode skips AudioContext and createMediaElementSource until an active mode is enabled")
    func offModeDefersWebAudioBindingUntilEnabled() throws {
        let context = try makeMockBrowserContext()
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .off))
        #expect(context.exception == nil)

        #expect(context.evaluateScript("globalThis.__mockStats.audioContextCalls")?.toInt32() == 0)
        #expect(context.evaluateScript("globalThis.__mockStats.mediaElementSourceCalls")?.toInt32() == 0)
        // Only the 1000ms telemetry timer may run; the 50ms analyser timer must NOT be active in .off mode.
        #expect(context.evaluateScript("globalThis.__mockStats.activeTimers.filter(function(t){ return t.ms === 50; }).length")?.toInt32() == 0)

        // Enabling an active mode lazily binds AudioContext + createMediaElementSource once.
        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)
        #expect(context.evaluateScript("globalThis.__mockStats.audioContextCalls")?.toInt32() == 1)
        #expect(context.evaluateScript("globalThis.__mockStats.mediaElementSourceCalls")?.toInt32() == 1)
        #expect(context.evaluateScript("globalThis.__mockStats.activeTimers.filter(function(t){ return t.ms === 50; }).length")?.toInt32() == 1)

        // Returning to .off stops the 50ms analyser timer cleanly without creating another source node.
        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .off))
        #expect(context.exception == nil)
        #expect(context.evaluateScript("globalThis.__mockStats.mediaElementSourceCalls")?.toInt32() == 1)
        #expect(context.evaluateScript("globalThis.__mockStats.activeTimers.filter(function(t){ return t.ms === 50; }).length")?.toInt32() == 0)
    }

    @Test("Suspended and interrupted AudioContext resumes on play, playing, statechange, and user gestures")
    func suspendedAndInterruptedAudioContextResumes() throws {
        let context = try makeMockBrowserContext(initialAudioContextState: "suspended")
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)
        // Initial attach calls resume() immediately when AudioContext starts suspended.
        #expect((context.evaluateScript("globalThis.__mockStats.resumeCalls")?.toInt32() ?? 0) >= 1)

        // Simulate WebKit transitioning AudioContext to 'interrupted' (sleep/wake or AirPlay route switch).
        context.evaluateScript("""
        globalThis.__mockAudioCtx.state = 'interrupted';
        globalThis.__mockStats.resumeCalls = 0;
        globalThis.__mockAudioCtx._emit('statechange');
        """)
        #expect(context.exception == nil)
        #expect(context.evaluateScript("globalThis.__mockStats.resumeCalls")?.toInt32() == 1)
        #expect(context.evaluateScript("globalThis.__mockAudioCtx.state")?.toString() == "running")

        // Simulate suspended AudioContext resuming on video 'play' and 'playing' and document 'pointerdown'.
        context.evaluateScript("""
        globalThis.__mockAudioCtx.state = 'suspended';
        globalThis.__mockStats.resumeCalls = 0;
        globalThis.__mockVideo.listeners['play']();
        """)
        #expect(context.evaluateScript("globalThis.__mockStats.resumeCalls")?.toInt32() == 1)

        context.evaluateScript("""
        globalThis.__mockAudioCtx.state = 'suspended';
        globalThis.__mockStats.resumeCalls = 0;
        globalThis.__mockVideo.listeners['playing']();
        """)
        #expect(context.evaluateScript("globalThis.__mockStats.resumeCalls")?.toInt32() == 1)

        context.evaluateScript("""
        globalThis.__mockAudioCtx.state = 'suspended';
        globalThis.__mockStats.resumeCalls = 0;
        globalThis.__mockDocListeners['pointerdown'][0]();
        """)
        #expect(context.evaluateScript("globalThis.__mockStats.resumeCalls")?.toInt32() == 1)
    }

    @Test("Attenuate-Only AGC never boosts quiet passages when preGainDb < 0")
    func attenuateOnlyAgcNeverBoostsQuietPassagesAfterPreGain() throws {
        let context = try makeMockBrowserContext()
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .attenuateOnly))
        #expect(context.exception == nil)

        // Loud -8 LUFS track receives Stage 1 attenuation preGainDb = -8.0 dB toward -16 LUFS.
        context.evaluateScript(provider.makeApplyPreGainJavaScript(contentLoudnessDb: -8.0))
        #expect(context.exception == nil)
        var gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? 999
        #expect(abs(gainDb - (-8.0)) < 1e-3)

        // Quiet passage (-32 dBFS post-preGainNode) over 10 seconds must NEVER raise total gain above -8.0 dB.
        context.evaluateScript("""
        for (var i = 0; i < 20; i++) {
          window.__tubeguideAudio._stepAGC(-32.0, -32.0, 0.5);
        }
        """)
        #expect(context.exception == nil)
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? 999
        #expect(abs(gainDb - (-8.0)) < 1e-3)

        // Switching from Standard Broadcast with positive AGC boost to Attenuate-Only clamps AGC <= 0.
        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .standardBroadcast))
        context.evaluateScript("""
        for (var i = 0; i < 10; i++) {
          window.__tubeguideAudio._stepAGC(-30.0, -30.0, 0.5);
        }
        """)
        let boostedInStandard = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(boostedInStandard > -8.0)

        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .attenuateOnly))
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? 999
        #expect(abs(gainDb - (-8.0)) < 1e-3)
    }

    @Test("getPlayerResponse loudness fallback avoids double-attenuation and yields to later getStatsForNerds")
    func playerResponseLoudnessFallbackPreventsDoubleAttenuation() throws {
        let context = try makeMockBrowserContext(videoId: "loudVid999", statsVolumeString: nil)
        context.evaluateScript("""
        globalThis.__mockPlayer.getPlayerResponse = function() {
          return { playerConfig: { audioConfig: { loudnessDb: 6.0 } } };
        };
        """)
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)

        // YouTube already attenuated +6 dB down to -14 LUFS, so Stage 1 pre-gain toward -16 LUFS must be -2.0 dB (NOT -8.0 dB).
        var gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - (-2.0)) < 1e-3)

        // When getStatsForNerds later populates with an authoritative reading, it supersedes the fallback.
        context.evaluateScript("""
        globalThis.__mockPlayer.getStatsForNerds = function() {
          return { volume: "100% / 100% (content loudness -6.0dB)" };
        };
        window.__tubeguideAudio.pollYouTubeTelemetry();
        """)
        #expect(context.exception == nil)
        // -14 + (-6) = -20 LUFS -> +4.0 dB pre-gain toward -16 LUFS.
        gainDb = context.evaluateScript("window.__tubeguideAudio.getTelemetry().gainDb")?.toDouble() ?? -999
        #expect(abs(gainDb - 4.0) < 1e-3)
    }

    @Test("Master output volume scales post-limiter gain without attenuating video input or fighting AGC")
    func masterOutputVolumeScalesPostLimiterGain() throws {
        // 1. Setting volume while in .off mode remembers the level without creating AudioContext,
        // then applies it cleanly when normalization is lazily enabled.
        let context = try makeMockBrowserContext()
        context.evaluateScript(provider.makeInjectionJavaScript(mode: .off))
        #expect(context.exception == nil)
        #expect(context.evaluateScript("window.__tubeguideAudio.isGraphAttached()")?.toBool() == false)

        context.evaluateScript("window.__tubeguideAudio.setOutputVolume(0.35);")
        #expect(context.exception == nil)
        #expect(context.evaluateScript("globalThis.__mockStats.audioContextCalls")?.toInt32() == 0)
        let storedOff = context.evaluateScript("window.__tubeguideAudio.getOutputVolume()")?.toDouble() ?? -1
        #expect(abs(storedOff - 0.35) < 1e-6)

        // Enable Standard Broadcast -> AudioContext attaches, video.volume resets to 1.0, masterVolumeNode gets 0.35.
        context.evaluateScript("globalThis.__mockVideo.volume = 0.35;")
        context.evaluateScript(provider.makeModeUpdateJavaScript(mode: .standardBroadcast))
        #expect(context.exception == nil)
        #expect(context.evaluateScript("window.__tubeguideAudio.isGraphAttached()")?.toBool() == true)
        #expect(abs((context.evaluateScript("globalThis.__mockVideo.volume")?.toDouble() ?? -1) - 1.0) < 1e-6)

        // Master volume node is the 4th gain node (preGain, agcGain, bypassGain, masterVolume, silentSink).
        let masterGainBefore = context.evaluateScript("globalThis.__mockStats.gains[3].gain.value")?.toDouble() ?? -1
        #expect(abs(masterGainBefore - 0.35) < 1e-6)

        // Updating output volume live updates masterVolumeNode without changing video.volume or AGC gain.
        context.evaluateScript("window.__tubeguideAudio.setOutputVolume(0.8);")
        #expect(context.exception == nil)
        let masterGainAfter = context.evaluateScript("globalThis.__mockStats.gains[3].gain.value")?.toDouble() ?? -1
        #expect(abs(masterGainAfter - 0.8) < 1e-6)
        #expect(abs((context.evaluateScript("globalThis.__mockVideo.volume")?.toDouble() ?? -1) - 1.0) < 1e-6)
    }

    // MARK: - Mock Browser / Web Audio JSContext Helper

    private func makeMockBrowserContext(
        videoId: String = "testVid001",
        statsVolumeString: String? = nil,
        initialAudioContextState: String = "running"
    ) throws -> JSContext {
        let context = try #require(JSContext())
        let escapedStats = statsVolumeString.map { "\"\($0)\"" } ?? "null"

        context.evaluateScript("""
        var window = globalThis;
        globalThis.__mockAudioAmplitude = 0.0;
        globalThis.__mockDocListeners = {};
        globalThis.__mockAudioCtx = null;
        globalThis.__mockNextTimerId = 1;
        globalThis.__mockStats = {
          audioContextCalls: 0,
          mediaElementSourceCalls: 0,
          resumeCalls: 0,
          activeTimers: [],
          compressors: [],
          gains: []
        };

        function makeParam(initial) {
          return {
            value: initial,
            setTargetAtTime: function(v) { this.value = v; }
          };
        }

        function makeNode(kind) {
          return {
            kind: kind,
            connections: [],
            connect: function(dest) { this.connections.push(dest); return dest; },
            disconnect: function() { this.connections = []; }
          };
        }

        var mockVideo = {
          paused: false,
          isConnected: true,
          listeners: {},
          addEventListener: function(name, fn) { this.listeners[name] = fn; }
        };
        globalThis.__mockVideo = mockVideo;

        var mockPlayer = {
          getVideoData: function() { return { video_id: "\(videoId)" }; },
          getStatsForNerds: function() {
            return \(escapedStats) ? { volume: \(escapedStats) } : {};
          }
        };
        globalThis.__mockPlayer = mockPlayer;

        globalThis.document = {
          documentElement: {},
          querySelector: function(sel) {
            if (sel === 'video.html5-main-video' || sel === 'video') return mockVideo;
            if (sel === '.html5-video-player') return mockPlayer;
            return null;
          },
          getElementById: function(id) {
            if (id === 'movie_player') return mockPlayer;
            return null;
          },
          addEventListener: function(name, fn) {
            if (!globalThis.__mockDocListeners[name]) globalThis.__mockDocListeners[name] = [];
            globalThis.__mockDocListeners[name].push(fn);
          }
        };

        window.addEventListener = function() {};
        globalThis.setInterval = function(fn, ms) {
          var id = globalThis.__mockNextTimerId++;
          globalThis.__mockStats.activeTimers.push({ id: id, fn: fn, ms: ms });
          return id;
        };
        globalThis.clearInterval = function(id) {
          globalThis.__mockStats.activeTimers = globalThis.__mockStats.activeTimers.filter(function(t) { return t.id !== id; });
        };

        globalThis.MutationObserver = function(cb) {
          this.cb = cb;
          this.observe = function() {};
          this.disconnect = function() {};
        };

        globalThis.AudioContext = function() {
          globalThis.__mockStats.audioContextCalls++;
          globalThis.__mockAudioCtx = this;
          this.state = '\(initialAudioContextState)';
          this.currentTime = 0;
          this.destination = makeNode('destination');
          this._listeners = {};
          this.addEventListener = function(name, fn) {
            if (!this._listeners[name]) this._listeners[name] = [];
            this._listeners[name].push(fn);
          };
          this._emit = function(name) {
            var list = this._listeners[name] || [];
            for (var i = 0; i < list.length; i++) list[i]();
          };
          this.resume = function() {
            globalThis.__mockStats.resumeCalls++;
            this.state = 'running';
            return { catch: function() {} };
          };
          this.createMediaElementSource = function() {
            globalThis.__mockStats.mediaElementSourceCalls++;
            return makeNode('mediaElementSource');
          };
          this.createGain = function() {
            var node = makeNode('gain');
            node.gain = makeParam(1.0);
            globalThis.__mockStats.gains.push(node);
            return node;
          };
          this.createDynamicsCompressor = function() {
            var node = makeNode('compressor');
            node.threshold = makeParam(-24.0);
            node.knee = makeParam(30.0);
            node.ratio = makeParam(12.0);
            node.attack = makeParam(0.003);
            node.release = makeParam(0.25);
            globalThis.__mockStats.compressors.push(node);
            return node;
          };
          this.createAnalyser = function() {
            var node = makeNode('analyser');
            node.fftSize = 2048;
            node.getFloatTimeDomainData = function(buf) {
              var amp = globalThis.__mockAudioAmplitude || 0.0;
              for (var i = 0; i < buf.length; i++) {
                buf[i] = amp;
              }
            };
            return node;
          };
        };
        """)
        #expect(context.exception == nil, "Mock setup error: \(String(describing: context.exception))")
        return context
    }

    @Test("WebAudioDSPProvider teardown blocks post-teardown ticks and sanitizes NaN audio samples")
    func teardownPreventsResurrectionAndSanitizesNaN() throws {
        let provider = WebAudioDSPProvider()
        let script = provider.makeInjectionJavaScript(mode: .standardBroadcast)
        #expect(script.contains("Number.isFinite(s)"))
        #expect(script.contains("isTornDown"))

        let context = try makeMockBrowserContext()
        context.evaluateScript(script)
        #expect(context.exception == nil)

        context.evaluateScript("window.__tubeguideAudio.teardown();")
        let beforeAttach = context.evaluateScript("globalThis.__mockStats.mediaElementSourceCalls")!.toInt32()
        context.evaluateScript("window.__tubeguideAudio.attach(); window.__tubeguideAudio._stepAGC(NaN, NaN, 0.1);")
        let afterAttach = context.evaluateScript("globalThis.__mockStats.mediaElementSourceCalls")!.toInt32()
        #expect(afterAttach == beforeAttach)
        #expect(context.evaluateScript("globalThis.__mockStats.activeTimers.length")!.toInt32() == 0)
        #expect(context.exception == nil)
    }
}
