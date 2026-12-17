import Foundation
import Network
import os

/// Lightweight, zero-dependency local HTTP/1.1 REST API server built on `Network.framework`.
/// Binds to `127.0.0.1` by default (or `0.0.0.0` only when `allowLAN` is explicitly enabled)
/// and enforces constant-time Bearer authentication on every request.
public actor RemoteAPIServer {
    private static let maxConcurrentConnections = 32
    private static let requestTimeoutNanoseconds: UInt64 = 5_000_000_000

    private struct StartWaitState: Sendable {
        var continuation: CheckedContinuation<UInt16, Error>?
        var result: Result<UInt16, Error>?
    }

    private let listenerQueue = DispatchQueue(label: "com.tubeguide.remote-api.listener")
    private var listener: NWListener?
    private var pendingStartCancel: (@Sendable () -> Void)?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var configuration: RemoteAPIConfiguration?
    private var handler: (any RemoteAPIControlHandler)?
    private var boundPort: UInt16?
    private var startGeneration: UInt64 = 0

    public init() {}

    deinit {
        pendingStartCancel?()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for connection in activeConnections.values {
            connection.cancel()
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

        self.pendingStartCancel = {
            finishStart(.failure(CancellationError()))
        }

        let hasBecomeReady = OSAllocatedUnfairLock<Bool>(initialState: false)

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
                        Task {
                            await self.acceptConnection(connection, generation: myGeneration)
                        }
                    }

                    listener.start(queue: self.listenerQueue)
                }
            } onCancel: {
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

        let openConnections = Array(activeConnections.values)
        activeConnections.removeAll()
        for connection in openConnections {
            connection.cancel()
        }
    }

    // MARK: - Connection Lifecycle

    private func acceptConnection(_ connection: NWConnection, generation: UInt64) {
        guard listener != nil, startGeneration == generation else {
            connection.cancel()
            return
        }
        if activeConnections.count >= Self.maxConcurrentConnections {
            connection.cancel()
            return
        }

        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection
        connection.start(queue: listenerQueue)

        Task { [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            await self.serveConnection(connection, key: key, generation: generation)
        }
    }

    private func removeConnection(key: ObjectIdentifier) {
        activeConnections.removeValue(forKey: key)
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

        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: Self.requestTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            connection.cancel()
        }
        defer { timeoutTask.cancel() }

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

        guard listener != nil,
              startGeneration == generation,
              let request = parsedRequest,
              let token = configuration?.bearerToken,
              let handler else {
            return
        }

        let response = await RemoteAPIRouter.handle(
            request,
            expectedToken: token,
            handler: handler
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
