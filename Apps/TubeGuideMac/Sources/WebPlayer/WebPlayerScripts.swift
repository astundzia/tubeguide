import Foundation
import TubeGuideAudioDSP
import TubeGuideDomain

/// Typed events emitted from the injected YouTube `WKWebView` bridge (`window.webkit.messageHandlers.tubeguide`).
public enum WebPlayerBridgeEvent: Sendable, Equatable {
    case telemetry(PlayerTelemetry)
    case ended(videoId: String = "")
    case userScrub(timeSec: Double, videoId: String = "")
    case ready(videoId: String)
    case error(message: String, videoId: String = "")
}

/// Live control commands dispatched from SwiftUI / keyboard shortcuts into `YouTubeWebPlayerView`.
public enum WebPlayerCommand: Sendable, Equatable {
    case play
    case pause
    case togglePlay
    case seek(Double)
    case setMuted(Bool)
    case setVolume(Double)
    case setQuality(VideoQualityPreference)
    case setAudioMode(AudioNormalizationMode)
    case restartFromBeginning
    case jumpToLiveEdge
    case loadVideo(videoId: String, startSeconds: Double)
}

/// Identifiable command wrapper so SwiftUI `updateNSView` can distinguish repeated identical commands.
public struct WebPlayerCommandRequest: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let command: WebPlayerCommand

    public init(id: UUID = UUID(), command: WebPlayerCommand) {
        self.id = id
        self.command = command
    }
}

/// Generates all `WKUserScript` injections and parses `WKScriptMessage` bridge payloads for the macOS player.
public struct WebPlayerScripts: Sendable {
    public static let bridgeHandlerName = "tubeguide"

    public init() {}

    // MARK: - Watch URL Builder

    public static func makeWatchURL(videoId: String, startSeconds: Double = 0) -> URL? {
        let trimmedId = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.youtube.com"
        components.path = "/watch"

        var items = [URLQueryItem(name: "v", value: trimmedId)]
        if startSeconds.isFinite && startSeconds > 0 {
            let wholeSeconds = Int(startSeconds.rounded(.down))
            if wholeSeconds > 0 {
                items.append(URLQueryItem(name: "t", value: "\(wholeSeconds)s"))
            }
        }
        components.queryItems = items
        return components.url
    }

    public func makeWatchURL(videoId: String, startSeconds: Double = 0) -> URL? {
        Self.makeWatchURL(videoId: videoId, startSeconds: startSeconds)
    }

    // MARK: - Chrome Stripper Script (atDocumentStart)

    public static func makeChromeStripperScript() -> String {
        let css = """
        html, body {
          overflow: hidden !important;
          background: #000 !important;
          margin: 0 !important;
          padding: 0 !important;
        }
        #masthead-container,
        #secondary,
        #below,
        #comments,
        .ytp-chrome-top,
        .ytp-endscreen-content,
        .ytp-ce-element,
        .ytp-pause-overlay,
        .ytp-cards-teaser,
        ytd-mini-guide-renderer,
        tp-yt-app-drawer {
          display: none !important;
          visibility: hidden !important;
        }
        #movie_player,
        video.html5-main-video {
          position: fixed !important;
          inset: 0 !important;
          width: 100vw !important;
          height: 100vh !important;
          max-width: 100vw !important;
          max-height: 100vh !important;
          z-index: 999999 !important;
        }
        video.html5-main-video {
          object-fit: contain !important;
          background: #000 !important;
        }
        """
        let cssJSON = encodeJSONString(css)

        return """
        (function() {
          'use strict';

          const STYLE_ID = 'tubeguide-chrome-stripper-style';
          const STRIPPER_CSS = \(cssJSON);

          function injectStyle() {
            if (typeof document === 'undefined') return false;
            var existing = typeof document.getElementById === 'function'
              ? document.getElementById(STYLE_ID)
              : null;
            if (existing) {
              if (existing.textContent !== STRIPPER_CSS) {
                existing.textContent = STRIPPER_CSS;
              }
              return true;
            }
            if (typeof document.createElement !== 'function') return false;
            var style = document.createElement('style');
            style.id = STYLE_ID;
            style.type = 'text/css';
            style.textContent = STRIPPER_CSS;
            var parent = document.head || document.documentElement || document.body;
            if (parent && typeof parent.appendChild === 'function') {
              parent.appendChild(style);
              return true;
            }
            return false;
          }

          if (!injectStyle() && typeof document !== 'undefined' && typeof document.addEventListener === 'function') {
            document.addEventListener('DOMContentLoaded', injectStyle, { once: true });
          }

          if (typeof MutationObserver === 'function' && typeof document !== 'undefined') {
            var root = document.documentElement || document;
            if (root && typeof window !== 'undefined' && !window.__tubeguideChromeObserver) {
              try {
                var observer = new MutationObserver(function() {
                  injectStyle();
                });
                observer.observe(root, { childList: true, subtree: true });
                window.__tubeguideChromeObserver = observer;
              } catch (_) {}
            }
          }

          if (typeof window !== 'undefined') {
            window.__tubeguideChromeStripper = {
              __installed: true,
              styleId: STYLE_ID,
              css: STRIPPER_CSS,
              reapply: injectStyle
            };
          }
        })();
        """
    }

