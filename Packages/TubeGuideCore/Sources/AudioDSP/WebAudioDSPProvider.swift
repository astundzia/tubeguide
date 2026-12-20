import Foundation
import TubeGuideDomain

/// Generates the macOS `WKWebView` Web Audio 3-stage real-time loudness normalization injection script
/// and runtime mode-update scripts per Section 6.3 of the TubeGuide Technical Specification.
public struct WebAudioDSPProvider: AudioDSPProviding, Sendable {
    public init() {}

    /// Returns the `AudioDSPProfile` corresponding to `mode`.
    public func profile(for mode: AudioNormalizationMode) -> AudioDSPProfile {
        AudioDSPProfile.profile(for: mode)
    }

    /// Deterministically JSON-encodes the `AudioDSPProfile` for `mode` with sorted keys.
    public func encodedProfileJSON(for mode: AudioNormalizationMode) -> String {
        Self.encodeJSON(AudioDSPProfile.profile(for: mode))
    }

    /// Generates an idempotent JavaScript snippet that updates the active normalization profile in-place.
    public func makeModeUpdateJavaScript(mode: AudioNormalizationMode) -> String {
        let profileJSON = encodedProfileJSON(for: mode)
        return "window.__tubeguideAudio?.setMode(\(profileJSON));"
    }

    /// Generates a JavaScript snippet that applies explicit Stage 1 creator pre-gain telemetry (in LUFS).
    public func makeApplyPreGainJavaScript(contentLoudnessDb: Double) -> String {
        let safeValue = contentLoudnessDb.isFinite ? contentLoudnessDb : 0.0
        return "window.__tubeguideAudio?.applyCreatorPreGain(\(safeValue));"
    }

    /// Generates a JavaScript snippet returning the current `{ gainDb, estimatedLUFS, mode }` telemetry snapshot.
    public func makeTelemetryQueryJavaScript() -> String {
        "window.__tubeguideAudio?.getTelemetry();"
    }

