import Foundation
import Testing
import TubeGuideDomain
import TubeGuideTelemetry
import TubeGuideTestSupport

// MARK: - Deterministic Helpers

private final class TelemetryLockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }

    func update(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&storage)
        lock.unlock()
    }
}

private struct TelemetryStubAuth: AuthProviding {
    let token: String?
    let shouldThrow: Bool

    init(token: String? = "ya29.watchtime-token", shouldThrow: Bool = false) {
        self.token = token
        self.shouldThrow = shouldThrow
    }

    func currentTokens() async throws -> OAuthTokenSet? {
        guard let token else { return nil }
        return OAuthTokenSet(accessToken: token, expiresAt: 2_000_000_000)
    }

    func validAccessToken() async throws -> String {
        if shouldThrow {
            throw DomainError.authenticationRequired
        }
        guard let token else {
            throw DomainError.authenticationRequired
        }
        return token
    }

    func signOut() async throws {}

    func isSignedIn() async -> Bool {
        token != nil && !shouldThrow
    }
}

private struct RecordedTelemetryRequest: Sendable {
    let path: String
    let params: [String: String]
}

private func makeResolution(
    videoId: String = "dQw4w9WgXcQ",
    durationSec: Int = 900,
    cpn: String = "AbCdEfGh1234_-Xy",
    playbackURL: String? = "https://s.youtube.com/api/stats/playback?ei=evt1&plid=pl9&docid=stale",
    watchtimeURL: String? = "https://s.youtube.com/api/stats/watchtime?ei=evt1&plid=pl9&ver=1"
) -> StreamResolution {
    StreamResolution(
        videoId: videoId,
        hlsManifestURL: URL(string: "https://manifest.googlevideo.com/master.m3u8")!,
        durationSec: durationSec,
        loudnessDb: -2.0,
        playbackTrackingURL: playbackURL.flatMap { URL(string: $0) },
        watchtimeTrackingURL: watchtimeURL.flatMap { URL(string: $0) },
        cpn: cpn,
        isLive: false,
        profileUsed: .visionOS,
        resolvedAt: 1_765_900_000
    )
}

private func queryMap(from url: URL) -> [String: String] {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    var result: [String: String] = [:]
    for item in items {
        result[item.name] = item.value ?? ""
    }
    return result
}

private func make204Response(url: URL, statusCode: Int = 204) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: nil
    )!
}

// MARK: - WatchtimeHeartbeatReporter Tests

