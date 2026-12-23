import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacHistorySync
import TubeGuidePersistence
import TubeGuideTestSupport

@Suite("Per-Channel Topic Tags & Zero-Quota Tag Feed Ingestion")
struct ChannelTagFeedIngestionTests {

    @Test("BackgroundFeedSyncService ingests channel tag search feeds, enforces view quality floor, and persists .channelTag signals")
    func channelTagSyncAndQualityGate() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let now = 1_760_000_000
        let clock = FixedClock(nowUnix: now)

        let theme = Theme(
            themeId: "theme-aviation",
            channelNumber: 18,
            name: "Aviation",
            minDurationSec: 300,
            maxDurationSec: 7200,
            topicTags: ["aviation accident analysis", "#flightsim"]
        )
        try await store.upsertTheme(theme)

        let searchJSON = """
        {
          "contents": {
            "twoColumnSearchResultsRenderer": {
              "primaryContents": {
                "sectionListRenderer": {
                  "contents": [
                    {
                      "itemSectionRenderer": {
                        "contents": [
                          {
                            "videoRenderer": {
                              "videoId": "goodTagVid1",
                              "title": { "runs": [{ "text": "Airbus A350 Hydraulic Failure Deep Analysis" }] },
                              "ownerText": {
                                "runs": [{
                                  "text": "Aero Deep Dive",
                                  "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_AERO_1" } }
                                }]
                              },
                              "lengthText": { "simpleText": "22:15" },
                              "viewCountText": { "simpleText": "145,200 views" },
                              "publishedTimeText": { "simpleText": "5 days ago" }
                            }
                          },
                          {
                            "videoRenderer": {
                              "videoId": "lowViewSpam",
                              "title": { "runs": [{ "text": "Random blurry plane clip" }] },
                              "ownerText": {
                                "runs": [{
                                  "text": "Spam Channel",
                                  "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_SPAM_1" } }
                                }]
                              },
                              "lengthText": { "simpleText": "10:00" },
                              "viewCountText": { "simpleText": "42 views" },
                              "publishedTimeText": { "simpleText": "3 weeks ago" }
                            }
                          }
                        ]
                      }
                    }
                  ]
                }
              }
            }
          }
        }
        """

        let loader = StaticYouTubeWebFeedLoader { request in
            #expect(request.tagQueries.contains { $0.themeId == "theme-aviation" })
            return YouTubeWebFeedPayload(
                tagFeedPages: [
                    TagFeedPayload(themeId: "theme-aviation", tag: "aviation accident analysis", json: searchJSON)
                ]
            )
        }

        let service = BackgroundFeedSyncService(store: store, feedLoader: loader, clock: clock)
        let summary = try await service.syncChannelTagsNow(forThemeId: "theme-aviation")

        // Quality video passes; 42-view 3-week-old video is rejected by the quality floor.
        #expect(summary.tagFeedCount == 1)

        let signals = try await store.fetchFeedSignals(forVideos: ["goodTagVid1", "lowViewSpam"])
        #expect(signals["goodTagVid1"]?.first?.source == .channelTag)
        #expect(signals["goodTagVid1"]?.first?.topicLabel == "aviation accident analysis")
        #expect(signals["lowViewSpam"] == nil)

        let assignments = try await store.fetchSmartThemeAssignments(forTheme: "theme-aviation")
        #expect(assignments.map(\.videoId) == ["goodTagVid1"])
    }
}
