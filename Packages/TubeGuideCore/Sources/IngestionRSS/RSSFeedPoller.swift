import Foundation
import TubeGuideDomain

/// Polls public YouTube channel Atom feeds with conditional HTTP headers (`ETag` / `If-Modified-Since`)
/// and bounded concurrency so unchanged feeds incur zero API quota and failing channels never abort a batch.
public struct RSSFeedPoller: RSSFeedPolling, Sendable {
    public static let defaultFeedBaseURL = "https://www.youtube.com/feeds/videos.xml"
    public static let requestTimeoutInterval: TimeInterval = 20
    public static let resourceTimeoutInterval: TimeInterval = 30

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = requestTimeoutInterval
        config.timeoutIntervalForResource = resourceTimeoutInterval
        config.httpMaximumConnectionsPerHost = max(8, ConfigConstants.rssMaxConcurrency)
        return URLSession(configuration: config)
    }()

    private struct SinglePollOutcome: Sendable {
        let result: RSSPollResult
        let hitRateLimit: Bool
        let wasCancelled: Bool
    }

    private let session: URLSession
    private let maxConcurrency: Int
    private let clock: any ClockProviding
    private let feedBaseURL: String
    private let parser: YouTubeAtomParser

    public init(
        session: URLSession = RSSFeedPoller.defaultURLSession,
        maxConcurrency: Int = ConfigConstants.rssMaxConcurrency,
        clock: any ClockProviding = SystemClock(),
        feedBaseURL: String = RSSFeedPoller.defaultFeedBaseURL,
        parser: YouTubeAtomParser = YouTubeAtomParser()
    ) {
        self.session = session
        self.maxConcurrency = max(1, maxConcurrency)
        self.clock = clock
        self.feedBaseURL = feedBaseURL
        self.parser = parser
    }

    /// Polls all provided channels with concurrency capped at `maxConcurrency`, returning results
    /// in the exact deterministic order of `channels`. Stops spawning new requests immediately if
    /// the calling task is cancelled or if YouTube responds with HTTP 429 rate limiting.
    public func pollChannels(_ channels: [Channel]) async -> [RSSPollResult] {
        guard !channels.isEmpty, !Task.isCancelled else { return [] }

        let limit = min(maxConcurrency, channels.count)
        var orderedResults = Array<RSSPollResult?>(repeating: nil, count: channels.count)

        await withTaskGroup(of: (Int, SinglePollOutcome).self) { group in
            var nextIndex = 0
            var stopped = false

            while nextIndex < limit {
                if Task.isCancelled {
                    stopped = true
                    group.cancelAll()
                    break
                }
                let index = nextIndex
                let channel = channels[index]
                nextIndex += 1
                group.addTask {
                    let outcome = await self.pollChannelOutcome(channel)
                    return (index, outcome)
                }
            }

            for await (index, outcome) in group {
                if !outcome.wasCancelled {
                    orderedResults[index] = outcome.result
                }

                if Task.isCancelled || outcome.hitRateLimit {
                    if !stopped {
                        stopped = true
                        group.cancelAll()
                    }
                    continue
                }

                if !stopped && nextIndex < channels.count {
                    let indexToRun = nextIndex
                    let channel = channels[indexToRun]
                    nextIndex += 1
                    group.addTask {
                        let outcome = await self.pollChannelOutcome(channel)
                        return (indexToRun, outcome)
                    }
                }
            }
        }

        return orderedResults.compactMap { $0 }
    }

    /// Polls a single channel's Atom feed and maps any HTTP, network, or parsing error to `.failed`.
    public func pollChannel(_ channel: Channel) async -> RSSPollResult {
        (await pollChannelOutcome(channel)).result
    }

    private func pollChannelOutcome(_ channel: Channel) async -> SinglePollOutcome {
        if Task.isCancelled {
            return SinglePollOutcome(
                result: RSSPollResult(
                    channelId: channel.channelId,
                    status: .failed("RSS poll cancelled."),
                    polledAt: clock.nowUnix
                ),
                hitRateLimit: false,
                wasCancelled: true
            )
        }

        guard let request = buildRequest(for: channel) else {
            return SinglePollOutcome(
                result: RSSPollResult(
                    channelId: channel.channelId,
                    status: .failed("Failed to construct feed URL for channel '\(channel.channelId)'."),
                    polledAt: clock.nowUnix
                ),
                hitRateLimit: false,
                wasCancelled: false
            )
        }

        do {
            let (data, response) = try await session.data(for: request)
            let polledAt = clock.nowUnix

            guard let httpResponse = response as? HTTPURLResponse else {
                return SinglePollOutcome(
                    result: RSSPollResult(
                        channelId: channel.channelId,
                        status: .failed("Received non-HTTP response for channel '\(channel.channelId)'."),
                        polledAt: polledAt
                    ),
                    hitRateLimit: false,
                    wasCancelled: false
                )
            }

            switch httpResponse.statusCode {
            case 304:
                return SinglePollOutcome(
                    result: RSSPollResult(
                        channelId: channel.channelId,
                        status: .notModified,
                        polledAt: polledAt
                    ),
                    hitRateLimit: false,
                    wasCancelled: false
                )

            case 200:
                do {
                    let videos = try parser.parse(data: data, fallbackChannelId: channel.channelId)
                    let etag = Self.headerValue("ETag", in: httpResponse)
                    let lastModified = Self.headerValue("Last-Modified", in: httpResponse)
                    return SinglePollOutcome(
                        result: RSSPollResult(
                            channelId: channel.channelId,
                            status: .updated(videos: videos, etag: etag, lastModified: lastModified),
                            polledAt: polledAt
                        ),
                        hitRateLimit: false,
                        wasCancelled: false
                    )
                } catch {
                    return SinglePollOutcome(
                        result: RSSPollResult(
                            channelId: channel.channelId,
                            status: .failed(error.localizedDescription),
                            polledAt: polledAt
                        ),
                        hitRateLimit: false,
                        wasCancelled: false
                    )
                }

            case 429:
                let retryAfter = Self.headerValue("Retry-After", in: httpResponse)
                let suffix = retryAfter.map { " (Retry-After: \($0))" } ?? ""
                return SinglePollOutcome(
                    result: RSSPollResult(
                        channelId: channel.channelId,
                        status: .failed("Rate limited by YouTube RSS: HTTP 429\(suffix)."),
                        polledAt: polledAt
                    ),
                    hitRateLimit: true,
                    wasCancelled: false
                )

            case 503:
                let retryAfter = Self.headerValue("Retry-After", in: httpResponse)
                let suffix = retryAfter.map { " (Retry-After: \($0))" } ?? ""
                return SinglePollOutcome(
                    result: RSSPollResult(
                        channelId: channel.channelId,
                        status: .failed("Unexpected HTTP status 503\(suffix)."),
                        polledAt: polledAt
                    ),
                    hitRateLimit: retryAfter != nil,
                    wasCancelled: false
                )

            default:
                return SinglePollOutcome(
                    result: RSSPollResult(
                        channelId: channel.channelId,
                        status: .failed("Unexpected HTTP status \(httpResponse.statusCode)."),
                        polledAt: polledAt
                    ),
                    hitRateLimit: false,
                    wasCancelled: false
                )
            }
        } catch is CancellationError {
            return SinglePollOutcome(
                result: RSSPollResult(
                    channelId: channel.channelId,
                    status: .failed("RSS poll cancelled."),
                    polledAt: clock.nowUnix
                ),
                hitRateLimit: false,
                wasCancelled: true
            )
        } catch let urlError as URLError where urlError.code == .cancelled {
            return SinglePollOutcome(
                result: RSSPollResult(
                    channelId: channel.channelId,
                    status: .failed("RSS poll cancelled."),
                    polledAt: clock.nowUnix
                ),
                hitRateLimit: false,
                wasCancelled: true
            )
        } catch {
            return SinglePollOutcome(
                result: RSSPollResult(
                    channelId: channel.channelId,
                    status: .failed(error.localizedDescription),
                    polledAt: clock.nowUnix
                ),
                hitRateLimit: false,
                wasCancelled: false
            )
        }
    }

    private func buildRequest(for channel: Channel) -> URLRequest? {
        let trimmedChannelId = channel.channelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannelId.isEmpty,
              !trimmedChannelId.hasPrefix("feed-ch-"),
              !trimmedChannelId.hasPrefix("history-ch-"),
              !trimmedChannelId.hasPrefix("takeout-ch-"),
              trimmedChannelId != "UC_TUBEGUIDE_UNAVAILABLE",
              var components = URLComponents(string: feedBaseURL)
        else {
            return nil
        }

        var queryItems = components.queryItems ?? []
        queryItems.append(URLQueryItem(name: "channel_id", value: trimmedChannelId))
        components.queryItems = queryItems

        guard let url = components.url else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.requestTimeoutInterval
        request.setValue("application/atom+xml, application/xml;q=0.9, */*;q=0.8", forHTTPHeaderField: "Accept")

        if let etag = channel.rssETag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = channel.rssLastModified, !lastModified.isEmpty {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        return request
    }

    private static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        if let value = response.value(forHTTPHeaderField: name), !value.isEmpty {
            return value
        }
        let target = name.lowercased()
        for (key, value) in response.allHeaderFields {
            if let keyString = key as? String, keyString.lowercased() == target {
                let stringValue = String(describing: value)
                return stringValue.isEmpty ? nil : stringValue
            }
        }
        return nil
    }
}
