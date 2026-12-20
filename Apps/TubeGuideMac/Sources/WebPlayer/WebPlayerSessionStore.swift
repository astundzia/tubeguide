import Foundation
import TubeGuideDomain
import WebKit

/// Snapshot of the macOS `WKWebsiteDataStore` media-plane Google / YouTube session health.
public struct MediaSessionHealth: Sendable, Codable, Equatable {
    public var isSignedIn: Bool
    public var hasPremiumSessionCookies: Bool
    public var cookieCount: Int
    public var checkedAt: Date

    public init(
        isSignedIn: Bool = false,
        hasPremiumSessionCookies: Bool = false,
        cookieCount: Int = 0,
        checkedAt: Date = Date()
    ) {
        self.isSignedIn = isSignedIn
        self.hasPremiumSessionCookies = hasPremiumSessionCookies
        self.cookieCount = cookieCount
        self.checkedAt = checkedAt
    }
}

/// Lightweight Sendable cookie projection used for pure-Swift session evaluation.
public struct SessionCookieSnapshot: Sendable, Equatable, Hashable {
    public var name: String
    public var value: String
    public var domain: String
    public var expiresDate: Date?

    public init(name: String, value: String, domain: String, expiresDate: Date? = nil) {
        self.name = name
        self.value = value
        self.domain = domain
        self.expiresDate = expiresDate
    }

    public init(cookie: HTTPCookie) {
        self.name = cookie.name
        self.value = cookie.value
        self.domain = cookie.domain
        self.expiresDate = cookie.expiresDate
    }
}

/// Manages the shared persistent `WKWebsiteDataStore` used by macOS playback (`YouTubeWebPlayerView`),
/// Google Sign-In (`GoogleSignInSheetView`), and background watch-history sync.
@MainActor
public final class WebPlayerSessionStore {
    /// Shared store backed by `WKWebsiteDataStore.default()`.
    public static let shared = WebPlayerSessionStore(dataStore: .default())

    /// Core Google / YouTube authentication cookies inspected for session health.
    public nonisolated static let sessionCookieNames: Set<String> = [
        "SID",
        "SAPISID",
        "__Secure-3PSID",
        "LOGIN_INFO"
    ]

    /// Core Google auth cookies indicating an authenticated account.
    private nonisolated static let coreAuthCookieNames: Set<String> = [
        "SID",
        "SAPISID",
        "__Secure-3PSID"
    ]

    /// Secure YouTube auth cookies required for Premium entitlement & high-bitrate streams.
    private nonisolated static let secureAuthCookieNames: Set<String> = [
        "SAPISID",
        "__Secure-3PSID"
    ]

    public let dataStore: WKWebsiteDataStore

    public init(dataStore: WKWebsiteDataStore = .default()) {
        self.dataStore = dataStore
    }

    /// Inspects cookies in the persistent `WKWebsiteDataStore` to determine YouTube/Google sign-in health.
    public func checkYouTubeSessionHealth() async -> MediaSessionHealth {
        let cookies = await dataStore.httpCookieStore.allCookies()
        return Self.evaluateCookies(cookies, at: Date())
    }

    /// Removes YouTube and Google session cookies from the managed `WKWebsiteDataStore`.
    public func clearYouTubeSessionCookies() async {
        let cookieStore = dataStore.httpCookieStore
        let cookies = await cookieStore.allCookies()
        for cookie in cookies where Self.isYouTubeOrGoogleDomain(cookie.domain) {
            await cookieStore.deleteCookie(cookie)
        }
    }

    /// Exports non-expired YouTube and Google session cookies from `WKWebsiteDataStore`
    /// for optional owner-only (`0600`) iCloud Drive session sync across the user's own Macs.
    public func exportYouTubeSessionCookies(now: Date = Date()) async -> [SyncedHTTPCookie] {
        let cookies = await dataStore.httpCookieStore.allCookies()
        return Self.serializeYouTubeSessionCookies(cookies, now: now)
    }

    /// Imports previously synced YouTube and Google session cookies into `WKWebsiteDataStore`,
    /// validating strict `.youtube.com`/`.google.com` domain allowlisting and skipping expired entries.
    @discardableResult
    public func importYouTubeSessionCookies(
        _ syncedCookies: [SyncedHTTPCookie],
        now: Date = Date()
    ) async -> Int {
        let cookieStore = dataStore.httpCookieStore
        var importedCount = 0
        for synced in syncedCookies {
            guard let cookie = Self.makeHTTPCookie(from: synced, now: now) else {
                continue
            }
            await cookieStore.setCookie(cookie)
            importedCount += 1
        }
        return importedCount
    }

