import Foundation
import Testing
import TubeGuideDomain
import TubeGuideSponsorBlock
import TubeGuideTestSupport

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func update(_ transform: (inout Value) -> Void) {
        lock.lock()
        transform(&storage)
        lock.unlock()
    }
}

@Suite("SponsorBlock Client")
struct SponsorBlockTests {
    // MARK: - Hash Prefix

    @Test("SHA-256 4-hex prefix matches known digests with lowercase zero-padding")
    func hashPrefixMatchesKnownSHA256Vectors() {
        // Verified via `shasum -a 256`
        #expect(SponsorBlockClient.hashPrefix(for: "dQw4w9WgXcQ") == "5f6b")
        #expect(SponsorBlockClient.hashPrefix(for: "jNQXAC9IVRw") == "6745")
        #expect(SponsorBlockClient.hashPrefix(for: "abc") == "ba78")
        // Leading zero bytes / nibbles must stay 4 zero-padded lowercase hex chars
        #expect(SponsorBlockClient.hashPrefix(for: "vid_0000212") == "00f3")
        #expect(SponsorBlockClient.hashPrefix(for: "vid_0000020") == "08f5")

        let prefix = SponsorBlockClient.hashPrefix(for: "dQw4w9WgXcQ")
        #expect(prefix.count == 4)
        #expect(prefix == prefix.lowercased())
    }

    // MARK: - Request Construction & Defaults

    @Test("Default configuration uses SponsorBlock API base URL, 6000ms timeout, and bounded retries")
    func defaultConfigurationMatchesSpec() {
        let client = SponsorBlockClient()
        #expect(client.baseURL.absoluteString == "https://sponsor.ajay.app/api/skipSegments")
        #expect(client.timeoutInterval == 6.0)
        #expect(client.maxRetries == 2)
    }

    @Test("Request uses hash prefix path, percent-encoded categories JSON, and never sends plaintext videoId")
    func requestURLUsesHashPrefixAndEncodedCategories() async throws {
        let capturedRequest = LockedBox<URLRequest?>(nil)
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            capturedRequest.update { $0 = request }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data("[]".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let customBase = try #require(URL(string: "https://mock.sponsorblock.test/api/skipSegments/"))
        let client = SponsorBlockClient(session: session, baseURL: customBase, timeoutInterval: 1.5)
        let videoId = "dQw4w9WgXcQ"

        let result = try await client.fetchSegments(
            videoId: videoId,
            categories: [.sponsor, .musicOfftopic, .sponsor, .selfpromo]
        )
        #expect(result.isEmpty)

        let request = try #require(capturedRequest.get())
        let url = try #require(request.url)

        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 1.5)
        #expect(url.path == "/api/skipSegments/5f6b")
        #expect(!url.absoluteString.contains(videoId))

        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let categoriesQuery = try #require(components.queryItems?.first(where: { $0.name == "categories" })?.value)
        let decodedCategories = try JSONDecoder().decode([String].self, from: Data(categoriesQuery.utf8))
        #expect(decodedCategories == ["sponsor", "music_offtopic", "selfpromo"])

        let actionTypesQuery = try #require(components.queryItems?.first(where: { $0.name == "actionTypes" })?.value)
        let decodedActionTypes = try JSONDecoder().decode([String].self, from: Data(actionTypesQuery.utf8))
        #expect(decodedActionTypes == ["skip", "mute", "full"])
    }

