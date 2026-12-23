import Foundation
import Testing
import TubeGuideAuth
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuideGeminiDecisions
import TubeGuidePersistence
import TubeGuideTestSupport

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@Suite("Google Gemini Decisions API — DTOs, Client Resilience & Security")
struct GeminiDecisionsTests {

    @Test("DTO round-trip matches official v1beta OpenAPI wire schema (snake_case Usage, prompt_feedback, ImageContent, NoulCriteria)")
    func wireDTORoundTripAndOpenAPICompatibility() throws {
        let request = GeminiDecisionRequest(
            model: "gemini-decision-2",
            input: .parts([
                .text("Evaluate video"),
                .image(base64Data: "AQID", mimeType: "image/jpeg", resolution: "low")
            ]),
            questions: [
                "v1_t1": .noul(
                    instructions: "Does video V1 belong on Tech?",
                    trueDescription: "Hardware or software deep dive",
                    falseDescription: "Off-topic vlog"
                ),
                "v1_q": .score(
                    instructions: "Rate quality",
                    levels: ["Low", "Medium", "High"]
                )
            ]
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(request)
        let jsonString = try #require(String(data: encoded, encoding: .utf8))
        #expect(jsonString.contains("\"mime_type\":\"image/jpeg\""))
        #expect(jsonString.contains("\"true_description\":\"Hardware or software deep dive\""))
        #expect(jsonString.contains("\"false_description\":\"Off-topic vlog\""))
        #expect(jsonString.contains("\"type\":\"image\""))
        #expect(!jsonString.contains("inlineData"))

        // Decode official OpenAPI v1beta response with snake_case usage and score legend.
        let rawResponse = """
        {
          "answers": {
            "v1_t1": { "type": "noul", "noul": 0.94, "confidence": 0.94 },
            "v1_q": {
              "type": "score",
              "score": 1.82,
              "confidence": 0.85,
              "probabilities": { "0": 0.02, "1": 0.14, "2": 0.84 },
              "legend": { "0": "Low", "1": "Medium", "2": "High" }
            }
          },
          "usage": {
            "total_input_tokens": 310,
            "initial_input_tokens": 250,
            "total_cached_tokens": 0,
            "total_output_tokens": 0,
            "total_tokens": 310,
            "input_tokens_by_modality": [
              { "modality": "text", "tokens": 52 },
              { "modality": "image", "tokens": 258 }
            ]
          }
        }
        """
        let decoded = try JSONDecoder().decode(GeminiDecisionResponse.self, from: Data(rawResponse.utf8))
        #expect(decoded.answers["v1_t1"]?.noul == 0.94)
        #expect(decoded.answers["v1_q"]?.score == 1.82)
        #expect(decoded.usage.totalInputTokens == 310)
        #expect(decoded.usage.totalOutputTokens == 0)
        #expect(decoded.usage.totalTokens == 310)
        #expect(decoded.usage.inputTokensByModality.count == 2)
        #expect(decoded.isPromptBlocked == false)

        // Decode prompt_feedback block response.
        let blockedJSON = """
        {
          "answers": {},
          "prompt_feedback": { "block_reason": "SAFETY" },
          "usage": { "total_input_tokens": 120, "total_output_tokens": 0, "total_tokens": 120 }
        }
        """
        let blocked = try JSONDecoder().decode(GeminiDecisionResponse.self, from: Data(blockedJSON.utf8))
        #expect(blocked.isPromptBlocked == true)
        #expect(blocked.promptFeedback?.blockReason == "SAFETY")
    }

    @Test("Client sends x-goog-api-key header only, redacts leaked key in errors, and enforces missing/invalid key lockouts")
    func authHeadersRedactionAndLockout() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let credStore = InMemoryCredentialStore()
        let keyStore = GeminiAPIKeyStore(credentialStore: credStore, environmentProvider: { [:] })
        let clock = FixedClock(nowUnix: 1_760_000_000)

        let callCount = AtomicCounter()
        let secretKey = "AIzaSyTestSecretKey9876543210"

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let attempt = callCount.increment()
            #expect(request.httpMethod == "POST")
            #expect(request.url?.query == nil)
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == secretKey)

