import Foundation

/// Configuration for Google OAuth 2.0 Desktop App PKCE authentication.
public struct OAuthClientConfiguration: Sendable, Codable, Equatable {
    public static let defaultAuthorizationEndpoint = URL(
        string: "https://accounts.google.com/o/oauth2/v2/auth"
    )!

    public static let defaultTokenEndpoint = URL(
        string: "https://oauth2.googleapis.com/token"
    )!

    public static let defaultScopes: [String] = [
        "https://www.googleapis.com/auth/youtube.readonly"
    ]

    public var clientId: String
    public var clientSecret: String?
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL
    public var scopes: [String]

    public init(
        clientId: String,
        clientSecret: String? = nil,
        authorizationEndpoint: URL = OAuthClientConfiguration.defaultAuthorizationEndpoint,
        tokenEndpoint: URL = OAuthClientConfiguration.defaultTokenEndpoint,
        scopes: [String] = OAuthClientConfiguration.defaultScopes
    ) {
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.scopes = scopes
    }

    /// Builds the Google OAuth 2.0 authorization URL with PKCE (`S256`), offline refresh access, and consent prompt.
    public func buildAuthorizationURL(
        redirectURI: String,
        codeChallenge: String,
        state: String
    ) -> URL {
        guard var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            return authorizationEndpoint
        }

        var queryItems = components.queryItems ?? []
        queryItems.append(contentsOf: [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent")
        ])
        components.queryItems = queryItems

        return components.url ?? authorizationEndpoint
    }

    /// Convenience overload accepting a generated `PKCEParameters` bundle.
    public func buildAuthorizationURL(
        redirectURI: String,
        pkce: PKCEParameters
    ) -> URL {
        buildAuthorizationURL(
            redirectURI: redirectURI,
            codeChallenge: pkce.codeChallenge,
            state: pkce.state
        )
    }
}
