import Foundation
import TubeGuideDomain

/// Where the active Google OAuth Desktop App client configuration was resolved from.
public enum OAuthClientConfigSource: String, Sendable, Equatable {
    case keychain
    case infoPlist
    case environment
    case unconfigured
}

/// Persists and resolves Google OAuth 2.0 client credentials without requiring environment variables.
/// Shared by macOS and future tvOS targets so both can drive an interactive startup Google login flow.
public struct OAuthClientConfigurationStore: Sendable {
    public static let storageKey = "google_oauth_client_config"
    public static let maxImportFileBytes: Int = 1_048_576 // 1 MiB
    public static let infoPlistClientIDKey = "TubeGuideOAuthClientID"
    public static let infoPlistClientSecretKey = "TubeGuideOAuthClientSecret"
    public static let environmentClientIDKey = "TUBEGUIDE_OAUTH_CLIENT_ID"
    public static let environmentClientSecretKey = "TUBEGUIDE_OAUTH_CLIENT_SECRET"

    public static let allowedAuthorizationHosts: Set<String> = [
        "accounts.google.com"
    ]

    public static let allowedAuthorizationPaths: Set<String> = [
        "/o/oauth2/v2/auth",
        "/o/oauth2/auth"
    ]

    public static let allowedTokenHosts: Set<String> = [
        "oauth2.googleapis.com",
        "www.googleapis.com"
    ]

    public static let allowedTokenPaths: Set<String> = [
        "/token",
        "/oauth2/v4/token"
    ]

    public static let allowedDeviceCodePaths: Set<String> = [
        "/device/code"
    ]

    private let credentialStore: any CredentialStoring

    public init(credentialStore: any CredentialStoring = KeychainCredentialStore()) {
        self.credentialStore = credentialStore
    }

    // MARK: - Endpoint Validation

    /// Validates an OAuth authorization endpoint URL (`auth_uri`) against HTTPS, the strict Google
    /// OAuth host allowlist, exact path allowlist, and zero query/fragment injection.
    @discardableResult
    public static func validateAuthorizationEndpoint(_ url: URL) throws -> URL {
        try validateOAuthEndpoint(
            url,
            allowedHosts: allowedAuthorizationHosts,
            allowedPaths: allowedAuthorizationPaths,
            label: "OAuth authorization endpoint (auth_uri)"
        )
    }

    /// Validates an OAuth token endpoint URL (`token_uri`) against HTTPS, the strict Google OAuth
    /// host allowlist, exact path allowlist, and zero query/fragment injection.
    @discardableResult
    public static func validateTokenEndpoint(_ url: URL) throws -> URL {
        try validateOAuthEndpoint(
            url,
            allowedHosts: allowedTokenHosts,
            allowedPaths: allowedTokenPaths,
            label: "OAuth token endpoint (token_uri)"
        )
    }

    /// Validates an OAuth device-code endpoint URL against HTTPS, Google OAuth hosts, exact path
    /// allowlist (`/device/code`), and zero query/fragment injection.
    @discardableResult
    public static func validateDeviceCodeEndpoint(_ url: URL) throws -> URL {
        try validateOAuthEndpoint(
            url,
            allowedHosts: allowedTokenHosts,
            allowedPaths: allowedDeviceCodePaths,
            label: "OAuth device-code endpoint"
        )
    }

    /// Validates both `authorizationEndpoint` and `tokenEndpoint` on a configuration.
    public static func validateEndpoints(of configuration: OAuthClientConfiguration) throws {
        try validateAuthorizationEndpoint(configuration.authorizationEndpoint)
        try validateTokenEndpoint(configuration.tokenEndpoint)
    }