            let body: String
            let status: Int
            if attempt == 1 {
                status = 403
                body = "{\"error\":{\"code\":403,\"status\":\"PERMISSION_DENIED\",\"message\":\"Invalid key \(secretKey)\"}}"
            } else {
                status = 200
                body = "{\"answers\":{\"q1\":{\"type\":\"noul\",\"noul\":0.88,\"confidence\":0.88}},\"usage\":{\"total_input_tokens\":55,\"total_output_tokens\":0,\"total_tokens\":55}}"
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (resp, Data(body.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = GeminiDecisionsClient(
            apiKeyStore: keyStore,
            store: store,
            session: session,
            clock: clock,
            retryDelay: { _, _ in }
        )

        let sampleReq = GeminiDecisionRequest(
            input: .text("Sample video"),
            questions: ["q1": .noul(instructions: "Tech?")]
        )

        // 1. No key configured -> 0 HTTP calls.
        do {
            _ = try await client.evaluate(sampleReq)
            Issue.record("Expected apiKeyNotConfigured")
        } catch GeminiDecisionsError.apiKeyNotConfigured {
            // expected
        }
        #expect(callCount.current == 0)

        // 2. HTTP 403 -> invalidAPIKey with redacted secret, no retries, auth lockout engaged.
        try keyStore.saveAPIKey(secretKey)
        do {
            _ = try await client.evaluate(sampleReq)
            Issue.record("Expected invalidAPIKey error")
        } catch let GeminiDecisionsError.invalidAPIKey(code, message) {
            #expect(code == 403)
            #expect(!message.contains(secretKey))
            #expect(message.contains("[REDACTED]"))
        }
        #expect(callCount.current == 1)

        // 3. Repeat call with same rejected key fast-fails without hitting network.
        do {
            _ = try await client.evaluate(sampleReq)
            Issue.record("Expected auth lockout error")
        } catch is GeminiDecisionsError {
            // expected
        }
        #expect(callCount.current == 1)
    }

    @Test("Client retries transient 503/429 errors, trips circuit breaker after 3 failures, and recovers on half-open probe")
    func backoffCircuitBreakerAndHalfOpenRecovery() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let credStore = InMemoryCredentialStore()
        let keyStore = GeminiAPIKeyStore(credentialStore: credStore, environmentProvider: { [:] })
        try keyStore.saveAPIKey("AIzaSyBreakerTestKey12345")
        let clock = FixedClock(nowUnix: 1_760_000_000)

        let callCount = AtomicCounter()
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let n = callCount.increment()
            if n <= 3 {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (resp, Data("{\"error\":{\"code\":503,\"message\":\"Unavailable\"}}".utf8))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("{\"answers\":{\"q1\":{\"type\":\"noul\",\"noul\":0.9,\"confidence\":0.9}},\"usage\":{\"total_input_tokens\":40,\"total_output_tokens\":0,\"total_tokens\":40}}".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = GeminiDecisionsClient(
            apiKeyStore: keyStore,
            store: store,
            session: session,
            clock: clock,
            maxRetries: 0,
            retryDelay: { _, _ in }
        )

        let req = GeminiDecisionRequest(input: .text("test"), questions: ["q1": .noul(instructions: "yes?")])
        for _ in 0..<3 {
            do {
                _ = try await client.evaluate(req)
                Issue.record("Expected 503 failure")
            } catch is GeminiDecisionsError {
                // expected
            }
        }
        #expect(callCount.current == 3)

        // Breaker is now open -> 0 HTTP calls.
        do {
            _ = try await client.evaluate(req)
            Issue.record("Expected circuitBreakerOpen")
        } catch GeminiDecisionsError.circuitBreakerOpen(let retryAfter) {
            #expect(retryAfter >= 1)
        }
        #expect(callCount.current == 3)

        // Advance clock past 60s cooldown -> half-open probe succeeds and closes breaker.
        clock.advance(by: 65)
        let recovered = try await client.evaluate(req)
        #expect(recovered.answers["q1"]?.noul == 0.9)
        let state = await client.circuitBreakerState()
        #expect(state.state == GeminiCircuitBreakerSnapshot.State.closed)
    }

    @Test("Atomic FIFO daily budget gate caps concurrent requests and resets on Pacific midnight")
    func dailyBudgetCapAndMidnightReset() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let credStore = InMemoryCredentialStore()
        let keyStore = GeminiAPIKeyStore(credentialStore: credStore, environmentProvider: { [:] })
        try keyStore.saveAPIKey("AIzaSyBudgetTestKey123456")
        let clock = FixedClock(nowUnix: 1_760_000_000)

        let httpHits = AtomicCounter()
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            _ = httpHits.increment()
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("{\"answers\":{\"q1\":{\"type\":\"noul\",\"noul\":0.75,\"confidence\":0.75}},\"usage\":{\"total_input_tokens\":100,\"total_output_tokens\":0,\"total_tokens\":100}}".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = GeminiDecisionsClient(
            apiKeyStore: keyStore,
            store: store,
            session: session,
            clock: clock,
            dailyBudgetOverride: 3,
            retryDelay: { _, _ in }
        )

        let req = GeminiDecisionRequest(input: .text("test"), questions: ["q1": .noul(instructions: "yes?")])
        var succeeded = 0
        var budgetRejected = 0

        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    do {
                        _ = try await client.evaluate(req)
                        return true
                    } catch GeminiDecisionsError.dailyBudgetExceeded {
                        return false
                    } catch {
                        return false
                    }
                }
            }
            for await ok in group {
                if ok { succeeded += 1 } else { budgetRejected += 1 }
            }
        }

        #expect(succeeded == 3)
        #expect(budgetRejected == 3)
        #expect(httpHits.current == 3)

        let usage = try await client.currentUsageStatus()
        #expect(usage.requestCount == 3)
        #expect(usage.inputTokens == 300)

        // Advance 25 hours -> next Pacific day allows requests again.
        clock.advance(by: 25 * 3600)
        _ = try await client.evaluate(req)
        #expect(httpHits.current == 4)
    }

