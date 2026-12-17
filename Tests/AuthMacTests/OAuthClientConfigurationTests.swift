import Foundation
import Testing
import TubeGuideAuth

@Suite("OAuthClientConfiguration")
struct OAuthClientConfigurationTests {
    @Test("Uses Google Desktop App OAuth defaults")
    func defaultConfigurationValues() {
        let config = OAuthClientConfiguration(clientId: "test-client-id.apps.googleusercontent.com")

        #expect(config.clientId == "test-client-id.apps.googleusercontent.com")
        #expect(config.clientSecret == nil)
        #expect(config.authorizationEndpoint.absoluteString == "https://accounts.google.com/o/oauth2/v2/auth")
        #expect(config.tokenEndpoint.absoluteString == "https://oauth2.googleapis.com/token")
        #expect(config.scopes == ["https://www.googleapis.com/auth/youtube.readonly"])
    }

    @Test("Builds Google authorization URL with PKCE S256, offline access, consent prompt, and loopback redirect")
    func authorizationURLQueryParameters() throws {
        let config = OAuthClientConfiguration(clientId: "desktop-client-123.apps.googleusercontent.com")
        let redirectURI = "http://127.0.0.1:54321/oauth2callback"
        let challenge = PKCEGenerator.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        let state = "csrf-state-token-xyz"

        let url = config.buildAuthorizationURL(
            redirectURI: redirectURI,
            codeChallenge: challenge,
            state: state
        )

        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "accounts.google.com")
        #expect(components.path == "/o/oauth2/v2/auth")

        let queryItems = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )

        #expect(queryItems["client_id"] == "desktop-client-123.apps.googleusercontent.com")
        #expect(queryItems["redirect_uri"] == redirectURI)
        #expect(queryItems["response_type"] == "code")
        #expect(queryItems["scope"] == "https://www.googleapis.com/auth/youtube.readonly")
        #expect(queryItems["code_challenge"] == challenge)
        #expect(queryItems["code_challenge_method"] == "S256")
        #expect(queryItems["state"] == state)
        #expect(queryItems["access_type"] == "offline")
        #expect(queryItems["prompt"] == "consent")
    }

    @Test("Supports Codable round-trip and KeychainCredentialStore default service")
    func codableRoundTripAndKeychainConfig() throws {
        let original = OAuthClientConfiguration(
            clientId: "client-abc",
            clientSecret: "optional-secret",
            scopes: [
                "https://www.googleapis.com/auth/youtube.readonly",
                "openid",
                "email"
            ]
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(OAuthClientConfiguration.self, from: data)
        #expect(decoded == original)

        let defaultStore = KeychainCredentialStore()
        #expect(defaultStore.service == "com.astundzia.tubeguide.auth")
        let customStore = KeychainCredentialStore(service: "com.example.custom")
        #expect(customStore.service == "com.example.custom")
    }
}
