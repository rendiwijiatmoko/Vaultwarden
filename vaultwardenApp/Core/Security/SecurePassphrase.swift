import BitwardenSdk
import Foundation

/// Generates passphrases with the Bitwarden SDK: words are drawn from the EFF large
/// wordlist (7,776 words, about 12.9 bits each) using the SDK's cryptographic RNG.
/// Shared by the app and the AutoFill extension.
nonisolated enum SecurePassphrase {
    /// Limits enforced by the SDK's `PassphraseGeneratorRequest`.
    static let wordCountRange = 3...20
    static let defaultWordCount = 5
    static let bitsPerWord = log2(7_776.0)

    static func generate(
        wordCount: Int,
        separator: String = "-",
        capitalize: Bool = false,
        includeNumber: Bool = false
    ) throws -> String {
        let clamped = min(max(wordCount, wordCountRange.lowerBound), wordCountRange.upperBound)
        let request = PassphraseGeneratorRequest(
            numWords: UInt8(clamped),
            wordSeparator: separator.isEmpty ? "-" : separator,
            capitalize: capitalize,
            includeNumber: includeNumber
        )
        return try Client(tokenProvider: NoTokenProvider(), settings: nil)
            .generators()
            .passphrase(settings: request)
    }

    /// Entropy of the word choice only. Capitalization and the optional digit are
    /// ignored, so this is a conservative lower bound.
    static func entropyBits(wordCount: Int) -> Double {
        Double(wordCount) * bitsPerWord
    }
}

private nonisolated final class NoTokenProvider: ClientManagedTokens, @unchecked Sendable {
    func getAccessToken() async -> String? { nil }
}
