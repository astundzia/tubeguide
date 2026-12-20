import Foundation
import Testing
import TubeGuideAuth
import TubeGuideDomain
import TubeGuideTestSupport

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    @discardableResult
    func increment() -> Int {
        lock.lock()
        _value += 1
        let next = _value
        lock.unlock()
        return next
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ initial: T) {
        self._value = initial
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }
}

private func readRequestBody(from request: URLRequest) -> Data {
    if let body = request.httpBody {
        return body
    }
    guard let stream = request.httpBodyStream else {
        return Data()
    }
    stream.open()
    defer { stream.close() }

    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count > 0 {
            data.append(buffer, count: count)
        } else {
            break
        }
    }
    return data
}

private func parseFormBody(from request: URLRequest) -> [String: String] {
    let bodyString = String(data: readRequestBody(from: request), encoding: .utf8) ?? ""
    var result: [String: String] = [:]
    for pair in bodyString.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1)
        guard let rawKey = parts.first else { continue }
        let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
        let rawVal = parts.count > 1 ? String(parts[1]) : ""
        let val = rawVal.removingPercentEncoding ?? rawVal
        result[key] = val
    }
    return result
}

private func makeHTTPResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
}

@Suite("MacAuthService")
struct MacAuthServiceTests {
    @Test("Exchanges authorization code and persists tokens under google_oauth_tokens")
    func codeExchangeAndPersistenceRoundTrip() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let config = OAuthClientConfiguration(
            clientId: "desktop-client.apps.googleusercontent.com",
            clientSecret: "desktop-optional-secret"
        )
        let capturedParams = LockedBox<[String: String]>([:])

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "POST")
            #expect(url == OAuthClientConfiguration.defaultTokenEndpoint)
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")

            capturedParams.value = parseFormBody(from: request)

            let payload = """
            {
              "access_token": "ya29.initial-access-token",
              "refresh_token": "1//initial-refresh-token",
              "expires_in": 3600,
              "token_type": "Bearer",
              "scope": "https://www.googleapis.com/auth/youtube.readonly"
            }
            """
            return (makeHTTPResponse(url: url, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = MacAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        let specialCode = "4/0AfJohXn+CodeWithSpecials=="
        let verifier = PKCEGenerator.generateCodeVerifier()
        let redirectURI = "http://127.0.0.1:49200/oauth2callback"

        let exchanged = try await service.exchangeAuthorizationCode(
            code: specialCode,
            codeVerifier: verifier,
            redirectURI: redirectURI
        )

        #expect(exchanged.accessToken == "ya29.initial-access-token")
        #expect(exchanged.refreshToken == "1//initial-refresh-token")
        #expect(exchanged.expiresAt == 1_765_903_600)
        #expect(exchanged.tokenType == "Bearer")
        #expect(exchanged.scope == "https://www.googleapis.com/auth/youtube.readonly")

        let sent = capturedParams.value
        #expect(sent["grant_type"] == "authorization_code")
        #expect(sent["code"] == specialCode)
        #expect(sent["code_verifier"] == verifier)
        #expect(sent["redirect_uri"] == redirectURI)
        #expect(sent["client_id"] == "desktop-client.apps.googleusercontent.com")
        #expect(sent["client_secret"] == "desktop-optional-secret")

        // Verify persistence under exact key "google_oauth_tokens".
        let storedRaw = try #require(try store.loadData(forKey: "google_oauth_tokens"))
        let storedDecoded = try JSONDecoder().decode(OAuthTokenSet.self, from: storedRaw)
        #expect(storedDecoded == exchanged)

        // Fresh MacAuthService instance restores persisted tokens cleanly.
        let reloadedService = MacAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )
        #expect(await reloadedService.isSignedIn() == true)
        #expect(try await reloadedService.currentTokens() == exchanged)
        #expect(try await reloadedService.validAccessToken() == "ya29.initial-access-token")
    }

    @Test("Coalesces 5 concurrent validAccessToken calls into a single refresh POST and preserves refreshToken")
    func singleFlightConcurrentRefreshCoalescing() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let config = OAuthClientConfiguration(clientId: "single-flight-client")
        let refreshRequestCount = AtomicCounter()
        let capturedParams = LockedBox<[String: String]>([:])

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            refreshRequestCount.increment()
            capturedParams.value = parseFormBody(from: request)

            // Hold briefly so all 5 concurrent callers overlap in flight.
            Thread.sleep(forTimeInterval: 0.06)

            // Intentionally omit `refresh_token` just like Google OAuth refresh responses.
            let payload = """
            {
              "access_token": "ya29.refreshed-single-flight",
              "expires_in": 3600,
              "token_type": "Bearer"
            }
            """
            return (makeHTTPResponse(url: url, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = MacAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        let initialTokens = OAuthTokenSet(
            accessToken: "ya29.stale-access-token",
            refreshToken: "1//original-refresh-token",
            expiresAt: clock.nowUnix + 3600,
            tokenType: "Bearer",
            scope: "https://www.googleapis.com/auth/youtube.readonly",
            accountEmail: "viewer@example.com"
        )
        try await service.saveManualTokens(initialTokens)

        // Unexpired token returns directly with 0 HTTP requests.
        let cached = try await service.validAccessToken()
        #expect(cached == "ya29.stale-access-token")
        #expect(refreshRequestCount.value == 0)

        // Advance into the 60s expiry leeway window so token is now considered expired.
        clock.advance(by: 3550)

        // Fire 5 concurrent validAccessToken() requests.
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await service.validAccessToken()
                }
            }
            var tokens: [String] = []
            for try await token in group {
                tokens.append(token)
            }
            return tokens
        }

        #expect(results.count == 5)
        #expect(results.allSatisfy { $0 == "ya29.refreshed-single-flight" })
        #expect(refreshRequestCount.value == 1)

        let sent = capturedParams.value
        #expect(sent["grant_type"] == "refresh_token")
        #expect(sent["refresh_token"] == "1//original-refresh-token")
        #expect(sent["client_id"] == "single-flight-client")
        #expect(sent["client_secret"] == nil)

        // Existing refreshToken, scope, and accountEmail must be preserved in memory and store.
        let updated = try #require(try await service.currentTokens())
        #expect(updated.accessToken == "ya29.refreshed-single-flight")
        #expect(updated.refreshToken == "1//original-refresh-token")
        #expect(updated.expiresAt == clock.nowUnix + 3600)
        #expect(updated.scope == "https://www.googleapis.com/auth/youtube.readonly")
        #expect(updated.accountEmail == "viewer@example.com")

        let persistedData = try #require(try store.loadData(forKey: "google_oauth_tokens"))
        let persisted = try JSONDecoder().decode(OAuthTokenSet.self, from: persistedData)
        #expect(persisted == updated)

        // Subsequent call reuses the newly cached token without triggering another HTTP call.
        #expect(try await service.validAccessToken() == "ya29.refreshed-single-flight")
        #expect(refreshRequestCount.value == 1)
    }

    @Test("Sign-out clears stored credentials and causes validAccessToken to throw authenticationRequired")
    func signOutClearsCredentials() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let config = OAuthClientConfiguration(clientId: "signout-client")
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            Issue.record("No HTTP request expected during sign-out test")
            return (makeHTTPResponse(url: request.url!, statusCode: 500), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = MacAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        try await service.saveManualTokens(
            OAuthTokenSet(
                accessToken: "ya29.active",
                refreshToken: "1//refresh",
                expiresAt: clock.nowUnix + 3600
            )
        )

        #expect(await service.isSignedIn() == true)
        #expect(try store.loadData(forKey: "google_oauth_tokens") != nil)

        try await service.signOut()

        #expect(await service.isSignedIn() == false)
        #expect(try await service.currentTokens() == nil)
        #expect(try store.loadData(forKey: "google_oauth_tokens") == nil)

        await #expect(throws: DomainError.authenticationRequired) {
            _ = try await service.validAccessToken()
        }
    }

    @Test("Throws authenticationRequired when expired token lacks a refresh token")
    func expiredTokenWithoutRefreshTokenThrows() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let config = OAuthClientConfiguration(clientId: "no-refresh-client")
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            Issue.record("No HTTP request expected without a refresh token")
            return (makeHTTPResponse(url: request.url!, statusCode: 500), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = MacAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        try await service.saveManualTokens(
            OAuthTokenSet(
                accessToken: "ya29.expiring-soon",
                refreshToken: nil,
                expiresAt: clock.nowUnix - 10
            )
        )

        await #expect(throws: DomainError.authenticationRequired) {
            _ = try await service.validAccessToken()
        }
    }

    @Test("Clears in-flight refresh state on failure and uses updated configuration on retry")
    func refreshFailureAndConfigurationUpdate() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let attemptCounter = AtomicCounter()
        let lastClientId = LockedBox<String>("")

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let params = parseFormBody(from: request)
            lastClientId.value = params["client_id"] ?? ""
            let attempt = attemptCounter.increment()

            if attempt == 1 {
                let errPayload = """
                {"error":"invalid_grant","error_description":"Token has been expired or revoked."}
                """
                return (makeHTTPResponse(url: url, statusCode: 400), Data(errPayload.utf8))
            } else {
                let okPayload = """
                {"access_token":"ya29.recovered","expires_in":1800,"token_type":"Bearer"}
                """
                return (makeHTTPResponse(url: url, statusCode: 200), Data(okPayload.utf8))
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = MacAuthService(
            configuration: OAuthClientConfiguration(clientId: "old-client-id"),
            credentialStore: store,
            session: session,
            clock: clock
        )

        try await service.saveManualTokens(
            OAuthTokenSet(
                accessToken: "ya29.expired",
                refreshToken: "1//refresh",
                expiresAt: clock.nowUnix - 5
            )
        )

        do {
            _ = try await service.validAccessToken()
            Issue.record("Expected first refresh attempt to fail with HTTP 400")
        } catch let error as DomainError {
            guard case .authenticationFailed(let message) = error else {
                Issue.record("Expected DomainError.authenticationFailed, got \(error)")
                return
            }
            #expect(message.contains("invalid_grant"))
        }
        #expect(lastClientId.value == "old-client-id")

        // Update configuration and confirm next attempt executes cleanly with the new clientId.
        await service.updateConfiguration(OAuthClientConfiguration(clientId: "new-client-id"))
        let recovered = try await service.validAccessToken()
        #expect(recovered == "ya29.recovered")
        #expect(lastClientId.value == "new-client-id")
        #expect(attemptCounter.value == 2)
    }

    @Test("Completes end-to-end loopback PKCE flow verifying challenge matches exchanged verifier")
    func endToEndLoopbackPKCEFlow() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let config = OAuthClientConfiguration(clientId: "loopback-e2e-client")
        let capturedChallenge = LockedBox<String>("")
        let capturedVerifier = LockedBox<String>("")

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let params = parseFormBody(from: request)
            capturedVerifier.value = params["code_verifier"] ?? ""
            #expect(params["code"] == "loopback-auth-code-999")

            let payload = """
            {
              "access_token": "ya29.loopback-token",
              "refresh_token": "1//loopback-refresh",
              "expires_in": 3600,
              "token_type": "Bearer"
            }
            """
            return (makeHTTPResponse(url: url, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = MacAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        let tokens = try await service.authenticateWithLoopback(timeoutSec: 5) { authURL in
            let components = try #require(URLComponents(url: authURL, resolvingAgainstBaseURL: false))
            let query = Dictionary(
                uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
            )
            let redirectURI = try #require(query["redirect_uri"])
            let state = try #require(query["state"])
            capturedChallenge.value = try #require(query["code_challenge"])

            // Simulate the browser completing Google sign-in and hitting the loopback callback.
            Task {
                let callbackURL = URL(string: "\(redirectURI)?code=loopback-auth-code-999&state=\(state)")!
                let browserSession = URLSession(configuration: .ephemeral)
                defer { browserSession.invalidateAndCancel() }
                _ = try? await browserSession.data(from: callbackURL)
            }
        }

        #expect(tokens.accessToken == "ya29.loopback-token")
        #expect(tokens.refreshToken == "1//loopback-refresh")
        #expect(PKCEGenerator.codeChallenge(for: capturedVerifier.value) == capturedChallenge.value)
        #expect(await service.isSignedIn() == true)
    }

    @Test("Sign-out during an in-flight refresh prevents stale refreshed tokens from being persisted")
    func signOutDuringInFlightRefreshDoesNotResurrectSession() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_900_000)
        let config = OAuthClientConfiguration(clientId: "race-signout-client")
        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        let allowResponse = DispatchSemaphore(value: 0)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            startedContinuation.yield()
            startedContinuation.finish()
            _ = allowResponse.wait(timeout: .now() + 2.0)

            let payload = """
            {
              "access_token": "ya29.stale-late-refresh",
              "expires_in": 3600,
              "token_type": "Bearer"
            }
            """
            return (makeHTTPResponse(url: url, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = MacAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        try await service.saveManualTokens(
            OAuthTokenSet(
                accessToken: "ya29.expired",
                refreshToken: "1//refresh",
                expiresAt: clock.nowUnix - 5
            )
        )

        let refreshTask = Task {
            try await service.validAccessToken()
        }

        // Wait until the HTTP refresh request is actually in flight.
        for await _ in startedStream { break }

        // Sign out while the HTTP refresh is still running, then let the response finish.
        try await service.signOut()
        allowResponse.signal()

        await #expect(throws: (any Error).self) {
            _ = try await refreshTask.value
        }

        #expect(await service.isSignedIn() == false)
        #expect(try await service.currentTokens() == nil)
        #expect(try store.loadData(forKey: "google_oauth_tokens") == nil)
    }

    @Test("Sign-out during exchangeAuthorizationCode prevents resurrection and cancelled refresh waiter wakes immediately without aborting peer")
    func signOutDuringCodeExchangeAndCancellationAwareRefreshWaiter() async throws {
        // 1. Sign-out during exchangeAuthorizationCode must NOT persist late tokens
        let store1 = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_765_950_000)
        let config = OAuthClientConfiguration(clientId: "exchange-race-client")
        let (exStartedStream, exStartedCont) = AsyncStream<Void>.makeStream()
        let allowExResp = DispatchSemaphore(value: 0)

        let (session1, id1) = MockURLProtocol.makeSession { request in
            exStartedCont.yield()
            exStartedCont.finish()
            _ = allowExResp.wait(timeout: .now() + 2.0)
            let payload = #"{"access_token":"ya29.zombie","expires_in":3600,"token_type":"Bearer"}"#
            return (makeHTTPResponse(url: request.url!, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: id1) }

        let service1 = MacAuthService(configuration: config, credentialStore: store1, session: session1, clock: clock)
        let exchangeTask = Task {
            try await service1.exchangeAuthorizationCode(
                code: "code-1",
                codeVerifier: "ver-1",
                redirectURI: "http://127.0.0.1:44444/oauth2callback"
            )
        }
        for await _ in exStartedStream { break }
        try await service1.signOut()
        allowExResp.signal()

        await #expect(throws: DomainError.self) {
            _ = try await exchangeTask.value
        }
        #expect(await service1.isSignedIn() == false)

        // 2. Cancelling one single-flight refresh waiter wakes it immediately while peer waiter still receives fresh token
        let store2 = InMemoryCredentialStore()
        let (refStartedStream, refStartedCont) = AsyncStream<Void>.makeStream()
        let allowRefResp = DispatchSemaphore(value: 0)

        let (session2, id2) = MockURLProtocol.makeSession { request in
            refStartedCont.yield()
            refStartedCont.finish()
            _ = allowRefResp.wait(timeout: .now() + 3.0)
            let payload = #"{"access_token":"ya29.fresh-peer","expires_in":3600,"token_type":"Bearer"}"#
            return (makeHTTPResponse(url: request.url!, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: id2) }

        let service2 = MacAuthService(configuration: config, credentialStore: store2, session: session2, clock: clock)
        try await service2.saveManualTokens(
            OAuthTokenSet(accessToken: "ya29.old", refreshToken: "1//ref", expiresAt: clock.nowUnix - 10)
        )

        let peerWaiter = Task { try await service2.validAccessToken() }
        for await _ in refStartedStream { break }

        let cancelledWaiter = Task { try await service2.validAccessToken() }
        try await Task.sleep(for: .milliseconds(30))
        let cancelStart = ProcessInfo.processInfo.systemUptime
        cancelledWaiter.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await cancelledWaiter.value
        }
        #expect(ProcessInfo.processInfo.systemUptime - cancelStart < 1.0)

        allowRefResp.signal()
        #expect(try await peerWaiter.value == "ya29.fresh-peer")
    }
}