    public func makeChromeStripperScript() -> String {
        Self.makeChromeStripperScript()
    }

    // MARK: - Quality Enforcement Script (atDocumentEnd)

    public static func makeQualityEnforcementScript(quality: VideoQualityPreference) -> String {
        let tokenJSON = encodeJSONString(quality.youtubeQualityToken)
        let preferEnhancedJS = quality.prefersEnhancedBitrate ? "true" : "false"

        return """
        (function() {
          'use strict';

          const TARGET_TOKEN = \(tokenJSON);
          const PREFER_ENHANCED = \(preferEnhancedJS);

          function findPlayer() {
            if (typeof document === 'undefined') return null;
            var byId = typeof document.getElementById === 'function'
              ? document.getElementById('movie_player')
              : null;
            if (byId) return byId;
            return typeof document.querySelector === 'function'
              ? document.querySelector('.html5-video-player')
              : null;
          }

          function selectEnhancedTrack(player, token) {
            if (!player || typeof player.getAvailableQualityData !== 'function') return null;
            var list = null;
            try {
              list = player.getAvailableQualityData();
            } catch (_) {
              return null;
            }
            if (!Array.isArray(list)) return null;

            for (var i = 0; i < list.length; i++) {
              var item = list[i];
              if (!item || item.isPlayable === false) continue;
              var label = String(item.qualityLabel || item.label || '');
              var q = String(item.quality || '');
              var matchesResolution = (q === token) || (label.indexOf('1080p') !== -1);
              if (matchesResolution && /premium/i.test(label)) {
                return item;
              }
            }
            return null;
          }

          function enforceQuality(token, preferEnhanced) {
            var player = findPlayer();
            if (!player) return false;

            var applied = false;
            var selectedLabel = token;

            try {
              if (preferEnhanced) {
                var enhanced = selectEnhancedTrack(player, token);
                if (enhanced) {
                  var enhancedToken = enhanced.quality || token;
                  selectedLabel = String(enhanced.qualityLabel || enhanced.label || '1080p Premium');
                  if (typeof player.setPlaybackQualityRange === 'function') {
                    if (enhanced.formatId !== undefined && enhanced.formatId !== null) {
                      player.setPlaybackQualityRange(enhancedToken, enhancedToken, enhanced.formatId);
                    } else {
                      player.setPlaybackQualityRange(enhancedToken, enhancedToken);
                    }
                    applied = true;
                  }
                  if (typeof player.setPlaybackQuality === 'function') {
                    player.setPlaybackQuality(enhancedToken);
                    applied = true;
                  }
                }
              }

              if (!applied) {
                if (typeof player.setPlaybackQualityRange === 'function') {
                  player.setPlaybackQualityRange(token, token);
                  applied = true;
                }
                if (typeof player.setPlaybackQuality === 'function') {
                  player.setPlaybackQuality(token);
                  applied = true;
                }
              }
            } catch (_) {}

            if (typeof window !== 'undefined') {
              window.__tubeguideQualityState = {
                token: token,
                preferEnhanced: Boolean(preferEnhanced),
                applied: applied,
                selectedLabel: selectedLabel
              };
            }
            return applied;
          }

          if (typeof window !== 'undefined') {
            window.__tubeguideQuality = {
              token: TARGET_TOKEN,
              preferEnhanced: PREFER_ENHANCED,
              apply: function(token, preferEnhanced) {
                var nextToken = typeof token === 'string' && token.length > 0 ? token : window.__tubeguideQuality.token;
                var nextEnhanced = typeof preferEnhanced === 'boolean' ? preferEnhanced : window.__tubeguideQuality.preferEnhanced;
                window.__tubeguideQuality.token = nextToken;
                window.__tubeguideQuality.preferEnhanced = nextEnhanced;
                return enforceQuality(nextToken, nextEnhanced);
              }
            };

            if (window.__tubeguideQualityRetryTimer && typeof clearInterval === 'function') {
              clearInterval(window.__tubeguideQualityRetryTimer);
              window.__tubeguideQualityRetryTimer = null;
            }
          }

          var appliedNow = enforceQuality(TARGET_TOKEN, PREFER_ENHANCED);

          if (!appliedNow && typeof setInterval === 'function' && typeof window !== 'undefined') {
            var attempts = 0;
            window.__tubeguideQualityRetryTimer = setInterval(function() {
              attempts += 1;
              var q = window.__tubeguideQuality;
              if (enforceQuality(q.token, q.preferEnhanced) || attempts >= 20) {
                if (typeof clearInterval === 'function' && window.__tubeguideQualityRetryTimer) {
                  clearInterval(window.__tubeguideQualityRetryTimer);
                  window.__tubeguideQualityRetryTimer = null;
                }
              }
            }, 500);
          }

          if (typeof window !== 'undefined' && typeof window.addEventListener === 'function' && !window.__tubeguideQualityNavBound) {
            window.__tubeguideQualityNavBound = true;
            window.addEventListener('yt-navigate-finish', function() {
              if (window.__tubeguideQuality) {
                window.__tubeguideQuality.apply();
              }
            });
          }
        })();
        """
    }

