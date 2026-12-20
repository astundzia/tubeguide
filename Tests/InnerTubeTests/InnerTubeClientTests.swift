import Foundation
import Testing
import TubeGuideDomain
import TubeGuideInnerTube
import TubeGuideTestSupport

// MARK: - Deterministic Test Doubles

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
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

private struct StubAuthProvider: AuthProviding {
    let tokenResult: Result<String, DomainError>

    init(token: String = "ya29.test-premium-token") {
        self.tokenResult = .success(token)
    }

    init(error: DomainError) {
        self.tokenResult = .failure(error)
    }

    func currentTokens() async throws -> OAuthTokenSet? {
        guard case .success(let token) = tokenResult else { return nil }
        return OAuthTokenSet(accessToken: token, expiresAt: 2_000_000_000)
    }

    func validAccessToken() async throws -> String {
        try tokenResult.get()
    }

    func signOut() async throws {}

    func isSignedIn() async -> Bool {
        if case .success(let token) = tokenResult { return !token.isEmpty }
        return false
    }
}

private func readBodyData(from request: URLRequest) -> Data {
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

private func decodeJSONObject(from request: URLRequest) throws -> [String: Any] {
    let raw = try JSONSerialization.jsonObject(with: readBodyData(from: request))
    return try #require(raw as? [String: Any])
}

private func makeJSONResponse(url: URL, statusCode: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
}

private func isValidCPN(_ cpn: String) -> Bool {
    guard cpn.count == 16 else { return false }
    return cpn.utf8.allSatisfy { b in
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A) || b == 0x2D || b == 0x5F
    }
}

// MARK: - InnerTube Player & Fallback Tests

