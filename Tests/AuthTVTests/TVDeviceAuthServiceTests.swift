#if canImport(CoreGraphics)
import CoreGraphics
#endif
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

    init(_ initial: T) { self._value = initial }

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

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&_value)
    }
}

private func readRequestBody(from request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }

    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count > 0 { data.append(buffer, count: count) } else { break }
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
        result[key] = rawVal.removingPercentEncoding ?? rawVal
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

private func makeFakeIDToken(email: String) -> String {
    let header = Data("{\"alg\":\"none\"}".utf8).base64EncodedString()
    let payload = Data("{\"email\":\"\(email)\"}".utf8)
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "\(header).\(payload).sig"
}

@Suite("TVDeviceAuthService")
struct TVDeviceAuthServiceTests {
    @Test("Requests device code with form-urlencoded client_id and scopes and parses response metadata")
    func requestDeviceCodePayloadAndParsing() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_766_000_000)
        let config = OAuthClientConfiguration(clientId: "tv-client.apps.googleusercontent.com")
        let capturedParams = LockedBox<[String: String]>([:])
        let capturedTimeout = LockedBox<TimeInterval>(0)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "POST")
            #expect(url == TVDeviceAuthService.defaultDeviceCodeEndpoint)
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
            capturedParams.value = parseFormBody(from: request)
            capturedTimeout.value = request.timeoutInterval

            let payload = """
            {
              "device_code": "AH-1Ng0-device-code-123",
              "user_code": "ABCD-EFGH",
              "verification_url": "https://www.google.com/device",
              "expires_in": 1800,
              "interval": 5
            }
            """
            return (makeHTTPResponse(url: url, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = TVDeviceAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        let response = try await service.requestDeviceCode()
        #expect(response.deviceCode == "AH-1Ng0-device-code-123")
        #expect(response.userCode == "ABCD-EFGH")
        #expect(response.verificationURL == URL(string: "https://www.google.com/device")!)
        #expect(response.expiresIn == 1800)
        #expect(response.intervalSec == 5)
        #expect(response.issuedAt == 1_766_000_000)
        #expect(response.expiresAt == 1_766_001_800)
        #expect(response.qrActivationURL.absoluteString == "https://www.google.com/device?user_code=ABCD-EFGH")

        let sent = capturedParams.value
        #expect(sent["client_id"] == "tv-client.apps.googleusercontent.com")
        let sentScopes = Set((sent["scope"] ?? "").split(separator: " ").map(String.init))
        #expect(sentScopes.contains("https://www.googleapis.com/auth/youtube.readonly"))
        #expect(sentScopes.contains("https://www.googleapis.com/auth/userinfo.email"))
        #expect(capturedTimeout.value == 20)

        let prefilled = TVDeviceCodeResponse(
            deviceCode: "dev",
            userCode: "WXYZ-1234",
            verificationURL: URL(string: "https://www.google.com/device?user_code=WXYZ-1234")!,
            expiresIn: 600,
            intervalSec: 5,
            issuedAt: 1_766_000_000
        )
        #expect(prefilled.qrActivationURL.absoluteString == "https://www.google.com/device?user_code=WXYZ-1234")
    }

    @Test("Rejects non-HTTPS or non-Google device code and token endpoints")
    func rejectsDisallowedEndpoints() async {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_766_000_000)
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            Issue.record("No HTTP request should fire for disallowed endpoint \(String(describing: request.url))")
            return (makeHTTPResponse(url: request.url!, statusCode: 500), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let badDeviceService = TVDeviceAuthService(
            configuration: OAuthClientConfiguration(clientId: "tv-client"),
            deviceCodeEndpoint: URL(string: "https://evil.example.com/device/code")!,
            credentialStore: store,
            session: session,
            clock: clock
        )
        await #expect(throws: DomainError.self) {
            _ = try await badDeviceService.requestDeviceCode()
        }

        let httpTokenConfig = OAuthClientConfiguration(
            clientId: "tv-client",
            tokenEndpoint: URL(string: "http://oauth2.googleapis.com/token")!
        )
        let badTokenService = TVDeviceAuthService(
            configuration: httpTokenConfig,
            credentialStore: store,
            session: session,
            clock: clock
        )
        await #expect(throws: DomainError.self) {
            _ = try await badTokenService.pollForAuthorizationOnce(deviceCode: "dev-code")
        }
    }

    @Test("Polling state machine handles pending -> slow_down (+5s backoff) -> authorized and persists tokens")
    func pollingStateMachinePendingSlowDownAuthorized() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_766_000_000)
        let config = OAuthClientConfiguration(clientId: "tv-poll-client", clientSecret: "tv-secret-xyz")
        let pollCounter = AtomicCounter()
        let capturedParams = LockedBox<[String: String]>([:])
        let fakeJWT = makeFakeIDToken(email: "livingroom@example.com")

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            #expect(url == OAuthClientConfiguration.defaultTokenEndpoint)
            capturedParams.value = parseFormBody(from: request)

            switch pollCounter.increment() {
            case 1:
                let body = #"{"error":"authorization_pending","error_description":"Precondition Required"}"#
                return (makeHTTPResponse(url: url, statusCode: 428), Data(body.utf8))
            case 2:
                let body = #"{"error":"slow_down","error_description":"Polling too frequently"}"#
                return (makeHTTPResponse(url: url, statusCode: 400), Data(body.utf8))
            default:
                let body = """
                {
                  "access_token": "ya29.tv-authorized-token",
                  "refresh_token": "1//tv-refresh-token",
                  "expires_in": 3600,
                  "token_type": "Bearer",
                  "scope": "https://www.googleapis.com/auth/youtube.readonly",
                  "id_token": "\(fakeJWT)"
                }
                """
                return (makeHTTPResponse(url: url, statusCode: 200), Data(body.utf8))
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = TVDeviceAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )
        let codeResponse = TVDeviceCodeResponse(
            deviceCode: "dev-code-abc",
            userCode: "TVCD-1234",
            verificationURL: URL(string: "https://www.google.com/device")!,
            expiresIn: 600,
            intervalSec: 5,
            issuedAt: clock.nowUnix
        )

        let recordedSleeps = LockedBox<[Int]>([])
        let recordedStatuses = LockedBox<[TVDevicePollStatus]>([])

        let tokens = try await service.pollUntilAuthorized(
            response: codeResponse,
            sleep: { seconds in
                recordedSleeps.withLock { $0.append(seconds) }
                clock.advance(by: seconds)
            },
            onStatusUpdate: { status in
                recordedStatuses.withLock { $0.append(status) }
            }
        )

        #expect(pollCounter.value == 3)
        #expect(recordedSleeps.value == [5, 10])
        #expect(recordedStatuses.value == [.pending, .slowDown(newIntervalSec: 10), .authorized(tokens)])

        let sent = capturedParams.value
        #expect(sent["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code")
        #expect(sent["device_code"] == "dev-code-abc")
        #expect(sent["client_id"] == "tv-poll-client")
        #expect(sent["client_secret"] == "tv-secret-xyz")

        #expect(tokens.accessToken == "ya29.tv-authorized-token")
        #expect(tokens.refreshToken == "1//tv-refresh-token")
        #expect(tokens.accountEmail == "livingroom@example.com")
        #expect(tokens.expiresAt == clock.nowUnix + 3600)
        #expect(await service.isSignedIn() == true)

        let persistedData = try #require(try store.loadData(forKey: TVDeviceAuthService.tokenStorageKey))
        #expect(try JSONDecoder().decode(OAuthTokenSet.self, from: persistedData) == tokens)
    }

    @Test("Handles access_denied, expired_token, and local expiresAt deadline cleanly")
    func accessDeniedExpiredTokenAndDeadline() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_766_000_000)
        let config = OAuthClientConfiguration(clientId: "tv-errors-client")
        let nextErrorCode = LockedBox<String>("access_denied")
        let nextStatusCode = LockedBox<Int>(403)
        let requestCounter = AtomicCounter()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            requestCounter.increment()
            let body = "{\"error\":\"\(nextErrorCode.value)\"}"
            return (makeHTTPResponse(url: url, statusCode: nextStatusCode.value), Data(body.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = TVDeviceAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )

        let deniedResponse = TVDeviceCodeResponse(
            deviceCode: "dev-denied",
            userCode: "DENY-0001",
            verificationURL: URL(string: "https://www.google.com/device")!,
            expiresIn: 60,
            intervalSec: 5,
            issuedAt: clock.nowUnix
        )
        #expect(try await service.pollForAuthorizationOnce(deviceCode: "dev-denied") == .accessDenied)

        let deniedUpdates = LockedBox<[TVDevicePollStatus]>([])
        await #expect(throws: DomainError.self) {
            _ = try await service.pollUntilAuthorized(
                response: deniedResponse,
                sleep: { _ in },
                onStatusUpdate: { status in deniedUpdates.withLock { $0.append(status) } }
            )
        }
        #expect(deniedUpdates.value == [.accessDenied])

        nextErrorCode.value = "expired_token"
        nextStatusCode.value = 400
        #expect(try await service.pollForAuthorizationOnce(deviceCode: "dev-expired") == .expired)

        nextErrorCode.value = "authorization_pending"
        nextStatusCode.value = 428
        let beforeDeadlineRequests = requestCounter.value
        let shortResponse = TVDeviceCodeResponse(
            deviceCode: "dev-deadline",
            userCode: "TIME-0002",
            verificationURL: URL(string: "https://www.google.com/device")!,
            expiresIn: 10,
            intervalSec: 5,
            issuedAt: clock.nowUnix
        )
        let deadlineSleeps = LockedBox<[Int]>([])
        let deadlineUpdates = LockedBox<[TVDevicePollStatus]>([])
        await #expect(throws: DomainError.self) {
            _ = try await service.pollUntilAuthorized(
                response: shortResponse,
                sleep: { seconds in
                    deadlineSleeps.withLock { $0.append(seconds) }
                    clock.advance(by: seconds)
                },
                onStatusUpdate: { status in deadlineUpdates.withLock { $0.append(status) } }
            )
        }
        #expect(requestCounter.value - beforeDeadlineRequests == 2)
        #expect(deadlineSleeps.value == [5, 5])
        #expect(deadlineUpdates.value == [.pending, .pending, .expired])
        #expect(await service.isSignedIn() == false)
    }

    @Test("Task.cancel aborts device-code polling immediately without extra network polls")
    func taskCancelAbortsPollingImmediately() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_766_000_000)
        let config = OAuthClientConfiguration(clientId: "tv-cancel-client")
        let pollCounter = AtomicCounter()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            pollCounter.increment()
            return (makeHTTPResponse(url: url, statusCode: 428), Data(#"{"error":"authorization_pending"}"#.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = TVDeviceAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )
        let codeResponse = TVDeviceCodeResponse(
            deviceCode: "dev-cancel",
            userCode: "CNCL-0001",
            verificationURL: URL(string: "https://www.google.com/device")!,
            expiresIn: 600,
            intervalSec: 5,
            issuedAt: clock.nowUnix
        )

        let (enteredSleepStream, enteredSleepContinuation) = AsyncStream<Void>.makeStream()
        let pollingTask = Task {
            try await service.pollUntilAuthorized(
                response: codeResponse,
                sleep: { _ in
                    enteredSleepContinuation.yield()
                    enteredSleepContinuation.finish()
                    try await Task.sleep(for: .seconds(30))
                }
            )
        }

        for await _ in enteredSleepStream { break }
        pollingTask.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await pollingTask.value
        }
        #expect(pollCounter.value == 1)
    }

    @Test("validAccessToken returns valid token, single-flight refreshes expiring token, and forceRefreshAccessToken refreshes on demand")
    func validAccessTokenAutoRefreshAndForceRefresh() async throws {
        let store = InMemoryCredentialStore()
        let clock = FixedClock(nowUnix: 1_766_000_000)
        let config = OAuthClientConfiguration(clientId: "tv-refresh-client", clientSecret: "tv-refresh-secret")
        let refreshCount = AtomicCounter()

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let params = parseFormBody(from: request)
            #expect(params["grant_type"] == "refresh_token")
            #expect(params["refresh_token"] == "1//tv-persisted-refresh")
            #expect(params["client_id"] == "tv-refresh-client")
            #expect(params["client_secret"] == "tv-refresh-secret")

            let attempt = refreshCount.increment()
            if attempt == 1 { Thread.sleep(forTimeInterval: 0.05) }
            let payload = """
            {"access_token":"ya29.tv-refreshed-\(attempt)","expires_in":3600,"token_type":"Bearer"}
            """
            return (makeHTTPResponse(url: url, statusCode: 200), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let service = TVDeviceAuthService(
            configuration: config,
            credentialStore: store,
            session: session,
            clock: clock
        )
        try await service.saveManualTokens(
            OAuthTokenSet(
                accessToken: "ya29.tv-valid-initial",
                refreshToken: "1//tv-persisted-refresh",
                expiresAt: clock.nowUnix + 3600,
                tokenType: "Bearer",
                scope: "https://www.googleapis.com/auth/youtube.readonly",
                accountEmail: "appletv@example.com"
            )
        )

        #expect(try await service.validAccessToken() == "ya29.tv-valid-initial")
        #expect(refreshCount.value == 0)

        clock.advance(by: 3550)
        let coalesced = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<4 { group.addTask { try await service.validAccessToken() } }
            var tokens: [String] = []
            for try await token in group { tokens.append(token) }
            return tokens
        }
        #expect(coalesced.count == 4)
        #expect(coalesced.allSatisfy { $0 == "ya29.tv-refreshed-1" })
        #expect(refreshCount.value == 1)

        let afterAutoRefresh = try #require(try await service.currentTokens())
        #expect(afterAutoRefresh.refreshToken == "1//tv-persisted-refresh")
        #expect(afterAutoRefresh.accountEmail == "appletv@example.com")

        #expect(try await service.forceRefreshAccessToken() == "ya29.tv-refreshed-2")
        #expect(refreshCount.value == 2)

        try await service.signOut()
        #expect(await service.isSignedIn() == false)
        #expect(try await service.currentTokens() == nil)
        await #expect(throws: DomainError.authenticationRequired) {
            _ = try await service.validAccessToken()
        }
    }
}