    @Test("Request includes skip, mute, and full actionTypes and parses full and mute segments cleanly")
    func requestIncludesActionTypesAndDecodesMuteAndFullSegments() async throws {
        let targetVideoId = "dQw4w9WgXcQ"
        let capturedURL = LockedBox<URL?>(nil)
        let payload = """
        [
          {
            "videoID": "\(targetVideoId)",
            "segments": [
              {
                "UUID": "seg-full-1",
                "category": "sponsor",
                "actionType": "full",
                "segment": [0.0, 0.0],
                "votes": 14
              },
              {
                "UUID": "seg-mute-1",
                "category": "selfpromo",
                "actionType": "mute",
                "segment": [40.0, 55.0],
                "votes": 8
              }
            ]
          }
        ]
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            capturedURL.update { $0 = request.url }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session)
        let segments = try await client.fetchSegments(videoId: targetVideoId, categories: [.sponsor, .selfpromo])

        let url = try #require(capturedURL.get())
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let actionTypesRaw = try #require(components.queryItems?.first(where: { $0.name == "actionTypes" })?.value)
        let actionTypes = try JSONDecoder().decode([String].self, from: Data(actionTypesRaw.utf8))
        #expect(actionTypes == ["skip", "mute", "full"])

        #expect(segments.count == 2)
        #expect(segments[0].segmentUUID == "seg-full-1")
        #expect(segments[0].actionType == .full)
        #expect(segments[1].segmentUUID == "seg-mute-1")
        #expect(segments[1].actionType == .mute)
    }

    // MARK: - Prefix Collision & Parsing

    @Test("Prefix collision response filters strictly to target videoId and sorts segments by startSec")
    func prefixCollisionFiltersToTargetVideoIdAndSorts() async throws {
        let targetVideoId = "dQw4w9WgXcQ"
        let payload = """
        [
          {
            "videoID": "colliding_video_A",
            "segments": [
              {
                "UUID": "other-a-1",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [5.0, 25.0],
                "votes": 10
              }
            ]
          },
          {
            "videoID": "\(targetVideoId)",
            "segments": [
              {
                "UUID": "seg-outro",
                "category": "outro",
                "actionType": "skip",
                "segment": [190.5, 212.0],
                "votes": 7
              },
              {
                "UUID": "seg-sponsor",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [12.25, 48.75],
                "votes": 42
              },
              {
                "UUID": "seg-mute",
                "category": "selfpromo",
                "actionType": "mute",
                "segment": [100.0, 115.0],
                "votes": 3
              }
            ]
          },
          {
            "videoID": "colliding_video_B",
            "segments": [
              {
                "UUID": "other-b-1",
                "category": "intro",
                "actionType": "skip",
                "segment": [0.0, 10.0],
                "votes": 1
              }
            ]
          }
        ]
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session)
        let segments = try await client.fetchSegments(
            videoId: targetVideoId,
            categories: [.sponsor, .outro, .selfpromo]
        )