    private static func validateOAuthEndpoint(
        _ url: URL,
        allowedHosts: Set<String>,
        allowedPaths: Set<String>,
        label: String
    ) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw DomainError.invalidInput("\(label) is not a valid URL.")
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "https" else {
            throw DomainError.invalidInput("\(label) must use the https:// scheme.")
        }
        guard components.user == nil, components.password == nil else {
            throw DomainError.invalidInput("\(label) must not contain embedded user credentials.")
        }
        if let port = components.port, port != 443 {
            throw DomainError.invalidInput("\(label) must not specify a non-standard HTTPS port.")
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw DomainError.invalidInput("\(label) must specify a valid host.")
        }
        guard allowedHosts.contains(host) else {
            throw DomainError.invalidInput(
                "\(label) host '\(host)' is not an allowed Google OAuth host."
            )
        }
        guard components.query == nil, components.percentEncodedQuery == nil else {
            throw DomainError.invalidInput("\(label) must not contain query parameters.")
        }
        guard components.fragment == nil, components.percentEncodedFragment == nil else {
            throw DomainError.invalidInput("\(label) must not contain a URL fragment.")
        }
        let rawPath = components.percentEncodedPath
        guard !rawPath.isEmpty,
              rawPath.hasPrefix("/"),
              !rawPath.split(separator: "/").contains(".."),
              allowedPaths.contains(rawPath) else {
            throw DomainError.invalidInput(
                "\(label) path '\(rawPath)' is not an allowed Google OAuth endpoint path."
            )
        }
        return url
    }

    private static func parseAndValidateEndpoint(
        rawURI: String?,
        defaultURL: URL,
        allowedHosts: Set<String>,
        allowedPaths: Set<String>,
        label: String
    ) throws -> URL {
        guard let rawURI else {
            return try validateOAuthEndpoint(
                defaultURL,
                allowedHosts: allowedHosts,
                allowedPaths: allowedPaths,
                label: label
            )
        }
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let parsed = URL(string: trimmed) else {
            throw DomainError.invalidInput("\(label) is malformed or empty.")
        }
        return try validateOAuthEndpoint(
            parsed,
            allowedHosts: allowedHosts,
            allowedPaths: allowedPaths,
            label: label
        )
    }

    // MARK: - Persistence

    /// Loads a user-saved `OAuthClientConfiguration` from Keychain / `CredentialStoring`.
    public func loadSavedConfiguration() throws -> OAuthClientConfiguration? {
        guard let data = try credentialStore.loadData(forKey: Self.storageKey) else {
            return nil
        }
        do {
            let decoded = try JSONDecoder().decode(OAuthClientConfiguration.self, from: data)
            let trimmedId = decoded.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedId.isEmpty else { return nil }
            var normalized = decoded
            normalized.clientId = trimmedId
            if let secret = normalized.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines) {
                normalized.clientSecret = secret.isEmpty ? nil : secret
            }
            try Self.validateEndpoints(of: normalized)
            return normalized
        } catch let domainError as DomainError {
            throw domainError
        } catch {
            throw DomainError.decodingError(
                "Failed to decode saved OAuth client configuration: \(error.localizedDescription)"
            )
        }
    }

    /// Saves a validated `OAuthClientConfiguration` to Keychain / `CredentialStoring`.
    public func saveConfiguration(_ configuration: OAuthClientConfiguration) throws {
        let trimmedId = configuration.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else {
            throw DomainError.invalidInput("Google OAuth Client ID must not be empty.")
        }

        var normalized = configuration
        normalized.clientId = trimmedId
        if let secret = normalized.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines) {
            normalized.clientSecret = secret.isEmpty ? nil : secret
        }
        try Self.validateEndpoints(of: normalized)

        let data: Data
        do {
            data = try JSONEncoder().encode(normalized)
        } catch {
            throw DomainError.decodingError(
                "Failed to encode OAuth client configuration: \(error.localizedDescription)"
            )
        }
        try credentialStore.saveData(data, forKey: Self.storageKey)
    }

    /// Deletes any saved OAuth client configuration from Keychain / `CredentialStoring`.
    public func clearSavedConfiguration() throws {
        try credentialStore.deleteData(forKey: Self.storageKey)
    }

    // MARK: - Resolution Precedence

    /// Resolves OAuth client configuration in priority order:
    /// 1. User-saved Keychain configuration (imported JSON or entered in-app)
    /// 2. Bundled `Info.plist` (`TubeGuideOAuthClientID`)
    /// 3. Optional `TUBEGUIDE_OAUTH_CLIENT_ID` environment variable fallback
    public func resolveConfiguration(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (configuration: OAuthClientConfiguration, source: OAuthClientConfigSource) {
        if let saved = try? loadSavedConfiguration(), !saved.clientId.isEmpty {
            return (saved, .keychain)
        }

        if let plistId = (infoDictionary?[Self.infoPlistClientIDKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !plistId.isEmpty
        {
            let plistSecret = (infoDictionary?[Self.infoPlistClientSecretKey] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let config = OAuthClientConfiguration(
                clientId: plistId,
                clientSecret: (plistSecret?.isEmpty == false) ? plistSecret : nil
            )
            return (config, .infoPlist)
        }

        if let envId = environment[Self.environmentClientIDKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envId.isEmpty
        {
            let envSecret = environment[Self.environmentClientSecretKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let config = OAuthClientConfiguration(
                clientId: envId,
                clientSecret: (envSecret?.isEmpty == false) ? envSecret : nil
            )
            return (config, .environment)
        }

        return (OAuthClientConfiguration(clientId: ""), .unconfigured)
    }

    // MARK: - Google Cloud Console JSON Parser (`client_secret_*.json`)

    private struct GoogleCredentialsEnvelope: Decodable {
        struct ClientBlock: Decodable {
            let clientId: String
            let clientSecret: String?
            let authUri: String?
            let tokenUri: String?

            enum CodingKeys: String, CodingKey {
                case clientId = "client_id"
                case clientSecret = "client_secret"
                case authUri = "auth_uri"
                case tokenUri = "token_uri"
            }
        }

        let installed: ClientBlock?
        let web: ClientBlock?
        let clientId: String?
        let clientSecret: String?
        let authUri: String?
        let tokenUri: String?

        enum CodingKeys: String, CodingKey {
            case installed
            case web
            case clientId = "client_id"
            case clientSecret = "client_secret"
            case authUri = "auth_uri"
            case tokenUri = "token_uri"
        }
    }

    /// Parses a Google Cloud Console OAuth credentials file (`client_secret_*.json`),
    /// supporting `"installed"` (Desktop / TV), `"web"`, or flat `{ "client_id": ... }` JSON.
    public static func parseGoogleClientJSON(_ data: Data) throws -> OAuthClientConfiguration {
        let envelope: GoogleCredentialsEnvelope
        do {
            envelope = try JSONDecoder().decode(GoogleCredentialsEnvelope.self, from: data)
        } catch {
            throw DomainError.decodingError(
                "Invalid Google OAuth credentials JSON: \(error.localizedDescription)"
            )
        }

        let block: GoogleCredentialsEnvelope.ClientBlock? = envelope.installed ?? envelope.web
        let rawClientId = block?.clientId ?? envelope.clientId ?? ""
        let trimmedClientId = rawClientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientId.isEmpty else {
            throw DomainError.invalidInput(
                "The selected JSON file does not contain a non-empty \"client_id\"."
            )
        }

        let rawSecret = block?.clientSecret ?? envelope.clientSecret
        let trimmedSecret = rawSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
        let authURL = try parseAndValidateEndpoint(
            rawURI: block?.authUri ?? envelope.authUri,
            defaultURL: OAuthClientConfiguration.defaultAuthorizationEndpoint,
            allowedHosts: allowedAuthorizationHosts,
            allowedPaths: allowedAuthorizationPaths,
            label: "OAuth authorization endpoint (auth_uri)"
        )
        let tokenURL = try parseAndValidateEndpoint(
            rawURI: block?.tokenUri ?? envelope.tokenUri,
            defaultURL: OAuthClientConfiguration.defaultTokenEndpoint,
            allowedHosts: allowedTokenHosts,
            allowedPaths: allowedTokenPaths,
            label: "OAuth token endpoint (token_uri)"
        )

        return OAuthClientConfiguration(
            clientId: trimmedClientId,
            clientSecret: (trimmedSecret?.isEmpty == false) ? trimmedSecret : nil,
            authorizationEndpoint: authURL,
            tokenEndpoint: tokenURL
        )
    }

    /// Reads, parses, and persists a Google Cloud Console `client_secret_*.json` file from disk.
    @discardableResult
    public func importGoogleClientJSON(from url: URL) throws -> OAuthClientConfiguration {
        let data: Data
        do {
            let resourceValues = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if resourceValues.isRegularFile == false {
                throw DomainError.invalidInput("OAuth JSON path must be a regular file.")
            }
            if let fileSize = resourceValues.fileSize, fileSize > Self.maxImportFileBytes {
                throw DomainError.invalidInput(
                    "OAuth JSON file exceeds the \(Self.maxImportFileBytes) byte limit."
                )
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let boundedData = try handle.read(upToCount: Self.maxImportFileBytes + 1) ?? Data()
            if boundedData.count > Self.maxImportFileBytes {
                throw DomainError.invalidInput(
                    "OAuth JSON file exceeds the \(Self.maxImportFileBytes) byte limit."
                )
            }
            data = boundedData
        } catch let domainError as DomainError {
            throw domainError
        } catch {
            throw DomainError.invalidInput(
                "Unable to read OAuth JSON file: \(error.localizedDescription)"
            )
        }
        let config = try Self.parseGoogleClientJSON(data)
        try saveConfiguration(config)
        return config
    }
}

/// Blocks all HTTP redirects (including 307/308) on OAuth token and device-code POST requests
/// so form-body secrets (`client_secret`, `code`, `code_verifier`, `refresh_token`, `device_code`)
/// can never be automatically re-POSTed to a redirect target.
internal final class OAuthNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    internal static let shared = OAuthNoRedirectDelegate()

    internal func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
