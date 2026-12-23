import Foundation
import Security
import TubeGuideDomain

/// Standalone Swift InnerTube client for tvOS & macOS supporting:
/// - Authenticated Apple HLS stream resolution (`POST /youtubei/v1/player`) with automatic
///   `VISIONOS` -> `IOS` fallback and hot-swappable client profiles
/// - Quota-free watch history sync (`POST /youtubei/v1/browse`, `browseId: "FEhistory"`)
/// - Quota-free subscription listing (`POST /youtubei/v1/browse`, `browseId: "FEsubscriptions"`)
public actor InnerTubeClient: StreamResolving {
    public static let defaultPlayerEndpoint = URL(
        string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false"
    )!
    public static let defaultBrowseEndpoint = URL(
        string: "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"
    )!
    public static let requestTimeoutInterval: TimeInterval = 20
    public static let resourceTimeoutInterval: TimeInterval = 30

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeoutInterval
        config.timeoutIntervalForResource = resourceTimeoutInterval
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private let auth: any AuthProviding
    private let profileStore: InnerTubeProfileStore
    private let session: URLSession
    private let clock: any ClockProviding
    private let playerEndpoint: URL
    private let browseEndpoint: URL
    private let parser: InnerTubeBrowseParser
    private let cpnGenerator: @Sendable () -> String

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        auth: any AuthProviding,
        profileStore: InnerTubeProfileStore = InnerTubeProfileStore(),
        session: URLSession = InnerTubeClient.defaultURLSession,
        clock: any ClockProviding = SystemClock(),
        playerEndpoint: URL = InnerTubeClient.defaultPlayerEndpoint,
        browseEndpoint: URL = InnerTubeClient.defaultBrowseEndpoint,
        parser: InnerTubeBrowseParser = InnerTubeBrowseParser(),
        cpnGenerator: (@Sendable () -> String)? = nil
    ) {
        self.auth = auth
        self.profileStore = profileStore
        self.session = session
        self.clock = clock
        self.playerEndpoint = playerEndpoint
        self.browseEndpoint = browseEndpoint
        self.parser = parser
        self.cpnGenerator = cpnGenerator ?? { Self.generateCPN() }
    }

    // MARK: - Cryptographic CPN Generator

    /// Generates a cryptographically random 16-character URL-safe Client Playback Nonce
    /// (`[A-Za-z0-9_-]{16}`) via `SecRandomCopyBytes` with `SystemRandomNumberGenerator` fallback.
    public static func generateCPN() -> String {
        // 12 random bytes (96 bits) -> exactly 16 unpadded base64url characters with zero modulo bias.
        var bytes = [UInt8](repeating: 0, count: 12)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255, using: &generator)
            }
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - StreamResolving (`POST /youtubei/v1/player`)

    public func resolveStream(videoId: String) async throws -> StreamResolution {
        guard InnerTubeBrowseParser.isValidVideoID(videoId) else {
            throw DomainError.invalidInput("Invalid YouTube videoId: '\(videoId)'.")
        }

        var accessToken = try await fetchValidatedAccessToken()
        let profiles = await profileStore.loadProfiles()

        do {
            return try await requestStream(
                videoId: videoId,
                profile: profiles.primary,
                accessToken: &accessToken
            )
        } catch let primaryAttemptError as StreamAttemptFailure {
            guard primaryAttemptError.shouldRetryWithFallback,
                  profiles.fallback != profiles.primary
            else {
                throw primaryAttemptError.domainError
            }
        }

        do {
            return try await requestStream(
                videoId: videoId,
                profile: profiles.fallback,
                accessToken: &accessToken
            )
        } catch let fallbackAttemptError as StreamAttemptFailure {
            throw fallbackAttemptError.domainError
        }
    }

    // MARK: - Quota-Free Browse (`FEhistory` & `FEsubscriptions`)

    /// Fetches cross-device YouTube watch history via quota-free InnerTube `/browse` (`FEhistory`),
    /// following `continuationCommand.token` pagination up to `maxPages`.
    public func fetchHistory(maxPages: Int = 5) async throws -> [WatchHistoryEntry] {
        guard maxPages > 0 else { return [] }

        var accessToken = try await fetchValidatedAccessToken()
        let profiles = await profileStore.loadProfiles()
        let syncedAt = clock.nowUnix

        var allEntries: [WatchHistoryEntry] = []
        var seenTokens: Set<String> = []
        var continuationToken: String?

        for pageIndex in 0..<maxPages {
            let payload: InnerTubeBrowseRequest
            if pageIndex == 0 {
                payload = InnerTubeBrowseRequest(
                    context: InnerTubeRequestContext(profile: profiles.primary),
                    browseId: "FEhistory",
                    continuation: nil
                )
            } else if let token = continuationToken {
                payload = InnerTubeBrowseRequest(
                    context: InnerTubeRequestContext(profile: profiles.primary),
                    browseId: nil,
                    continuation: token
                )
            } else {
                break
            }

            let data = try await performAuthorizedPOST(
                url: browseEndpoint,
                body: payload,
                profile: profiles.primary,
                accessToken: &accessToken,
                operation: "browse(FEhistory)"
            )

            let page = try parser.parseHistoryPage(data: data, syncedAt: syncedAt)
            allEntries.append(contentsOf: page.entries)

            if let nextToken = page.continuationToken,
               seenTokens.insert(nextToken).inserted
            {
                continuationToken = nextToken
            } else {
                break
            }
        }

        return InnerTubeBrowseParser.deduplicateHistoryEntries(allEntries)
    }

    /// Fetches subscribed YouTube channels via quota-free InnerTube `/browse` (`FEsubscriptions`),
    /// following `continuationCommand.token` pagination up to `maxPages`.
    public func fetchSubscriptions(maxPages: Int = 5) async throws -> [Channel] {
        guard maxPages > 0 else { return [] }

        var accessToken = try await fetchValidatedAccessToken()
        let profiles = await profileStore.loadProfiles()

        var allChannels: [Channel] = []
        var seenTokens: Set<String> = []
        var continuationToken: String?

        for pageIndex in 0..<maxPages {
            let payload: InnerTubeBrowseRequest
            if pageIndex == 0 {
                payload = InnerTubeBrowseRequest(
                    context: InnerTubeRequestContext(profile: profiles.primary),
                    browseId: "FEsubscriptions",
                    continuation: nil
                )
            } else if let token = continuationToken {
                payload = InnerTubeBrowseRequest(
                    context: InnerTubeRequestContext(profile: profiles.primary),
                    browseId: nil,
                    continuation: token
                )
            } else {
                break
            }

            let data = try await performAuthorizedPOST(
                url: browseEndpoint,
                body: payload,
                profile: profiles.primary,
                accessToken: &accessToken,
                operation: "browse(FEsubscriptions)"
            )

            let page = try parser.parseSubscriptionsPage(data: data)
            allChannels.append(contentsOf: page.channels)

            if let nextToken = page.continuationToken,
               seenTokens.insert(nextToken).inserted
            {
                continuationToken = nextToken
            } else {
                break
            }
        }

        return InnerTubeBrowseParser.deduplicateChannels(allChannels)
    }

    /// Fetches personalized YouTube Home ("For You") feed videos via quota-free InnerTube `/browse`
    /// (`FEwhat_to_watch`), following `continuationCommand.token` pagination up to `maxPages`.
    public func fetchHomeFeedVideos(maxPages: Int = 3) async throws -> [InnerTubeFeedVideo] {
        try await fetchFeedVideos(browseId: "FEwhat_to_watch", maxPages: maxPages)
    }

    /// Fetches chronological subscribed-channel videos via quota-free InnerTube `/browse`
    /// (`FEsubscriptions`), following `continuationCommand.token` pagination up to `maxPages`.
    public func fetchSubscriptionFeedVideos(maxPages: Int = 3) async throws -> [InnerTubeFeedVideo] {
        try await fetchFeedVideos(browseId: "FEsubscriptions", maxPages: maxPages)
    }

    private func fetchFeedVideos(browseId: String, maxPages: Int) async throws -> [InnerTubeFeedVideo] {
        guard maxPages > 0 else { return [] }

        var accessToken = try await fetchValidatedAccessToken()
        let profiles = await profileStore.loadProfiles()
        let syncedAt = clock.nowUnix

        var allVideos: [InnerTubeFeedVideo] = []
        var seenTokens: Set<String> = []
        var continuationToken: String?

        for pageIndex in 0..<maxPages {
            let payload: InnerTubeBrowseRequest
            if pageIndex == 0 {
                payload = InnerTubeBrowseRequest(
                    context: InnerTubeRequestContext(profile: profiles.primary),
                    browseId: browseId,
                    continuation: nil
                )
            } else if let token = continuationToken {
                payload = InnerTubeBrowseRequest(
                    context: InnerTubeRequestContext(profile: profiles.primary),
                    browseId: nil,
                    continuation: token
                )
            } else {
                break
            }

            let data = try await performAuthorizedPOST(
                url: browseEndpoint,
                body: payload,
                profile: profiles.primary,
                accessToken: &accessToken,
                operation: "browse(\(browseId))"
            )

            let page = try parser.parseFeedVideosPage(
                data: data,
                syncedAt: syncedAt,
                startingRank: allVideos.count
            )
            allVideos.append(contentsOf: page.videos)

            if let nextToken = page.continuationToken,
               seenTokens.insert(nextToken).inserted
            {
                continuationToken = nextToken
            } else {
                break
            }
        }

        return InnerTubeBrowseParser.deduplicateFeedVideos(allVideos)
    }

    // MARK: - Private Player & HTTP Helpers

    private func requestStream(
        videoId: String,
        profile: InnerTubeClientProfile,
        accessToken: inout String
    ) async throws -> StreamResolution {
        let payload = InnerTubePlayerRequest(
            context: InnerTubeRequestContext(profile: profile),
            videoId: videoId,
            racyCheckOk: true,
            contentCheckOk: true
        )

        let operation = "player(\(profile.profileId.rawValue))"
        var (data, statusCode) = try await performAuthorizedPOSTRaw(
            url: playerEndpoint,
            body: payload,
            profile: profile,
            accessToken: accessToken,
            operation: operation
        )
        if statusCode == 401,
           let refreshedToken = try await forceRefreshAccessTokenForRetry(rejectedToken: accessToken) {
            accessToken = refreshedToken
            (data, statusCode) = try await performAuthorizedPOSTRaw(
                url: playerEndpoint,
                body: payload,
                profile: profile,
                accessToken: accessToken,
                operation: operation
            )
        }

        switch statusCode {
        case 200...299:
            break
        case 401:
            throw StreamAttemptFailure(
                domainError: .authenticationFailed("InnerTube \(operation) returned HTTP 401 (Unauthorized)."),
                shouldRetryWithFallback: false
            )
        case 429:
            throw StreamAttemptFailure(
                domainError: .networkError("InnerTube \(operation) returned HTTP 429 (Rate Limited)."),
                shouldRetryWithFallback: false
            )
        case 400, 403, 500...599:
            throw StreamAttemptFailure(
                domainError: .networkError("InnerTube \(operation) returned HTTP \(statusCode)."),
                shouldRetryWithFallback: true
            )
        default:
            throw StreamAttemptFailure(
                domainError: .networkError("InnerTube \(operation) returned HTTP \(statusCode)."),
                shouldRetryWithFallback: false
            )
        }

        let response: InnerTubePlayerResponse
        do {
            response = try decoder.decode(InnerTubePlayerResponse.self, from: data)
        } catch {
            throw StreamAttemptFailure(
                domainError: .decodingError("Failed to decode InnerTube player response: \(error.localizedDescription)"),
                shouldRetryWithFallback: false
            )
        }

        return try buildStreamResolution(
            from: response,
            requestedVideoId: videoId,
            profile: profile
        )
    }

    private func buildStreamResolution(
        from response: InnerTubePlayerResponse,
        requestedVideoId: String,
        profile: InnerTubeClientProfile
    ) throws -> StreamResolution {
        let status = response.playabilityStatus?.status?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if status != "OK" {
            let error = Self.mapPlayabilityError(
                videoId: requestedVideoId,
                status: status ?? "UNKNOWN",
                reason: response.playabilityStatus?.combinedReason
            )
            throw StreamAttemptFailure(domainError: error, shouldRetryWithFallback: true)
        }

        guard let rawManifest = response.streamingData?.hlsManifestUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawManifest.isEmpty
        else {
            throw StreamAttemptFailure(
                domainError: .notFound(
                    "InnerTube \(profile.profileId.rawValue) response for '\(requestedVideoId)' omitted streamingData.hlsManifestUrl."
                ),
                shouldRetryWithFallback: true
            )
        }

        guard let manifestURL = URL(string: rawManifest),
              InnerTubeProfileStore.isValidHTTPSURL(manifestURL)
        else {
            throw StreamAttemptFailure(
                domainError: .decodingError(
                    "InnerTube \(profile.profileId.rawValue) returned invalid or non-HTTPS hlsManifestUrl."
                ),
                shouldRetryWithFallback: true
            )
        }

        let durationSec = max(0, response.videoDetails?.lengthSeconds?.value ?? 0)
        // Archived livestream VODs keep `isLiveContent == true` permanently while setting `isLive = false`
        // (or omitting `isLive`) and reporting a positive finite `lengthSeconds`. Treat a video as live
        // only when `isLive == true`, or when `isLive` is omitted with `isLiveContent == true && durationSec == 0`.
        let isLive: Bool = {
            if let explicitIsLive = response.videoDetails?.isLive {
                return explicitIsLive
            }
            return (response.videoDetails?.isLiveContent ?? false) && durationSec == 0
        }()
        let loudnessDb = response.playerConfig?.audioConfig?.loudnessDb?.value.flatMap {
            $0.isFinite ? $0 : nil
        }

        let playbackTrackingURL = Self.parseHTTPSURL(response.playbackTracking?.videostatsPlaybackUrl?.baseUrl)
        let watchtimeTrackingURL = Self.parseHTTPSURL(response.playbackTracking?.videostatsWatchtimeUrl?.baseUrl)
        let resolvedVideoId = response.videoDetails?.videoId.flatMap {
            InnerTubeBrowseParser.isValidVideoID($0) ? $0 : nil
        } ?? requestedVideoId

        return StreamResolution(
            videoId: resolvedVideoId,
            hlsManifestURL: manifestURL,
            durationSec: durationSec,
            loudnessDb: loudnessDb,
            playbackTrackingURL: playbackTrackingURL,
            watchtimeTrackingURL: watchtimeTrackingURL,
            cpn: cpnGenerator(),
            isLive: isLive,
            profileUsed: profile.profileId,
            resolvedAt: clock.nowUnix
        )
    }

    private func fetchValidatedAccessToken() async throws -> String {
        let token = try await auth.validAccessToken()
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DomainError.authenticationRequired
        }
        return trimmed
    }

    private func forceRefreshAccessTokenForRetry(rejectedToken: String) async throws -> String? {
        do {
            let token = try await auth.forceRefreshAccessToken(ifMatching: rejectedToken)
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != rejectedToken else {
                return nil
            }
            return trimmed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func performAuthorizedPOST<Body: Encodable & Sendable>(
        url: URL,
        body: Body,
        profile: InnerTubeClientProfile,
        accessToken: inout String,
        operation: String
    ) async throws -> Data {
        var (data, statusCode) = try await performAuthorizedPOSTRaw(
            url: url,
            body: body,
            profile: profile,
            accessToken: accessToken,
            operation: operation
        )
        if statusCode == 401,
           let refreshedToken = try await forceRefreshAccessTokenForRetry(rejectedToken: accessToken) {
            accessToken = refreshedToken
            (data, statusCode) = try await performAuthorizedPOSTRaw(
                url: url,
                body: body,
                profile: profile,
                accessToken: accessToken,
                operation: operation
            )
        }

        switch statusCode {
        case 200...299:
            return data
        case 401:
            throw DomainError.authenticationFailed("InnerTube \(operation) returned HTTP 401 (Unauthorized).")
        case 429:
            throw DomainError.networkError("InnerTube \(operation) returned HTTP 429 (Rate Limited).")
        default:
            throw DomainError.networkError("InnerTube \(operation) returned HTTP \(statusCode).")
        }
    }

    private func performAuthorizedPOSTRaw<Body: Encodable & Sendable>(
        url: URL,
        body: Body,
        profile: InnerTubeClientProfile,
        accessToken: String,
        operation: String
    ) async throws -> (data: Data, statusCode: Int) {
        let encodedBody: Data
        do {
            encodedBody = try encoder.encode(body)
        } catch {
            throw DomainError.invalidInput("Failed to encode InnerTube \(operation) body: \(error.localizedDescription)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = encodedBody
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.requestTimeoutInterval
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(profile.clientNameHeaderId, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(profile.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")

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
        } catch {
            throw DomainError.networkError("InnerTube \(operation) request failed: \(error.localizedDescription)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DomainError.networkError("InnerTube \(operation) returned a non-HTTP response.")
        }

        return (data, httpResponse.statusCode)
    }

    private static func mapPlayabilityError(
        videoId: String,
        status: String,
        reason: String?
    ) -> DomainError {
        let detail = reason.map { ": \($0)" } ?? ""
        switch status {
        case "LOGIN_REQUIRED":
            return .authenticationFailed("InnerTube playability LOGIN_REQUIRED for '\(videoId)'\(detail).")
        case "AGE_CHECK_REQUIRED", "AGE_VERIFICATION_REQUIRED", "CONTENT_CHECK_REQUIRED":
            return .notFound("Video '\(videoId)' is age-restricted or requires content check (\(status))\(detail).")
        case "UNPLAYABLE", "ERROR", "LIVE_STREAM_OFFLINE":
            return .notFound("Video '\(videoId)' is unplayable (\(status))\(detail).")
        default:
            return .notFound("Video '\(videoId)' cannot be played (\(status))\(detail).")
        }
    }

    private static func parseHTTPSURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              InnerTubeProfileStore.isValidHTTPSURL(url)
        else {
            return nil
        }
        return url
    }
}

// MARK: - Internal Request & Response DTOs

private struct StreamAttemptFailure: Error, Sendable {
    let domainError: DomainError
    let shouldRetryWithFallback: Bool
}

private struct InnerTubeRequestContext: Encodable, Sendable {
    struct Client: Encodable, Sendable {
        let clientName: String
        let clientVersion: String
        let deviceMake: String
        let deviceModel: String
        let osName: String
        let osVersion: String
        let userAgent: String
        let hl: String
        let gl: String
    }

    let client: Client

    init(profile: InnerTubeClientProfile) {
        self.client = Client(
            clientName: profile.clientName,
            clientVersion: profile.clientVersion,
            deviceMake: "Apple",
            deviceModel: profile.deviceModel,
            osName: profile.osName,
            osVersion: profile.osVersion,
            userAgent: profile.userAgent,
            hl: "en",
            gl: "US"
        )
    }
}

private struct InnerTubePlayerRequest: Encodable, Sendable {
    let context: InnerTubeRequestContext
    let videoId: String
    let racyCheckOk: Bool
    let contentCheckOk: Bool
}

private struct InnerTubeBrowseRequest: Encodable, Sendable {
    let context: InnerTubeRequestContext
    let browseId: String?
    let continuation: String?
}

private struct InnerTubePlayerResponse: Decodable, Sendable {
    struct PlayabilityStatus: Decodable, Sendable {
        let status: String?
        let reason: String?
        let messages: [String]?

        var combinedReason: String? {
            if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                return reason
            }
            let joined = (messages ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "; ")
            return joined.isEmpty ? nil : joined
        }
    }

    struct StreamingData: Decodable, Sendable {
        let hlsManifestUrl: String?
    }

    struct VideoDetails: Decodable, Sendable {
        let videoId: String?
        let lengthSeconds: InnerTubeFlexibleInt?
        let isLive: Bool?
        let isLiveContent: Bool?
    }

    struct PlayerConfig: Decodable, Sendable {
        struct AudioConfig: Decodable, Sendable {
            let loudnessDb: InnerTubeFlexibleDouble?
        }

        let audioConfig: AudioConfig?
    }

    struct PlaybackTracking: Decodable, Sendable {
        struct TrackingEndpoint: Decodable, Sendable {
            let baseUrl: String?
        }

        let videostatsPlaybackUrl: TrackingEndpoint?
        let videostatsWatchtimeUrl: TrackingEndpoint?
    }

    let playabilityStatus: PlayabilityStatus?
    let streamingData: StreamingData?
    let videoDetails: VideoDetails?
    let playerConfig: PlayerConfig?
    let playbackTracking: PlaybackTracking?
}

private struct InnerTubeFlexibleInt: Decodable, Sendable {
    let value: Int?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int.self) {
            self.value = intValue
        } else if let stringValue = try? container.decode(String.self),
                  let parsed = Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            self.value = parsed
        } else if let doubleValue = try? container.decode(Double.self),
                  doubleValue.isFinite,
                  let exactInt = Int(exactly: doubleValue.rounded(.towardZero))
        {
            self.value = exactInt
        } else {
            self.value = nil
        }
    }
}

private struct InnerTubeFlexibleDouble: Decodable, Sendable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let doubleValue = try? container.decode(Double.self), doubleValue.isFinite {
            self.value = doubleValue
        } else if let stringValue = try? container.decode(String.self),
                  let parsed = Double(stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
                  parsed.isFinite
        {
            self.value = parsed
        } else {
            self.value = nil
        }
    }
}
