import Darwin
import Foundation
import TubeGuideDomain

/// Ephemeral IPv4 loopback (`127.0.0.1:0`) HTTP listener for Google OAuth 2.0 Desktop App redirects.
public final class LoopbackOAuthServer: @unchecked Sendable {
    public static let defaultCallbackPath = "/oauth2callback"

    public let port: UInt16
    public let callbackPath: String
    public let redirectURI: String

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var wakeupReadFD: Int32 = -1
    private var wakeupWriteFD: Int32 = -1
    private var isRunning: Bool = false
    private var isClosed: Bool = false
    private var cancelledByTask: Bool = false

    /// Immediately binds an ephemeral TCP port on `127.0.0.1` and starts listening for connections.
    public init(callbackPath: String = LoopbackOAuthServer.defaultCallbackPath) throws {
        let normalizedPath = callbackPath.hasPrefix("/") ? callbackPath : "/\(callbackPath)"
        self.callbackPath = normalizedPath

        let socketFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            throw DomainError.networkError(
                "Failed to create loopback OAuth socket: \(Self.errnoMessage(errno))"
            )
        }

        var closedSocketOnError = false
        func cleanupSocket() {
            if !closedSocketOnError {
                closedSocketOnError = true
                Darwin.close(socketFD)
            }
        }