@Suite("WatchtimeHeartbeatReporter")
struct WatchtimeHeartbeatTests {
    @Test("Builds /api/stats/playback and /api/stats/watchtime URLs with Bearer token and 15s timeout")
    func playbackAndWatchtimeParametersAndHeaders() async throws {
        let capturedRequests = TelemetryLockedBox<[URLRequest]>([])

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            capturedRequests.update { $0.append(request) }
            return (make204Response(url: url), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let clock = FixedClock(nowUnix: 1_765_970_000)
        let reporter = WatchtimeHeartbeatReporter(
            auth: TelemetryStubAuth(token: "ya29.tv-telemetry-secret"),
            session: session,
            clock: clock
        )
        let resolution = makeResolution()

        await reporter.reportPlaybackStart(resolution: resolution, currentTimeSec: 12.5)
        await reporter.reportWatchtimeHeartbeat(
            resolution: resolution,
            startSec: 12.5,
            endSec: 42.5,
            isPlaying: true
        )
        await reporter.reportWatchtimeHeartbeat(
            resolution: resolution,
            startSec: 42.5,
            endSec: 55.0,
            isPlaying: false,
            isFinal: true
        )

        let requests = capturedRequests.value
        #expect(requests.count == 3)

        // 1. /api/stats/playback
        let playbackReq = requests[0]
        let playbackURL = try #require(playbackReq.url)
        let playbackParams = queryMap(from: playbackURL)
        #expect(playbackReq.httpMethod == "GET")
        #expect(playbackReq.timeoutInterval == WatchtimeHeartbeatReporter.requestTimeoutInterval)
        #expect(playbackReq.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.tv-telemetry-secret")
        #expect(playbackParams["ei"] == "evt1")
        #expect(playbackParams["plid"] == "pl9")
        #expect(playbackParams["cpn"] == "AbCdEfGh1234_-Xy")
        #expect(playbackParams["docid"] == "dQw4w9WgXcQ")
        #expect(playbackParams["len"] == "900.000")
        #expect(playbackParams["cmt"] == "12.500")
        #expect(playbackParams["ver"] == "2")
        #expect(playbackParams["ns"] == "yt")
        #expect(playbackParams["final"] == "0")

        // 2. /api/stats/watchtime (playing, final=0)
        let playingURL = try #require(requests[1].url)
        let playingParams = queryMap(from: playingURL)
        #expect(playingParams["cpn"] == "AbCdEfGh1234_-Xy")
        #expect(playingParams["docid"] == "dQw4w9WgXcQ")
        #expect(playingParams["len"] == "900.000")
        #expect(playingParams["st"] == "12.500")
        #expect(playingParams["et"] == "42.500")
        #expect(playingParams["cmt"] == "42.500")
        #expect(playingParams["state"] == "playing")
        #expect(playingParams["ver"] == "2")
        #expect(playingParams["ns"] == "yt")
        #expect(playingParams["final"] == "0")

        // 3. /api/stats/watchtime (paused, final=1)
        let finalURL = try #require(requests[2].url)
        let finalParams = queryMap(from: finalURL)
        #expect(finalParams["st"] == "42.500")
        #expect(finalParams["et"] == "55.000")
        #expect(finalParams["cmt"] == "55.000")
        #expect(finalParams["state"] == "paused")
        #expect(finalParams["final"] == "1")

        let metrics = await reporter.metrics
        #expect(metrics.playbackStartSentCount == 1)
        #expect(metrics.watchtimeHeartbeatSentCount == 2)
        #expect(metrics.failedRequestCount == 0)
        #expect(metrics.rejectedURLCount == 0)
        #expect(metrics.lastReportedAt == 1_765_970_000)
        #expect(metrics.lastError == nil)
    }

    @Test("Host allowlist accepts HTTPS YouTube domains and rejects non-YouTube, HTTP, and credentialed URLs")
    func hostAllowlistRejectsUntrustedURLs() async throws {
        let allowed = [
            "https://s.youtube.com/api/stats/watchtime",
            "https://www.youtube.com/api/stats/playback",
            "https://youtube.com/api/stats/watchtime",
            "https://music.youtube.com/api/stats/watchtime"
        ]
        for raw in allowed {
            let url = try #require(URL(string: raw))
            #expect(WatchtimeHeartbeatReporter.isAllowedTrackingURL(url))
        }

        let rejected = [
            "http://s.youtube.com/api/stats/watchtime",
            "https://evil-youtube.com/api/stats/watchtime",
            "https://youtube.com.attacker.test/api/stats/watchtime",
            "https://attacker.example/api/stats/playback",
            "https://user:pass@s.youtube.com/api/stats/watchtime"
        ]
        for raw in rejected {
            let url = try #require(URL(string: raw))
            #expect(!WatchtimeHeartbeatReporter.isAllowedTrackingURL(url))
        }

        let requestCount = TelemetryLockedBox<Int>(0)
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            requestCount.update { $0 += 1 }
            return (make204Response(url: request.url!), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let reporter = WatchtimeHeartbeatReporter(auth: TelemetryStubAuth(), session: session)
        let untrusted = makeResolution(
            playbackURL: "https://evil-youtube.com/api/stats/playback",
            watchtimeURL: "http://s.youtube.com/api/stats/watchtime"
        )

        await reporter.reportPlaybackStart(resolution: untrusted, currentTimeSec: 0)
        await reporter.reportWatchtimeHeartbeat(
            resolution: untrusted,
            startSec: 0,
            endSec: 30,
            isPlaying: true
        )

        #expect(requestCount.value == 0)
        let metrics = await reporter.metrics
        #expect(metrics.rejectedURLCount == 2)
        #expect(metrics.playbackStartSentCount == 0)
        #expect(metrics.watchtimeHeartbeatSentCount == 0)
        #expect(metrics.lastError != nil)
    }

    @Test("Clamps NaN, infinity, negative, and inverted watchtime intervals cleanly so 0 <= st <= et")
    func clampsInvalidAndInvertedIntervals() throws {
        let resolution = makeResolution(durationSec: 600)

        let nanPlayback = try #require(
            WatchtimeHeartbeatReporter.buildPlaybackURL(resolution: resolution, currentTimeSec: .nan)
        )
        #expect(queryMap(from: nanPlayback)["cmt"] == "0.000")

        let negativeWatchtime = try #require(
            WatchtimeHeartbeatReporter.buildWatchtimeURL(
                resolution: resolution,
                startSec: -25.0,
                endSec: -.infinity,
                isPlaying: true
            )
        )
        let negParams = queryMap(from: negativeWatchtime)
        #expect(negParams["st"] == "0.000")
        #expect(negParams["et"] == "0.000")
        #expect(negParams["cmt"] == "0.000")

        let invertedWatchtime = try #require(
            WatchtimeHeartbeatReporter.buildWatchtimeURL(
                resolution: resolution,
                startSec: 120.5,
                endSec: 45.0,
                isPlaying: false
            )
        )
        let invParams = queryMap(from: invertedWatchtime)
        #expect(invParams["st"] == "120.500")
        #expect(invParams["et"] == "120.500")
        #expect(invParams["cmt"] == "120.500")
        #expect(invParams["state"] == "paused")

