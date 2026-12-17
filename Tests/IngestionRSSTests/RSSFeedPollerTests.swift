import Foundation
import os
import Testing
import TubeGuideDomain
import TubeGuideIngestionRSS
import TubeGuideTestSupport

/// Async `URLProtocol` stub used strictly in concurrency tests so multiple `URLSession` requests
/// remain genuinely in-flight at the same time (unlike synchronous `startLoading` handlers).
private final class AsyncConcurrencyURLProtocol: URLProtocol, @unchecked Sendable {
    typealias AsyncHandler = @Sendable (URLRequest) -> (delaySeconds: Double, response: HTTPURLResponse, data: Data)

    private static let sessionHeaderKey = "X-TubeGuide-AsyncRSS-Session"
    private static let registry = OSAllocatedUnfairLock<[String: (counter: AtomicConcurrencyCounter, handler: AsyncHandler)]>(
        initialState: [:]
    )

    private let stopped = OSAllocatedUnfairLock<Bool>(initialState: false)

    static func makeSession(
        counter: AtomicConcurrencyCounter,
        handler: @escaping AsyncHandler
    ) -> (session: URLSession, sessionId: String) {
        let sessionId = UUID().uuidString
        registry.withLock { $0[sessionId] = (counter, handler) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AsyncConcurrencyURLProtocol.self]
        config.httpAdditionalHeaders = [sessionHeaderKey: sessionId]
        config.httpMaximumConnectionsPerHost = 32
        return (URLSession(configuration: config), sessionId)
    }

    static func unregister(sessionId: String) {
        registry.withLock { _ = $0.removeValue(forKey: sessionId) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: sessionHeaderKey) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let sessionId = request.value(forHTTPHeaderField: Self.sessionHeaderKey),
              let entry = Self.registry.withLock({ $0[sessionId] })
        else {
            client?.urlProtocol(
                self,
                didFailWithError: DomainError.networkError("No async mock handler registered.")
            )
            return
        }

        let counter = entry.counter
        let (delaySeconds, response, data) = entry.handler(request)
        counter.enter()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delaySeconds) {
            let wasStopped = self.stopped.withLock { $0 }
            counter.exit()
            guard !wasStopped else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}

private final class AtomicConcurrencyCounter: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (current: 0, peak: 0, total: 0))

    func enter() {
        state.withLock { value in
            value.current += 1
            value.total += 1
            if value.current > value.peak {
                value.peak = value.current
            }
        }
    }

    func exit() {
        state.withLock { value in
            value.current -= 1
        }
    }

    var peak: Int { state.withLock { $0.peak } }
    var current: Int { state.withLock { $0.current } }
    var total: Int { state.withLock { $0.total } }
}