    /// Pure deterministic serializer converting `[HTTPCookie]` into allowlisted `[SyncedHTTPCookie]`.
    public nonisolated static func serializeYouTubeSessionCookies(
        _ cookies: [HTTPCookie],
        now: Date = Date()
    ) -> [SyncedHTTPCookie] {
        var result: [SyncedHTTPCookie] = []
        result.reserveCapacity(cookies.count)
        for cookie in cookies {
            guard let normalizedDomain = SyncedHTTPCookie.normalizedAllowedYouTubeDomain(cookie.domain) else { continue }
            guard !cookie.name.isEmpty, !cookie.value.isEmpty else { continue }
            if let expires = cookie.expiresDate, expires <= now {
                continue
            }
            result.append(
                SyncedHTTPCookie(
                    name: cookie.name,
                    value: cookie.value,
                    domain: normalizedDomain,
                    path: cookie.path.isEmpty ? "/" : cookie.path,
                    expiresAt: cookie.expiresDate?.timeIntervalSince1970,
                    isSecure: cookie.isSecure,
                    isHTTPOnly: cookie.isHTTPOnly,
                    sameSitePolicy: cookie.sameSitePolicy?.rawValue
                )
            )
        }
        return result.sorted { lhs, rhs in
            if lhs.domain != rhs.domain { return lhs.domain < rhs.domain }
            if lhs.path != rhs.path { return lhs.path < rhs.path }
            return lhs.name < rhs.name
        }
    }

    /// Pure deterministic reconstructor building a validated `HTTPCookie` from `SyncedHTTPCookie`.
    public nonisolated static func makeHTTPCookie(
        from synced: SyncedHTTPCookie,
        now: Date = Date()
    ) -> HTTPCookie? {
        guard let normalizedDomain = SyncedHTTPCookie.normalizedAllowedYouTubeDomain(synced.domain) else { return nil }
        guard !synced.name.isEmpty, !synced.value.isEmpty else { return nil }
        guard !synced.isExpired(at: now) else { return nil }

        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: synced.name,
            .value: synced.value,
            .domain: normalizedDomain,
            .path: synced.path.isEmpty ? "/" : synced.path
        ]
        if let expiresAt = synced.expiresAt {
            properties[.expires] = Date(timeIntervalSince1970: expiresAt)
        }
        if synced.isSecure {
            properties[.secure] = "TRUE"
        }
        if synced.isHTTPOnly {
            properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
        }
        if let rawSameSite = synced.sameSitePolicy, !rawSameSite.isEmpty {
            properties[.sameSitePolicy] = HTTPCookieStringPolicy(rawValue: rawSameSite)
        }
        return HTTPCookie(properties: properties)
    }

    /// Pure evaluator for `HTTPCookie` arrays (convenient for offline deterministic testing).
    public nonisolated static func evaluateCookies(
        _ cookies: [HTTPCookie],
        at now: Date = Date()
    ) -> MediaSessionHealth {
        evaluateCookieSnapshots(cookies.map(SessionCookieSnapshot.init(cookie:)), at: now)
    }

    /// Pure evaluator for `SessionCookieSnapshot` arrays.
    public nonisolated static func evaluateCookieSnapshots(
        _ cookies: [SessionCookieSnapshot],
        at now: Date = Date()
    ) -> MediaSessionHealth {
        let activeRelevant = cookies.filter { cookie in
            guard isYouTubeOrGoogleDomain(cookie.domain) else { return false }
            if let expiresDate = cookie.expiresDate, expiresDate <= now {
                return false
            }
            return true
        }

        let nonEmptyRelevantNames = Set(
            activeRelevant
                .filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map(\.name)
        )

        let nonEmptyYouTubeNames = Set(
            activeRelevant
                .filter {
                    isYouTubeDomain($0.domain)
                        && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                .map(\.name)
        )

        let hasCoreAuthCookie = !nonEmptyRelevantNames.isDisjoint(with: coreAuthCookieNames)
        let hasYouTubeLoginInfo = nonEmptyYouTubeNames.contains("LOGIN_INFO")
        let hasYouTubeSecureAuth = !nonEmptyYouTubeNames.isDisjoint(with: secureAuthCookieNames)

        let isSignedIn = hasCoreAuthCookie || hasYouTubeLoginInfo
        let hasPremiumSessionCookies =
            (hasYouTubeLoginInfo && hasCoreAuthCookie)
            || (hasYouTubeSecureAuth && nonEmptyYouTubeNames.contains("SID"))

        return MediaSessionHealth(
            isSignedIn: isSignedIn,
            hasPremiumSessionCookies: hasPremiumSessionCookies,
            cookieCount: activeRelevant.count,
            checkedAt: now
        )
    }

    public nonisolated static func isYouTubeDomain(_ domain: String) -> Bool {
        let normalized = domain.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized == "youtube.com" || normalized.hasSuffix(".youtube.com")
    }

    public nonisolated static func isGoogleDomain(_ domain: String) -> Bool {
        let normalized = domain.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized == "google.com" || normalized.hasSuffix(".google.com")
    }

    public nonisolated static func isYouTubeOrGoogleDomain(_ domain: String) -> Bool {
        isYouTubeDomain(domain) || isGoogleDomain(domain)
    }
}
