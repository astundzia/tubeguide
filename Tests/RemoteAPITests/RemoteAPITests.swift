import Foundation
import Testing
import TubeGuideDomain
import TubeGuideRemoteAPI

@Suite("Remote Control REST API (Auth, Parser, Router, Config Store, Live Loopback Server)")
struct RemoteAPITests {
    private actor MockControlHandler: RemoteAPIControlHandler {
        var isPlaying = true
        var isMuted = false
        var isCaptionsEnabled = false
        var isSubscribed = false
        var recordWatchHistory = true
        var lastMarkedWatchedVideoId: String?
        var lastRegenerateRequest: (themeId: String?, channelNumber: Int?, fetchFresh: Bool)?
        var volume = 0.8
        var activeThemeId = "t-science"
        var audioMode: AudioNormalizationMode = .standardBroadcast
        var speechMode: SpeechEnhancementMode = .off
        var lastAction: String?
        var lastSkipScope: VideoSkipScope?
        var lastSkipVideoId: String?
        var lastBlockScope: RemoteAPIBlockScope?
        var lastChannelRequest: RemoteAPIChannelChangeRequest?

        func getStatus() async -> RemoteAPIStatusResponse {
            RemoteAPIStatusResponse(
                isPlaying: isPlaying,
                isMuted: isMuted,
                isCaptionsEnabled: isCaptionsEnabled,
                volume: volume,
                isFullScreen: false,
                recordWatchHistory: recordWatchHistory,
                audioNormalizationMode: audioMode.rawValue,
                speechEnhancementMode: speechMode.rawValue,
                activeChannel: RemoteAPIChannelSummary(
                    themeId: activeThemeId,
                    channelNumber: 6,
                    formattedChannelNumber: "CH 06",
                    name: "Science & Space",
                    slotCount: 12,
                    nowAiringTitle: "Quantum Engines"
                ),
                nowAiring: RemoteAPIVideoSummary(
                    videoId: "vid_q1",
                    title: "Quantum Engines",
                    channelId: "UC_SCI",
                    channelTitle: "Space Lab",
                    isSubscribed: isSubscribed,
                    elapsedSec: 120,
                    durationSec: 900
                ),
                nextUp: nil
            )
        }

        func listChannels() async -> [RemoteAPIChannelSummary] {
            [
                RemoteAPIChannelSummary(
                    themeId: "t-all",
                    channelNumber: 2,
                    formattedChannelNumber: "CH 02",
                    name: "All Subscriptions",
                    slotCount: 24,
                    nowAiringTitle: "Daily Brief"
                ),
                RemoteAPIChannelSummary(
                    themeId: "t-science",
                    channelNumber: 6,
                    formattedChannelNumber: "CH 06",
                    name: "Science & Space",
                    slotCount: 12,
                    nowAiringTitle: "Quantum Engines"
                )
            ]
        }

        func skip(scope: VideoSkipScope, themeId: String?, videoId: String?) async throws -> RemoteAPICommandResult {
            lastAction = "skip"
            lastSkipScope = scope
            lastSkipVideoId = videoId
            return RemoteAPICommandResult(
                action: "skip",
                message: "Skipped (\(scope.rawValue))",
                status: await getStatus()
            )
        }

        func block(scope: RemoteAPIBlockScope, channelId: String?, themeId: String?) async throws -> RemoteAPICommandResult {
            lastAction = "block"
            lastBlockScope = scope
            return RemoteAPICommandResult(
                action: "block",
                message: "Blocked (\(scope.rawValue))",
                status: await getStatus()
            )
        }

        func changeChannel(_ request: RemoteAPIChannelChangeRequest) async throws -> RemoteAPICommandResult {
            lastAction = "channel"
            lastChannelRequest = request
            if let themeId = request.themeId {
                activeThemeId = themeId
            } else if request.channelNumber == 2 {
                activeThemeId = "t-all"
            }
            return RemoteAPICommandResult(
                action: "channel",
                message: "Changed channel",
                status: await getStatus()
            )
        }

        func pause() async -> RemoteAPICommandResult {
            isPlaying = false
            lastAction = "pause"
            return RemoteAPICommandResult(action: "pause", message: "Paused", status: await getStatus())
        }

        func play() async -> RemoteAPICommandResult {
            isPlaying = true
            lastAction = "play"
            return RemoteAPICommandResult(action: "play", message: "Playing", status: await getStatus())
        }

        func togglePlay() async -> RemoteAPICommandResult {
            isPlaying.toggle()
            lastAction = "toggle-play"
            return RemoteAPICommandResult(action: "toggle-play", message: "Toggled", status: await getStatus())
        }

        func setMuted(_ muted: Bool?) async -> RemoteAPICommandResult {
            isMuted = muted ?? !isMuted
            lastAction = "mute"
            return RemoteAPICommandResult(action: "mute", message: "Mute updated", status: await getStatus())
        }

        func setVolume(_ volume: Double) async -> RemoteAPICommandResult {
            self.volume = volume
            if volume > 0 { isMuted = false }
            lastAction = "volume"
            return RemoteAPICommandResult(action: "volume", message: "Volume updated", status: await getStatus())
        }

        func setOrCycleAudioNorm(_ mode: AudioNormalizationMode?) async throws -> RemoteAPICommandResult {
            audioMode = mode ?? audioMode.nextQuickToggle
            lastAction = "audio-norm"
            return RemoteAPICommandResult(action: "audio-norm", message: "Audio norm updated", status: await getStatus())
        }

        func setOrToggleCaptions(_ enabled: Bool?) async -> RemoteAPICommandResult {
            isCaptionsEnabled = enabled ?? !isCaptionsEnabled
            lastAction = "captions"
            return RemoteAPICommandResult(action: "captions", message: "Captions updated", status: await getStatus())
        }

        func setOrCycleSpeechEnhancement(_ mode: SpeechEnhancementMode?) async throws -> RemoteAPICommandResult {
            speechMode = mode ?? speechMode.nextToggle
            lastAction = "voice-enhance"
            return RemoteAPICommandResult(action: "voice-enhance", message: "Voice enhance updated", status: await getStatus())
        }

        func setChannelSubscription(channelId: String?, subscribed: Bool?) async throws -> RemoteAPICommandResult {
            isSubscribed = subscribed ?? !isSubscribed
            lastAction = "subscribe"
            return RemoteAPICommandResult(action: "subscribe", message: "Subscription updated", status: await getStatus())
        }

        func setOrToggleRecordWatchHistory(_ enabled: Bool?) async -> RemoteAPICommandResult {
            recordWatchHistory = enabled ?? !recordWatchHistory
            lastAction = "record-history"
            return RemoteAPICommandResult(action: "record-history", message: "Record history updated", status: await getStatus())
        }

        func markWatched(videoId: String?) async throws -> RemoteAPICommandResult {
            lastMarkedWatchedVideoId = videoId ?? "vid_q1"
            lastAction = "mark-watched"
            return RemoteAPICommandResult(action: "mark-watched", message: "Marked watched", status: await getStatus())
        }

        func regenerateGuide(themeId: String?, channelNumber: Int?, fetchFresh: Bool) async throws -> RemoteAPICommandResult {
            lastRegenerateRequest = (themeId: themeId, channelNumber: channelNumber, fetchFresh: fetchFresh)
            lastAction = "guide-regenerate"
            return RemoteAPICommandResult(action: "guide-regenerate", message: "Regenerated lineup", status: await getStatus())
        }
    }