@Suite("RSSFeedPoller")
struct RSSFeedPollerTests {
    private static func sampleAtomXML(
        channelId: String,
        videoId: String = "vid_0000001",
        title: String = "Sample Video",
        published: String = "2026-12-10T15:30:00+00:00"
    ) -> Data {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
         <yt:channelId>\(channelId)</yt:channelId>
         <entry>
          <id>yt:video:\(videoId)</id>
          <yt:videoId>\(videoId)</yt:videoId>
          <yt:channelId>\(channelId)</yt:channelId>
          <title>\(title)</title>
          <published>\(published)</published>
          <media:group>
           <media:thumbnail url="https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"/>
           <media:description>Description for \(videoId)</media:description>
          </media:group>
         </entry>
        </feed>
        """
        return Data(xml.utf8)
    }

    @Test("Sends If-None-Match and If-Modified-Since headers and maps HTTP 304 to .notModified")
    func conditionalHeadersAndNotModified() async throws {
        let capturedHeaders = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let capturedURL = OSAllocatedUnfairLock<String?>(initialState: nil)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            capturedURL.withLock { $0 = request.url?.absoluteString }
            capturedHeaders.withLock { headers in
                if let etag = request.value(forHTTPHeaderField: "If-None-Match") {
                    headers["If-None-Match"] = etag
                }
                if let modified = request.value(forHTTPHeaderField: "If-Modified-Since") {
                    headers["If-Modified-Since"] = modified
                }
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (response, Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let clock = FixedClock(nowUnix: 1_765_901_234)
        let poller = RSSFeedPoller(session: session, maxConcurrency: 4, clock: clock)
        let channel = Channel(
            channelId: "UC_304_TEST",
            title: "Cached Creator",
            rssETag: "\"etag-v1-abc\"",
            rssLastModified: "Thu, 10 Dec 2026 15:30:00 GMT"
        )

        let results = await poller.pollChannels([channel])
        try #require(results.count == 1)

        #expect(capturedURL.withLock { $0 } == "https://www.youtube.com/feeds/videos.xml?channel_id=UC_304_TEST")
        #expect(capturedHeaders.withLock { $0["If-None-Match"] } == "\"etag-v1-abc\"")
        #expect(capturedHeaders.withLock { $0["If-Modified-Since"] } == "Thu, 10 Dec 2026 15:30:00 GMT")
        #expect(results[0] == RSSPollResult(channelId: "UC_304_TEST", status: .notModified, polledAt: 1_765_901_234))
    }

    @Test("Extracts updated ETag and Last-Modified headers (case-insensitive) and parsed videos on HTTP 200")
    func extractsUpdatedHeadersAndVideosOn200() async throws {
        let sentConditionalHeaders = OSAllocatedUnfairLock<Bool>(initialState: false)
        let capturedURL = OSAllocatedUnfairLock<String?>(initialState: nil)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            capturedURL.withLock { $0 = request.url?.absoluteString }
            if request.value(forHTTPHeaderField: "If-None-Match") != nil ||
                request.value(forHTTPHeaderField: "If-Modified-Since") != nil
            {
                sentConditionalHeaders.withLock { $0 = true }
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "etag": "W/\"fresh-etag-99\"",
                    "last-modified": "Fri, 11 Dec 2026 09:00:00 GMT"
                ]
            )!
            let payload = Self.sampleAtomXML(
                channelId: "UC_200_TEST",
                videoId: "freshVid777",
                title: "Fresh Upload",
                published: "2026-12-11T09:00:00.250Z"
            )
            return (response, payload)
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let clock = FixedClock(nowUnix: 1_765_905_000)
        let poller = RSSFeedPoller(
            session: session,
            maxConcurrency: 4,
            clock: clock,
            feedBaseURL: "https://feeds.example.test/videos.xml?source=test"
        )
        let channel = TestFixtures.channel(id: "UC_200_TEST", title: "Fresh Creator")

        let results = await poller.pollChannels([channel])
        try #require(results.count == 1)
        #expect(sentConditionalHeaders.withLock { $0 } == false)
        #expect(capturedURL.withLock { $0 } == "https://feeds.example.test/videos.xml?source=test&channel_id=UC_200_TEST")

        let result = results[0]
        #expect(result.channelId == "UC_200_TEST")
        #expect(result.polledAt == 1_765_905_000)

        guard case .updated(let videos, let etag, let lastModified) = result.status else {
            Issue.record("Expected .updated status, got \(result.status)")
            return
        }
        #expect(etag == "W/\"fresh-etag-99\"")
        #expect(lastModified == "Fri, 11 Dec 2026 09:00:00 GMT")
        try #require(videos.count == 1)
        #expect(videos[0].videoId == "freshVid777")
        #expect(videos[0].channelId == "UC_200_TEST")
        #expect(videos[0].title == "Fresh Upload")
        #expect(videos[0].thumbnailURL == "https://i.ytimg.com/vi/freshVid777/hqdefault.jpg")
        #expect(videos[0].description == "Description for freshVid777")
    }

    @Test("Polls 20 channels via MockURLProtocol within maxConcurrency and in deterministic input order")
    func polls20ChannelsViaMockURLProtocolInOrder() async throws {
        let maxConcurrency = 4
        let counter = AtomicConcurrencyCounter()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            counter.enter()
            defer { counter.exit() }

            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let channelId = components?.queryItems?.first(where: { $0.name == "channel_id" })?.value ?? "UNKNOWN"

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"etag-\(channelId)\""]
            )!
            return (response, Self.sampleAtomXML(channelId: channelId, videoId: "vid_\(channelId)"))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let channels = (0..<20).map { idx in
            TestFixtures.channel(id: String(format: "UC_MOCK_%02d", idx), title: "Channel \(idx)")
        }

        let clock = FixedClock(nowUnix: 1_765_910_000)
        let poller = RSSFeedPoller(session: session, maxConcurrency: maxConcurrency, clock: clock)
        let results = await poller.pollChannels(channels)

        #expect(results.count == 20)
        #expect(counter.total == 20)
        #expect(counter.current == 0)
        #expect(counter.peak >= 1)
        #expect(counter.peak <= maxConcurrency)
        #expect(results.map(\.channelId) == channels.map(\.channelId))

        for (index, result) in results.enumerated() {
            let expectedChannelId = channels[index].channelId
            guard case .updated(let videos, let etag, _) = result.status else {
                Issue.record("Expected .updated for \(expectedChannelId), got \(result.status)")
                continue
            }
            #expect(etag == "\"etag-\(expectedChannelId)\"")
            #expect(videos.first?.videoId == "vid_\(expectedChannelId)")
        }
    }

    @Test("Enforces true concurrent cap of 4 and default 8 across 20 channels with out-of-order completion")
    func enforcesTrueBoundedConcurrencyAcross20Channels() async throws {
        for configuredLimit in [4, ConfigConstants.rssMaxConcurrency] {
            let counter = AtomicConcurrencyCounter()
            let (session, sessionId) = AsyncConcurrencyURLProtocol.makeSession(counter: counter) { request in
                let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
                let channelId = components?.queryItems?.first(where: { $0.name == "channel_id" })?.value ?? "UNKNOWN"
                let index = Int(channelId.split(separator: "_").last ?? "0") ?? 0

                // Make earlier channels finish slower than later channels to stress deterministic ordering.
                let delaySeconds = 0.04 + Double((20 - index) % 5) * 0.012
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": "\"etag-\(channelId)\""]
                )!
                return (delaySeconds, response, Self.sampleAtomXML(channelId: channelId, videoId: "vid_\(channelId)"))
            }
            defer { AsyncConcurrencyURLProtocol.unregister(sessionId: sessionId) }

            let channels = (0..<20).map { idx in
                TestFixtures.channel(id: String(format: "UC_CONC_%02d", idx), title: "Channel \(idx)")
            }

            let clock = FixedClock(nowUnix: 1_765_915_000)
            let poller = RSSFeedPoller(session: session, maxConcurrency: configuredLimit, clock: clock)
            let results = await poller.pollChannels(channels)

            #expect(results.count == 20)
            #expect(counter.total == 20)
            #expect(counter.current == 0)
            #expect(counter.peak == configuredLimit)
            #expect(results.map(\.channelId) == channels.map(\.channelId))
        }
    }

    @Test("Isolates HTTP 500, invalid XML, empty channel ID, and network errors without interrupting healthy channels")
    func faultIsolationWithinBatch() async throws {
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let channelId = components?.queryItems?.first(where: { $0.name == "channel_id" })?.value ?? ""

            switch channelId {
            case "UC_OK_1":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": "\"ok-1\""]
                )!
                return (response, Self.sampleAtomXML(channelId: channelId, videoId: "vid_ok_1"))

            case "UC_HTTP_500":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 500,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (response, Data("Internal Server Error".utf8))

            case "UC_BAD_XML":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (response, Data("<feed><entry><title>Broken XML".utf8))

            case "UC_NET_ERR":
                throw URLError(.timedOut)

            case "UC_CACHED_304":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 304,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (response, Data())

            case "UC_OK_2":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": "\"ok-2\""]
                )!
                return (response, Self.sampleAtomXML(channelId: channelId, videoId: "vid_ok_2"))

            default:
                throw DomainError.networkError("Unexpected channel \(channelId)")
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let channels = [
            TestFixtures.channel(id: "UC_OK_1"),
            TestFixtures.channel(id: "UC_HTTP_500"),
            TestFixtures.channel(id: "UC_BAD_XML"),
            TestFixtures.channel(id: "UC_NET_ERR"),
            Channel(channelId: "UC_CACHED_304", title: "Cached", rssETag: "\"v1\""),
            Channel(channelId: "", title: "Empty ID"),
            TestFixtures.channel(id: "UC_OK_2")
        ]

        let clock = FixedClock(nowUnix: 1_765_920_000)
        let poller = RSSFeedPoller(session: session, maxConcurrency: 3, clock: clock)
        let results = await poller.pollChannels(channels)

        try #require(results.count == 7)
        #expect(results.map(\.channelId) == channels.map(\.channelId))

        if case .updated(let videos, let etag, _) = results[0].status {
            #expect(videos.map(\.videoId) == ["vid_ok_1"])
            #expect(etag == "\"ok-1\"")
        } else {
            Issue.record("Expected UC_OK_1 to succeed, got \(results[0].status)")
        }

        if case .failed(let message) = results[1].status {
            #expect(message.contains("500"))
        } else {
            Issue.record("Expected UC_HTTP_500 to fail, got \(results[1].status)")
        }

        if case .failed(let message) = results[2].status {
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected UC_BAD_XML to fail, got \(results[2].status)")
        }

        if case .failed(let message) = results[3].status {
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected UC_NET_ERR to fail, got \(results[3].status)")
        }

        #expect(results[4].status == .notModified)

        if case .failed(let message) = results[5].status {
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected empty channelId to fail, got \(results[5].status)")
        }

        if case .updated(let videos, let etag, _) = results[6].status {
            #expect(videos.map(\.videoId) == ["vid_ok_2"])
            #expect(etag == "\"ok-2\"")
        } else {
            Issue.record("Expected UC_OK_2 to succeed, got \(results[6].status)")
        }
    }

    @Test("Clamps non-positive maxConcurrency safely and returns empty array for empty channel list")
    func handlesEmptyListAndNonPositiveConcurrency() async {
        let called = OSAllocatedUnfairLock<Bool>(initialState: false)
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            called.withLock { $0 = true }
            let response = HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let emptyPoller = RSSFeedPoller(session: session)
        let emptyResults = await emptyPoller.pollChannels([])
        #expect(emptyResults.isEmpty)
        #expect(called.withLock { $0 } == false)

        let clampedPoller = RSSFeedPoller(session: session, maxConcurrency: 0, clock: FixedClock(nowUnix: 42))
        let singleResults = await clampedPoller.pollChannels([TestFixtures.channel(id: "UC_CLAMP")])
        #expect(singleResults == [RSSPollResult(channelId: "UC_CLAMP", status: .notModified, polledAt: 42)])
    }

    @Test("Sets explicit 20s timeout on RSS feed requests and default URLSession")
    func setsExplicitRequestTimeout() async throws {
        #expect(RSSFeedPoller.defaultURLSession.configuration.timeoutIntervalForRequest == 20)
        let capturedTimeout = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            capturedTimeout.withLock { $0 = request.timeoutInterval }
            let response = HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let poller = RSSFeedPoller(session: session, maxConcurrency: 2, clock: FixedClock(nowUnix: 100))
        _ = await poller.pollChannels([TestFixtures.channel(id: "UC_TIMEOUT")])
        #expect(capturedTimeout.withLock { $0 } == 20)
    }

    @Test("Stops spawning remaining channel polls immediately when HTTP 429 rate limiting triggers")
    func stopsSpawningTasksOnHTTP429() async throws {
        let requestCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let current = requestCount.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 429,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Retry-After": "120"]
                )!
                return (response, Data("Too Many Requests".utf8))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (response, Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let channels = (0..<20).map { TestFixtures.channel(id: "UC_RL_\($0)") }
        let poller = RSSFeedPoller(session: session, maxConcurrency: 2, clock: FixedClock(nowUnix: 500))
        let results = await poller.pollChannels(channels)

        // Must stop after initial concurrency wave (<= 2 requests) instead of polling all 20 channels.
        #expect(requestCount.withLock { $0 } <= 2)
        #expect(results.count <= 2)
        let saw429Failure = results.contains { result in
            if case .failed(let message) = result.status {
                return message.contains("429")
            }
            return false
        }
        #expect(saw429Failure)
    }

    @Test("Stops spawning new RSS tasks immediately when the parent Task is cancelled")
    func stopsSpawningTasksOnTaskCancellation() async throws {
        let counter = AtomicConcurrencyCounter()
        let (session, sessionId) = AsyncConcurrencyURLProtocol.makeSession(counter: counter) { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (0.15, response, Data())
        }
        defer { AsyncConcurrencyURLProtocol.unregister(sessionId: sessionId) }

        let channels = (0..<30).map { TestFixtures.channel(id: "UC_CANCEL_\($0)") }
        let poller = RSSFeedPoller(session: session, maxConcurrency: 3, clock: FixedClock(nowUnix: 600))

        let pollTask = Task {
            await poller.pollChannels(channels)
        }
        // Give the initial concurrency wave (3 tasks) time to start, then cancel.
        try await Task.sleep(nanoseconds: 30_000_000)
        pollTask.cancel()
        _ = await pollTask.value

        // Cancelled poll must not spawn the remaining ~27 channels.
        #expect(counter.total <= 6)
    }
}