    public func makeQualityEnforcementScript(quality: VideoQualityPreference) -> String {
        Self.makeQualityEnforcementScript(quality: quality)
    }

    // MARK: - Telemetry & Control Bridge Script (atDocumentEnd, 4 Hz)

    public static func makeTelemetryAndControlBridgeScript() -> String {
        let handlerNameJSON = encodeJSONString(bridgeHandlerName)
        let defaultTargetLUFS = ConfigConstants.audioNormTargetLUFS

        return """
        (function() {
          'use strict';

          const HANDLER_NAME = \(handlerNameJSON);
          const POLL_INTERVAL_MS = 250;
          const DEFAULT_LUFS = \(defaultTargetLUFS);
          const PROGRAMMATIC_SEEK_GUARD_MS = 1200;

          if (typeof window === 'undefined') return;

          if (window.__tubeguideBridgeTimer && typeof clearInterval === 'function') {
            clearInterval(window.__tubeguideBridgeTimer);
            window.__tubeguideBridgeTimer = null;
          }

          var boundVideo = null;
          var programmaticSeekTarget = null;
          var programmaticSeekAnyTarget = false;
          var programmaticSeekExpiresAt = 0;
          var lastObservedTimeSec = null;
          var lastScrubPostedAt = 0;
          var lastReadyVideoId = null;
          var lastEndedVideoId = null;
          var lastLiveEdgeJumpVideoId = null;
          var lastErrorMessage = null;

          function postBridgeMessage(payload) {
            try {
              var handler = window.webkit
                && window.webkit.messageHandlers
                && window.webkit.messageHandlers[HANDLER_NAME];
              if (handler && typeof handler.postMessage === 'function') {
                handler.postMessage(payload);
              }
            } catch (_) {}
          }

          function findPlayer() {
            if (typeof document === 'undefined') return null;
            var byId = typeof document.getElementById === 'function'
              ? document.getElementById('movie_player')
              : null;
            if (byId) return byId;
            return typeof document.querySelector === 'function'
              ? document.querySelector('.html5-video-player')
              : null;
          }

          function findVideo() {
            if (typeof document === 'undefined' || typeof document.querySelector !== 'function') return null;
            return document.querySelector('video.html5-main-video') || document.querySelector('video');
          }

          function resolveVideoId(player) {
            try {
              if (player && typeof player.getVideoData === 'function') {
                var data = player.getVideoData();
                if (data && data.video_id) return String(data.video_id);
              }
            } catch (_) {}

            try {
              var search = window.location && window.location.search ? String(window.location.search) : '';
              var match = search.match(/[?&]v=([^&#]+)/);
              if (match && match[1]) {
                return decodeURIComponent(match[1]);
              }
            } catch (_) {}

            return '';
          }

          function resolveQualityLabel(player) {
            if (!player) return '';
            try {
              if (typeof player.getPlaybackQualityLabel === 'function') {
                var label = player.getPlaybackQualityLabel();
                if (typeof label === 'string' && label.length > 0) return label;
              }
            } catch (_) {}
            try {
              if (typeof player.getPlaybackQuality === 'function') {
                var q = player.getPlaybackQuality();
                if (typeof q === 'string') return q;
              }
            } catch (_) {}
            return '';
          }

          function detectUnavailableReason(player, video) {
            if (video && video.error) {
              return video.error.message || ('MediaError code ' + String(video.error.code || 'unknown'));
            }
            try {
              if (player && typeof player.getPlayerResponse === 'function') {
                var resp = player.getPlayerResponse();
                var statusObj = resp && resp.playabilityStatus;
                if (statusObj && typeof statusObj.status === 'string') {
                  var status = statusObj.status.toUpperCase();
                  if (status === 'ERROR' || status === 'UNPLAYABLE' || status === 'LOGIN_REQUIRED') {
                    return String(statusObj.reason || ('Playback status: ' + status));
                  }
                }
              }
            } catch (_) {}

            if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
              try {
                var errNode = document.querySelector('.ytp-error-content-wrap-reason')
                  || document.querySelector('yt-playability-error-supported-renderers')
                  || document.querySelector('.ytp-error');
                if (errNode) {
                  var text = String(errNode.textContent || '').trim();
                  if (text.length > 0) return text;
                }
              } catch (_) {}
            }
            return null;
          }

          function resolveAudioTelemetry() {
            var gainDb = 0.0;
            var estimatedLUFS = DEFAULT_LUFS;
            try {
              if (window.__tubeguideAudio && typeof window.__tubeguideAudio.getTelemetry === 'function') {
                var audio = window.__tubeguideAudio.getTelemetry();
                if (audio && typeof audio.gainDb === 'number' && Number.isFinite(audio.gainDb)) {
                  gainDb = audio.gainDb;
                }
                if (audio && typeof audio.estimatedLUFS === 'number' && Number.isFinite(audio.estimatedLUFS)) {
                  estimatedLUFS = audio.estimatedLUFS;
                }
              }
            } catch (_) {}
            return { gainDb: gainDb, estimatedLUFS: estimatedLUFS };
          }

          function isInProgrammaticSeekWindow() {
            if (programmaticSeekExpiresAt === 0) return false;
            if (Date.now() > programmaticSeekExpiresAt) {
              programmaticSeekTarget = null;
              programmaticSeekAnyTarget = false;
              programmaticSeekExpiresAt = 0;
              return false;
            }
            return true;
          }

          function isProgrammaticSeek(targetTimeSec) {
            if (!isInProgrammaticSeekWindow()) return false;
            if (programmaticSeekAnyTarget) return true;
            if (programmaticSeekTarget === null) return false;
            return Math.abs(targetTimeSec - programmaticSeekTarget) <= 1.25;
          }

          function handleManualScrub(timeSec, videoId) {
            if (typeof timeSec !== 'number' || !Number.isFinite(timeSec) || timeSec < 0) return;
            if (isProgrammaticSeek(timeSec)) {
              lastObservedTimeSec = timeSec;
              return;
            }
            programmaticSeekTarget = null;
            programmaticSeekAnyTarget = false;
            programmaticSeekExpiresAt = 0;
            var nowMs = Date.now();
            if (nowMs - lastScrubPostedAt < 200) return;
            lastScrubPostedAt = nowMs;
            lastObservedTimeSec = timeSec;
            postBridgeMessage({
              type: 'userScrub',
              timeSec: timeSec,
              videoId: videoId || ''
            });
          }

          function emitEndedOnce(videoId) {
            var key = videoId || '__unknown__';
            if (lastEndedVideoId === key) return;
            lastEndedVideoId = key;
            postBridgeMessage({
              type: 'ended',
              videoId: videoId || ''
            });
          }

          function bindVideoListeners(video) {
            if (!video || video === boundVideo || typeof video.addEventListener !== 'function') return;
            boundVideo = video;

            video.addEventListener('seeking', function() {
              var player = findPlayer();
              var videoId = resolveVideoId(player);
              handleManualScrub(Number(video.currentTime), videoId);
            });

            video.addEventListener('ended', function() {
              var player = findPlayer();
              var videoId = resolveVideoId(player);
              emitEndedOnce(videoId);
            });

            video.addEventListener('loadedmetadata', function() {
              var player = findPlayer();
              var videoId = resolveVideoId(player);
              if (videoId && lastReadyVideoId !== videoId) {
                lastReadyVideoId = videoId;
                lastEndedVideoId = null;
                lastLiveEdgeJumpVideoId = null;
                lastErrorMessage = null;
                postBridgeMessage({ type: 'ready', videoId: videoId });
              }
            });

            video.addEventListener('error', function() {
              var player = findPlayer();
              var videoId = resolveVideoId(player);
              var reason = detectUnavailableReason(player, video) || 'Video playback error';
              if (reason !== lastErrorMessage) {
                lastErrorMessage = reason;
                postBridgeMessage({ type: 'error', message: reason, videoId: videoId });
              }
            });
          }

          function pollTelemetry() {
            var player = findPlayer();
            var video = findVideo();
            bindVideoListeners(video);

            var videoId = resolveVideoId(player);
            var currentTimeSec = 0;
            var durationSec = 0;
            var isPlaying = false;
            var isMuted = false;

            if (video && typeof video.currentTime === 'number' && Number.isFinite(video.currentTime)) {
              currentTimeSec = Math.max(0, video.currentTime);
            } else if (player && typeof player.getCurrentTime === 'function') {
              try {
                var ct = Number(player.getCurrentTime());
                if (Number.isFinite(ct) && ct >= 0) currentTimeSec = ct;
              } catch (_) {}
            }

            if (video && typeof video.duration === 'number' && Number.isFinite(video.duration)) {
              durationSec = Math.max(0, video.duration);
            } else if (player && typeof player.getDuration === 'function') {
              try {
                var dur = Number(player.getDuration());
                if (Number.isFinite(dur) && dur >= 0) durationSec = dur;
              } catch (_) {}
            }

            var playerState = null;
            if (player && typeof player.getPlayerState === 'function') {
              try { playerState = player.getPlayerState(); } catch (_) {}
            }

            if (video && typeof video.paused === 'boolean') {
              isPlaying = !video.paused && !video.ended;
            } else if (playerState !== null) {
              isPlaying = (playerState === 1);
            }

            if (video && typeof video.muted === 'boolean') {
              isMuted = video.muted;
            } else if (player && typeof player.isMuted === 'function') {
              try { isMuted = Boolean(player.isMuted()); } catch (_) {}
            }

            if (videoId && lastReadyVideoId !== videoId && (durationSec > 0 || (video && video.readyState >= 1))) {
              lastReadyVideoId = videoId;
              lastEndedVideoId = null;
              lastLiveEdgeJumpVideoId = null;
              lastErrorMessage = null;
              postBridgeMessage({ type: 'ready', videoId: videoId });
            }

            if (lastObservedTimeSec !== null && durationSec > 0 && !isInProgrammaticSeekWindow()) {
              var jump = Math.abs(currentTimeSec - lastObservedTimeSec);
              if (jump > 1.75 && !isProgrammaticSeek(currentTimeSec)) {
                handleManualScrub(currentTimeSec, videoId);
              }
            }
            lastObservedTimeSec = currentTimeSec;

            if ((video && video.ended) || playerState === 0) {
              emitEndedOnce(videoId);
            } else if (durationSec > 0 && currentTimeSec < Math.max(0, durationSec - 1.0) && lastEndedVideoId === videoId) {
              lastEndedVideoId = null;
            }

            var unavailableReason = detectUnavailableReason(player, video);
            var isUnavailable = unavailableReason !== null;
            if (isUnavailable && unavailableReason !== lastErrorMessage) {
              lastErrorMessage = unavailableReason;
              postBridgeMessage({ type: 'error', message: unavailableReason, videoId: videoId });
            } else if (!isUnavailable) {
              lastErrorMessage = null;
            }

            var audio = resolveAudioTelemetry();
            var qualityLabel = resolveQualityLabel(player);

            var payload = {
              type: 'telemetry',
              videoId: videoId,
              currentTimeSec: currentTimeSec,
              durationSec: durationSec,
              isPlaying: isPlaying,
              isMuted: isMuted,
              qualityLabel: qualityLabel,
              loudnessGainDb: audio.gainDb,
              estimatedLUFS: audio.estimatedLUFS,
              isUnavailable: isUnavailable
            };

            postBridgeMessage(payload);
            return payload;
          }

          window.__tubeguidePlayer = {
            __installed: true,
            play: function() {
              var player = findPlayer();
              var video = findVideo();
              try {
                if (player && typeof player.playVideo === 'function') {
                  player.playVideo();
                  return true;
                }
                if (video && typeof video.play === 'function') {
                  var p = video.play();
                  if (p && typeof p.catch === 'function') p.catch(function() {});
                  return true;
                }
              } catch (_) {}
              return false;
            },
            pause: function() {
              var player = findPlayer();
              var video = findVideo();
              try {
                if (player && typeof player.pauseVideo === 'function') {
                  player.pauseVideo();
                  return true;
                }
                if (video && typeof video.pause === 'function') {
                  video.pause();
                  return true;
                }
              } catch (_) {}
              return false;
            },
            togglePlay: function() {
              var player = findPlayer();
              var video = findVideo();
              var currentlyPlaying = false;
              if (video && typeof video.paused === 'boolean') {
                currentlyPlaying = !video.paused && !video.ended;
              } else if (player && typeof player.getPlayerState === 'function') {
                try { currentlyPlaying = (player.getPlayerState() === 1); } catch (_) {}
              }
              return currentlyPlaying
                ? window.__tubeguidePlayer.pause()
                : window.__tubeguidePlayer.play();
            },
            seekTo: function(sec) {
              var target = Number(sec);
              if (!Number.isFinite(target) || target < 0) return false;
              programmaticSeekTarget = target;
              programmaticSeekAnyTarget = false;
              programmaticSeekExpiresAt = Date.now() + PROGRAMMATIC_SEEK_GUARD_MS;

              var player = findPlayer();
              var video = findVideo();
              var didSeek = false;
              try {
                if (player && typeof player.seekTo === 'function') {
                  player.seekTo(target, true);
                  didSeek = true;
                } else if (video) {
                  video.currentTime = target;
                  didSeek = true;
                }
              } catch (_) {}
              return didSeek;
            },
            isLiveBroadcast: function() {
              var player = findPlayer();
              try {
                if (player && typeof player.getVideoData === 'function') {
                  var vd = player.getVideoData();
                  if (vd && vd.isLive) return true;
                }
                if (player && player.classList && player.classList.contains('ytp-live')) {
                  return true;
                }
                var badge = typeof document !== 'undefined' ? document.querySelector('.ytp-live-badge') : null;
                if (badge && badge.offsetWidth > 0 && !badge.disabled) {
                  return true;
                }
              } catch (_) {}
              return false;
            },
            jumpToLiveEdge: function(force) {
              if (!force && !window.__tubeguidePlayer.isLiveBroadcast()) {
                return false;
              }
              var player = findPlayer();
              var video = findVideo();
              var videoId = resolveVideoId(player);
              var jumpKey = videoId || '__unknown__';
              if (!force && lastLiveEdgeJumpVideoId === jumpKey) {
                return false;
              }
              try {
                if (player && typeof player.seekToLiveHead === 'function') {
                  programmaticSeekTarget = null;
                  programmaticSeekAnyTarget = true;
                  programmaticSeekExpiresAt = Date.now() + PROGRAMMATIC_SEEK_GUARD_MS;
                  player.seekToLiveHead();
                  lastLiveEdgeJumpVideoId = jumpKey;
                  return true;
                }
                var badge = typeof document !== 'undefined' ? document.querySelector('.ytp-live-badge') : null;
                if (badge && badge.offsetWidth > 0) {
                  if (badge.classList && badge.classList.contains('ytp-live-badge-is-livehead')) {
                    lastLiveEdgeJumpVideoId = jumpKey;
                    return true;
                  }
                  if (typeof badge.click === 'function') {
                    programmaticSeekTarget = null;
                    programmaticSeekAnyTarget = true;
                    programmaticSeekExpiresAt = Date.now() + PROGRAMMATIC_SEEK_GUARD_MS;
                    badge.click();
                    lastLiveEdgeJumpVideoId = jumpKey;
                    return true;
                  }
                }
                var safeTarget = null;
                if (video && video.seekable && video.seekable.length > 0) {
                  var seekEnd = Number(video.seekable.end(video.seekable.length - 1));
                  if (Number.isFinite(seekEnd) && seekEnd > 0) {
                    safeTarget = Math.max(0, seekEnd - 2.0);
                  }
                }
                if (safeTarget === null && player && typeof player.getDuration === 'function') {
                  var dur = Number(player.getDuration());
                  if (Number.isFinite(dur) && dur > 0) {
                    safeTarget = Math.max(0, dur - 2.0);
                  }
                }
                if (safeTarget !== null && window.__tubeguidePlayer.seekTo(safeTarget)) {
                  lastLiveEdgeJumpVideoId = jumpKey;
                  return true;
                }
              } catch (_) {}
              return false;
            },
            setMuted: function(muted) {
              var shouldMute = Boolean(muted);
              var player = findPlayer();
              var video = findVideo();
              try {
                if (player) {
                  if (shouldMute && typeof player.mute === 'function') {
                    player.mute();
                  } else if (!shouldMute && typeof player.unMute === 'function') {
                    player.unMute();
                  }
                }
                if (video) {
                  video.muted = shouldMute;
                }
                return true;
              } catch (_) {}
              return false;
            },
            setVolume: function(level) {
              var parsed = Number(level);
              if (!Number.isFinite(parsed)) return false;
              var clamped = Math.min(1.0, Math.max(0.0, parsed));
              var audio = window.__tubeguideAudio;
              if (audio && typeof audio.setOutputVolume === 'function') {
                audio.setOutputVolume(clamped);
              }
              var graphAttached = Boolean(
                audio && typeof audio.isGraphAttached === 'function' && audio.isGraphAttached()
              );
              var player = findPlayer();
              var video = findVideo();
              try {
                if (graphAttached) {
                  if (video) {
                    video.volume = 1.0;
                  }
                } else {
                  if (player && typeof player.setVolume === 'function') {
                    player.setVolume(Math.round(clamped * 100));
                  }
                  if (video) {
                    video.volume = clamped;
                  }
                }
                return true;
              } catch (_) {}
              return false;
            },
            setTemporaryMuted: function(muted) {
              var shouldMute = Boolean(muted);
              var video = findVideo();
              try {
                if (video) {
                  video.muted = shouldMute;
                  return true;
                }
              } catch (_) {}
              return false;
            },
            setQuality: function(token, preferEnhanced) {
              if (window.__tubeguideQuality && typeof window.__tubeguideQuality.apply === 'function') {
                return window.__tubeguideQuality.apply(token, Boolean(preferEnhanced));
              }
              var player = findPlayer();
              if (!player) return false;
              var applied = false;
              try {
                if (Boolean(preferEnhanced) && typeof player.getAvailableQualityData === 'function') {
                  var list = player.getAvailableQualityData();
                  if (Array.isArray(list)) {
                    for (var i = 0; i < list.length; i++) {
                      var item = list[i];
                      if (!item || item.isPlayable === false) continue;
                      var label = String(item.qualityLabel || item.label || '');
                      var q = String(item.quality || '');
                      if ((q === token || label.indexOf('1080p') !== -1) && /premium/i.test(label)) {
                        var t = item.quality || token;
                        if (typeof player.setPlaybackQualityRange === 'function') {
                          if (item.formatId !== undefined && item.formatId !== null) {
                            player.setPlaybackQualityRange(t, t, item.formatId);
                          } else {
                            player.setPlaybackQualityRange(t, t);
                          }
                          applied = true;
                        }
                        if (typeof player.setPlaybackQuality === 'function') {
                          player.setPlaybackQuality(t);
                          applied = true;
                        }
                        break;
                      }
                    }
                  }
                }
                if (!applied && typeof player.setPlaybackQualityRange === 'function') {
                  player.setPlaybackQualityRange(token, token);
                  applied = true;
                }
                if (!applied && typeof player.setPlaybackQuality === 'function') {
                  player.setPlaybackQuality(token);
                  applied = true;
                }
              } catch (_) {}
              return applied;
            },
            _pollTelemetry: pollTelemetry
          };

          if (typeof setInterval === 'function') {
            window.__tubeguideBridgeTimer = setInterval(pollTelemetry, POLL_INTERVAL_MS);
          }

          pollTelemetry();
        })();
        """
    }

