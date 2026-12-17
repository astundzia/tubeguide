import Foundation
import TubeGuideDomain
import TubeGuideSponsorBlock
import TubeGuideTestSupport

// MARK: - Thread-Safe Test Boxes

/// Thread-safe value container for recording assertions inside `@Sendable` `MockURLProtocol` handlers.
final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    @discardableResult
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

// MARK: - HTTP & Wire Fixture Builders

enum IntegrationFixtures {
    /// Formats a UTC `YYYY-MM-DD` key matching `YouTubeDataAPIClient` and `SettingsViewModel`.
    static func utcDateKey(for unixTimestamp: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let date = Date(timeIntervalSince1970: TimeInterval(unixTimestamp))
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 1970,
            components.month ?? 1,
            components.day ?? 1
        )
    }

    /// Formats a Unix timestamp as an ISO-8601 UTC string (`YYYY-MM-DDTHH:MM:SSZ`).
    static func iso8601UTC(for unixTimestamp: Int) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unixTimestamp)))
    }

    static func queryDictionary(for request: URLRequest) -> [String: String] {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems
        else {
            return [:]
        }
        var dict: [String: String] = [:]
        for item in items {
            dict[item.name] = item.value ?? ""
        }
        return dict
    }

    static func makeJSONResponse(
        url: URL,
        statusCode: Int = 200,
        headers: [String: String] = [:],
        jsonObject: Any
    ) throws -> (HTTPURLResponse, Data) {
        let data = try JSONSerialization.data(withJSONObject: jsonObject, options: [])
        var allHeaders = headers
        allHeaders["Content-Type"] = "application/json"
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: allHeaders
        )!
        return (response, data)
    }

    static func makeAtomFeedXML(
        channelId: String,
        entries: [(videoId: String, title: String, publishedAt: Int)]
    ) -> Data {
        let entryXML = entries.map { entry in
            """
             <entry>
              <id>yt:video:\(entry.videoId)</id>
              <yt:videoId>\(entry.videoId)</yt:videoId>
              <yt:channelId>\(channelId)</yt:channelId>
              <title>\(entry.title)</title>
              <published>\(iso8601UTC(for: entry.publishedAt))</published>
              <media:group>
               <media:thumbnail url="https://i.ytimg.com/vi/\(entry.videoId)/hqdefault.jpg"/>
               <media:description>RSS summary for \(entry.videoId)</media:description>
              </media:group>
             </entry>
            """
        }.joined(separator: "\n")

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
         <yt:channelId>\(channelId)</yt:channelId>
        \(entryXML)
        </feed>
        """
        return Data(xml.utf8)
    }

    static func makeSubscriptionItemJSON(
        channelId: String,
        title: String,
        thumbnailURL: String? = nil
    ) -> [String: Any] {
        [
            "kind": "youtube#subscription",
            "snippet": [
                "title": title,
                "resourceId": [
                    "kind": "youtube#channel",
                    "channelId": channelId
                ],
                "thumbnails": [
                    "high": [
                        "url": thumbnailURL ?? "https://example.com/thumbs/\(channelId).jpg"
                    ]
                ]
            ]
        ]
    }

    static func makeVideoItemJSON(
        id: String,
        channelId: String,
        channelTitle: String,
        title: String,
        publishedAt: Int,
        durationISO: String,
        viewCount: Int,
        likeCount: Int,
        tags: [String] = ["tech"],
        categoryId: String = "28",
        liveBroadcastContent: String = "none"
    ) -> [String: Any] {
        [
            "kind": "youtube#video",
            "id": id,
            "snippet": [
                "publishedAt": iso8601UTC(for: publishedAt),
                "channelId": channelId,
                "channelTitle": channelTitle,
                "title": title,
                "description": "Enriched description for \(title)",
                "tags": tags,
                "categoryId": categoryId,
                "liveBroadcastContent": liveBroadcastContent,
                "thumbnails": [
                    "high": ["url": "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"]
                ]
            ],
            "contentDetails": [
                "duration": durationISO
            ],
            "statistics": [
                "viewCount": String(viewCount),
                "likeCount": String(likeCount)
            ]
        ]
    }

    static func makeSponsorBlockResponsePayload(
        entriesByVideoId: [String: [SponsorSegment]]
    ) throws -> Data {
        let array: [[String: Any]] = entriesByVideoId.keys.sorted().map { videoId in
            let segments = (entriesByVideoId[videoId] ?? []).map { seg -> [String: Any] in
                [
                    "UUID": seg.segmentUUID,
                    "category": seg.category.rawValue,
                    "actionType": seg.actionType.rawValue,
                    "segment": [seg.startSec, seg.endSec],
                    "votes": seg.votes
                ]
            }
            return [
                "videoID": videoId,
                "segments": segments
            ]
        }
        return try JSONSerialization.data(withJSONObject: array, options: [])
    }

    /// Builds a realistic YouTube `/feed/history` HTML document with both classic `videoRenderer`
    /// and modern `lockupViewModel` entries inside `var ytInitialData = {...};`.
    static func makeHistoryFeedHTML(
        standardEntries: [(videoId: String, length: String?, percent: Int?)],
        lockupEntries: [(videoId: String, length: String?, percent: Int?)] = []
    ) -> String {
        let standardItems: [String] = standardEntries.map { entry in
            var fields: [String] = ["\"videoId\": \"\(entry.videoId)\""]
            if let length = entry.length {
                fields.append("\"lengthText\": { \"simpleText\": \"\(length)\" }")
            }
            if let percent = entry.percent {
                fields.append("""
                    "thumbnailOverlays": [{
                      "thumbnailOverlayResumePlaybackRenderer": {
                        "percentDurationWatched": \(percent)
                      }
                    }]
                    """)
            }
            return "{ \"videoRenderer\": { \(fields.joined(separator: ", ")) } }"
        }

        let lockupItems: [String] = lockupEntries.map { entry in
            var overlays: [String] = []
            if let percent = entry.percent {
                overlays.append("""
                    {
                      "thumbnailOverlayProgressBarViewModel": {
                        "startPercent": \(percent)
                      }
                    }
                    """)
            }
            if let length = entry.length {
                overlays.append("""
                    {
                      "thumbnailBadgeViewModel": {
                        "text": "\(length)"
                      }
                    }
                    """)
            }
            return """
                {
                  "lockupViewModel": {
                    "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                    "contentId": "\(entry.videoId)",
                    "contentImage": {
                      "thumbnailViewModel": {
                        "overlays": [\(overlays.joined(separator: ","))]
                      }
                    }
                  }
                }
                """
        }

        let allItems = (standardItems + lockupItems).joined(separator: ",\n")
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head><title>Watch History - YouTube</title></head>
        <body>
        <script>
        var ytInitialData = {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [
                            \(allItems)
                          ]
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

    /// Builds a realistic Google Takeout `watch-history.json` UTF-8 payload.
    static func makeTakeoutJSON(
        entries: [(videoId: String, title: String, watchedAt: Int)]
    ) throws -> Data {
        let objects: [[String: Any]] = entries.map { entry in
            [
                "header": "YouTube",
                "title": "Watched \(entry.title)",
                "titleUrl": "https://www.youtube.com/watch?v=\(entry.videoId)",
                "time": iso8601UTC(for: entry.watchedAt)
            ]
        }
        return try JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted])
    }
}