@Suite("QRCodeGenerator")
struct QRCodeGeneratorTests {
    @Test("Generates crisp square monochrome CGImage with quiet zone for activation URLs")
    func generatesCrispSquareMonochromeCGImage() throws {
        #if canImport(CoreImage)
        let googleDeviceURL = "https://www.google.com/device"
        let youtubeActivateURL = "https://www.youtube.com/activate"

        let image10 = try #require(QRCodeGenerator.generateCGImage(from: googleDeviceURL, scale: 10))
        #expect(image10.width == image10.height)
        #expect(image10.width >= 200)

        let image6 = try #require(QRCodeGenerator.generateCGImage(from: googleDeviceURL, scale: 6))
        #expect(image6.width == image6.height)
        #expect(image10.width > image6.width)

        let ytImage = try #require(QRCodeGenerator.generateCGImage(from: youtubeActivateURL, scale: 8))
        #expect(ytImage.width == ytImage.height)
        #expect(ytImage.width >= 150)

        let urlImage = try #require(
            QRCodeGenerator.generateCGImage(
                from: URL(string: "https://www.google.com/device?user_code=ABCD-EFGH")!,
                scale: 8
            )
        )
        #expect(urlImage.width == urlImage.height)

        let cfData = try #require(image10.dataProvider?.data)
        let rawData = cfData as Data
        let bytesPerRow = image10.bytesPerRow
        #expect(rawData.count >= image10.height * bytesPerRow)

