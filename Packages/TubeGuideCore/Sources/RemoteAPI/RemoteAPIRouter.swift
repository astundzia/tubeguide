import Foundation
import TubeGuideDomain

// MARK: - Control Handler Protocol

public protocol RemoteAPIControlHandler: Sendable {
    func getStatus() async -> RemoteAPIStatusResponse
    func listChannels() async -> [RemoteAPIChannelSummary]
    func skip(scope: VideoSkipScope, themeId: String?, videoId: String?) async throws -> RemoteAPICommandResult
    func block(scope: RemoteAPIBlockScope, channelId: String?, themeId: String?) async throws -> RemoteAPICommandResult
    func changeChannel(_ request: RemoteAPIChannelChangeRequest) async throws -> RemoteAPICommandResult
    func pause() async -> RemoteAPICommandResult
    func play() async -> RemoteAPICommandResult
    func togglePlay() async -> RemoteAPICommandResult
    func setMuted(_ muted: Bool?) async -> RemoteAPICommandResult
    func setVolume(_ volume: Double) async -> RemoteAPICommandResult
    func setOrCycleAudioNorm(_ mode: AudioNormalizationMode?) async throws -> RemoteAPICommandResult
    func setOrToggleCaptions(_ enabled: Bool?) async -> RemoteAPICommandResult
    func setOrCycleSpeechEnhancement(_ mode: SpeechEnhancementMode?) async throws -> RemoteAPICommandResult
    func setChannelSubscription(channelId: String?, subscribed: Bool?) async throws -> RemoteAPICommandResult
    func setOrToggleRecordWatchHistory(_ enabled: Bool?) async -> RemoteAPICommandResult
    func markWatched(videoId: String?) async throws -> RemoteAPICommandResult
    func regenerateGuide(themeId: String?, channelNumber: Int?, fetchFresh: Bool) async throws -> RemoteAPICommandResult
}

public extension RemoteAPIControlHandler {
    func setOrToggleCaptions(_ enabled: Bool?) async -> RemoteAPICommandResult {
        RemoteAPICommandResult(ok: false, action: "captions", message: "Captions control not implemented.")
    }

    func setOrCycleSpeechEnhancement(_ mode: SpeechEnhancementMode?) async throws -> RemoteAPICommandResult {
        RemoteAPICommandResult(ok: false, action: "voice-enhance", message: "Voice enhancement not implemented.")
    }

    func setChannelSubscription(channelId: String?, subscribed: Bool?) async throws -> RemoteAPICommandResult {
        RemoteAPICommandResult(ok: false, action: "subscribe", message: "Subscription control not implemented.")
    }

    func setOrToggleRecordWatchHistory(_ enabled: Bool?) async -> RemoteAPICommandResult {
        RemoteAPICommandResult(ok: false, action: "record-history", message: "Record watch history control not implemented.")
    }

    func markWatched(videoId: String?) async throws -> RemoteAPICommandResult {
        RemoteAPICommandResult(ok: false, action: "mark-watched", message: "Mark watched control not implemented.")
    }

    func regenerateGuide(themeId: String?, channelNumber: Int?, fetchFresh: Bool) async throws -> RemoteAPICommandResult {
        _ = (themeId, channelNumber, fetchFresh)
        return RemoteAPICommandResult(ok: false, action: "guide-regenerate", message: "Guide regeneration not implemented.")
    }
}

// MARK: - HTTP Request / Response & Parser

public struct RemoteHTTPRequest: Sendable, Equatable {
    public var method: String
    public var path: String
    public var headers: [String: String]
    public var body: Data

    public init(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.headers = Dictionary(
            headers.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { _, new in new }
        )
        self.body = body
    }
}

public struct RemoteHTTPResponse: Sendable, Equatable {
    public var statusCode: Int
    public var reasonPhrase: String
    public var headers: [String: String]
    public var body: Data

    public init(
        statusCode: Int,
        reasonPhrase: String,
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.headers = headers
        self.body = body
    }