        let nanEndWatchtime = try #require(
            WatchtimeHeartbeatReporter.buildWatchtimeURL(
                resolution: resolution,
                startSec: 30.0,
                endSec: .nan,
                isPlaying: true
            )
        )
        let nanEndParams = queryMap(from: nanEndWatchtime)
        #expect(nanEndParams["st"] == "30.000")
        #expect(nanEndParams["et"] == "30.000")
    }

    @Test("Best-effort resilience records HTTP and transport errors without crashing playback")
    func bestEffortResilienceOnTransientFailures() async throws {
        let failMode = TelemetryLockedBox<String>("http503")
        let capturedAuthHeader = TelemetryLockedBox<String?>("SENTINEL")

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            capturedAuthHeader.value = request.value(forHTTPHeaderField: "Authorization")
            if failMode.value == "http503" {
                return (make204Response(url: request.url!, statusCode: 503), Data())
            }
            throw URLError(.timedOut)
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        // Auth throws -> telemetry still runs best-effort without Bearer header and without throwing.
        let reporter = WatchtimeHeartbeatReporter(
            auth: TelemetryStubAuth(shouldThrow: true),
            session: session
        )
        let resolution = makeResolution()

        await reporter.reportPlaybackStart(resolution: resolution, currentTimeSec: 0)
        #expect(capturedAuthHeader.value == nil)
        #expect(await reporter.metrics.failedRequestCount == 1)
        #expect((await reporter.lastError)?.contains("503") == true)

        failMode.value = "timeout"
        await reporter.reportWatchtimeHeartbeat(
            resolution: resolution,
            startSec: 0,
            endSec: 30,
            isPlaying: true
        )
        #expect(await reporter.metrics.failedRequestCount == 2)
        #expect(await reporter.lastError != nil)
    }

    @Test("Periodic scheduler fires heartbeats, flushes immediately on pause, and sends final=1 on channel switch / stop")
    func periodicSchedulerPauseFlushAndChannelSwitch() async throws {
        let recorded = TelemetryLockedBox<[RecordedTelemetryRequest]>([])
        let simulatedPos = TelemetryLockedBox<Double>(0)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let entry = RecordedTelemetryRequest(path: url.path, params: queryMap(from: url))
            recorded.update { $0.append(entry) }
            return (make204Response(url: url), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let reporter = WatchtimeHeartbeatReporter(auth: TelemetryStubAuth(), session: session)
        let videoA = makeResolution(videoId: "vidChannelA", cpn: "CPN_VIDEO_A_0001")
        let videoB = makeResolution(videoId: "vidChannelB", cpn: "CPN_VIDEO_B_0002")

        #expect(WatchtimeHeartbeatReporter.defaultHeartbeatIntervalSec == 30)

        await reporter.startPeriodicHeartbeats(
            resolution: videoA,
            initialTimeSec: 0,
            intervalSec: 0.03
        ) {
            simulatedPos.update { $0 += 30.0 }
            return (currentTimeSec: simulatedPos.value, isPlaying: true)
        }

        // Wait for at least one periodic tick on videoA.
        for _ in 0..<40 {
            if recorded.value.contains(where: { $0.path.hasSuffix("/watchtime") }) { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        // Pause flushes immediately with state=paused, final=0.
        let pausePos = simulatedPos.value + 12.0
        simulatedPos.value = pausePos
        await reporter.reportPause(currentTimeSec: pausePos)

        // Switching to videoB automatically flushes videoA with final=1 and starts playback for videoB.
        await reporter.startPeriodicHeartbeats(
            resolution: videoB,
            initialTimeSec: 5.0,
            intervalSec: 10.0
        ) {
            (currentTimeSec: 20.0, isPlaying: true)
        }

        // Explicit stop flushes videoB with final=1.
        await reporter.flushAndStop(finalTimeSec: 25.0)
        #expect(await reporter.hasActivePeriodicSession == false)

        let events = recorded.value
        let videoAStart = events.first(where: { $0.path.hasSuffix("/playback") && $0.params["docid"] == "vidChannelA" })
        #expect(videoAStart != nil)

        let videoAPause = events.first(where: {
            $0.path.hasSuffix("/watchtime")
                && $0.params["docid"] == "vidChannelA"
                && $0.params["state"] == "paused"
                && $0.params["final"] == "0"
        })
        #expect(videoAPause != nil)

        let videoAFinal = events.first(where: {
            $0.path.hasSuffix("/watchtime")
                && $0.params["docid"] == "vidChannelA"
                && $0.params["final"] == "1"
        })
        #expect(videoAFinal != nil)

        let videoBStart = events.first(where: { $0.path.hasSuffix("/playback") && $0.params["docid"] == "vidChannelB" })
        #expect(videoBStart?.params["cmt"] == "5.000")

        let videoBFinal = events.first(where: {
            $0.path.hasSuffix("/watchtime")
                && $0.params["docid"] == "vidChannelB"
                && $0.params["final"] == "1"
        })
        #expect(videoBFinal?.params["st"] == "5.000")
        #expect(videoBFinal?.params["et"] == "25.000")
        #expect(videoBFinal?.params["state"] == "paused")
    }

    @Test("Preserves percent-encoded %2B/%2F/%3A tokens, clears activeSession on startup cancel, and drops stale post-pause ticks")
    func percentEncodingPreservationCancellationAndPauseReentrancy() async throws {
        // 1. Pre-encoded YouTube tracking tokens must survive URL construction byte-for-byte
        let encodedPlayback = try #require(URL(string: "https://s.youtube.com/api/stats/playback?vm=a%2Bb%3Dc%26d%2Fe&sdetail=p%3A%2F%2Fwatch"))
        let encodedWatchtime = try #require(URL(string: "https://s.youtube.com/api/stats/watchtime?vm=a%2Bb%3Dc%26d%2Fe&sdetail=p%3A%2F%2Fwatch"))
        let res = StreamResolution(
            videoId: "vidEnc12345",
            hlsManifestURL: URL(string: "https://manifest.googlevideo.com/hls.m3u8")!,
            durationSec: 600,
            playbackTrackingURL: encodedPlayback,
            watchtimeTrackingURL: encodedWatchtime,
            cpn: "CPN+TEST/1"
        )
        let builtPlayback = try #require(
            WatchtimeHeartbeatReporter.buildPlaybackURL(resolution: res, currentTimeSec: 12.5)
        )
        let builtWatchtime = try #require(
            WatchtimeHeartbeatReporter.buildWatchtimeURL(resolution: res, startSec: 0, endSec: 30, isPlaying: true)
        )
        #expect(builtPlayback.query?.contains("vm=a%2Bb%3Dc%26d%2Fe") == true)
        #expect(builtPlayback.query?.contains("sdetail=p%3A%2F%2Fwatch") == true)
        #expect(builtPlayback.query?.contains("cpn=CPN%2BTEST%2F1") == true)
        #expect(builtWatchtime.query?.contains("vm=a%2Bb%3Dc%26d%2Fe") == true)
        #expect(builtWatchtime.query?.contains("sdetail=p%3A%2F%2Fwatch") == true)

        // 2. Cancelling startPeriodicHeartbeats during reportPlaybackStart must clear activeSession
        let (slowSession, slowSessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            Thread.sleep(forTimeInterval: 0.15)
            return (make204Response(url: url), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: slowSessionId) }
        let cancelReporter = WatchtimeHeartbeatReporter(auth: TelemetryStubAuth(), session: slowSession)
        let startTask = Task {
            await cancelReporter.startPeriodicHeartbeats(resolution: res, initialTimeSec: 0, intervalSec: 10.0) {
                (currentTimeSec: 10.0, isPlaying: true)
            }
        }
        try await Task.sleep(for: .milliseconds(25))
        startTask.cancel()
        await startTask.value
        #expect(await cancelReporter.hasActivePeriodicSession == false)

        // 3. reportPause interleaving across positionProvider suspension suppresses stale state=playing tick
        let emittedStates = TelemetryLockedBox<[String]>([])
        let (pauseSession, pauseSessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            if url.path.hasSuffix("/watchtime"),
               let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
               let state = items.first(where: { $0.name == "state" })?.value {
                emittedStates.update { $0.append(state) }
            }
            return (make204Response(url: url), Data())
        }
        defer { MockURLProtocol.unregister(sessionId: pauseSessionId) }

        let pauseReporter = WatchtimeHeartbeatReporter(auth: TelemetryStubAuth(), session: pauseSession)
        let tickEntered = TelemetryLockedBox<Bool>(false)
        await pauseReporter.startPeriodicHeartbeats(resolution: res, initialTimeSec: 0, intervalSec: 0.02) {
            tickEntered.value = true
            try? await Task.sleep(for: .milliseconds(80))
            return (currentTimeSec: 15.0, isPlaying: true)
        }
        for _ in 0..<30 {
            if tickEntered.value { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await pauseReporter.reportPause(currentTimeSec: 12.0)
        try await Task.sleep(for: .milliseconds(100))
        await pauseReporter.flushAndStop(finalTimeSec: 12.0)
        #expect(emittedStates.value.first == "paused")
        #expect(!emittedStates.value.contains("playing"))
    }
}
