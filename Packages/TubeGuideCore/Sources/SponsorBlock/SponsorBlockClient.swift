import CryptoKit
import Foundation
import os
import TubeGuideDomain

/// Privacy-preserving SponsorBlock client implementing SHA-256 4-hex-character prefix lookup,
/// overlapping auto-skip interval merging, and SponsorBlock-adjusted effective EPG slot duration.
public final class SponsorBlockClient: SegmentProviding, Sendable {
    public static let defaultBaseURL = URL(string: "https://sponsor.ajay.app/api/skipSegments")!
    public static let defaultTimeoutInterval: TimeInterval = TimeInterval(ConfigConstants.sponsorBlockTimeoutMs) / 1000.0
    public static let defaultResourceTimeoutInterval: TimeInterval = max(12.0, defaultTimeoutInterval * 2.5)
    public static let defaultMaxRetries: Int = ConfigConstants.sponsorBlockMaxRetries
    private static let minRetryDelaySec: TimeInterval = 0.25
    private static let maxRetryAfterDelaySec: TimeInterval = 8.0

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = defaultTimeoutInterval
        config.timeoutIntervalForResource = defaultResourceTimeoutInterval
        return URLSession(configuration: config)
    }()

    private static let encodedActionTypesJSON: String = {
        let rawActionTypes = [
            SponsorActionType.skip.rawValue,
            SponsorActionType.mute.rawValue,
            SponsorActionType.full.rawValue
        ]
        if let data = try? JSONEncoder().encode(rawActionTypes),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return #"["skip","mute","full"]"#
    }()

    public let baseURL: URL
    public let timeoutInterval: TimeInterval
    public let maxRetries: Int
    private let session: URLSession
    private let retryDelay: @Sendable (Int, TimeInterval?) async throws -> Void
    private let rateLimitedUntilLock = OSAllocatedUnfairLock<Date?>(initialState: nil)

    public init(
        session: URLSession = SponsorBlockClient.defaultURLSession,
        baseURL: URL = SponsorBlockClient.defaultBaseURL,
        timeoutInterval: TimeInterval = SponsorBlockClient.defaultTimeoutInterval,
        maxRetries: Int = SponsorBlockClient.defaultMaxRetries,
        retryDelay: (@Sendable (Int, TimeInterval?) async throws -> Void)? = nil
    ) {
        self.session = session
        self.baseURL = baseURL
        self.timeoutInterval = timeoutInterval
        self.maxRetries = max(0, maxRetries)
        self.retryDelay = retryDelay ?? Self.defaultRetryDelay
    }

    /// Computes the lowercase 4-hex-character prefix of `SHA256(videoId)` for privacy-preserving lookup.
    public static func hashPrefix(for videoId: String) -> String {
        let digest = SHA256.hash(data: Data(videoId.utf8))
        return digest.prefix(2).map { String(format: "%02x", $0) }.joined()
    }

    public func fetchSegments(videoId: String, categories: [SponsorCategory]) async throws -> [SponsorSegment] {
        guard !categories.isEmpty, !videoId.isEmpty else {
            return []
        }

        if let deadline = rateLimitedUntilLock.withLock({ $0 }) {
            let remaining = deadline.timeIntervalSinceNow
            if remaining > Self.maxRetryAfterDelaySec {
                throw DomainError.networkError(
                    "SponsorBlock API rate-limited for \(Int(ceil(remaining)))s; skipping retry."
                )
            } else if remaining <= 0 {
                rateLimitedUntilLock.withLock { $0 = nil }
            }
        }

        let requestURL = try buildRequestURL(for: videoId, categories: categories)
        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutInterval
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        for attempt in 0...maxRetries {
            try Task.checkCancellation()

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as DomainError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch let urlError as URLError {
                if attempt < maxRetries && Self.isTransientURLError(urlError) {
                    try await retryDelay(attempt, nil)
                    continue
                }
                throw DomainError.networkError("SponsorBlock request failed: \(urlError.localizedDescription)")
            } catch {
                throw DomainError.networkError("SponsorBlock request failed: \(error.localizedDescription)")
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw DomainError.networkError("SponsorBlock returned a non-HTTP response.")
            }

            if httpResponse.statusCode == 404 {
                return []
            }

            if (200...299).contains(httpResponse.statusCode) {
                return try parseSegments(from: data, targetVideoId: videoId)
            }

            if httpResponse.statusCode == 429 {
                let rawRetryAfter = Self.parseRetryAfter(from: httpResponse)
                let serverWait = max(Self.minRetryDelaySec, rawRetryAfter ?? Self.minRetryDelaySec)
                let cooldownDeadline = Date().addingTimeInterval(min(300.0, serverWait))
                rateLimitedUntilLock.withLock { current in
                    if let current, current > cooldownDeadline { return }
                    current = cooldownDeadline
                }
                // Fail fast if the server asks for a long cooldown (> maxRetryAfterDelaySec)
                // instead of hammering the rate-limited endpoint every 8 seconds.
                if let rawRetryAfter, rawRetryAfter > Self.maxRetryAfterDelaySec {
                    throw DomainError.networkError(
                        "SponsorBlock API returned HTTP 429 (Retry-After \(Int(ceil(rawRetryAfter)))s)."
                    )
                }
                if attempt < maxRetries {
                    try await retryDelay(attempt, rawRetryAfter)
                    continue
                }
            } else if (500...599).contains(httpResponse.statusCode) && attempt < maxRetries {
                let retryAfter = Self.parseRetryAfter(from: httpResponse)
                try await retryDelay(attempt, retryAfter)
                continue
            }

            throw DomainError.networkError("SponsorBlock API returned HTTP \(httpResponse.statusCode).")
        }

        throw DomainError.networkError("SponsorBlock request exhausted retries.")
    }

    public func mergeOverlappingIntervals(
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> [TimeIntervalRange] {
        guard !segments.isEmpty, !autoSkipCategories.isEmpty else {
            return []
        }

        let sorted = segments
            .filter { segment in
                autoSkipCategories.contains(segment.category)
                    && segment.actionType == .skip
                    && segment.startSec.isFinite
                    && segment.endSec.isFinite
                    && segment.endSec > segment.startSec
            }
            .map { TimeIntervalRange(start: $0.startSec, end: $0.endSec) }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start {
                    return lhs.start < rhs.start
                }
                return lhs.end < rhs.end
            }

        guard !sorted.isEmpty else {
            return []
        }

        var merged: [TimeIntervalRange] = [sorted[0]]
        for interval in sorted.dropFirst() {
            let lastIndex = merged.count - 1
            if interval.start <= merged[lastIndex].end {
                merged[lastIndex].end = max(merged[lastIndex].end, interval.end)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    public func effectiveDuration(
        rawDurationSec: Int,
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> Int {
        let upperBound = Double(max(0, rawDurationSec))
        let merged = mergeOverlappingIntervals(
            segments: segments,
            autoSkipCategories: autoSkipCategories
        )

        var totalSkipped: Double = 0
        for interval in merged {
            let clampedStart = min(max(interval.start, 0), upperBound)
            let clampedEnd = min(max(interval.end, 0), upperBound)
            if clampedEnd > clampedStart {
                totalSkipped += clampedEnd - clampedStart
            }
        }

        let adjusted = rawDurationSec - Int(totalSkipped.rounded())
        return max(ConfigConstants.minEffectiveDurationSec, adjusted)
    }

    // MARK: - Private Helpers

    private func buildRequestURL(for videoId: String, categories: [SponsorCategory]) throws -> URL {
        let prefix = Self.hashPrefix(for: videoId)
        let endpoint = baseURL.appendingPathComponent(prefix)

        var seen = Set<SponsorCategory>()
        let rawCategories = categories.compactMap { category -> String? in
            seen.insert(category).inserted ? category.rawValue : nil
        }

        let categoriesData: Data
        do {
            categoriesData = try JSONEncoder().encode(rawCategories)
        } catch {
            throw DomainError.invalidInput("Failed to encode SponsorBlock categories: \(error.localizedDescription)")
        }

        guard let categoriesJSON = String(data: categoriesData, encoding: .utf8) else {
            throw DomainError.invalidInput("Failed to serialize SponsorBlock categories as UTF-8.")
        }

        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw DomainError.invalidInput("Invalid SponsorBlock base URL: \(baseURL.absoluteString)")
        }
        components.queryItems = [
            URLQueryItem(name: "categories", value: categoriesJSON),
            URLQueryItem(name: "actionTypes", value: Self.encodedActionTypesJSON)
        ]

        guard let finalURL = components.url else {
            throw DomainError.invalidInput("Failed to construct SponsorBlock request URL.")
        }
        return finalURL
    }

    private func parseSegments(from data: Data, targetVideoId: String) throws -> [SponsorSegment] {
        let decoder = JSONDecoder()
        decoder.userInfo[.sponsorBlockTargetVideoId] = targetVideoId
        let entries: [RawVideoEntry]
        do {
            entries = try decoder.decode([RawVideoEntry].self, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode SponsorBlock response: \(error.localizedDescription)")
        }

        return entries
            .filter { $0.videoID == targetVideoId }
            .flatMap { entry in
                entry.segments.compactMap { lossy -> SponsorSegment? in
                    guard let raw = lossy.value else { return nil }
                    return mapSegment(raw, videoId: targetVideoId)
                }
            }
            .sorted { lhs, rhs in
                if lhs.startSec != rhs.startSec {
                    return lhs.startSec < rhs.startSec
                }
                if lhs.endSec != rhs.endSec {
                    return lhs.endSec > rhs.endSec
                }
                return lhs.segmentUUID < rhs.segmentUUID
            }
    }

    private static func isTransientURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut,
             .networkConnectionLost,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .internationalRoamingOff,
             .resourceUnavailable,
             .badServerResponse:
            return true
        default:
            return false
        }
    }

    private static func parseRetryAfter(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard let rawValue = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawValue.isEmpty
        else {
            return nil
        }
        if let seconds = Double(rawValue), seconds.isFinite, seconds >= 0 {
            return max(minRetryDelaySec, seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        if let date = formatter.date(from: rawValue) {
            let delta = date.timeIntervalSince(now)
            if delta.isFinite {
                return max(minRetryDelaySec, delta)
            }
        }
        return nil
    }

    private static func defaultRetryDelay(attempt: Int, retryAfter: TimeInterval?) async throws {
        let delay: TimeInterval
        if let retryAfter, retryAfter.isFinite {
            delay = min(maxRetryAfterDelaySec, max(minRetryDelaySec, retryAfter))
        } else {
            let exponential = 0.35 * pow(2.5, Double(max(0, attempt)))
            delay = min(4.0, max(minRetryDelaySec, exponential))
        }
        let nanos = UInt64((delay * 1_000_000_000.0).rounded())
        try await Task.sleep(nanoseconds: nanos)
    }

    private func mapSegment(_ raw: RawSegment, videoId: String) -> SponsorSegment? {
        guard !raw.uuid.isEmpty else { return nil }
        guard let category = SponsorCategory(rawValue: raw.category) else { return nil }

        let actionType: SponsorActionType
        if let rawActionType = raw.actionType {
            guard let parsed = SponsorActionType(rawValue: rawActionType) else {
                return nil
            }
            actionType = parsed
        } else {
            actionType = .skip
        }

        guard raw.segment.count == 2 else { return nil }
        let startSec = raw.segment[0]
        let endSec = raw.segment[1]
        guard startSec.isFinite, endSec.isFinite, startSec >= 0, endSec >= 0 else {
            return nil
        }

        switch actionType {
        case .skip, .mute:
            guard endSec > startSec else { return nil }
        case .poi, .full:
            guard endSec >= startSec else { return nil }
        }

        return SponsorSegment(
            segmentUUID: raw.uuid,
            videoId: videoId,
            category: category,
            actionType: actionType,
            startSec: startSec,
            endSec: endSec,
            votes: raw.votes ?? 0
        )
    }
}

// MARK: - Wire DTOs

private struct LossyElement<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.value = try? container.decode(Value.self)
    }
}

private extension CodingUserInfoKey {
    static let sponsorBlockTargetVideoId = CodingUserInfoKey(rawValue: "tubeguide.sponsorBlock.targetVideoId")!
}

private struct RawVideoEntry: Decodable {
    let videoID: String?
    let segments: [LossyElement<RawSegment>]

    enum CodingKeys: String, CodingKey {
        case videoID
        case segments
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVideoID = try container.decodeIfPresent(String.self, forKey: .videoID)
        self.videoID = decodedVideoID
        if let targetVideoId = decoder.userInfo[.sponsorBlockTargetVideoId] as? String,
           decodedVideoID != targetVideoId
        {
            self.segments = []
        } else {
            self.segments = (try? container.decodeIfPresent([LossyElement<RawSegment>].self, forKey: .segments)) ?? []
        }
    }
}

private struct RawSegment: Decodable {
    let uuid: String
    let category: String
    let actionType: String?
    let segment: [Double]
    let votes: Int?

    enum CodingKeys: String, CodingKey {
        case uuid = "UUID"
        case category
        case actionType
        case segment
        case votes
    }
}
