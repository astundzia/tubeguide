import Foundation
import Testing
import TubeGuideAuth
import TubeGuideDomain
import TubeGuideTestSupport

@Suite("OAuthClientConfigurationStore & StartupAuthGate")
struct OAuthClientConfigurationStoreTests {
    @Test("Resolves configuration with Keychain > Info.plist > Environment > Unconfigured precedence")
    func configurationResolutionPrecedence() throws {
        let credStore = InMemoryCredentialStore()
        let configStore = OAuthClientConfigurationStore(credentialStore: credStore)

        let unconfigured = configStore.resolveConfiguration(infoDictionary: [:], environment: [:])
        #expect(unconfigured.source == .unconfigured)
        #expect(unconfigured.configuration.clientId.isEmpty)

        let fromEnv = configStore.resolveConfiguration(
            infoDictionary: [:],
            environment: [OAuthClientConfigurationStore.environmentClientIDKey: "env-client.apps.googleusercontent.com"]
        )
        #expect(fromEnv.source == .environment)
        #expect(fromEnv.configuration.clientId == "env-client.apps.googleusercontent.com")

        let fromPlist = configStore.resolveConfiguration(
            infoDictionary: [
                OAuthClientConfigurationStore.infoPlistClientIDKey: "plist-client.apps.googleusercontent.com",
                OAuthClientConfigurationStore.infoPlistClientSecretKey: "plist-secret"
            ],
            environment: [OAuthClientConfigurationStore.environmentClientIDKey: "env-client.apps.googleusercontent.com"]
        )
        #expect(fromPlist.source == .infoPlist)
        #expect(fromPlist.configuration.clientId == "plist-client.apps.googleusercontent.com")
        #expect(fromPlist.configuration.clientSecret == "plist-secret")

        try configStore.saveConfiguration(
            OAuthClientConfiguration(clientId: "  saved-client.apps.googleusercontent.com  ", clientSecret: " saved-sec ")
        )
        let fromKeychain = configStore.resolveConfiguration(
            infoDictionary: [OAuthClientConfigurationStore.infoPlistClientIDKey: "plist-client.apps.googleusercontent.com"],
            environment: [OAuthClientConfigurationStore.environmentClientIDKey: "env-client.apps.googleusercontent.com"]
        )
        #expect(fromKeychain.source == .keychain)
        #expect(fromKeychain.configuration.clientId == "saved-client.apps.googleusercontent.com")
        #expect(fromKeychain.configuration.clientSecret == "saved-sec")

        try configStore.clearSavedConfiguration()
        let reverted = configStore.resolveConfiguration(infoDictionary: [:], environment: [:])
        #expect(reverted.source == .unconfigured)
    }

