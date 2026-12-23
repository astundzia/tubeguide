import Foundation
import Testing
import TubeGuideDomain
import TubeGuideInnerTube

@Suite("InnerTube Multi-Feed Browse Parsing")
struct InnerTubeFeedBrowseTests {
    @Test("parseFeedVideosPage extracts videoRenderer, gridVideoRenderer, lockupViewModel and filters ads/Shorts/live")
    func parsesMixedFeedRenderersAndFiltersNoise() throws {
        let json: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [
                        [
                            "tabRenderer": [
                                "content": [
                                    "richGridRenderer": [
                                        "contents": [
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "videoRenderer": [
                                                            "videoId": "vidHome0001",
                                                            "title": ["runs": [["text": "Deep Dive into Apple Silicon"]]],
                                                            "longBylineText": [
                                                                "runs": [
                                                                    [
                                                                        "text": "Tech Lab",
                                                                        "navigationEndpoint": [
                                                                            "browseEndpoint": ["browseId": "UCtechlab01"]
                                                                        ]
                                                                    ]
                                                                ]
                                                            ],
                                                            "lengthText": ["simpleText": "18:42"],
                                                            "viewCountText": ["simpleText": "120K views"],
                                                            "thumbnail": [
                                                                "thumbnails": [["url": "https://i.ytimg.com/vi/vidHome0001/hqdefault.jpg"]]
                                                            ]
                                                        ]
                                                    ]
                                                ]
                                            ],
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "adSlotRenderer": ["ad": true]
                                                    ]
                                                ]
                                            ],
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "videoRenderer": [
                                                            "videoId": "vidShort001",
                                                            "title": ["simpleText": "Quick Short #shorts"],
                                                            "navigationEndpoint": [
                                                                "commandMetadata": [
                                                                    "webCommandMetadata": ["url": "/shorts/vidShort001"]
                                                                ]
                                                            ],
                                                            "lengthText": ["simpleText": "0:45"]
                                                        ]
                                                    ]
                                                ]
                                            ],
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "videoRenderer": [
                                                            "videoId": "vidLive0001",
                                                            "title": ["simpleText": "24/7 Live Stream"],
                                                            "badges": [
                                                                ["metadataBadgeRenderer": ["style": "BADGE_STYLE_TYPE_LIVE_NOW", "label": "LIVE"]]
                                                            ]
                                                        ]
                                                    ]
                                                ]
                                            ],
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "lockupViewModel": [
                                                            "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                                                            "contentId": "vidLockup01",
                                                            "metadata": [
                                                                "lockupMetadataViewModel": [
                                                                    "title": ["content": "Orbital Mechanics Explained"],
                                                                    "image": [
                                                                        "decoratedAvatarViewModel": [
                                                                            "rendererContext": [
                                                                                "commandContext": [
                                                                                    "onTap": [
                                                                                        "innertubeCommand": [
                                                                                            "browseEndpoint": ["browseId": "UCspace0001"]
                                                                                        ]
                                                                                    ]
                                                                                ]
                                                                            ]
                                                                        ]
                                                                    ],
                                                                    "metadata": [
                                                                        "contentMetadataViewModel": [
                                                                            "metadataRows": [
                                                                                ["metadataParts": [["text": ["content": "Space Channel"]]]],
                                                                                ["metadataParts": [["text": ["content": "250K views"]], ["text": ["content": "2 days ago"]]]]
                                                                            ]
                                                                        ]
                                                                    ]
                                                                ]
                                                            ],
                                                            "contentImage": [
                                                                "thumbnailViewModel": [
                                                                    "image": ["sources": [["url": "https://i.ytimg.com/vi/vidLockup01/hqdefault.jpg"]]],
                                                                    "overlays": [
                                                                        [
                                                                            "thumbnailOverlayBadgeViewModel": [
                                                                                "thumbnailBadges": [
                                                                                    ["thumbnailBadgeViewModel": ["text": "24:10"]]
                                                                                ]
                                                                            ]
                                                                        ]
                                                                    ]
                                                                ]
                                                            ]
                                                        ]
                                                    ]
                                                ]
                                            ],
                                            [
                                                "continuationItemRenderer": [
                                                    "continuationEndpoint": [
                                                        "continuationCommand": ["token": "NEXT_FEED_PAGE_TOKEN"]
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let page = try InnerTubeBrowseParser.parseFeedVideosPage(data: data, syncedAt: 1_770_000_000)

        #expect(page.continuationToken == "NEXT_FEED_PAGE_TOKEN")
        #expect(page.videos.count == 2)
        #expect(page.videos[0].videoId == "vidHome0001")
        #expect(page.videos[0].channelId == "UCtechlab01")
        #expect(page.videos[0].durationSec == 1122)
        #expect(page.videos[0].rank == 0)

        #expect(page.videos[1].videoId == "vidLockup01")
        #expect(page.videos[1].channelId == "UCspace0001")
        #expect(page.videos[1].durationSec == 1450)
        #expect(page.videos[1].rank == 1)
    }
}