    @Test("Configuration store persists 0600 file, generates 256-bit URL-safe tokens, and rotates cleanly")
    func configStoreEnforces0600PermissionsAndTokenRotation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-remote-api-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("remote-api-config.json")
        let store = RemoteAPIConfigurationStore(fileURL: fileURL)

        let created = store.loadOrCreateDefault()
        #expect(created.isEnabled == true)
        #expect(created.allowLAN == false)
        #expect(created.port == RemoteAPIConfiguration.defaultPort)
        #expect(created.bearerToken.count >= 40)

        var st = stat()
        #expect(stat(fileURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let reloaded = try #require(store.load())
        #expect(reloaded == created)

        let rotated = try store.regenerateToken()
        #expect(rotated.bearerToken != created.bearerToken)
        #expect(rotated.bearerToken.count >= 40)
    }

    @Test("Constant-time Bearer token check accepts exact matches and rejects missing/malformed/wrong tokens")
    func bearerAuthVerification() {
        let token = "secret_token_ABC123"
        #expect(RemoteAPIAuth.isAuthorized(authorizationHeader: "Bearer \(token)", expectedToken: token) == true)
        #expect(RemoteAPIAuth.isAuthorized(authorizationHeader: "bearer \(token)", expectedToken: token) == true)
        #expect(RemoteAPIAuth.isAuthorized(authorizationHeader: "Bearer wrong_token", expectedToken: token) == false)
        #expect(RemoteAPIAuth.isAuthorized(authorizationHeader: "Basic \(token)", expectedToken: token) == false)
        #expect(RemoteAPIAuth.isAuthorized(authorizationHeader: nil, expectedToken: token) == false)
        #expect(RemoteAPIAuth.isAuthorized(authorizationHeader: "Bearer \(token)", expectedToken: "") == false)
    }

    @Test("HTTP parser handles valid requests, query stripping, partial chunks, and oversized 413 rejections")
    func httpParserHandlesFramingAndLimits() throws {
        let raw = "POST /api/v1/player/skip?ignored=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer tok\r\nContent-Length: 16\r\n\r\n{\"scope\":\"once\"}"
        let parsed = RemoteHTTPParser.parse(Data(raw.utf8))
        guard case .complete(let req) = parsed else {
            Issue.record("Expected complete parse, got \(parsed)")
            return
        }
        #expect(req.method == "POST")
        #expect(req.path == "/api/v1/player/skip")
        #expect(req.headers["authorization"] == "Bearer tok")
        #expect(String(data: req.body, encoding: .utf8) == "{\"scope\":\"once\"}")

        // Truncated body -> incomplete
        let partial = RemoteHTTPParser.parse(Data(raw.dropLast(4).utf8))
        #expect(partial == .incomplete)

        // Oversized buffer -> 413
        let huge = Data(repeating: 0x41, count: RemoteHTTPParser.maxRequestBytes + 1)
        let hugeResult = RemoteHTTPParser.parse(huge)
        if case .invalid(let status, _) = hugeResult {
            #expect(status == 413)
        } else {
            Issue.record("Expected 413 invalid result")
        }
    }

    @Test("HTTP parser prevents Int.max Content-Length overflow crash and rejects smuggling headers and bad request lines")
    func httpParserRejectsOverflowSmugglingAndDuplicateHeaders() throws {
        // 1. Content-Length: Int.max (9223372036854775807) -> 413 without integer overflow trap
        let overflowReq = "POST /api/v1/player/pause HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 9223372036854775807\r\n\r\n"
        let overflowResult = RemoteHTTPParser.parse(Data(overflowReq.utf8))
        if case .invalid(let status, _) = overflowResult {
            #expect(status == 413)
        } else {
            Issue.record("Expected 413 for Int.max Content-Length, got \(overflowResult)")
        }

        // 2. Duplicate Content-Length -> 400
        let dupCLReq = "POST /api/v1/player/pause HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\ncontent-length: 2\r\n\r\n{}"
        let dupCLResult = RemoteHTTPParser.parse(Data(dupCLReq.utf8))
        if case .invalid(let status, _) = dupCLResult {
            #expect(status == 400)
        } else {
            Issue.record("Expected 400 for duplicate Content-Length, got \(dupCLResult)")
        }

        // 3. Duplicate Host -> 400
        let dupHostReq = "GET /api/v1/status HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: evil.example\r\n\r\n"
        if case .invalid(let status, _) = RemoteHTTPParser.parse(Data(dupHostReq.utf8)) {
            #expect(status == 400)
        } else {
            Issue.record("Expected 400 for duplicate Host")
        }

        // 4. Duplicate Authorization -> 400
        let dupAuthReq = "GET /api/v1/status HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer a\r\nauthorization: Bearer b\r\n\r\n"
        if case .invalid(let status, _) = RemoteHTTPParser.parse(Data(dupAuthReq.utf8)) {
            #expect(status == 400)
        } else {
            Issue.record("Expected 400 for duplicate Authorization")
        }

        // 5. Transfer-Encoding -> 501
        let teReq = "POST /api/v1/player/pause HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
        if case .invalid(let status, _) = RemoteHTTPParser.parse(Data(teReq.utf8)) {
            #expect(status == 501)
        } else {
            Issue.record("Expected 501 for Transfer-Encoding")
        }

        // 6. Request line must have 3 parts with HTTP/1.0 or HTTP/1.1
        let missingVersionReq = "GET /api/v1/status\r\nHost: 127.0.0.1\r\n\r\n"
        if case .invalid(let status, _) = RemoteHTTPParser.parse(Data(missingVersionReq.utf8)) {
            #expect(status == 400)
        } else {
            Issue.record("Expected 400 for 2-part request line")
        }

        let badVersionReq = "GET /api/v1/status HTTP/2.0\r\nHost: 127.0.0.1\r\n\r\n"
        if case .invalid(let status, _) = RemoteHTTPParser.parse(Data(badVersionReq.utf8)) {
            #expect(status == 400)
        } else {
            Issue.record("Expected 400 for unsupported HTTP version")
        }

        // 7. RemoteHTTPRequest.init does not trap on mixed-case duplicate header keys
        let reqWithMixedCase = RemoteHTTPRequest(
            method: "GET",
            path: "/api/v1/status",
            headers: ["Authorization": "Bearer first", "authorization": "Bearer second"]
        )
        #expect(reqWithMixedCase.headers.count == 1)
        #expect(reqWithMixedCase.headers["authorization"] != nil)
    }

    @Test("Configuration store excludes file from backup and rejects oversized config files on load")
    func configStoreBackupExclusionAndSizeCap() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-remote-api-cap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("remote-api-config.json")
        let store = RemoteAPIConfigurationStore(fileURL: fileURL)
        let saved = RemoteAPIConfiguration()
        try store.save(saved)

        let values = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)

        // Overwrite with an oversized file exceeding maxConfigFileBytes -> load() must safely return nil.
        let oversized = Data(repeating: 0x20, count: RemoteAPIConfigurationStore.maxConfigFileBytes + 1024)
        try oversized.write(to: fileURL)
        #expect(store.load() == nil)
    }

    @Test("REST router authenticates and dispatches skip, block, channel, pause, mute, volume, and status")
    func routerDispatchesAllControlEndpoints() async throws {
        let token = "test_bearer_token_999"
        let authHeader = ["authorization": "Bearer \(token)"]
        let handler = MockControlHandler()

        // 1. Unauthorized -> 401 with WWW-Authenticate
        let unauth = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "GET", path: "/api/v1/status"),
            expectedToken: token,
            handler: handler
        )
        #expect(unauth.statusCode == 401)
        #expect(unauth.headers["WWW-Authenticate"]?.contains("Bearer") == true)

        // 2. Skip 30 days
        let skipResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/skip", headers: authHeader, body: Data("{\"scope\":\"30d\"}".utf8)),
            expectedToken: token,
            handler: handler
        )
        #expect(skipResp.statusCode == 200)
        #expect(await handler.lastSkipScope == .thirtyDays)

        // 3. Block channel globally
        let blockResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/block", headers: authHeader, body: Data("{\"scope\":\"global\"}".utf8)),
            expectedToken: token,
            handler: handler
        )
        #expect(blockResp.statusCode == 200)
        #expect(await handler.lastBlockScope == .global)

        // 4. Change channel by number
        let chanResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/channel", headers: authHeader, body: Data("{\"channelNumber\":2}".utf8)),
            expectedToken: token,
            handler: handler
        )
        #expect(chanResp.statusCode == 200)
        #expect(await handler.activeThemeId == "t-all")

        // 5. Pause & Play
        let pauseResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/pause", headers: authHeader),
            expectedToken: token,
            handler: handler
        )
        #expect(pauseResp.statusCode == 200)
        #expect(await handler.isPlaying == false)

        // 6. Mute toggle & Volume (percentage scale and 0..1 scale)
        let muteResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/mute", headers: authHeader),
            expectedToken: token,
            handler: handler
        )
        #expect(muteResp.statusCode == 200)
        #expect(await handler.isMuted == true)

        let volResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/volume", headers: authHeader, body: Data("{\"volume\":45}".utf8)),
            expectedToken: token,
            handler: handler
        )
        #expect(volResp.statusCode == 200)
        #expect(abs((await handler.volume) - 0.45) < 1e-6)
        #expect(await handler.isMuted == false)

        // 7. Wrong HTTP verb -> 405 Method Not Allowed
        let badVerb = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "GET", path: "/api/v1/player/skip", headers: authHeader),
            expectedToken: token,
            handler: handler
        )
        #expect(badVerb.statusCode == 405)
        #expect(badVerb.headers["Allow"] == "POST")

        // 8. Unknown path -> 404
        let notFound = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "GET", path: "/api/v1/does-not-exist", headers: authHeader),
            expectedToken: token,
            handler: handler
        )
        #expect(notFound.statusCode == 404)
    }

    @Test("Live loopback RemoteAPIServer serves authenticated HTTP requests over TCP and stops cleanly")
    func liveLoopbackServerIntegration() async throws {
        let token = RemoteAPIConfiguration.generateBearerToken()
        let config = RemoteAPIConfiguration(
            isEnabled: true,
            port: 0,
            allowLAN: false,
            bearerToken: token
        )
        let handler = MockControlHandler()
        let server = RemoteAPIServer()
        let port = try await server.start(configuration: config, handler: handler)
        #expect(port > 0)

        defer {
            Task { await server.stop() }
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1. Unauthorized GET /api/v1/status -> 401
        let statusURL = try #require(URL(string: "http://127.0.0.1:\(port)/api/v1/status"))
        let (_, unauthResp) = try await session.data(from: statusURL)
        let unauthHTTP = try #require(unauthResp as? HTTPURLResponse)
        #expect(unauthHTTP.statusCode == 401)

        // 2. Authorized GET /api/v1/status -> 200 JSON
        var authGet = URLRequest(url: statusURL)
        authGet.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (statusData, okResp) = try await session.data(for: authGet)
        let okHTTP = try #require(okResp as? HTTPURLResponse)
        #expect(okHTTP.statusCode == 200)
        let decodedStatus = try JSONDecoder().decode(RemoteAPIStatusResponse.self, from: statusData)
        #expect(decodedStatus.activeChannel?.formattedChannelNumber == "CH 06")
        #expect(decodedStatus.volumePercent == 80)

        // 3. Authorized POST /api/v1/player/mute -> mutes player
        let muteURL = try #require(URL(string: "http://127.0.0.1:\(port)/api/v1/player/mute"))
        var mutePost = URLRequest(url: muteURL)
        mutePost.httpMethod = "POST"
        mutePost.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        mutePost.setValue("application/json", forHTTPHeaderField: "Content-Type")
        mutePost.httpBody = Data("{\"muted\":true}".utf8)
        let (muteData, muteResp) = try await session.data(for: mutePost)
        let muteHTTP = try #require(muteResp as? HTTPURLResponse)
        #expect(muteHTTP.statusCode == 200)
        let muteResult = try JSONDecoder().decode(RemoteAPICommandResult.self, from: muteData)
        #expect(muteResult.ok == true)
        #expect(muteResult.status?.isMuted == true)

        await server.stop()
        #expect(await server.isRunning == false)
    }

    @Test("Router handles captions, voice-enhance, and subscribe endpoints")
    func captionsVoiceEnhanceAndSubscribeRoutes() async throws {
        let token = "test-bearer-xyz"
        let handler = MockControlHandler()
        let headers = ["Authorization": "Bearer \(token)"]

        // Toggle captions -> true
        let ccResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/captions", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(ccResp.statusCode == 200)
        let ccRes = try JSONDecoder().decode(RemoteAPICommandResult.self, from: ccResp.body)
        #expect(ccRes.status?.isCaptionsEnabled == true)

        // Set dialogue_clarity via alias 'interrogation'
        let voiceResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(
                method: "POST",
                path: "/api/v1/player/voice-enhance",
                headers: headers,
                body: Data("{\"mode\":\"interrogation\"}".utf8)
            ),
            expectedToken: token,
            handler: handler
        )
        #expect(voiceResp.statusCode == 200)
        let voiceRes = try JSONDecoder().decode(RemoteAPICommandResult.self, from: voiceResp.body)
        #expect(voiceRes.status?.speechEnhancementMode == SpeechEnhancementMode.dialogueClarity.rawValue)

        // Subscribe to current channel
        let subResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(
                method: "POST",
                path: "/api/v1/player/subscribe",
                headers: headers,
                body: Data("{\"subscribed\":true}".utf8)
            ),
            expectedToken: token,
            handler: handler
        )
        #expect(subResp.statusCode == 200)
        let subRes = try JSONDecoder().decode(RemoteAPICommandResult.self, from: subResp.body)
        #expect(subRes.status?.nowAiring?.isSubscribed == true)
    }

    @Test("KISS zero-body REST routes control next/previous/numbered channel, untune, skip presets, volume step, record-history, and mark-watched")
    func kissZeroBodyEndpointsDispatchCleanly() async throws {
        let token = "kiss-token-123"
        let handler = MockControlHandler()
        let headers = ["Authorization": "Bearer \(token)"]

        // Next channel (delta: +1)
        let nextResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/channel/next", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(nextResp.statusCode == 200)
        #expect(await handler.lastChannelRequest?.delta == 1)

        // Previous channel (delta: -1) via both /previous and /prev
        let prevResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/channel/previous", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(prevResp.statusCode == 200)
        #expect(await handler.lastChannelRequest?.delta == -1)

        let prevAliasResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/channel/prev", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(prevAliasResp.statusCode == 200)
        #expect(await handler.lastChannelRequest?.delta == -1)

        // Direct numbered channel route (/channel/2)
        let directCh = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/channel/2", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(directCh.statusCode == 200)
        #expect(await handler.lastChannelRequest?.channelNumber == 2)
        #expect(await handler.activeThemeId == "t-all")

        // Untune
        let untuneResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/untune", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(untuneResp.statusCode == 200)
        #expect(await handler.lastChannelRequest?.untune == true)

        // Skip presets (/skip/30d and /skip/forever)
        let skip30 = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/skip/30d", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(skip30.statusCode == 200)
        #expect(await handler.lastSkipScope == .thirtyDays)

        let skipForever = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/skip/forever", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(skipForever.statusCode == 200)
        #expect(await handler.lastSkipScope == .forever)

        // Volume step up / down
        let volUp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/volume/up", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(volUp.statusCode == 200)
        #expect(abs((await handler.volume) - 0.85) < 1e-6)

        let volDown = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/volume/down", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(volDown.statusCode == 200)
        #expect(abs((await handler.volume) - 0.80) < 1e-6)

        // Record Watch History off / on / toggle
        let recOff = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/record-history/off", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(recOff.statusCode == 200)
        let recOffRes = try JSONDecoder().decode(RemoteAPICommandResult.self, from: recOff.body)
        #expect(recOffRes.status?.recordWatchHistory == false)

        let recToggle = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/record-history", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(recToggle.statusCode == 200)
        let recToggleRes = try JSONDecoder().decode(RemoteAPICommandResult.self, from: recToggle.body)
        #expect(recToggleRes.status?.recordWatchHistory == true)

        // Mark current video watched (100%)
        let markWatched = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/mark-watched", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(markWatched.statusCode == 200)
        #expect(await handler.lastMarkedWatchedVideoId == "vid_q1")
    }

    @Test("RemoteAPIServer restricts LAN peers strictly to private RFC 1918 / RFC 4193 / link-local ranges, router blocks bad Host/Origin, and store enforces 0600 on load")
    func remoteAPIPhase4SecurityHardening() async throws {
        // 1. Peer IP allowlist
        #expect(RemoteAPIServer.isAllowedPeerIP("127.0.0.1", allowLAN: false) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("::1", allowLAN: false) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("192.168.1.50", allowLAN: false) == false)
        #expect(RemoteAPIServer.isAllowedPeerIP("10.0.0.5", allowLAN: true) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("172.16.4.2", allowLAN: true) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("192.168.1.50", allowLAN: true) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("169.254.10.2", allowLAN: true) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("fd12:3456:789a::1", allowLAN: true) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("fe80::1%en0", allowLAN: true) == true)
        #expect(RemoteAPIServer.isAllowedPeerIP("::ffff:192.168.1.9", allowLAN: true) == true)
        // Public IPv4 & IPv6 MUST be rejected even when allowLAN == true
        #expect(RemoteAPIServer.isAllowedPeerIP("8.8.8.8", allowLAN: true) == false)
        #expect(RemoteAPIServer.isAllowedPeerIP("172.32.0.1", allowLAN: true) == false)
        #expect(RemoteAPIServer.isAllowedPeerIP("2606:4700:4700::1111", allowLAN: true) == false)
        #expect(RemoteAPIServer.isAllowedPeerIP("::ffff:8.8.8.8", allowLAN: true) == false)

        // 2. HTTP/1.1 requires Host header
        let noHostReq = "GET /api/v1/status HTTP/1.1\r\nAuthorization: Bearer tok\r\n\r\n"
        if case .invalid(let code, _) = RemoteHTTPParser.parse(Data(noHostReq.utf8)) {
            #expect(code == 400)
        } else {
            Issue.record("Expected 400 when HTTP/1.1 request lacks Host header")
        }

        // 3. Router rejects DNS-rebinding Host and browser Origin with 403 and no WWW-Authenticate leak
        let handler = MockControlHandler()
        let badHost = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "GET", path: "/api/v1/status", headers: ["Host": "evil.example:17842"]),
            expectedToken: "tok",
            handler: handler,
            allowLAN: false,
            listeningPort: 17842
        )
        #expect(badHost.statusCode == 403)
        #expect(badHost.headers["WWW-Authenticate"] == nil)

        let badOrigin = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(
                method: "GET",
                path: "/api/v1/status",
                headers: ["Host": "127.0.0.1:17842", "Origin": "https://evil.example"]
            ),
            expectedToken: "tok",
            handler: handler,
            allowLAN: false,
            listeningPort: 17842
        )
        #expect(badOrigin.statusCode == 403)
        #expect(badOrigin.headers["WWW-Authenticate"] == nil)

        // 4. RemoteAPIConfigurationStore rejects world/group-readable 0644 config file on load
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-remote-perms-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("remote-api-config.json")
        let store = RemoteAPIConfigurationStore(fileURL: fileURL)
        try store.save(RemoteAPIConfiguration(isEnabled: true, port: 17842, allowLAN: false, bearerToken: "secret-tok"))
        #expect(store.load()?.bearerToken == "secret-tok")
        #expect(Darwin.chmod(fileURL.path, mode_t(0o644)) == 0)
        #expect(store.load() == nil)
    }

    @Test("POST /api/v1/guide/regenerate handles zero-body KISS call, JSON parameters, and returns 405 for GET")
    func guideRegenerateEndpoint() async throws {
        let token = "regen-tok-999"
        let handler = MockControlHandler()
        let headers = ["Authorization": "Bearer \(token)"]

        // GET -> 405 Method Not Allowed
        let getResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "GET", path: "/api/v1/guide/regenerate", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(getResp.statusCode == 405)
        #expect(getResp.headers["Allow"] == "POST")

        // Zero-body POST -> regenerates all channels with fetchFresh = true
        let defaultResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/guide/regenerate", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(defaultResp.statusCode == 200)
        let firstReq = try #require(await handler.lastRegenerateRequest)
        #expect(firstReq.themeId == nil)
        #expect(firstReq.channelNumber == nil)
        #expect(firstReq.fetchFresh == true)

        // JSON body -> scoped single channel without remote fetch
        let scopedResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(
                method: "POST",
                path: "/api/v1/guide/regenerate",
                headers: headers,
                body: Data("{\"themeId\":\"t-science\",\"fetchFresh\":false}".utf8)
            ),
            expectedToken: token,
            handler: handler
        )
        #expect(scopedResp.statusCode == 200)
        let secondReq = try #require(await handler.lastRegenerateRequest)
        #expect(secondReq.themeId == "t-science")
        #expect(secondReq.fetchFresh == false)
    }

    @Test("POST /api/v1/player/skip/show-less and JSON scope 'showLess' route to .showLessFromChannel")
    func skipShowLessEndpoints() async throws {
        let token = "show-less-tok"
        let handler = MockControlHandler()
        let headers = ["Authorization": "Bearer \(token)"]

        // 1. KISS zero-body endpoint
        let kissResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(method: "POST", path: "/api/v1/player/skip/show-less", headers: headers),
            expectedToken: token,
            handler: handler
        )
        #expect(kissResp.statusCode == 200)
        #expect(await handler.lastSkipScope == .showLessFromChannel)

        // 2. JSON parameterized endpoint
        let jsonResp = await RemoteAPIRouter.handle(
            RemoteHTTPRequest(
                method: "POST",
                path: "/api/v1/player/skip",
                headers: headers,
                body: Data("{\"scope\":\"showLess\"}".utf8)
            ),
            expectedToken: token,
            handler: handler
        )
        #expect(jsonResp.statusCode == 200)
        #expect(await handler.lastSkipScope == .showLessFromChannel)
    }
}