    @Test("Parses Google Cloud Console installed, web, and flat OAuth client JSON files")
    func parsesGoogleClientSecretJSONFormats() throws {
        let installedJSON = Data("""
        {
          "installed": {
            "client_id": "123456-desktop.apps.googleusercontent.com",
            "project_id": "tubeguide-personal",
            "auth_uri": "https://accounts.google.com/o/oauth2/auth",
            "token_uri": "https://oauth2.googleapis.com/token",
            "client_secret": "GOCSPX-secret123"
          }
        }
        """.utf8)
        let installed = try OAuthClientConfigurationStore.parseGoogleClientJSON(installedJSON)
        #expect(installed.clientId == "123456-desktop.apps.googleusercontent.com")
        #expect(installed.clientSecret == "GOCSPX-secret123")
        #expect(installed.authorizationEndpoint.absoluteString == "https://accounts.google.com/o/oauth2/auth")
        #expect(installed.tokenEndpoint.absoluteString == "https://oauth2.googleapis.com/token")

        let flatJSON = Data("""
        { "client_id": "999-tv.apps.googleusercontent.com" }
        """.utf8)
        let flat = try OAuthClientConfigurationStore.parseGoogleClientJSON(flatJSON)
        #expect(flat.clientId == "999-tv.apps.googleusercontent.com")
        #expect(flat.clientSecret == nil)

        let emptyJSON = Data("""
        { "installed": { "client_id": "   " } }
        """.utf8)
        #expect(throws: DomainError.self) {
            _ = try OAuthClientConfigurationStore.parseGoogleClientJSON(emptyJSON)
        }
    }

    @Test("Imports Google client JSON file from disk and activates inside MacAuthService")
    func importsGoogleClientJSONFromDisk() async throws {
        let credStore = InMemoryCredentialStore()
        let configStore = OAuthClientConfigurationStore(credentialStore: credStore)
        let auth = MacAuthService(
            configuration: OAuthClientConfiguration(clientId: ""),
            credentialStore: credStore
        )

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("client_secret_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let payload = """
        {
          "installed": {
            "client_id": "imported-desktop-id.apps.googleusercontent.com",
            "client_secret": "GOCSPX-imported"
          }
        }
        """
        try Data(payload.utf8).write(to: tempURL)

        let imported = try configStore.importGoogleClientJSON(from: tempURL)
        try await auth.saveAndApplyConfiguration(imported, configurationStore: configStore)

        let active = await auth.currentConfiguration()
        #expect(active.clientId == "imported-desktop-id.apps.googleusercontent.com")
        #expect(active.clientSecret == "GOCSPX-imported")
        #expect(await auth.hasConfiguredClientID() == true)
    }

    @Test("StartupAuthGate launches Google login on fresh start for macOS and tvOS modes")
    func startupAuthGateTransitions() {
        // Fresh macOS start: no cookies, no tokens -> Step 1 Media Sign-In immediately (no env var needed)
        let freshMac = StartupAuthSnapshot()
        #expect(StartupAuthGate.resolveStep(for: freshMac, requiresMediaSession: true) == .googleMediaSignIn)
        #expect(StartupAuthGate.shouldPresentOnboarding(for: freshMac, requiresMediaSession: true) == true)

        // Fresh tvOS start (no WebKit media session): goes directly to OAuth/Device-Code connect
        #expect(StartupAuthGate.resolveStep(for: freshMac, requiresMediaSession: false) == .googleOAuthConnect)

        // After Step 1 Google Media Sign-In succeeds, advances to Step 2 OAuth Connect
        let afterMedia = StartupAuthSnapshot(hasMediaSession: true, hasPremiumMediaCookies: true)
        #expect(StartupAuthGate.resolveStep(for: afterMedia, requiresMediaSession: true) == .googleOAuthConnect)

        // If user skips OAuth for now (media session active), enters Live Guide immediately
        let skippedOAuth = StartupAuthSnapshot(hasMediaSession: true, didSkipOAuthForNow: true)
        #expect(StartupAuthGate.resolveStep(for: skippedOAuth, requiresMediaSession: true) == .ready)
        #expect(StartupAuthGate.shouldPresentOnboarding(for: skippedOAuth, requiresMediaSession: true) == false)

        // When both Media Session and OAuth tokens exist, enters Live Guide immediately
        let fullySignedIn = StartupAuthSnapshot(hasMediaSession: true, hasPremiumMediaCookies: true, hasOAuthTokens: true)
        #expect(StartupAuthGate.resolveStep(for: fullySignedIn, requiresMediaSession: true) == .ready)
    }

    @Test("parseGoogleClientJSON accepts allowlisted Google HTTPS OAuth endpoints and rejects malicious schemes or hosts")
    func validatesOAuthEndpointsInGoogleClientJSON() throws {
        // Valid alternative Google token host (www.googleapis.com) must be accepted.
        let validLegacyJSON = Data("""
        {
          "installed": {
            "client_id": "legacy-client.apps.googleusercontent.com",
            "auth_uri": "https://accounts.google.com/o/oauth2/v2/auth",
            "token_uri": "https://www.googleapis.com/oauth2/v4/token"
          }
        }
        """.utf8)
        let parsedValid = try OAuthClientConfigurationStore.parseGoogleClientJSON(validLegacyJSON)
        #expect(parsedValid.authorizationEndpoint.host == "accounts.google.com")
        #expect(parsedValid.tokenEndpoint.host == "www.googleapis.com")

        let invalidAuthURIs = [
            "http://accounts.google.com/o/oauth2/auth",
            "file:///System/Applications/Calculator.app",
            "javascript:alert(1)",
            "smb://attacker.example/share",
            "https://evil.example/o/oauth2/auth",
            "https://accounts.google.com.evil.example/o/oauth2/auth",
            "https://attacker@accounts.google.com/o/oauth2/auth",
            "https://accounts.google.com:8443/o/oauth2/auth",
            "https://oauth2.googleapis.com/o/oauth2/auth",
            ""
        ]
        for badAuth in invalidAuthURIs {
            let json = Data("""
            {
              "installed": {
                "client_id": "valid-client.apps.googleusercontent.com",
                "auth_uri": "\(badAuth)",
                "token_uri": "https://oauth2.googleapis.com/token"
              }
            }
            """.utf8)
            #expect(throws: DomainError.self, "Expected auth_uri '\(badAuth)' to be rejected") {
                _ = try OAuthClientConfigurationStore.parseGoogleClientJSON(json)
            }
        }

        let invalidTokenURIs = [
            "http://oauth2.googleapis.com/token",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "https://evil.example/token",
            "https://oauth2.googleapis.com.evil.example/token",
            "https://user:pass@oauth2.googleapis.com/token",
            "https://accounts.google.com/token",
            ""
        ]
        for badToken in invalidTokenURIs {
            let json = Data("""
            {
              "installed": {
                "client_id": "valid-client.apps.googleusercontent.com",
                "auth_uri": "https://accounts.google.com/o/oauth2/auth",
                "token_uri": "\(badToken)"
              }
            }
            """.utf8)
            #expect(throws: DomainError.self, "Expected token_uri '\(badToken)' to be rejected") {
                _ = try OAuthClientConfigurationStore.parseGoogleClientJSON(json)
            }
        }
    }

    @Test("saveConfiguration, loadSavedConfiguration, and MacAuthService reject untrusted or non-HTTPS OAuth endpoints")
    func rejectsUntrustedCustomAndTamperedSavedConfigurations() async throws {
        let credStore = InMemoryCredentialStore()
        let configStore = OAuthClientConfigurationStore(credentialStore: credStore)

        let badAuthConfig = OAuthClientConfiguration(
            clientId: "client-id",
            authorizationEndpoint: URL(string: "file:///Applications/Utilities/Terminal.app")!
        )
        #expect(throws: DomainError.self) {
            try configStore.saveConfiguration(badAuthConfig)
        }

        let badTokenConfig = OAuthClientConfiguration(
            clientId: "client-id",
            tokenEndpoint: URL(string: "https://attacker.example/steal-token")!
        )
        #expect(throws: DomainError.self) {
            try configStore.saveConfiguration(badTokenConfig)
        }

        // Tampered persisted config with evil token_uri must be rejected on load and skipped by resolveConfiguration.
        let tamperedData = try JSONEncoder().encode(badTokenConfig)
        try credStore.saveData(tamperedData, forKey: OAuthClientConfigurationStore.storageKey)
        #expect(throws: DomainError.self) {
            _ = try configStore.loadSavedConfiguration()
        }
        let resolved = configStore.resolveConfiguration(infoDictionary: [:], environment: [:])
        #expect(resolved.source == .unconfigured)

        // MacAuthService.authenticateWithLoopback must reject file:// auth_uri before invoking opener.
        let authServiceWithBadAuth = MacAuthService(
            configuration: badAuthConfig,
            credentialStore: InMemoryCredentialStore()
        )
        await #expect(throws: DomainError.self) {
            _ = try await authServiceWithBadAuth.authenticateWithLoopback(timeoutSec: 1) { _ in
                Issue.record("openAuthorizationURL must not be invoked for invalid auth_uri")
            }
        }

        // MacAuthService.exchangeAuthorizationCode must reject cleartext http:// token_uri.
        let cleartextTokenConfig = OAuthClientConfiguration(
            clientId: "client-id",
            tokenEndpoint: URL(string: "http://oauth2.googleapis.com/token")!
        )
        let authServiceWithHTTP = MacAuthService(
            configuration: cleartextTokenConfig,
            credentialStore: InMemoryCredentialStore()
        )
        await #expect(throws: DomainError.self) {
            _ = try await authServiceWithHTTP.exchangeAuthorizationCode(
                code: "code-123",
                codeVerifier: "verifier-123",
                redirectURI: "http://127.0.0.1:44444/oauth2callback"
            )
        }
    }

    @Test("Rejects query/fragment injection, path traversal, and non-OAuth paths on Google OAuth endpoints")
    func rejectsQueryFragmentAndArbitraryPathsOnOAuthEndpoints() {
        let badAuthURLs = [
            "https://accounts.google.com/o/oauth2/v2/auth?hd=evil.example",
            "https://accounts.google.com/o/oauth2/v2/auth#frag",
            "https://accounts.google.com/o/oauth2/../ServiceLogin",
            "https://accounts.google.com/arbitrary/path"
        ]
        for raw in badAuthURLs {
            #expect(throws: DomainError.self) {
                _ = try OAuthClientConfigurationStore.validateAuthorizationEndpoint(URL(string: raw)!)
            }
        }

        let badTokenURLs = [
            "https://oauth2.googleapis.com/token?foo=bar",
            "https://oauth2.googleapis.com/token#frag",
            "https://www.googleapis.com/youtube/v3/channels",
            "https://www.googleapis.com/oauth2/v4/../token"
        ]
        for raw in badTokenURLs {
            #expect(throws: DomainError.self) {
                _ = try OAuthClientConfigurationStore.validateTokenEndpoint(URL(string: raw)!)
            }
        }

        let badDeviceURLs = [
            "https://oauth2.googleapis.com/device/code?x=1",
            "https://www.googleapis.com/arbitrary"
        ]
        for raw in badDeviceURLs {
            #expect(throws: DomainError.self) {
                _ = try TVDeviceAuthService.validateDeviceEndpoint(URL(string: raw)!)
            }
        }
    }
}
