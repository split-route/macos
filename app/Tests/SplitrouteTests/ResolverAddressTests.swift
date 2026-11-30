import XCTest
@testable import Splitroute

/// The canonical text of a resolver address must be what Go's `netip.Addr.String()` prints, because the service accepts an
/// address only when it prints back as written. The same vectors are checked on the Go side (`TestResolverAddressVectors`).
final class ResolverAddressTests: XCTestCase {
    static let vectors: [(String, String)] = [
        ("1.1.1.1", "1.1.1.1"), ("8.8.8.8", "8.8.8.8"), ("10.0.0.53", "10.0.0.53"), ("192.168.1.1", "192.168.1.1"),
        ("2606:4700:4700::1111", "2606:4700:4700::1111"),
        ("2606:4700:4700:0:0:0:0:1111", "2606:4700:4700::1111"),
        ("2606:4700:4700::ABCD", "2606:4700:4700::abcd"),
        ("2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1"),
        ("2001:0db8:0:1:0:0:0:1", "2001:db8:0:1::1"),
        ("1:0:2:0:3:0:4:0", "1:0:2:0:3:0:4:0"),
        ("fd00::53", "fd00::53"),
    ]

    func testCanonicalTextMatchesWhatTheServiceAcceptsBack() {
        for (input, want) in Self.vectors { XCTAssertEqual(ResolverAddress.canonical(input), want, input) }
        XCTAssertEqual(ResolverAddress.canonical("  9.9.9.9 "), "9.9.9.9", "surrounding spaces are ignored")
        for (_, canonical) in Self.vectors { XCTAssertEqual(ResolverAddress.canonical(canonical), canonical, "canonical text is a fixed point: \(canonical)") }
    }

    func testWhatIsNotAResolverAddressIsRefused() {
        for bad in ["", " ", "dns.example.com", "1.1.1.1:53", "[::1]:53", "01.1.1.1", "1.1.1", "1.1.1.1.1", "256.1.1.1", "1.1.1.-1", "+1.1.1.1",
                    "fe80::1%en0", "::ffff:1.2.3.4", "::ffff:102:304", "1.2.3.4/32", "2606:4700:4700::1111/64", "https://1.1.1.1", "1.1.1.1\n8.8.8.8",
                    "1::2::3", "12345::1", String(repeating: "1", count: 60),
                    // no resolver is there: the same list the service refuses (TestResolverAddressVectors)
                    "0.0.0.0", "::", "::1", "127.0.0.1", "224.0.0.251", "255.255.255.255", "169.254.1.1", "fe80::1", "ff02::1", "240.0.0.1", "0.1.2.3"] {
            XCTAssertNil(ResolverAddress.canonical(bad), bad)
        }
    }
}
