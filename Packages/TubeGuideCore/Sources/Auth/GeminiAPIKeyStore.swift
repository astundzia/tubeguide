import Foundation
import TubeGuideDomain

/// Local-only secure storage for the optional Google Gemini API key.
///
/// Backed by `AdaptiveCredentialStore` (macOS Keychain `ThisDeviceOnly` on Developer-signed builds,
/// or owner-only `0600` device-bound AES-256-GCM encrypted `auth-credentials.json` on ad-hoc builds).
/// Strictly excluded from `CurationSettings`, SQLite backups, iCloud Drive, and CloudKit.
public struct GeminiAPIKeyStore: GeminiAPIKeyStoring, Sendable {
    public static let storageKey = ConfigConstants.geminiAPIKeyCredentialKey
    public static let environmentKeyName = "TUBEGUIDE_GEMINI_API_KEY"

    private struct StoredGeminiAPIKey: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let apiKey: String
        let updatedAt: Int

        var description: String { "StoredGeminiAPIKey(<redacted>)" }
        var debugDescription: String { "StoredGeminiAPIKey(<redacted>)" }
    }

    private let credentialStore: any CredentialStoring
    private let environmentProvider: @Sendable () -> [String: String]
    private let clock: any ClockProviding

    public init(
        credentialStore: any CredentialStoring = AdaptiveCredentialStore(),
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        clock: any ClockProviding = SystemClock()
    ) {
        self.credentialStore = credentialStore
        self.environmentProvider = environmentProvider
        self.clock = clock
    }

    /// Validates a user-supplied Gemini API key (trims whitespace, blocks control/header-injection chars).
    public static func validatedAPIKey(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GeminiDecisionsError.invalidRequest("Gemini API key cannot be empty.")
        }
        guard trimmed.utf8.count >= 8 && trimmed.utf8.count <= 512 else {
            throw GeminiDecisionsError.invalidRequest("Gemini API key length looks invalid.")
        }
        for scalar in trimmed.unicodeScalars {
            // Disallow control chars, CR, LF, tabs, spaces, and non-ASCII characters in HTTP header value.
            if scalar.value < 0x21 || scalar.value > 0x7E {
                throw GeminiDecisionsError.invalidRequest("Gemini API key contains invalid whitespace or control characters.")
            }
        }
        return trimmed
    }

    public func loadAPIKey() throws -> String? {
        if let data = try credentialStore.loadData(forKey: Self.storageKey) {
            if let decoded = try? JSONDecoder().decode(StoredGeminiAPIKey.self, from: data),
               let valid = try? Self.validatedAPIKey(decoded.apiKey) {
                return valid
            }
            if let rawString = String(data: data, encoding: .utf8),
               let valid = try? Self.validatedAPIKey(rawString) {
                return valid
            }
        }
        if let envValue = environmentProvider()[Self.environmentKeyName],
           let valid = try? Self.validatedAPIKey(envValue) {
            return valid
        }
        return nil
    }

    public func saveAPIKey(_ apiKey: String) throws {
        let validated = try Self.validatedAPIKey(apiKey)
        let payload = StoredGeminiAPIKey(apiKey: validated, updatedAt: clock.nowUnix)
        let data = try JSONEncoder().encode(payload)
        try credentialStore.saveData(data, forKey: Self.storageKey)
    }

    public func deleteAPIKey() throws {
        try credentialStore.deleteData(forKey: Self.storageKey)
    }

    public func hasAPIKey() -> Bool {
        (try? loadAPIKey()) != nil
    }

    /// Returns a redacted display hint such as `"AIzaSy••••wX9z"` (never returns the full key).
    public func maskedAPIKeySummary() -> String? {
        guard let key = try? loadAPIKey() else { return nil }
        guard key.count >= 12 else {
            return "••••"
        }
        let prefix = key.prefix(6)
        let suffix = key.suffix(4)
        return "\(prefix)••••\(suffix)"
    }

    public func activeStorageSourceLabel() -> String {
        if let data = try? credentialStore.loadData(forKey: Self.storageKey) {
            let hasValidStoredKey: Bool = {
                if let decoded = try? JSONDecoder().decode(StoredGeminiAPIKey.self, from: data),
                   (try? Self.validatedAPIKey(decoded.apiKey)) != nil {
                    return true
                }
                if let rawString = String(data: data, encoding: .utf8),
                   (try? Self.validatedAPIKey(rawString)) != nil {
                    return true
                }
                return false
            }()
            if hasValidStoredKey {
                if let adaptive = credentialStore as? AdaptiveCredentialStore {
                    switch adaptive.activeBackend {
                    case .keychain:
                        return "Keychain (This Mac Only)"
                    case .localProtectedFile:
                        return "Local Encrypted File (0600)"
                    }
                }
                return "Local Secure Store"
            }
        }
        if let envValue = environmentProvider()[Self.environmentKeyName],
           (try? Self.validatedAPIKey(envValue)) != nil {
            return "Environment (\(Self.environmentKeyName))"
        }
        return "Not Configured"
    }
}