    public static func json<T: Encodable>(
        statusCode: Int = 200,
        reasonPhrase: String? = nil,
        extraHeaders: [String: String] = [:],
        payload: T
    ) -> RemoteHTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bodyData = (try? encoder.encode(payload)) ?? Data("{}".utf8)
        var headers: [String: String] = [
            "Content-Type": "application/json; charset=utf-8",
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
            "Connection": "close"
        ]
        for (key, value) in extraHeaders {
            headers[key] = value
        }
        return RemoteHTTPResponse(
            statusCode: statusCode,
            reasonPhrase: reasonPhrase ?? defaultReasonPhrase(for: statusCode),
            headers: headers,
            body: bodyData
        )
    }

    public func serializedHTTPData() -> Data {
        var headerLines = ["HTTP/1.1 \(statusCode) \(reasonPhrase)"]
        var merged = headers
        merged["Content-Length"] = "\(body.count)"
        if merged["Connection"] == nil {
            merged["Connection"] = "close"
        }
        for key in merged.keys.sorted() {
            if let value = merged[key] {
                headerLines.append("\(key): \(value)")
            }
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var data = Data(headerString.utf8)
        data.append(body)
        return data
    }

    private static func defaultReasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        default: return "OK"
        }
    }
}

public enum RemoteHTTPParser {
    public static let maxHeaderBytes = 8_192
    public static let maxRequestBytes = 16_384

    public enum ParseResult: Sendable, Equatable {
        case incomplete
        case complete(RemoteHTTPRequest)
        case invalid(statusCode: Int, message: String)
    }

    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    public static func parse(_ buffer: Data) -> ParseResult {
        if buffer.count > maxRequestBytes {
            return .invalid(statusCode: 413, message: "Request exceeds \(maxRequestBytes) byte limit.")
        }

        guard let delimiterRange = buffer.range(of: headerDelimiter) else {
            if buffer.count > maxHeaderBytes {
                return .invalid(statusCode: 413, message: "HTTP headers exceed \(maxHeaderBytes) byte limit.")
            }
            return .incomplete
        }

        let headerData = buffer[buffer.startIndex..<delimiterRange.lowerBound]
        if headerData.count > maxHeaderBytes {
            return .invalid(statusCode: 413, message: "HTTP headers exceed \(maxHeaderBytes) byte limit.")
        }

        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid(statusCode: 400, message: "Malformed UTF-8 in HTTP headers.")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first,
              !requestLine.isEmpty,
              !requestLine.utf8.contains(0x0D),
              !requestLine.utf8.contains(0x0A)
        else {
            return .invalid(statusCode: 400, message: "Missing HTTP request line.")
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0"
        else {
            return .invalid(statusCode: 400, message: "Malformed HTTP request line.")
        }

        let httpVersion = String(parts[2])
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget
        guard pathOnly.hasPrefix("/") else {
            return .invalid(statusCode: 400, message: "Request target must start with '/'.")
        }

        let singleValueHeaders: Set<String> = ["content-length", "host", "authorization"]
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard !line.utf8.contains(0x0D), !line.utf8.contains(0x0A) else {
                return .invalid(statusCode: 400, message: "Malformed HTTP header line.")
            }
            guard let colonIdx = line.firstIndex(of: ":") else {
                return .invalid(statusCode: 400, message: "Malformed HTTP header line.")
            }
            let rawName = line[..<colonIdx]
            guard !rawName.isEmpty,
                  !rawName.contains(where: { $0 == " " || $0 == "\t" })
            else {
                return .invalid(statusCode: 400, message: "Invalid HTTP header name.")
            }
            let name = rawName.lowercased()
            let value = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            if name == "transfer-encoding" {
                return .invalid(statusCode: 501, message: "Transfer-Encoding is not supported.")
            }
            if singleValueHeaders.contains(name), headers[name] != nil {
                return .invalid(statusCode: 400, message: "Duplicate '\(name)' header is not allowed.")
            }
            headers[name] = value
        }

        if httpVersion == "HTTP/1.1" {
            let hostValue = headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !hostValue.isEmpty else {
                return .invalid(statusCode: 400, message: "Missing required Host header for HTTP/1.1.")
            }
        }

        let headerTotalBytes = delimiterRange.upperBound - buffer.startIndex
        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard !rawLen.isEmpty,
                  rawLen.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
            else {
                return .invalid(statusCode: 400, message: "Invalid Content-Length header.")
            }
            guard let parsedLen = Int(rawLen),
                  parsedLen <= maxRequestBytes - headerTotalBytes
            else {
                return .invalid(statusCode: 413, message: "Request body exceeds \(maxRequestBytes) byte limit.")
            }
            contentLength = parsedLen
        } else {
            contentLength = 0
        }

