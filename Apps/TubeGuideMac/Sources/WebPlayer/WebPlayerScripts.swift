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
    case subscriptionResult(channelId: String, subscribed: Bool, ok: Bool, message: String = "")
    case ratingResult(videoId: String, rating: VideoRating, ok: Bool, message: String = "")
    case relatedVideos(sourceVideoId: String, items: [RelatedVideoStub])
}

/// Live control commands dispatched from SwiftUI / keyboard shortcuts into `YouTubeWebPlayerView`.
public enum WebPlayerCommand: Sendable, Equatable {
    case play
    case pause
    case togglePlay
    case seek(Double)
    case setMuted(Bool)
    case setVolume(Double)
    case setNativeAudioEngineActive(Bool)
    case setCaptionsEnabled(Bool)
    case toggleCaptions
    case setChannelSubscribed(channelId: String, subscribed: Bool)
    case setVideoRating(videoId: String, rating: VideoRating)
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
        .ytp-chrome-bottom,
        .ytp-chrome-controls,
        .ytp-progress-bar-container,
        .ytp-gradient-top,
        .ytp-gradient-bottom,
        .ytp-bezel,
        .ytp-bezel-text-wrapper,
        .ytp-doubletap-ui,
        .ytp-doubletap-ui-legacy,
        .ytp-tooltip,
        .ytp-popup,
        .ytp-settings-menu,
        .ytp-contextmenu,
        .ytp-paid-content-overlay,
        .ytp-suggested-action,
        .ytp-watermark,
        .iv-branding,
        .ytp-title,
        .ytp-share-panel,
        .ytp-overflow-panel,
        .ytp-endscreen-content,
        .ytp-ce-element,
        .ytp-videowall-still,
        .ytp-autonav-endscreen-countdown-overlay,
        .html5-endscreen,
        .ytp-pause-overlay,
        .ytp-cards-teaser,
        ytd-mini-guide-renderer,
        tp-yt-app-drawer {
          display: none !important;
          visibility: hidden !important;
          opacity: 0 !important;
          pointer-events: none !important;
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
            var observeTarget = document.head || document.documentElement || document;
            if (observeTarget && typeof window !== 'undefined' && !window.__tubeguideChromeObserver) {
              try {
                var observer = new MutationObserver(function() {
                  if (!document.getElementById(STYLE_ID)) {
                    injectStyle();
                  }
                });
                observer.observe(observeTarget, { childList: true });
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

          function armInternalSeekGuard() {
            if (typeof window !== 'undefined') {
              var until = Date.now() + 2500;
              window.__tubeguideInternalSeekUntilMs = Math.max(window.__tubeguideInternalSeekUntilMs || 0, until);
            }
          }

          function enforceQuality(token, preferEnhanced, allowFallbackWithoutFormats) {
            var player = findPlayer();
            if (!player) return false;

            var applied = false;
            var selectedLabel = token;

            try {
              if (preferEnhanced) {
                var availableData = (typeof player.getAvailableQualityData === 'function')
                  ? player.getAvailableQualityData()
                  : null;
                if (Array.isArray(availableData) && availableData.length === 0 && !allowFallbackWithoutFormats) {
                  // Wait for formats to populate before locking down to generic hd1080.
                  return false;
                }
                var enhanced = selectEnhancedTrack(player, token);
                if (enhanced) {
                  var enhancedToken = enhanced.quality || token;
                  selectedLabel = String(enhanced.qualityLabel || enhanced.label || '1080p Premium');
                  var hasFormatId = enhanced.formatId !== undefined && enhanced.formatId !== null;
                  if (typeof player.setPlaybackQualityRange === 'function') {
                    armInternalSeekGuard();
                    if (hasFormatId) {
                      player.setPlaybackQualityRange(enhancedToken, enhancedToken, enhanced.formatId);
                    } else {
                      player.setPlaybackQualityRange(enhancedToken, enhancedToken);
                    }
                    applied = true;
                  }
                  // Never call setPlaybackQuality(enhancedToken) after a formatId selection,
                  // which would clobber 1080p Premium back to generic hd1080.
                  if (!hasFormatId && typeof player.setPlaybackQuality === 'function') {
                    armInternalSeekGuard();
                    player.setPlaybackQuality(enhancedToken);
                    applied = true;
                  }
                }
              }

              if (!applied) {
                if (typeof player.setPlaybackQualityRange === 'function') {
                  armInternalSeekGuard();
                  player.setPlaybackQualityRange(token, token);
                  applied = true;
                }
                if (typeof player.setPlaybackQuality === 'function') {
                  armInternalSeekGuard();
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
                return enforceQuality(nextToken, nextEnhanced, false);
              }
            };

            if (window.__tubeguideQualityRetryTimer && typeof clearInterval === 'function') {
              clearInterval(window.__tubeguideQualityRetryTimer);
              window.__tubeguideQualityRetryTimer = null;
            }
          }

          var appliedNow = enforceQuality(TARGET_TOKEN, PREFER_ENHANCED, false);

          if (!appliedNow && typeof setInterval === 'function' && typeof window !== 'undefined') {
            var attempts = 0;
            window.__tubeguideQualityRetryTimer = setInterval(function() {
              attempts += 1;
              var q = window.__tubeguideQuality;
              if (enforceQuality(q.token, q.preferEnhanced, attempts >= 20) || attempts >= 20) {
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
          const PROGRAMMATIC_SEEK_GUARD_MS = 4000;

          if (typeof window === 'undefined') return;

          if (window.__tubeguideBridgeTimer && typeof clearInterval === 'function') {
            clearInterval(window.__tubeguideBridgeTimer);
            window.__tubeguideBridgeTimer = null;
          }

          var boundVideo = null;
          var boundHandlers = null;
          var cachedPlayer = null;
          var cachedVideo = null;
          var pollTickCounter = 0;
          var lastSlowMetadataVideoId = null;
          var cachedUnavailableReason = null;
          var cachedQualityLabel = '';
          var cachedCaptionsEnabled = false;
          var cachedVideoRating = 'none';
          var lastPausedTelemetryKey = null;
          var lastPausedPostAtMs = 0;

          // Parse YouTube's initial `&t=Ns` URL parameter so the player's own resume jump
          // is recognized as programmatic rather than a manual user scrub.
          var initialResumeTargetSec = (function() {
            try {
              var search = (window.location && window.location.search) || '';
              var m = /[?&]t=([0-9]+)/.exec(search);
              if (m && m[1]) {
                var secs = Number(m[1]);
                if (Number.isFinite(secs) && secs > 1) return secs;
              }
            } catch (_) {}
            return null;
          })();
          var initialResumeSettled = (initialResumeTargetSec === null);

          // Buffer-resume frozen video frame detector (VideoToolbox/MSE stall where audio plays
          // while decoded video frames remain frozen).
          var frozenBaseVideoTime = null;
          var frozenBaseWallMs = 0;
          var frozenBaseFrames = null;
          var frozenRecoveryCount = 0;
          var lastFrozenRecoveryMs = 0;

          var programmaticSeekTarget = null;
          var programmaticSeekAnyTarget = false;
          var programmaticSeekExpiresAt = 0;
          var lastObservedTimeSec = null;
          var lastObservedWallMs = null;
          var wasPlayingLastTick = false;
          var lastObservedVideoId = null;
          var hasObservedPlayingFrame = false;
          var initialStartupGuardUntilMs = (initialResumeTargetSec === null) ? (Date.now() + 2500) : 0;
          var lastScrubPostedAt = 0;
          var pendingScrubTimer = null;
          var pendingScrubTarget = null;
          var lastReadyVideoId = null;
          var lastEndedVideoId = null;
          var lastLiveEdgeJumpVideoId = null;
          var lastHarvestedRelatedVideoId = null;
          var lastErrorMessage = null;
          var wasAdShowing = false;
          var programmaticCaptionsOverride = null;
          var captionsLoadRetryTimer = null;
          var desiredVolume = 1.0;
          var nativeAudioEngineActive = false;
          var userMuted = false;
          var temporarySponsorMuted = false;
          var localRatingOverrides = {};
          var ratingRequestSeqByVideo = {};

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
            if (cachedPlayer && cachedPlayer.isConnected !== false) return cachedPlayer;
            var byId = typeof document.getElementById === 'function'
              ? document.getElementById('movie_player')
              : null;
            if (byId) {
              cachedPlayer = byId;
              return byId;
            }
            var queried = typeof document.querySelector === 'function'
              ? document.querySelector('.html5-video-player')
              : null;
            if (queried) cachedPlayer = queried;
            return queried;
          }

          function findVideo() {
            if (typeof document === 'undefined' || typeof document.querySelector !== 'function') return null;
            if (cachedVideo && cachedVideo.isConnected !== false) {
              if (cachedVideo.classList && cachedVideo.classList.contains('html5-main-video')) {
                return cachedVideo;
              }
              var main = document.querySelector('video.html5-main-video');
              if (main) {
                cachedVideo = main;
                return main;
              }
              return cachedVideo;
            }
            var v = document.querySelector('video.html5-main-video') || document.querySelector('video');
            if (v) cachedVideo = v;
            return v;
          }

          function isAdShowing(player) {
            try {
              if (player && player.classList) {
                if (player.classList.contains('ad-showing') || player.classList.contains('ad-interrupting')) {
                  return true;
                }
              }
              if (player && typeof player.getAdState === 'function') {
                if (player.getAdState() === 1) return true;
              }
              if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
                var adOverlay = document.querySelector('.ytp-ad-player-overlay, .ytp-ad-player-overlay-layout, .html5-video-player.ad-showing');
                if (adOverlay) return true;
              }
            } catch (_) {}
            return false;
          }

          function isLiveBadgeActive(badge) {
            if (!badge) return false;
            if (badge.classList && badge.classList.contains('ytp-live-badge-is-livehead')) {
              return true;
            }
            if (badge.disabled) return false;
            if (badge.offsetWidth > 0) return true;
            if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
              if (document.querySelector('.ytp-time-display.ytp-live')) return true;
            }
            return false;
          }

          function readDecodedVideoFrames(video) {
            if (!video) return null;
            try {
              if (typeof video.getVideoPlaybackQuality === 'function') {
                var q = video.getVideoPlaybackQuality();
                if (q && typeof q.totalVideoFrames === 'number' && Number.isFinite(q.totalVideoFrames)) {
                  return q.totalVideoFrames;
                }
              }
              if (typeof video.webkitDecodedFrameCount === 'number' && Number.isFinite(video.webkitDecodedFrameCount)) {
                return video.webkitDecodedFrameCount;
              }
            } catch (_) {}
            return null;
          }

          function resetFrozenFrameBaseline() {
            frozenBaseVideoTime = null;
            frozenBaseWallMs = 0;
            frozenBaseFrames = null;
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
              var pathname = window.location && window.location.pathname ? String(window.location.pathname) : '';
              var shortsMatch = pathname.match(/^\\/shorts\\/([^/?#]+)/);
              if (shortsMatch && shortsMatch[1]) {
                return decodeURIComponent(shortsMatch[1]);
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

          function isDomErrorNodeVisible(node) {
            if (!node) return false;
            try {
              if (node.hidden === true) return false;
              if (typeof node.closest === 'function' && node.closest('[hidden]')) return false;
              if (typeof window !== 'undefined' && typeof window.getComputedStyle === 'function') {
                var style = window.getComputedStyle(node);
                if (style && (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0')) {
                  return false;
                }
              }
              if (typeof node.getBoundingClientRect === 'function') {
                var rect = node.getBoundingClientRect();
                if (rect && rect.width === 0 && rect.height === 0) return false;
              }
            } catch (_) {}
            return true;
          }

          function detectUnavailableReason(player, video, durationSec) {
            if (video && video.error) {
              return video.error.message || ('MediaError code ' + String(video.error.code || 'unknown'));
            }
            var playabilityOK = false;
            try {
              if (player && typeof player.getPlayerResponse === 'function') {
                var resp = player.getPlayerResponse();
                var statusObj = resp && resp.playabilityStatus;
                if (statusObj && typeof statusObj.status === 'string') {
                  var status = statusObj.status.toUpperCase();
                  if (status === 'OK') {
                    playabilityOK = true;
                  } else if (
                    status === 'ERROR'
                    || status === 'UNPLAYABLE'
                    || status === 'LOGIN_REQUIRED'
                    || status === 'LIVE_STREAM_OFFLINE'
                    || status === 'CONTENT_CHECK_REQUIRED'
                    || status === 'AGE_CHECK_REQUIRED'
                  ) {
                    return String(statusObj.reason || ('Playback status: ' + status));
                  }
                }
              }
            } catch (_) {}

            if (playabilityOK && typeof durationSec === 'number' && durationSec > 0) {
              return null;
            }

            if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
              try {
                var selectors = [
                  '.ytp-error-content-wrap-reason',
                  'yt-playability-error-supported-renderers',
                  '.ytp-error'
                ];
                for (var s = 0; s < selectors.length; s++) {
                  var errNode = document.querySelector(selectors[s]);
                  if (errNode && isDomErrorNodeVisible(errNode)) {
                    var text = String(errNode.textContent || '').trim();
                    if (text.length > 0) return text;
                  }
                }
              } catch (_) {}
            }
            return null;
          }

          function resolveAudioTelemetry() {
            var gainDb = 0.0;
            var estimatedLUFS = DEFAULT_LUFS;
            var contentLoudnessDb = null;
            try {
              if (window.__tubeguideAudio && typeof window.__tubeguideAudio.getTelemetry === 'function') {
                var audio = window.__tubeguideAudio.getTelemetry();
                if (audio && typeof audio.gainDb === 'number' && Number.isFinite(audio.gainDb)) {
                  gainDb = audio.gainDb;
                }
                if (audio && typeof audio.estimatedLUFS === 'number' && Number.isFinite(audio.estimatedLUFS)) {
                  estimatedLUFS = audio.estimatedLUFS;
                }
                if (audio && typeof audio.contentLoudnessDb === 'number' && Number.isFinite(audio.contentLoudnessDb)) {
                  contentLoudnessDb = audio.contentLoudnessDb;
                }
              }
            } catch (_) {}
            return { gainDb: gainDb, estimatedLUFS: estimatedLUFS, contentLoudnessDb: contentLoudnessDb };
          }

          function resolveCaptionsEnabled(player, video) {
            try {
              if (player && typeof player.getOption === 'function') {
                var track = player.getOption('captions', 'track');
                if (track && typeof track === 'object') {
                  if (typeof track.languageCode === 'string' && track.languageCode.length > 0) {
                    return true;
                  }
                  if (Object.keys(track).length === 0) {
                    return false;
                  }
                }
              }
            } catch (_) {}
            if (programmaticCaptionsOverride !== null) {
              return programmaticCaptionsOverride;
            }
            try {
              if (video && video.textTracks && video.textTracks.length > 0) {
                for (var i = 0; i < video.textTracks.length; i++) {
                  var tt = video.textTracks[i];
                  if (tt && tt.mode === 'showing') return true;
                }
              }
            } catch (_) {}
            try {
              if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
                var btn = document.querySelector('.ytp-subtitles-button');
                if (btn && typeof btn.getAttribute === 'function') {
                  var pressed = btn.getAttribute('aria-pressed');
                  if (pressed === 'true') return true;
                  if (pressed === 'false') return false;
                }
              }
            } catch (_) {}
            return false;
          }

          function normalizeVideoRating(value) {
            var raw = String(value || '').toLowerCase();
            if (raw === 'like') return 'like';
            if (raw === 'dislike') return 'dislike';
            return 'none';
          }

          function resolveVideoRating(videoId) {
            var vid = String(videoId || '').trim();
            if (vid && Object.prototype.hasOwnProperty.call(localRatingOverrides, vid)) {
              return normalizeVideoRating(localRatingOverrides[vid]);
            }
            try {
              if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
                var likeSelectors = [
                  'like-button-view-model button[aria-pressed]',
                  'segmented-like-dislike-button-view-model like-button-view-model button',
                  '#segmented-like-button button[aria-pressed]',
                  'ytd-segmented-like-dislike-button-renderer like-button-view-model button'
                ];
                for (var i = 0; i < likeSelectors.length; i++) {
                  var likeBtn = document.querySelector(likeSelectors[i]);
                  if (likeBtn && typeof likeBtn.getAttribute === 'function') {
                    if (likeBtn.getAttribute('aria-pressed') === 'true') return 'like';
                  }
                }
                var dislikeSelectors = [
                  'dislike-button-view-model button[aria-pressed]',
                  'segmented-like-dislike-button-view-model dislike-button-view-model button',
                  '#segmented-dislike-button button[aria-pressed]',
                  'ytd-segmented-like-dislike-button-renderer dislike-button-view-model button'
                ];
                for (var j = 0; j < dislikeSelectors.length; j++) {
                  var dislikeBtn = document.querySelector(dislikeSelectors[j]);
                  if (dislikeBtn && typeof dislikeBtn.getAttribute === 'function') {
                    if (dislikeBtn.getAttribute('aria-pressed') === 'true') return 'dislike';
                  }
                }
              }
            } catch (_) {}
            try {
              var initialData = window.ytInitialData;
              var currentEndpointVid = initialData
                && initialData.currentVideoEndpoint
                && initialData.currentVideoEndpoint.watchEndpoint
                && initialData.currentVideoEndpoint.watchEndpoint.videoId;
              if (initialData && (!vid || !currentEndpointVid || currentEndpointVid === vid)) {
                var mutations = initialData.frameworkUpdates
                  && initialData.frameworkUpdates.entityBatchUpdate
                  && initialData.frameworkUpdates.entityBatchUpdate.mutations;
                if (Array.isArray(mutations)) {
                  for (var m = 0; m < mutations.length; m++) {
                    var entity = mutations[m] && mutations[m].payload && mutations[m].payload.likeStatusEntity;
                    if (entity && typeof entity.likeStatus === 'string') {
                      var st = entity.likeStatus.toUpperCase();
                      if (st === 'LIKE') return 'like';
                      if (st === 'DISLIKE') return 'dislike';
                      if (st === 'INDIFFERENT') return 'none';
                    }
                  }
                }
              }
            } catch (_) {}
            return 'none';
          }

          function extractYouTubeText(obj) {
            if (!obj) return '';
            if (typeof obj === 'string') return obj.trim();
            if (typeof obj.simpleText === 'string') return obj.simpleText.trim();
            if (typeof obj.content === 'string') return obj.content.trim();
            if (Array.isArray(obj.runs)) {
              var out = '';
              for (var i = 0; i < obj.runs.length; i++) {
                if (obj.runs[i] && typeof obj.runs[i].text === 'string') {
                  out += obj.runs[i].text;
                }
              }
              return out.trim();
            }
            return '';
          }

          function parseDurationClockSec(text) {
            var trimmed = String(text || '').trim();
            if (!trimmed || trimmed.indexOf(':') === -1) return null;
            var parts = trimmed.split(':');
            if (parts.length < 2 || parts.length > 3) return null;
            var total = 0;
            for (var i = 0; i < parts.length; i++) {
              var n = parseInt(parts[i], 10);
              if (!Number.isFinite(n) || n < 0) return null;
              total = total * 60 + n;
            }
            return total > 0 ? total : null;
          }

          function parseCompactViewCount(text) {
            var lower = String(text || '').toLowerCase();
            if (!lower || (lower.indexOf('view') === -1 && lower.indexOf('watching') === -1)) return null;
            var m = /([0-9][0-9.,]*)\\s*([kmb])?/.exec(lower);
            if (!m || !m[1]) return null;
            var raw = m[1];
            var suffix = m[2] || '';
            var cleaned = suffix ? raw.replace(/,/g, '') : raw.replace(/[.,]/g, '');
            var value = parseFloat(cleaned);
            if (!Number.isFinite(value) || value < 0) return null;
            var mult = 1;
            if (suffix === 'k') mult = 1000;
            else if (suffix === 'm') mult = 1000000;
            else if (suffix === 'b') mult = 1000000000;
            return Math.round(value * mult);
          }

          function harvestRelatedVideosIfAvailable(sourceVideoId) {
            var vid = String(sourceVideoId || '').trim();
            if (!vid || lastHarvestedRelatedVideoId === vid) return false;
            try {
              var results = null;
              var initialData = window.ytInitialData;
              var endpointVid = initialData
                && initialData.currentVideoEndpoint
                && initialData.currentVideoEndpoint.watchEndpoint
                && initialData.currentVideoEndpoint.watchEndpoint.videoId;
              if (initialData && (!endpointVid || endpointVid === vid)) {
                results = initialData.contents
                  && initialData.contents.twoColumnWatchNextResults
                  && initialData.contents.twoColumnWatchNextResults.secondaryResults
                  && initialData.contents.twoColumnWatchNextResults.secondaryResults.secondaryResults
                  && initialData.contents.twoColumnWatchNextResults.secondaryResults.secondaryResults.results;
              }
              if ((!Array.isArray(results) || results.length === 0) && typeof document !== 'undefined' && typeof document.querySelector === 'function') {
                var secEl = document.querySelector('ytd-watch-next-secondary-results-renderer');
                if (secEl && secEl.data && Array.isArray(secEl.data.results)) {
                  results = secEl.data.results;
                }
              }
              if (!Array.isArray(results) || results.length === 0) return false;

              var items = [];
              var seen = {};
              for (var i = 0; i < results.length && items.length < 12; i++) {
                var entry = results[i];
                if (!entry || typeof entry !== 'object') continue;

                var compact = entry.compactVideoRenderer;
                if (compact && typeof compact.videoId === 'string') {
                  var cVid = compact.videoId.trim();
                  if (!cVid || cVid === vid || seen[cVid]) continue;
                  var cUrl = (compact.navigationEndpoint && compact.navigationEndpoint.commandMetadata && compact.navigationEndpoint.commandMetadata.webCommandMetadata && compact.navigationEndpoint.commandMetadata.webCommandMetadata.url) || '';
                  if (cUrl.indexOf('/shorts/') !== -1) continue;
                  var cTitle = extractYouTubeText(compact.title);
                  if (!cTitle) continue;
                  var lengthStr = extractYouTubeText(compact.lengthText);
                  if (!lengthStr && Array.isArray(compact.thumbnailOverlays)) {
                    for (var o = 0; o < compact.thumbnailOverlays.length; o++) {
                      var ts = compact.thumbnailOverlays[o] && compact.thumbnailOverlays[o].thumbnailOverlayTimeStatusRenderer;
                      if (ts && ts.style === 'LIVE') { lengthStr = 'LIVE'; break; }
                      if (ts && ts.text) { lengthStr = extractYouTubeText(ts.text); break; }
                    }
                  }
                  var upperLen = String(lengthStr || '').toUpperCase();
                  if (upperLen === 'LIVE' || upperLen === 'UPCOMING' || upperLen === 'SHORTS') continue;
                  var durationSec = parseDurationClockSec(lengthStr);
                  var byline = compact.longBylineText || compact.shortBylineText;
                  var channelTitle = extractYouTubeText(byline) || null;
                  var channelId = null;
                  if (byline && Array.isArray(byline.runs)) {
                    for (var r = 0; r < byline.runs.length; r++) {
                      var bid = byline.runs[r] && byline.runs[r].navigationEndpoint && byline.runs[r].navigationEndpoint.browseEndpoint && byline.runs[r].navigationEndpoint.browseEndpoint.browseId;
                      if (typeof bid === 'string' && bid.indexOf('UC') === 0) { channelId = bid; break; }
                    }
                  }
                  var viewCount = parseCompactViewCount(extractYouTubeText(compact.viewCountText) || extractYouTubeText(compact.shortViewCountText));
                  var thumbURL = null;
                  if (compact.thumbnail && Array.isArray(compact.thumbnail.thumbnails) && compact.thumbnail.thumbnails.length > 0) {
                    var lastT = compact.thumbnail.thumbnails[compact.thumbnail.thumbnails.length - 1];
                    if (lastT && typeof lastT.url === 'string') thumbURL = lastT.url;
                  }
                  seen[cVid] = true;
                  items.push({
                    videoId: cVid,
                    title: cTitle,
                    channelId: channelId,
                    channelTitle: channelTitle,
                    durationSec: durationSec,
                    viewCount: viewCount,
                    thumbnailURL: thumbURL,
                    rank: items.length
                  });
                  continue;
                }

                var lockup = entry.lockupViewModel;
                if (lockup && typeof lockup === 'object') {
                  var contentType = String(lockup.contentType || '');
                  if (contentType && contentType !== 'LOCKUP_CONTENT_TYPE_VIDEO') continue;
                  var lVid = (typeof lockup.contentId === 'string' && lockup.contentId.length === 11)
                    ? lockup.contentId
                    : (lockup.rendererContext && lockup.rendererContext.commandContext && lockup.rendererContext.commandContext.onTap && lockup.rendererContext.commandContext.onTap.innertubeCommand && lockup.rendererContext.commandContext.onTap.innertubeCommand.watchEndpoint && lockup.rendererContext.commandContext.onTap.innertubeCommand.watchEndpoint.videoId);
                  if (!lVid || typeof lVid !== 'string' || lVid === vid || seen[lVid]) continue;
                  var meta = lockup.metadata && lockup.metadata.lockupMetadataViewModel;
                  var lTitle = extractYouTubeText(meta && meta.title);
                  if (!lTitle) continue;
                  var lChannelTitle = null;
                  var lChannelId = null;
                  var lViewCount = null;
                  var rows = meta && meta.metadata && meta.metadata.contentMetadataViewModel && meta.metadata.contentMetadataViewModel.metadataRows;
                  if (Array.isArray(rows)) {
                    for (var rowIdx = 0; rowIdx < rows.length; rowIdx++) {
                      var parts = rows[rowIdx] && rows[rowIdx].metadataParts;
                      if (!Array.isArray(parts)) continue;
                      for (var pIdx = 0; pIdx < parts.length; pIdx++) {
                        var pText = extractYouTubeText(parts[pIdx] && parts[pIdx].text);
                        if (!pText) continue;
                        if (rowIdx === 0 && !lChannelTitle) lChannelTitle = pText;
                        else if (lViewCount === null) {
                          var vc = parseCompactViewCount(pText);
                          if (vc !== null) lViewCount = vc;
                        }
                      }
                    }
                  }
                  var avatarBrowseId = meta && meta.image && meta.image.decoratedAvatarViewModel && meta.image.decoratedAvatarViewModel.rendererContext && meta.image.decoratedAvatarViewModel.rendererContext.commandContext && meta.image.decoratedAvatarViewModel.rendererContext.commandContext.onTap && meta.image.decoratedAvatarViewModel.rendererContext.commandContext.onTap.innertubeCommand && meta.image.decoratedAvatarViewModel.rendererContext.commandContext.onTap.innertubeCommand.browseEndpoint && meta.image.decoratedAvatarViewModel.rendererContext.commandContext.onTap.innertubeCommand.browseEndpoint.browseId;
                  if (typeof avatarBrowseId === 'string' && avatarBrowseId.indexOf('UC') === 0) {
                    lChannelId = avatarBrowseId;
                  }
                  var lDurationSec = null;
                  var isLiveLockup = false;
                  var lThumbURL = null;
                  var thumbVM = lockup.contentImage && lockup.contentImage.thumbnailViewModel;
                  if (thumbVM) {
                    var srcs = thumbVM.image && thumbVM.image.sources;
                    if (Array.isArray(srcs) && srcs.length > 0 && srcs[srcs.length - 1] && typeof srcs[srcs.length - 1].url === 'string') {
                      lThumbURL = srcs[srcs.length - 1].url;
                    }
                    if (Array.isArray(thumbVM.overlays)) {
                      for (var ov = 0; ov < thumbVM.overlays.length; ov++) {
                        var badges = thumbVM.overlays[ov] && thumbVM.overlays[ov].thumbnailOverlayBadgeViewModel && thumbVM.overlays[ov].thumbnailOverlayBadgeViewModel.thumbnailBadges;
                        if (!Array.isArray(badges)) continue;
                        for (var b = 0; b < badges.length; b++) {
                          var bvm = badges[b] && badges[b].thumbnailBadgeViewModel;
                          var bText = String((bvm && bvm.text) || '').trim();
                          var bUpper = bText.toUpperCase();
                          if (bUpper === 'LIVE' || bUpper === 'UPCOMING' || bUpper === 'SHORTS' || (bvm && bvm.badgeStyle === 'THUMBNAIL_OVERLAY_BADGE_STYLE_LIVE')) {
                            isLiveLockup = true;
                          } else if (lDurationSec === null) {
                            lDurationSec = parseDurationClockSec(bText);
                          }
                        }
                      }
                    }
                  }
                  if (isLiveLockup) continue;
                  seen[lVid] = true;
                  items.push({
                    videoId: lVid,
                    title: lTitle,
                    channelId: lChannelId,
                    channelTitle: lChannelTitle,
                    durationSec: lDurationSec,
                    viewCount: lViewCount,
                    thumbnailURL: lThumbURL,
                    rank: items.length
                  });
                }
              }

              if (items.length === 0) return false;
              lastHarvestedRelatedVideoId = vid;
              postBridgeMessage({
                type: 'relatedVideos',
                sourceVideoId: vid,
                items: items
              });
              return true;
            } catch (_) {
              return false;
            }
          }

          function applyEffectiveMuteState(player, video, syncPersistedPlayer) {
            var shouldMuteVideo = Boolean(userMuted || temporarySponsorMuted);
            try {
              if (player && syncPersistedPlayer) {
                if (userMuted && typeof player.mute === 'function') {
                  player.mute();
                } else if (!userMuted && typeof player.unMute === 'function') {
                  player.unMute();
                }
              } else if (player && userMuted && typeof player.mute === 'function') {
                player.mute();
              }
              if (video) {
                video.muted = shouldMuteVideo;
              }
            } catch (_) {}
          }

          function applyEffectiveVolume() {
            var player = findPlayer();
            var video = findVideo();
            var audio = window.__tubeguideAudio;
            var effective = nativeAudioEngineActive ? 1.0 : desiredVolume;
            var webAudioActive = false;
            if (!nativeAudioEngineActive && audio && typeof audio.isGraphAttached === 'function' && audio.isGraphAttached()) {
              var audioMode = null;
              try {
                if (typeof audio.getTelemetry === 'function') {
                  var t = audio.getTelemetry();
                  audioMode = t && t.mode ? String(t.mode) : null;
                }
              } catch (_) {}
              webAudioActive = Boolean(audioMode && audioMode !== 'off');
            }
            if (audio && typeof audio.setOutputVolume === 'function') {
              audio.setOutputVolume(effective);
            }
            try {
              var elementVolume = webAudioActive ? 1.0 : effective;
              if (player && typeof player.setVolume === 'function') {
                player.setVolume(Math.round(elementVolume * 100));
              }
              if (video) {
                video.volume = elementVolume;
              }
              // YouTube's player.setVolume(>0) implicitly unmutes; immediately re-enforce
              // explicit user mute and active SponsorBlock temporary mute without touching
              // YouTube's persisted mute preference unless the user explicitly muted!
              if (userMuted || temporarySponsorMuted) {
                applyEffectiveMuteState(player, video, false);
              }
              return true;
            } catch (_) {}
            return false;
          }

          function readCookieRaw(name) {
            try {
              var parts = String((typeof document !== 'undefined' && document.cookie) || '').split(';');
              for (var i = 0; i < parts.length; i++) {
                var idx = parts[i].indexOf('=');
                if (idx < 0) continue;
                var k = parts[i].slice(0, idx).trim();
                if (k === name) return parts[i].slice(idx + 1).trim();
              }
            } catch (_) {}
            return null;
          }

          function sha1HexAsync(text) {
            var bytes = new TextEncoder().encode(text);
            return window.crypto.subtle.digest('SHA-1', bytes).then(function(digest) {
              return Array.from(new Uint8Array(digest)).map(function(b) {
                return b.toString(16).padStart(2, '0');
              }).join('');
            });
          }

          function buildYouTubeAuthHeaderAsync() {
            if (!window.crypto || !window.crypto.subtle) return Promise.resolve(null);
            var origin = (window.location && window.location.origin) || 'https://www.youtube.com';
            var ts = Math.floor(Date.now() / 1000);
            var pairs = [
              ['SAPISIDHASH', readCookieRaw('SAPISID')],
              ['SAPISID1PHASH', readCookieRaw('__Secure-1PAPISID')],
              ['SAPISID3PHASH', readCookieRaw('__Secure-3PAPISID')]
            ];
            var tasks = [];
            for (var i = 0; i < pairs.length; i++) {
              if (!pairs[i][1]) continue;
              (function(scheme, val) {
                tasks.push(sha1HexAsync(ts + ' ' + val + ' ' + origin).then(function(hash) {
                  return scheme + ' ' + ts + '_' + hash;
                }));
              })(pairs[i][0], pairs[i][1]);
            }
            if (tasks.length === 0) return Promise.resolve(null);
            return Promise.all(tasks).then(function(tokens) {
              return tokens.join(' ');
            }).catch(function() { return null; });
          }

          function isInProgrammaticSeekWindow() {
            var nowMs = Date.now();
            if (programmaticSeekExpiresAt === 0) return false;
            if (nowMs > programmaticSeekExpiresAt) {
              programmaticSeekTarget = null;
              programmaticSeekAnyTarget = false;
              programmaticSeekExpiresAt = 0;
              return false;
            }
            return true;
          }

          function isWithinInternalQualitySeekWindow(targetTimeSec) {
            var nowMs = Date.now();
            if (typeof window === 'undefined' || !window.__tubeguideInternalSeekUntilMs || nowMs > window.__tubeguideInternalSeekUntilMs) {
              return false;
            }
            // Quality switches only re-seek near the current playback position; never swallow large user scrubs.
            if (lastObservedTimeSec === null) return true;
            return Math.abs(targetTimeSec - lastObservedTimeSec) <= 2.5;
          }

          function isProgrammaticSeek(targetTimeSec) {
            var nowMs = Date.now();
            if (isWithinInternalQualitySeekWindow(targetTimeSec)) {
              return true;
            }
            if (!initialResumeSettled && initialResumeTargetSec !== null) {
              if (Math.abs(targetTimeSec - initialResumeTargetSec) <= 5.0) {
                initialResumeSettled = true;
                return true;
              }
            }
            // Treat YouTube Premium's automatic server-side resume jump right at load before
            // the first active playing frame as programmatic rather than a manual user scrub.
            if (!hasObservedPlayingFrame
                && initialResumeTargetSec === null
                && initialStartupGuardUntilMs > 0
                && nowMs <= initialStartupGuardUntilMs
                && (lastObservedTimeSec === null || lastObservedTimeSec <= 1.0)
                && targetTimeSec > 1.0) {
              return true;
            }
            if (!isInProgrammaticSeekWindow()) return false;
            if (programmaticSeekAnyTarget) return true;
            if (programmaticSeekTarget === null) return false;
            if (Math.abs(targetTimeSec - programmaticSeekTarget) <= 5.0) return true;
            // Ignore pre-seek `seeking` events emitted at the old timestamp right as `player.seekTo()` starts.
            if (lastObservedTimeSec !== null && Math.abs(targetTimeSec - lastObservedTimeSec) <= 1.5) {
              return true;
            }
            return false;
          }

          function postUserScrubNow(timeSec, videoId, nowMs) {
            lastScrubPostedAt = nowMs;
            lastObservedTimeSec = timeSec;
            lastObservedWallMs = nowMs;
            postBridgeMessage({
              type: 'userScrub',
              timeSec: timeSec,
              videoId: videoId || ''
            });
          }

          function handleManualScrub(timeSec, videoId) {
            if (typeof timeSec !== 'number' || !Number.isFinite(timeSec) || timeSec < 0) return;
            if (isProgrammaticSeek(timeSec)) {
              lastObservedTimeSec = timeSec;
              lastObservedWallMs = Date.now();
              return;
            }
            programmaticSeekTarget = null;
            programmaticSeekAnyTarget = false;
            programmaticSeekExpiresAt = 0;
            var nowMs = Date.now();
            var elapsedSincePost = nowMs - lastScrubPostedAt;
            if (elapsedSincePost >= 200) {
              if (pendingScrubTimer && typeof clearTimeout === 'function') {
                clearTimeout(pendingScrubTimer);
                pendingScrubTimer = null;
              }
              pendingScrubTarget = null;
              postUserScrubNow(timeSec, videoId, nowMs);
            } else {
              // Trailing-edge flush so rapid consecutive scrubs (e.g. double arrow taps) never drop the final target.
              pendingScrubTarget = { timeSec: timeSec, videoId: videoId || '' };
              if (!pendingScrubTimer && typeof setTimeout === 'function') {
                var remainingMs = Math.max(10, 200 - elapsedSincePost);
                pendingScrubTimer = setTimeout(function() {
                  pendingScrubTimer = null;
                  var pending = pendingScrubTarget;
                  pendingScrubTarget = null;
                  if (pending) {
                    postUserScrubNow(pending.timeSec, pending.videoId, Date.now());
                  }
                }, remainingMs);
              }
            }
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

          function unbindVideoListeners() {
            if (boundVideo && boundHandlers && typeof boundVideo.removeEventListener === 'function') {
              try {
                boundVideo.removeEventListener('seeking', boundHandlers.seeking);
                boundVideo.removeEventListener('seeked', boundHandlers.seeked);
                boundVideo.removeEventListener('ended', boundHandlers.ended);
                boundVideo.removeEventListener('loadedmetadata', boundHandlers.loadedmetadata);
                boundVideo.removeEventListener('error', boundHandlers.error);
                boundVideo.removeEventListener('waiting', boundHandlers.waiting);
                boundVideo.removeEventListener('stalled', boundHandlers.stalled);
              } catch (_) {}
            }
            boundVideo = null;
            boundHandlers = null;
          }

          function bindVideoListeners(video) {
            if (!video || video === boundVideo || typeof video.addEventListener !== 'function') return;
            unbindVideoListeners();
            boundVideo = video;

            var onSeeking = function() {
              var player = findPlayer();
              if (isAdShowing(player)) return;
              var videoId = resolveVideoId(player);
              resetFrozenFrameBaseline();
              handleManualScrub(Number(video.currentTime), videoId);
            };
            var onSeeked = function() {
              var ct = Number(video.currentTime);
              if (programmaticSeekExpiresAt > 0 && Number.isFinite(ct)) {
                if (programmaticSeekAnyTarget || (programmaticSeekTarget !== null && Math.abs(ct - programmaticSeekTarget) <= 5.0)) {
                  programmaticSeekTarget = null;
                  programmaticSeekAnyTarget = false;
                  programmaticSeekExpiresAt = 0;
                }
              }
            };
            var onEnded = function() {
              var player = findPlayer();
              if (isAdShowing(player)) return;
              var videoId = resolveVideoId(player);
              emitEndedOnce(videoId);
            };
            var onLoadedMetadata = function() {
              var player = findPlayer();
              if (isAdShowing(player)) return;
              var videoId = resolveVideoId(player);
              if (videoId && lastReadyVideoId !== videoId) {
                lastReadyVideoId = videoId;
                lastEndedVideoId = null;
                lastLiveEdgeJumpVideoId = null;
                lastErrorMessage = null;
                if (player && typeof player.setAutonav === 'function') {
                  try { player.setAutonav(false); } catch (_) {}
                }
                if (!hasObservedPlayingFrame) {
                  initialStartupGuardUntilMs = Date.now() + 2500;
                }
                postBridgeMessage({ type: 'ready', videoId: videoId });
              }
            };
            var onError = function() {
              var player = findPlayer();
              if (isAdShowing(player)) return;
              var videoId = resolveVideoId(player);
              var reason = detectUnavailableReason(player, video, 0) || 'Video playback error';
              if (reason !== lastErrorMessage) {
                lastErrorMessage = reason;
                postBridgeMessage({ type: 'error', message: reason, videoId: videoId });
              }
            };
            var onWaitingOrStalled = function() {
              resetFrozenFrameBaseline();
            };

            boundHandlers = {
              seeking: onSeeking,
              seeked: onSeeked,
              ended: onEnded,
              loadedmetadata: onLoadedMetadata,
              error: onError,
              waiting: onWaitingOrStalled,
              stalled: onWaitingOrStalled
            };

            video.addEventListener('seeking', onSeeking);
            video.addEventListener('seeked', onSeeked);
            video.addEventListener('ended', onEnded);
            video.addEventListener('loadedmetadata', onLoadedMetadata);
            video.addEventListener('error', onError);
            video.addEventListener('waiting', onWaitingOrStalled);
            video.addEventListener('stalled', onWaitingOrStalled);
          }

          function pollTelemetry(forceFull) {
            pollTickCounter += 1;
            var player = findPlayer();
            var video = findVideo();
            bindVideoListeners(video);

            var videoId = resolveVideoId(player);
            if (videoId && lastObservedVideoId && videoId !== lastObservedVideoId) {
              lastObservedTimeSec = null;
              lastObservedWallMs = null;
              wasPlayingLastTick = false;
              hasObservedPlayingFrame = false;
              initialStartupGuardUntilMs = Date.now() + 2500;
              frozenRecoveryCount = 0;
              programmaticCaptionsOverride = null;
              resetFrozenFrameBaseline();
            }
            if (videoId) {
              lastObservedVideoId = videoId;
            }

            var adShowing = isAdShowing(player);
            var justExitedAd = wasAdShowing && !adShowing;
            wasAdShowing = adShowing;
            if (justExitedAd && videoId && lastReadyVideoId === videoId) {
              lastReadyVideoId = null;
            }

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
              var readyForPlayback = (typeof video.readyState !== 'number') || (video.readyState >= 3);
              isPlaying = !video.paused && !video.ended && readyForPlayback;
            } else if (playerState !== null) {
              isPlaying = (playerState === 1);
            }

            if (video && typeof video.muted === 'boolean') {
              isMuted = video.muted;
            } else if (player && typeof player.isMuted === 'function') {
              try { isMuted = Boolean(player.isMuted()); } catch (_) {}
            }

            if (!adShowing && videoId && lastReadyVideoId !== videoId && (durationSec > 0 || (video && video.readyState >= 1))) {
              lastReadyVideoId = videoId;
              lastEndedVideoId = null;
              lastLiveEdgeJumpVideoId = null;
              lastErrorMessage = null;
              if (player && typeof player.setAutonav === 'function') {
                try { player.setAutonav(false); } catch (_) {}
              }
              if (!hasObservedPlayingFrame) {
                initialStartupGuardUntilMs = Date.now() + 2500;
              }
              postBridgeMessage({ type: 'ready', videoId: videoId });
            }

            if (!initialResumeSettled && initialResumeTargetSec !== null && currentTimeSec >= initialResumeTargetSec - 5.0) {
              initialResumeSettled = true;
            }

            var nowPollMs = Date.now();
            if (!adShowing && lastObservedTimeSec !== null && lastObservedWallMs !== null && durationSec > 0 && !isInProgrammaticSeekWindow()) {
              var elapsedWallSec = Math.max(0, (nowPollMs - lastObservedWallMs) / 1000.0);
              var playbackRate = (video && typeof video.playbackRate === 'number' && Number.isFinite(video.playbackRate) && video.playbackRate > 0)
                ? video.playbackRate
                : 1.0;
              var expectedForwardSec = (isPlaying || wasPlayingLastTick) ? (elapsedWallSec * playbackRate) : 0;
              var deltaVideoSec = currentTimeSec - lastObservedTimeSec;
              var unexpectedJump = (deltaVideoSec < -1.5) || (deltaVideoSec > (expectedForwardSec + 1.75));
              if (unexpectedJump && !isProgrammaticSeek(currentTimeSec)) {
                handleManualScrub(currentTimeSec, videoId);
              }
            }
            if (!adShowing && !pendingScrubTarget) {
              lastObservedTimeSec = currentTimeSec;
              lastObservedWallMs = nowPollMs;
              wasPlayingLastTick = isPlaying;
              if (isPlaying && durationSec > 0) {
                hasObservedPlayingFrame = true;
              }
            }

            // Detect WebKit VideoToolbox/MSE post-buffer stall ONLY while visible, non-ad, non-AirPlay,
            // and safely before EOF so occluded/AirPlay playback never suffers pause/seek glitches.
            var docVisible = (typeof document === 'undefined')
              || (!document.hidden && document.visibilityState !== 'hidden');
            var isWirelessAirPlay = Boolean(video && video.webkitCurrentPlaybackTargetIsWireless);
            var safeBeforeEnd = (durationSec === 0) || (currentTimeSec < (durationSec - 1.0));
            var hasFrameReady = Boolean(video)
              && (typeof video.readyState !== 'number' || video.readyState >= 2);
            if (docVisible && !adShowing && !isWirelessAirPlay && safeBeforeEnd
                && video && !video.paused && !video.ended && currentTimeSec > 0.5 && hasFrameReady) {
              var decodedFrames = readDecodedVideoFrames(video);
              var nowMs = Date.now();
              if (decodedFrames !== null && decodedFrames > 0) {
                if (frozenBaseFrames === null || decodedFrames !== frozenBaseFrames) {
                  frozenBaseFrames = decodedFrames;
                  frozenBaseVideoTime = currentTimeSec;
                  frozenBaseWallMs = nowMs;
                } else if (
                  frozenBaseVideoTime !== null
                  && (currentTimeSec - frozenBaseVideoTime) >= 1.75
                  && (nowMs - frozenBaseWallMs) >= 1750
                  && frozenRecoveryCount < 4
                  && (nowMs - lastFrozenRecoveryMs) >= 8000
                ) {
                  frozenRecoveryCount += 1;
                  lastFrozenRecoveryMs = nowMs;
                  resetFrozenFrameBaseline();
                  var nudgeTarget = (durationSec > 0) ? Math.min(durationSec - 0.5, currentTimeSec + 0.05) : (currentTimeSec + 0.05);
                  if (frozenRecoveryCount >= 2 && typeof video.pause === 'function' && typeof video.play === 'function') {
                    try {
                      video.pause();
                      window.__tubeguidePlayer.seekTo(Math.max(0, nudgeTarget));
                      var p = video.play();
                      if (p && typeof p.catch === 'function') p.catch(function() {});
                    } catch (_) {}
                  } else {
                    window.__tubeguidePlayer.seekTo(Math.max(0, nudgeTarget));
                  }
                }
              }
            } else {
              resetFrozenFrameBaseline();
            }

            if (!adShowing && ((video && video.ended) || playerState === 0)) {
              emitEndedOnce(videoId);
            } else if (!adShowing && durationSec > 0 && currentTimeSec < Math.max(0, durationSec - 1.0) && lastEndedVideoId === videoId) {
              lastEndedVideoId = null;
            }

            var shouldRefreshSlowMetadata = Boolean(forceFull)
              || justExitedAd
              || (lastSlowMetadataVideoId !== videoId)
              || (pollTickCounter % 4 === 1);
            if (shouldRefreshSlowMetadata) {
              lastSlowMetadataVideoId = videoId;
              cachedUnavailableReason = (adShowing || (isPlaying && durationSec > 0)) ? null : detectUnavailableReason(player, video, durationSec);
              cachedQualityLabel = resolveQualityLabel(player);
              cachedCaptionsEnabled = resolveCaptionsEnabled(player, video);
              cachedVideoRating = resolveVideoRating(videoId);
              if (!adShowing && videoId && lastHarvestedRelatedVideoId !== videoId) {
                harvestRelatedVideosIfAvailable(videoId);
              }
            }

            var unavailableReason = cachedUnavailableReason;
            var isUnavailable = unavailableReason !== null;
            if (isUnavailable && unavailableReason !== lastErrorMessage) {
              lastErrorMessage = unavailableReason;
              postBridgeMessage({ type: 'error', message: unavailableReason, videoId: videoId });
            } else if (!isUnavailable) {
              lastErrorMessage = null;
            }

            var audio = resolveAudioTelemetry();

            var payload = {
              type: 'telemetry',
              videoId: videoId,
              currentTimeSec: currentTimeSec,
              durationSec: durationSec,
              isPlaying: isPlaying,
              isMuted: isMuted,
              isCaptionsEnabled: cachedCaptionsEnabled,
              videoRating: cachedVideoRating,
              qualityLabel: cachedQualityLabel,
              loudnessGainDb: audio.gainDb,
              estimatedLUFS: audio.estimatedLUFS,
              contentLoudnessDb: audio.contentLoudnessDb,
              isUnavailable: isUnavailable,
              isAdPlaying: adShowing
            };

            // When paused and unchanged, suppress redundant 4 Hz IPC posts (still emit on forceFull, ad exit, or 1 Hz heartbeat).
            if (!forceFull && !justExitedAd && !isPlaying && !isUnavailable) {
              var pausedKey = String(videoId) + '|' + Math.floor(currentTimeSec) + '|' + Math.floor(durationSec)
                + '|' + String(isMuted) + '|' + String(cachedCaptionsEnabled)
                + '|' + String(cachedVideoRating) + '|' + String(adShowing);
              var nowPostMs = Date.now();
              if (pausedKey === lastPausedTelemetryKey && (nowPostMs - lastPausedPostAtMs) < 1000) {
                return payload;
              }
              lastPausedTelemetryKey = pausedKey;
              lastPausedPostAtMs = nowPostMs;
            } else {
              lastPausedTelemetryKey = null;
            }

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
                  if (vd && typeof vd.isLive === 'boolean') return vd.isLive;
                }
                if (player && typeof player.getPlayerResponse === 'function') {
                  var resp = player.getPlayerResponse();
                  if (resp && resp.videoDetails && typeof resp.videoDetails.isLive === 'boolean') {
                    return resp.videoDetails.isLive;
                  }
                }
                if (player && player.classList && player.classList.contains('ytp-live')) {
                  return true;
                }
                if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
                  if (document.querySelector('.ytp-time-display.ytp-live')) return true;
                  var badge = document.querySelector('.ytp-live-badge');
                  if (isLiveBadgeActive(badge)) {
                    return true;
                  }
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
                if (isLiveBadgeActive(badge)) {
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
              userMuted = Boolean(muted);
              if (!userMuted) {
                temporarySponsorMuted = false;
              }
              var player = findPlayer();
              var video = findVideo();
              applyEffectiveMuteState(player, video, true);
              return Boolean(player || video);
            },
            setVolume: function(level) {
              var parsed = Number(level);
              if (!Number.isFinite(parsed)) return false;
              desiredVolume = Math.min(1.0, Math.max(0.0, parsed));
              return applyEffectiveVolume();
            },
            setNativeAudioEngineActive: function(active) {
              nativeAudioEngineActive = Boolean(active);
              return applyEffectiveVolume();
            },
            setCaptionsEnabled: function(enabled) {
              var want = Boolean(enabled);
              var player = findPlayer();
              var video = findVideo();
              if (captionsLoadRetryTimer && typeof clearTimeout === 'function') {
                clearTimeout(captionsLoadRetryTimer);
                captionsLoadRetryTimer = null;
              }
              var current = resolveCaptionsEnabled(player, video);
              if (current === want) return true;
              var toggled = false;
              try {
                if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
                  var btn = document.querySelector('.ytp-subtitles-button');
                  if (btn && typeof btn.click === 'function') {
                    btn.click();
                    toggled = (resolveCaptionsEnabled(player, video) === want);
                  }
                }
              } catch (_) {}
              if (!toggled && player) {
                try {
                  if (want) {
                    if (typeof player.loadModule === 'function') player.loadModule('captions');
                    if (typeof player.getOption === 'function' && typeof player.setOption === 'function') {
                      var tracks = player.getOption('captions', 'tracklist');
                      if (Array.isArray(tracks) && tracks.length > 0) {
                        player.setOption('captions', 'track', tracks[0]);
                        toggled = true;
                      } else if (typeof setTimeout === 'function') {
                        // loadModule('captions') is asynchronous; retry once after module hydrates.
                        captionsLoadRetryTimer = setTimeout(function() {
                          captionsLoadRetryTimer = null;
                          try {
                            var retryTracks = player.getOption('captions', 'tracklist');
                            if (Array.isArray(retryTracks) && retryTracks.length > 0) {
                              player.setOption('captions', 'track', retryTracks[0]);
                              programmaticCaptionsOverride = true;
                              pollTelemetry(true);
                            }
                          } catch (_) {}
                        }, 350);
                      }
                    }
                  } else {
                    if (typeof player.setOption === 'function') {
                      player.setOption('captions', 'track', {});
                      toggled = true;
                    } else if (typeof player.unloadModule === 'function') {
                      player.unloadModule('captions');
                      toggled = true;
                    }
                  }
                } catch (_) {}
              }
              if (toggled) {
                programmaticCaptionsOverride = want;
              }
              pollTelemetry(true);
              return toggled;
            },
            toggleCaptions: function() {
              var player = findPlayer();
              var video = findVideo();
              var current = resolveCaptionsEnabled(player, video);
              return window.__tubeguidePlayer.setCaptionsEnabled(!current);
            },
            setChannelSubscribed: function(channelId, subscribed) {
              var cid = String(channelId || '').trim();
              var wantSub = Boolean(subscribed);
              if (!cid) {
                postBridgeMessage({ type: 'subscriptionResult', channelId: '', subscribed: wantSub, ok: false, message: 'Missing channel ID.' });
                return false;
              }
              try {
                var ytcfg = window.ytcfg;
                var apiKey = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_API_KEY') : null;
                var context = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT') : null;
                var authUser = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('SESSION_INDEX') : null);
                if (authUser === null || authUser === undefined) authUser = '0';
                var visitorData = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('VISITOR_DATA') : null;
                var pageId = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('DELEGATED_SESSION_ID') : null;
                var clientName = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT_CLIENT_NAME') : null) || 1;
                var clientVersion = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CLIENT_VERSION') : null)
                  || (context && context.client && context.client.clientVersion)
                  || '';

                if (apiKey && context && typeof fetch === 'function') {
                  buildYouTubeAuthHeaderAsync().then(function(authHeader) {
                    if (!authHeader) {
                      postBridgeMessage({ type: 'subscriptionResult', channelId: cid, subscribed: wantSub, ok: false, message: 'YouTube media session cookie unavailable.' });
                      return;
                    }
                    var origin = (window.location && window.location.origin) || 'https://www.youtube.com';
                    var endpoint = wantSub ? '/youtubei/v1/subscription/subscribe' : '/youtubei/v1/subscription/unsubscribe';
                    var headers = {
                      'Content-Type': 'application/json',
                      'Authorization': authHeader,
                      'X-Origin': origin,
                      'X-Goog-AuthUser': String(authUser),
                      'X-Youtube-Client-Name': String(clientName)
                    };
                    if (clientVersion) headers['X-Youtube-Client-Version'] = String(clientVersion);
                    if (visitorData) headers['X-Goog-Visitor-Id'] = String(visitorData);
                    if (pageId) headers['X-Goog-PageId'] = String(pageId);

                    fetch(endpoint + '?key=' + encodeURIComponent(apiKey), {
                      method: 'POST',
                      credentials: 'include',
                      headers: headers,
                      body: JSON.stringify({ context: context, channelIds: [cid] })
                    }).then(function(resp) {
                      postBridgeMessage({
                        type: 'subscriptionResult',
                        channelId: cid,
                        subscribed: wantSub,
                        ok: Boolean(resp && resp.ok),
                        message: resp && resp.ok ? (wantSub ? 'Subscribed on YouTube.' : 'Unsubscribed on YouTube.') : ('HTTP ' + String(resp ? resp.status : 'error'))
                      });
                    }).catch(function(err) {
                      postBridgeMessage({
                        type: 'subscriptionResult',
                        channelId: cid,
                        subscribed: wantSub,
                        ok: false,
                        message: String(err || 'Network error')
                      });
                    });
                  }).catch(function(err) {
                    postBridgeMessage({
                      type: 'subscriptionResult',
                      channelId: cid,
                      subscribed: wantSub,
                      ok: false,
                      message: String(err || 'Auth header error')
                    });
                  });
                  return true;
                }
              } catch (_) {}
              postBridgeMessage({ type: 'subscriptionResult', channelId: cid, subscribed: wantSub, ok: false, message: 'InnerTube context unavailable.' });
              return false;
            },
            setVideoRating: function(videoId, rating) {
              var vid = String(videoId || '').trim();
              if (!vid) {
                var activePlayer = findPlayer();
                vid = resolveVideoId(activePlayer);
              }
              var targetRating = normalizeVideoRating(rating);
              if (!vid) {
                postBridgeMessage({ type: 'ratingResult', videoId: '', rating: targetRating, ok: false, message: 'Missing video ID.' });
                return false;
              }
              var reqSeq = (ratingRequestSeqByVideo[vid] || 0) + 1;
              ratingRequestSeqByVideo[vid] = reqSeq;
              var hadOverride = Object.prototype.hasOwnProperty.call(localRatingOverrides, vid);
              var previousOverride = localRatingOverrides[vid];
              var restoreOverride = function() {
                if (ratingRequestSeqByVideo[vid] !== reqSeq) return;
                if (hadOverride) {
                  localRatingOverrides[vid] = previousOverride;
                } else {
                  delete localRatingOverrides[vid];
                }
                pollTelemetry();
              };
              try {
                var ytcfg = window.ytcfg;
                var apiKey = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_API_KEY') : null;
                var context = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT') : null;
                var authUser = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('SESSION_INDEX') : null);
                if (authUser === null || authUser === undefined) authUser = '0';
                var visitorData = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('VISITOR_DATA') : null;
                var pageId = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('DELEGATED_SESSION_ID') : null;
                var clientName = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT_CLIENT_NAME') : null) || 1;
                var clientVersion = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CLIENT_VERSION') : null)
                  || (context && context.client && context.client.clientVersion)
                  || '';

                if (apiKey && context && typeof fetch === 'function') {
                  localRatingOverrides[vid] = targetRating;
                  pollTelemetry(true);
                  buildYouTubeAuthHeaderAsync().then(function(authHeader) {
                    if (ratingRequestSeqByVideo[vid] !== reqSeq) return;
                    if (!authHeader) {
                      restoreOverride();
                      postBridgeMessage({ type: 'ratingResult', videoId: vid, rating: targetRating, ok: false, message: 'YouTube media session cookie unavailable.' });
                      return;
                    }
                    var origin = (window.location && window.location.origin) || 'https://www.youtube.com';
                    var endpoint = targetRating === 'like'
                      ? '/youtubei/v1/like/like'
                      : (targetRating === 'dislike' ? '/youtubei/v1/like/dislike' : '/youtubei/v1/like/removelike');
                    var headers = {
                      'Content-Type': 'application/json',
                      'Authorization': authHeader,
                      'X-Origin': origin,
                      'X-Goog-AuthUser': String(authUser),
                      'X-Youtube-Client-Name': String(clientName)
                    };
                    if (clientVersion) headers['X-Youtube-Client-Version'] = String(clientVersion);
                    if (visitorData) headers['X-Goog-Visitor-Id'] = String(visitorData);
                    if (pageId) headers['X-Goog-PageId'] = String(pageId);

                    fetch(endpoint + '?key=' + encodeURIComponent(apiKey), {
                      method: 'POST',
                      credentials: 'include',
                      headers: headers,
                      body: JSON.stringify({ context: context, target: { videoId: vid } })
                    }).then(function(resp) {
                      if (ratingRequestSeqByVideo[vid] !== reqSeq) return;
                      var ok = Boolean(resp && resp.ok);
                      if (!ok) {
                        restoreOverride();
                      }
                      var successMessage = targetRating === 'like'
                        ? 'Liked video on YouTube.'
                        : (targetRating === 'dislike' ? 'Disliked video on YouTube.' : 'Cleared rating on YouTube.');
                      postBridgeMessage({
                        type: 'ratingResult',
                        videoId: vid,
                        rating: targetRating,
                        ok: ok,
                        message: ok ? successMessage : ('HTTP ' + String(resp ? resp.status : 'error'))
                      });
                    }).catch(function(err) {
                      if (ratingRequestSeqByVideo[vid] !== reqSeq) return;
                      restoreOverride();
                      postBridgeMessage({
                        type: 'ratingResult',
                        videoId: vid,
                        rating: targetRating,
                        ok: false,
                        message: String(err || 'Network error')
                      });
                    });
                  }).catch(function(err) {
                    if (ratingRequestSeqByVideo[vid] !== reqSeq) return;
                    restoreOverride();
                    postBridgeMessage({
                      type: 'ratingResult',
                      videoId: vid,
                      rating: targetRating,
                      ok: false,
                      message: String(err || 'Auth header error')
                    });
                  });
                  return true;
                }
              } catch (_) {}
              postBridgeMessage({ type: 'ratingResult', videoId: vid, rating: targetRating, ok: false, message: 'InnerTube context unavailable.' });
              return false;
            },
            setTemporaryMuted: function(muted) {
              temporarySponsorMuted = Boolean(muted);
              var player = findPlayer();
              var video = findVideo();
              applyEffectiveMuteState(player, video, false);
              return Boolean(video);
            },
            setQuality: function(token, preferEnhanced) {
              window.__tubeguideInternalSeekUntilMs = Math.max(window.__tubeguideInternalSeekUntilMs || 0, Date.now() + 2500);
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
                        var hasFormatId = item.formatId !== undefined && item.formatId !== null;
                        if (typeof player.setPlaybackQualityRange === 'function') {
                          if (hasFormatId) {
                            player.setPlaybackQualityRange(t, t, item.formatId);
                          } else {
                            player.setPlaybackQualityRange(t, t);
                          }
                          applied = true;
                        }
                        if (!hasFormatId && typeof player.setPlaybackQuality === 'function') {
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
            _pollTelemetry: function() { return pollTelemetry(true); }
          };

          window.__tubeguideTeardown = function() {
            if (pendingScrubTimer && typeof clearTimeout === 'function') {
              clearTimeout(pendingScrubTimer);
              pendingScrubTimer = null;
            }
            pendingScrubTarget = null;
            if (captionsLoadRetryTimer && typeof clearTimeout === 'function') {
              clearTimeout(captionsLoadRetryTimer);
              captionsLoadRetryTimer = null;
            }
            if (window.__tubeguideBridgeTimer && typeof clearInterval === 'function') {
              clearInterval(window.__tubeguideBridgeTimer);
              window.__tubeguideBridgeTimer = null;
            }
            if (window.__tubeguideQualityRetryTimer && typeof clearInterval === 'function') {
              clearInterval(window.__tubeguideQualityRetryTimer);
              window.__tubeguideQualityRetryTimer = null;
            }
            if (window.__tubeguideChromeObserver && typeof window.__tubeguideChromeObserver.disconnect === 'function') {
              try { window.__tubeguideChromeObserver.disconnect(); } catch (_) {}
              window.__tubeguideChromeObserver = null;
            }
            if (window.__tubeguideAudio && typeof window.__tubeguideAudio.teardown === 'function') {
              try { window.__tubeguideAudio.teardown(); } catch (_) {}
            }
            unbindVideoListeners();
            try {
              var v = findVideo();
              if (v) {
                if (temporarySponsorMuted && !userMuted) {
                  v.muted = false;
                }
                if (typeof v.pause === 'function') v.pause();
              }
            } catch (_) {}
            cachedPlayer = null;
            cachedVideo = null;
          };

          if (typeof setInterval === 'function') {
            window.__tubeguideBridgeTimer = setInterval(function() { pollTelemetry(false); }, POLL_INTERVAL_MS);
          }

          pollTelemetry(true);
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
        case .setNativeAudioEngineActive(let active):
            return "window.__tubeguidePlayer?.setNativeAudioEngineActive(\(active ? "true" : "false"));"
        case .setCaptionsEnabled(let enabled):
            return "window.__tubeguidePlayer?.setCaptionsEnabled(\(enabled ? "true" : "false"));"
        case .toggleCaptions:
            return "window.__tubeguidePlayer?.toggleCaptions();"
        case .setChannelSubscribed(let channelId, let subscribed):
            let idJSON = encodeJSONString(channelId)
            return "window.__tubeguidePlayer?.setChannelSubscribed(\(idJSON), \(subscribed ? "true" : "false"));"
        case .setVideoRating(let videoId, let rating):
            let idJSON = encodeJSONString(videoId)
            let ratingJSON = encodeJSONString(rating.rawValue)
            return "window.__tubeguidePlayer?.setVideoRating(\(idJSON), \(ratingJSON));"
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
            let isCaptionsEnabled = extractBool(dict["isCaptionsEnabled"]) ?? false
            let videoRating = (dict["videoRating"] as? String).flatMap(VideoRating.init(rawValue:)) ?? .none
            let qualityLabel = (dict["qualityLabel"] as? String) ?? ""
            let loudnessGainDb = extractFiniteDouble(dict["loudnessGainDb"]) ?? 0
            let estimatedLUFS = extractFiniteDouble(dict["estimatedLUFS"]) ?? ConfigConstants.audioNormTargetLUFS
            let contentLoudnessDb = extractFiniteDouble(dict["contentLoudnessDb"])
            let isUnavailable = extractBool(dict["isUnavailable"]) ?? false
            let isAdPlaying = extractBool(dict["isAdPlaying"]) ?? false

            return .telemetry(
                PlayerTelemetry(
                    videoId: videoId,
                    currentTimeSec: currentTimeSec,
                    durationSec: durationSec,
                    isPlaying: isPlaying,
                    isMuted: isMuted,
                    isCaptionsEnabled: isCaptionsEnabled,
                    videoRating: videoRating,
                    qualityLabel: qualityLabel,
                    loudnessGainDb: loudnessGainDb,
                    estimatedLUFS: estimatedLUFS,
                    contentLoudnessDb: contentLoudnessDb,
                    isUnavailable: isUnavailable,
                    isAdPlaying: isAdPlaying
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

        case "subscriptionResult":
            let channelId = (dict["channelId"] as? String) ?? ""
            let subscribed = extractBool(dict["subscribed"]) ?? false
            let ok = extractBool(dict["ok"]) ?? false
            let message = (dict["message"] as? String) ?? ""
            return .subscriptionResult(channelId: channelId, subscribed: subscribed, ok: ok, message: message)

        case "ratingResult":
            let videoId = (dict["videoId"] as? String) ?? ""
            let rating = (dict["rating"] as? String).flatMap(VideoRating.init(rawValue:)) ?? .none
            let ok = extractBool(dict["ok"]) ?? false
            let message = (dict["message"] as? String) ?? ""
            return .ratingResult(videoId: videoId, rating: rating, ok: ok, message: message)

        case "relatedVideos":
            guard let sourceVideoId = (dict["sourceVideoId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sourceVideoId.isEmpty,
                  let rawItems = dict["items"] as? [[String: Any]]
            else {
                return nil
            }
            var parsed: [RelatedVideoStub] = []
            parsed.reserveCapacity(rawItems.count)
            for (index, item) in rawItems.enumerated() {
                guard let videoId = (item["videoId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !videoId.isEmpty,
                      let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty
                else {
                    continue
                }
                let channelId = (item["channelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let channelTitle = (item["channelTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let durationSec = extractFiniteDouble(item["durationSec"]).map { Int($0.rounded()) }
                let viewCount = extractFiniteDouble(item["viewCount"]).map { Int($0.rounded()) }
                let thumbnailURL = (item["thumbnailURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rank = extractFiniteDouble(item["rank"]).map { Int($0.rounded()) } ?? index
                parsed.append(
                    RelatedVideoStub(
                        videoId: videoId,
                        title: title,
                        channelId: channelId?.isEmpty == true ? nil : channelId,
                        channelTitle: channelTitle?.isEmpty == true ? nil : channelTitle,
                        durationSec: durationSec,
                        viewCount: viewCount,
                        thumbnailURL: thumbnailURL?.isEmpty == true ? nil : thumbnailURL,
                        rank: max(0, rank)
                    )
                )
            }
            return .relatedVideos(sourceVideoId: sourceVideoId, items: parsed)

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
