import XCTest
@testable import vaultwardenApp

final class SecurePassphraseTests: XCTestCase {
    func testGeneratesRequestedNumberOfWords() throws {
        let phrase = try SecurePassphrase.generate(wordCount: 6, separator: "-")
        XCTAssertEqual(phrase.split(separator: "-").count, 6)
    }

    func testClampsWordCountToSDKLimits() throws {
        XCTAssertEqual(try SecurePassphrase.generate(wordCount: 1).split(separator: "-").count, 3)
        XCTAssertEqual(try SecurePassphrase.generate(wordCount: 99).split(separator: "-").count, 20)
    }

    func testEmptySeparatorFallsBackToHyphen() throws {
        XCTAssertEqual(try SecurePassphrase.generate(wordCount: 4, separator: "").split(separator: "-").count, 4)
    }

    func testUsesLargeWordlist() throws {
        // The previous generator drew from 30 words. 40 words from the EFF list
        // (~7,776 words) contain duplicates only rarely; 30 words always would.
        var words = Set<String>()
        for _ in 0..<10 {
            try SecurePassphrase.generate(wordCount: 4).split(separator: "-").forEach { words.insert(String($0)) }
        }
        XCTAssertGreaterThan(words.count, 30)
    }

    func testPasswordGeneratorDelegatesToSDK() {
        let phrase = PasswordGenerator.passphrase(wordCount: 5, separator: ".", capitalize: true, includeNumber: true)
        let words = phrase.split(separator: ".")
        XCTAssertEqual(words.count, 5)
        XCTAssertTrue(words.allSatisfy { $0.first?.isUppercase == true })
        XCTAssertEqual(phrase.filter(\.isNumber).count, 1)
    }

    func testDefaultPassphraseIsStrong() {
        let bits = SecurePassphrase.entropyBits(wordCount: SecurePassphrase.defaultWordCount)
        XCTAssertEqual(GeneratedSecretStrength(entropyBits: bits), .strong)
    }

    func testStrengthIsDerivedFromEntropy() {
        func passphrase(_ words: Int) -> GeneratedSecretStrength {
            GeneratedSecretStrength(entropyBits: SecurePassphrase.entropyBits(wordCount: words))
        }
        XCTAssertEqual(passphrase(3), .weak)    // ~38.8 bits
        XCTAssertEqual(passphrase(5), .good)    // ~64.6 bits
        XCTAssertEqual(passphrase(6), .strong)  // ~77.5 bits

        func password(_ length: Int, _ upper: Bool, _ numbers: Bool, _ symbols: Bool) -> GeneratedSecretStrength {
            GeneratedSecretStrength(entropyBits: PasswordGenerator.passwordEntropyBits(
                length: length, uppercase: upper, numbers: numbers, symbols: symbols
            ))
        }
        XCTAssertEqual(password(8, true, true, true), .weak)
        XCTAssertEqual(password(14, false, false, false), .good)
        XCTAssertEqual(password(20, true, true, true), .strong)
    }
}
