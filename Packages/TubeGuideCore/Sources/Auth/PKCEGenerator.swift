import CryptoKit
import Foundation
import Security

/// Generated OAuth 2.0 PKCE (`S256`) parameters and CSRF `state` token.
public struct PKCEParameters: Sendable, Equatable, Hashable {
    public let codeVerifier: String
    public let codeChallenge: String
    public let codeChallengeMethod: String
    public let state: String

    public init(
        codeVerifier: String,
        codeChallenge: String,
        codeChallengeMethod: String = "S256",
        state: String
    ) {
        self.codeVerifier = codeVerifier
        self.codeChallenge = codeChallenge
        self.codeChallengeMethod = codeChallengeMethod
        self.state = state
    }
}

/// Cryptographic PKCE (`S256`, RFC 7636) verifier/challenge and CSRF state generator.
public enum PKCEGenerator {
    /// Generates a fresh PKCE pair (`64`-character URL-safe verifier + `S256` challenge) and random CSRF state.
    public static func generate() -> PKCEParameters {
        let verifier = generateCodeVerifier(length: 64)
        let challenge = codeChallenge(for: verifier)
        let state = generateState()
        return PKCEParameters(
            codeVerifier: verifier,
            codeChallenge: challenge,
            codeChallengeMethod: "S256",
            state: state
        )
    }

    /// Generates a cryptographically random URL-safe `code_verifier` (default 64 chars, RFC 7636 allows 43...128).
    public static func generateCodeVerifier(length: Int = 64) -> String {
        let clampedLength = min(128, max(43, length))
        // Each 3 bytes produces 4 base64url characters with zero modulo bias.
        let byteCount = ((clampedLength * 3) + 3) / 4
        let encoded = base64URLEncode(randomBytes(count: byteCount))
        return String(encoded.prefix(clampedLength))
    }

    /// Deterministically computes the RFC 7636 `S256` code challenge: `base64url(SHA256(ASCII(verifier)))`.
    public static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    /// Generates a cryptographically random URL-safe CSRF `state` token.
    public static func generateState(byteCount: Int = 32) -> String {
        let safeCount = max(16, byteCount)
        return base64URLEncode(randomBytes(count: safeCount))
    }

    /// Encodes raw bytes using RFC 4648 base64url without trailing `=` padding.
    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255, using: &generator)
            }
        }
        return Data(bytes)
    }
}