    public func makeTelemetryAndControlBridgeScript() -> String {
        Self.makeTelemetryAndControlBridgeScript()
    }

    // MARK: - Live Command JS Generator

    /// Builds a JavaScript snippet to execute a `WebPlayerCommand` in the active `WKWebView`.
    /// Returns `nil` for `.loadVideo`, which is executed via `WKWebView.load(_:)` instead of JS evaluation.
    public static func makeCommandJavaScript(
        for command: WebPlayerCommand,
        audioDSPProvider: any AudioDSPProviding = WebAudioDSPProvider()
    ) -> String? {
        switch command {
        case .play:
            return "window.__tubeguidePlayer?.play();"
        case .pause:
            return "window.__tubeguidePlayer?.pause();"
        case .togglePlay:
            return "window.__tubeguidePlayer?.togglePlay();"
        case .seek(let seconds):
            let clamped = seconds.isFinite ? max(0, seconds) : 0
            return "window.__tubeguidePlayer?.seekTo(\(clamped));"
        case .setMuted(let muted):
            return "window.__tubeguidePlayer?.setMuted(\(muted ? "true" : "false"));"
        case .setVolume(let volume):
            let clamped = volume.isFinite ? min(1.0, max(0.0, volume)) : 1.0
            return "window.__tubeguidePlayer?.setVolume(\(clamped));"
        case .setQuality(let quality):
            let tokenJSON = encodeJSONString(quality.youtubeQualityToken)
            let enhanced = quality.prefersEnhancedBitrate ? "true" : "false"
            return "window.__tubeguidePlayer?.setQuality(\(tokenJSON), \(enhanced));"
        case .setAudioMode(let mode):
            return audioDSPProvider.makeModeUpdateJavaScript(mode: mode)
        case .restartFromBeginning:
            return "window.__tubeguidePlayer?.seekTo(0);"
        case .jumpToLiveEdge:
            return "window.__tubeguidePlayer?.jumpToLiveEdge(false);"
        case .loadVideo:
            return nil
        }
    }