        #expect(segments.count == 3)
        #expect(segments.allSatisfy { $0.videoId == targetVideoId })
        #expect(segments.map(\.segmentUUID) == ["seg-sponsor", "seg-mute", "seg-outro"])
        #expect(segments[0] == SponsorSegment(
            segmentUUID: "seg-sponsor",
            videoId: targetVideoId,
            category: .sponsor,
            actionType: .skip,
            startSec: 12.25,
            endSec: 48.75,
            votes: 42
        ))
        #expect(segments[1].category == .selfpromo)
        #expect(segments[1].actionType == .mute)
        #expect(segments[2].category == .outro)
        #expect(segments[2].startSec == 190.5)
        #expect(segments[2].endSec == 212.0)
    }

    @Test("Prefix collision response without matching videoId returns empty array")
    func prefixCollisionWithNoMatchingVideoIdReturnsEmpty() async throws {
        let payload = """
        [
          {
            "videoID": "different_video_id",
            "segments": [
              {
                "UUID": "seg-1",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [10.0, 30.0],
                "votes": 5
              }
            ]
          }
        ]
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session)
        let segments = try await client.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [.sponsor])
        #expect(segments.isEmpty)
    }

    @Test("Unknown categories, unknown action types, and malformed segments are ignored gracefully")
    func ignoresUnknownCategoriesAndMalformedSegments() async throws {
        let targetVideoId = "vid_malformed_mix"
        let payload = """
        [
          {
            "videoID": "\(targetVideoId)",
            "segments": [
              null,
              {
                "UUID": "unknown-cat",
                "category": "exclusive_access",
                "actionType": "skip",
                "segment": [1.0, 10.0],
                "votes": 2
              },
              {
                "UUID": "unknown-action",
                "category": "sponsor",
                "actionType": "chapter",
                "segment": [5.0, 15.0],
                "votes": 2
              },
              {
                "UUID": "too-short-bounds",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [10.0],
                "votes": 1
              },
              {
                "UUID": "too-long-bounds",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [10.0, 20.0, 30.0],
                "votes": 1
              },
              {
                "UUID": "inverted-bounds",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [40.0, 20.0],
                "votes": 1
              },
              {
                "UUID": "zero-length-skip",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [15.0, 15.0],
                "votes": 1
              },
              {
                "UUID": "negative-start",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [-5.0, 15.0],
                "votes": 1
              },
              {
                "UUID": "",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [10.0, 20.0],
                "votes": 1
              },
              {
                "UUID": "wrong-segment-type",
                "category": "sponsor",
                "actionType": "skip",
                "segment": "not-an-array",
                "votes": 1
              },
              {
                "UUID": "valid-poi",
                "category": "intro",
                "actionType": "poi",
                "segment": [65.0, 65.0]
              },
              {
                "UUID": "valid-sponsor",
                "category": "sponsor",
                "actionType": "skip",
                "segment": [20.0, 50.0],
                "votes": 9
              }
            ]
          }
        ]
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session)
        let segments = try await client.fetchSegments(videoId: targetVideoId, categories: [.sponsor, .intro])

        #expect(segments.count == 2)
        #expect(segments[0].segmentUUID == "valid-sponsor")
        #expect(segments[0].votes == 9)
        #expect(segments[1].segmentUUID == "valid-poi")
        #expect(segments[1].actionType == .poi)
        #expect(segments[1].votes == 0)
    }

    // MARK: - HTTP Status & Short-Circuit Behavior

    @Test("HTTP 404 returns empty array without throwing")
    func http404ReturnsEmptyArray() async throws {
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data("Not Found".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session)
        let segments = try await client.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [.sponsor])
        #expect(segments.isEmpty)
    }

    @Test("HTTP 500 throws DomainError.networkError")
    func http500ThrowsNetworkError() async {
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (response, Data("Internal Server Error".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session, maxRetries: 0)

        do {
            _ = try await client.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [.sponsor])
            Issue.record("Expected DomainError.networkError for HTTP 500")
        } catch let error as DomainError {
            if case .networkError(let message) = error {
                #expect(message.contains("500"))
            } else {
                Issue.record("Expected .networkError, got \(error)")
            }
        } catch {
            Issue.record("Expected DomainError, got \(error)")
        }
    }

    @Test("Transport error maps to DomainError.networkError and corrupt JSON maps to DomainError.decodingError")
    func transportAndDecodingErrorsMapToDomainError() async {
        let (timeoutSession, timeoutSessionId) = MockURLProtocol.makeSession { _ in
            throw URLError(.timedOut)
        }
        defer { MockURLProtocol.unregister(sessionId: timeoutSessionId) }

        let timeoutClient = SponsorBlockClient(session: timeoutSession, maxRetries: 0)
        do {
            _ = try await timeoutClient.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [.sponsor])
            Issue.record("Expected DomainError.networkError on timeout")
        } catch let error as DomainError {
            if case .networkError = error {
                // Expected
            } else {
                Issue.record("Expected .networkError, got \(error)")
            }
        } catch {
            Issue.record("Expected DomainError, got \(error)")
        }

        let (badJSONSession, badJSONSessionId) = MockURLProtocol.makeSession { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("{\"unexpected\": true}".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: badJSONSessionId) }

        let badJSONClient = SponsorBlockClient(session: badJSONSession)
        do {
            _ = try await badJSONClient.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [.sponsor])
            Issue.record("Expected DomainError.decodingError on non-array JSON")
        } catch let error as DomainError {
            if case .decodingError = error {
                // Expected
            } else {
                Issue.record("Expected .decodingError, got \(error)")
            }
        } catch {
            Issue.record("Expected DomainError, got \(error)")
        }
    }

    @Test("Empty categories short-circuits without making an HTTP call")
    func emptyCategoriesShortCircuitsWithoutHTTP() async throws {
        let callCount = LockedBox<Int>(0)
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            callCount.update { $0 += 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session)
        let segments = try await client.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [])

        #expect(segments.isEmpty)
        #expect(callCount.get() == 0)

        let emptyIdSegments = try await client.fetchSegments(videoId: "", categories: [.sponsor])
        #expect(emptyIdSegments.isEmpty)
        #expect(callCount.get() == 0)
    }

    // MARK: - Interval Merging

    @Test("Merges overlapping, nested, adjacent, and disjoint intervals while filtering category and actionType")
    func mergeOverlappingIntervalsFiltersAndCoalesces() {
        let client = SponsorBlockClient()
        let autoSkip: Set<SponsorCategory> = [.sponsor, .intro, .outro]

        let segments: [SponsorSegment] = [
            // Disjoint later interval (intentionally out of order)
            SponsorSegment(segmentUUID: "d1", videoId: "v1", category: .outro, actionType: .skip, startSec: 200, endSec: 230),
            // Chain: overlapping + nested + adjacent -> merges into [10, 55]
            SponsorSegment(segmentUUID: "a1", videoId: "v1", category: .intro, actionType: .skip, startSec: 10, endSec: 30),
            SponsorSegment(segmentUUID: "a2", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 15, endSec: 25),
            SponsorSegment(segmentUUID: "a3", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 25, endSec: 40),
            SponsorSegment(segmentUUID: "a4", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 40, endSec: 55),
            // Second disjoint interval
            SponsorSegment(segmentUUID: "b1", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 90, endSec: 110),
            // Ignored: category not in autoSkipCategories
            SponsorSegment(segmentUUID: "ign-cat", videoId: "v1", category: .interaction, actionType: .skip, startSec: 50, endSec: 95),
            // Ignored: actionType is mute / poi / full
            SponsorSegment(segmentUUID: "ign-mute", videoId: "v1", category: .sponsor, actionType: .mute, startSec: 55, endSec: 90),
            SponsorSegment(segmentUUID: "ign-poi", videoId: "v1", category: .intro, actionType: .poi, startSec: 70, endSec: 70),
            SponsorSegment(segmentUUID: "ign-full", videoId: "v1", category: .sponsor, actionType: .full, startSec: 0, endSec: 250),
            // Ignored: degenerate endSec <= startSec
            SponsorSegment(segmentUUID: "ign-zero", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 120, endSec: 120),
            SponsorSegment(segmentUUID: "ign-inv", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 140, endSec: 130)
        ]

        let merged = client.mergeOverlappingIntervals(segments: segments, autoSkipCategories: autoSkip)

        #expect(merged == [
            TimeIntervalRange(start: 10, end: 55),
            TimeIntervalRange(start: 90, end: 110),
            TimeIntervalRange(start: 200, end: 230)
        ])
    }

    @Test("Merging with empty segments or empty autoSkipCategories returns empty")
    func mergeEmptyInputsReturnsEmpty() {
        let client = SponsorBlockClient()
        let seg = SponsorSegment(segmentUUID: "s1", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 10, endSec: 20)

        #expect(client.mergeOverlappingIntervals(segments: [], autoSkipCategories: [.sponsor]).isEmpty)
        #expect(client.mergeOverlappingIntervals(segments: [seg], autoSkipCategories: []).isEmpty)
    }

    // MARK: - Effective Duration

    @Test("Effective duration subtracts merged clamped auto-skip intervals without double counting")
    func effectiveDurationSubtractsMergedIntervals() {
        let client = SponsorBlockClient()
        let autoSkip: Set<SponsorCategory> = [.sponsor, .intro, .outro]

        let segments: [SponsorSegment] = [
            // Overlapping [10, 70] and [40, 100] -> merged [10, 100] = 90s
            SponsorSegment(segmentUUID: "s1", videoId: "v1", category: .intro, actionType: .skip, startSec: 10, endSec: 70),
            SponsorSegment(segmentUUID: "s2", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 40, endSec: 100),
            // Extends past raw duration 600: [550.4, 650] -> clamped [550.4, 600] = 49.6s
            SponsorSegment(segmentUUID: "s3", videoId: "v1", category: .outro, actionType: .skip, startSec: 550.4, endSec: 650),
            // Completely past raw duration -> contributes 0s
            SponsorSegment(segmentUUID: "s4", videoId: "v1", category: .outro, actionType: .skip, startSec: 700, endSec: 750),
            // Non-auto-skip and mute -> ignored
            SponsorSegment(segmentUUID: "s5", videoId: "v1", category: .filler, actionType: .skip, startSec: 200, endSec: 300),
            SponsorSegment(segmentUUID: "s6", videoId: "v1", category: .sponsor, actionType: .mute, startSec: 300, endSec: 350)
        ]

        // Total skipped = 90.0 + 49.6 = 139.6 -> rounded 140 -> 600 - 140 = 460
        let duration = client.effectiveDuration(
            rawDurationSec: 600,
            segments: segments,
            autoSkipCategories: autoSkip
        )
        #expect(duration == 460)
    }

    @Test("Effective duration enforces minimum 60-second floor clamp")
    func effectiveDurationEnforcesMinimumFloor() {
        let client = SponsorBlockClient()
        let autoSkip: Set<SponsorCategory> = [.sponsor]

        // Heavy skips leave 20s -> clamped to ConfigConstants.minEffectiveDurationSec (60)
        let heavySkips = [
            SponsorSegment(segmentUUID: "s1", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 0, endSec: 80)
        ]
        #expect(client.effectiveDuration(rawDurationSec: 100, segments: heavySkips, autoSkipCategories: autoSkip) == 60)

        // Entire video skipped -> clamped to 60
        let fullSkip = [
            SponsorSegment(segmentUUID: "s2", videoId: "v1", category: .sponsor, actionType: .skip, startSec: 0, endSec: 300)
        ]
        #expect(client.effectiveDuration(rawDurationSec: 240, segments: fullSkip, autoSkipCategories: autoSkip) == 60)

        // Raw duration already below 60 with no skips -> floor at 60 per Section 5.4
        #expect(client.effectiveDuration(rawDurationSec: 45, segments: [], autoSkipCategories: autoSkip) == 60)

        // Negative-start segment is clamped at 0 so only [0, 30] is skipped
        let negativeStart = [
            SponsorSegment(segmentUUID: "s3", videoId: "v1", category: .sponsor, actionType: .skip, startSec: -20, endSec: 30)
        ]
        #expect(client.effectiveDuration(rawDurationSec: 300, segments: negativeStart, autoSkipCategories: autoSkip) == 270)
    }

    // MARK: - Transient Retries, 429 Retry-After, and Sort Order

    @Test("Retries transient URLError timeouts and HTTP 429 with Retry-After, succeeding on recovery")
    func retriesTransientTimeoutAnd429WithRetryAfter() async throws {
        let targetVideoId = "dQw4w9WgXcQ"
        let attemptCounter = LockedBox<Int>(0)
        let recordedRetryDelays = LockedBox<[TimeInterval?]>([])

        let successPayload = """
        [
          {
            "videoID": "\(targetVideoId)",
            "segments": [
              { "UUID": "seg-short", "category": "sponsor", "actionType": "skip", "segment": [10.0, 25.0], "votes": 2 },
              { "UUID": "seg-long", "category": "sponsor", "actionType": "skip", "segment": [10.0, 50.0], "votes": 8 }
            ]
          }
        ]
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            var currentAttempt = 0
            attemptCounter.update {
                $0 += 1
                currentAttempt = $0
            }
            if currentAttempt == 1 {
                throw URLError(.timedOut)
            }
            if currentAttempt == 2 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 429,
                    httpVersion: nil,
                    headerFields: ["Retry-After": "3"]
                )!
                return (response, Data("Too Many Requests".utf8))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(successPayload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(
            session: session,
            maxRetries: 2,
            retryDelay: { _, retryAfter in
                recordedRetryDelays.update { $0.append(retryAfter) }
            }
        )

        let segments = try await client.fetchSegments(videoId: targetVideoId, categories: SponsorCategory.allCases)
        #expect(attemptCounter.get() == 3)
        #expect(recordedRetryDelays.get().count == 2)
        #expect(recordedRetryDelays.get()[0] == nil)
        #expect(recordedRetryDelays.get()[1] == 3.0)
        // Equal startSec sorts by endSec DESC to match SQLite and skip controllers.
        #expect(segments.map(\.segmentUUID) == ["seg-long", "seg-short"])
    }

    @Test("HTTP 400 and 404 do not waste retries")
    func nonRetryableStatusesShortCircuitImmediately() async throws {
        let attempts = LockedBox<Int>(0)
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            attempts.update { $0 += 1 }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 400,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data("Bad Request".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(
            session: session,
            maxRetries: 2,
            retryDelay: { _, _ in }
        )

        await #expect(throws: DomainError.self) {
            _ = try await client.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [.sponsor])
        }
        #expect(attempts.get() == 1)
    }

    @Test("Long HTTP 429 Retry-After fails fast with shared cooldown and .full-only rows do not inflate cache TTL")
    func long429CooldownFailsFastAndFullOnlyRowsUseEmptyTTL() async throws {
        // 1. Long Retry-After: 60 fails fast without sleeping/retrying and blocks follow-up call immediately
        let attempts = LockedBox<Int>(0)
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            attempts.update { $0 += 1 }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: "HTTP/1.1",
                headerFields: ["Retry-After": "60"]
            )!
            return (response, Data("Too Many Requests".utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let client = SponsorBlockClient(session: session, maxRetries: 2, retryDelay: { _, _ in })
        await #expect(throws: DomainError.self) {
            _ = try await client.fetchSegments(videoId: "dQw4w9WgXcQ", categories: [.sponsor])
        }
        #expect(attempts.get() == 1)

        // Immediate second request during active 60s cooldown fails fast without touching network
        await #expect(throws: DomainError.self) {
            _ = try await client.fetchSegments(videoId: "jNQXAC9IVRw", categories: [.sponsor])
        }
        #expect(attempts.get() == 1)

        // 2. Unhandled `.full`-only segments use the 30-min empty TTL instead of 7-day populated TTL
        let now = 1_765_900_000
        let fullOnly = [SponsorSegment(segmentUUID: "f1", videoId: "v1", category: .sponsor, actionType: .full, startSec: 0, endSec: 0)]
        let meta = SponsorSegmentFetchMetadata(
            videoId: "v1",
            fetchedAt: now - (ConfigConstants.sponsorBlockEmptyCacheTTLSec + 60),
            segmentCount: 1,
            queriedAllCategories: true
        )
        #expect(
            SponsorBlockCachePolicy.shouldFetch(
                videoPublishedAt: now - (30 * 86_400),
                cachedSegments: fullOnly,
                metadata: meta,
                now: now
            ) == true
        )
    }
}
