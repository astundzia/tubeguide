import Foundation
import TubeGuideDomain

/// Response returned by Google's OAuth 2.0 TV & Limited-Input Device Code endpoint (`/device/code`).
public struct TVDeviceCodeResponse: Sendable, Codable, Equatable {
    public var deviceCode: String
    public var userCode: String
    public var verificationURL: URL
    public var expiresIn: Int
    public var intervalSec: Int
    public var issuedAt: Int

    public init(
        deviceCode: String,
        userCode: String,
        verificationURL: URL,
        expiresIn: Int,
        intervalSec: Int = 5,
        issuedAt: Int
    ) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURL = verificationURL
        self.expiresIn = max(1, expiresIn)
        self.intervalSec = max(1, intervalSec)
        self.issuedAt = issuedAt
    }

    /// Unix timestamp (seconds) when this device code expires.
    public var expiresAt: Int { issuedAt + expiresIn }

    /// Returns whether this device code has expired at the given Unix timestamp.
    public func isExpired(at timestamp: Int) -> Bool { timestamp >= expiresAt }

    /// Activation URL optimized for QR scanning, appending `user_code` when not already present.
    public var qrActivationURL: URL {
        let trimmedCode = userCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty,
              var components = URLComponents(url: verificationURL, resolvingAgainstBaseURL: false)
        else {
            return verificationURL
        }

        var queryItems = components.queryItems ?? []
        let hasUserCode = queryItems.contains { $0.name.caseInsensitiveCompare("user_code") == .orderedSame }
        if !hasUserCode {
            queryItems.append(URLQueryItem(name: "user_code", value: trimmedCode))
            components.queryItems = queryItems
        }
        return components.url ?? verificationURL
    }
}

/// Result of a single RFC 8628 / Google TV device-code token polling request.
public enum TVDevicePollStatus: Sendable, Equatable {
    case pending
    case slowDown(newIntervalSec: Int)
    case authorized(OAuthTokenSet)
    case accessDenied
    case expired
}

