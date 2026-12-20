import Foundation
import TubeGuideDomain

/// macOS Google OAuth 2.0 + PKCE authentication actor with Keychain persistence and single-flight token refresh.
public actor MacAuthService: AuthProviding {
    public static let tokenStorageKey = "google_oauth_tokens"
    public static let defaultRequestTimeoutSec: TimeInterval = 20
    public static let defaultResourceTimeoutSec: TimeInterval = 30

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

    private var configuration: OAuthClientConfiguration
    private let credentialStore: any CredentialStoring
    private let session: URLSession
    private let clock: any ClockProviding
    private let expiryLeewaySec: Int

    private var cachedTokens: OAuthTokenSet?
    private var hasLoadedFromStore: Bool = false
    private var inFlightRefreshTask: Task<OAuthTokenSet, Error>?
    private var refreshWaiters: [UUID: CheckedContinuation<OAuthTokenSet, Error>] = [:]
    private var stateGeneration: UInt64 = 0

    public init(
        configuration: OAuthClientConfiguration,
        credentialStore: any CredentialStoring = KeychainCredentialStore(),
        session: URLSession = MacAuthService.defaultURLSession,
        clock: any ClockProviding = SystemClock(),
        expiryLeewaySec: Int = 60
    ) {
        self.configuration = configuration
        self.credentialStore = credentialStore
        self.session = session
        self.clock = clock
        self.expiryLeewaySec = expiryLeewaySec
    }

    // MARK: - Configuration & State Inspection

    public func currentConfiguration() -> OAuthClientConfiguration {
        configuration
    }

    public func updateConfiguration(_ configuration: OAuthClientConfiguration) {
        self.configuration = configuration
    }

    public func hasConfiguredClientID() -> Bool {
        !configuration.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Persists the OAuth client configuration to `OAuthClientConfigurationStore` and activates it immediately.
    public func saveAndApplyConfiguration(
        _ configuration: OAuthClientConfiguration,
        configurationStore: OAuthClientConfigurationStore
    ) throws {
        try configurationStore.saveConfiguration(configuration)
        let resolved = configurationStore.resolveConfiguration().configuration
        self.configuration = resolved
    }

    public func currentTokens() async throws -> OAuthTokenSet? {
        try loadTokensIfNeeded()
    }

    public func isSignedIn() async -> Bool {
        (try? loadTokensIfNeeded()) != nil
    }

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

    // MARK: - OAuth 2.0 PKCE Flows

    /// Runs the full Desktop App loopback PKCE sign-in flow: starts `LoopbackOAuthServer`,
    /// invokes `openAuthorizationURL` with the Google OAuth URL, awaits the loopback callback,
    /// and exchanges the authorization code for persisted tokens.
    public func authenticateWithLoopback(
        timeoutSec: TimeInterval = 60,
        openAuthorizationURL: @Sendable (URL) async throws -> Void
    ) async throws -> OAuthTokenSet {
        let snapshotConfig = configuration
        guard !snapshotConfig.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainError.invalidInput("OAuth clientId must not be empty.")
        }
        try OAuthClientConfigurationStore.validateAuthorizationEndpoint(snapshotConfig.authorizationEndpoint)
        if !Self.isAllowedMockTestTokenEndpoint(snapshotConfig.tokenEndpoint, session: session) {
            try OAuthClientConfigurationStore.validateTokenEndpoint(snapshotConfig.tokenEndpoint)
        }

        let server = try LoopbackOAuthServer()
        defer { server.close() }

        let pkce = PKCEGenerator.generate()
        let authURL = snapshotConfig.buildAuthorizationURL(
            redirectURI: server.redirectURI,
            pkce: pkce
        )

        try await openAuthorizationURL(authURL)

        let authorizationCode = try await server.awaitCallback(
            expectedState: pkce.state,
            timeoutSec: timeoutSec
        )

        return try await exchangeAuthorizationCode(
            code: authorizationCode,
            codeVerifier: pkce.codeVerifier,
            redirectURI: server.redirectURI,
            using: snapshotConfig
        )
    }

    /// Exchanges an authorization code and PKCE `code_verifier` at the OAuth token endpoint and persists the result.
    public func exchangeAuthorizationCode(
        code: String,
        codeVerifier: String,
        redirectURI: String
    ) async throws -> OAuthTokenSet {
        try await exchangeAuthorizationCode(
            code: code,
            codeVerifier: codeVerifier,
            redirectURI: redirectURI,
            using: configuration
        )
    }

    private func exchangeAuthorizationCode(
        code: String,
        codeVerifier: String,
        redirectURI: String,
        using config: OAuthClientConfiguration
    ) async throws -> OAuthTokenSet {
        guard !config.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainError.invalidInput("OAuth clientId must not be empty.")
        }
        guard !code.isEmpty else {
            throw DomainError.invalidInput("Authorization code must not be empty.")
        }
        guard !codeVerifier.isEmpty else {
            throw DomainError.invalidInput("PKCE code verifier must not be empty.")
        }
        guard !redirectURI.isEmpty else {
            throw DomainError.invalidInput("Redirect URI must not be empty.")
        }

        let generationBeforeAwait = stateGeneration
        var parameters: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("redirect_uri", redirectURI),
            ("client_id", config.clientId)
        ]
        if let clientSecret = config.clientSecret, !clientSecret.isEmpty {
            parameters.append(("client_secret", clientSecret))
        }

        let response = try await Self.postTokenRequest(
            parameters: parameters,
            endpoint: config.tokenEndpoint,
            session: session,
            failureContext: "Token exchange"
        )

        try Task.checkCancellation()
        guard stateGeneration == generationBeforeAwait else {
            throw DomainError.authenticationRequired
        }

        let tokenSet = OAuthTokenSet(
            accessToken: response.accessToken,
            refreshToken: response.refreshToken,
            expiresAt: clock.nowUnix + Self.clampedExpiresIn(response.expiresIn),
            tokenType: response.tokenType ?? "Bearer",
            scope: response.scope ?? config.scopes.joined(separator: " "),
            accountEmail: Self.extractEmail(fromIDToken: response.idToken)
        )

        stateGeneration &+= 1
        inFlightRefreshTask?.cancel()
        inFlightRefreshTask = nil
        resumeAllRefreshWaiters(with: .success(tokenSet))
        try persistTokens(tokenSet)
        return tokenSet
    }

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
    /// `failedAccessToken` (or if `failedAccessToken` is nil), guarded by `stateGeneration` so
    /// concurrent sign-outs or account switches are never resurrected into Keychain.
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

        let refreshTask = Task<OAuthTokenSet, Error> {
            do {
                let refreshed = try await Self.performTokenRefresh(
                    refreshToken: refreshToken,
                    existingTokens: existingTokens,
                    configuration: config,
                    session: session,
                    clock: clock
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

    // MARK: - Persistence Helpers

    private func loadTokensIfNeeded() throws -> OAuthTokenSet? {
        if hasLoadedFromStore {
            return cachedTokens
        }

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
            throw DomainError.decodingError(
                "Failed to decode stored OAuth tokens: \(error.localizedDescription)"
            )
        }
    }

    private func persistTokens(_ tokens: OAuthTokenSet) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(tokens)
        } catch {
            throw DomainError.decodingError(
                "Failed to encode OAuth tokens: \(error.localizedDescription)"
            )
        }

        try credentialStore.saveData(data, forKey: Self.tokenStorageKey)
        cachedTokens = tokens
        hasLoadedFromStore = true
    }

    private func commitRefreshedTokens(
        _ refreshed: OAuthTokenSet,
        generation: UInt64
    ) throws -> OAuthTokenSet {
        guard stateGeneration == generation else {
            throw DomainError.authenticationRequired
        }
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

    // MARK: - HTTP Token Endpoint Helpers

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

        enum CodingKeys: String, CodingKey {
            case error
            case errorDescription = "error_description"
        }
    }

    private static let formURLEncodedAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    private static func performTokenRefresh(
        refreshToken: String,
        existingTokens: OAuthTokenSet,
        configuration: OAuthClientConfiguration,
        session: URLSession,
        clock: any ClockProviding
    ) async throws -> OAuthTokenSet {
        guard !configuration.clientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainError.invalidInput("OAuth clientId must not be empty.")
        }

        var parameters: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", configuration.clientId)
        ]
        if let clientSecret = configuration.clientSecret, !clientSecret.isEmpty {
            parameters.append(("client_secret", clientSecret))
        }

        let response = try await postTokenRequest(
            parameters: parameters,
            endpoint: configuration.tokenEndpoint,
            session: session,
            failureContext: "Token refresh"
        )

        let preservedRefreshToken: String? = {
            if let rotated = response.refreshToken, !rotated.isEmpty {
                return rotated
            }
            return existingTokens.refreshToken
        }()

        return OAuthTokenSet(
            accessToken: response.accessToken,
            refreshToken: preservedRefreshToken,
            expiresAt: clock.nowUnix + clampedExpiresIn(response.expiresIn),
            tokenType: response.tokenType ?? existingTokens.tokenType,
            scope: response.scope ?? existingTokens.scope,
            accountEmail: extractEmail(fromIDToken: response.idToken) ?? existingTokens.accountEmail
        )
    }

    private static func clampedExpiresIn(_ raw: Int?) -> Int {
        min(31_536_000, max(60, raw ?? 3600))
    }

    private static func isAllowedMockTestTokenEndpoint(_ endpoint: URL, session: URLSession) -> Bool {
        guard let headers = session.configuration.httpAdditionalHeaders,
              headers["X-TubeGuide-Mock-Session"] != nil,
              let protocolClasses = session.configuration.protocolClasses,
              protocolClasses.count == 1,
              String(describing: protocolClasses[0]).contains("MockURLProtocol"),
              let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              let host = components.host?.lowercased(),
              host.hasSuffix(".test"),
              !components.path.isEmpty,
              components.path.hasPrefix("/")
        else {
            return false
        }
        return true
    }

    private static func postTokenRequest(
        parameters: [(String, String)],
        endpoint: URL,
        session: URLSession,
        failureContext: String
    ) async throws -> TokenEndpointResponse {
        if !isAllowedMockTestTokenEndpoint(endpoint, session: session) {
            try OAuthClientConfigurationStore.validateTokenEndpoint(endpoint)
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = defaultRequestTimeoutSec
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
            throw DomainError.networkError(
                "\(failureContext) network error: \(error.localizedDescription)"
            )
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DomainError.networkError("\(failureContext) received non-HTTP response.")
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let detail = parseErrorDetail(from: data)
            throw DomainError.authenticationFailed(
                "\(failureContext) failed (HTTP \(httpResponse.statusCode)): \(detail)"
            )
        }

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
        parameters
            .map { key, value in
                let encodedKey = key.addingPercentEncoding(withAllowedCharacters: formURLEncodedAllowed) ?? key
                let encodedValue = value.addingPercentEncoding(withAllowedCharacters: formURLEncodedAllowed) ?? value
                return "\(encodedKey)=\(encodedValue)"
            }
            .joined(separator: "&")
    }

    private static func parseErrorDetail(from data: Data) -> String {
        if let oauthError = try? JSONDecoder().decode(OAuthErrorResponse.self, from: data) {
            if let code = oauthError.error, let description = oauthError.errorDescription, !description.isEmpty {
                return "\(code) (\(description))"
            }
            if let code = oauthError.error, !code.isEmpty {
                return code
            }
            if let description = oauthError.errorDescription, !description.isEmpty {
                return description
            }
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
        if remainder > 0 {
            payload.append(String(repeating: "=", count: 4 - remainder))
        }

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