    public func makeCommandJavaScript(
        for command: WebPlayerCommand,
        audioDSPProvider: any AudioDSPProviding = WebAudioDSPProvider()
    ) -> String? {
        Self.makeCommandJavaScript(for: command, audioDSPProvider: audioDSPProvider)
    }

    /// Toggles temporary mute directly on the `<video>` element without persisting into YouTube's player state.
    public static func makeTemporaryMuteJavaScript(muted: Bool) -> String {
        "window.__tubeguidePlayer?.setTemporaryMuted(\(muted ? "true" : "false"));"
    }

    // MARK: - Bridge Message Parser

    public static func parseBridgeMessage(_ body: Any) -> WebPlayerBridgeEvent? {
        guard let dict = extractDictionary(from: body),
              let type = dict["type"] as? String
        else {
            return nil
        }

        switch type {
        case "telemetry":
            guard let videoId = dict["videoId"] as? String,
                  let currentTimeSec = extractFiniteDouble(dict["currentTimeSec"]),
                  currentTimeSec >= 0
            else {
                return nil
            }
            let durationSec = max(0, extractFiniteDouble(dict["durationSec"]) ?? 0)
            let isPlaying = extractBool(dict["isPlaying"]) ?? false
            let isMuted = extractBool(dict["isMuted"]) ?? false
            let qualityLabel = (dict["qualityLabel"] as? String) ?? ""
            let loudnessGainDb = extractFiniteDouble(dict["loudnessGainDb"]) ?? 0
            let estimatedLUFS = extractFiniteDouble(dict["estimatedLUFS"]) ?? ConfigConstants.audioNormTargetLUFS
            let isUnavailable = extractBool(dict["isUnavailable"]) ?? false

            return .telemetry(
                PlayerTelemetry(
                    videoId: videoId,
                    currentTimeSec: currentTimeSec,
                    durationSec: durationSec,
                    isPlaying: isPlaying,
                    isMuted: isMuted,
                    qualityLabel: qualityLabel,
                    loudnessGainDb: loudnessGainDb,
                    estimatedLUFS: estimatedLUFS,
                    isUnavailable: isUnavailable
                )
            )

        case "ended":
            let videoId = (dict["videoId"] as? String) ?? ""
            return .ended(videoId: videoId)

        case "userScrub":
            guard let timeSec = extractFiniteDouble(dict["timeSec"]), timeSec >= 0 else {
                return nil
            }
            let videoId = (dict["videoId"] as? String) ?? ""
            return .userScrub(timeSec: timeSec, videoId: videoId)

        case "ready":
            guard let videoId = dict["videoId"] as? String, !videoId.isEmpty else {
                return nil
            }
            return .ready(videoId: videoId)

        case "error":
            guard let message = dict["message"] as? String, !message.isEmpty else {
                return nil
            }
            let videoId = (dict["videoId"] as? String) ?? ""
            return .error(message: message, videoId: videoId)

        default:
            return nil
        }
    }