        let bodyStart = delimiterRange.upperBound
        let availableBodyBytes = buffer.endIndex - bodyStart
        if availableBodyBytes < contentLength {
            return .incomplete
        }

        let bodySlice = contentLength > 0
            ? Data(buffer[bodyStart..<(bodyStart + contentLength)])
            : Data()

        return .complete(
            RemoteHTTPRequest(
                method: method,
                path: pathOnly,
                headers: headers,
                body: bodySlice
            )
        )
    }
}

// MARK: - Constant-Time Bearer Auth

public enum RemoteAPIAuth {
    /// Constant-time comparison of an `Authorization: Bearer <token>` header against `expectedToken`.
    public static func isAuthorized(authorizationHeader: String?, expectedToken: String) -> Bool {
        let trimmedExpected = expectedToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExpected.isEmpty, let header = authorizationHeader else {
            return false
        }

        let parts = header.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else {
            return false
        }

        let provided = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return constantTimeEquals(provided, trimmedExpected)
    }

    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return false }

        var diff: UInt8 = a.count == b.count ? 0 : 1
        for idx in 0..<maxLen {
            let ca: UInt8 = idx < a.count ? a[idx] : 0
            let cb: UInt8 = idx < b.count ? b[idx] : 0
            diff |= (ca ^ cb)
        }
        return diff == 0
    }
}

// MARK: - REST Router

public enum RemoteAPIRouter {
    /// Returns `true` when `rawHost` is an allowed loopback `Host` header for `listeningPort`.
    public static func isAllowedLoopbackHost(_ rawHost: String?, listeningPort: UInt16? = nil) -> Bool {
        guard let rawHost else { return false }
        let normalized = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }

        if let port = listeningPort {
            let exactAllowed: Set<String> = [
                "127.0.0.1:\(port)",
                "localhost:\(port)",
                "[::1]:\(port)",
                "127.0.0.1",
                "localhost",
                "[::1]"
            ]
            return exactAllowed.contains(normalized)
        }

