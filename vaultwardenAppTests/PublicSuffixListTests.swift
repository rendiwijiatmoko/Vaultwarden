import XCTest
@testable import vaultwardenApp

final class PublicSuffixListTests: XCTestCase {
    func testBundledListFindsRegistrableDomains() throws {
        let list = try XCTUnwrap(PublicSuffixList.shared)
        let expected: [String: String?] = [
            "example.com": "example.com",
            "a.b.example.com": "example.com",
            "www.example.co.uk": "example.co.uk",
            "alice.github.io": "alice.github.io",
            "docs.alice.github.io": "alice.github.io",
            "github.io": nil,
            "co.uk": nil,
            "com": nil,
            "a.b.ck": "a.b.ck",
            "b.ck": nil,
            "shop.www.ck": "www.ck",
            "city.kawasaki.jp": "city.kawasaki.jp",
            "server.home.unlisted": "home.unlisted",
            "www.xn--85x722f.xn--55qx5d.cn": "xn--85x722f.xn--55qx5d.cn"
        ]
        for (host, domain) in expected {
            XCTAssertEqual(list.registrableDomain(of: host), domain, host)
        }
    }

    func testBaseDomainKeepsSharedHostingCustomersApart() {
        for (saved, requested) in [
            ("https://alice.github.io", "https://bob.github.io"),
            ("https://one.pages.dev", "https://two.pages.dev"),
            ("https://shop.com.sa", "https://other.com.sa"),
            ("https://one.me.uk", "https://two.me.uk"),
            ("https://github.io", "https://bob.github.io")
        ] {
            XCTAssertFalse(record(saved).matches(serviceIdentifiers: [requested]), "\(saved) \(requested)")
        }
    }

    func testBaseDomainStillMatchesSubdomainsOfOneOwner() {
        for (saved, requested) in [
            ("https://example.com", "https://login.example.com"),
            ("https://accounts.example.co.uk", "https://www.example.co.uk"),
            ("https://alice.github.io", "https://docs.alice.github.io"),
            ("https://bücher.example", "https://shop.xn--bcher-kva.example"),
            ("192.168.1.10", "https://192.168.1.10:8443"),
            ("http://localhost:8080", "http://localhost:3000")
        ] {
            XCTAssertTrue(record(saved).matches(serviceIdentifiers: [requested]), "\(saved) \(requested)")
        }
    }

    func testIPAddressesOnlyMatchThemselves() {
        XCTAssertFalse(record("http://192.168.1.10").matches(serviceIdentifiers: ["http://10.0.1.10"]))
    }

    func testPasskeyTargetsAreNotSuggestedAcrossSharedHosting() {
        let target = AutoFillPasskeyTarget(
            id: "1", name: "Alice", username: "alice",
            uriRules: [AutoFillURIRule(uri: "https://alice.github.io", match: nil)]
        )
        XCTAssertTrue(target.matches("alice.github.io"))
        XCTAssertFalse(target.matches("bob.github.io"))
    }

    private func record(_ uri: String) -> AutoFillCredentialRecord {
        AutoFillCredentialRecord(
            id: "1", name: "Example", username: "person", password: "secret",
            serviceIdentifier: nil, totpSecret: nil, uriRules: [AutoFillURIRule(uri: uri, match: nil)]
        )
    }
}