        var sawBlack = false
        var sawWhite = false
        var sawIntermediateGray = false
        var topLeftCornerPixel: UInt8 = 0

        rawData.withUnsafeBytes { rawBuffer in
            let pixels = rawBuffer.bindMemory(to: UInt8.self)
            topLeftCornerPixel = pixels[0]
            for row in 0..<image10.height {
                let rowStart = row * bytesPerRow
                for col in 0..<image10.width {
                    let pixel = pixels[rowStart + col]
                    if pixel == 0 {
                        sawBlack = true
                    } else if pixel == 255 {
                        sawWhite = true
                    } else {
                        sawIntermediateGray = true
                    }
                }
            }
        }

        #expect(sawBlack == true)
        #expect(sawWhite == true)
        #expect(sawIntermediateGray == false)
        #expect(topLeftCornerPixel == 255)
        #endif
    }

    @Test("Returns nil for empty payloads or invalid scales and validates activation URLs")
    func rejectsEmptyAndInvalidInputs() {
        #expect(QRCodeGenerator.normalizedPayload(from: "") == nil)
        #expect(QRCodeGenerator.normalizedPayload(from: "   \n\t ") == nil)
        #expect(QRCodeGenerator.normalizedPayload(from: " https://www.google.com/device ") == "https://www.google.com/device")

        #expect(QRCodeGenerator.isValidActivationURLString("https://www.google.com/device") == true)
        #expect(QRCodeGenerator.isValidActivationURLString("https://www.youtube.com/activate") == true)
        #expect(QRCodeGenerator.isValidActivationURLString("http://www.google.com/device") == false)
        #expect(QRCodeGenerator.isValidActivationURLString("javascript:alert(1)") == false)
        #expect(QRCodeGenerator.isValidActivationURLString("") == false)

        #if canImport(CoreImage)
        #expect(QRCodeGenerator.generateCGImage(from: "", scale: 10) == nil)
        #expect(QRCodeGenerator.generateCGImage(from: "   ", scale: 10) == nil)
        #expect(QRCodeGenerator.generateCGImage(from: "https://www.google.com/device", scale: 0) == nil)
        #expect(QRCodeGenerator.generateCGImage(from: "https://www.google.com/device", scale: -5) == nil)
        #expect(QRCodeGenerator.generateCGImage(from: "https://www.google.com/device", scale: .nan) == nil)
        #expect(QRCodeGenerator.generateCGImage(from: "https://www.google.com/device", scale: .infinity) == nil)
        #endif
    }
}
