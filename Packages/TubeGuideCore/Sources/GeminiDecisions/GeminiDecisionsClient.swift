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
/// - Actor-serialized cancellable FIFO daily request & estimated USD spend cap gate (`America/Los_Angeles` midnight reset)
/// - Official v1beta snake_case error decoding (HTTP 400 safety block mapping, HTTP 402 payment required)
/// - Exponential backoff + `Retry-After` handling on HTTP 429/503 & transient `URLError`
/// - Epoch-guarded half-open circuit breaker + per-key auth failure lockout
public actor GeminiDecisionsClient: GeminiDecisionsClienting {
    public static let defaultEndpointURL = URL(string: ConfigConstants.geminiDecisionsEndpointURL)!
    public static let quotaTimeZoneIdentifier = "America/Los_Angeles"
    public static let maxInRequestRetryDelaySec: TimeInterval = 10.0
    public static let maxCircuitBreakerCooldownSec: Int = 300
    public static let transientFailureTripThreshold: Int = 3

    private static let safetyErrorCodes: Set<String> = [
        "safety",
        "prohibited_content",
        "blocklist",
        "image_safety",
        "content_blocked",
        "recitation",
        "spii",
        "language"
    ]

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

    /// Decodes both official Interactions/Decisions v1beta string error codes (`"safety"`, `"authentication"`,
    /// `"rate_limit_exceeded"`, etc.) and legacy numeric codes (`403`, `503`).
    private struct GeminiAPIErrorEnvelope: Decodable {
        enum CodeValue: Decodable {
            case string(String)
            case int(Int)

            init(from decoder: Decoder) throws {
                let single = try decoder.singleValueContainer()
                if let str = try? single.decode(String.self) {
                    self = .string(str)
                    return
                }
                if let num = try? single.decode(Int.self) {
                    self = .int(num)
                    return
                }
                throw DecodingError.typeMismatch(
                    String.self,
                    .init(codingPath: decoder.codingPath, debugDescription: "Expected String or Int error code.")
                )
            }

            var stringValue: String {
                switch self {
                case .string(let value): return value
                case .int(let value): return String(value)
                }
            }
        }

        struct ErrorBody: Decodable {
            let code: CodeValue?
            let message: String?
            let status: String?
        }

        let error: ErrorBody?
    }

    private struct BudgetGateWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct BudgetReservation {
        let dateKey: String
        let reservedCostUSD: Double
    }

    private let apiKeyStore: any GeminiAPIKeyStoring
    private let store: any DatabaseStore
    private let session: URLSession
    private let clock: any ClockProviding
    private let endpointURL: URL
    private let timeoutInterval: TimeInterval
    private let maxRetries: Int
    private let dailyBudgetOverride: Int?
    private let dailyCostCapOverrideUSD: Double?
    private let retryDelay: @Sendable (Int, TimeInterval?) async throws -> Void
    private let jitterFactor: @Sendable () -> Double

    // Actor-serialized cancellable FIFO gate for atomic daily request + USD spend reservation & commit.
    private var isBudgetGateActive: Bool = false
    private var budgetGateWaiters: [BudgetGateWaiter] = []
    private var reservedRequestsByDate: [String: Int] = [:]
    private var reservedCostUSDByDate: [String: Double] = [:]

    // Epoch-guarded circuit breaker & auth lockout state.
    private var breakerEpoch: UInt64 = 0
    private var consecutiveTransientFailures: Int = 0
    private var breakerTripCount: Int = 0
    private var breakerOpenUntilUnix: Int?
    private var activeHalfOpenProbeId: UUID?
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
        dailyCostCapOverrideUSD: Double? = nil,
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
        self.dailyCostCapOverrideUSD = dailyCostCapOverrideUSD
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
        if activeHalfOpenProbeId != nil {
            state = .halfOpen
        } else if let openUntil = breakerOpenUntilUnix {
            state = now < openUntil ? .open : .halfOpen
        } else {
            state = .closed
        }

        // Only report an auth failure lockout if it still matches the currently saved key.
        var activeAuthFailureFingerprint: String? = nil
        if let failedFingerprint = authFailureKeyFingerprint,
           let rawKey = try? apiKeyStore.loadAPIKey(),
           let currentKey = try? validateCandidateKeyFormat(rawKey),
           Self.sha256Hex(currentKey) == failedFingerprint {
            activeAuthFailureFingerprint = failedFingerprint
        }

        return GeminiCircuitBreakerSnapshot(
            state: state,
            openUntilUnix: breakerOpenUntilUnix,
            consecutiveFailures: consecutiveTransientFailures,
            authFailureKeyFingerprint: activeAuthFailureFingerprint
        )
    }

    public func resetCircuitBreaker() async {
        breakerEpoch &+= 1
        consecutiveTransientFailures = 0
        breakerTripCount = 0
        breakerOpenUntilUnix = nil
        activeHalfOpenProbeId = nil
        authFailureKeyFingerprint = nil
    }

    /// Tests a candidate API key with a tiny 1-question `noul` request without saving it or charging daily budget.
    public func validateAPIKey(_ candidateKey: String, model: String = ConfigConstants.geminiDefaultModel) async throws -> GeminiDecisionUsage {
        try Self.validateEndpointURL(endpointURL)
        let key = try validateCandidateKeyFormat(candidateKey)
        let trimmedModel = Self.normalizeModelIdentifier(model)
        let targetModel = trimmedModel.isEmpty ? ConfigConstants.geminiDefaultModel : trimmedModel
        let probe = GeminiDecisionRequest(
            model: targetModel,
            input: .text("TubeGuide API connectivity check: a short tutorial on Swift programming."),
            questions: [
                "ok": .noul(instructions: "Is this about Swift programming?")
            ]
        )
        let callEpoch = breakerEpoch
        let response = try await executeHTTPWithRetry(
            requestBody: probe,
            apiKey: key,
            keyFingerprint: Self.sha256Hex(key),
            callEpoch: callEpoch,
            allowRetries: false,
            trackBreaker: false
        )
        if let fingerprint = authFailureKeyFingerprint, fingerprint == Self.sha256Hex(key) {
            authFailureKeyFingerprint = nil
        }
        return response.usage
    }

    /// Evaluates a `GeminiDecisionRequest` enforcing HTTPS transport, daily request & USD spend caps,
    /// retries, and epoch-guarded circuit breaker.
    public func evaluate(_ request: GeminiDecisionRequest) async throws -> GeminiDecisionResponse {
        try Task.checkCancellation()
        try Self.validateEndpointURL(endpointURL)
        let normalizedRequest = try validateAndNormalizeRequest(request)

        guard let rawKey = try? apiKeyStore.loadAPIKey(),
              let apiKey = try? validateCandidateKeyFormat(rawKey) else {
            throw GeminiDecisionsError.apiKeyNotConfigured
        }

        let keyFingerprint = Self.sha256Hex(apiKey)
        try checkAuthLockout(for: keyFingerprint)

        let callEpoch = breakerEpoch
        let probeId = try acquireBreakerPermission(now: clock.nowUnix)
        var didReleaseProbe = false
        func releaseProbeIfNeeded() {
            if let probeId, !didReleaseProbe {
                if activeHalfOpenProbeId == probeId {
                    activeHalfOpenProbeId = nil
                }
                didReleaseProbe = true
            }
        }
        defer { releaseProbeIfNeeded() }

        let dateKey = Self.quotaDateKey(for: clock.nowDate)
        let estimatedCallCostUSD = Self.estimateConservativeCallCostUSD(for: normalizedRequest)
        let reservation = try await reserveDailyBudgetSlot(
            dateKey: dateKey,
            estimatedCallCostUSD: estimatedCallCostUSD
        )
        var budgetCommitted = false
        defer {
            if !budgetCommitted {
                releaseDailyBudgetReservation(reservation)
            }
        }

        // Re-check auth lockout & breaker state after awaiting the budget gate.
        try checkAuthLockout(for: keyFingerprint)
        if probeId == nil, let openUntil = breakerOpenUntilUnix, clock.nowUnix < openUntil {
            throw GeminiDecisionsError.circuitBreakerOpen(retryAfterSec: max(1, openUntil - clock.nowUnix))
        }

        do {
            let response = try await executeHTTPWithRetry(
                requestBody: normalizedRequest,
                apiKey: apiKey,
                keyFingerprint: keyFingerprint,
                callEpoch: callEpoch,
                allowRetries: true,
                trackBreaker: true
            )

            // Success closes any half-open/transient breaker state only if epoch wasn't reset mid-flight.
            if breakerEpoch == callEpoch {
                consecutiveTransientFailures = 0
                breakerTripCount = 0
                breakerOpenUntilUnix = nil
            }
            releaseProbeIfNeeded()

            // Commit actual usage & USD cost atomically inside `budgetGate` alongside releasing the reservation
            // so concurrent callers never observe double-counted or un-committed budget state.
            let callCostUSD = GeminiDecisionsPricing.estimatedCostUSD(
                inputTokens: response.usage.totalInputTokens,
                model: normalizedRequest.model
            )
            await commitAndReleaseBudgetReservation(
                reservation,
                inputTokens: response.usage.totalInputTokens,
                cachedTokens: response.usage.totalCachedTokens,
                actualCostUSD: callCostUSD,
                updatedAt: clock.nowUnix
            )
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
                recordAuthFailureIfKeyCurrent(keyFingerprint: keyFingerprint, callEpoch: callEpoch)
            }
            if case .promptBlocked = err {
                // Input policy block (HTTP 200 or HTTP 400 safety) does not trip transient failure breaker.
                throw err
            }
            _ = try? await store.recordGeminiUsage(
                dateKey: reservation.dateKey,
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
            _ = try? await store.recordGeminiUsage(
                dateKey: reservation.dateKey,
                requestDelta: 0,
                candidatesDelta: 0,
                inputTokensDelta: 0,
                cachedTokensDelta: 0,
                cacheHitsDelta: 0,
                errorsDelta: 1,
                updatedAt: clock.nowUnix
            )
            throw GeminiDecisionsError.networkFailed(Self.redactSecret(error.localizedDescription, secret: apiKey))
        }
    }

    // MARK: - Request Validation & Pre-Flight Cost Estimation

    private static func normalizeModelIdentifier(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("models/") {
            trimmed = String(trimmed.dropFirst("models/".count))
        }
        return trimmed
    }

    private func validateAndNormalizeRequest(_ request: GeminiDecisionRequest) throws -> GeminiDecisionRequest {
        let model = Self.normalizeModelIdentifier(request.model)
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

        for (qid, question) in request.questions {
            guard !qid.isEmpty, qid.count <= 64, Self.isValidQuestionKey(qid) else {
                throw GeminiDecisionsError.invalidRequest(
                    "Invalid Gemini question key '\(qid)' (must match [A-Za-z0-9_-]{1,64})."
                )
            }
            guard !question.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw GeminiDecisionsError.invalidRequest("Question '\(qid)' instructions cannot be empty.")
            }
            switch question.type {
            case .noul:
                break
            case .choice:
                if case .choice(let options) = question.criteria {
                    guard options.count >= 2 && options.count <= 255 else {
                        throw GeminiDecisionsError.invalidRequest("Choice question '\(qid)' must have 2–255 options.")
                    }
                } else {
                    throw GeminiDecisionsError.invalidRequest("Choice question '\(qid)' requires choice criteria.")
                }
            case .score:
                if case .score(let levels) = question.criteria {
                    guard levels.count >= 2 && levels.count <= 255 else {
                        throw GeminiDecisionsError.invalidRequest("Score question '\(qid)' must have 2–255 levels.")
                    }
                } else {
                    throw GeminiDecisionsError.invalidRequest("Score question '\(qid)' requires score levels.")
                }
            }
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
            for part in parts {
                if part.type == "image" {
                    let hasData = !(part.data?.isEmpty ?? true)
                    let hasURI = !(part.uri?.isEmpty ?? true)
                    guard hasData || hasURI else {
                        throw GeminiDecisionsError.invalidRequest("Image input part must include data or uri.")
                    }
                    guard let mime = part.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines), !mime.isEmpty else {
                        throw GeminiDecisionsError.invalidRequest("Image input part must specify mime_type.")
                    }
                }
            }
        }

        var normalized = request
        normalized.model = model
        return normalized
    }

    private static func isValidQuestionKey(_ key: String) -> Bool {
        for scalar in key.unicodeScalars {
            let v = scalar.value
            let isValid = (0x41...0x5A).contains(v)
                || (0x61...0x7A).contains(v)
                || (0x30...0x39).contains(v)
                || v == 0x5F // '_'
                || v == 0x2D // '-'
            if !isValid { return false }
        }
        return true
    }

    /// Conservative pre-flight USD estimate used strictly for concurrent in-flight cost reservation
    /// (actual billing is reconciled from `response.usage.totalInputTokens`).
    internal static func estimateConservativeCallCostUSD(for request: GeminiDecisionRequest) -> Double {
        var textBytes = 0
        var imageCount = 0

        switch request.input {
        case .text(let value):
            textBytes += value.utf8.count
        case .parts(let parts):
            for part in parts {
                if let text = part.text {
                    textBytes += text.utf8.count
                }
                if part.type == "image" {
                    imageCount += 1
                }
            }
        }

        for (_, question) in request.questions {
            textBytes += question.instructions.utf8.count + 24
            if let criteria = question.criteria {
                switch criteria {
                case .noul(let c):
                    textBytes += (c.trueDescription?.utf8.count ?? 0) + (c.falseDescription?.utf8.count ?? 0)
                case .choice(let opts):
                    for (k, v) in opts {
                        textBytes += k.utf8.count + v.utf8.count + 8
                    }
                case .score(let levels):
                    for level in levels {
                        textBytes += level.utf8.count + 4
                    }
                }
            }
        }

        let estimatedTokens = max(100, (textBytes / 3) + (imageCount * 300))
        return max(0.00005, GeminiDecisionsPricing.estimatedCostUSD(inputTokens: estimatedTokens, model: request.model))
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

    // MARK: - Cancellable FIFO Daily Budget & Spend Cap Gate

    private func acquireBudgetGate() async throws {
        try Task.checkCancellation()
        if !isBudgetGateActive {
            isBudgetGateActive = true
            return
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                budgetGateWaiters.append(BudgetGateWaiter(id: waiterId, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelBudgetGateWaiter(id: waiterId) }
        }
    }

    private func cancelBudgetGateWaiter(id: UUID) {
        if let idx = budgetGateWaiters.firstIndex(where: { $0.id == id }) {
            let removed = budgetGateWaiters.remove(at: idx)
            removed.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseBudgetGate() {
        if !budgetGateWaiters.isEmpty {
            let next = budgetGateWaiters.removeFirst()
            next.continuation.resume()
        } else {
            isBudgetGateActive = false
        }
    }

    private func reserveDailyBudgetSlot(
        dateKey: String,
        estimatedCallCostUSD: Double
    ) async throws -> BudgetReservation {
        try await acquireBudgetGate()
        defer { releaseBudgetGate() }
        try Task.checkCancellation()

        // Fail CLOSED on persistence errors so a transient SQLITE_BUSY can never reset daily spend to $0.
        let requestCap: Int
        let costCapUSD: Double
        if let budgetOverride = dailyBudgetOverride, let costOverride = dailyCostCapOverrideUSD {
            requestCap = max(0, budgetOverride)
            costCapUSD = max(0.0, costOverride)
        } else {
            let settings: CurationSettings
            do {
                settings = try await store.fetchCurationSettings()
            } catch {
                throw GeminiDecisionsError.serviceUnavailable(
                    statusCode: 503,
                    message: "Could not verify daily Gemini budget settings: \(error.localizedDescription)"
                )
            }
            requestCap = dailyBudgetOverride.map { max(0, $0) } ?? settings.geminiDailyRequestBudget
            costCapUSD = dailyCostCapOverrideUSD.map { max(0.0, $0) } ?? settings.geminiDailyCostCapUSD
        }

        let currentUsage: GeminiDailyUsage
        do {
            currentUsage = try await store.fetchGeminiDailyUsage(dateKey: dateKey)
        } catch {
            throw GeminiDecisionsError.serviceUnavailable(
                statusCode: 503,
                message: "Could not read daily Gemini usage ledger: \(error.localizedDescription)"
            )
        }
        try Task.checkCancellation()

        let reservedReqs = reservedRequestsByDate[dateKey, default: 0]
        let effectiveUsedReqs = currentUsage.requestCount + reservedReqs
        if effectiveUsedReqs + 1 > requestCap {
            throw GeminiDecisionsError.dailyBudgetExceeded(used: effectiveUsedReqs, limit: requestCap)
        }

        let reservedCost = reservedCostUSDByDate[dateKey, default: 0.0]
        let effectiveSpentUSD = currentUsage.effectiveEstimatedCostUSD + reservedCost
        if costCapUSD > 0 {
            if effectiveSpentUSD >= costCapUSD {
                throw GeminiDecisionsError.dailyCostCapExceeded(
                    spentUSD: effectiveSpentUSD,
                    limitUSD: costCapUSD
                )
            }
            // Reject concurrent bursts whose combined pre-flight estimates exceed the cap once at least 1 call is in-flight/committed.
            if (effectiveUsedReqs > 0) && (effectiveSpentUSD + estimatedCallCostUSD > costCapUSD) {
                throw GeminiDecisionsError.dailyCostCapExceeded(
                    spentUSD: effectiveSpentUSD,
                    limitUSD: costCapUSD
                )
            }
        }

        reservedRequestsByDate[dateKey] = reservedReqs + 1
        reservedCostUSDByDate[dateKey] = reservedCost + estimatedCallCostUSD
        return BudgetReservation(dateKey: dateKey, reservedCostUSD: estimatedCallCostUSD)
    }

    private func releaseDailyBudgetReservation(_ reservation: BudgetReservation) {
        let currentReqs = reservedRequestsByDate[reservation.dateKey, default: 0]
        if currentReqs <= 1 {
            reservedRequestsByDate.removeValue(forKey: reservation.dateKey)
            reservedCostUSDByDate.removeValue(forKey: reservation.dateKey)
        } else {
            reservedRequestsByDate[reservation.dateKey] = currentReqs - 1
            let remainingCost = max(0.0, reservedCostUSDByDate[reservation.dateKey, default: 0.0] - reservation.reservedCostUSD)
            reservedCostUSDByDate[reservation.dateKey] = remainingCost
        }
    }

    private func commitAndReleaseBudgetReservation(
        _ reservation: BudgetReservation,
        inputTokens: Int,
        cachedTokens: Int,
        actualCostUSD: Double,
        updatedAt: Int
    ) async {
        // Run commit + release inside budgetGate (ignoring outer task cancellation so committed spend is recorded).
        if !isBudgetGateActive {
            isBudgetGateActive = true
        } else {
            let waiterId = UUID()
            _ = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                budgetGateWaiters.append(BudgetGateWaiter(id: waiterId, continuation: continuation))
            }
        }
        defer { releaseBudgetGate() }

        _ = try? await store.recordGeminiUsage(
            dateKey: reservation.dateKey,
            requestDelta: 1,
            candidatesDelta: 0,
            inputTokensDelta: inputTokens,
            cachedTokensDelta: cachedTokens,
            cacheHitsDelta: 0,
            errorsDelta: 0,
            estimatedCostUSDDelta: actualCostUSD,
            updatedAt: updatedAt
        )
        releaseDailyBudgetReservation(reservation)
    }

    // MARK: - Epoch-Guarded Circuit Breaker & Auth Lockout

    private func checkAuthLockout(for keyFingerprint: String) throws {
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
    }

    private func recordAuthFailureIfKeyCurrent(keyFingerprint: String, callEpoch: UInt64) {
        guard breakerEpoch == callEpoch else { return }
        if let rawKey = try? apiKeyStore.loadAPIKey(),
           let currentKey = try? validateCandidateKeyFormat(rawKey),
           Self.sha256Hex(currentKey) == keyFingerprint {
            authFailureKeyFingerprint = keyFingerprint
        }
    }

    private func acquireBreakerPermission(now: Int) throws -> UUID? {
        if activeHalfOpenProbeId != nil {
            throw GeminiDecisionsError.circuitBreakerOpen(retryAfterSec: 1)
        }
        if let openUntil = breakerOpenUntilUnix {
            if now < openUntil {
                throw GeminiDecisionsError.circuitBreakerOpen(retryAfterSec: max(1, openUntil - now))
            }
            // Cooldown elapsed: allow a single half-open probe identified by UUID.
            let probeId = UUID()
            activeHalfOpenProbeId = probeId
            return probeId
        }
        return nil
    }

    private func recordTransientFailure(now: Int, callEpoch: UInt64, explicitCooldownSec: Int? = nil) {
        guard breakerEpoch == callEpoch else { return }
        if let explicitCooldownSec, explicitCooldownSec > 0 {
            let capped = min(Self.maxCircuitBreakerCooldownSec, explicitCooldownSec)
            breakerTripCount = min(breakerTripCount + 1, 4)
            breakerOpenUntilUnix = now + capped
            consecutiveTransientFailures = max(consecutiveTransientFailures + 1, Self.transientFailureTripThreshold)
            return
        }
        consecutiveTransientFailures += 1
        if consecutiveTransientFailures >= Self.transientFailureTripThreshold || activeHalfOpenProbeId != nil {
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
        keyFingerprint: String,
        callEpoch: UInt64,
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
            if trackBreaker && attempt > 0 {
                try checkAuthLockout(for: keyFingerprint)
                if let openUntil = breakerOpenUntilUnix, clock.nowUnix < openUntil {
                    throw GeminiDecisionsError.circuitBreakerOpen(retryAfterSec: max(1, openUntil - clock.nowUnix))
                }
            }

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
                let normalizedCode = parsedError.code?.lowercased()

                // Auth rejections: never retry.
                if status == 401 || status == 403 || Self.isAPIKeyError(status: status, detail: parsedError) {
                    throw GeminiDecisionsError.invalidAPIKey(
                        statusCode: status,
                        message: parsedError.message
                    )
                }

                // Payment / prepay balance depleted (HTTP 402): never retry, abort run.
                if status == 402 || normalizedCode == "payment_required" {
                    throw GeminiDecisionsError.paymentRequired(message: parsedError.message)
                }

                // Official Decisions API v1beta HTTP 400 input safety block -> `.promptBlocked` so multi-video batches isolate cleanly.
                if status == 400, let normalizedCode, Self.safetyErrorCodes.contains(normalizedCode) {
                    throw GeminiDecisionsError.promptBlocked(reason: normalizedCode)
                }

                // Non-retryable client errors.
                if status == 400 || status == 404 || status == 413 || status == 422 {
                    let codePrefix = normalizedCode.map { "[\($0)] " } ?? ""
                    throw GeminiDecisionsError.invalidRequest("HTTP \(status): \(codePrefix)\(parsedError.message)")
                }

                // Rate limit (HTTP 429).
                if status == 429 {
                    let retryAfter = Self.parseRetryAfterSeconds(from: http, now: clock.nowDate)
                    if let retryAfter, retryAfter > Self.maxInRequestRetryDelaySec {
                        if trackBreaker {
                            recordTransientFailure(now: clock.nowUnix, callEpoch: callEpoch, explicitCooldownSec: Int(ceil(retryAfter)))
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
                            callEpoch: callEpoch,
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
                            recordTransientFailure(now: clock.nowUnix, callEpoch: callEpoch, explicitCooldownSec: Int(ceil(retryAfter)))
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
                        recordTransientFailure(now: clock.nowUnix, callEpoch: callEpoch)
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
                    recordTransientFailure(now: clock.nowUnix, callEpoch: callEpoch)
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

    private func parseAPIErrorMessage(from data: Data, secret: String) -> (code: String?, status: String?, message: String) {
        if let envelope = try? JSONDecoder().decode(GeminiAPIErrorEnvelope.self, from: data),
           let body = envelope.error {
            let msg = body.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown API error"
            return (body.code?.stringValue, body.status, Self.redactSecret(msg, secret: secret))
        }
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return (nil, nil, Self.redactSecret(String(raw.prefix(240)), secret: secret))
        }
        return (nil, nil, "Unknown Gemini Decisions API error")
    }

    private static func isAPIKeyError(status: Int, detail: (code: String?, status: String?, message: String)) -> Bool {
        if status == 401 || status == 403 {
            return true
        }
        let lowerCode = (detail.code ?? "").lowercased()
        if lowerCode == "authentication" || lowerCode == "permission_denied" || lowerCode == "unauthenticated" {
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