        var reuseAddr: Int32 = 1
        _ = Darwin.setsockopt(
            socketFD,
            SOL_SOCKET,
            SO_REUSEADDR,
            &reuseAddr,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            socketFD,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.bind(socketFD, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            cleanupSocket()
            throw DomainError.networkError(
                "Failed to bind loopback OAuth server on 127.0.0.1: \(Self.errnoMessage(err))"
            )
        }

        var boundAddress = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let sockNameResult = withUnsafeMutablePointer(to: &boundAddress) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.getsockname(socketFD, sockaddrPtr, &boundLength)
            }
        }
        guard sockNameResult == 0 else {
            let err = errno
            cleanupSocket()
            throw DomainError.networkError(
                "Failed to resolve ephemeral loopback port: \(Self.errnoMessage(err))"
            )
        }

        guard Darwin.listen(socketFD, 8) == 0 else {
            let err = errno
            cleanupSocket()
            throw DomainError.networkError(
                "Failed to listen on loopback OAuth socket: \(Self.errnoMessage(err))"
            )
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            let err = errno
            cleanupSocket()
            throw DomainError.networkError(
                "Failed to create wakeup pipe for loopback OAuth server: \(Self.errnoMessage(err))"
            )
        }

        // Make listen socket and wakeup pipe non-blocking + close-on-exec so accept/poll/signaling never hang.
        Self.setNonBlocking(socketFD)
        Self.setCloseOnExec(socketFD)
        Self.setNonBlocking(pipeFDs[0])
        Self.setCloseOnExec(pipeFDs[0])
        Self.setNonBlocking(pipeFDs[1])
        Self.setCloseOnExec(pipeFDs[1])

        let assignedPort = UInt16(bigEndian: boundAddress.sin_port)
        self.port = assignedPort
        self.redirectURI = "http://127.0.0.1:\(assignedPort)\(normalizedPath)"
        self.listenFD = socketFD
        self.wakeupReadFD = pipeFDs[0]
        self.wakeupWriteFD = pipeFDs[1]
    }

    deinit {
        close()
    }

    /// Stops listening and releases all file descriptors. Safe to call multiple times from any thread.
    public func close() {
        closeInternal(cancelledByTask: false)
    }

    private func closeInternal(cancelledByTask: Bool) {
        lock.lock()
        if cancelledByTask {
            self.cancelledByTask = true
        }
        isClosed = true
        if isRunning {
            if wakeupWriteFD >= 0 {
                var signalByte: UInt8 = 1
                _ = Darwin.write(wakeupWriteFD, &signalByte, 1)
            }
        } else {
            closeAllDescriptorsLocked()
        }
        lock.unlock()
    }

    /// Waits for the OAuth callback on `redirectURI`, validates CSRF `state`, responds with an HTML page,
    /// closes the listener, and returns the authorization `code`.
    public func awaitCallback(
        expectedState: String,
        timeoutSec: TimeInterval = 60
    ) async throws -> String {
        guard !expectedState.isEmpty else {
            throw DomainError.invalidInput("OAuth expectedState must not be empty.")
        }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()

            let descriptors: (listenFD: Int32, wakeupReadFD: Int32) = try {
                lock.lock()
                defer { lock.unlock() }
                if isClosed || listenFD < 0 || wakeupReadFD < 0 {
                    if cancelledByTask || Task.isCancelled {
                        throw CancellationError()
                    }
                    throw DomainError.networkError("Loopback OAuth server is already closed.")
                }
                if isRunning {
                    throw DomainError.invalidInput("Loopback OAuth server is already awaiting a callback.")
                }
                isRunning = true
                return (listenFD, wakeupReadFD)
            }()

            let clampedTimeoutSec: TimeInterval
            if timeoutSec.isNaN {
                clampedTimeoutSec = 60.0
            } else if timeoutSec >= 3600.0 {
                clampedTimeoutSec = 3600.0
            } else {
                clampedTimeoutSec = max(0.05, timeoutSec)
            }

            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = self.runAcceptLoop(
                        listenFD: descriptors.listenFD,
                        wakeupReadFD: descriptors.wakeupReadFD,
                        expectedState: expectedState,
                        timeoutSec: clampedTimeoutSec
                    )

                    self.lock.lock()
                    self.isRunning = false
                    self.isClosed = true
                    self.closeAllDescriptorsLocked()
                    self.lock.unlock()

                    switch outcome {
                    case .success(let code):
                        continuation.resume(returning: code)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.closeInternal(cancelledByTask: true)
        }
    }

    // MARK: - Private Socket Loop

    private enum CloseReason {
        case manualClose
        case taskCancelled
    }

    private enum HeaderReadResult {
        case complete(Data)
        case tooLarge
        case incomplete
        case closedByServer
    }

    private struct ParsedHTTPRequestHead {
        let method: String
        let target: String
        let version: String
        let hostHeader: String?
        let hasDuplicateHostHeader: Bool
    }

    private func runAcceptLoop(
        listenFD: Int32,
        wakeupReadFD: Int32,
        expectedState: String,
        timeoutSec: TimeInterval
    ) -> Result<String, Error> {
        let overallDeadline = ProcessInfo.processInfo.systemUptime + timeoutSec

        while true {
            if let reason = serverCloseReason() {
                return .failure(Self.error(for: reason))
            }

            let remainingSec = overallDeadline - ProcessInfo.processInfo.systemUptime
            if remainingSec <= 0 {
                return .failure(
                    DomainError.authenticationFailed("Timed out waiting for Google OAuth callback.")
                )
            }

            let pollTimeoutMs = Int32(min(max(1, Int(min(remainingSec, 1.0) * 1000.0)), 250))
            var pollFDs: [pollfd] = [
                pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeupReadFD, events: Int16(POLLIN), revents: 0)
            ]

            let ready = pollFDs.withUnsafeMutableBufferPointer { buffer in
                Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), pollTimeoutMs)
            }

            if ready < 0 {
                if errno == EINTR {
                    continue
                }
                return .failure(
                    DomainError.networkError("Loopback OAuth poll failed: \(Self.errnoMessage(errno))")
                )
            }

            if ready == 0 {
                continue
            }

            if (pollFDs[1].revents & Int16(POLLIN | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                let reason = serverCloseReason() ?? .manualClose
                return .failure(Self.error(for: reason))
            }

            if let reason = serverCloseReason() {
                return .failure(Self.error(for: reason))
            }

            if (pollFDs[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                if let reason = serverCloseReason() {
                    return .failure(Self.error(for: reason))
                }
                return .failure(
                    DomainError.networkError("Loopback OAuth listener socket encountered an error.")
                )
            }

            if (pollFDs[0].revents & Int16(POLLIN)) != 0 {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 {
                    let err = errno
                    if err == EINTR || err == EAGAIN || err == EWOULDBLOCK || err == ECONNABORTED {
                        continue
                    }
                    if let reason = serverCloseReason() {
                        return .failure(Self.error(for: reason))
                    }
                    return .failure(
                        DomainError.networkError("Loopback OAuth accept failed: \(Self.errnoMessage(err))")
                    )
                }

                if let callbackResult = handleClientConnection(
                    clientFD: clientFD,
                    wakeupReadFD: wakeupReadFD,
                    expectedState: expectedState,
                    overallDeadline: overallDeadline
                ) {
                    return callbackResult
                }
            }
        }
    }

    /// Handles a single HTTP client connection. Returns `nil` for non-callback paths (such as `/favicon.ico`)
    /// or rejected probes so the server continues waiting for the legitimate OAuth redirect.
    private func handleClientConnection(
        clientFD: Int32,
        wakeupReadFD: Int32,
        expectedState: String,
        overallDeadline: TimeInterval
    ) -> Result<String, Error>? {
        defer {
            _ = Darwin.shutdown(clientFD, SHUT_WR)
            Darwin.close(clientFD)
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            clientFD,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        Self.setNonBlocking(clientFD)
        Self.setCloseOnExec(clientFD)

        let readDeadline = min(ProcessInfo.processInfo.systemUptime + 2.0, overallDeadline)
        let probeSendDeadline: () -> TimeInterval = {
            min(ProcessInfo.processInfo.systemUptime + 1.0, overallDeadline)
        }
        let finalSendDeadline: () -> TimeInterval = {
            min(ProcessInfo.processInfo.systemUptime + 2.0, overallDeadline + 0.5)
        }

        let headerData: Data
        switch readHTTPRequestHeaders(from: clientFD, wakeupReadFD: wakeupReadFD, deadline: readDeadline) {
        case .complete(let data):
            headerData = data
        case .closedByServer:
            return nil
        case .tooLarge:
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: probeSendDeadline(),
                statusLine: "431 Request Header Fields Too Large",
                htmlBody: Self.htmlPage(
                    title: "Headers Too Large",
                    heading: "Request Headers Too Large",
                    message: "The HTTP request headers exceeded the maximum allowed size."
                )
            )
            return nil
        case .incomplete:
            if ProcessInfo.processInfo.systemUptime < overallDeadline {
                sendHTTPResponse(
                    to: clientFD,
                    wakeupReadFD: wakeupReadFD,
                    deadline: min(ProcessInfo.processInfo.systemUptime + 0.5, overallDeadline),
                    statusLine: "400 Bad Request",
                    htmlBody: Self.htmlPage(
                        title: "Invalid Request",
                        heading: "Invalid OAuth Request",
                        message: "TubeGuide could not parse the callback request."
                    )
                )
            }
            return nil
        }

        guard let parsedHead = Self.parseHTTPRequestHead(headerData),
              parsedHead.version == "HTTP/1.1" || parsedHead.version == "HTTP/1.0"
        else {
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: probeSendDeadline(),
                statusLine: "400 Bad Request",
                htmlBody: Self.htmlPage(
                    title: "Invalid Request",
                    heading: "Malformed HTTP Request",
                    message: "TubeGuide received an unexpected HTTP request."
                )
            )
            return nil
        }

        guard parsedHead.method == "GET" else {
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: probeSendDeadline(),
                statusLine: "405 Method Not Allowed",
                htmlBody: Self.htmlPage(
                    title: "Method Not Allowed",
                    heading: "Method Not Allowed",
                    message: "Only HTTP GET callbacks are accepted."
                )
            )
            return nil
        }

        guard !parsedHead.hasDuplicateHostHeader,
              isAllowedHostHeader(parsedHead.hostHeader)
        else {
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: probeSendDeadline(),
                statusLine: "400 Bad Request",
                htmlBody: Self.htmlPage(
                    title: "Invalid Host",
                    heading: "Invalid Host Header",
                    message: "The callback request did not target the expected loopback host."
                )
            )
            return nil
        }

        let target = parsedHead.target
        guard target.hasPrefix("/"),
              !target.hasPrefix("//"),
              !target.contains("\\"),
              let components = URLComponents(string: "http://127.0.0.1\(target)"),
              components.host == "127.0.0.1"
        else {
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: probeSendDeadline(),
                statusLine: "400 Bad Request",
                htmlBody: Self.htmlPage(
                    title: "Invalid Callback URL",
                    heading: "Malformed Callback URL",
                    message: "TubeGuide could not parse the OAuth redirect parameters."
                )
            )
            return nil
        }

        if components.path != callbackPath {
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: probeSendDeadline(),
                statusLine: "404 Not Found",
                htmlBody: Self.htmlPage(
                    title: "Not Found",
                    heading: "Not Found",
                    message: "Waiting for OAuth callback at \(callbackPath)."
                )
            )
            return nil
        }

        let protectedKeys: Set<String> = ["state", "code", "error", "error_description"]
        var queryMap: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if protectedKeys.contains(item.name), queryMap[item.name] != nil {
                sendHTTPResponse(
                    to: clientFD,
                    wakeupReadFD: wakeupReadFD,
                    deadline: probeSendDeadline(),
                    statusLine: "400 Bad Request",
                    htmlBody: Self.htmlPage(
                        title: "Invalid Callback Parameters",
                        heading: "Duplicate OAuth Parameters",
                        message: "The callback request contained duplicate OAuth parameters."
                    )
                )
                return nil
            }
            queryMap[item.name] = item.value ?? ""
        }

        // RFC 6749 §4.1.2.1 & §10.12: validate CSRF `state` BEFORE processing `error=` or `code=`.
        guard let returnedState = queryMap["state"] else {
            // Unauthenticated probe without a `state` parameter: reject with 400 and keep waiting
            // so cross-origin probes cannot abort the user's in-progress login or spoof errors.
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: probeSendDeadline(),
                statusLine: "400 Bad Request",
                htmlBody: Self.htmlPage(
                    title: "Sign-In Security Check Failed",
                    heading: "Missing OAuth State",
                    message: "The sign-in callback is missing the required state parameter."
                )
            )
            return nil
        }

        guard Self.constantTimeEquals(returnedState, expectedState) else {
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: finalSendDeadline(),
                statusLine: "400 Bad Request",
                htmlBody: Self.htmlPage(
                    title: "Sign-In Security Check Failed",
                    heading: "OAuth State Mismatch",
                    message: "The sign-in state parameter did not match. Please close this tab and try again in TubeGuide."
                )
            )
            return .failure(DomainError.authenticationFailed("OAuth state parameter mismatch."))
        }

        if let oauthError = queryMap["error"], !oauthError.isEmpty {
            let detail: String
            if let description = queryMap["error_description"], !description.isEmpty {
                detail = "\(oauthError): \(description)"
            } else {
                detail = oauthError
            }
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: finalSendDeadline(),
                statusLine: "200 OK",
                htmlBody: Self.htmlPage(
                    title: "Sign-In Cancelled",
                    heading: "Google Sign-In Did Not Complete",
                    message: "Google returned an error (\(detail)). You may close this window and retry from TubeGuide."
                )
            )
            return .failure(DomainError.authenticationFailed("OAuth authorization error: \(detail)"))
        }

        guard let code = queryMap["code"], !code.isEmpty else {
            sendHTTPResponse(
                to: clientFD,
                wakeupReadFD: wakeupReadFD,
                deadline: finalSendDeadline(),
                statusLine: "400 Bad Request",
                htmlBody: Self.htmlPage(
                    title: "Missing Authorization Code",
                    heading: "Authorization Code Missing",
                    message: "Google did not return an authorization code. Please close this tab and try again."
                )
            )
            return .failure(DomainError.authenticationFailed("OAuth callback missing authorization code."))
        }

        sendHTTPResponse(
            to: clientFD,
            wakeupReadFD: wakeupReadFD,
            deadline: finalSendDeadline(),
            statusLine: "200 OK",
            htmlBody: Self.htmlPage(
                title: "TubeGuide Sign-In Complete",
                heading: "Signed In to TubeGuide",
                message: "Authorization succeeded. You may close this browser tab and return to TubeGuide."
            )
        )
        return .success(code)
    }

    private func isAllowedHostHeader(_ rawHost: String?) -> Bool {
        guard let rawHost else { return false }
        let normalized = rawHost.trimmingCharacters(in: .whitespaces).lowercased()
        guard !normalized.isEmpty else { return false }
        let allowed: Set<String> = [
            "127.0.0.1:\(port)",
            "localhost:\(port)",
            "[::1]:\(port)"
        ]
        if allowed.contains(normalized) {
            return true
        }
        if port == 80 {
            return normalized == "127.0.0.1" || normalized == "localhost" || normalized == "[::1]"
        }
        return false
    }

    private static func parseHTTPRequestHead(_ headerData: Data) -> ParsedHTTPRequestHead? {
        let lines = splitCRLF(headerData)
        guard let firstLineData = lines.first,
              !firstLineData.isEmpty,
              let requestLine = decodePrintableASCII(firstLineData, allowTab: false)
        else {
            return nil
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              !parts[2].isEmpty
        else {
            return nil
        }

        var hostHeader: String?
        var hasDuplicateHostHeader = false

        // Parse header names from raw ASCII bytes and inspect only `Host` so non-UTF-8
        // bytes in unrelated headers (e.g. legacy `Cookie` values on 127.0.0.1) never drop callbacks.
        for headerLineData in lines.dropFirst() {
            guard !headerLineData.isEmpty,
                  let colonIndex = headerLineData.firstIndex(of: 0x3A) // ':'
            else {
                continue
            }
            let nameData = Data(headerLineData[..<colonIndex])
            guard let rawName = decodePrintableASCII(nameData, allowTab: false) else {
                continue
            }
            let headerName = rawName.trimmingCharacters(in: .whitespaces).lowercased()
            if headerName == "host" {
                let valueStart = headerLineData.index(after: colonIndex)
                let valueData = Data(headerLineData[valueStart...])
                guard let rawValue = decodePrintableASCII(valueData, allowTab: true) else {
                    return nil
                }
                if hostHeader != nil {
                    hasDuplicateHostHeader = true
                } else {
                    hostHeader = rawValue.trimmingCharacters(in: .whitespaces)
                }
            }
        }

        return ParsedHTTPRequestHead(
            method: String(parts[0]),
            target: String(parts[1]),
            version: String(parts[2]),
            hostHeader: hostHeader,
            hasDuplicateHostHeader: hasDuplicateHostHeader
        )
    }

    private static func splitCRLF(_ data: Data) -> [Data] {
        var lines: [Data] = []
        var lineStart = data.startIndex
        var index = data.startIndex
        while index < data.endIndex {
            let next = data.index(after: index)
            if data[index] == 0x0D, next < data.endIndex, data[next] == 0x0A {
                lines.append(Data(data[lineStart..<index]))
                lineStart = data.index(after: next)
                index = lineStart
            } else {
                index = next
            }
        }
        lines.append(Data(data[lineStart..<data.endIndex]))
        return lines
    }

    private static func decodePrintableASCII(_ data: Data, allowTab: Bool) -> String? {
        for byte in data {
            if allowTab && byte == 0x09 {
                continue
            }
            if byte < 0x20 || byte > 0x7E {
                return nil
            }
        }
        return String(bytes: data, encoding: .ascii)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<lhsBytes.count {
            diff |= lhsBytes[index] ^ rhsBytes[index]
        }
        return diff == 0
    }

    private func serverCloseReason() -> CloseReason? {
        lock.lock()
        defer { lock.unlock() }
        guard isClosed else { return nil }
        return cancelledByTask ? .taskCancelled : .manualClose
    }

    private static func error(for reason: CloseReason) -> Error {
        switch reason {
        case .taskCancelled:
            return CancellationError()
        case .manualClose:
            return DomainError.authenticationFailed("OAuth callback server was closed.")
        }
    }

    private func closeAllDescriptorsLocked() {
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        if wakeupReadFD >= 0 {
            Darwin.close(wakeupReadFD)
            wakeupReadFD = -1
        }
        if wakeupWriteFD >= 0 {
            Darwin.close(wakeupWriteFD)
            wakeupWriteFD = -1
        }
    }

    private func readHTTPRequestHeaders(
        from clientFD: Int32,
        wakeupReadFD: Int32,
        deadline: TimeInterval
    ) -> HeaderReadResult {
        let maxHeaderBytes = 16_384
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        let headerTerminator = Data("\r\n\r\n".utf8)

        while true {
            if serverCloseReason() != nil {
                return .closedByServer
            }

            let remainingSec = deadline - ProcessInfo.processInfo.systemUptime
            if remainingSec <= 0 {
                return .incomplete
            }

            let pollTimeoutMs = Int32(min(max(1, Int(min(remainingSec, 1.0) * 1000.0)), 200))
            var pollFDs: [pollfd] = [
                pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeupReadFD, events: Int16(POLLIN), revents: 0)
            ]

            let ready = pollFDs.withUnsafeMutableBufferPointer { pollBuffer in
                Darwin.poll(pollBuffer.baseAddress, nfds_t(pollBuffer.count), pollTimeoutMs)
            }

            if ready < 0 {
                if errno == EINTR {
                    continue
                }
                return .incomplete
            }

            if ready == 0 {
                continue
            }

            if (pollFDs[1].revents & Int16(POLLIN | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                return .closedByServer
            }

            if (pollFDs[0].revents & Int16(POLLERR | POLLNVAL)) != 0 {
                return .incomplete
            }

            if (pollFDs[0].revents & Int16(POLLIN | POLLHUP)) != 0 {
                let remainingCapacity = maxHeaderBytes - buffer.count
                guard remainingCapacity > 0 else {
                    return .tooLarge
                }
                let toRead = min(chunk.count, remainingCapacity)
                let bytesRead = Darwin.recv(clientFD, &chunk, toRead, 0)
                if bytesRead > 0 {
                    buffer.append(contentsOf: chunk[0..<bytesRead])
                    if let terminatorRange = buffer.range(of: headerTerminator) {
                        return .complete(Data(buffer[..<terminatorRange.lowerBound]))
                    }
                    if buffer.count >= maxHeaderBytes {
                        return .tooLarge
                    }
                } else if bytesRead == 0 {
                    return .incomplete
                } else {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    if (err == EAGAIN || err == EWOULDBLOCK) && (pollFDs[0].revents & Int16(POLLHUP)) == 0 {
                        continue
                    }
                    return .incomplete
                }
            }
        }
    }

    private func sendHTTPResponse(
        to clientFD: Int32,
        wakeupReadFD: Int32,
        deadline: TimeInterval,
        statusLine: String,
        htmlBody: String
    ) {
        let bodyData = Data(htmlBody.utf8)
        let headers = [
            "HTTP/1.1 \(statusLine)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(bodyData.count)",
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff",
            "X-Frame-Options: DENY",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var responseData = Data(headers.utf8)
        responseData.append(bodyData)

        responseData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < rawBuffer.count {
                if serverCloseReason() != nil {
                    break
                }

                let remainingSec = deadline - ProcessInfo.processInfo.systemUptime
                if remainingSec <= 0 {
                    break
                }

                let pollTimeoutMs = Int32(min(max(1, Int(min(remainingSec, 1.0) * 1000.0)), 200))
                var pollFDs: [pollfd] = [
                    pollfd(fd: clientFD, events: Int16(POLLOUT), revents: 0),
                    pollfd(fd: wakeupReadFD, events: Int16(POLLIN), revents: 0)
                ]

                let ready = pollFDs.withUnsafeMutableBufferPointer { pollBuffer in
                    Darwin.poll(pollBuffer.baseAddress, nfds_t(pollBuffer.count), pollTimeoutMs)
                }

                if ready < 0 {
                    if errno == EINTR {
                        continue
                    }
                    break
                }
                if ready == 0 {
                    continue
                }
                if (pollFDs[1].revents & Int16(POLLIN | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    break
                }
                if (pollFDs[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    break
                }
                guard (pollFDs[0].revents & Int16(POLLOUT)) != 0 else {
                    continue
                }

                let sent = Darwin.send(
                    clientFD,
                    baseAddress.advanced(by: totalSent),
                    rawBuffer.count - totalSent,
                    0
                )
                if sent > 0 {
                    totalSent += sent
                } else if sent < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private static func htmlPage(title: String, heading: String, message: String) -> String {
        let escapedTitle = escapeHTML(title)
        let escapedHeading = escapeHTML(heading)
        let escapedMessage = escapeHTML(message)
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8" />
          <title>\(escapedTitle)</title>
          <style>
            body {
              font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
              background: #121417;
              color: #F3F4F6;
              display: flex;
              align-items: center;
              justify-content: center;
              min-height: 100vh;
              margin: 0;
            }
            main {
              background: #1B1F24;
              border: 1px solid #2A3038;
              border-radius: 12px;
              padding: 32px 36px;
              max-width: 440px;
              text-align: center;
            }
            h1 { margin: 0 0 12px; font-size: 20px; }
            p { margin: 0; color: #B4BCC8; line-height: 1.5; font-size: 14px; }
          </style>
        </head>
        <body>
          <main>
            <h1>\(escapedHeading)</h1>
            <p>\(escapedMessage)</p>
          </main>
        </body>
        </html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func setCloseOnExec(_ fd: Int32) {
        let flags = Darwin.fcntl(fd, F_GETFD)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }
    }

    private static func errnoMessage(_ code: Int32) -> String {
        if let cString = Darwin.strerror(code) {
            return "\(String(cString: cString)) (errno \(code))"
        }
        return "errno \(code)"
    }
}
