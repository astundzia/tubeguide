import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideTestSupport
@testable import TubeGuideMacHistorySync

@Suite("YouTubeFeedInitialDataParser & BackgroundFeedSyncService")
struct IntelligentFeedSyncTests {
    @Test("YouTubeFeedInitialDataParser extracts videos, topic chips, view counts, and filters Shorts/ads/live")
    func parsesHomeFeedAndTopicChips() throws {
        let now = 1_770_000_000
        let initialData: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [
                        [
                            "tabRenderer": [
                                "content": [
                                    "richGridRenderer": [
                                        "header": [
                                            "feedFilterChipBarRenderer": [
                                                "contents": [
                                                    [
                                                        "chipCloudChipRenderer": [
                                                            "text": ["simpleText": "All"],
                                                            "isSelected": true
                                                        ]
                                                    ],
                                                    [
                                                        "chipCloudChipRenderer": [
                                                            "text": ["simpleText": "Programming"],
                                                            "navigationEndpoint": [
                                                                "continuationCommand": ["token": "CHIP_TOKEN_PROG"]
                                                            ]
                                                        ]
                                                    ],
                                                    [
                                                        "chipCloudChipRenderer": [
                                                            "text": ["simpleText": "Podcasts"],
                                                            "navigationEndpoint": [
                                                                "continuationCommand": ["token": "CHIP_TOKEN_POD"]
                                                            ]
                                                        ]
                                                    ]
                                                ]
                                            ]
                                        ],
                                        "contents": [
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "videoRenderer": [
                                                            "videoId": "homeVid0001",
                                                            "title": ["simpleText": "Building a Swift Compiler Pass"],
                                                            "longBylineText": [
                                                                "runs": [[
                                                                    "text": "Swift Internals",
                                                                    "navigationEndpoint": ["browseEndpoint": ["browseId": "UCswift0001"]]
                                                                ]]
                                                            ],
                                                            "lengthText": ["simpleText": "22:15"],
                                                            "viewCountText": ["simpleText": "45.2K views"],
                                                            "publishedTimeText": ["simpleText": "3 hours ago"]
                                                        ]
                                                    ]
                                                ]
                                            ],
                                            [
                                                "richItemRenderer": [
                                                    "content": [
                                                        "videoRenderer": [
                                                            "videoId": "shortVid001",
                                                            "title": ["simpleText": "Fast Short"],
                                                            "navigationEndpoint": [
                                                                "commandMetadata": ["webCommandMetadata": ["url": "/shorts/shortVid001"]]
                                                            ],
                                                            "lengthText": ["simpleText": "0:32"]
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

        let jsonData = try JSONSerialization.data(withJSONObject: initialData)
        let jsonString = try #require(String(data: jsonData, encoding: .utf8))
        let page = try YouTubeFeedInitialDataParser.parseFeedPage(from: jsonString, syncedAt: now)
        #expect(page.topicChips.count == 2)
        #expect(page.topicChips[0].title == "Programming")
        #expect(page.topicChips[0].continuationToken == "CHIP_TOKEN_PROG")
        #expect(page.videos.count == 1)

        let v = try #require(page.videos.first)
        #expect(v.videoId == "homeVid0001")
        #expect(v.channelId == "UCswift0001")
        #expect(v.channelTitle == "Swift Internals")
        #expect(v.durationSec == 1335)
        #expect(v.viewCount == 45_200)
        #expect(v.estimatedPublishedAt == now - 3 * 3600)
    }

    @Test("BackgroundFeedSyncService ingests Home, Topic Chips, Subs, Watch Later (reconciled), and Liked videos with zero-OAuth fallback")
    func syncsAllFeedsAndReconcilesWatchLater() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_770_000_000)

        let homeJSON = Self.makeRichGridJSON(videos: [
            (id: "home_v1", title: "Home Recommended Video", channelId: "UC_HOME_1", channelTitle: "Home Creator", length: "15:00", views: "80K views")
        ])
        let chipJSON = Self.makeRichGridJSON(videos: [
            (id: "chip_v1", title: "Chip Topic Video", channelId: "UC_CHIP_1", channelTitle: "Chip Creator", length: "12:00", views: "30K views")
        ])
        let subsJSON = Self.makeRichGridJSON(videos: [
            (id: "sub_v1", title: "Sub Feed Upload", channelId: "UC_SUB_1", channelTitle: "Sub Creator", length: "10:30", views: "12K views")
        ])
        let wlJSON1 = Self.makePlaylistJSON(videos: [
            (id: "wl_v1", title: "Saved Watch Later 1", channelId: "UC_WL_1", channelTitle: "WL Creator", length: "25:00"),
            (id: "wl_v2", title: "Saved Watch Later 2", channelId: "UC_WL_1", channelTitle: "WL Creator", length: "19:00")
        ])
        let likedJSON = Self.makePlaylistJSON(videos: [
            (id: "liked_v1", title: "Liked Favorite", channelId: "UC_LIKE_1", channelTitle: "Liked Creator", length: "14:00")
        ])

        let payload1 = YouTubeWebFeedPayload(
            homePages: [homeJSON],
            homeChipPages: [HomeTopicChipPayload(chipTitle: "Science", json: chipJSON)],
            subscriptionsPages: [subsJSON],
            watchLaterPages: [wlJSON1],
            likedVideosPages: [likedJSON],
            didFetchWatchLater: true
        )

        let service1 = BackgroundFeedSyncService(
            store: store,
            feedLoader: StaticYouTubeWebFeedLoader(payload: payload1),
            clock: clock
        )

        let summary1 = try await service1.syncFeedsNow()
        #expect(summary1.homeFeedCount == 1)
        #expect(summary1.topicChipCount == 1)
        #expect(summary1.subscriptionsFeedCount == 1)
        #expect(summary1.watchLaterCount == 2)
        #expect(summary1.likedVideosCount == 1)

        // Fallback persisted playable Video + Channel rows even without OAuth API enrichment
        let homeVideo = try #require(try await store.fetchVideo(id: "home_v1"))
        #expect(homeVideo.rawDurationSec == 900)
        #expect(homeVideo.viewCount == 80_000)

        let homeSignals = try await store.fetchFeedSignals(forVideos: ["home_v1", "chip_v1", "wl_v1", "wl_v2"])
        #expect(homeSignals["home_v1"]?.first?.source == .homeFeed)
        #expect(homeSignals["chip_v1"]?.first?.source == .homeTopicChip)
        #expect(homeSignals["chip_v1"]?.first?.topicLabel == "Science")
        #expect(homeSignals["wl_v1"]?.first?.source == .watchLater)
        #expect(homeSignals["wl_v2"]?.first?.source == .watchLater)

        // Liked video recorded as a positive `.like` interaction signal
        let interactions = try await store.fetchVideoInteractions(since: nil)
        #expect(interactions.contains { $0.videoId == "liked_v1" && $0.kind == .like && $0.channelId == "UC_LIKE_1" })

        // Second sync where wl_v1 was removed from YouTube Watch Later reconciles cleanly
        let wlJSON2 = Self.makePlaylistJSON(videos: [
            (id: "wl_v2", title: "Saved Watch Later 2", channelId: "UC_WL_1", channelTitle: "WL Creator", length: "19:00")
        ])
        let payload2 = YouTubeWebFeedPayload(
            homePages: [homeJSON],
            watchLaterPages: [wlJSON2],
            didFetchWatchLater: true
        )
        let service2 = BackgroundFeedSyncService(
            store: store,
            feedLoader: StaticYouTubeWebFeedLoader(payload: payload2),
            clock: clock
        )
        _ = try await service2.syncFeedsNow()
        let wlIdsAfter = try await store.fetchFeedVideoIds(sources: [.watchLater], since: nil)
        #expect(wlIdsAfter == ["wl_v2"])
    }

    @Test("YouTubeFeedInitialDataParser detects 'Streamed X ago' recorded livestreams and BackgroundFeedSyncService upgrades existing cached videos")
    func detectsRecordedLivestreamsFromWebFeeds() async throws {
        let now = 1_770_000_000
        let root: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": [
                                    "contents": [
                                        [
                                            "richItemRenderer": [
                                                "content": [
                                                    "videoRenderer": [
                                                        "videoId": "streamed_v1",
                                                        "title": ["simpleText": "Friday Night Hangout"],
                                                        "longBylineText": [
                                                            "runs": [[
                                                                "text": "Creator A",
                                                                "navigationEndpoint": ["browseEndpoint": ["browseId": "UC_STR_A"]]
                                                            ]]
                                                        ],
                                                        "lengthText": ["simpleText": "1:45:00"],
                                                        "viewCountText": ["simpleText": "18K views"],
                                                        "publishedTimeText": ["simpleText": "Streamed 4 hours ago"]
                                                    ]
                                                ]
                                            ]
                                        ],
                                        [
                                            "richItemRenderer": [
                                                "content": [
                                                    "videoRenderer": [
                                                        "videoId": "premiered_v1",
                                                        "title": ["simpleText": "Space Telescope Documentary"],
                                                        "longBylineText": [
                                                            "runs": [[
                                                                "text": "Creator A",
                                                                "navigationEndpoint": ["browseEndpoint": ["browseId": "UC_STR_A"]]
                                                            ]]
                                                        ],
                                                        "lengthText": ["simpleText": "24:00"],
                                                        "viewCountText": ["simpleText": "95K views"],
                                                        "publishedTimeText": ["simpleText": "Premiered 4 hours ago"]
                                                    ]
                                                ]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: root)
        let jsonString = try #require(String(data: jsonData, encoding: .utf8))

        let page = try YouTubeFeedInitialDataParser.parseFeedPage(from: jsonString, syncedAt: now)
        let byId = Dictionary(uniqueKeysWithValues: page.videos.map { ($0.videoId, $0) })
        #expect(byId["streamed_v1"]?.isRecordedLivestream == true)
        #expect(byId["premiered_v1"]?.isRecordedLivestream == false)

        // Seed streamed_v1 in SQLite with isRecordedLivestream == false, then run BackgroundFeedSyncService -> must upgrade to true!
        let store = try SQLiteDatabaseStore(inMemory: true)
        try await store.upsertChannel(TestFixtures.channel(id: "UC_STR_A", title: "Creator A"))
        try await store.upsertVideo(TestFixtures.video(
            id: "streamed_v1",
            channelId: "UC_STR_A",
            title: "Friday Night Hangout",
            publishedAt: now - 14_400,
            rawDurationSec: 6300,
            isRecordedLivestream: false
        ))

        let service = BackgroundFeedSyncService(
            store: store,
            feedLoader: StaticYouTubeWebFeedLoader(payload: YouTubeWebFeedPayload(homePages: [jsonString])),
            clock: FixedClock(nowUnix: now)
        )
        _ = try await service.syncFeedsNow()

        let upgraded = try #require(try await store.fetchVideo(id: "streamed_v1"))
        #expect(upgraded.isRecordedLivestream == true)
        let premiered = try #require(try await store.fetchVideo(id: "premiered_v1"))
        #expect(premiered.isRecordedLivestream == false)
    }

    // MARK: - JSON Fixture Helpers

    private static func makeRichGridJSON(
        videos: [(id: String, title: String, channelId: String, channelTitle: String, length: String, views: String)]
    ) -> String {
        let items: [[String: Any]] = videos.map { v in
            [
                "richItemRenderer": [
                    "content": [
                        "videoRenderer": [
                            "videoId": v.id,
                            "title": ["simpleText": v.title],
                            "longBylineText": [
                                "runs": [[
                                    "text": v.channelTitle,
                                    "navigationEndpoint": ["browseEndpoint": ["browseId": v.channelId]]
                                ]]
                            ],
                            "lengthText": ["simpleText": v.length],
                            "viewCountText": ["simpleText": v.views]
                        ]
                    ]
                ]
            ]
        }
        let root: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "richGridRenderer": ["contents": items]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: root)
        return String(data: data, encoding: .utf8)!
    }

    private static func makePlaylistJSON(
        videos: [(id: String, title: String, channelId: String, channelTitle: String, length: String)]
    ) -> String {
        let items: [[String: Any]] = videos.map { v in
            [
                "playlistVideoRenderer": [
                    "videoId": v.id,
                    "title": ["simpleText": v.title],
                    "shortBylineText": [
                        "runs": [[
                            "text": v.channelTitle,
                            "navigationEndpoint": ["browseEndpoint": ["browseId": v.channelId]]
                        ]]
                    ],
                    "lengthText": ["simpleText": v.length]
                ]
            ]
        }
        let root: [String: Any] = [
            "contents": [
                "twoColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": [[
                                        "itemSectionRenderer": [
                                            "contents": [[
                                                "playlistVideoListRenderer": ["contents": items]
                                            ]]
                                        ]
                                    ]]
                                ]
                            ]
                        ]
                    ]]
                ]
            ]
        ]
        let data = try! JSONSerialization.data(withJSONObject: root)
        return String(data: data, encoding: .utf8)!
    }
}
