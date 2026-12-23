import Foundation
import JavaScriptCore
import Testing
import TubeGuideDomain
import TubeGuideMacWebPlayer

@Suite("Passive Up Next Related-Video Bridge Harvesting")
struct UpNextHarvestingTests {
    @Test("parseBridgeMessage decodes relatedVideos payload accurately")
    func parsesRelatedVideosBridgePayload() throws {
        let payload: [String: Any] = [
            "type": "relatedVideos",
            "sourceVideoId": "srcVid00001",
            "items": [
                [
                    "videoId": "relVid00001",
                    "title": "Next Engineering Video",
                    "channelId": "UCrel000001",
                    "channelTitle": "Engineering Lab",
                    "durationSec": 915,
                    "viewCount": 125000,
                    "thumbnailURL": "https://i.ytimg.com/vi/relVid00001/hqdefault.jpg",
                    "rank": 0
                ],
                [
                    "videoId": "relVid00002",
                    "title": "Second Related Video",
                    "rank": 1
                ]
            ]
        ]

        let event = try #require(WebPlayerScripts.parseBridgeMessage(payload))
        guard case .relatedVideos(let sourceVideoId, let items) = event else {
            Issue.record("Expected .relatedVideos event, got \(event)")
            return
        }
        #expect(sourceVideoId == "srcVid00001")
        #expect(items.count == 2)
        #expect(items[0].videoId == "relVid00001")
        #expect(items[0].channelId == "UCrel000001")
        #expect(items[0].durationSec == 915)
        #expect(items[0].viewCount == 125_000)
        #expect(items[0].rank == 0)
        #expect(items[1].videoId == "relVid00002")
        #expect(items[1].channelId == nil)
    }

    @Test("Telemetry bridge JS harvests compactVideoRenderer and lockupViewModel Up Next items once per video, filtering Shorts & Live")
    func harvestsRelatedVideosInJavaScriptCore() throws {
        let ctx = try #require(JSContext())
        var jsError: String?
        ctx.exceptionHandler = { _, exc in
            jsError = exc?.toString()
        }

        ctx.evaluateScript("""
        var window = this;
        window.__postedMessages = [];
        window.location = { search: '?v=srcVid00001', pathname: '/watch', origin: 'https://www.youtube.com' };
        window.webkit = {
          messageHandlers: {
            tubeguide: {
              postMessage: function(msg) { window.__postedMessages.push(msg); }
            }
          }
        };
        var mockPlayer = {
          getVideoData: function() { return { video_id: 'srcVid00001' }; },
          getCurrentTime: function() { return 12; },
          getDuration: function() { return 600; },
          getPlayerState: function() { return 1; },
          isMuted: function() { return false; }
        };
        var mockVideo = {
          currentTime: 12,
          duration: 600,
          paused: false,
          ended: false,
          muted: false,
          readyState: 4,
          addEventListener: function() {},
          removeEventListener: function() {},
          classList: { contains: function(c) { return c === 'html5-main-video'; } }
        };
        var document = {
          hidden: false,
          visibilityState: 'visible',
          getElementById: function(id) { return id === 'movie_player' ? mockPlayer : null; },
          querySelector: function(sel) {
            return (sel === 'video.html5-main-video' || sel === 'video') ? mockVideo : null;
          }
        };
        window.ytInitialData = {
          currentVideoEndpoint: { watchEndpoint: { videoId: 'srcVid00001' } },
          contents: {
            twoColumnWatchNextResults: {
              secondaryResults: {
                secondaryResults: {
                  results: [
                    {
                      compactVideoRenderer: {
                        videoId: 'relCompact1',
                        title: { simpleText: 'Deep Dive: Rocket Nozzles' },
                        longBylineText: {
                          runs: [{
                            text: 'Aero Lab',
                            navigationEndpoint: { browseEndpoint: { browseId: 'UCaero00001' } }
                          }]
                        },
                        lengthText: { simpleText: '14:20' },
                        viewCountText: { simpleText: '210K views' },
                        thumbnail: { thumbnails: [{ url: 'https://i.ytimg.com/vi/relCompact1/hqdefault.jpg' }] }
                      }
                    },
                    {
                      compactVideoRenderer: {
                        videoId: 'relShort001',
                        title: { simpleText: 'Short Clip' },
                        navigationEndpoint: { commandMetadata: { webCommandMetadata: { url: '/shorts/relShort001' } } },
                        lengthText: { simpleText: '0:40' }
                      }
                    },
                    {
                      lockupViewModel: {
                        contentType: 'LOCKUP_CONTENT_TYPE_VIDEO',
                        contentId: 'relLockup01',
                        metadata: {
                          lockupMetadataViewModel: {
                            title: { content: 'Quantum Computing Hardware' },
                            image: {
                              decoratedAvatarViewModel: {
                                rendererContext: {
                                  commandContext: {
                                    onTap: {
                                      innertubeCommand: { browseEndpoint: { browseId: 'UCquantum01' } }
                                    }
                                  }
                                }
                              }
                            },
                            metadata: {
                              contentMetadataViewModel: {
                                metadataRows: [
                                  { metadataParts: [{ text: { content: 'Physics Hub' } }] },
                                  { metadataParts: [{ text: { content: '1.2M views' } }] }
                                ]
                              }
                            }
                          }
                        },
                        contentImage: {
                          thumbnailViewModel: {
                            image: { sources: [{ url: 'https://i.ytimg.com/vi/relLockup01/hqdefault.jpg' }] },
                            overlays: [{
                              thumbnailOverlayBadgeViewModel: {
                                thumbnailBadges: [{ thumbnailBadgeViewModel: { text: '19:05' } }]
                              }
                            }]
                          }
                        }
                      }
                    }
                  ]
                }
              }
            }
          }
        };
        """)

        ctx.evaluateScript(WebPlayerScripts.makeTelemetryAndControlBridgeScript())
        #expect(jsError == nil, "JS exception: \(String(describing: jsError))")

        // Trigger a second poll to verify we only emit relatedVideos ONCE per videoId.
        ctx.evaluateScript("window.__tubeguidePlayer._pollTelemetry();")
        #expect(jsError == nil)

        let jsonStr = try #require(ctx.evaluateScript("JSON.stringify(window.__postedMessages)")?.toString())
        let messages = try #require(
            try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [[String: Any]]
        )
        let relatedMessages = messages.filter { ($0["type"] as? String) == "relatedVideos" }
        #expect(relatedMessages.count == 1)

        let parsed = try #require(WebPlayerScripts.parseBridgeMessage(relatedMessages[0]))
        guard case .relatedVideos(let sourceVideoId, let items) = parsed else {
            Issue.record("Expected .relatedVideos event")
            return
        }
        #expect(sourceVideoId == "srcVid00001")
        #expect(items.count == 2)
        #expect(items[0].videoId == "relCompact1")
        #expect(items[0].channelId == "UCaero00001")
        #expect(items[0].durationSec == 860)
        #expect(items[0].viewCount == 210_000)
        #expect(items[1].videoId == "relLockup01")
        #expect(items[1].channelId == "UCquantum01")
        #expect(items[1].durationSec == 1145)
        #expect(items[1].viewCount == 1_200_000)
    }
}
