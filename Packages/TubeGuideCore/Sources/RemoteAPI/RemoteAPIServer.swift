import Darwin
import Foundation
import Network
import os

/// Lightweight, zero-dependency local HTTP/1.1 REST API server built on `Network.framework`.
/// Binds to `127.0.0.1` by default (or private LAN peers only — RFC 1918 / RFC 4193 / link-local —
/// when `allowLAN` is explicitly enabled) and enforces Host/Origin checks plus constant-time
/// Bearer authentication on every request.
public actor RemoteAPIServer {
    private static let maxConcurrentConnections = 32
    private static let maxConnectionsPerPeerIP = 8
    private static let headerReadTimeoutNanoseconds: UInt64 = 2_000_000_000
    private static let requestTimeoutNanoseconds: UInt64 = 5_000_000_000
    private static let defaultListenerStartupTimeoutNanoseconds: UInt64 = 4_000_000_000

    private struct StartWaitState: Sendable {
        var continuation: CheckedContinuation<UInt16, Error>?
        var result: Result<UInt16, Error>?
    }

    private let listenerQueue = DispatchQueue(label: "com.tubeguide.remote-api.listener")
    private let startupTimeoutNanoseconds: UInt64
    private let liveConnectionCount = OSAllocatedUnfairLock<Int>(initialState: 0)
    private var listener: NWListener?
    private var pendingStartCancel: (@Sendable () -> Void)?
    private var activeConnections: [ObjectIdentifier: (connection: NWConnection, peerIP: String)] = [:]
    private var activeConnectionsByPeerIP: [String: Int] = [:]
    private var configuration: RemoteAPIConfiguration?
    private var handler: (any RemoteAPIControlHandler)?
    private var boundPort: UInt16?
    private var startGeneration: UInt64 = 0

    public init(startupTimeoutNanoseconds: UInt64 = 4_000_000_000) {
        self.startupTimeoutNanoseconds = max(100_000_000, startupTimeoutNanoseconds)
    }

    deinit {
        pendingStartCancel?()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for entry in activeConnections.values {
            entry.connection.cancel()
        }
    }

    // MARK: - Peer Address Allowlist (Loopback & Private LAN Only)

    /// Returns `true` only when `ipString` is loopback (`127.0.0.0/8`, `::1`), or — when
    /// `allowLAN == true` — a private LAN address (RFC 1918 IPv4, IPv4 link-local `169.254.0.0/16`,
    /// RFC 4193 IPv6 ULA `fc00::/7`, or IPv6 link-local `fe80::/10`). Public IPv4/IPv6 peers
    /// are unconditionally rejected.
    public static func isAllowedPeerIP(_ ipString: String, allowLAN: Bool) -> Bool {
        let strippedZone = ipString.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ipString
        let trimmed = strippedZone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var addr4 = in_addr()
        if trimmed.withCString({ Darwin.inet_pton(AF_INET, $0, &addr4) }) == 1 {
            let raw = addr4.s_addr
            let bytes = withUnsafeBytes(of: raw) { Array($0) }
            return isAllowedIPv4Bytes(bytes, allowLAN: allowLAN)
        }

        var addr6 = in6_addr()
        if trimmed.withCString({ Darwin.inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            let bytes = withUnsafeBytes(of: addr6) { Array($0) }
            return isAllowedIPv6Bytes(bytes, allowLAN: allowLAN)
        }

        return false
    }

    internal static func isAllowedIPv4Bytes(_ bytes: [UInt8], allowLAN: Bool) -> Bool {
        guard bytes.count == 4 else { return false }
        let b0 = bytes[0]
        let b1 = bytes[1]
        if b0 == 127 { return true }
        guard allowLAN else { return false }
        if b0 == 10 { return true } // 10.0.0.0/8 (RFC 1918)
        if b0 == 172 && (16...31).contains(b1) { return true } // 172.16.0.0/12 (RFC 1918)
        if b0 == 192 && b1 == 168 { return true } // 192.168.0.0/16 (RFC 1918)
        if b0 == 169 && b1 == 254 { return true } // 169.254.0.0/16 (link-local)
        return false
    }

    internal static func isAllowedIPv6Bytes(_ bytes: [UInt8], allowLAN: Bool) -> Bool {
        guard bytes.count == 16 else { return false }
        // IPv4-mapped IPv6 (`::ffff:a.b.c.d`)
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            return isAllowedIPv4Bytes(Array(bytes[12..<16]), allowLAN: allowLAN)
        }
        // Loopback `::1`
        let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        if isLoopback { return true }
        guard allowLAN else { return false }
        // Unique Local Address `fc00::/7` (RFC 4193)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // Link-local `fe80::/10`
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        return false
    }

    private static func inspectPeerEndpoint(
        _ endpoint: NWEndpoint,
        allowLAN: Bool
    ) -> (allowed: Bool, peerKey: String) {
        guard case .hostPort(let host, _) = endpoint else {
            return (false, "unknown")
        }
        switch host {
        case .ipv4(let ipv4):
            let bytes = Array(ipv4.rawValue)
            let allowed = isAllowedIPv4Bytes(bytes, allowLAN: allowLAN)
            return (allowed, ipv4.debugDescription)
        case .ipv6(let ipv6):
            let bytes = Array(ipv6.rawValue)
            let allowed = isAllowedIPv6Bytes(bytes, allowLAN: allowLAN)
            return (allowed, ipv6.debugDescription)
        case .name(let name, _):
            let allowed = isAllowedPeerIP(name, allowLAN: allowLAN)
            return (allowed, name)
        @unknown default:
            return (false, "unknown")
        }
    }

    internal static func isNonTransientWaitingError(_ error: NWError) -> Bool {
        switch error {
        case .posix(let code):
            return code == .EADDRINUSE || code == .EACCES || code == .EPERM || code == .EADDRNOTAVAIL
        default:
            return false
        }
    }

    public var isRunning: Bool {
        listener != nil && boundPort != nil
    }

    public var currentPort: UInt16? {
        boundPort
    }

    /// Starts (or restarts) the local REST server with `configuration` and returns the bound port.
    /// Passing `configuration.port == 0` binds an ephemeral OS port (useful for automated tests).
    @discardableResult
    public func start(
        configuration: RemoteAPIConfiguration,
        handler: any RemoteAPIControlHandler
    ) async throws -> UInt16 {
        startGeneration &+= 1
        let myGeneration = startGeneration
        teardownCurrentListenerAndConnections(clearConfiguration: true)

        guard configuration.isEnabled else {
            self.configuration = configuration
            self.handler = handler
            return 0
        }

        try Task.checkCancellation()

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        if configuration.allowLAN {
            if configuration.port == 0 {
                listener = try NWListener(using: parameters)
            } else if let nwPort = NWEndpoint.Port(rawValue: configuration.port) {
                listener = try NWListener(using: parameters, on: nwPort)
            } else {
                throw RemoteAPIActionError.badRequest("Invalid port \(configuration.port).")
            }
        } else {
            let nwPort: NWEndpoint.Port
            if configuration.port == 0 {
                nwPort = .any
            } else if let explicit = NWEndpoint.Port(rawValue: configuration.port) {
                nwPort = explicit
            } else {
                throw RemoteAPIActionError.badRequest("Invalid port \(configuration.port).")
            }
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            listener = try NWListener(using: parameters)
        }

        self.configuration = configuration
        self.handler = handler
        self.listener = listener
        listener.newConnectionLimit = Self.maxConcurrentConnections

        let waitState = OSAllocatedUnfairLock<StartWaitState>(initialState: StartWaitState())
        let finishStart: @Sendable (Result<UInt16, Error>) -> Void = { result in
            let continuationToResume: CheckedContinuation<UInt16, Error>? = waitState.withLock { state in
                guard state.result == nil else { return nil }
                state.result = result
                let cont = state.continuation
                state.continuation = nil
                return cont
            }
            continuationToResume?.resume(with: result)
        }

        let startupTimeoutNs = self.startupTimeoutNanoseconds
        let startupTimeoutTask = Task {
            try? await Task.sleep(nanoseconds: startupTimeoutNs)
            guard !Task.isCancelled else { return }
            finishStart(
                .failure(
                    NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(ETIMEDOUT),
                        userInfo: [
                            NSLocalizedDescriptionKey: "Remote API listener timed out waiting to bind on port \(configuration.port)."
                        ]
                    )
                )
            )
        }
        defer { startupTimeoutTask.cancel() }

        self.pendingStartCancel = {
            startupTimeoutTask.cancel()
            finishStart(.failure(CancellationError()))
        }

        let hasBecomeReady = OSAllocatedUnfairLock<Bool>(initialState: false)
        let allowLAN = configuration.allowLAN
        let liveCounter = self.liveConnectionCount

        let actualPort: UInt16
        do {
            actualPort = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let immediateResult: Result<UInt16, Error>? = waitState.withLock { state in
                        if let existing = state.result {
                            return existing
                        }
                        state.continuation = continuation
                        return nil
                    }
                    if let immediateResult {
                        continuation.resume(with: immediateResult)
                        return
                    }

                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        switch state {
                        case .ready:
                            hasBecomeReady.withLock { $0 = true }
                            let port = listener?.port?.rawValue ?? configuration.port
                            finishStart(.success(port))
                        case .waiting(let error):
                            if Self.isNonTransientWaitingError(error) {
                                finishStart(.failure(error))
                            }
                        case .failed(let error):
                            let alreadyReady = hasBecomeReady.withLock { $0 }
                            finishStart(.failure(error))
                            if alreadyReady {
                                Task { [weak self] in
                                    await self?.handleListenerFailure(generation: myGeneration)
                                }
                            }
                        case .cancelled:
                            finishStart(.failure(CancellationError()))
                        default:
                            break
                        }
                    }

                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self else {
                            connection.cancel()
                            return
                        }
                        let peerCheck = Self.inspectPeerEndpoint(connection.endpoint, allowLAN: allowLAN)
                        guard peerCheck.allowed else {
                            connection.cancel()
                            return
                        }
                        let reserved = liveCounter.withLock { count -> Bool in
                            guard count < Self.maxConcurrentConnections else { return false }
                            count += 1
                            return true
                        }
                        guard reserved else {
                            connection.cancel()
                            return
                        }
                        Task {
                            await self.acceptConnection(
                                connection,
                                peerIP: peerCheck.peerKey,
                                generation: myGeneration
                            )
                        }
                    }

                    listener.start(queue: self.listenerQueue)
                }
            } onCancel: {
                startupTimeoutTask.cancel()
                finishStart(.failure(CancellationError()))
            }

            if self.startGeneration == myGeneration {
                self.pendingStartCancel = nil
            }
        } catch {
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            if self.startGeneration == myGeneration {
                self.pendingStartCancel = nil
                if self.listener === listener {
                    self.listener = nil
                    self.boundPort = nil
                    self.configuration = nil
                    self.handler = nil
                }
            }
            throw error
        }

        guard self.startGeneration == myGeneration,
              self.listener === listener,
              !Task.isCancelled
        else {
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            if self.startGeneration == myGeneration {
                self.pendingStartCancel = nil
                if self.listener === listener {
                    self.listener = nil
                    self.boundPort = nil
                    self.configuration = nil
                    self.handler = nil
                }
            }
            throw CancellationError()
        }

        self.boundPort = actualPort
        return actualPort
    }

    public func updateBearerToken(_ token: String) {
        configuration?.bearerToken = token
    }

    public func stop() async {
        startGeneration &+= 1
        teardownCurrentListenerAndConnections(clearConfiguration: true)
    }

    private func handleListenerFailure(generation: UInt64) {
        guard startGeneration == generation else { return }
        startGeneration &+= 1
        teardownCurrentListenerAndConnections(clearConfiguration: true)
    }

    private func teardownCurrentListenerAndConnections(clearConfiguration: Bool) {
        let cancelPending = pendingStartCancel
        pendingStartCancel = nil
        cancelPending?()

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        boundPort = nil
        if clearConfiguration {
            configuration = nil
            handler = nil
        }

        let openEntries = Array(activeConnections.values)
        activeConnections.removeAll()
        activeConnectionsByPeerIP.removeAll()
        liveConnectionCount.withLock { $0 = 0 }
        for entry in openEntries {
            entry.connection.cancel()
        }
    }

    // MARK: - Connection Lifecycle

    private func acceptConnection(_ connection: NWConnection, peerIP: String, generation: UInt64) {
        guard listener != nil, startGeneration == generation else {
            decrementLiveConnectionCount()
            connection.cancel()
            return
        }
        let currentForPeer = activeConnectionsByPeerIP[peerIP, default: 0]
        if activeConnections.count >= Self.maxConcurrentConnections
            || currentForPeer >= Self.maxConnectionsPerPeerIP
        {
            decrementLiveConnectionCount()
            connection.cancel()
            return
        }

        let key = ObjectIdentifier(connection)
        activeConnections[key] = (connection: connection, peerIP: peerIP)
        activeConnectionsByPeerIP[peerIP] = currentForPeer + 1
        connection.start(queue: listenerQueue)

        Task { [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            await self.serveConnection(connection, key: key, generation: generation)
        }
    }

    private func decrementLiveConnectionCount() {
        liveConnectionCount.withLock { count in
            if count > 0 { count -= 1 }
        }
    }

    private func removeConnection(key: ObjectIdentifier) {
        guard let removed = activeConnections.removeValue(forKey: key) else { return }
        decrementLiveConnectionCount()
        if let current = activeConnectionsByPeerIP[removed.peerIP] {
            if current <= 1 {
                activeConnectionsByPeerIP.removeValue(forKey: removed.peerIP)
            } else {
                activeConnectionsByPeerIP[removed.peerIP] = current - 1
            }
        }
    }

    private func serveConnection(
        _ connection: NWConnection,
        key: ObjectIdentifier,
        generation: UInt64
    ) async {
        defer {
            removeConnection(key: key)
            connection.cancel()
        }

        let headerTimeoutTask = Task {
            try? await Task.sleep(nanoseconds: Self.headerReadTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            connection.cancel()
        }
        defer { headerTimeoutTask.cancel() }

        var buffer = Data()
        var parsedRequest: RemoteHTTPRequest?

        while parsedRequest == nil {
            let chunk: (Data?, Bool)
            do {
                chunk = try await receiveChunk(on: connection)
            } catch {
                return
            }

            if let data = chunk.0, !data.isEmpty {
                buffer.append(data)
            }

            switch RemoteHTTPParser.parse(buffer) {
            case .complete(let request):
                parsedRequest = request
            case .invalid(let statusCode, let message):
                let response = RemoteHTTPResponse.json(
                    statusCode: statusCode,
                    payload: RemoteAPIErrorResponse(error: "invalid_request", message: message)
                )
                await sendResponse(response, on: connection)
                return
            case .incomplete:
                if chunk.1 || (chunk.0?.isEmpty ?? true) {
                    return
                }
            }
        }

        headerTimeoutTask.cancel()

        let handlerTimeoutTask = Task {
            try? await Task.sleep(nanoseconds: Self.requestTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            connection.cancel()
        }
        defer { handlerTimeoutTask.cancel() }

        guard listener != nil,
              startGeneration == generation,
              let request = parsedRequest,
              let config = configuration,
              let handler else {
            return
        }

        let response = await RemoteAPIRouter.handle(
            request,
            expectedToken: config.bearerToken,
            handler: handler,
            allowLAN: config.allowLAN,
            listeningPort: boundPort
        )
        await sendResponse(response, on: connection)
    }

    private func receiveChunk(on connection: NWConnection) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: RemoteHTTPParser.maxRequestBytes) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, isComplete))
                }
            }
        }
    }

    private func sendResponse(_ response: RemoteHTTPResponse, on connection: NWConnection) async {
        let wireData = response.serializedHTTPData()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(
                content: wireData,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in
                    continuation.resume()
                }
            )
        }
    }
}
