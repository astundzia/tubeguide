import Foundation
import Testing
import TubeGuideAuth

@Suite("PKCEGenerator")
struct PKCEGeneratorTests {
    @Test("Matches RFC 7636 Appendix B S256 test vector")
    func rfc7636S256TestVector() {
        // RFC 7636 Appendix B:
        // code_verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        // S256 code_challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let expectedChallenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

        let challenge = PKCEGenerator.codeChallenge(for: verifier)
        #expect(challenge == expectedChallenge)
    }

    @Test("Generates 64-char URL-safe verifier, matching S256 challenge, and random state")
    func generatedParametersFormatAndUniqueness() {
        let allowedCharacters = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        )

        let first = PKCEGenerator.generate()
        let second = PKCEGenerator.generate()

        #expect(first.codeVerifier.count == 64)
        #expect(first.codeChallengeMethod == "S256")
        #expect(first.codeChallenge == PKCEGenerator.codeChallenge(for: first.codeVerifier))
        #expect(first.codeChallenge.count == 43)
        #expect(first.state.count >= 32)

        #expect(first.codeVerifier.unicodeScalars.allSatisfy { allowedCharacters.contains($0) })
        #expect(first.codeChallenge.unicodeScalars.allSatisfy { allowedCharacters.contains($0) })
        #expect(first.state.unicodeScalars.allSatisfy { allowedCharacters.contains($0) })

        #expect(!first.codeVerifier.contains("="))
        #expect(!first.codeChallenge.contains("="))
        #expect(!first.state.contains("="))

        #expect(first.codeVerifier != second.codeVerifier)
        #expect(first.codeChallenge != second.codeChallenge)
        #expect(first.state != second.state)
    }
}