    public func parseBridgeMessage(_ body: Any) -> WebPlayerBridgeEvent? {
        Self.parseBridgeMessage(body)
    }

    // MARK: - Private Helpers

    private static func extractDictionary(from body: Any) -> [String: Any]? {
        if let dict = body as? [String: Any] {
            return dict
        }
        if let jsonString = body as? String,
           let data = jsonString.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            return parsed
        }
        if let data = body as? Data,
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            return parsed
        }
        return nil
    }

    private static func extractBool(_ value: Any?) -> Bool? {
        guard let value else { return nil }
        if let boolVal = value as? Bool {
            return boolVal
        }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return nil
    }

    private static func extractFiniteDouble(_ value: Any?) -> Double? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleVal = number.doubleValue
            return doubleVal.isFinite ? doubleVal : nil
        }
        if let doubleVal = value as? Double {
            return doubleVal.isFinite ? doubleVal : nil
        }
        if let floatVal = value as? Float {
            let doubleVal = Double(floatVal)
            return doubleVal.isFinite ? doubleVal : nil
        }
        if let intVal = value as? Int {
            return Double(intVal)
        }
        return nil
    }

    private static func encodeJSONString(_ string: String) -> String {
        guard let data = try? JSONEncoder().encode(string),
              let encoded = String(data: data, encoding: .utf8)
        else {
            return "\"\""
        }
        return encoded
    }
}