/// tvOS Google OAuth 2.0 TV & Limited-Input Device-Code authentication actor with Keychain
/// persistence and single-flight token auto-refresh.
public actor TVDeviceAuthService: AuthProviding {
    public typealias SleepHandler = @Sendable (Int) async throws -> Void
    public typealias StatusUpdateHandler = @Sendable (TVDevicePollStatus) async -> Void

    public static let tokenStorageKey = "google_oauth_tokens"
    public static let defaultDeviceCodeEndpoint = URL(string: "https://oauth2.googleapis.com/device/code")!
    public static let defaultTokenEndpoint = OAuthClientConfiguration.defaultTokenEndpoint
    public static let deviceGrantType = "urn:ietf:params:oauth:grant-type:device_code"
    public static let defaultRequestTimeoutSec: TimeInterval = 20
    public static let defaultResourceTimeoutSec: TimeInterval = 30
    public static let slowDownBackoffStepSec: Int = 5

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = defaultRequestTimeoutSec
        config.timeoutIntervalForResource = defaultResourceTimeoutSec
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: OAuthNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    public static let defaultScopes: [String] = [
        "https://www.googleapis.com/auth/youtube.readonly",
        "https://www.googleapis.com/auth/userinfo.email"
    ]

    public static let allowedGoogleOAuthHosts: Set<String> = [
        "oauth2.googleapis.com",
        "www.googleapis.com"
    ]

    public static let defaultSleep: SleepHandler = { seconds in
        guard seconds > 0 else { return }
        try await Task.sleep(for: .seconds(seconds))
    }

    private var configuration: OAuthClientConfiguration
    private let deviceCodeEndpoint: URL
    private let credentialStore: any CredentialStoring
    private let session: URLSession
    private let clock: any ClockProviding
    private let expiryLeewaySec: Int
    private let requestTimeoutSec: TimeInterval

    private var cachedTokens: OAuthTokenSet?
    private var hasLoadedFromStore: Bool = false
    private var inFlightRefreshTask: Task<OAuthTokenSet, Error>?
    private var refreshWaiters: [UUID: CheckedContinuation<OAuthTokenSet, Error>] = [:]
    private var stateGeneration: UInt64 = 0

    public init(
        configuration: OAuthClientConfiguration,
        deviceCodeEndpoint: URL = TVDeviceAuthService.defaultDeviceCodeEndpoint,
        credentialStore: any CredentialStoring = KeychainCredentialStore(),
        session: URLSession = TVDeviceAuthService.defaultURLSession,
        clock: any ClockProviding = SystemClock(),
        expiryLeewaySec: Int = 60,
        requestTimeoutSec: TimeInterval = TVDeviceAuthService.defaultRequestTimeoutSec
    ) {
        self.configuration = configuration
        self.deviceCodeEndpoint = deviceCodeEndpoint
        self.credentialStore = credentialStore
        self.session = session
        self.clock = clock
        self.expiryLeewaySec = expiryLeewaySec
        self.requestTimeoutSec = requestTimeoutSec
    }

    // MARK: - Configuration & Session State

    public func currentConfiguration() -> OAuthClientConfiguration { configuration }
    public func updateConfiguration(_ configuration: OAuthClientConfiguration) { self.configuration = configuration }

    public func hasConfiguredClientID() -> Bool {
        !configuration.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Persists the OAuth client configuration to `OAuthClientConfigurationStore` and activates it immediately.
    public func saveAndApplyConfiguration(
        _ configuration: OAuthClientConfiguration,
        configurationStore: OAuthClientConfigurationStore
    ) throws {
        try configurationStore.saveConfiguration(configuration)
        self.configuration = configurationStore.resolveConfiguration().configuration
    }

    public func currentTokens() async throws -> OAuthTokenSet? { try loadTokensIfNeeded() }
    public func isSignedIn() async -> Bool { (try? loadTokensIfNeeded()) != nil }

    public func saveManualTokens(_ tokens: OAuthTokenSet) async throws {
        stateGeneration &+= 1
        inFlightRefreshTask?.cancel()
        inFlightRefreshTask = nil
        do {
            try persistTokens(tokens)
            resumeAllRefreshWaiters(with: .success(tokens))
        } catch {
            resumeAllRefreshWaiters(with: .failure(error))
            throw error
        }
    }

    public func signOut() async throws {
        stateGeneration &+= 1
        inFlightRefreshTask?.cancel()
        inFlightRefreshTask = nil
        resumeAllRefreshWaiters(with: .failure(DomainError.authenticationRequired))
        cachedTokens = nil
        hasLoadedFromStore = true
        try credentialStore.deleteData(forKey: Self.tokenStorageKey)
    }

    // MARK: - OAuth 2.0 Device-Code Flow

    /// Requests a new user activation code and verification payload from Google's `/device/code` endpoint.
    public func requestDeviceCode(scopes: [String]? = nil) async throws -> TVDeviceCodeResponse {
        let config = configuration
        let clientId = config.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientId.isEmpty else {
            throw DomainError.invalidInput("OAuth clientId must not be empty.")
        }
        try Self.validateDeviceEndpoint(deviceCodeEndpoint, label: "OAuth device code endpoint")

        let resolvedScopes = Self.resolveScopes(explicit: scopes, configuration: config)
        let parameters: [(String, String)] = [
            ("client_id", clientId),
            ("scope", resolvedScopes.joined(separator: " "))
        ]

        let (data, httpResponse) = try await Self.postFormRequest(
            parameters: parameters,
            endpoint: deviceCodeEndpoint,
            session: session,
            timeoutSec: requestTimeoutSec,
            failureContext: "Device code request"
        )

        guard (200..<300).contains(httpResponse.statusCode) else {
            let detail = Self.parseErrorDetail(from: data)
            throw DomainError.authenticationFailed(
                "Device code request failed (HTTP \(httpResponse.statusCode)): \(detail)"
            )
        }

        return try Self.decodeDeviceCodeResponse(from: data, issuedAt: clock.nowUnix)
    }

    /// Executes a single device-code token poll against Google's `/token` endpoint.
    /// Persists the returned `OAuthTokenSet` into `credentialStore` immediately on authorization.
    public func pollForAuthorizationOnce(
        deviceCode: String,
        currentIntervalSec: Int = 5
    ) async throws -> TVDevicePollStatus {
        let config = configuration
        let clientId = config.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientId.isEmpty else {
            throw DomainError.invalidInput("OAuth clientId must not be empty.")
        }
        let trimmedDeviceCode = deviceCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDeviceCode.isEmpty else {
            throw DomainError.invalidInput("Device code must not be empty.")
        }
        try Self.validateDeviceEndpoint(config.tokenEndpoint, label: "OAuth token endpoint")

        let generationBeforeAwait = stateGeneration
        var parameters: [(String, String)] = [
            ("client_id", clientId),
            ("device_code", trimmedDeviceCode),
            ("grant_type", Self.deviceGrantType)
        ]
        if let clientSecret = config.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
           !clientSecret.isEmpty {
            parameters.append(("client_secret", clientSecret))
        }

        let (data, httpResponse) = try await Self.postFormRequest(
            parameters: parameters,
            endpoint: config.tokenEndpoint,
            session: session,
            timeoutSec: requestTimeoutSec,
            failureContext: "Device token poll"
        )

        if (200..<300).contains(httpResponse.statusCode) {
            try Task.checkCancellation()
            guard stateGeneration == generationBeforeAwait else {
                throw DomainError.authenticationRequired
            }
            let response = try Self.decodeTokenResponse(from: data, failureContext: "Device token poll")
            let defaultScope = Self.resolveScopes(explicit: nil, configuration: config).joined(separator: " ")
            let tokenSet = OAuthTokenSet(
                accessToken: response.accessToken,
                refreshToken: response.refreshToken,
                expiresAt: clock.nowUnix + Self.clampedTokenExpiresIn(response.expiresIn),
                tokenType: response.tokenType ?? "Bearer",
                scope: response.scope ?? defaultScope,
                accountEmail: Self.extractEmail(fromIDToken: response.idToken)
            )
            stateGeneration &+= 1
            inFlightRefreshTask?.cancel()
            inFlightRefreshTask = nil
            do {
                try persistTokens(tokenSet)
                resumeAllRefreshWaiters(with: .success(tokenSet))
            } catch {
                resumeAllRefreshWaiters(with: .failure(error))
                throw error
            }
            return .authorized(tokenSet)
        }

        if let pollStatus = Self.mapDevicePollError(from: data, currentIntervalSec: currentIntervalSec) {
            return pollStatus
        }

        let detail = Self.parseErrorDetail(from: data)
        throw DomainError.authenticationFailed(
            "Device token poll failed (HTTP \(httpResponse.statusCode)): \(detail)"
        )
    }

    /// Polls Google's `/token` endpoint until the user approves or denies access, the device code
    /// expires at `response.expiresAt`, or the enclosing Swift `Task` is cancelled.
    public func pollUntilAuthorized(
        response: TVDeviceCodeResponse,
        sleep: SleepHandler = TVDeviceAuthService.defaultSleep,
        onStatusUpdate: StatusUpdateHandler? = nil
    ) async throws -> OAuthTokenSet {
        var currentIntervalSec = max(1, response.intervalSec)

        while true {
            try Task.checkCancellation()

            if clock.nowUnix >= response.expiresAt {
                await onStatusUpdate?(.expired)
                throw DomainError.authenticationFailed("Device authorization code expired before approval.")
            }

            let status = try await pollForAuthorizationOnce(
                deviceCode: response.deviceCode,
                currentIntervalSec: currentIntervalSec
            )
            try Task.checkCancellation()

            switch status {
            case .authorized(let tokens):
                await onStatusUpdate?(.authorized(tokens))
                return tokens
            case .accessDenied:
                await onStatusUpdate?(.accessDenied)
                throw DomainError.authenticationFailed("Google device authorization was denied by the user.")
            case .expired:
                await onStatusUpdate?(.expired)
                throw DomainError.authenticationFailed("Device authorization code expired before approval.")
            case .pending:
                await onStatusUpdate?(.pending)
            case .slowDown(let newIntervalSec):
                currentIntervalSec = max(currentIntervalSec + Self.slowDownBackoffStepSec, newIntervalSec)
                await onStatusUpdate?(.slowDown(newIntervalSec: currentIntervalSec))
            }

            let remainingSec = response.expiresAt - clock.nowUnix
            if remainingSec <= 0 {
                await onStatusUpdate?(.expired)
                throw DomainError.authenticationFailed("Device authorization code expired before approval.")
            }

            try await sleep(min(currentIntervalSec, remainingSec))
            try Task.checkCancellation()
        }
    }

    // MARK: - Token Access & Single-Flight Refresh

    /// Returns a valid access token, automatically refreshing with single-flight coalescing if expired.
    public func validAccessToken() async throws -> String {
        guard let tokens = try loadTokensIfNeeded() else {
            throw DomainError.authenticationRequired
        }
        if !tokens.isExpired(at: clock.nowUnix, leewaySec: expiryLeewaySec) {
            return tokens.accessToken
        }
        return try await refreshTokensSingleFlight(existingTokens: tokens).accessToken
    }

    /// Forces a single-flight OAuth token refresh using the stored `refresh_token`, even if the
    /// cached access token has not reached its local expiration timestamp (e.g., after an HTTP 401).
    public func forceRefreshAccessToken() async throws -> String {
        try await forceRefreshAccessToken(ifMatching: nil)
    }

    /// Forces a single-flight OAuth token refresh only if the current stored token still matches
    /// `failedAccessToken` (or if `failedAccessToken` is nil), avoiding post-401 refresh cascades
    /// when another concurrent caller already refreshed the token.
    public func forceRefreshAccessToken(ifMatching failedAccessToken: String?) async throws -> String {
        guard let tokens = try loadTokensIfNeeded() else {
            throw DomainError.authenticationRequired
        }
        if let failedAccessToken,
           !failedAccessToken.isEmpty,
           tokens.accessToken != failedAccessToken,
           !tokens.isExpired(at: clock.nowUnix, leewaySec: expiryLeewaySec) {
            return tokens.accessToken
        }
        return try await refreshTokensSingleFlight(existingTokens: tokens).accessToken
    }

    // MARK: - Private Refresh & Persistence Helpers

    private func refreshTokensSingleFlight(existingTokens: OAuthTokenSet) async throws -> OAuthTokenSet {
        if inFlightRefreshTask != nil {
            return try await awaitInFlightRefresh()
        }
        guard let refreshToken = existingTokens.refreshToken, !refreshToken.isEmpty else {
            throw DomainError.authenticationRequired
        }

        let generation = stateGeneration
        let config = configuration
        let session = self.session
        let clock = self.clock
        let timeoutSec = self.requestTimeoutSec

        let refreshTask = Task<OAuthTokenSet, Error> {
            do {
                let refreshed = try await Self.performTokenRefresh(
                    refreshToken: refreshToken,
                    existingTokens: existingTokens,
                    configuration: config,
                    session: session,
                    clock: clock,
                    timeoutSec: timeoutSec
                )
                return try self.commitRefreshedTokens(refreshed, generation: generation)
            } catch {
                self.failInFlightRefreshIfMatching(error: error, generation: generation)
                throw error
            }
        }

        inFlightRefreshTask = refreshTask
        return try await awaitInFlightRefresh()
    }

    private func awaitInFlightRefresh() async throws -> OAuthTokenSet {
        let waiterId = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if inFlightRefreshTask == nil {
                    if let tokens = cachedTokens,
                       !tokens.isExpired(at: clock.nowUnix, leewaySec: expiryLeewaySec) {
                        continuation.resume(returning: tokens)
                    } else {
                        continuation.resume(throwing: DomainError.authenticationRequired)
                    }
                    return
                }
                refreshWaiters[waiterId] = continuation
            }
        } onCancel: {
            Task { await self.cancelRefreshWaiter(id: waiterId) }
        }
    }

    private func cancelRefreshWaiter(id: UUID) {
        if let continuation = refreshWaiters.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func resumeAllRefreshWaiters(with result: Result<OAuthTokenSet, Error>) {
        let waiters = Array(refreshWaiters.values)
        refreshWaiters.removeAll()
        for continuation in waiters {
            continuation.resume(with: result)
        }
    }

    private func loadTokensIfNeeded() throws -> OAuthTokenSet? {
        if hasLoadedFromStore { return cachedTokens }
        guard let data = try credentialStore.loadData(forKey: Self.tokenStorageKey) else {
            cachedTokens = nil
            hasLoadedFromStore = true
            return nil
        }
        do {
            let decoded = try JSONDecoder().decode(OAuthTokenSet.self, from: data)
            cachedTokens = decoded
            hasLoadedFromStore = true
            return decoded
        } catch {
            throw DomainError.decodingError("Failed to decode stored OAuth tokens: \(error.localizedDescription)")
        }
    }

    private func persistTokens(_ tokens: OAuthTokenSet) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(tokens)
        } catch {
            throw DomainError.decodingError("Failed to encode OAuth tokens: \(error.localizedDescription)")
        }
        try credentialStore.saveData(data, forKey: Self.tokenStorageKey)
        cachedTokens = tokens
        hasLoadedFromStore = true
    }

    private func commitRefreshedTokens(_ refreshed: OAuthTokenSet, generation: UInt64) throws -> OAuthTokenSet {
        guard stateGeneration == generation else { throw DomainError.authenticationRequired }
        inFlightRefreshTask = nil
        do {
            try persistTokens(refreshed)
        } catch {
            resumeAllRefreshWaiters(with: .failure(error))
            throw error
        }
        resumeAllRefreshWaiters(with: .success(refreshed))
        return refreshed
    }

    private func failInFlightRefreshIfMatching(error: Error, generation: UInt64) {
        if stateGeneration == generation {
            inFlightRefreshTask = nil
            resumeAllRefreshWaiters(with: .failure(error))
        }
    }
}

