import Foundation
import TubeGuideDomain

// MARK: - Telemetry Diagnostics Snapshot

/// Diagnostic counters & last-error state exposed by `WatchtimeHeartbeatReporter`
/// without ever interrupting or throwing into native `AVPlayer` playback.
public struct WatchtimeTelemetryMetrics: Sendable, Equatable {
    public var playbackStartSentCount: Int
    public var watchtimeHeartbeatSentCount: Int
    public var failedRequestCount: Int
    public var rejectedURLCount: Int
    public var lastReportedAt: Int?
    public var lastError: String?

    public init(
        playbackStartSentCount: Int = 0,
        watchtimeHeartbeatSentCount: Int = 0,
        failedRequestCount: Int = 0,
        rejectedURLCount: Int = 0,
        lastReportedAt: Int? = nil,
        lastError: String? = nil
    ) {
        self.playbackStartSentCount = playbackStartSentCount
        self.watchtimeHeartbeatSentCount = watchtimeHeartbeatSentCount
        self.failedRequestCount = failedRequestCount
        self.rejectedURLCount = rejectedURLCount
        self.lastReportedAt = lastReportedAt
        self.lastError = lastError
    }
}

// MARK: - Watchtime Heartbeat Reporter (Section 8.2 / W2-4)

/// Best-effort native `AVPlayer` watch-history writeback reporter for tvOS.
///
/// Transmits YouTube `/api/stats/playback` on stream start and `/api/stats/watchtime`
/// heartbeats every `ConfigConstants.innerTubeWatchtimeHeartbeatSec` (30s) plus on
/// pause and channel switch so YouTube's server-side watch history stays synchronized
/// across Apple TV, macOS, and YouTube apps.
public actor WatchtimeHeartbeatReporter: WatchtimeHeartbeatReporting {
    public static let requestTimeoutInterval: TimeInterval = 15
    public static let defaultHeartbeatIntervalSec: TimeInterval = TimeInterval(
        ConfigConstants.innerTubeWatchtimeHeartbeatSec
    )

    public static let defaultURLSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeoutInterval
        config.timeoutIntervalForResource = requestTimeoutInterval
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static let rfc3986UnreservedSet = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private struct ActiveHeartbeatSession: Sendable {
        let id: UUID
        let resolution: StreamResolution
        var lastReportedSec: Double
        var isPlaying: Bool
        var stateVersion: UInt64
        let positionProvider: @Sendable () async -> (currentTimeSec: Double, isPlaying: Bool)
        var task: Task<Void, Never>?
    }

    private let auth: (any AuthProviding)?
    private let session: URLSession
    private let clock: any ClockProviding

    private var telemetryMetrics = WatchtimeTelemetryMetrics()
    private var activeSession: ActiveHeartbeatSession?
    private var sessionGeneration: UInt64 = 0

    public init(
        auth: (any AuthProviding)? = nil,
        session: URLSession = WatchtimeHeartbeatReporter.defaultURLSession,
        clock: any ClockProviding = SystemClock()
    ) {
        self.auth = auth
        self.session = session
        self.clock = clock
    }

    deinit {
        activeSession?.task?.cancel()
    }

    public var metrics: WatchtimeTelemetryMetrics {
        telemetryMetrics
    }

    public var lastError: String? {
        telemetryMetrics.lastError
    }

    public var hasActivePeriodicSession: Bool {
        activeSession != nil
    }

    // MARK: - Strict Host Validation & URL Construction

    /// Strict HTTPS YouTube host allowlist protecting OAuth Bearer tokens from exfiltration
    /// to untrusted or non-HTTPS tracking endpoints.
    public static func isAllowedTrackingURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty
        else {
            return false
        }
        let normalizedHost = rawHost.lowercased().hasSuffix(".")
            ? String(rawHost.lowercased().dropLast())
            : rawHost.lowercased()
        return normalizedHost == "youtube.com" || normalizedHost.hasSuffix(".youtube.com")
    }

    /// Constructs the `/api/stats/playback` URL with `cpn`, `docid`, `len`, `cmt`, `ver=2`,
    /// `ns=yt`, and `final=0`, preserving existing YouTube query metadata from `playbackTrackingURL`.
    public static func buildPlaybackURL(
        resolution: StreamResolution,
        currentTimeSec: Double
    ) -> URL? {
        guard let baseURL = resolution.playbackTrackingURL,
              isAllowedTrackingURL(baseURL),
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else {
            return nil
        }

        let safeCurrentSec = sanitizeSeconds(currentTimeSec)
        let safeDurationSec = Double(max(0, resolution.durationSec))

        let updates: [(String, String)] = [
            ("cpn", resolution.cpn),
            ("docid", resolution.videoId),
            ("len", formatSeconds(safeDurationSec)),
            ("cmt", formatSeconds(safeCurrentSec)),
            ("ver", "2"),
            ("ns", "yt"),
            ("final", "0")
        ]
        components.percentEncodedQueryItems = mergePercentEncodedQueryItems(
            existing: components.percentEncodedQueryItems,
            updates: updates
        )
        return components.url
    }

    /// Constructs the `/api/stats/watchtime` URL with `cpn`, `docid`, `len`, `st`, `et`, `cmt`,
    /// `state=playing|paused`, `ver=2`, `ns=yt`, and `final=0|1`, clamping NaN/negative intervals
    /// so `0 <= st <= et` always holds.
    public static func buildWatchtimeURL(
        resolution: StreamResolution,
        startSec: Double,
        endSec: Double,
        isPlaying: Bool,
        isFinal: Bool = false
    ) -> URL? {
        guard let baseURL = resolution.watchtimeTrackingURL,
              isAllowedTrackingURL(baseURL),
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else {
            return nil
        }

        let clampedStart = sanitizeSeconds(startSec)
        let clampedEnd = max(clampedStart, sanitizeSeconds(endSec))
        let safeDurationSec = Double(max(0, resolution.durationSec))

        let updates: [(String, String)] = [
            ("cpn", resolution.cpn),
            ("docid", resolution.videoId),
            ("len", formatSeconds(safeDurationSec)),
            ("st", formatSeconds(clampedStart)),
            ("et", formatSeconds(clampedEnd)),
            ("cmt", formatSeconds(clampedEnd)),
            ("state", isPlaying ? "playing" : "paused"),
            ("ver", "2"),
            ("ns", "yt"),
            ("final", isFinal ? "1" : "0")
        ]
        components.percentEncodedQueryItems = mergePercentEncodedQueryItems(
            existing: components.percentEncodedQueryItems,
            updates: updates
        )
        return components.url
    }

    // MARK: - WatchtimeHeartbeatReporting

    public func reportPlaybackStart(resolution: StreamResolution, currentTimeSec: Double) async {
        guard let baseURL = resolution.playbackTrackingURL else {
            telemetryMetrics.lastError = "Missing playbackTrackingURL for video '\(resolution.videoId)'."
            return
        }
        guard Self.isAllowedTrackingURL(baseURL),
              let requestURL = Self.buildPlaybackURL(resolution: resolution, currentTimeSec: currentTimeSec)
        else {
            telemetryMetrics.rejectedURLCount += 1
            telemetryMetrics.lastError = "Rejected untrusted playback tracking URL: \(baseURL.absoluteString)"
            return
        }

        let succeeded = await sendTelemetryGET(url: requestURL, label: "playback")
        if succeeded {
            telemetryMetrics.playbackStartSentCount += 1
            telemetryMetrics.lastReportedAt = clock.nowUnix
            telemetryMetrics.lastError = nil
        }
    }

    public func reportWatchtimeHeartbeat(
        resolution: StreamResolution,
        startSec: Double,
        endSec: Double,
        isPlaying: Bool
    ) async {
        await reportWatchtimeHeartbeat(
            resolution: resolution,
            startSec: startSec,
            endSec: endSec,
            isPlaying: isPlaying,
            isFinal: false
        )
    }

    /// Sends a single `/api/stats/watchtime` heartbeat with explicit `isFinal` control (`final=0|1`).
    public func reportWatchtimeHeartbeat(
        resolution: StreamResolution,
        startSec: Double,
        endSec: Double,
        isPlaying: Bool,
        isFinal: Bool
    ) async {
        guard let baseURL = resolution.watchtimeTrackingURL else {
            telemetryMetrics.lastError = "Missing watchtimeTrackingURL for video '\(resolution.videoId)'."
            return
        }
        guard Self.isAllowedTrackingURL(baseURL),
              let requestURL = Self.buildWatchtimeURL(
                resolution: resolution,
                startSec: startSec,
                endSec: endSec,
                isPlaying: isPlaying,
                isFinal: isFinal
              )
        else {
            telemetryMetrics.rejectedURLCount += 1
            telemetryMetrics.lastError = "Rejected untrusted watchtime tracking URL: \(baseURL.absoluteString)"
            return
        }

        let succeeded = await sendTelemetryGET(url: requestURL, label: "watchtime")
        if succeeded {
            telemetryMetrics.watchtimeHeartbeatSentCount += 1
            telemetryMetrics.lastReportedAt = clock.nowUnix
            telemetryMetrics.lastError = nil
        }
    }

    // MARK: - Periodic Heartbeat Scheduler Helper (30s Cadence + Pause / Channel Switch Flush)

    /// Starts periodic watchtime heartbeats for a playback session (default every
    /// `ConfigConstants.innerTubeWatchtimeHeartbeatSec` = 30s). If another session is already
    /// active (such as on channel switch), flushes and stops it first with `final=1`.
    public func startPeriodicHeartbeats(
        resolution: StreamResolution,
        initialTimeSec: Double = 0,
        intervalSec: TimeInterval = WatchtimeHeartbeatReporter.defaultHeartbeatIntervalSec,
        positionProvider: @escaping @Sendable () async -> (currentTimeSec: Double, isPlaying: Bool)
    ) async {
        sessionGeneration &+= 1
        let myGeneration = sessionGeneration

        if activeSession != nil {
            await flushAndStopCurrentSession(finalTimeSec: nil)
            guard sessionGeneration == myGeneration, !Task.isCancelled else {
                return
            }
        }

        let safeStartSec = Self.sanitizeSeconds(initialTimeSec)
        let sessionId = UUID()
        let clampedInterval = min(
            86_400.0,
            max(0.01, intervalSec.isFinite ? intervalSec : Self.defaultHeartbeatIntervalSec)
        )

        activeSession?.task?.cancel()
        let newSession = ActiveHeartbeatSession(
            id: sessionId,
            resolution: resolution,
            lastReportedSec: safeStartSec,
            isPlaying: true,
            stateVersion: 0,
            positionProvider: positionProvider,
            task: nil
        )
        activeSession = newSession

        await reportPlaybackStart(resolution: resolution, currentTimeSec: safeStartSec)

        // Guard against a concurrent `flushAndStop()`, `reportPause()`, cancellation, or channel switch during `reportPlaybackStart`.
        guard sessionGeneration == myGeneration,
              !Task.isCancelled,
              var current = activeSession,
              current.id == sessionId
        else {
            if activeSession?.id == sessionId {
                activeSession?.task?.cancel()
                activeSession = nil
            }
            return
        }

        let sleepNanoseconds = UInt64(clampedInterval * 1_000_000_000)
        current.task?.cancel()
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: sleepNanoseconds)
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }
                let shouldContinue = await self.performScheduledTick(sessionId: sessionId)
                if !shouldContinue {
                    break
                }
            }
        }
        current.task = task
        activeSession = current
    }

    /// Immediately flushes elapsed watchtime when the user pauses playback (`state=paused`, `final=0`)
    /// while keeping the session registered for resumption or subsequent `flushAndStop()`.
    public func reportPause(currentTimeSec: Double) async {
        guard var current = activeSession else { return }
        let startSec = current.lastReportedSec
        let endSec = max(startSec, Self.sanitizeSeconds(currentTimeSec))
        current.lastReportedSec = endSec
        current.isPlaying = false
        current.stateVersion &+= 1
        activeSession = current

        await reportWatchtimeHeartbeat(
            resolution: current.resolution,
            startSec: startSec,
            endSec: endSec,
            isPlaying: false,
            isFinal: false
        )
    }

    /// Cancels the active periodic timer and transmits a final watchtime flush (`final=1`)
    /// on channel switch, video completion, or player teardown.
    public func flushAndStop(finalTimeSec: Double? = nil) async {
        sessionGeneration &+= 1
        await flushAndStopCurrentSession(finalTimeSec: finalTimeSec)
    }

    // MARK: - Private Helpers

    private func flushAndStopCurrentSession(finalTimeSec: Double?) async {
        guard let current = activeSession else { return }
        current.task?.cancel()
        activeSession = nil

        let rawEnd: Double
        if let finalTimeSec {
            rawEnd = finalTimeSec
        } else {
            let state = await current.positionProvider()
            rawEnd = state.currentTimeSec
        }

        let startSec = current.lastReportedSec
        let endSec = max(startSec, Self.sanitizeSeconds(rawEnd))

        await reportWatchtimeHeartbeat(
            resolution: current.resolution,
            startSec: startSec,
            endSec: endSec,
            isPlaying: false,
            isFinal: true
        )
    }

    private func performScheduledTick(sessionId: UUID) async -> Bool {
        guard let current = activeSession, current.id == sessionId else { return false }
        let expectedStateVersion = current.stateVersion
        let sample = await current.positionProvider()
        guard var latest = activeSession, latest.id == sessionId else { return false }
        // Discard stale samples captured before a concurrent `reportPause` or state transition
        // so we never emit `state=playing` immediately after `state=paused`.
        guard latest.stateVersion == expectedStateVersion else { return true }

        let startSec = latest.lastReportedSec
        let endSec = max(startSec, Self.sanitizeSeconds(sample.currentTimeSec))
        latest.lastReportedSec = endSec
        latest.isPlaying = sample.isPlaying
        activeSession = latest

        if !sample.isPlaying && endSec == startSec {
            return true
        }

        await reportWatchtimeHeartbeat(
            resolution: latest.resolution,
            startSec: startSec,
            endSec: endSec,
            isPlaying: sample.isPlaying,
            isFinal: false
        )
        return activeSession?.id == sessionId
    }

    private func sendTelemetryGET(url: URL, label: String) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.requestTimeoutInterval

        if let auth,
           let token = try? await auth.validAccessToken()
        {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
            }
        }

        do {
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                telemetryMetrics.failedRequestCount += 1
                telemetryMetrics.lastError = "YouTube \(label) telemetry returned a non-HTTP response."
                return false
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                telemetryMetrics.failedRequestCount += 1
                telemetryMetrics.lastError = "YouTube \(label) telemetry returned HTTP \(httpResponse.statusCode)."
                return false
            }
            return true
        } catch {
            telemetryMetrics.failedRequestCount += 1
            telemetryMetrics.lastError = "YouTube \(label) telemetry failed: \(error.localizedDescription)"
            return false
        }
    }

    private static func sanitizeSeconds(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0.0 }
        return value
    }

    private static func formatSeconds(_ value: Double) -> String {
        String(format: "%.3f", locale: posixLocale, sanitizeSeconds(value))
    }

    private static func percentEncodeRFC3986(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: rfc3986UnreservedSet) ?? string
    }

    private static func mergePercentEncodedQueryItems(
        existing: [URLQueryItem]?,
        updates: [(String, String)]
    ) -> [URLQueryItem] {
        let managedNames = Set(updates.map(\.0))
        var merged = (existing ?? []).filter { item in
            let decodedName = item.name.removingPercentEncoding ?? item.name
            return !managedNames.contains(item.name) && !managedNames.contains(decodedName)
        }
        for (name, value) in updates {
            merged.append(
                URLQueryItem(
                    name: percentEncodeRFC3986(name),
                    value: percentEncodeRFC3986(value)
                )
            )
        }
        return merged
    }
}
