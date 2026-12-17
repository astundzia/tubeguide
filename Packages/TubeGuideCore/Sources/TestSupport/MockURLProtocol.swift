import Foundation
import TubeGuideDomain

/// Thread-safe, per-session isolated URLProtocol stub so parallel Swift tests never collide.
public final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    public typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let sessionHeaderKey = "X-TubeGuide-Mock-Session"
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: RequestHandler] = [:]

    public static func makeSession(handler: @escaping RequestHandler) -> (session: URLSession, sessionId: String) {
        let sessionId = UUID().uuidString
        lock.lock()
        handlers[sessionId] = handler
        lock.unlock()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [sessionHeaderKey: sessionId]
        return (URLSession(configuration: config), sessionId)
    }

    public static func unregister(sessionId: String) {
        lock.lock()
        handlers.removeValue(forKey: sessionId)
        lock.unlock()
    }

    private static func handler(for request: URLRequest) -> RequestHandler? {
        guard let sessionId = request.value(forHTTPHeaderField: sessionHeaderKey) else {
            return nil
        }
        lock.lock()
        let found = handlers[sessionId]
        lock.unlock()
        return found
    }

    public override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: sessionHeaderKey) != nil
    }

    public override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    public override func startLoading() {
        guard let handler = Self.handler(for: request) else {
            client?.urlProtocol(
                self,
                didFailWithError: DomainError.networkError("No MockURLProtocol handler registered for request.")
            )
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    public override func stopLoading() {}
}
