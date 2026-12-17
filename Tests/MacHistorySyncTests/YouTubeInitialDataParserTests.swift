import Foundation
import Testing
import TubeGuideDomain
@testable import TubeGuideMacHistorySync

@Suite("YouTubeInitialDataParser")
struct YouTubeInitialDataParserTests {
    private let parser = YouTubeInitialDataParser()
    private let syncedAt = 1_765_900_123

    // MARK: - Balanced JSON Extraction

    @Test("Extracts balanced JSON from var ytInitialData assignment")
    func extractsFromVarAssignment() throws {
        let html = """
        <!DOCTYPE html>
        <html>
        <head><title>History - YouTube</title></head>
        <body>
        <script nonce="abc123">var ytInitialData = {"contents":{"twoColumnBrowseResultsRenderer":{"tabs":[]}},"trackingParams":"CAAQ"};</script>
        </body>
        </html>
        """

        let data = try parser.extractInitialDataJSON(from: html)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["trackingParams"] as? String == "CAAQ")
        #expect(json["contents"] != nil)
    }

    @Test("Extracts balanced JSON from window[\"ytInitialData\"], single-quoted, dot, and bare assignments")
    func extractsFromAlternativeAssignments() throws {
        let wrappers: [String] = [
            #"<script>window["ytInitialData"] = {"marker":"double_bracket","nested":{"a":1}};</script>"#,
            #"<script>window['ytInitialData'] = {"marker":"single_bracket","nested":{"a":2}};</script>"#,
            #"<script>window.ytInitialData = {"marker":"window_dot","nested":{"a":3}};</script>"#,
            #"<script>ytInitialData = {"marker":"bare","nested":{"a":4}}</script>"#,
            #"<script>const ytInitialData = {"marker":"const_decl","nested":{"a":5}};</script>"#
        ]

        let expectedMarkers = ["double_bracket", "single_bracket", "window_dot", "bare", "const_decl"]

        for (wrapper, expectedMarker) in zip(wrappers, expectedMarkers) {
            let data = try YouTubeInitialDataParser.extractInitialDataJSON(from: wrapper)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["marker"] as? String == expectedMarker)
        }
    }

    @Test("Extracts direct raw JSON without HTML wrapper and handles UTF-8 BOM")
    func extractsDirectRawJSON() throws {
        let rawJSON = "\u{FEFF}  \n{\"contents\":{\"items\":[1,2,3]}}\n  "
        let data = try parser.extractInitialDataJSON(from: rawJSON)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let contents = try #require(json["contents"] as? [String: Any])
        #expect((contents["items"] as? [Int]) == [1, 2, 3])
    }

    @Test("Handles nested braces, unbalanced braces in titles, escaped quotes, backslashes, and Unicode")
    func handlesEscapedQuotesAndBracesInsideStrings() throws {
        let html = #"""
        <html><body><script>
        var ytInitialData = {
            "contents": {
                "twoColumnBrowseResultsRenderer": {
                    "tabs": [{
                        "tabRenderer": {
                            "content": {
                                "sectionListRenderer": {
                                    "contents": [{
                                        "itemSectionRenderer": {
                                            "contents": [{
                                                "videoRenderer": {
                                                    "videoId": "Esc_Brace-1",
                                                    "title": {
                                                        "runs": [{
                                                            "text": "Swift 6 {Actors} & \"Quotes\" \\\" }}} {{{ 🚀 日本語"
                                                        }]
                                                    },
                                                    "lengthText": { "simpleText": "10:00" },
                                                    "thumbnailOverlays": [{
                                                        "thumbnailOverlayResumePlaybackRenderer": {
                                                            "percentDurationWatched": 50
                                                        }
                                                    }]
                                                }
                                            }]
                                        }
                                    }]
                                }
                            }
                        }
                    }]
                }
            }
        };
        var unrelatedAfter = {"shouldNotBeCaptured": true};
        </script></body></html>
        """#

        let entries = try parser.parseHistoryEntries(from: html, syncedAt: syncedAt)
        #expect(entries.count == 1)
        #expect(entries[0] == WatchHistoryEntry(
            videoId: "Esc_Brace-1",
            watchedAt: syncedAt,
            progressSec: 300,
            percentWatched: 50,
            allowReplay: false,
            source: .ytHistorySync
        ))
    }

    @Test("Skips decoy occurrences and empty stub before populated ytInitialData assignment")
    func skipsDecoysAndEmptyStubs() throws {
        let html = #"""
        <html>
        <head>
            <meta name="debug" content="ytInitialData">
            <script>
                if (window.ytInitialData === undefined) { console.log("ytInitialData"); }
                var notytInitialData = {"wrong": 1};
                var ytInitialDataExtra = {"wrong": 2};
                window["ytInitialData"] = window["ytInitialData"] || null;
                window["ytInitialData"] = {};
            </script>
        </head>
        <body>
            <script>
                window["ytInitialData"] = {
                    "contents": {
                        "twoColumnBrowseResultsRenderer": {
                            "sectionListRenderer": {
                                "contents": [{
                                    "itemSectionRenderer": {
                                        "contents": [{
                                            "videoRenderer": {
                                                "videoId": "RealVid_001",
                                                "lengthText": { "simpleText": "05:00" }
                                            }
                                        }]
                                    }
                                }]
                            }
                        }
                    }
                };
            </script>
        </body>
        </html>
        """#

        let entries = try parser.parseHistoryEntries(from: html, syncedAt: syncedAt)
        #expect(entries.count == 1)
        #expect(entries[0].videoId == "RealVid_001")
        #expect(entries[0].percentWatched == 100)
        #expect(entries[0].progressSec == 300)
    }

    @Test("Accepts valid empty ytInitialData object and returns no entries")
    func acceptsEmptyInitialDataObject() throws {
        let html = #"<script>var ytInitialData = {};</script>"#
        let entries = try parser.parseHistoryEntries(from: html, syncedAt: syncedAt)
        #expect(entries.isEmpty)
    }

    @Test("Throws DomainError.decodingError on missing, unbalanced, or malformed HTML and JSON")
    func rejectsInvalidInputs() {
        let invalidInputs: [String] = [
            "",
            "   \n\t  ",
            "<html><body>Sign in to view your history</body></html>",
            #"<script>var ytInitialData = {"contents": {"unclosed": true};</script>"#,
            #"<script>var ytInitialData = {"title": "unterminated string};</script>"#,
            #"<script>var ytInitialData = {not_valid_json: 123};</script>"#,
            #"[1, 2, 3]"#,
            #"{"contents": {}} trailing_garbage"#,
            #"{"unclosed": true"#
        ]

        for invalid in invalidInputs {
            do {
                _ = try parser.extractInitialDataJSON(from: invalid)
                Issue.record("Expected decodingError for input: \(invalid)")
            } catch let error as DomainError {
                if case .decodingError = error {
                    // Expected
                } else {
                    Issue.record("Expected DomainError.decodingError, got \(error) for input: \(invalid)")
                }
            } catch {
                Issue.record("Expected DomainError.decodingError, got \(error) for input: \(invalid)")
            }
        }
    }

    // MARK: - History Entry Parsing, Duration Calculation & Deduplication

    @Test("Parses videoRenderer entries with resume percentages, missing overlay default 100%, and MM:SS / HH:MM:SS durations")
    func parsesVideoRenderersAndProgress() throws {
        let html = Self.makeHistoryHTMLFixture(itemsJSON: [
            // 10% of 12:34 (754s) -> 75s
            """
            {
              "videoRenderer": {
                "videoId": "dQw4w9WgXcQ",
                "title": { "runs": [{ "text": "Ten Percent Video" }] },
                "lengthText": { "simpleText": "12:34" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 10 } }
                ]
              }
            }
            """,
            // 42% of 1:02:05 (3725s) -> Int(3725.0 * 42.0 / 100.0) = 1564
            """
            {
              "videoRenderer": {
                "videoId": "abc_DEF-123",
                "title": { "runs": [{ "text": "Forty Two Percent Long Video" }] },
                "lengthText": { "simpleText": "1:02:05" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 42 } }
                ]
              }
            }
            """,
            // 95% of 20:00 (1200s) -> 1140
            """
            {
              "videoRenderer": {
                "videoId": "NinetyFive9",
                "lengthText": { "simpleText": "20:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 95 } }
                ]
              }
            }
            """,
            // Missing resume overlay -> defaults to 100% of 08:20 (500s) -> 500
            """
            {
              "videoRenderer": {
                "videoId": "Completed01",
                "lengthText": { "simpleText": "08:20" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayTimeStatusRenderer": { "text": { "simpleText": "08:20" } } }
                ]
              }
            }
            """,
            // Missing lengthText -> progressSec == 0, missing overlay -> 100%
            """
            {
              "videoRenderer": {
                "videoId": "NoLength_01"
              }
            }
            """,
            // LIVE lengthText -> progressSec == 0, explicit 0% resume overlay -> 0%
            """
            {
              "videoRenderer": {
                "videoId": "LiveZero_01",
                "lengthText": { "simpleText": "LIVE" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 0 } }
                ]
              }
            }
            """
        ])

        let entries = try parser.parseHistoryEntries(from: html, syncedAt: syncedAt)
        #expect(entries.count == 6)

        #expect(entries[0] == WatchHistoryEntry(
            videoId: "dQw4w9WgXcQ",
            watchedAt: syncedAt,
            progressSec: 75,
            percentWatched: 10,
            allowReplay: false,
            source: .ytHistorySync
        ))
        #expect(entries[1] == WatchHistoryEntry(
            videoId: "abc_DEF-123",
            watchedAt: syncedAt,
            progressSec: 1564,
            percentWatched: 42,
            allowReplay: false,
            source: .ytHistorySync
        ))
        #expect(entries[2] == WatchHistoryEntry(
            videoId: "NinetyFive9",
            watchedAt: syncedAt,
            progressSec: 1140,
            percentWatched: 95,
            allowReplay: false,
            source: .ytHistorySync
        ))
        #expect(entries[3] == WatchHistoryEntry(
            videoId: "Completed01",
            watchedAt: syncedAt,
            progressSec: 500,
            percentWatched: 100,
            allowReplay: false,
            source: .ytHistorySync
        ))
        #expect(entries[4] == WatchHistoryEntry(
            videoId: "NoLength_01",
            watchedAt: syncedAt,
            progressSec: 0,
            percentWatched: 100,
            allowReplay: false,
            source: .ytHistorySync
        ))
        #expect(entries[5] == WatchHistoryEntry(
            videoId: "LiveZero_01",
            watchedAt: syncedAt,
            progressSec: 0,
            percentWatched: 0,
            allowReplay: false,
            source: .ytHistorySync
        ))
    }

    @Test("Parses compactVideoRenderer and lockupViewModel while skipping non-video lockups")
    func parsesCompactAndLockupRenderers() throws {
        let json = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [
                            {
                              "compactVideoRenderer": {
                                "videoId": "CompactVid1",
                                "lengthText": { "runs": [{ "text": "15:00" }] },
                                "thumbnailOverlays": [
                                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 60 } }
                                ]
                              }
                            },
                            {
                              "lockupViewModel": {
                                "contentId": "LockupVid_1",
                                "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                                "contentImage": {
                                  "thumbnailViewModel": {
                                    "overlays": [
                                      {
                                        "thumbnailBottomOverlayViewModel": {
                                          "progressBar": {
                                            "thumbnailOverlayProgressBarViewModel": { "startPercent": 75 }
                                          },
                                          "badges": [
                                            { "thumbnailBadgeViewModel": { "text": "10:00" } }
                                          ]
                                        }
                                      }
                                    ]
                                  }
                                }
                              }
                            },
                            {
                              "lockupViewModel": {
                                "contentId": "PL_NotAVideoPlaylist",
                                "contentType": "LOCKUP_CONTENT_TYPE_PLAYLIST"
                              }
                            },
                            {
                              "lockupViewModel": {
                                "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                                "rendererContext": {
                                  "commandContext": {
                                    "onTap": {
                                      "innertubeCommand": {
                                        "watchEndpoint": { "videoId": "LockupTap_2" }
                                      }
                                    }
                                  }
                                }
                              }
                            }
                          ]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        }
        """

        let entries = try parser.parseHistoryEntries(from: json, syncedAt: syncedAt)
        #expect(entries.count == 3)
        #expect(entries[0] == WatchHistoryEntry(
            videoId: "CompactVid1",
            watchedAt: syncedAt,
            progressSec: 540,
            percentWatched: 60,
            allowReplay: false,
            source: .ytHistorySync
        ))
        #expect(entries[1] == WatchHistoryEntry(
            videoId: "LockupVid_1",
            watchedAt: syncedAt,
            progressSec: 450,
            percentWatched: 75,
            allowReplay: false,
            source: .ytHistorySync
        ))
        #expect(entries[2] == WatchHistoryEntry(
            videoId: "LockupTap_2",
            watchedAt: syncedAt,
            progressSec: 0,
            percentWatched: 100,
            allowReplay: false,
            source: .ytHistorySync
        ))
    }

    @Test("Deduplicates repeated videoIds keeping the highest percentWatched and preserving first-seen order")
    func deduplicatesKeepingHighestPercent() throws {
        let html = Self.makeHistoryHTMLFixture(itemsJSON: [
            // Low first, high later
            """
            {
              "videoRenderer": {
                "videoId": "DupLowHigh1",
                "lengthText": { "simpleText": "10:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 20 } }
                ]
              }
            }
            """,
            // High first, low later
            """
            {
              "videoRenderer": {
                "videoId": "DupHighLow2",
                "lengthText": { "simpleText": "10:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 88 } }
                ]
              }
            }
            """,
            """
            {
              "videoRenderer": {
                "videoId": "DupLowHigh1",
                "lengthText": { "simpleText": "10:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 92 } }
                ]
              }
            }
            """,
            """
            {
              "videoRenderer": {
                "videoId": "DupHighLow2",
                "lengthText": { "simpleText": "10:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 15 } }
                ]
              }
            }
            """
        ])

        let entries = try parser.parseHistoryEntries(from: html, syncedAt: syncedAt)
        #expect(entries.count == 2)
        #expect(entries[0].videoId == "DupLowHigh1")
        #expect(entries[0].percentWatched == 92)
        #expect(entries[0].progressSec == 552)
        #expect(entries[1].videoId == "DupHighLow2")
        #expect(entries[1].percentWatched == 88)
        #expect(entries[1].progressSec == 528)
    }

    @Test("Clamps out-of-range percentages and filters invalid video IDs")
    func clampsPercentagesAndFiltersInvalidVideoIDs() throws {
        let html = Self.makeHistoryHTMLFixture(itemsJSON: [
            """
            {
              "videoRenderer": {
                "videoId": "ClampHigh_1",
                "lengthText": { "simpleText": "02:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 145 } }
                ]
              }
            }
            """,
            """
            {
              "videoRenderer": {
                "videoId": "ClampLow__2",
                "lengthText": { "simpleText": "02:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": -20 } }
                ]
              }
            }
            """,
            """
            {
              "videoRenderer": {
                "videoId": "BoolIgnore3",
                "lengthText": { "simpleText": "02:00" },
                "thumbnailOverlays": [
                  { "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": true } }
                ]
              }
            }
            """,
            #"{ "videoRenderer": { "videoId": "" } }"#,
            #"{ "videoRenderer": { "videoId": "bad id spaces" } }"#,
            #"{ "videoRenderer": { "videoId": "bad/slash" } }"#,
            #"{ "videoRenderer": { "videoId": "bad$char!" } }"#
        ])

        let entries = try parser.parseHistoryEntries(from: html, syncedAt: syncedAt)
        #expect(entries.count == 3)
        #expect(entries[0].videoId == "ClampHigh_1")
        #expect(entries[0].percentWatched == 100)
        #expect(entries[0].progressSec == 120)

        #expect(entries[1].videoId == "ClampLow__2")
        #expect(entries[1].percentWatched == 0)
        #expect(entries[1].progressSec == 0)

        // Boolean is ignored as invalid numeric value -> defaults to 100%
        #expect(entries[2].videoId == "BoolIgnore3")
        #expect(entries[2].percentWatched == 100)
        #expect(entries[2].progressSec == 120)
    }

    // MARK: - Fixture Helper

    private static func makeHistoryHTMLFixture(itemsJSON: [String]) -> String {
        let joined = itemsJSON.joined(separator: ",")
        return """
        <!DOCTYPE html>
        <html>
        <body>
        <script>
        var ytInitialData = {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "selected": true,
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [\(joined)]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        };
        </script>
        </body>
        </html>
        """
    }
}
