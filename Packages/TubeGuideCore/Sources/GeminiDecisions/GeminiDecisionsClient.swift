import CryptoKit
import Foundation
import TubeGuideDomain

/// Blocks HTTP 3xx redirects so `x-goog-api-key` and POST JSON payloads are never forwarded to another host.
private final class GeminiNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = GeminiNoRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Zero-dependency Swift actor implementing Google's Gemini Decisions API
/// (`POST https://generativelanguage.googleapis.com/v1beta/decisions`) with:
/// - `x-goog-api-key` authentication (never in URL, redirects blocked, secret redaction)
/// - Actor-serialized FIFO daily request budget gate (`America/Los_Angeles` midnight reset)
/// - Exponential backoff + `Retry-After` handling on HTTP 429/503 & transient `URLError`
/// - Half-open circuit breaker on repeated transient failures + per-key auth failure lockout
public actor GeminiDecisionsClient: GeminiDecisionsClienting {
    public static let defaultEndpointURL = URL(string: ConfigConstants.geminiDecisionsEndpointURL)!
    public static let quotaTimeZoneIdentifier = "America/Los_Angeles"
    public static let maxInRequestRetryDelaySec: TimeInterval = 10.0
    public static let maxCircuitBreakerCooldownSec: Int = 300
    public static let transientFailureTripThreshold: Int = 3

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = ConfigConstants.geminiRequestTimeoutSec
        config.timeoutIntervalForResource = ConfigConstants.geminiResourceTimeoutSec
        return URLSession(configuration: config, delegate: GeminiNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    private struct GeminiAPIErrorEnvelope: Decodable {
        struct ErrorBody: Decodable {
            let code: Int?
            let message: String?
            let status: String?
        }
        let error: ErrorBody?
    }

    private let apiKeyStore: any GeminiAPIKeyStoring
    private let store: any DatabaseStore
    private let session: URLSession
    private let clock: any ClockProviding
    private let endpointURL: URL
    private let timeoutInterval: TimeInterval
    private let maxRetries: Int
    private let dailyBudgetOverride: Int?
    private let retryDelay: @Sendable (Int, TimeInterval?) async throws -> Void
    private let jitterFactor: @Sendable () -> Double

    // Actor-serialized FIFO gate for atomic daily budget check & reservation.
    private var isBudgetGateActive: Bool = false
    private var budgetGateWaiters: [CheckedContinuation<Void, Never>] = []
    private var reservedRequestsByDate: [String: Int] = [:]

    // Circuit breaker & auth lockout state.
    private var consecutiveTransientFailures: Int = 0
    private var breakerTripCount: Int = 0
    private var breakerOpenUntilUnix: Int?
    private var isHalfOpenProbeInFlight: Bool = false
    private var authFailureKeyFingerprint: String?

    public init(
        apiKeyStore: any GeminiAPIKeyStoring,
        store: any DatabaseStore,
        session: URLSession = GeminiDecisionsClient.defaultURLSession,
        clock: any ClockProviding = SystemClock(),
        endpointURL: URL = GeminiDecisionsClient.defaultEndpointURL,
        timeoutInterval: TimeInterval = ConfigConstants.geminiRequestTimeoutSec,
        maxRetries: Int = ConfigConstants.geminiMaxRetries,
        dailyBudgetOverride: Int? = nil,
        retryDelay: (@Sendable (Int, TimeInterval?) async throws -> Void)? = nil,
        jitterFactor: (@Sendable () -> Double)? = nil
    ) {
        self.apiKeyStore = apiKeyStore
        self.store = store
        self.session = session
        self.clock = clock
        self.endpointURL = endpointURL
        self.timeoutInterval = max(1.0, timeoutInterval)
        self.maxRetries = max(0, maxRetries)
        self.dailyBudgetOverride = dailyBudgetOverride
        self.jitterFactor = jitterFactor ?? { Double.random(in: 0.0...1.0) }
        if let retryDelay {
            self.retryDelay = retryDelay
        } else {
            let jitterFn = self.jitterFactor
            self.retryDelay = { attempt, retryAfter in
                let delaySec: TimeInterval
                if let retryAfter, retryAfter > 0 {
                    delaySec = min(GeminiDecisionsClient.maxInRequestRetryDelaySec, retryAfter)
                } else {
                    let base = min(8.0, 0.5 * pow(2.0, Double(attempt)))
                    let jitter = 1.0 + (0.25 * min(1.0, max(0.0, jitterFn())))
                    delaySec = min(GeminiDecisionsClient.maxInRequestRetryDelaySec, base * jitter)
                }
                let nanos = UInt64((max(0.01, delaySec) * 1_000_000_000.0).rounded())
                try await Task.sleep(nanoseconds: nanos)
            }
        }
    }

    // MARK: - Quota Date Key & Endpoint Validation

    public static func quotaDateKey(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: quotaTimeZoneIdentifier)
            ?? TimeZone(secondsFromGMT: -8 * 3600)
            ?? .gmt
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    public static func validateEndpointURL(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw GeminiDecisionsError.invalidRequest("Malformed Gemini Decisions endpoint URL.")
        }
        guard components.scheme?.lowercased() == "https" else {
            throw GeminiDecisionsError.invalidRequest("Gemini Decisions endpoint must use HTTPS.")
        }
        guard let host = components.host, !host.isEmpty else {
            throw GeminiDecisionsError.invalidRequest("Gemini Decisions endpoint is missing a host.")
        }
        guard components.user == nil, components.password == nil else {
            throw GeminiDecisionsError.invalidRequest("Gemini Decisions endpoint must not embed credentials.")
        }
        guard components.query == nil, components.fragment == nil else {
            throw GeminiDecisionsError.invalidRequest("Gemini Decisions endpoint must not carry query parameters or fragments.")
        }
    }

    // MARK: - Public API

    public func isConfigured() async -> Bool {
        apiKeyStore.hasAPIKey()
    }

    public func currentUsageStatus() async throws -> GeminiDailyUsage {
        let dateKey = Self.quotaDateKey(for: clock.nowDate)
        return try await store.fetchGeminiDailyUsage(dateKey: dateKey)
    }

    public func circuitBreakerState() async -> GeminiCircuitBreakerSnapshot {
        let now = clock.nowUnix
        let state: GeminiCircuitBreakerSnapshot.State
        if isHalfOpenProbeInFlight {
            state = .halfOpen
        } else if let openUntil = breakerOpenUntilUnix {
            state = now < openUntil ? .open : .halfOpen
        } else {
            state = .closed
        }
        return GeminiCircuitBreakerSnapshot(
            state: state,
            openUntilUnix: breakerOpenUntilUnix,
            consecutiveFailures: consecutiveTransientFailures,
            authFailureKeyFingerprint: authFailureKeyFingerprint
        )
    }

    public func resetCircuitBreaker() async {
        consecutiveTransientFailures = 0
        breakerTripCount = 0
        breakerOpenUntilUnix = nil
        isHalfOpenProbeInFlight = false
        authFailureKeyFingerprint = nil
    }

    /// Tests a candidate API key with a tiny 1-question `noul` request without saving it or charging daily budget.
    public func validateAPIKey(_ candidateKey: String, model: String = ConfigConstants.geminiDefaultModel) async throws -> GeminiDecisionUsage {
        try Self.validateEndpointURL(endpointURL)
        let key = try validateCandidateKeyFormat(candidateKey)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetModel = trimmedModel.isEmpty ? ConfigConstants.geminiDefaultModel : trimmedModel
        let probe = GeminiDecisionRequest(
            model: targetModel,
            input: .text("TubeGuide API connectivity check: a short tutorial on Swift programming."),
            questions: [
                "ok": .noul(instructions: "Is this about Swift programming?")
            ]
        )
        let response = try await executeHTTPWithRetry(
            requestBody: probe,
            apiKey: key,
            allowRetries: false,
            trackBreaker: false
        )
        if let fingerprint = authFailureKeyFingerprint, fingerprint == Self.sha256Hex(key) {
            authFailureKeyFingerprint = nil
        }
        return response.usage
    }

    /// Evaluates a `GeminiDecisionRequest` enforcing HTTPS transport, daily budget caps, retries, and circuit breaker.
    public func evaluate(_ request: GeminiDecisionRequest) async throws -> GeminiDecisionResponse {
        try Task.checkCancellation()
        try Self.validateEndpointURL(endpointURL)
        try validateRequest(request)

        guard let rawKey = try? apiKeyStore.loadAPIKey(),
              let apiKey = try? validateCandidateKeyFormat(rawKey) else {
            throw GeminiDecisionsError.apiKeyNotConfigured
        }

        let keyFingerprint = Self.sha256Hex(apiKey)
        if let failedFingerprint = authFailureKeyFingerprint {
            if failedFingerprint == keyFingerprint {
                throw GeminiDecisionsError.invalidAPIKey(
                    statusCode: 401,
                    message: "Saved Gemini API key was previously rejected. Update or test the key in Settings."
                )
            } else {
                // User replaced the API key; clear prior key's auth lockout.
                authFailureKeyFingerprint = nil
            }
        }

        let enteredHalfOpen = try acquireBreakerPermission(now: clock.nowUnix)
        var didReleaseHalfOpen = false
        func releaseHalfOpenIfNeeded() {
            if enteredHalfOpen && !didReleaseHalfOpen {
                isHalfOpenProbeInFlight = false
                didReleaseHalfOpen = true
            }
        }
        defer { releaseHalfOpenIfNeeded() }

        let dateKey = Self.quotaDateKey(for: clock.nowDate)
        let reservedDateKey = try await reserveDailyBudgetSlot(dateKey: dateKey)
        var budgetCommitted = false
        defer {
            if !budgetCommitted {
                releaseDailyBudgetReservation(dateKey: reservedDateKey)
            }
        }

        do {
            let response = try await executeHTTPWithRetry(
                requestBody: request,
                apiKey: apiKey,
                allowRetries: true,
                trackBreaker: true
            )

            // Success closes any half-open/transient breaker state.
            consecutiveTransientFailures = 0
            breakerTripCount = 0
            breakerOpenUntilUnix = nil
            releaseHalfOpenIfNeeded()

            // Commit actual usage to SQLite ledger and release in-memory reservation.
            _ = try? await store.recordGeminiUsage(
                dateKey: reservedDateKey,
                requestDelta: 1,
                candidatesDelta: 0,
                inputTokensDelta: response.usage.totalInputTokens,
                cachedTokensDelta: response.usage.totalCachedTokens,
                cacheHitsDelta: 0,
                errorsDelta: 0,
                updatedAt: clock.nowUnix
            )
            releaseDailyBudgetReservation(dateKey: reservedDateKey)
            budgetCommitted = true

            if response.isPromptBlocked {
                let reason = response.promptFeedback?.blockReason ?? "INPUT_POLICY"
                throw GeminiDecisionsError.promptBlocked(reason: reason)
            }
            return response
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as GeminiDecisionsError {
            if case .invalidAPIKey = err {
                authFailureKeyFingerprint = keyFingerprint
            }
            if case .promptBlocked = err {
                // Input block already charged as a valid HTTP 200 evaluation above; do not trip breaker.
                throw err
            }
            _ = try? await store.recordGeminiUsage(
                dateKey: reservedDateKey,
                requestDelta: 0,
                candidatesDelta: 0,
                inputTokensDelta: 0,
                cachedTokensDelta: 0,
                cacheHitsDelta: 0,
                errorsDelta: 1,
                updatedAt: clock.nowUnix
            )
            throw err
        } catch {
            throw GeminiDecisionsError.networkFailed(Self.redactSecret(error.localizedDescription, secret: apiKey))
        }
    }

    // MARK: - Request Validation

    private func validateRequest(_ request: GeminiDecisionRequest) throws {
        let model = request.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw GeminiDecisionsError.invalidRequest("Model identifier cannot be empty.")
        }
        guard !request.questions.isEmpty else {
            throw GeminiDecisionsError.invalidRequest("At least 1 question is required.")
        }
        guard request.questions.count <= ConfigConstants.geminiMaxQuestionsPerRequest else {
            throw GeminiDecisionsError.invalidRequest(
                "Question count (\(request.questions.count)) exceeds maximum of \(ConfigConstants.geminiMaxQuestionsPerRequest)."
            )
        }
        switch request.input {
        case .text(let value):
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw GeminiDecisionsError.invalidRequest("Input text cannot be empty.")
            }
        case .parts(let parts):
            guard !parts.isEmpty else {
                throw GeminiDecisionsError.invalidRequest("Input parts cannot be empty.")
            }
        }
    }

    private func validateCandidateKeyFormat(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count >= 8, trimmed.utf8.count <= 512 else {
            throw GeminiDecisionsError.invalidRequest("Gemini API key format is invalid.")
        }
        for scalar in trimmed.unicodeScalars where scalar.value < 0x21 || scalar.value > 0x7E {
            throw GeminiDecisionsError.invalidRequest("Gemini API key contains invalid characters.")
        }
        return trimmed
    }

    // MARK: - FIFO Daily Budget Gate

    private func acquireBudgetGate() async {
        if !isBudgetGateActive {
            isBudgetGateActive = true
            return
        }
        await withCheckedContinuation { continuation in
            budgetGateWaiters.append(continuation)
        }
    }

    private func releaseBudgetGate() {
        if !budgetGateWaiters.isEmpty {
            let next = budgetGateWaiters.removeFirst()
            next.resume()
        } else {
            isBudgetGateActive = false
        }
    }

    private func reserveDailyBudgetSlot(dateKey: String) async throws -> String {
        await acquireBudgetGate()
        defer { releaseBudgetGate() }

        let cap: Int
        if let override = dailyBudgetOverride {
            cap = max(0, override)
        } else {
            let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
            cap = settings.geminiDailyRequestBudget
        }
        let currentUsage = (try? await store.fetchGeminiDailyUsage(dateKey: dateKey)) ?? GeminiDailyUsage(dateKey: dateKey)
        let reserved = reservedRequestsByDate[dateKey, default: 0]
        if currentUsage.requestCount + reserved + 1 > cap {
            throw GeminiDecisionsError.dailyBudgetExceeded(used: currentUsage.requestCount, limit: cap)
        }
        reservedRequestsByDate[dateKey] = reserved + 1
        return dateKey
    }

    private func releaseDailyBudgetReservation(dateKey: String) {
        let current = reservedRequestsByDate[dateKey, default: 0]
        if current <= 1 {
            reservedRequestsByDate.removeValue(forKey: dateKey)
        } else {
            reservedRequestsByDate[dateKey] = current - 1
        }
    }

    // MARK: - Circuit Breaker

    private func acquireBreakerPermission(now: Int) throws -> Bool {
        if isHalfOpenProbeInFlight {
            throw GeminiDecisionsError.circuitBreakerOpen(retryAfterSec: 1)
        }
        if let openUntil = breakerOpenUntilUnix {
            if now < openUntil {
                throw GeminiDecisionsError.circuitBreakerOpen(retryAfterSec: max(1, openUntil - now))
            }
            // Cooldown elapsed: allow a single half-open probe.
            isHalfOpenProbeInFlight = true
            return true
        }
        return false
    }

    private func recordTransientFailure(now: Int, explicitCooldownSec: Int? = nil) {
        if let explicitCooldownSec, explicitCooldownSec > 0 {
            let capped = min(Self.maxCircuitBreakerCooldownSec, explicitCooldownSec)
            breakerTripCount = min(breakerTripCount + 1, 4)
            breakerOpenUntilUnix = now + capped
            consecutiveTransientFailures = max(consecutiveTransientFailures + 1, Self.transientFailureTripThreshold)
            return
        }
        consecutiveTransientFailures += 1
        if consecutiveTransientFailures >= Self.transientFailureTripThreshold || isHalfOpenProbeInFlight {
            let shift = min(breakerTripCount, 3)
            let cooldown = min(Self.maxCircuitBreakerCooldownSec, 60 * (1 << shift))
            breakerTripCount = min(breakerTripCount + 1, 4)
            breakerOpenUntilUnix = now + cooldown
        }
    }

    // MARK: - HTTP Execution & Retry Loop

    private func executeHTTPWithRetry(
        requestBody: GeminiDecisionRequest,
        apiKey: String,
        allowRetries: Bool,
        trackBreaker: Bool
    ) async throws -> GeminiDecisionResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payloadData: Data
        do {
            payloadData = try encoder.encode(requestBody)
        } catch {
            throw GeminiDecisionsError.invalidRequest("Failed to encode Decisions request: \(error.localizedDescription)")
        }

        let maxAttempts = allowRetries ? (maxRetries + 1) : 1
        var attempt = 0

        while attempt < maxAttempts {
            try Task.checkCancellation()

            var urlRequest = URLRequest(url: endpointURL, timeoutInterval: timeoutInterval)
            urlRequest.httpMethod = "POST"
            urlRequest.httpBody = payloadData
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

            do {
                let (data, response) = try await session.data(for: urlRequest)
                guard let http = response as? HTTPURLResponse else {
                    throw GeminiDecisionsError.networkFailed("Received non-HTTP response from Gemini Decisions API.")
                }

                // 3xx redirect blocked by GeminiNoRedirectDelegate arrives as raw 3xx response.
                if (300...399).contains(http.statusCode) {
                    throw GeminiDecisionsError.networkFailed("Blocked unexpected HTTP \(http.statusCode) redirect.")
                }

                if (200...299).contains(http.statusCode) {
                    do {
                        return try JSONDecoder().decode(GeminiDecisionResponse.self, from: data)
                    } catch {
                        throw GeminiDecisionsError.decodingFailed(
                            Self.redactSecret(error.localizedDescription, secret: apiKey)
                        )
                    }
                }

                let parsedError = parseAPIErrorMessage(from: data, secret: apiKey)
                let status = http.statusCode

                // Auth rejections: never retry.
                if status == 401 || status == 403 || Self.isAPIKeyError(status: status, detail: parsedError) {
                    throw GeminiDecisionsError.invalidAPIKey(
                        statusCode: status,
                        message: parsedError.message
                    )
                }

                // Non-retryable client errors.
                if status == 400 || status == 404 || status == 413 || status == 422 {
                    throw GeminiDecisionsError.invalidRequest("HTTP \(status): \(parsedError.message)")
                }

                // Rate limit (HTTP 429).
                if status == 429 {
                    let retryAfter = Self.parseRetryAfterSeconds(from: http, now: clock.nowDate)
                    if let retryAfter, retryAfter > Self.maxInRequestRetryDelaySec {
                        if trackBreaker {
                            recordTransientFailure(now: clock.nowUnix, explicitCooldownSec: Int(ceil(retryAfter)))
                        }
                        throw GeminiDecisionsError.rateLimited(
                            retryAfterSec: Int(ceil(retryAfter)),
                            message: parsedError.message
                        )
                    }
                    if attempt + 1 < maxAttempts {
                        try await retryDelay(attempt, retryAfter)
                        attempt += 1
                        continue
                    }
                    if trackBreaker {
                        recordTransientFailure(
                            now: clock.nowUnix,
                            explicitCooldownSec: retryAfter.map { Int(ceil($0)) }
                        )
                    }
                    throw GeminiDecisionsError.rateLimited(
                        retryAfterSec: retryAfter.map { Int(ceil($0)) },
                        message: parsedError.message
                    )
                }

                // Transient server errors (500, 502, 503, 504).
                if [500, 502, 503, 504].contains(status) {
                    let retryAfter = Self.parseRetryAfterSeconds(from: http, now: clock.nowDate)
                    if let retryAfter, retryAfter > Self.maxInRequestRetryDelaySec {
                        if trackBreaker {
                            recordTransientFailure(now: clock.nowUnix, explicitCooldownSec: Int(ceil(retryAfter)))
                        }
                        throw GeminiDecisionsError.serviceUnavailable(
                            statusCode: status,
                            message: parsedError.message
                        )
                    }
                    if attempt + 1 < maxAttempts {
                        try await retryDelay(attempt, retryAfter)
                        attempt += 1
                        continue
                    }
                    if trackBreaker {
                        recordTransientFailure(now: clock.nowUnix)
                    }
                    throw GeminiDecisionsError.serviceUnavailable(
                        statusCode: status,
                        message: parsedError.message
                    )
                }

                throw GeminiDecisionsError.networkFailed("HTTP \(status): \(parsedError.message)")
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError {
                if urlError.code == .cancelled {
                    throw CancellationError()
                }
                if Self.isTransientURLError(urlError) && attempt + 1 < maxAttempts {
                    try await retryDelay(attempt, nil)
                    attempt += 1
                    continue
                }
                if trackBreaker && Self.isTransientURLError(urlError) {
                    recordTransientFailure(now: clock.nowUnix)
                }
                throw GeminiDecisionsError.networkFailed(
                    Self.redactSecret(urlError.localizedDescription, secret: apiKey)
                )
            } catch let err as GeminiDecisionsError {
                throw err
            }
        }

        throw GeminiDecisionsError.networkFailed("Exhausted Gemini Decisions request retries.")
    }

    // MARK: - Helpers

    private func parseAPIErrorMessage(from data: Data, secret: String) -> (status: String?, message: String) {
        if let envelope = try? JSONDecoder().decode(GeminiAPIErrorEnvelope.self, from: data),
           let body = envelope.error {
            let msg = body.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown API error"
            return (body.status, Self.redactSecret(msg, secret: secret))
        }
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return (nil, Self.redactSecret(String(raw.prefix(240)), secret: secret))
        }
        return (nil, "Unknown Gemini Decisions API error")
    }

    private static func isAPIKeyError(status: Int, detail: (status: String?, message: String)) -> Bool {
        if status == 401 || status == 403 {
            return true
        }
        if status == 400 {
            let upperStatus = (detail.status ?? "").uppercased()
            let upperMsg = detail.message.uppercased()
            return upperStatus.contains("UNAUTHENTICATED")
                || upperStatus.contains("PERMISSION_DENIED")
                || upperMsg.contains("API_KEY_INVALID")
                || upperMsg.contains("API KEY NOT VALID")
                || upperMsg.contains("INVALID API KEY")
        }
        return false
    }

    private static func isTransientURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut,
             .networkConnectionLost,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .resourceUnavailable,
             .badServerResponse:
            return true
        default:
            return false
        }
    }

    internal static func parseRetryAfterSeconds(from response: HTTPURLResponse, now: Date) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let seconds = Double(raw), seconds.isFinite, seconds > 0 {
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        if let targetDate = formatter.date(from: raw) {
            let delta = targetDate.timeIntervalSince(now)
            return delta > 0 ? delta : nil
        }
        return nil
    }

    internal static func redactSecret(_ text: String, secret: String) -> String {
        guard !secret.isEmpty else { return text }
        return text.replacingOccurrences(of: secret, with: "[REDACTED]")
    }

    internal static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
