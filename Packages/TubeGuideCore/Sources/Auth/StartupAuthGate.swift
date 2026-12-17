import Foundation

/// Platform-agnostic startup authentication step shared by macOS and future tvOS clients
/// so launches immediately guide unauthenticated users through Google sign-in without env vars.
public enum StartupAuthStep: String, Sendable, Codable, Equatable {
    case checkingSession
    case googleMediaSignIn
    case googleOAuthConnect
    case ready
}

/// Snapshot of persisted authentication state evaluated on application launch.
public struct StartupAuthSnapshot: Sendable, Equatable {
    public var hasMediaSession: Bool
    public var hasPremiumMediaCookies: Bool
    public var hasOAuthTokens: Bool
    public var hasConfiguredOAuthClient: Bool
    public var didSkipOAuthForNow: Bool

    public init(
        hasMediaSession: Bool = false,
        hasPremiumMediaCookies: Bool = false,
        hasOAuthTokens: Bool = false,
        hasConfiguredOAuthClient: Bool = false,
        didSkipOAuthForNow: Bool = false
    ) {
        self.hasMediaSession = hasMediaSession
        self.hasPremiumMediaCookies = hasPremiumMediaCookies
        self.hasOAuthTokens = hasOAuthTokens
        self.hasConfiguredOAuthClient = hasConfiguredOAuthClient
        self.didSkipOAuthForNow = didSkipOAuthForNow
    }
}

/// Pure deterministic gate deciding whether to present the Google login onboarding flow on launch.
public enum StartupAuthGate: Sendable {
    public static let skippedOAuthSettingKey = "onboarding_skipped_oauth_for_now"

    /// Evaluates startup auth state:
    /// - If neither YouTube media cookies nor OAuth tokens exist, launch directly into Google Sign-In.
    /// - If media session exists (or user just signed in on Step 1) and OAuth is not connected and not skipped,
    ///   present the Google OAuth subscription-sync step (which allows 1-click sign-in, JSON/Client ID entry, or Skip).
    /// - If signed in (both planes, or media session + explicit skip, or OAuth tokens present on platforms without WebKit),
    ///   enter the main Live Guide immediately.
    public static func resolveStep(
        for snapshot: StartupAuthSnapshot,
        requiresMediaSession: Bool = true
    ) -> StartupAuthStep {
        if requiresMediaSession && !snapshot.hasMediaSession {
            return .googleMediaSignIn
        }
        if !snapshot.hasOAuthTokens && !snapshot.didSkipOAuthForNow {
            return .googleOAuthConnect
        }
        return .ready
    }

    /// Returns whether the user has already completed initial Google sign-in and can skip onboarding.
    public static func shouldPresentOnboarding(
        for snapshot: StartupAuthSnapshot,
        requiresMediaSession: Bool = true
    ) -> Bool {
        resolveStep(for: snapshot, requiresMediaSession: requiresMediaSession) != .ready
    }
}