        if normalized == "127.0.0.1" || normalized == "localhost" || normalized == "[::1]" {
            return true
        }
        for prefix in ["127.0.0.1:", "localhost:", "[::1]:"] where normalized.hasPrefix(prefix) {
            let portPart = String(normalized.dropFirst(prefix.count))
            return UInt16(portPart) != nil
        }
        return false
    }

    public static func handle(
        _ request: RemoteHTTPRequest,
        expectedToken: String,
        handler: any RemoteAPIControlHandler,
        allowLAN: Bool = true,
        listeningPort: UInt16? = nil
    ) async -> RemoteHTTPResponse {
        // Reject browser cross-origin requests (DNS-rebinding / CSRF protection) before emitting
        // any authentication headers.
        if let origin = request.headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !origin.isEmpty {
            return .json(
                statusCode: 403,
                payload: RemoteAPIErrorResponse(
                    error: "forbidden_origin",
                    message: "Cross-origin browser requests are not permitted."
                )
            )
        }

        // In loopback-only mode, enforce strict loopback Host header matching to prevent
        // DNS-rebinding fingerprinting and cross-origin local-service probing.
        if !allowLAN {
            guard isAllowedLoopbackHost(request.headers["host"], listeningPort: listeningPort) else {
                return .json(
                    statusCode: 403,
                    payload: RemoteAPIErrorResponse(
                        error: "forbidden_host",
                        message: "Host header must target localhost / 127.0.0.1 when LAN mode is disabled."
                    )
                )
            }
        }

        // Require a valid Bearer token on EVERY endpoint (including status & channels).
        guard RemoteAPIAuth.isAuthorized(
            authorizationHeader: request.headers["authorization"],
            expectedToken: expectedToken
        ) else {
            return .json(
                statusCode: 401,
                extraHeaders: ["WWW-Authenticate": "Bearer"],
                payload: RemoteAPIErrorResponse(
                    error: "unauthorized",
                    message: "Missing or invalid Bearer token."
                )
            )
        }

        let normalizedPath = normalizePath(request.path)

        do {
            switch (request.method, normalizedPath) {
            case ("GET", "/api/v1/status"):
                let status = await handler.getStatus()
                return .json(statusCode: 200, payload: status)

            case ("GET", "/api/v1/channels"):
                let channels = await handler.listChannels()
                return .json(statusCode: 200, payload: RemoteAPIChannelsResponse(channels: channels))

            case ("POST", "/api/v1/player/skip"):
                let body: RemoteAPISkipRequest = try decodeOptionalJSON(request.body) ?? RemoteAPISkipRequest()
                let scope = try parseSkipScope(body.scope)
                let result = try await handler.skip(
                    scope: scope,
                    themeId: nonEmpty(body.themeId),
                    videoId: nonEmpty(body.videoId)
                )
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/skip/once"):
                let result = try await handler.skip(scope: .once, themeId: nil, videoId: nil)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/skip/30d"):
                let result = try await handler.skip(scope: .thirtyDays, themeId: nil, videoId: nil)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/skip/forever"):
                let result = try await handler.skip(scope: .forever, themeId: nil, videoId: nil)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/skip/show-less"):
                let result = try await handler.skip(scope: .showLessFromChannel, themeId: nil, videoId: nil)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/block"):
                let body: RemoteAPIBlockRequest = try decodeOptionalJSON(request.body) ?? RemoteAPIBlockRequest()
                let scope = try parseBlockScope(body.scope)
                let result = try await handler.block(
                    scope: scope,
                    channelId: nonEmpty(body.channelId),
                    themeId: nonEmpty(body.themeId)
                )
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/channel"):
                let body: RemoteAPIChannelChangeRequest = try decodeRequiredJSON(request.body)
                let result = try await handler.changeChannel(body)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/channel/next"):
                let result = try await handler.changeChannel(RemoteAPIChannelChangeRequest(delta: 1))
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/channel/previous"), ("POST", "/api/v1/player/channel/prev"):
                let result = try await handler.changeChannel(RemoteAPIChannelChangeRequest(delta: -1))
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/untune"):
                let result = try await handler.changeChannel(RemoteAPIChannelChangeRequest(untune: true))
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/pause"):
                let result = await handler.pause()
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/play"):
                let result = await handler.play()
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/toggle-play"):
                let result = await handler.togglePlay()
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/mute"):
                let body: RemoteAPIMuteRequest = try decodeOptionalJSON(request.body) ?? RemoteAPIMuteRequest()
                let result = await handler.setMuted(body.muted)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/volume"):
                let body: RemoteAPIVolumeRequest = try decodeRequiredJSON(request.body)
                let resolvedVolume = try parseVolume(body)
                let result = await handler.setVolume(resolvedVolume)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/volume/up"):
                let current = await handler.getStatus().volume
                let result = await handler.setVolume(min(1.0, (current + 0.05)))
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/volume/down"):
                let current = await handler.getStatus().volume
                let result = await handler.setVolume(max(0.0, (current - 0.05)))
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/audio-norm"):
                let body: RemoteAPIAudioNormRequest = try decodeOptionalJSON(request.body) ?? RemoteAPIAudioNormRequest()
                let mode = try parseAudioMode(body.mode)
                let result = try await handler.setOrCycleAudioNorm(mode)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/captions"):
                let body: RemoteAPICaptionsRequest = try decodeOptionalJSON(request.body) ?? RemoteAPICaptionsRequest()
                let result = await handler.setOrToggleCaptions(body.enabled)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/voice-enhance"):
                let body: RemoteAPIVoiceEnhanceRequest = try decodeOptionalJSON(request.body) ?? RemoteAPIVoiceEnhanceRequest()
                let mode = try parseSpeechEnhancementMode(body.mode)
                let result = try await handler.setOrCycleSpeechEnhancement(mode)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/subscribe"):
                let body: RemoteAPISubscribeRequest = try decodeOptionalJSON(request.body) ?? RemoteAPISubscribeRequest()
                let result = try await handler.setChannelSubscription(
                    channelId: nonEmpty(body.channelId),
                    subscribed: body.subscribed
                )
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/record-history"):
                let body: RemoteAPIRecordHistoryRequest = try decodeOptionalJSON(request.body) ?? RemoteAPIRecordHistoryRequest()
                let result = await handler.setOrToggleRecordWatchHistory(body.enabled)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/record-history/on"):
                let result = await handler.setOrToggleRecordWatchHistory(true)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/record-history/off"):
                let result = await handler.setOrToggleRecordWatchHistory(false)
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/player/mark-watched"):
                let body: RemoteAPIMarkWatchedRequest = try decodeOptionalJSON(request.body) ?? RemoteAPIMarkWatchedRequest()
                let result = try await handler.markWatched(videoId: nonEmpty(body.videoId))
                return .json(statusCode: 200, payload: result)

            case ("POST", "/api/v1/guide/regenerate"):
                let body: RemoteAPIRegenerateGuideRequest = try decodeOptionalJSON(request.body) ?? RemoteAPIRegenerateGuideRequest()
                let result = try await handler.regenerateGuide(
                    themeId: nonEmpty(body.themeId),
                    channelNumber: body.channelNumber,
                    fetchFresh: body.fetchFresh ?? true
                )
                return .json(statusCode: 200, payload: result)

            default:
                if let channelNumber = parseDirectChannelNumberPath(normalizedPath) {
                    if request.method == "POST" {
                        let result = try await handler.changeChannel(
                            RemoteAPIChannelChangeRequest(channelNumber: channelNumber)
                        )
                        return .json(statusCode: 200, payload: result)
                    } else {
                        return .json(
                            statusCode: 405,
                            extraHeaders: ["Allow": "POST"],
                            payload: RemoteAPIErrorResponse(
                                error: "method_not_allowed",
                                message: "Use POST for \(normalizedPath)."
                            )
                        )
                    }
                }
                if let allowed = allowedMethod(for: normalizedPath) {
                    return .json(
                        statusCode: 405,
                        extraHeaders: ["Allow": allowed],
                        payload: RemoteAPIErrorResponse(
                            error: "method_not_allowed",
                            message: "Use \(allowed) for \(normalizedPath)."
                        )
                    )
                }
                return .json(
                    statusCode: 404,
                    payload: RemoteAPIErrorResponse(
                        error: "not_found",
                        message: "Unknown endpoint '\(normalizedPath)'."
                    )
                )
            }
        } catch let apiError as RemoteAPIActionError {
            return .json(
                statusCode: apiError.httpStatusCode,
                payload: RemoteAPIErrorResponse(
                    error: apiError.errorCode,
                    message: apiError.localizedDescription
                )
            )
        } catch {
            return .json(
                statusCode: 500,
                payload: RemoteAPIErrorResponse(
                    error: "internal_error",
                    message: error.localizedDescription
                )
            )
        }
    }

    // MARK: - Helpers

    private static func normalizePath(_ path: String) -> String {
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func allowedMethod(for path: String) -> String? {
        switch path {
        case "/api/v1/status", "/api/v1/channels":
            return "GET"
        case "/api/v1/player/skip",
             "/api/v1/player/skip/once",
             "/api/v1/player/skip/30d",
             "/api/v1/player/skip/forever",
             "/api/v1/player/skip/show-less",
             "/api/v1/player/block",
             "/api/v1/player/channel",
             "/api/v1/player/channel/next",
             "/api/v1/player/channel/previous",
             "/api/v1/player/channel/prev",
             "/api/v1/player/untune",
             "/api/v1/player/pause",
             "/api/v1/player/play",
             "/api/v1/player/toggle-play",
             "/api/v1/player/mute",
             "/api/v1/player/volume",
             "/api/v1/player/volume/up",
             "/api/v1/player/volume/down",
             "/api/v1/player/audio-norm",
             "/api/v1/player/captions",
             "/api/v1/player/voice-enhance",
             "/api/v1/player/subscribe",
             "/api/v1/player/record-history",
             "/api/v1/player/record-history/on",
             "/api/v1/player/record-history/off",
             "/api/v1/player/mark-watched",
             "/api/v1/guide/regenerate":
            return "POST"
        default:
            return nil
        }
    }

    private static func parseDirectChannelNumberPath(_ path: String) -> Int? {
        let prefix = "/api/v1/player/channel/"
        guard path.hasPrefix(prefix) else { return nil }
        let suffix = String(path.dropFirst(prefix.count))
        guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber), let number = Int(suffix), number > 0 else {
            return nil
        }
        return number
    }

    private static func decodeOptionalJSON<T: Decodable>(_ data: Data) throws -> T? {
        guard !data.isEmpty else { return nil }
        if let text = String(data: data, encoding: .utf8),
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw RemoteAPIActionError.badRequest("Invalid JSON body: \(error.localizedDescription)")
        }
    }

    private static func decodeRequiredJSON<T: Decodable>(_ data: Data) throws -> T {
        guard let decoded: T = try decodeOptionalJSON(data) else {
            throw RemoteAPIActionError.badRequest("A JSON request body is required for this endpoint.")
        }
        return decoded
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func parseSkipScope(_ raw: String?) throws -> VideoSkipScope {
        guard let raw = nonEmpty(raw)?.lowercased() else {
            return .once
        }
        switch raw {
        case "once", "now", "video":
            return .once
        case "thirtydays", "thirty_days", "30d", "30days", "30":
            return .thirtyDays
        case "forever", "always", "dismiss":
            return .forever
        case "showless", "show_less", "show-less", "less", "showlessfromchannel":
            return .showLessFromChannel
        default:
            throw RemoteAPIActionError.badRequest("Invalid skip scope '\(raw)'. Use 'once', 'thirtyDays', 'forever', or 'showLess'.")
        }
    }

    private static func parseBlockScope(_ raw: String?) throws -> RemoteAPIBlockScope {
        guard let raw = nonEmpty(raw)?.lowercased() else {
            return .theme
        }
        switch raw {
        case "theme", "hide", "channel_theme":
            return .theme
        case "global", "all", "block":
            return .global
        default:
            throw RemoteAPIActionError.badRequest("Invalid block scope '\(raw)'. Use 'theme' or 'global'.")
        }
    }

    private static func parseVolume(_ request: RemoteAPIVolumeRequest) throws -> Double {
        if let pct = request.percent {
            guard (0...100).contains(pct) else {
                throw RemoteAPIActionError.badRequest("percent must be between 0 and 100.")
            }
            return Double(pct) / 100.0
        }
        guard let vol = request.volume, vol.isFinite else {
            throw RemoteAPIActionError.badRequest("Provide 'volume' (0.0...1.0 or 0...100) or 'percent' (0...100).")
        }
        if vol >= 0.0 && vol <= 1.0 {
            return vol
        }
        if vol > 1.0 && vol <= 100.0 {
            return vol / 100.0
        }
        throw RemoteAPIActionError.badRequest("volume must be in 0.0...1.0 or 0...100.")
    }

    private static func parseAudioMode(_ raw: String?) throws -> AudioNormalizationMode? {
        guard let raw = nonEmpty(raw)?.lowercased() else {
            return nil
        }
        if let exact = AudioNormalizationMode(rawValue: raw) {
            return exact
        }
        switch raw {
        case "standard", "broadcast":
            return .standardBroadcast
        case "night", "latenight", "late_night":
            return .lateNightBoost
        case "attenuate":
            return .attenuateOnly
        default:
            throw RemoteAPIActionError.badRequest(
                "Invalid audio mode '\(raw)'. Use 'off', 'standard_broadcast', 'late_night_boost', or 'attenuate_only'."
            )
        }
    }

    private static func parseSpeechEnhancementMode(_ raw: String?) throws -> SpeechEnhancementMode? {
        guard let raw = nonEmpty(raw)?.lowercased() else {
            return nil
        }
        if let exact = SpeechEnhancementMode(rawValue: raw) {
            return exact
        }
        switch raw {
        case "clean", "voice", "isolation":
            return .voiceIsolation
        case "dialogue", "clarity", "interrogation", "boost":
            return .dialogueClarity
        default:
            throw RemoteAPIActionError.badRequest(
                "Invalid voice-enhance mode '\(raw)'. Use 'off', 'voice_isolation', or 'dialogue_clarity'."
            )
        }
    }
}