// MARK: - HTTP Wire Protocol, Validation & Parsing Helpers

extension TVDeviceAuthService {
    private struct DeviceCodeWireResponse: Decodable {
        let deviceCode: String
        let userCode: String
        let verificationURL: String?
        let verificationURI: String?
        let expiresIn: Int
        let interval: Int?

        var resolvedVerificationURLString: String? {
            let primary = verificationURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let primary, !primary.isEmpty { return primary }
            let fallback = verificationURI?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (fallback?.isEmpty == false) ? fallback : nil
        }

        enum CodingKeys: String, CodingKey {
            case deviceCode = "device_code"
            case userCode = "user_code"
            case verificationURL = "verification_url"
            case verificationURI = "verification_uri"
            case expiresIn = "expires_in"
            case interval
        }
    }

    private struct TokenEndpointResponse: Decodable {
        let accessToken: String
        let expiresIn: Int?
        let refreshToken: String?
        let scope: String?
        let tokenType: String?
        let idToken: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
            case scope
            case tokenType = "token_type"
            case idToken = "id_token"
        }
    }

    private struct OAuthErrorResponse: Decodable {
        let error: String?
        let errorDescription: String?
        let interval: Int?

        enum CodingKeys: String, CodingKey {
            case error
            case errorDescription = "error_description"
            case interval
        }
    }

    private static let formURLEncodedAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    /// Validates an OAuth device or token endpoint against HTTPS, strict Google OAuth hosts,
    /// exact allowed OAuth paths (`/device/code`, `/token`, `/oauth2/v4/token`), and no query/fragment.
    @discardableResult
    public static func validateDeviceEndpoint(_ url: URL, label: String = "OAuth endpoint") throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw DomainError.invalidInput("\(label) is not a valid URL.")
        }
        guard components.scheme?.lowercased() == "https" else {
            throw DomainError.invalidInput("\(label) must use the https:// scheme.")
        }
        guard components.user == nil, components.password == nil else {
            throw DomainError.invalidInput("\(label) must not contain embedded user credentials.")
        }
        if let port = components.port, port != 443 {
            throw DomainError.invalidInput("\(label) must not specify a non-standard HTTPS port.")
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw DomainError.invalidInput("\(label) must specify a valid host.")
        }
        guard allowedGoogleOAuthHosts.contains(host) else {
            throw DomainError.invalidInput("\(label) host '\(host)' is not an allowed Google OAuth host.")
        }
        guard components.query == nil, components.percentEncodedQuery == nil else {
            throw DomainError.invalidInput("\(label) must not contain query parameters.")
        }
        guard components.fragment == nil, components.percentEncodedFragment == nil else {
            throw DomainError.invalidInput("\(label) must not contain a URL fragment.")
        }
        let allowedPaths = OAuthClientConfigurationStore.allowedTokenPaths
            .union(OAuthClientConfigurationStore.allowedDeviceCodePaths)
        let rawPath = components.percentEncodedPath
        guard !rawPath.isEmpty,
              rawPath.hasPrefix("/"),
              !rawPath.split(separator: "/").contains(".."),
              allowedPaths.contains(rawPath) else {
            throw DomainError.invalidInput(
                "\(label) path '\(rawPath)' is not an allowed Google OAuth endpoint path."
            )
        }
        return url
    }

    private static func decodeDeviceCodeResponse(from data: Data, issuedAt: Int) throws -> TVDeviceCodeResponse {
        let wire: DeviceCodeWireResponse
        do {
            wire = try JSONDecoder().decode(DeviceCodeWireResponse.self, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode device code response: \(error.localizedDescription)")
        }

        let trimmedDeviceCode = wire.deviceCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUserCode = wire.userCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDeviceCode.isEmpty, !trimmedUserCode.isEmpty else {
            throw DomainError.decodingError("Device code response contained empty device_code or user_code.")
        }
        guard let rawVerification = wire.resolvedVerificationURLString,
              let verificationURL = URL(string: rawVerification),
              let components = URLComponents(url: verificationURL, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty
        else {
            throw DomainError.decodingError("Device code response contained an invalid HTTPS verification_url.")
        }
        guard wire.expiresIn > 0 else {
            throw DomainError.decodingError("Device code response contained non-positive expires_in.")
        }

        return TVDeviceCodeResponse(
            deviceCode: trimmedDeviceCode,
            userCode: trimmedUserCode,
            verificationURL: verificationURL,
            expiresIn: wire.expiresIn,
            intervalSec: max(1, wire.interval ?? 5),
            issuedAt: issuedAt
        )
    }

    private static func mapDevicePollError(from data: Data, currentIntervalSec: Int) -> TVDevicePollStatus? {
        guard let oauthError = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data),
              let code = oauthError.error?.lowercased()
        else {
            return nil
        }
        switch code {
        case "authorization_pending":
            return .pending
        case "slow_down":
            let minNextInterval = max(1, currentIntervalSec) + slowDownBackoffStepSec
            return .slowDown(newIntervalSec: max(minNextInterval, oauthError.interval ?? minNextInterval))
        case "access_denied":
            return .accessDenied
        case "expired_token":
            return .expired
        default:
            return nil
        }
    }

    private static func resolveScopes(explicit: [String]?, configuration: OAuthClientConfiguration) -> [String] {
        if let explicit {
            let cleaned = explicit.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !cleaned.isEmpty { return cleaned }
        }
        let configured = configuration.scopes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if configured.isEmpty || configured == OAuthClientConfiguration.defaultScopes {
            return defaultScopes
        }
        return configured
    }

    private static func performTokenRefresh(
        refreshToken: String,
        existingTokens: OAuthTokenSet,
        configuration: OAuthClientConfiguration,
        session: URLSession,
        clock: any ClockProviding,
        timeoutSec: TimeInterval
    ) async throws -> OAuthTokenSet {
        let clientId = configuration.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientId.isEmpty else {
            throw DomainError.invalidInput("OAuth clientId must not be empty.")
        }
        try validateDeviceEndpoint(configuration.tokenEndpoint, label: "OAuth token endpoint")

        var parameters: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientId)
        ]
        if let clientSecret = configuration.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
           !clientSecret.isEmpty {
            parameters.append(("client_secret", clientSecret))
        }

        let (data, httpResponse) = try await postFormRequest(
            parameters: parameters,
            endpoint: configuration.tokenEndpoint,
            session: session,
            timeoutSec: timeoutSec,
            failureContext: "Token refresh"
        )
        guard (200..<300).contains(httpResponse.statusCode) else {
            let detail = parseErrorDetail(from: data)
            throw DomainError.authenticationFailed("Token refresh failed (HTTP \(httpResponse.statusCode)): \(detail)")
        }

        let response = try decodeTokenResponse(from: data, failureContext: "Token refresh")
        let preservedRefresh = (response.refreshToken?.isEmpty == false)
            ? response.refreshToken
            : existingTokens.refreshToken

        return OAuthTokenSet(
            accessToken: response.accessToken,
            refreshToken: preservedRefresh,
            expiresAt: clock.nowUnix + clampedTokenExpiresIn(response.expiresIn),
            tokenType: response.tokenType ?? existingTokens.tokenType,
            scope: response.scope ?? existingTokens.scope,
            accountEmail: extractEmail(fromIDToken: response.idToken) ?? existingTokens.accountEmail
        )
    }

    private static func clampedTokenExpiresIn(_ raw: Int?) -> Int {
        min(31_536_000, max(60, raw ?? 3600))
    }

    private static func postFormRequest(
        parameters: [(String, String)],
        endpoint: URL,
        session: URLSession,
        timeoutSec: TimeInterval,
        failureContext: String
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutSec
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(encodeFormParameters(parameters).utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: OAuthNoRedirectDelegate.shared)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw DomainError.networkError("\(failureContext) network error: \(error.localizedDescription)")
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DomainError.networkError("\(failureContext) received non-HTTP response.")
        }
        return (data, httpResponse)
    }

    private static func decodeTokenResponse(from data: Data, failureContext: String) throws -> TokenEndpointResponse {
        do {
            let decoded = try JSONDecoder().decode(TokenEndpointResponse.self, from: data)
            guard !decoded.accessToken.isEmpty else {
                throw DomainError.decodingError("\(failureContext) response contained an empty access_token.")
            }
            return decoded
        } catch let domainError as DomainError {
            throw domainError
        } catch {
            throw DomainError.decodingError(
                "Failed to decode \(failureContext.lowercased()) response: \(error.localizedDescription)"
            )
        }
    }

    private static func encodeFormParameters(_ parameters: [(String, String)]) -> String {
        parameters.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: formURLEncodedAllowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: formURLEncodedAllowed) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
    }

    private static func parseErrorDetail(from data: Data) -> String {
        if let oauthError = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data) {
            if let code = oauthError.error, let description = oauthError.errorDescription, !description.isEmpty {
                return "\(code) (\(description))"
            }
            if let code = oauthError.error, !code.isEmpty { return code }
            if let description = oauthError.errorDescription, !description.isEmpty { return description }
        }
        if let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawText.isEmpty {
            return rawText
        }
        return "Unknown OAuth error"
    }

    private static func extractEmail(fromIDToken idToken: String?) -> String? {
        guard let idToken else { return nil }
        let segments = idToken.split(separator: ".")
        guard segments.count >= 2 else { return nil }

        var payload = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 { payload.append(String(repeating: "=", count: 4 - remainder)) }

        guard let payloadData = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let email = json["email"] as? String,
              !email.isEmpty
        else {
            return nil
        }
        return email
    }
}