    /// Generates the self-contained, idempotent 3-stage Web Audio loudness normalizer script for `WKWebView`.
    ///
    /// Stages implemented:
    /// 1. YouTube telemetry pre-gain (`player.getStatsForNerds()` / `contentLoudnessDb` -> `preGainNode`).
    /// 2. Rolling `400ms` momentary & `3000ms` short-term RMS follower via inline Blob `AudioWorkletNode`
    ///    with automatic `AnalyserNode` fallback, slewed at `1.5 dB/sec`, gated at `-50 dBFS`, capped at `+12 dB`.
    /// 3. Two-stage `DynamicsCompressorNode` chain (leveling compressor + `-1.0 dB` brickwall true-peak limiter)
    ///    routed into `audioCtx.destination`.
    public func makeInjectionJavaScript(mode: AudioNormalizationMode) -> String {
        let initialProfileJSON = encodedProfileJSON(for: mode)
        let allProfilesMap: [String: AudioDSPProfile] = Dictionary(
            uniqueKeysWithValues: AudioNormalizationMode.allCases.map { ($0.rawValue, AudioDSPProfile.profile(for: $0)) }
        )
        let allProfilesJSON = Self.encodeJSON(allProfilesMap)

        return """
        (function() {
          'use strict';

          const INITIAL_PROFILE = \(initialProfileJSON);
          const DEFAULT_PROFILES = \(allProfilesJSON);
          const SILENCE_FLOOR_DBFS = -120.0;
          const YOUTUBE_REFERENCE_LUFS = -14.0;
          const METER_POLL_INTERVAL_MS = 50;
          const STATS_POLL_INTERVAL_MS = 1000;

          if (window.__tubeguideAudio && window.__tubeguideAudio.__installed) {
            window.__tubeguideAudio.setMode(INITIAL_PROFILE);
            if (typeof window.__tubeguideAudio.attach === 'function') {
              window.__tubeguideAudio.attach();
            }
            return;
          }

          function clamp(value, minVal, maxVal) {
            if (minVal > maxVal) return maxVal;
            return Math.min(maxVal, Math.max(minVal, value));
          }

          function dbToLinear(db) {
            if (!Number.isFinite(db)) return 1.0;
            return Math.pow(10, db / 20);
          }

          function linearToDb(linear) {
            if (!Number.isFinite(linear) || linear <= 1e-6) return SILENCE_FLOOR_DBFS;
            return Math.max(SILENCE_FLOOR_DBFS, 20 * Math.log10(linear));
          }

          function normalizeProfile(input) {
            if (typeof input === 'string' && DEFAULT_PROFILES[input]) {
              return JSON.parse(JSON.stringify(DEFAULT_PROFILES[input]));
            }
            const baseMode = (input && typeof input.mode === 'string' && DEFAULT_PROFILES[input.mode])
              ? input.mode
              : 'standard_broadcast';
            const base = JSON.parse(JSON.stringify(DEFAULT_PROFILES[baseMode]));
            if (!input || typeof input !== 'object') {
              return base;
            }
            const merged = Object.assign(base, input);
            if (input.levelingCompressor && typeof input.levelingCompressor === 'object') {
              merged.levelingCompressor = Object.assign(
                {},
                DEFAULT_PROFILES[baseMode].levelingCompressor,
                input.levelingCompressor
              );
            }
            if (input.brickwallLimiter && typeof input.brickwallLimiter === 'object') {
              merged.brickwallLimiter = Object.assign(
                {},
                DEFAULT_PROFILES[baseMode].brickwallLimiter,
                input.brickwallLimiter
              );
            }
            return merged;
          }

          // Inline AudioWorkletProcessor implementing rolling 400ms momentary & 3000ms short-term RMS metering.
          const WORKLET_PROCESSOR_NAME = 'tubeguide-loudness-processor';
          const WORKLET_PROCESSOR_SOURCE = [
            'class TubeGuideLoudnessProcessor extends AudioWorkletProcessor {',
            '  constructor(options) {',
            '    super();',
            '    const cfg = (options && options.processorOptions) || {};',
            '    const sr = typeof sampleRate === "number" && sampleRate > 0 ? sampleRate : 48000;',
            '    const momentarySec = (cfg.momentaryWindowMs || 400) / 1000;',
            '    const shortTermSec = (cfg.shortTermWindowMs || 3000) / 1000;',
            '    const quantumSec = 128 / sr;',
            '    this.momentaryCapacity = Math.max(1, Math.round(momentarySec / quantumSec));',
            '    this.shortTermCapacity = Math.max(1, Math.round(shortTermSec / quantumSec));',
            '    this.momentaryRing = new Float64Array(this.momentaryCapacity);',
            '    this.shortTermRing = new Float64Array(this.shortTermCapacity);',
            '    this.momentaryIndex = 0;',
            '    this.shortTermIndex = 0;',
            '    this.momentaryCount = 0;',
            '    this.shortTermCount = 0;',
            '    this.momentarySum = 0;',
            '    this.shortTermSum = 0;',
            '    this.reportEveryBlocks = Math.max(1, Math.round(0.05 / quantumSec));',
            '    this.blocksSinceReport = 0;',
            '    this.elapsedSecSinceReport = 0;',
            '    this.resyncCounter = 0;',
            '    this.port.onmessage = (event) => {',
            '      if (event && event.data && event.data.type === "reset") {',
            '        this.momentaryRing.fill(0);',
            '        this.shortTermRing.fill(0);',
            '        this.momentaryIndex = 0;',
            '        this.shortTermIndex = 0;',
            '        this.momentaryCount = 0;',
            '        this.shortTermCount = 0;',
            '        this.momentarySum = 0;',
            '        this.shortTermSum = 0;',
            '      }',
            '    };',
            '  }',
            '  process(inputs) {',
            '    const input = inputs && inputs[0];',
            '    const sr = typeof sampleRate === "number" && sampleRate > 0 ? sampleRate : 48000;',
            '    let blockMeanSq = 0;',
            '    let blockFrames = 128;',
            '    if (input && input.length > 0 && input[0] && input[0].length > 0) {',
            '      blockFrames = input[0].length;',
            '      let totalSq = 0;',
            '      let totalSamples = 0;',
            '      for (let ch = 0; ch < input.length; ch++) {',
            '        const channelData = input[ch];',
            '        if (!channelData) continue;',
            '        for (let i = 0; i < channelData.length; i++) {',
            '          const raw = channelData[i];',
            '          if (!Number.isFinite(raw)) continue;',
            '          const s = raw > 16 ? 16 : (raw < -16 ? -16 : raw);',
            '          totalSq += s * s;',
            '          totalSamples++;',
            '        }',
            '      }',
            '      blockMeanSq = totalSamples > 0 ? (totalSq / totalSamples) : 0;',
            '      if (!Number.isFinite(blockMeanSq)) blockMeanSq = 0;',
            '    }',
            '    if (this.momentaryCount >= this.momentaryCapacity) {',
            '      this.momentarySum -= this.momentaryRing[this.momentaryIndex];',
            '    } else {',
            '      this.momentaryCount++;',
            '    }',
            '    this.momentaryRing[this.momentaryIndex] = blockMeanSq;',
            '    this.momentarySum += blockMeanSq;',
            '    this.momentaryIndex = (this.momentaryIndex + 1) % this.momentaryCapacity;',
            '    if (this.shortTermCount >= this.shortTermCapacity) {',
            '      this.shortTermSum -= this.shortTermRing[this.shortTermIndex];',
            '    } else {',
            '      this.shortTermCount++;',
            '    }',
            '    this.shortTermRing[this.shortTermIndex] = blockMeanSq;',
            '    this.shortTermSum += blockMeanSq;',
            '    this.shortTermIndex = (this.shortTermIndex + 1) % this.shortTermCapacity;',
            '    this.resyncCounter++;',
            '    if (this.resyncCounter >= 2000) {',
            '      this.resyncCounter = 0;',
            '      let mSum = 0;',
            '      for (let i = 0; i < this.momentaryCount; i++) mSum += this.momentaryRing[i];',
            '      let sSum = 0;',
            '      for (let i = 0; i < this.shortTermCount; i++) sSum += this.shortTermRing[i];',
            '      this.momentarySum = mSum;',
            '      this.shortTermSum = sSum;',
            '    }',
            '    this.blocksSinceReport++;',
            '    this.elapsedSecSinceReport += blockFrames / sr;',
            '    if (this.blocksSinceReport >= this.reportEveryBlocks) {',
            '      const mRms = Math.sqrt(Math.max(0, this.momentarySum / Math.max(1, this.momentaryCount)));',
            '      const sRms = Math.sqrt(Math.max(0, this.shortTermSum / Math.max(1, this.shortTermCount)));',
            '      const mDbfs = mRms > 1e-6 ? Math.max(-120, 20 * Math.log10(mRms)) : -120;',
            '      const sDbfs = sRms > 1e-6 ? Math.max(-120, 20 * Math.log10(sRms)) : -120;',
            '      this.port.postMessage({',
            '        momentaryRmsDbfs: mDbfs,',
            '        shortTermRmsDbfs: sDbfs,',
            '        deltaTimeSec: this.elapsedSecSinceReport',
            '      });',
            '      this.blocksSinceReport = 0;',
            '      this.elapsedSecSinceReport = 0;',
            '    }',
            '    return true;',
            '  }',
            '}',
            'registerProcessor("tubeguide-loudness-processor", TubeGuideLoudnessProcessor);'
          ].join('\\n');

          let profile = normalizeProfile(INITIAL_PROFILE);
          let audioCtx = null;
          let activeVideo = null;
          let activeSource = null;
          let preGainNode = null;
          let agcGainNode = null;
          let bypassGainNode = null;
          let masterVolumeNode = null;
          let levelingCompressor = null;
          let brickwallLimiter = null;
          let analyserNode = null;
          let analyserBuffer = null;
          let workletNode = null;
          let silentSinkNode = null;
          let workletLoadAttempted = false;
          let workletActive = false;
          let analyserTimerId = null;
          let statsTimerId = null;
          let mutationObserver = null;

          const sourceNodeMap = typeof WeakMap === 'function' ? new WeakMap() : null;
          const listenerBoundMap = typeof WeakMap === 'function' ? new WeakMap() : null;

          let preGainDb = 0.0;
          let agcGainDb = 0.0;
          let outputVolume = 1.0;
          let isTornDown = false;
          let lastContentLoudnessDb = null;
          let lastEstimatedLUFS = profile.targetLUFS;
          let hasMeasuredLoudness = false;
          let lastVideoId = null;
          let lastPreGainVideoId = null;
          let lastPreGainSource = null;

          let momentarySamples = [];
          let shortTermSamples = [];
          let momentaryDurationSec = 0.0;
          let shortTermDurationSec = 0.0;

          function resetRollingWindows() {
            momentarySamples = [];
            shortTermSamples = [];
            momentaryDurationSec = 0.0;
            shortTermDurationSec = 0.0;
            if (workletNode && workletNode.port && typeof workletNode.port.postMessage === 'function') {
              try {
                workletNode.port.postMessage({ type: 'reset' });
              } catch (_) {}
            }
          }

          function setAudioParam(param, value, timeConstant) {
            if (!param || !Number.isFinite(value)) return;
            try {
              if (audioCtx && typeof param.setTargetAtTime === 'function' && typeof audioCtx.currentTime === 'number') {
                param.setTargetAtTime(value, audioCtx.currentTime, timeConstant);
              } else {
                param.value = value;
              }
            } catch (_) {
              try {
                param.value = value;
              } catch (__) {}
            }
          }

          function applyCompressorParams(node, config) {
            if (!node || !config) return;
            const enabled = Boolean(config.enabled);
            setAudioParam(node.threshold, clamp(enabled ? config.threshold : 0.0, -100.0, 0.0), 0.015);
            setAudioParam(node.knee, clamp(enabled ? config.knee : 0.0, 0.0, 40.0), 0.015);
            setAudioParam(node.ratio, clamp(enabled ? config.ratio : 1.0, 1.0, 20.0), 0.015);
            setAudioParam(node.attack, clamp(config.attack, 0.0, 1.0), 0.015);
            setAudioParam(node.release, clamp(config.release, 0.0, 1.0), 0.015);
          }

          function applyGainNodes(timeConstant) {
            const tc = typeof timeConstant === 'number' ? timeConstant : 0.025;
            setAudioParam(masterVolumeNode && masterVolumeNode.gain, outputVolume, Math.min(tc, 0.02));
            if (!profile.enabled) {
              setAudioParam(preGainNode && preGainNode.gain, 1.0, tc);
              setAudioParam(agcGainNode && agcGainNode.gain, 1.0, tc);
              setAudioParam(bypassGainNode && bypassGainNode.gain, 1.0, tc);
              return;
            }
            setAudioParam(preGainNode && preGainNode.gain, dbToLinear(preGainDb), tc);
            setAudioParam(agcGainNode && agcGainNode.gain, dbToLinear(agcGainDb), tc);
          }

          function setOutputVolume(level) {
            const parsed = Number(level);
            if (!Number.isFinite(parsed)) return outputVolume;
            outputVolume = clamp(parsed, 0.0, 1.0);
            if (masterVolumeNode) {
              setAudioParam(masterVolumeNode.gain, outputVolume, 0.015);
            }
            if (audioCtx && activeSource && activeVideo) {
              try {
                activeVideo.volume = 1.0;
              } catch (_) {}
            }
            return outputVolume;
          }

          function getOutputVolume() {
            return outputVolume;
          }

          function isGraphAttached() {
            return Boolean(audioCtx && activeSource);
          }

          function safeDisconnect(node) {
            if (!node || typeof node.disconnect !== 'function') return;
            try {
              node.disconnect();
            } catch (_) {}
          }

          function wireGraph() {
            if (!audioCtx || !activeSource) return;

            safeDisconnect(activeSource);
            safeDisconnect(preGainNode);
            safeDisconnect(agcGainNode);
            safeDisconnect(levelingCompressor);
            safeDisconnect(brickwallLimiter);
            safeDisconnect(bypassGainNode);
            safeDisconnect(masterVolumeNode);
            safeDisconnect(analyserNode);
            safeDisconnect(workletNode);
            safeDisconnect(silentSinkNode);

            const outputSink = masterVolumeNode || audioCtx.destination;
            if (masterVolumeNode) {
              masterVolumeNode.connect(audioCtx.destination);
            }

            if (!profile.enabled) {
              activeSource.connect(bypassGainNode);
              bypassGainNode.connect(outputSink);
              applyGainNodes(0.015);
              return;
            }

            // Stage 1 -> Stage 2
            activeSource.connect(preGainNode);
            preGainNode.connect(agcGainNode);

            // Feed-forward loudness meter tap (post-preGain, pre-AGC)
            if (workletActive && workletNode) {
              preGainNode.connect(workletNode);
              workletNode.connect(silentSinkNode);
              silentSinkNode.connect(audioCtx.destination);
            } else if (analyserNode) {
              preGainNode.connect(analyserNode);
            }

            // Stage 3: Two-stage DynamicsCompressorNode chain (leveling + brickwall true-peak limiter)
            applyCompressorParams(levelingCompressor, profile.levelingCompressor);
            applyCompressorParams(brickwallLimiter, profile.brickwallLimiter);

            const useLeveling = Boolean(profile.levelingCompressor && profile.levelingCompressor.enabled);
            const useLimiter = Boolean(profile.brickwallLimiter && profile.brickwallLimiter.enabled);

            if (useLeveling && useLimiter) {
              agcGainNode.connect(levelingCompressor);
              levelingCompressor.connect(brickwallLimiter);
              brickwallLimiter.connect(outputSink);
            } else if (useLeveling) {
              agcGainNode.connect(levelingCompressor);
              levelingCompressor.connect(outputSink);
            } else if (useLimiter) {
              agcGainNode.connect(brickwallLimiter);
              brickwallLimiter.connect(outputSink);
            } else {
              agcGainNode.connect(outputSink);
            }

            applyGainNodes(0.02);
          }

          function stepAGC(momentaryRmsDbfs, shortTermRmsDbfs, deltaTimeSec) {
            if (!profile.enabled) {
              preGainDb = 0.0;
              agcGainDb = 0.0;
              lastEstimatedLUFS = profile.targetLUFS;
              applyGainNodes(0.02);
              return 0.0;
            }

            const totalUpper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0;
            const totalLower = typeof profile.minGainDb === 'number' ? profile.minGainDb : -18.0;
            const agcUpper = profile.allowBoost
              ? (totalUpper - preGainDb)
              : Math.min(0.0, totalUpper - preGainDb);
            const agcLower = totalLower - preGainDb;

            if (!Number.isFinite(deltaTimeSec) || deltaTimeSec <= 0) {
              agcGainDb = clamp(agcGainDb, agcLower, agcUpper);
              applyGainNodes(0.02);
              return preGainDb + agcGainDb;
            }

            const momentary = Number.isFinite(momentaryRmsDbfs) ? momentaryRmsDbfs : SILENCE_FLOOR_DBFS;
            const shortTerm = Number.isFinite(shortTermRmsDbfs) ? shortTermRmsDbfs : SILENCE_FLOOR_DBFS;

            // Noise gate: freeze upward gain when input falls below -50 dBFS so silence never boosts hiss.
            if (momentary < profile.noiseGateDbfs) {
              if (shortTerm < profile.noiseGateDbfs) {
                agcGainDb = clamp(agcGainDb, agcLower, agcUpper);
                applyGainNodes(0.03);
                return preGainDb + agcGainDb;
              }
              const tailTarget = clamp(profile.targetLUFS - shortTerm, agcLower, agcUpper);
              if (tailTarget >= agcGainDb) {
                agcGainDb = clamp(agcGainDb, agcLower, agcUpper);
                applyGainNodes(0.03);
                return preGainDb + agcGainDb;
              }
              const maxStep = profile.slewDbPerSec * deltaTimeSec;
              agcGainDb = clamp(Math.max(tailTarget, agcGainDb - maxStep), agcLower, agcUpper);
              applyGainNodes(0.03);
              return preGainDb + agcGainDb;
            }

            let effectiveRms;
            if (shortTerm < profile.noiseGateDbfs) {
              effectiveRms = momentary;
            } else if (momentary > shortTerm) {
              effectiveRms = momentary;
            } else {
              effectiveRms = (0.75 * shortTerm) + (0.25 * momentary);
            }

            const rawTargetAgc = profile.targetLUFS - effectiveRms;
            const clampedTargetAgc = clamp(rawTargetAgc, agcLower, agcUpper);

            const maxStep = profile.slewDbPerSec * deltaTimeSec;
            const delta = clampedTargetAgc - agcGainDb;
            if (delta > maxStep) {
              agcGainDb += maxStep;
            } else if (delta < -maxStep) {
              agcGainDb -= maxStep;
            } else {
              agcGainDb = clampedTargetAgc;
            }
            agcGainDb = clamp(agcGainDb, agcLower, agcUpper);
            lastEstimatedLUFS = effectiveRms + agcGainDb;
            hasMeasuredLoudness = true;

            applyGainNodes(0.03);
            return preGainDb + agcGainDb;
          }

          // Stage 2 fallback: AnalyserNode rolling 400ms momentary & 3000ms short-term RMS meter.
          function computeWindowRmsDbfs(entries) {
            let weightedEnergy = 0.0;
            let totalDuration = 0.0;
            for (let i = 0; i < entries.length; i++) {
              weightedEnergy += entries[i].meanSq * entries[i].dt;
              totalDuration += entries[i].dt;
            }
            if (totalDuration <= 0) return SILENCE_FLOOR_DBFS;
            return linearToDb(Math.sqrt(weightedEnergy / totalDuration));
          }

          function sampleAnalyserFallback(dtSec) {
            if (!analyserNode || !analyserBuffer || !profile.enabled) return;
            if (activeVideo && activeVideo.paused) return;
            if (typeof analyserNode.getFloatTimeDomainData !== 'function') return;

            analyserNode.getFloatTimeDomainData(analyserBuffer);
            let sumSq = 0.0;
            for (let i = 0; i < analyserBuffer.length; i++) {
              const s = analyserBuffer[i];
              if (Number.isFinite(s)) {
                sumSq += s * s;
              }
            }
            const meanSq = analyserBuffer.length > 0 ? (sumSq / analyserBuffer.length) : 0.0;
            const dt = Number.isFinite(dtSec) && dtSec > 0 ? dtSec : (METER_POLL_INTERVAL_MS / 1000.0);

            const momentaryWindowSec = (profile.momentaryWindowMs || 400) / 1000.0;
            const shortTermWindowSec = (profile.shortTermWindowMs || 3000) / 1000.0;

            momentarySamples.push({ meanSq: meanSq, dt: dt });
            momentaryDurationSec += dt;
            while (momentarySamples.length > 1 && (momentaryDurationSec - momentarySamples[0].dt) >= momentaryWindowSec) {
              momentaryDurationSec -= momentarySamples.shift().dt;
            }

            shortTermSamples.push({ meanSq: meanSq, dt: dt });
            shortTermDurationSec += dt;
            while (shortTermSamples.length > 1 && (shortTermDurationSec - shortTermSamples[0].dt) >= shortTermWindowSec) {
              shortTermDurationSec -= shortTermSamples.shift().dt;
            }

            const momentaryDbfs = computeWindowRmsDbfs(momentarySamples);
            const shortTermDbfs = computeWindowRmsDbfs(shortTermSamples);
            stepAGC(momentaryDbfs, shortTermDbfs, dt);
          }

          function startAnalyserFallback() {
            if (isTornDown || analyserTimerId !== null || typeof setInterval !== 'function') return;
            analyserTimerId = setInterval(function() {
              if (isTornDown || workletActive) {
                stopAnalyserFallback();
                return;
              }
              sampleAnalyserFallback(METER_POLL_INTERVAL_MS / 1000.0);
            }, METER_POLL_INTERVAL_MS);
          }

          function stopAnalyserFallback() {
            if (analyserTimerId !== null && typeof clearInterval === 'function') {
              clearInterval(analyserTimerId);
              analyserTimerId = null;
            }
          }

          function initAudioWorkletWithFallback() {
            if (!profile.enabled || !audioCtx) return;
            if (!workletActive) {
              startAnalyserFallback();
            }

            if (workletLoadAttempted) return;
            workletLoadAttempted = true;

            const hasWorklet = Boolean(
              audioCtx.audioWorklet &&
              typeof audioCtx.audioWorklet.addModule === 'function' &&
              typeof AudioWorkletNode === 'function' &&
              typeof Blob === 'function' &&
              typeof URL !== 'undefined' &&
              typeof URL.createObjectURL === 'function'
            );

            if (!hasWorklet) {
              return;
            }

            let blobUrl = null;
            try {
              const blob = new Blob([WORKLET_PROCESSOR_SOURCE], { type: 'application/javascript' });
              blobUrl = URL.createObjectURL(blob);
              const modulePromise = audioCtx.audioWorklet.addModule(blobUrl);
              if (!modulePromise || typeof modulePromise.then !== 'function') {
                if (blobUrl && typeof URL.revokeObjectURL === 'function') URL.revokeObjectURL(blobUrl);
                return;
              }
              modulePromise.then(function() {
                if (blobUrl && typeof URL.revokeObjectURL === 'function') URL.revokeObjectURL(blobUrl);
                if (isTornDown || !audioCtx) return;
                try {
                  workletNode = new AudioWorkletNode(audioCtx, WORKLET_PROCESSOR_NAME, {
                    processorOptions: {
                      momentaryWindowMs: profile.momentaryWindowMs || 400,
                      shortTermWindowMs: profile.shortTermWindowMs || 3000
                    }
                  });
                  workletNode.port.onmessage = function(event) {
                    if (isTornDown) return;
                    const data = event && event.data;
                    if (!data) return;
                    if (activeVideo && activeVideo.paused) return;
                    stepAGC(data.momentaryRmsDbfs, data.shortTermRmsDbfs, data.deltaTimeSec);
                  };
                  workletActive = true;
                  stopAnalyserFallback();
                  wireGraph();
                } catch (_) {
                  workletActive = false;
                  if (!isTornDown && profile.enabled) startAnalyserFallback();
                }
              }).catch(function() {
                if (blobUrl && typeof URL.revokeObjectURL === 'function') URL.revokeObjectURL(blobUrl);
                workletActive = false;
                if (!isTornDown && profile.enabled) startAnalyserFallback();
              });
            } catch (_) {
              if (blobUrl && typeof URL.revokeObjectURL === 'function') URL.revokeObjectURL(blobUrl);
              workletActive = false;
              if (!isTornDown && profile.enabled) startAnalyserFallback();
            }
          }

          function ensureAudioContext() {
            if (audioCtx) return audioCtx;
            const AudioCtxCtor = window.AudioContext || window.webkitAudioContext;
            if (typeof AudioCtxCtor !== 'function') return null;

            try {
              const ctx = new AudioCtxCtor();
              const nextPreGain = ctx.createGain();
              const nextAgcGain = ctx.createGain();
              const nextBypassGain = ctx.createGain();
              nextBypassGain.gain.value = 1.0;
              const nextMasterVolume = ctx.createGain();
              nextMasterVolume.gain.value = outputVolume;

              const nextLeveling = ctx.createDynamicsCompressor();
              const nextLimiter = ctx.createDynamicsCompressor();

              const nextAnalyser = ctx.createAnalyser();
              nextAnalyser.fftSize = 2048;
              const nextAnalyserBuffer = new Float32Array(nextAnalyser.fftSize);

              const nextSilentSink = ctx.createGain();
              nextSilentSink.gain.value = 0.0;

              audioCtx = ctx;
              preGainNode = nextPreGain;
              agcGainNode = nextAgcGain;
              bypassGainNode = nextBypassGain;
              masterVolumeNode = nextMasterVolume;
              levelingCompressor = nextLeveling;
              brickwallLimiter = nextLimiter;
              analyserNode = nextAnalyser;
              analyserBuffer = nextAnalyserBuffer;
              silentSinkNode = nextSilentSink;

              if (typeof ctx.addEventListener === 'function') {
                ctx.addEventListener('statechange', function() {
                  if (activeVideo && !activeVideo.paused) {
                    resumeContextIfSuspended();
                  }
                });
              }

              return audioCtx;
            } catch (_) {
              audioCtx = null;
              return null;
            }
          }

          function resumeContextIfSuspended() {
            if (!audioCtx) return;
            if (audioCtx.state !== 'suspended' && audioCtx.state !== 'interrupted') return;
            if (typeof audioCtx.resume === 'function') {
              try {
                const res = audioCtx.resume();
                if (res && typeof res.catch === 'function') {
                  res.catch(function() {});
                }
              } catch (_) {}
            }
          }

          function parseStatsLoudnessLUFS(stats) {
            if (!stats || typeof stats !== 'object') return null;
            if (typeof stats.contentLoudnessDb === 'number' && Number.isFinite(stats.contentLoudnessDb)) {
              return stats.contentLoudnessDb;
            }

            const candidates = [stats.volume_normalized, stats.volume];
            for (let i = 0; i < candidates.length; i++) {
              const raw = candidates[i];
              if (typeof raw !== 'string') continue;
              const loudnessMatch = raw.match(/(?:content\\s+loudness|cont\\.?)\\s*([+-]?\\d+(?:\\.\\d+)?)\\s*dB/i);
              if (loudnessMatch) {
                const relativeDb = parseFloat(loudnessMatch[1]);
                if (!Number.isFinite(relativeDb)) continue;
                let estimatedLUFS = YOUTUBE_REFERENCE_LUFS + relativeDb;
                const pctMatch = raw.match(/(\\d+(?:\\.\\d+)?)%\\s*\\/\\s*(\\d+(?:\\.\\d+)?)%/);
                if (pctMatch) {
                  const userPct = parseFloat(pctMatch[1]);
                  const normalizedPct = parseFloat(pctMatch[2]);
                  if (Number.isFinite(userPct) && Number.isFinite(normalizedPct) && userPct >= 5 && normalizedPct > 0 && normalizedPct < userPct) {
                    estimatedLUFS += 20 * Math.log10(normalizedPct / userPct);
                  }
                }
                return estimatedLUFS;
              }
            }
            return null;
          }

          function pollYouTubeTelemetry() {
            if (typeof document === 'undefined') return;
            const player = document.getElementById('movie_player') ||
              (typeof document.querySelector === 'function' ? document.querySelector('.html5-video-player') : null);
            if (!player) return;

            let videoId = null;
            try {
              if (typeof player.getVideoData === 'function') {
                const data = player.getVideoData();
                if (data && data.video_id) videoId = String(data.video_id);
              }
            } catch (_) {}

            if (videoId && videoId !== lastVideoId) {
              lastVideoId = videoId;
              lastPreGainVideoId = null;
              lastPreGainSource = null;
              lastContentLoudnessDb = null;
              preGainDb = 0.0;
              agcGainDb = 0.0;
              lastEstimatedLUFS = profile.targetLUFS;
              hasMeasuredLoudness = false;
              resetRollingWindows();
              applyGainNodes(0.02);
            }

            if (videoId && lastPreGainVideoId === videoId && lastPreGainSource === 'stats') {
              return;
            }

            let statsLUFS = null;
            try {
              if (typeof player.getStatsForNerds === 'function') {
                statsLUFS = parseStatsLoudnessLUFS(player.getStatsForNerds());
              }
            } catch (_) {}

            if (statsLUFS !== null) {
              applyCreatorPreGain(statsLUFS);
              if (videoId) {
                lastPreGainVideoId = videoId;
                lastPreGainSource = 'stats';
              }
              return;
            }

            if (videoId && lastPreGainVideoId === videoId && lastPreGainSource === 'fallback') {
              return;
            }

            let fallbackLUFS = null;
            try {
              if (typeof player.getPlayerResponse === 'function') {
                const resp = player.getPlayerResponse();
                const rel = resp && resp.playerConfig && resp.playerConfig.audioConfig && resp.playerConfig.audioConfig.loudnessDb;
                if (typeof rel === 'number' && Number.isFinite(rel)) {
                  // YouTube already attenuates tracks with rel > 0 down to -14 LUFS and never boosts rel < 0.
                  fallbackLUFS = YOUTUBE_REFERENCE_LUFS + Math.min(0, rel);
                }
              }
            } catch (_) {}

            if (fallbackLUFS !== null) {
              applyCreatorPreGain(fallbackLUFS);
              if (videoId) {
                lastPreGainVideoId = videoId;
                lastPreGainSource = 'fallback';
              }
            }
          }

          function applyCreatorPreGain(contentLoudnessDb) {
            if (typeof contentLoudnessDb !== 'number' || !Number.isFinite(contentLoudnessDb)) {
              return preGainDb;
            }
            lastContentLoudnessDb = contentLoudnessDb;
            if (!profile.enabled) {
              preGainDb = 0.0;
              agcGainDb = 0.0;
              lastEstimatedLUFS = profile.targetLUFS;
              applyGainNodes(0.02);
              return 0.0;
            }
            const upper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0;
            const lower = typeof profile.minGainDb === 'number' ? profile.minGainDb : -18.0;
            const rawGain = profile.targetLUFS - contentLoudnessDb;
            preGainDb = clamp(rawGain, lower, upper);
            agcGainDb = 0.0;
            lastEstimatedLUFS = contentLoudnessDb + preGainDb;
            hasMeasuredLoudness = true;
            applyGainNodes(0.02);
            return preGainDb;
          }

          function bindVideoEvents(video) {
            if (!video || typeof video.addEventListener !== 'function') return;
            if (listenerBoundMap) {
              if (listenerBoundMap.get(video)) return;
              listenerBoundMap.set(video, true);
            } else if (video.__tubeguideAudioListenersBound) {
              return;
            } else {
              video.__tubeguideAudioListenersBound = true;
            }

            const onPlay = function() {
              resumeContextIfSuspended();
              pollYouTubeTelemetry();
            };
            const onMetadata = function() {
              pollYouTubeTelemetry();
            };
            video.addEventListener('play', onPlay);
            video.addEventListener('playing', onPlay);
            video.addEventListener('loadedmetadata', onMetadata);
            video.addEventListener('durationchange', onMetadata);
          }

          function attachToVideo(video) {
            if (!video) return false;
            bindVideoEvents(video);

            if (!profile.enabled) {
              // Do not create an AudioContext or call createMediaElementSource while normalization is Off,
              // leaving native <video> playback and AirPlay audio untouched.
              stopAnalyserFallback();
              if (activeVideo === video && activeSource) {
                wireGraph();
                resumeContextIfSuspended();
              }
              return false;
            }

            const ctx = ensureAudioContext();
            if (!ctx) return false;
            initAudioWorkletWithFallback();

            if (activeVideo === video && activeSource) {
              wireGraph();
              resumeContextIfSuspended();
              return true;
            }

            let source = sourceNodeMap ? sourceNodeMap.get(video) : video.__tubeguideMediaSource;
            if (!source) {
              try {
                source = ctx.createMediaElementSource(video);
                if (sourceNodeMap) {
                  sourceNodeMap.set(video, source);
                } else {
                  video.__tubeguideMediaSource = source;
                }
              } catch (_) {
                return false;
              }
            }

            activeVideo = video;
            activeSource = source;
            try {
              video.volume = 1.0;
            } catch (_) {}
            resetRollingWindows();
            wireGraph();
            resumeContextIfSuspended();
            pollYouTubeTelemetry();
            return true;
          }

          function findMainVideo() {
            if (typeof document === 'undefined' || typeof document.querySelector !== 'function') return null;
            return document.querySelector('video.html5-main-video') || document.querySelector('video');
          }

          function attach() {
            if (isTornDown) return false;
            const video = findMainVideo();
            if (video) {
              return attachToVideo(video);
            }
            return false;
          }

          function startMutationObserverIfNeeded() {
            if (isTornDown || !profile.enabled || mutationObserver || typeof MutationObserver !== 'function' || typeof document === 'undefined') {
              return;
            }
            const target = document.documentElement || document.body || document;
            if (!target) return;
            mutationObserver = new MutationObserver(function() {
              if (isTornDown || !profile.enabled) return;
              const candidate = findMainVideo();
              if (candidate && candidate !== activeVideo) {
                attachToVideo(candidate);
              }
            });
            try {
              mutationObserver.observe(target, { childList: true, subtree: true });
            } catch (_) {}
          }

          function stopMutationObserver() {
            if (mutationObserver) {
              try { mutationObserver.disconnect(); } catch (_) {}
              mutationObserver = null;
            }
          }

          function setupObservers() {
            if (typeof document === 'undefined') return;

            startMutationObserverIfNeeded();

            if (typeof window.addEventListener === 'function') {
              window.addEventListener('yt-navigate-finish', function() {
                if (isTornDown) return;
                if (profile.enabled) {
                  attach();
                }
                pollYouTubeTelemetry();
              });
            }

            if (typeof document.addEventListener === 'function') {
              document.addEventListener('DOMContentLoaded', function() {
                if (profile.enabled) {
                  attach();
                }
              });
              document.addEventListener('pointerdown', resumeContextIfSuspended, { passive: true });
              document.addEventListener('mousedown', resumeContextIfSuspended, { passive: true });
              document.addEventListener('click', resumeContextIfSuspended, { passive: true });
              document.addEventListener('touchstart', resumeContextIfSuspended, { passive: true });
              document.addEventListener('keydown', resumeContextIfSuspended, { passive: true });
            }

            if (statsTimerId === null && typeof setInterval === 'function') {
              statsTimerId = setInterval(function() {
                if (isTornDown) return;
                if (profile.enabled && (!activeVideo || (activeVideo && activeVideo.isConnected === false))) {
                  attach();
                }
                if (audioCtx && activeVideo && !activeVideo.paused) {
                  resumeContextIfSuspended();
                }
                pollYouTubeTelemetry();
              }, STATS_POLL_INTERVAL_MS);
            }
          }

          function teardown() {
            isTornDown = true;
            stopMutationObserver();
            stopAnalyserFallback();
            if (statsTimerId !== null && typeof clearInterval === 'function') {
              clearInterval(statsTimerId);
              statsTimerId = null;
            }
            if (workletNode && workletNode.port) {
              try { workletNode.port.onmessage = null; } catch (_) {}
            }
            if (audioCtx && typeof audioCtx.close === 'function') {
              try { audioCtx.close(); } catch (_) {}
            }
            audioCtx = null;
          }

          function getTelemetry() {
            const gainDb = profile.enabled ? (preGainDb + agcGainDb) : 0.0;
            const estimatedLUFS = profile.enabled ? lastEstimatedLUFS : profile.targetLUFS;
            return {
              gainDb: Number.isFinite(gainDb) ? Number(gainDb.toFixed(3)) : 0.0,
              estimatedLUFS: Number.isFinite(estimatedLUFS) ? Number(estimatedLUFS.toFixed(3)) : profile.targetLUFS,
              contentLoudnessDb: (typeof lastContentLoudnessDb === 'number' && Number.isFinite(lastContentLoudnessDb))
                ? Number(lastContentLoudnessDb.toFixed(3))
                : null,
              mode: profile.mode
            };
          }

          function setMode(modeConfig) {
            if (isTornDown) return getTelemetry();
            profile = normalizeProfile(modeConfig);
            if (!profile.enabled) {
              preGainDb = 0.0;
              agcGainDb = 0.0;
              lastEstimatedLUFS = profile.targetLUFS;
              stopMutationObserver();
              stopAnalyserFallback();
              if (audioCtx && activeSource) {
                wireGraph();
                applyGainNodes(0.02);
                resumeContextIfSuspended();
              }
              return getTelemetry();
            }
            startMutationObserverIfNeeded();

            const upper = profile.allowBoost ? profile.maxMakeupGainDb : 0.0;
            const lower = typeof profile.minGainDb === 'number' ? profile.minGainDb : -18.0;
            if (lastContentLoudnessDb !== null) {
              preGainDb = clamp(profile.targetLUFS - lastContentLoudnessDb, lower, upper);
              const agcUpper = profile.allowBoost ? (upper - preGainDb) : Math.min(0.0, upper - preGainDb);
              agcGainDb = clamp(agcGainDb, lower - preGainDb, agcUpper);
              lastEstimatedLUFS = lastContentLoudnessDb + preGainDb + agcGainDb;
            } else {
              preGainDb = clamp(preGainDb, lower, upper);
              const agcUpper = profile.allowBoost ? (upper - preGainDb) : Math.min(0.0, upper - preGainDb);
              agcGainDb = clamp(agcGainDb, lower - preGainDb, agcUpper);
              if (!hasMeasuredLoudness) {
                lastEstimatedLUFS = profile.targetLUFS;
              }
            }

            if (!audioCtx || !activeSource || (activeVideo && activeVideo.isConnected === false)) {
              attach();
            } else {
              initAudioWorkletWithFallback();
              wireGraph();
              resumeContextIfSuspended();
            }
            applyGainNodes(0.02);
            return getTelemetry();
          }

          window.__tubeguideAudio = {
            __installed: true,
            setMode: setMode,
            getTelemetry: getTelemetry,
            applyCreatorPreGain: applyCreatorPreGain,
            getContentLoudnessDb: function() { return lastContentLoudnessDb; },
            setOutputVolume: setOutputVolume,
            getOutputVolume: getOutputVolume,
            isGraphAttached: isGraphAttached,
            attach: attach,
            teardown: teardown,
            pollYouTubeTelemetry: pollYouTubeTelemetry,
            _stepAGC: stepAGC,
            _sampleAnalyserFallback: sampleAnalyserFallback,
            _workletSource: WORKLET_PROCESSOR_SOURCE
          };

          setupObservers();
          attach();
        })();
        """
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}
