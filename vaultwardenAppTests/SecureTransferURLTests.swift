import XCTest
@testable import vaultwardenApp

final class SecureTransferURLTests: XCTestCase {
    private let server = URL(string: "https://vault.example.com/")!

    func testAcceptsAbsoluteHTTPSURL() {
        let url = SecureTransferURL.resolve("https://blob.example.net/container/file?sig=abc")
        XCTAssertEqual(url?.absoluteString, "https://blob.example.net/container/file?sig=abc")
    }

    func testRejectsCleartextHTTPURL() {
        XCTAssertNil(SecureTransferURL.resolve("http://blob.example.net/container/file?sig=abc"))
        XCTAssertNil(SecureTransferURL.resolve("HTTP://blob.example.net/file", relativeTo: server))
    }

    func testRejectsNonHTTPSchemes() {
        XCTAssertNil(SecureTransferURL.resolve("file:///etc/passwd"))
        XCTAssertNil(SecureTransferURL.resolve("ftp://example.net/file"))
        XCTAssertNil(SecureTransferURL.resolve("https:///no-host"))
    }

    func testResolvesRelativePathAgainstHTTPSServer() {
        let url = SecureTransferURL.resolve("/attachments/abc/def?token=1", relativeTo: server)
        XCTAssertEqual(url?.absoluteString, "https://vault.example.com/attachments/abc/def?token=1")
    }

    func testRelativePathCannotDowngradeAnHTTPBase() {
        let insecureServer = URL(string: "http://vault.example.com/")!
        XCTAssertNil(SecureTransferURL.resolve("/sends/abc/file", relativeTo: insecureServer))
    }

    func testAbsoluteHTTPURLIsRejectedEvenWithHTTPSBase() {
        XCTAssertNil(SecureTransferURL.resolve("http://evil.example/file", relativeTo: server))
    }
}