@Suite("InnerTubeClient Player & Fallback")
struct InnerTubeClientTests {
    @Test("Primary VISIONOS HLS resolution parses manifest, loudnessDb, tracking URLs, isLive, and 16-char CPN")
    func primaryVisionOSStreamResolution() async throws {
        let capturedAuth = LockedBox<String?>(nil)
        let capturedClientName = LockedBox<String?>(nil)
        let capturedUserAgent = LockedBox<String?>(nil)
        let capturedTimeout = LockedBox<TimeInterval>(0)

        let payload = """
        {
          "playabilityStatus": { "status": "OK" },
          "streamingData": {
            "hlsManifestUrl": "https://manifest.googlevideo.com/api/manifest/hls_variant/id/dQw4w9WgXcQ/index.m3u8"
          },
          "videoDetails": {
            "videoId": "dQw4w9WgXcQ",
            "lengthSeconds": "915",
            "isLiveContent": false,
            "isLive": false
          },
          "playerConfig": { "audioConfig": { "loudnessDb": -3.75 } },
          "playbackTracking": {
            "videostatsPlaybackUrl": { "baseUrl": "https://s.youtube.com/api/stats/playback?ei=abc123&ns=yt" },
            "videostatsWatchtimeUrl": { "baseUrl": "https://s.youtube.com/api/stats/watchtime?ei=abc123&ns=yt" }
          }
        }
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "POST")
            #expect(url == InnerTubeClient.defaultPlayerEndpoint)
            capturedAuth.value = request.value(forHTTPHeaderField: "Authorization")
            capturedUserAgent.value = request.value(forHTTPHeaderField: "User-Agent")
            capturedTimeout.value = request.timeoutInterval

            let json = try decodeJSONObject(from: request)
            #expect(json["videoId"] as? String == "dQw4w9WgXcQ")
            #expect(json["racyCheckOk"] as? Bool == true)
            #expect(json["contentCheckOk"] as? Bool == true)
            let client = try #require((json["context"] as? [String: Any])?["client"] as? [String: Any])
            capturedClientName.value = client["clientName"] as? String
            return (makeJSONResponse(url: url), Data(payload.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let clock = FixedClock(nowUnix: 1_765_950_000)
        let store = InnerTubeProfileStore(keyValueStore: InMemoryKeyValueStore(), session: session)
        let client = InnerTubeClient(
            auth: StubAuthProvider(token: "ya29.visionos-token"),
            profileStore: store,
            session: session,
            clock: clock
        )

        let first = try await client.resolveStream(videoId: "dQw4w9WgXcQ")
        let second = try await client.resolveStream(videoId: "dQw4w9WgXcQ")

        #expect(capturedAuth.value == "Bearer ya29.visionos-token")
        #expect(capturedClientName.value == InnerTubeClientProfile.defaultVisionOS.clientName)
        #expect(capturedUserAgent.value == InnerTubeClientProfile.defaultVisionOS.userAgent)
        #expect(capturedTimeout.value == InnerTubeClient.requestTimeoutInterval)

        #expect(first.videoId == "dQw4w9WgXcQ")
        #expect(first.hlsManifestURL.absoluteString.hasPrefix("https://manifest.googlevideo.com/"))
        #expect(first.durationSec == 915)
        #expect(first.loudnessDb == -3.75)
        #expect(first.playbackTrackingURL?.absoluteString == "https://s.youtube.com/api/stats/playback?ei=abc123&ns=yt")
        #expect(first.watchtimeTrackingURL?.absoluteString == "https://s.youtube.com/api/stats/watchtime?ei=abc123&ns=yt")
        #expect(first.isLive == false)
        #expect(first.profileUsed == .visionOS)
        #expect(first.resolvedAt == 1_765_950_000)
        #expect(isValidCPN(first.cpn))
        #expect(isValidCPN(second.cpn))
        #expect(first.cpn != second.cpn)
    }

    @Test("Automatic VISIONOS -> IOS fallback triggers on LOGIN_REQUIRED and resolves IOS HLS stream")
    func automaticFallbackOnLoginRequired() async throws {
        let attemptedClients = LockedBox<[String]>([])

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let json = try decodeJSONObject(from: request)
            let client = try #require((json["context"] as? [String: Any])?["client"] as? [String: Any])
            let clientName = try #require(client["clientName"] as? String)
            attemptedClients.update { $0.append(clientName) }

            if clientName == InnerTubeClientProfile.defaultVisionOS.clientName {
                let denied = """
                {"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm you're not a bot"}}
                """
                return (makeJSONResponse(url: url), Data(denied.utf8))
            }

            let iosSuccess = """
            {
              "playabilityStatus": { "status": "OK" },
              "streamingData": { "hlsManifestUrl": "https://manifest.googlevideo.com/ios/live.m3u8" },
              "videoDetails": { "videoId": "vidLive_001", "lengthSeconds": "", "isLiveContent": true, "isLive": true }
            }
            """
            return (makeJSONResponse(url: url), Data(iosSuccess.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let store = InnerTubeProfileStore(keyValueStore: InMemoryKeyValueStore(), session: session)
        let client = InnerTubeClient(auth: StubAuthProvider(), profileStore: store, session: session)
        let resolution = try await client.resolveStream(videoId: "vidLive_001")

        #expect(attemptedClients.value == [
            InnerTubeClientProfile.defaultVisionOS.clientName,
            InnerTubeClientProfile.defaultIOS.clientName
        ])
        #expect(resolution.profileUsed == .iOS)
        #expect(resolution.hlsManifestURL.absoluteString == "https://manifest.googlevideo.com/ios/live.m3u8")
        #expect(resolution.isLive == true)
        #expect(resolution.durationSec == 0)
    }

    @Test("Automatic VISIONOS -> IOS fallback triggers when primary omits hlsManifestUrl")
    func automaticFallbackOnMissingManifest() async throws {
        let requestCount = LockedBox<Int>(0)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            var current = 0
            requestCount.update {
                $0 += 1
                current = $0
            }
            if current == 1 {
                let noHLS = """
                {"playabilityStatus":{"status":"OK"},"streamingData":{},"videoDetails":{"videoId":"vidFallback2"}}
                """
                return (makeJSONResponse(url: url), Data(noHLS.utf8))
            }
            let fallbackOK = """
            {
              "playabilityStatus": { "status": "OK" },
              "streamingData": { "hlsManifestUrl": "https://manifest.googlevideo.com/fallback/master.m3u8" },
              "videoDetails": { "videoId": "vidFallback2", "lengthSeconds": "420" }
            }
            """
            return (makeJSONResponse(url: url), Data(fallbackOK.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let store = InnerTubeProfileStore(keyValueStore: InMemoryKeyValueStore(), session: session)
        let client = InnerTubeClient(auth: StubAuthProvider(), profileStore: store, session: session)
        let resolution = try await client.resolveStream(videoId: "vidFallback2")

        #expect(requestCount.value == 2)
        #expect(resolution.profileUsed == .iOS)
        #expect(resolution.hlsManifestURL.absoluteString == "https://manifest.googlevideo.com/fallback/master.m3u8")
    }

    @Test("Maps invalid videoId, HTTP 401, HTTP 429, age-restricted, and non-HTTPS manifest errors cleanly")
    func errorMappingToDomainError() async throws {
        let responseMode = LockedBox<String>("401")
        let callCount = LockedBox<Int>(0)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            callCount.update { $0 += 1 }
            switch responseMode.value {
            case "401":
                return (makeJSONResponse(url: url, statusCode: 401), Data("{}".utf8))
            case "429":
                return (makeJSONResponse(url: url, statusCode: 429), Data("{}".utf8))
            case "age":
                let body = """
                {"playabilityStatus":{"status":"AGE_CHECK_REQUIRED","reason":"Confirm your age."}}
                """
                return (makeJSONResponse(url: url), Data(body.utf8))
            default:
                let body = """
                {"playabilityStatus":{"status":"OK"},"streamingData":{"hlsManifestUrl":"http://insecure.example/m.m3u8"}}
                """
                return (makeJSONResponse(url: url), Data(body.utf8))
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let store = InnerTubeProfileStore(keyValueStore: InMemoryKeyValueStore(), session: session)
        let client = InnerTubeClient(auth: StubAuthProvider(), profileStore: store, session: session)

        await #expect(throws: DomainError.self) {
            _ = try await client.resolveStream(videoId: "bad&id=1")
        }
        #expect(callCount.value == 0)

        responseMode.value = "401"
        do {
            _ = try await client.resolveStream(videoId: "validVid_01")
            Issue.record("Expected authenticationFailed for HTTP 401")
        } catch DomainError.authenticationFailed {
            #expect(callCount.value == 1)
        }

        responseMode.value = "429"
        do {
            _ = try await client.resolveStream(videoId: "validVid_01")
            Issue.record("Expected networkError for HTTP 429")
        } catch DomainError.networkError(let msg) {
            #expect(msg.contains("429"))
            #expect(callCount.value == 2)
        }

        responseMode.value = "age"
        do {
            _ = try await client.resolveStream(videoId: "validVid_01")
            Issue.record("Expected notFound for age-restricted video")
        } catch DomainError.notFound(let msg) {
            #expect(msg.contains("AGE_CHECK_REQUIRED"))
        }

        responseMode.value = "http_manifest"
        do {
            _ = try await client.resolveStream(videoId: "validVid_01")
            Issue.record("Expected decodingError for non-HTTPS manifest")
        } catch DomainError.decodingError(let msg) {
            #expect(msg.contains("non-HTTPS"))
        }
    }
}

// MARK: - Profile Hot-Swap & Quota-Free Browse Tests

@Suite("InnerTubeProfileStore & Browse Parsers")
struct InnerTubeBrowseAndProfileTests {
    @Test("InnerTubeProfileStore hot-swaps remote HTTPS JSON, caches in KVS, and falls back on malformed JSON")
    func remoteProfileHotSwapKVSCacheAndFallback() async throws {
        let remoteURL = try #require(
            URL(string: "https://raw.githubusercontent.com/astundzia/tubeguide/main/Resources/innertube-profiles.json")
        )
        let hotBundle = InnerTubeProfileBundle(
            schemaVersion: 1,
            updatedAt: 1_766_000_000,
            primary: InnerTubeClientProfile(
                profileId: .visionOS,
                clientName: "VISIONOS",
                clientVersion: "21.04.1",
                userAgent: "com.google.ios.youtube/21.04.1 (RealityDevice14,1; U; CPU visionOS 2_4 like Mac OS X;)",
                osName: "visionOS",
                osVersion: "2.4",
                deviceModel: "RealityDevice14,1",
                clientNameHeaderId: "5"
            ),
            fallback: InnerTubeClientProfile(
                profileId: .iOS,
                clientName: "IOS",
                clientVersion: "21.04.1",
                userAgent: "com.google.ios.youtube/21.04.1 (iPhone17,1; U; CPU iOS 18_4 like Mac OS X;)",
                osName: "iOS",
                osVersion: "18.4",
                deviceModel: "iPhone17,1",
                clientNameHeaderId: "5"
            )
        )
        let hotJSON = try JSONEncoder().encode(hotBundle)
        let mode = LockedBox<String>("valid")
        let capturedTimeout = LockedBox<TimeInterval>(0)

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            capturedTimeout.value = request.timeoutInterval
            switch mode.value {
            case "valid":
                return (makeJSONResponse(url: url), hotJSON)
            case "malformed":
                return (makeJSONResponse(url: url), Data("{not-valid-json".utf8))
            default:
                return (makeJSONResponse(url: url, statusCode: 503), Data())
            }
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let kvs = InMemoryKeyValueStore()
        let store = InnerTubeProfileStore(remoteURL: remoteURL, keyValueStore: kvs, session: session)

        let loadedRemote = await store.loadProfiles(forceRefresh: true)
        #expect(loadedRemote == hotBundle)
        #expect(await store.lastLoadedSource == .remote)
        #expect(capturedTimeout.value == InnerTubeProfileStore.remoteTimeoutInterval)
        #expect(kvs.data(forKey: InnerTubeProfileStore.kvsStorageKey) != nil)

        mode.value = "offline"
        let loadedFromKVS = await store.loadProfiles(forceRefresh: true)
        #expect(loadedFromKVS == hotBundle)
        #expect(await store.lastLoadedSource == .keyValueStore)

        await store.clearPersistedOverride()
        mode.value = "malformed"
        let fallbackCompiled = await store.loadProfiles(forceRefresh: true)
        #expect(fallbackCompiled == InnerTubeProfileBundle.compiledDefault)
        #expect(await store.lastLoadedSource == .compiledDefault)

        let insecureURL = try #require(URL(string: "http://raw.githubusercontent.com/astundzia/tubeguide/profiles.json"))
        let insecureStore = InnerTubeProfileStore(
            remoteURL: insecureURL,
            keyValueStore: InMemoryKeyValueStore(),
            session: session
        )
        let safeDefault = await insecureStore.loadProfiles(forceRefresh: true)
        #expect(safeDefault == InnerTubeProfileBundle.compiledDefault)
        #expect(await insecureStore.lastLoadedSource == .compiledDefault)
    }

    @Test("Quota-free FEhistory follows multi-page continuation tokens, deduplicates loop tokens, and parses all renderers")
    func fetchHistoryMultiPageAndDeduplication() async throws {
        let requestsSeen = LockedBox<[[String: String]]>([])

        let page1JSON = """
        {
          "contents": {
            "items": [
              {
                "videoRenderer": {
                  "videoId": "histVid_001",
                  "lengthText": { "simpleText": "10:00" },
                  "thumbnailOverlays": [{ "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 45 } }]
                }
              },
              {
                "compactVideoRenderer": {
                  "videoId": "histVid_002",
                  "lengthText": { "runs": [{ "text": "1:02:30" }] }
                }
              },
              {
                "lockupViewModel": {
                  "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                  "contentId": "histVid_003",
                  "contentImage": {
                    "overlays": [
                      { "thumbnailOverlayProgressBarViewModel": { "startPercent": 25 } },
                      { "thumbnailBadgeViewModel": { "text": "04:00" } }
                    ]
                  }
                }
              },
              { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "HIST_P2" } } } }
            ]
          }
        }
        """

        let page2JSON = """
        {
          "onResponseReceivedActions": [{
            "appendContinuationItemsAction": {
              "continuationItems": [
                {
                  "videoRenderer": {
                    "videoId": "histVid_001",
                    "lengthText": { "simpleText": "10:00" },
                    "thumbnailOverlays": [{ "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 80 } }]
                  }
                },
                { "videoRenderer": { "videoId": "histVid_004", "lengthText": { "simpleText": "5:00" } } },
                { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "HIST_P2" } } } }
              ]
            }
          }]
        }
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            #expect(url == InnerTubeClient.defaultBrowseEndpoint)
            let json = try decodeJSONObject(from: request)
            let browseId = json["browseId"] as? String ?? ""
            let continuation = json["continuation"] as? String ?? ""
            requestsSeen.update { $0.append(["browseId": browseId, "continuation": continuation]) }
            let body = browseId == "FEhistory" ? page1JSON : page2JSON
            return (makeJSONResponse(url: url), Data(body.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let clock = FixedClock(nowUnix: 1_765_960_000)
        let store = InnerTubeProfileStore(keyValueStore: InMemoryKeyValueStore(), session: session)
        let client = InnerTubeClient(auth: StubAuthProvider(), profileStore: store, session: session, clock: clock)
        let entries = try await client.fetchHistory(maxPages: 5)

        #expect(requestsSeen.value.count == 2)
        #expect(requestsSeen.value[0]["browseId"] == "FEhistory")
        #expect(requestsSeen.value[1]["continuation"] == "HIST_P2")
        #expect(entries.count == 4)
        #expect(entries.allSatisfy { $0.source == .ytHistorySync && $0.watchedAt == 1_765_960_000 })

        #expect(entries[0].videoId == "histVid_001")
        #expect(entries[0].percentWatched == 80)
        #expect(entries[0].progressSec == 480)

        #expect(entries[1].videoId == "histVid_002")
        #expect(entries[1].percentWatched == 100)
        #expect(entries[1].progressSec == 3750)

        #expect(entries[2].videoId == "histVid_003")
        #expect(entries[2].percentWatched == 25)
        #expect(entries[2].progressSec == 60)

        #expect(entries[3].videoId == "histVid_004")
        #expect(entries[3].percentWatched == 100)
        #expect(entries[3].progressSec == 300)
    }

    @Test("Quota-free FEsubscriptions parses channelRenderer, gridChannelRenderer, and UC guideEntryRenderer")
    func fetchSubscriptionsMultiPage() async throws {
        let page1JSON = """
        {
          "contents": {
            "items": [
              {
                "channelRenderer": {
                  "channelId": "UC_TECH_CHANNEL_01",
                  "title": { "simpleText": "Silicon Deep Dives" },
                  "navigationEndpoint": {
                    "browseEndpoint": { "browseId": "UC_TECH_CHANNEL_01", "canonicalBaseUrl": "/@silicondeepdives" }
                  },
                  "thumbnail": {
                    "thumbnails": [
                      { "url": "//yt3.ggpht.com/small.jpg", "width": 88 },
                      { "url": "//yt3.ggpht.com/large.jpg", "width": 240 }
                    ]
                  }
                }
              },
              {
                "guideEntryRenderer": {
                  "formattedTitle": { "simpleText": "History" },
                  "navigationEndpoint": { "browseEndpoint": { "browseId": "FEhistory" } }
                }
              },
              {
                "guideEntryRenderer": {
                  "formattedTitle": { "simpleText": "Space Flight Daily" },
                  "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_SPACE_02" } },
                  "thumbnail": { "thumbnails": [{ "url": "https://yt3.ggpht.com/space.jpg", "width": 176 }] }
                }
              },
              { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "SUBS_P2" } } } }
            ]
          }
        }
        """

        let page2JSON = """
        {
          "onResponseReceivedActions": [{
            "appendContinuationItemsAction": {
              "continuationItems": [{
                "gridChannelRenderer": {
                  "channelId": "UC_AUDIO_LAB_03",
                  "title": { "runs": [{ "text": "Broadcast Audio Lab" }] },
                  "thumbnail": { "thumbnails": [{ "url": "https://yt3.ggpht.com/audio.jpg", "width": 176 }] }
                }
              }]
            }
          }]
        }
        """

        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let json = try decodeJSONObject(from: request)
            if json["browseId"] as? String == "FEsubscriptions" {
                return (makeJSONResponse(url: url), Data(page1JSON.utf8))
            }
            #expect(json["continuation"] as? String == "SUBS_P2")
            return (makeJSONResponse(url: url), Data(page2JSON.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let store = InnerTubeProfileStore(keyValueStore: InMemoryKeyValueStore(), session: session)
        let client = InnerTubeClient(auth: StubAuthProvider(), profileStore: store, session: session)
        let channels = try await client.fetchSubscriptions(maxPages: 3)

        #expect(channels.count == 3)
        #expect(channels.allSatisfy { $0.isSubscribed })
        #expect(channels[0].channelId == "UC_TECH_CHANNEL_01")
        #expect(channels[0].title == "Silicon Deep Dives")
        #expect(channels[0].handle == "@silicondeepdives")
        #expect(channels[0].thumbnailURL == "https://yt3.ggpht.com/large.jpg")
        #expect(channels[1].channelId == "UC_SPACE_02")
        #expect(channels[1].title == "Space Flight Daily")
        #expect(channels[1].thumbnailURL == "https://yt3.ggpht.com/space.jpg")
        #expect(channels[2].channelId == "UC_AUDIO_LAB_03")
        #expect(channels[2].title == "Broadcast Audio Lab")
        #expect(channels[2].thumbnailURL == "https://yt3.ggpht.com/audio.jpg")
    }

    @Test("Archived livestream VODs are not misclassified as live, URLError.cancelled maps to CancellationError, and HTTP 401 retries once via forced refresh")
    func archivedLivestreamCancellationAnd401Retry() async throws {
        // 1. Archived livestream VOD (`isLiveContent: true`, `isLive: false`, `lengthSeconds: "3600"`) -> isLive == false
        let archivedVODJSON = """
        {
          "playabilityStatus": { "status": "OK" },
          "videoDetails": {
            "videoId": "dQw4w9WgXcQ",
            "lengthSeconds": "3600",
            "isLive": false,
            "isLiveContent": true
          },
          "streamingData": {
            "hlsManifestUrl": "https://manifest.googlevideo.com/api/manifest/hls_variant/archived.m3u8"
          }
        }
        """

        actor RotatingAuthProvider: AuthProviding {
            private var currentToken = "expired-token-1"
            private(set) var refreshCalls = 0
            func currentTokens() async throws -> OAuthTokenSet? { nil }
            func validAccessToken() async throws -> String { currentToken }
            func forceRefreshAccessToken(ifMatching failedAccessToken: String?) async throws -> String {
                refreshCalls += 1
                if failedAccessToken == currentToken || failedAccessToken == nil {
                    currentToken = "fresh-token-2"
                }
                return currentToken
            }
            func signOut() async throws {}
            func isSignedIn() async -> Bool { true }
        }

        let auth = RotatingAuthProvider()
        let (session, sessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let header = request.value(forHTTPHeaderField: "Authorization") ?? ""
            if header == "Bearer expired-token-1" {
                let unauthorized = HTTPURLResponse(
                    url: url,
                    statusCode: 401,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (unauthorized, Data("{}".utf8))
            }
            #expect(header == "Bearer fresh-token-2")
            return (makeJSONResponse(url: url), Data(archivedVODJSON.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: sessionId) }

        let store = InnerTubeProfileStore(keyValueStore: InMemoryKeyValueStore(), session: session)
        let client = InnerTubeClient(auth: auth, profileStore: store, session: session)
        let resolution = try await client.resolveStream(videoId: "dQw4w9WgXcQ")

        #expect(resolution.isLive == false)
        #expect(resolution.durationSec == 3600)
        #expect(await auth.refreshCalls == 1)

        // 2. URLError(.cancelled) maps directly to CancellationError (never DomainError.networkError)
        let (cancelSession, cancelId) = MockURLProtocol.makeSession { _ in
            throw URLError(.cancelled)
        }
        defer { MockURLProtocol.unregister(sessionId: cancelId) }
        let cancelClient = InnerTubeClient(auth: StubAuthProvider(), profileStore: store, session: cancelSession)
        var caughtCancellation = false
        do {
            _ = try await cancelClient.resolveStream(videoId: "dQw4w9WgXcQ")
        } catch is CancellationError {
            caughtCancellation = true
        }
        #expect(caughtCancellation == true)

        // 3. InnerTubeProfileStore respects newer KVS `updatedAt` over older remote JSON
        let olderRemoteBundle = InnerTubeProfileBundle(
            updatedAt: 100,
            primary: InnerTubeProfileBundle.compiledDefault.primary,
            fallback: InnerTubeProfileBundle.compiledDefault.fallback
        )
        let newerKVSBundle = InnerTubeProfileBundle(
            updatedAt: 500,
            primary: InnerTubeClientProfile(
                profileId: .visionOS,
                clientName: "VISIONOS",
                clientVersion: "9.99",
                userAgent: "CustomOverrideUA/9.99",
                osName: "visionOS",
                osVersion: "2.0",
                deviceModel: "RealityDevice14,1",
                clientNameHeaderId: "101"
            ),
            fallback: InnerTubeProfileBundle.compiledDefault.fallback
        )
        let remoteData = try JSONEncoder().encode(olderRemoteBundle)
        let (profileSession, profileSessionId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            return (makeJSONResponse(url: url), remoteData)
        }
        defer { MockURLProtocol.unregister(sessionId: profileSessionId) }

        let kvs = InMemoryKeyValueStore()
        kvs.set(try JSONEncoder().encode(newerKVSBundle), forKey: InnerTubeProfileStore.kvsStorageKey)
        let profileStore = InnerTubeProfileStore(
            remoteURL: URL(string: "https://example.com/profiles.json")!,
            keyValueStore: kvs,
            session: profileSession
        )
        let loaded = await profileStore.loadProfiles(forceRefresh: true)
        #expect(loaded.primary.clientVersion == "9.99")
        let loadedSource = await profileStore.lastLoadedSource
        #expect(loadedSource == .keyValueStore)

        // 4. Paginated browse reuses 401-refreshed accessToken on subsequent pages (no repeat 401 on page 2)
        let pageAuth = RotatingAuthProvider()
        let seenHeaders = LockedBox<[String]>([])
        let page1SubJSON = """
        {
          "contents": {
            "items": [
              {
                "channelRenderer": {
                  "channelId": "UC_PAGED_01",
                  "title": { "simpleText": "Paged Creator 1" }
                }
              },
              { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "NEXT_P2" } } } }
            ]
          }
        }
        """
        let page2SubJSON = """
        {
          "onResponseReceivedActions": [{
            "appendContinuationItemsAction": {
              "continuationItems": [{
                "gridChannelRenderer": {
                  "channelId": "UC_PAGED_02",
                  "title": { "runs": [{ "text": "Paged Creator 2" }] }
                }
              }]
            }
          }]
        }
        """
        let (pagedSession, pagedId) = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            let header = request.value(forHTTPHeaderField: "Authorization") ?? ""
            seenHeaders.update { $0.append(header) }
            if header == "Bearer expired-token-1" {
                return (makeJSONResponse(url: url, statusCode: 401), Data("{}".utf8))
            }
            let json = try decodeJSONObject(from: request)
            if json["browseId"] as? String == "FEsubscriptions" {
                return (makeJSONResponse(url: url), Data(page1SubJSON.utf8))
            }
            return (makeJSONResponse(url: url), Data(page2SubJSON.utf8))
        }
        defer { MockURLProtocol.unregister(sessionId: pagedId) }
        let pagedClient = InnerTubeClient(auth: pageAuth, profileStore: store, session: pagedSession)
        let pagedChannels = try await pagedClient.fetchSubscriptions(maxPages: 3)
        #expect(pagedChannels.count == 2)
        #expect(await pageAuth.refreshCalls == 1)
        #expect(seenHeaders.value == ["Bearer expired-token-1", "Bearer fresh-token-2", "Bearer fresh-token-2"])
    }
}