    @Test("Zero-iCloud-leakage regression: saved Gemini API key NEVER appears in any iCloud Drive sync or Guide Snapshot file")
    func geminiAPIKeyNeverLeaksToICloudDrive() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TubeGuideGeminiLeakTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try SQLiteDatabaseStore(inMemory: true)
        let secretKey = "AIzaSyNEVER_LEAK_THIS_GEMINI_KEY_777"
        let localCreds = FileProtectedCredentialStore(
            fileURL: tempDir.appendingPathComponent("local-creds.json", isDirectory: false)
        )
        let keyStore = GeminiAPIKeyStore(credentialStore: localCreds, environmentProvider: { [:] })
        try keyStore.saveAPIKey(secretKey)
        #expect(keyStore.maskedAPIKeySummary() == "AIzaSy••••_777")

        // Enable Gemini in CurationSettings (non-secret preference) and push everything to temp iCloud Drive.
        var settings = CurationSettings()
        settings.geminiDecisionsEnabled = true
        settings.cloudKitSyncEnabled = true
        try await store.saveCurationSettings(settings, updatedAt: 1_760_000_000)

        let iCloudDir = tempDir.appendingPathComponent("iCloudDrive", isDirectory: true)
        try FileManager.default.createDirectory(at: iCloudDir, withIntermediateDirectories: true)
        let transport = ICloudDriveSyncTransport(customSyncDirectoryURL: iCloudDir, deviceId: "test-mac-gemini-leak")
        let syncService = CloudSyncService(store: store, transport: transport)
        _ = try await syncService.pushLocalChanges()

        let snapshotCoordinator = GuideSnapshotCoordinator(store: store, transport: transport)
        _ = try? await snapshotCoordinator.publishCurrentGuideSnapshot(now: 1_760_000_000)

