import Darwin
import Foundation
import Testing
import TubeGuideAuth
import TubeGuideDomain

private func connectLoopbackSocket(port: UInt16) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw DomainError.networkError("Failed to create test socket (errno \(errno))")
    }
    var noSigPipe: Int32 = 1
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
            Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else {
        let err = errno
        Darwin.close(fd)
        throw DomainError.networkError("Failed to connect to 127.0.0.1:\(port) (errno \(err))")
    }
    return fd
}

private func sendAllBytes(_ data: Data, to fd: Int32) {
    data.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress else { return }
        var sent = 0
        while sent < rawBuffer.count {
            let n = Darwin.send(fd, base.advanced(by: sent), rawBuffer.count - sent, 0)
            if n > 0 {
                sent += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}

private func sendRawHTTPRequest(port: UInt16, rawBytes: Data) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let fd = try connectLoopbackSocket(port: port)
                defer { Darwin.close(fd) }

                sendAllBytes(rawBytes, to: fd)

                var response = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.recv(fd, &buf, buf.count, 0)
                    if n > 0 {
                        response.append(contentsOf: buf[0..<n])
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }

                continuation.resume(returning: String(decoding: response, as: UTF8.self))
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

@Suite("LoopbackOAuthServer")
struct LoopbackOAuthServerTests {
    @Test("Receives localhost callback with matching state and returns HTTP 200 HTML")
    func receivesValidCallbackOverLoopback() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        #expect(server.port > 0)
        #expect(server.redirectURI == "http://127.0.0.1:\(server.port)/oauth2callback")

        let callbackTask = Task {
            try await server.awaitCallback(expectedState: "xyz", timeoutSec: 5)
        }

        let callbackURL = try #require(URL(string: "\(server.redirectURI)?code=abc&state=xyz"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(from: callbackURL)
        let httpResponse = try #require(response as? HTTPURLResponse)
        let html = try #require(String(data: data, encoding: .utf8))

        #expect(httpResponse.statusCode == 200)
        #expect(httpResponse.value(forHTTPHeaderField: "Content-Type")?.contains("text/html") == true)
        #expect(html.contains("TubeGuide"))

        let code = try await callbackTask.value
        #expect(code == "abc")

        // Listener is closed after completing the callback.
        await #expect(throws: DomainError.self) {
            _ = try await server.awaitCallback(expectedState: "xyz", timeoutSec: 1)
        }
    }

    @Test("Ignores auxiliary browser requests such as /favicon.ico before real callback")
    func ignoresFaviconRequestBeforeCallback() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        let callbackTask = Task {
            try await server.awaitCallback(expectedState: "state-ok", timeoutSec: 5)
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let faviconURL = try #require(URL(string: "http://127.0.0.1:\(server.port)/favicon.ico"))
        let (_, faviconResponse) = try await session.data(from: faviconURL)
        let faviconHTTP = try #require(faviconResponse as? HTTPURLResponse)
        #expect(faviconHTTP.statusCode == 404)

        let callbackURL = try #require(URL(string: "\(server.redirectURI)?code=real-code&state=state-ok"))
        let (_, callbackResponse) = try await session.data(from: callbackURL)
        let callbackHTTP = try #require(callbackResponse as? HTTPURLResponse)
        #expect(callbackHTTP.statusCode == 200)

        let code = try await callbackTask.value
        #expect(code == "real-code")
    }

    @Test("Rejects mismatched CSRF state parameter")
    func stateMismatchThrowsAuthenticationFailed() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        let callbackTask = Task {
            try await server.awaitCallback(expectedState: "expected-state", timeoutSec: 5)
        }

        let badURL = try #require(URL(string: "\(server.redirectURI)?code=abc&state=tampered-state"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let (_, response) = try await session.data(from: badURL)
        let httpResponse = try #require(response as? HTTPURLResponse)
        #expect(httpResponse.statusCode == 400)

        do {
            _ = try await callbackTask.value
            Issue.record("Expected state mismatch error")
        } catch let error as DomainError {
            guard case .authenticationFailed(let message) = error else {
                Issue.record("Expected DomainError.authenticationFailed, got \(error)")
                return
            }
            #expect(message.lowercased().contains("state"))
        }
    }

    @Test("Handles OAuth error query parameter cleanly")
    func oauthErrorParameterThrowsAuthenticationFailed() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        let callbackTask = Task {
            try await server.awaitCallback(expectedState: "xyz", timeoutSec: 5)
        }

        let errorURL = try #require(
            URL(string: "\(server.redirectURI)?error=access_denied&error_description=User%20cancelled&state=xyz")
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(from: errorURL)
        let httpResponse = try #require(response as? HTTPURLResponse)
        let html = try #require(String(data: data, encoding: .utf8))
        #expect(httpResponse.statusCode == 200)
        #expect(html.contains("access_denied"))

        do {
            _ = try await callbackTask.value
            Issue.record("Expected OAuth error to throw")
        } catch let error as DomainError {
            guard case .authenticationFailed(let message) = error else {
                Issue.record("Expected DomainError.authenticationFailed, got \(error)")
                return
            }
            #expect(message.contains("access_denied"))
        }
    }

    @Test("Times out cleanly without hanging when no callback arrives")
    func timesOutCleanly() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        do {
            _ = try await server.awaitCallback(expectedState: "never", timeoutSec: 0.12)
            Issue.record("Expected timeout error")
        } catch let error as DomainError {
            guard case .authenticationFailed(let message) = error else {
                Issue.record("Expected DomainError.authenticationFailed, got \(error)")
                return
            }
            #expect(message.lowercased().contains("timed out"))
        }
    }

    @Test("Task cancellation unblocks listener immediately")
    func taskCancellationStopsServerPromptly() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        let task = Task {
            try await server.awaitCallback(expectedState: "cancel-me", timeoutSec: 30)
        }

        try await Task.sleep(for: .milliseconds(40))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("Validates CSRF state before error= parameter, ignores missing-state probes, and rejects empty state / parameter pollution")
    func validatesCSRFStateBeforeOAuthErrorAndRejectsPollution() async throws {
        // Empty expectedState must be rejected immediately.
        let emptyStateServer = try LoopbackOAuthServer()
        defer { emptyStateServer.close() }
        await #expect(throws: DomainError.self) {
            _ = try await emptyStateServer.awaitCallback(expectedState: "", timeoutSec: 1)
        }

        // 1. Missing-state error probe + duplicate-state pollution must return HTTP 400 without aborting legitimate callback.
        let server1 = try LoopbackOAuthServer()
        defer { server1.close() }
        let task1 = Task {
            try await server1.awaitCallback(expectedState: "real-csrf-state", timeoutSec: 5)
        }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let missingStateErrorURL = try #require(
            URL(string: "\(server1.redirectURI)?error=access_denied&error_description=SpoofedBanner")
        )
        let (probeData, probeResp) = try await session.data(from: missingStateErrorURL)
        let probeHTTP = try #require(probeResp as? HTTPURLResponse)
        let probeHTML = String(decoding: probeData, as: UTF8.self)
        #expect(probeHTTP.statusCode == 400)
        #expect(!probeHTML.contains("SpoofedBanner"))
        #expect(!probeHTML.contains("access_denied"))

        let duplicateStateURL = try #require(
            URL(string: "\(server1.redirectURI)?state=wrong&state=real-csrf-state&code=polluted-code")
        )
        let (_, dupResp) = try await session.data(from: duplicateStateURL)
        #expect((dupResp as? HTTPURLResponse)?.statusCode == 400)

        // Legitimate callback still succeeds after probes.
        let realURL = try #require(URL(string: "\(server1.redirectURI)?code=legit-code&state=real-csrf-state"))
        let (_, realResp) = try await session.data(from: realURL)
        #expect((realResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(try await task1.value == "legit-code")

        // 2. Mismatched state alongside error= must fail as CSRF state mismatch, never echoing attacker error_description.
        let server2 = try LoopbackOAuthServer()
        defer { server2.close() }
        let task2 = Task {
            try await server2.awaitCallback(expectedState: "expected-state-2", timeoutSec: 5)
        }

        let mismatchedErrorURL = try #require(
            URL(string: "\(server2.redirectURI)?error=access_denied&error_description=AttackerText&state=wrong-state")
        )
        let (badData, badResp) = try await session.data(from: mismatchedErrorURL)
        #expect((badResp as? HTTPURLResponse)?.statusCode == 400)
        let badHTML = String(decoding: badData, as: UTF8.self)
        #expect(!badHTML.contains("AttackerText"))

        do {
            _ = try await task2.value
            Issue.record("Expected CSRF state mismatch failure")
        } catch let error as DomainError {
            guard case .authenticationFailed(let message) = error else {
                Issue.record("Expected DomainError.authenticationFailed, got \(error)")
                return
            }
            #expect(message.lowercased().contains("state"))
            #expect(!message.contains("AttackerText"))
            #expect(!message.contains("access_denied"))
        }
    }

    @Test("Enforces Host allowlist, blocks authority injection & non-GET methods, tolerates non-UTF-8 Cookie bytes, and sets security headers")
    func enforcesHostAllowlistRawASCIIParsingAndNonUTF8Cookies() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        let task = Task {
            try await server.awaitCallback(expectedState: "host-state", timeoutSec: 15)
        }

        // 1. DNS rebinding / invalid Host header rejected with 400 (listener keeps waiting).
        let badHostReq = Data(
            "GET /oauth2callback?code=evil&state=host-state HTTP/1.1\r\nHost: rebind.attacker.example:\(server.port)\r\n\r\n".utf8
        )
        let badHostResp = try await sendRawHTTPRequest(port: server.port, rawBytes: badHostReq)
        #expect(badHostResp.hasPrefix("HTTP/1.1 400 "))

        // 2. Wrong port in Host header rejected with 400.
        let wrongPortReq = Data(
            "GET /oauth2callback?code=evil&state=host-state HTTP/1.1\r\nHost: 127.0.0.1:65535\r\n\r\n".utf8
        )
        let wrongPortResp = try await sendRawHTTPRequest(port: server.port, rawBytes: wrongPortReq)
        #expect(wrongPortResp.hasPrefix("HTTP/1.1 400 "))

        // 3. Non-GET method rejected with 405.
        let postReq = Data(
            "POST /oauth2callback?code=evil&state=host-state HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8
        )
        let postResp = try await sendRawHTTPRequest(port: server.port, rawBytes: postReq)
        #expect(postResp.hasPrefix("HTTP/1.1 405 "))

        // 4. Authority injection target (@evil.com/oauth2callback) rejected with 400.
        let authorityInjectReq = Data(
            "GET @evil.com/oauth2callback?code=evil&state=host-state HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8
        )
        let authorityInjectResp = try await sendRawHTTPRequest(port: server.port, rawBytes: authorityInjectReq)
        #expect(authorityInjectResp.hasPrefix("HTTP/1.1 400 "))

        // 5. Valid Host: localhost:<port> with raw non-UTF-8 bytes in Cookie header must SUCCEED with security headers!
        var nonUTF8CookieReq = Data(
            "GET /oauth2callback?code=cookie-safe-code&state=host-state HTTP/1.1\r\nHost: localhost:\(server.port)\r\nCookie: legacy=".utf8
        )
        nonUTF8CookieReq.append(contentsOf: [0xFF, 0xFE, 0x80, 0xC3, 0x28])
        nonUTF8CookieReq.append(contentsOf: "; session=ok\r\n\r\n".utf8)

        let okResp = try await sendRawHTTPRequest(port: server.port, rawBytes: nonUTF8CookieReq)
        #expect(okResp.hasPrefix("HTTP/1.1 200 OK"))
        #expect(okResp.contains("Referrer-Policy: no-referrer"))
        #expect(okResp.contains("X-Content-Type-Options: nosniff"))
        #expect(okResp.contains("X-Frame-Options: DENY"))
        #expect(okResp.contains("Content-Security-Policy:"))

        let code = try await task.value
        #expect(code == "cookie-safe-code")

        // 6. Verify [::1]:<port> Host header is also accepted.
        let ipv6HostServer = try LoopbackOAuthServer()
        defer { ipv6HostServer.close() }
        let ipv6Task = Task {
            try await ipv6HostServer.awaitCallback(expectedState: "v6-state", timeoutSec: 15)
        }
        let ipv6Req = Data(
            "GET /oauth2callback?code=v6-code&state=v6-state HTTP/1.1\r\nHost: [::1]:\(ipv6HostServer.port)\r\n\r\n".utf8
        )
        let ipv6Resp = try await sendRawHTTPRequest(port: ipv6HostServer.port, rawBytes: ipv6Req)
        #expect(ipv6Resp.hasPrefix("HTTP/1.1 200 OK"))
        #expect(try await ipv6Task.value == "v6-code")
    }

    @Test("Slowloris client cannot bypass timeoutSec or hang Task cancellation")
    func slowlorisRespectsTimeoutAndTaskCancellation() async throws {
        // 1. Slowloris holding an incomplete request open must NOT bypass timeoutSec.
        let timeoutServer = try LoopbackOAuthServer()
        defer { timeoutServer.close() }

        let slowFD1 = try connectLoopbackSocket(port: timeoutServer.port)
        defer { Darwin.close(slowFD1) }
        sendAllBytes(Data("GET /oauth2callback?code=partial".utf8), to: slowFD1)

        let start1 = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await timeoutServer.awaitCallback(expectedState: "slow-timeout", timeoutSec: 0.30)
            Issue.record("Expected timeout under Slowloris client")
        } catch let error as DomainError {
            guard case .authenticationFailed(let message) = error else {
                Issue.record("Expected DomainError.authenticationFailed, got \(error)")
                return
            }
            #expect(message.lowercased().contains("timed out"))
        }
        let elapsed1 = ProcessInfo.processInfo.systemUptime - start1
        #expect(elapsed1 < 4.0, "Slowloris bypassed timeoutSec (elapsed: \(elapsed1)s)")

        // 2. Task cancellation must immediately unblock an active Slowloris read.
        let cancelServer = try LoopbackOAuthServer()
        defer { cancelServer.close() }

        let cancelTask = Task {
            try await cancelServer.awaitCallback(expectedState: "slow-cancel", timeoutSec: 30)
        }

        let slowFD2 = try connectLoopbackSocket(port: cancelServer.port)
        defer { Darwin.close(slowFD2) }
        sendAllBytes(Data("GET /oauth2callback".utf8), to: slowFD2)

        try await Task.sleep(for: .milliseconds(60))
        let cancelStart = ProcessInfo.processInfo.systemUptime
        cancelTask.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await cancelTask.value
        }
        let cancelElapsed = ProcessInfo.processInfo.systemUptime - cancelStart
        #expect(cancelElapsed < 3.0, "Slowloris hung Task cancellation (elapsed: \(cancelElapsed)s)")
    }

    @Test("Multiplexed poll loop serves legitimate OAuth callback immediately while idle Slowloris sockets are held open")
    func concurrentSlowlorisSocketsNeverBlockLegitimateCallback() async throws {
        let server = try LoopbackOAuthServer()
        defer { server.close() }

        let callbackTask = Task {
            try await server.awaitCallback(expectedState: "multi-state", timeoutSec: 10)
        }

        // Open 3 idle Slowloris / preconnect sockets that send partial or zero bytes and stay open.
        let slowFD1 = try connectLoopbackSocket(port: server.port)
        let slowFD2 = try connectLoopbackSocket(port: server.port)
        let slowFD3 = try connectLoopbackSocket(port: server.port)
        defer {
            Darwin.close(slowFD1)
            Darwin.close(slowFD2)
            Darwin.close(slowFD3)
        }
        sendAllBytes(Data("GET /oauth2callback?partial".utf8), to: slowFD1)
        try await Task.sleep(for: .milliseconds(40))

        // Now send the real OAuth callback on a 4th socket; it MUST succeed immediately without waiting 2s!
        let start = ProcessInfo.processInfo.systemUptime
        let validReq = Data(
            "GET /oauth2callback?code=fast-code&state=multi-state HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\n\r\n".utf8
        )
        let response = try await sendRawHTTPRequest(port: server.port, rawBytes: validReq)
        #expect(response.hasPrefix("HTTP/1.1 200 OK"))

        let code = try await callbackTask.value
        #expect(code == "fast-code")
        #expect(ProcessInfo.processInfo.systemUptime - start < 1.0)
    }
}
