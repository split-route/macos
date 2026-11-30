import Foundation
import Network

/// The IP address of a DNS resolver, in the one text the settings keep. The service and the core accept an address when it parses,
/// has no zone and prints back as it was written (Go's `netip`), so the app stores only that text: what is stored is always
/// accepted. Hostnames, zones (`fe80::1%en0`), ports, spaces, IPv4-mapped IPv6 (`::ffff:1.2.3.4`) and addresses of no resolver
/// (loopback, unspecified, link-local, multicast, reserved) are refused here, exactly as the service refuses them.
enum ResolverAddress {
    /// The canonical text of `input` (surrounding spaces ignored), or nil when it isn't an address a resolver can have.
    static func canonical(_ input: String) -> String? {
        let s = input.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, !s.contains("%"), !s.contains("/"), s.utf8.count <= 45 else { return nil }
        if s.contains(":") { return canonicalV6(s) }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        for p in parts {
            guard (1...3).contains(p.count), p.allSatisfy({ $0.isASCII && $0.isNumber }), p == "0" || !p.hasPrefix("0"), let n = Int(p), n <= 255 else { return nil }
            octets.append(n)
        }
        // The service refuses "this network", loopback, link-local, multicast and everything from 224 up (reserved, broadcast): the
        // queries go through a tunnel, so such an address would be the server's own, or nothing.
        guard octets[0] != 0, octets[0] != 127, octets[0] < 224, !(octets[0] == 169 && octets[1] == 254) else { return nil }
        return octets.map(String.init).joined(separator: ".")
    }

    private static func canonicalV6(_ s: String) -> String? {
        guard !s.contains("."), let a = IPv6Address(s) else { return nil } // no dotted tail: those forms print differently
        let b = [UInt8](a.rawValue)
        guard b.count == 16, !(b[0..<10].allSatisfy { $0 == 0 } && b[10] == 0xff && b[11] == 0xff) else { return nil } // IPv4-mapped
        let groups = stride(from: 0, to: 16, by: 2).map { UInt16(b[$0]) << 8 | UInt16(b[$0 + 1]) }
        // The longest run of zero groups (two or more) is written "::"; the first one when two are as long.
        var best = (start: -1, length: 0), i = 0
        while i < 8 {
            guard groups[i] == 0 else { i += 1; continue }
            var j = i
            while j < 8, groups[j] == 0 { j += 1 }
            if j - i > best.length { best = (i, j - i) }
            i = j
        }
        let hex: (ArraySlice<UInt16>) -> String = { $0.map { String($0, radix: 16) }.joined(separator: ":") }
        // Unspecified (::), loopback (::1), link-local (fe80::/10) and multicast (ff00::/8) are refused like the IPv4 ones.
        guard b != [UInt8](repeating: 0, count: 16), b != [UInt8](repeating: 0, count: 15) + [1], (groups[0] & 0xffc0) != 0xfe80, b[0] != 0xff else { return nil }
        guard best.length >= 2 else { return hex(groups[...]) }
        return hex(groups[..<best.start]) + "::" + hex(groups[(best.start + best.length)...])
    }
}