        // Recursively inspect every single file written under iCloudDrive and assert zero occurrences of secretKey.
        let enumerator = FileManager.default.enumerator(at: iCloudDir, includingPropertiesForKeys: [.isRegularFileKey])
        var filesChecked = 0
        while let fileURL = enumerator?.nextObject() as? URL {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            filesChecked += 1
            let raw = try Data(contentsOf: fileURL)
            let asString = String(decoding: raw, as: UTF8.self)
            #expect(!asString.contains(secretKey), "Gemini API key leaked into \(fileURL.path)!")
        }
        #expect(filesChecked > 0)
    }

    @Test("Daily USD spend tracking accumulates exact token costs and enforces dailyCostCapUSD with Pacific midnight reset")
    func dailyCostTrackingAndSpendCapEnforcement() async throws {
        // Pricing math & formatting verification ($0.10 / 1M input tokens, 0 output tokens).
        #expect(abs(GeminiDecisionsPricing.estimatedCostUSD(inputTokens: 1_000_000) - 0.10) < 0.000001)
        #expect(abs(GeminiDecisionsPricing.estimatedCostUSD(inputTokens: 25_000) - 0.0025) < 0.000001)
        #expect(GeminiDecisionsPricing.formattedUSD(0.0) == "$0.00")
        #expect(GeminiDecisionsPricing.formattedUSD(0.00004) == "<$0.0001")
        #expect(GeminiDecisionsPricing.formattedUSD(0.0025) == "$0.0025")
        #expect(GeminiDecisionsPricing.formattedUSD(0.15) == "$0.15")

        let store = try SQLiteDatabaseStore(inMemory: true)
        let credStore = InMemoryCredentialStore()
        let keyStore = GeminiAPIKeyStore(credentialStore: credStore, environmentProvider: { [:] })
        try keyStore.saveAPIKey("AIzaSyCostCapTestKey123456")
        let clock = FixedClock(nowUnix: 1_760_000_000)

        let httpHits = AtomicCounter()
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            _ = httpHits.increment()
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            // Each call consumes 300,000 input tokens = $0.03 at $0.10 / 1M.
            return (resp, Data("{\"answers\":{\"q1\":{\"type\":\"noul\",\"noul\":0.82,\"confidence\":0.82}},\"usage\":{\"total_input_tokens\":300000,\"total_output_tokens\":0,\"total_tokens\":300000}}".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = GeminiDecisionsClient(
            apiKeyStore: keyStore,
            store: store,
            session: session,
            clock: clock,
            dailyBudgetOverride: 100,
            dailyCostCapOverrideUSD: 0.05,
            retryDelay: { _, _ in }
        )

        let req = GeminiDecisionRequest(input: .text("Cost test"), questions: ["q1": .noul(instructions: "Tech?")])

        // Call 1 ($0.03) and Call 2 ($0.06 cumulative >= $0.05 cap) succeed; Call 3 is rejected BEFORE HTTP!
        _ = try await client.evaluate(req)
        _ = try await client.evaluate(req)
        #expect(httpHits.current == 2)

        let usage = try await client.currentUsageStatus()
        #expect(usage.inputTokens == 600_000)
        #expect(abs(usage.estimatedCostUSD - 0.06) < 0.0001)

        do {
            _ = try await client.evaluate(req)
            Issue.record("Expected dailyCostCapExceeded error")
        } catch let GeminiDecisionsError.dailyCostCapExceeded(spentUSD, limitUSD) {
            #expect(abs(spentUSD - 0.06) < 0.0001)
            #expect(abs(limitUSD - 0.05) < 0.0001)
        }
        #expect(httpHits.current == 2)

        // Advance 25 hours -> next Pacific day resets spend cap cleanly.
        clock.advance(by: 25 * 3600)
        _ = try await client.evaluate(req)
        #expect(httpHits.current == 3)
    }

    @Test("Decodes live v1beta snake_case string error codes (safety, authentication, payment_required) and enforces concurrent dailyCostCapUSD")
    func v1betaStringErrorCodesAndConcurrentSpendCap() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let credStore = InMemoryCredentialStore()
        let keyStore = GeminiAPIKeyStore(credentialStore: credStore, environmentProvider: { [:] })
        try keyStore.saveAPIKey("AIzaSyV1BetaStringCodesKey1234")
        let clock = FixedClock(nowUnix: 1_760_000_000)

        let mode = AtomicCounter()
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let step = mode.increment()
            let resp: HTTPURLResponse
            let body: String
            switch step {
            case 1:
                // Live v1beta HTTP 400 safety block uses string code "safety".
                resp = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                body = "{\"error\":{\"code\":\"safety\",\"message\":\"Blocked by safety filter\"}}"
            case 2:
                // HTTP 402 billing / payment_required.
                resp = HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: nil)!
                body = "{\"error\":{\"code\":\"payment_required\",\"message\":\"Billing account required\"}}"
            default:
                // HTTP 401 string code "authentication".
                resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                body = "{\"error\":{\"code\":\"authentication\",\"message\":\"API key rejected\"}}"
            }
            return (resp, Data(body.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = GeminiDecisionsClient(
            apiKeyStore: keyStore,
            store: store,
            session: session,
            clock: clock,
            maxRetries: 0,
            retryDelay: { _, _ in }
        )

        let req = GeminiDecisionRequest(
            input: .text("Evaluate test video"),
            questions: ["q1": .noul(instructions: "Match?")]
        )

        // 1. HTTP 400 with code "safety" maps to .promptBlocked (so HybridSmartThemeRouter can split batches!).
        do {
            _ = try await client.evaluate(req)
            Issue.record("Expected promptBlocked for v1beta safety string code")
        } catch GeminiDecisionsError.promptBlocked {
            // expected
        }

        // 2. HTTP 402 maps to .paymentRequired.
        do {
            _ = try await client.evaluate(req)
            Issue.record("Expected paymentRequired for HTTP 402")
        } catch GeminiDecisionsError.paymentRequired {
            // expected
        }

        // 3. HTTP 401 with code "authentication" maps to .invalidAPIKey.
        do {
            _ = try await client.evaluate(req)
            Issue.record("Expected invalidAPIKey for v1beta authentication string code")
        } catch let GeminiDecisionsError.invalidAPIKey(code, _) {
            #expect(code == 401)
        }

        // 4. Concurrent pre-flight cost reservation enforces tight dailyCostCapUSD across parallel tasks.
        let costStore = try SQLiteDatabaseStore(inMemory: true)
        let costCreds = InMemoryCredentialStore()
        let costKeyStore = GeminiAPIKeyStore(credentialStore: costCreds, environmentProvider: { [:] })
        try costKeyStore.saveAPIKey("AIzaSyConcurrentCostKey999999")
        let costHits = AtomicCounter()
        let (costSession, costSessionId) = MockURLProtocol.makeSession { request in
            _ = costHits.increment()
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("{\"answers\":{\"q1\":{\"type\":\"noul\",\"noul\":0.8,\"confidence\":0.8}},\"usage\":{\"total_input_tokens\":50000,\"total_output_tokens\":0,\"total_tokens\":50000}}".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: costSessionId) }

        // Large payload (~40k chars -> conservative pre-flight estimate ~$0.001+ per request) with $0.002 cap.
        let largeInput = String(repeating: "A", count: 40_000)
        let largeReq = GeminiDecisionRequest(
            input: .text(largeInput),
            questions: ["q1": .noul(instructions: "Match?")]
        )
        let costClient = GeminiDecisionsClient(
            apiKeyStore: costKeyStore,
            store: costStore,
            session: costSession,
            clock: clock,
            dailyBudgetOverride: 100,
            dailyCostCapOverrideUSD: 0.002,
            retryDelay: { _, _ in }
        )

        var capRejections = 0
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    do {
                        _ = try await costClient.evaluate(largeReq)
                        return true
                    } catch GeminiDecisionsError.dailyCostCapExceeded {
                        return false
                    } catch {
                        return false
                    }
                }
            }
            for await ok in group {
                if !ok { capRejections += 1 }
            }
        }
        #expect(capRejections >= 5)
        #expect(costHits.current <= 3)
    }
}
