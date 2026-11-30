import XCTest
@testable import Splitroute

final class ServerFormTests: XCTestCase {
    private func options(_ json: String) throws -> ServerForm.Options {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? ServerForm.Options)
    }

    private let vless = #"""
    {"type":"vless","server":"a.example.com","server_port":443,"uuid":"u","flow":"xtls-rprx-vision",
     "tls":{"enabled":true,"server_name":"s.example.com","reality":{"enabled":true,"public_key":"pk","short_id":"ab"},
            "utls":{"enabled":true,"fingerprint":"chrome"}},
     "transport":{"type":"ws","path":"/p","headers":{"Host":"h.example.com","X-Keep":"1"}}}
    """#

    func testOpenConnectHasNoPortNoSignInAndIsAnEndpoint() throws {
        XCTAssertTrue(ServerForm.order.contains("openconnect"))
        let blank = ServerForm.blank("openconnect")
        XCTAssertEqual(blank["type"] as? String, "openconnect")
        XCTAssertNil(blank["server_port"], "the port is part of the address")
        let paths = ServerForm.sections("openconnect").flatMap(\.fields).map { $0.path.joined(separator: ".") }
        XCTAssertTrue(paths.contains("server") && paths.contains("flavor") && paths.contains("auth_group"))
        XCTAssertFalse(paths.contains("username") || paths.contains("password") || paths.contains("server_port"), "the sign-in is asked for at connect time")
        XCTAssertEqual(ServerForm.problem("openconnect", blank), "The address is empty.")
        var o = blank
        ServerForm.setString(&o, ["server"], "http://vpn.example.com")
        XCTAssertEqual(ServerForm.problem("openconnect", o), "The address must be https.")
        ServerForm.setString(&o, ["server"], "vpn.example.com:8443")
        XCTAssertNil(ServerForm.problem("openconnect", o))
        let wrapped = try ServerForm.wrapped(o)
        XCTAssertTrue(wrapped.contains(#""endpoints""#) && !wrapped.contains(#""outbounds""#), "OpenConnect is an endpoint in sing-box")
        let fromVless = ServerForm.converted(try options(vless), to: "openconnect")
        XCTAssertNil(fromVless["server_port"])
        XCTAssertEqual(fromVless["server"] as? String, "a.example.com")
        XCTAssertNil(fromVless["uuid"])
    }

    func testWireGuardPeersReservedBytesAndEmptyExtraPeers() throws {
        var o = ServerForm.blank("wireguard")
        ServerForm.setList(&o, ["address"], "10.0.0.2/32")
        ServerForm.setString(&o, ["private_key"], "k")
        ServerForm.setString(&o, ["peers", "0", "address"], "a.example.com")
        ServerForm.setString(&o, ["peers", "0", "public_key"], "pub")
        ServerForm.setList(&o, ["peers", "0", "reserved"], "1, 2, 3", ints: true)
        XCTAssertEqual(o["peers"].flatMap { ($0 as? [[String: Any]])?.first?["reserved"] as? [Int] }, [1, 2, 3], "numbers, not text")
        XCTAssertNil(ServerForm.problem("wireguard", o))
        ServerForm.setList(&o, ["peers", "0", "reserved"], "1, 2", ints: true)
        XCTAssertNotNil(ServerForm.problem("wireguard", o), "two bytes are not three")
        ServerForm.setList(&o, ["peers", "0", "reserved"], "1, 2, 300", ints: true)
        XCTAssertNotNil(ServerForm.problem("wireguard", o))
        ServerForm.setList(&o, ["peers", "0", "reserved"], "1, 2, x", ints: true)
        XCTAssertNotNil(ServerForm.problem("wireguard", o), "text stays text until fixed, and is refused")
        ServerForm.setList(&o, ["peers", "0", "reserved"], "", ints: true)
        XCTAssertNil(ServerForm.problem("wireguard", o))
        // A second peer: shown by its section, checked when it has an address, dropped when empty.
        let names = ServerForm.sections("wireguard").map(\.title)
        XCTAssertEqual(names.filter { $0.hasPrefix("Peer ") }, ["Peer 2", "Peer 3", "Peer 4"])
        let peer3 = try XCTUnwrap(ServerForm.sections("wireguard").first { $0.title == "Peer 3" })
        XCTAssertFalse(peer3.fields[0].visible(o), "peer 3 waits for peer 2's address")
        ServerForm.setString(&o, ["peers", "1", "address"], "b.example.com")
        XCTAssertTrue(peer3.fields[0].visible(o))
        XCTAssertEqual(ServerForm.problem("wireguard", o), "Peer 2: the port must be a number from 1 to 65535.")
        ServerForm.setInt(&o, ["peers", "1", "port"], "51821")
        XCTAssertEqual(ServerForm.problem("wireguard", o), "Peer 2: the public key is empty.")
        ServerForm.setString(&o, ["peers", "1", "public_key"], "pub2")
        XCTAssertNil(ServerForm.problem("wireguard", o))
        ServerForm.setString(&o, ["peers", "2", "allowed_ips"], "x") // a peer 3 nobody filled in but a stray key
        var empty = o
        empty = ServerForm.normalized(empty)
        XCTAssertEqual((empty["peers"] as? [Any])?.count, 2, "an extra peer with no address or key is dropped")
    }

    func testShadowTLSIsAnObjectOfTheOptionsForTheFourProtocols() throws {
        for kind in ["shadowsocks", "vmess", "trojan", "vless"] {
            XCTAssertTrue(ServerForm.sections(kind).contains { $0.title == "ShadowTLS" && $0.tab == .security }, kind)
        }
        for kind in ["socks", "http", "ssh", "hysteria2", "tuic", "anytls", "snell", "wireguard", "openconnect"] {
            XCTAssertFalse(ServerForm.sections(kind).contains { $0.title == "ShadowTLS" }, kind)
        }
        var o = try options(#"{"type":"shadowsocks","server":"s.example.com","server_port":8388,"method":"aes-128-gcm","password":"p"}"#)
        let field = try XCTUnwrap(ServerForm.sections("shadowsocks").first { $0.title == "ShadowTLS" }?.fields.first)
        XCTAssertEqual(ServerForm.current(field, o), "", "off")
        ServerForm.choose(field, "3", in: &o)
        XCTAssertEqual(ServerForm.value(o, ["shadowtls", "version"]) as? Int, 3)
        XCTAssertTrue(ServerForm.bool(o, ["udp_over_tcp"]), "Shadowsocks behind ShadowTLS needs UDP over TCP: turned on with it")
        XCTAssertEqual(ServerForm.current(field, o), "3")
        XCTAssertNotNil(ServerForm.problem("shadowsocks", o), "no server name yet")
        ServerForm.setString(&o, ["shadowtls", "server_name"], "cloud.example.com")
        XCTAssertEqual(ServerForm.problem("shadowsocks", o), "ShadowTLS version 3 needs a password.")
        ServerForm.setString(&o, ["shadowtls", "password"], "pw")
        XCTAssertNil(ServerForm.problem("shadowsocks", o))
        ServerForm.setBool(&o, ["udp_over_tcp"], false)
        XCTAssertNotNil(ServerForm.problem("shadowsocks", o), "UDP over TCP turned off again")
        ServerForm.setBool(&o, ["udp_over_tcp"], true)
        ServerForm.choose(field, "1", in: &o)
        XCTAssertEqual(ServerForm.value(o, ["shadowtls", "password"]) as? String, "pw", "the other fields stay when the version changes")
        ServerForm.setString(&o, ["shadowtls", "server_name"], "bad/name")
        XCTAssertNotNil(ServerForm.problem("shadowsocks", o))
        ServerForm.choose(field, "", in: &o)
        XCTAssertNil(o["shadowtls"], "Off removes the whole object")
        // Changing the protocol to one that can't be behind ShadowTLS drops the object (the engine refuses it there).
        ServerForm.choose(field, "2", in: &o)
        let socks = ServerForm.converted(o, to: "socks")
        XCTAssertNil(socks["shadowtls"])
        XCTAssertNotNil(ServerForm.converted(o, to: "trojan")["shadowtls"], "but to another that can")
    }

    func testTLSInlineCertificatesAreLinesAndPairUp() throws {
        var o = try options(#"{"type":"trojan","server":"a","server_port":443,"password":"p","tls":{"enabled":true}}"#)
        let pem = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"
        ServerForm.setPEM(&o, ["tls", "certificate"], pem + "\n")
        XCTAssertEqual(ServerForm.value(o, ["tls", "certificate"]) as? [String], ["-----BEGIN CERTIFICATE-----", "MIIB", "-----END CERTIFICATE-----"])
        XCTAssertEqual(ServerForm.pem(o, ["tls", "certificate"]), pem.trimmingCharacters(in: .newlines))
        ServerForm.setPEM(&o, ["tls", "client_certificate"], pem)
        XCTAssertNotNil(ServerForm.problem("trojan", o), "a client certificate needs its key")
        ServerForm.setPEM(&o, ["tls", "client_key"], "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----")
        XCTAssertNil(ServerForm.problem("trojan", o))
        ServerForm.setPEM(&o, ["tls", "certificate"], "  \n")
        XCTAssertNil(ServerForm.value(o, ["tls", "certificate"]), "empty text removes the key")
        let titles = ServerForm.sections("trojan").flatMap(\.fields).map(\.title)
        XCTAssertTrue(titles.contains("CA certificate (PEM)") && titles.contains("Client certificate (PEM)") && titles.contains("Client key (PEM)"))
        XCTAssertFalse(ServerForm.sections("trojan").flatMap(\.fields).contains { $0.path.last.map { $0.hasSuffix("_path") && $0 != "tcp_multi_path" } == true }, "no field names a file (Multipath TCP names none)")
    }

    func testEditsChangeOnlyTheirKeyAndKeepTheRestAndTheIntegers() throws {
        var o = try options(vless)
        ServerForm.setString(&o, ["tls", "server_name"], "new.example.com")
        ServerForm.setInt(&o, ["server_port"], "8443")
        XCTAssertEqual(ServerForm.string(o, ["tls", "server_name"]), "new.example.com")
        XCTAssertEqual(o["server_port"] as? Int, 8443)
        XCTAssertEqual(ServerForm.string(o, ["tls", "reality", "public_key"]), "pk", "what the dialog doesn't touch stays")
        XCTAssertEqual(ServerForm.string(o, ["transport", "headers", "X-Keep"]), "1")
        let data = try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""server_port":8443"#), "the port is written as a number")
    }

    func testEmptyValuesRemoveKeysAndTheObjectsTheyLeaveEmpty() throws {
        var o = try options(#"{"type":"trojan","server":"a","server_port":1,"password":"p","tls":{"enabled":true,"server_name":"x"}}"#)
        ServerForm.setString(&o, ["tls", "server_name"], "")
        ServerForm.setBool(&o, ["tls", "enabled"], false)
        XCTAssertNil(o["tls"])
        ServerForm.setList(&o, ["tls", "alpn"], " h2 , http/1.1,, ")
        XCTAssertEqual((o["tls"] as? [String: Any])?["alpn"] as? [String], ["h2", "http/1.1"])
    }

    func testChangingTheTransportDropsTheOldOnesKeys() throws {
        var o = try options(vless)
        let field = try XCTUnwrap(ServerForm.sections("vless").flatMap(\.fields).first { $0.path == ["transport", "type"] })
        ServerForm.choose(field, "grpc", in: &o)
        XCTAssertEqual(o["transport"] as? [String: String], ["type": "grpc"])
        ServerForm.choose(field, "", in: &o)
        XCTAssertNil(o["transport"])
    }

    func testAChoiceKeepsAValueItDoesNotList() throws {
        let o = try options(#"{"type":"vmess","security":"aes-128-ctr"}"#)
        let f = try XCTUnwrap(ServerForm.sections("vmess").flatMap(\.fields).first { $0.path == ["security"] })
        XCTAssertEqual(ServerForm.choices(f, o).last, ServerForm.Choice(value: "aes-128-ctr", label: "aes-128-ctr"))
    }

    func testProblemsAreFoundBeforeTheServiceIsAsked() throws {
        XCTAssertNil(ServerForm.problem("vless", try options(vless)))
        var o = try options(vless)
        ServerForm.setInt(&o, ["server_port"], "")
        XCTAssertNotNil(ServerForm.problem("vless", o))
        o = try options(vless)
        ServerForm.setString(&o, ["uuid"], "")
        XCTAssertEqual(ServerForm.problem("vless", o), "UUID is empty.")
        o = try options(vless)
        ServerForm.setString(&o, ["tls", "reality", "public_key"], "")
        XCTAssertEqual(ServerForm.problem("vless", o), "Reality needs a public key.")
    }

    func testNormalizingTurnsUTLSOnAndRealityGetsAFingerprint() throws {
        var o = try options(#"{"type":"vless","server":" a ","tls":{"enabled":true,"utls":{"fingerprint":"firefox"}}}"#)
        o = ServerForm.normalized(o)
        XCTAssertEqual(o["server"] as? String, "a")
        XCTAssertEqual(ServerForm.bool(o, ["tls", "utls", "enabled"]), true)
        var r = try options(#"{"type":"vless","tls":{"enabled":true,"reality":{"enabled":true}}}"#)
        r = ServerForm.normalized(r)
        XCTAssertEqual(ServerForm.string(r, ["tls", "utls", "fingerprint"]), "chrome")
        var p = try options(#"{"type":"vless","tls":{"enabled":true,"utls":{"enabled":true}}}"#)
        p = ServerForm.normalized(p)
        XCTAssertNil((p["tls"] as? [String: Any])?["utls"], "no fingerprint, no uTLS")
    }

    func testChangingTheProtocolKeepsWhatBothHaveAndDropsTheRest() throws {
        var o = ServerForm.converted(try options(vless), to: "vmess")
        XCTAssertEqual(o["type"] as? String, "vmess")
        XCTAssertEqual(ServerForm.string(o, ["uuid"]), "u", "a UUID is a UUID in both")
        XCTAssertNil(o["flow"], "VMess has no flow")
        XCTAssertEqual(ServerForm.string(o, ["transport", "headers", "X-Keep"]), "1")
        o = ServerForm.converted(try options(vless), to: "hysteria2")
        XCTAssertNil(o["uuid"]); XCTAssertNil(o["transport"]); XCTAssertNil(o["flow"])
        let tls = try XCTUnwrap(o["tls"] as? [String: Any])
        XCTAssertNil(tls["utls"], "uTLS doesn't apply to QUIC"); XCTAssertNil(tls["reality"])
        XCTAssertEqual(tls["server_name"] as? String, "s.example.com")
        XCTAssertEqual(ServerForm.string(o, ["server"]), "a.example.com")
        XCTAssertEqual(ServerForm.problem("hysteria2", o), "Password is empty.", "what the new protocol needs is left to the person")
        o = ServerForm.converted(try options(#"{"type":"trojan","server":"a","server_port":1,"password":"p"}"#), to: "tuic")
        XCTAssertEqual(ServerForm.bool(o, ["tls", "enabled"]), true, "TUIC always has TLS")
        XCTAssertEqual(ServerForm.string(o, ["password"]), "p")
    }

    func testSecurityIsOneChoiceOverTwoKeys() throws {
        var o = try options(vless)
        let f = try XCTUnwrap(ServerForm.sections("vless").flatMap(\.fields).first { $0.title == "Security" })
        XCTAssertEqual(ServerForm.current(f, o), "reality")
        ServerForm.choose(f, "tls", in: &o)
        XCTAssertEqual(ServerForm.current(f, o), "tls")
        XCTAssertNil((o["tls"] as? [String: Any])?["reality"], "TLS drops Reality's keys")
        ServerForm.choose(f, "reality", in: &o)
        XCTAssertEqual(ServerForm.bool(o, ["tls", "reality", "enabled"]), true)
        ServerForm.choose(f, "none", in: &o)
        XCTAssertEqual(ServerForm.current(f, o), "none")
        XCTAssertFalse(ServerForm.tlsOn("vless", o))
        XCTAssertNil(ServerForm.sections("hysteria2").flatMap(\.fields).first { $0.title == "Security" }, "QUIC protocols always have TLS")
    }

    func testChipsAndSteppersWriteTheirKeys() throws {
        var o = try options(#"{"type":"trojan","tls":{"enabled":true,"alpn":["h2"]}}"#)
        let alpn = try XCTUnwrap(ServerForm.sections("trojan").flatMap(\.fields).first { $0.title == "ALPN" })
        ServerForm.toggleChip(&o, alpn.path, "http/1.1")
        ServerForm.toggleChip(&o, alpn.path, "h2")
        XCTAssertEqual(ServerForm.list_(o, alpn.path), ["http/1.1"])
        ServerForm.toggleChip(&o, alpn.path, "http/1.1")
        XCTAssertNil((o["tls"] as? [String: Any])?["alpn"], "no value, no key")
        let conn = try XCTUnwrap(ServerForm.sections("trojan").flatMap(\.fields).first { $0.title == "Max connections" })
        ServerForm.step(&o, conn, by: -1)
        XCTAssertNil(ServerForm.value(o, conn.path), "minus from nothing stays nothing")
        ServerForm.step(&o, conn, by: 1)
        XCTAssertEqual(ServerForm.value(o, conn.path) as? Int, 4)
        ServerForm.step(&o, conn, by: 1)
        XCTAssertEqual(ServerForm.value(o, conn.path) as? Int, 5)
        for _ in 0..<5 { ServerForm.step(&o, conn, by: -1) }
        XCTAssertNil(ServerForm.value(o, conn.path), "minus at the low end removes the key")
    }

    func testAPathCanGoIntoAList() throws {
        var o: ServerForm.Options = ["type": "wireguard"]
        ServerForm.setString(&o, ["peers", "0", "address"], "w.example.com")
        ServerForm.setInt(&o, ["peers", "0", "port"], "51820")
        ServerForm.setList(&o, ["peers", "0", "allowed_ips"], "0.0.0.0/0, ::/0")
        XCTAssertEqual(ServerForm.string(o, ["peers", "0", "address"]), "w.example.com")
        XCTAssertEqual((o["peers"] as? [[String: Any]])?.count, 1, "the peer is the one item of a list")
        XCTAssertEqual(ServerForm.list_(o, ["peers", "0", "allowed_ips"]), ["0.0.0.0/0", "::/0"])
        ServerForm.setString(&o, ["peers", "0", "address"], "")
        ServerForm.setInt(&o, ["peers", "0", "port"], "")
        ServerForm.setList(&o, ["peers", "0", "allowed_ips"], "")
        XCTAssertNil(o["peers"], "a peer with nothing left goes")
    }

    func testWireGuardIsCheckedByItsPeerAndConvertsToAndFromAServer() throws {
        var o = try options(#"{"type":"wireguard","address":["10.0.0.2/32"],"private_key":"k","peers":[{"address":"w.example.com","port":51820,"public_key":"p","allowed_ips":["0.0.0.0/0"]}]}"#)
        XCTAssertNil(ServerForm.problem("wireguard", o))
        ServerForm.setString(&o, ["peers", "0", "public_key"], "")
        XCTAssertEqual(ServerForm.problem("wireguard", o), "The peer's public key is empty.")
        let w = try options(#"{"type":"wireguard","address":["10.0.0.2/32"],"private_key":"k","mtu":1280,"peers":[{"address":"w.example.com","port":51820,"public_key":"p"}]}"#)
        let toTrojan = ServerForm.converted(w, to: "trojan")
        XCTAssertEqual(toTrojan["server"] as? String, "w.example.com")
        XCTAssertEqual(toTrojan["server_port"] as? Int, 51820)
        XCTAssertNil(toTrojan["peers"]); XCTAssertNil(toTrojan["mtu"]); XCTAssertNil(toTrojan["private_key"])
        let back = ServerForm.converted(try options(#"{"type":"vless","server":"a.example.com","server_port":443,"uuid":"u"}"#), to: "wireguard")
        XCTAssertNil(back["server"], "the engine refuses `server` on a WireGuard endpoint")
        XCTAssertEqual(ServerForm.string(back, ["peers", "0", "address"]), "a.example.com")
        XCTAssertEqual(ServerForm.value(back, ["peers", "0", "port"]) as? Int, 443)
        XCTAssertTrue(try ServerForm.wrapped(back).contains("\"endpoints\""), "an endpoint in sing-box")
        XCTAssertTrue(try ServerForm.wrapped(toTrojan).contains("\"outbounds\""))
    }

    func testOptionalSecretsMayStayEmptyAndEveryProtocolHasItsFields() throws {
        let socks = try options(#"{"type":"socks","server":"a.example.com","server_port":1080}"#)
        XCTAssertNil(ServerForm.problem("socks", socks), "a SOCKS server needs no password")
        XCTAssertEqual(ServerForm.problem("trojan", try options(#"{"type":"trojan","server":"a","server_port":1}"#)), "Password is empty.")
        for kind in ServerForm.order {
            let fields = ServerForm.sections(kind).flatMap(\.fields)
            XCTAssertFalse(fields.isEmpty, kind)
            XCTAssertNotEqual(ServerForm.label(kind), kind, "\(kind) has a name people know")
        }
        XCTAssertEqual(ServerForm.order.count, ServerForm.kinds.count)
    }

    func testTheJSONTabShowsEveryKey() throws {
        let o = try options(vless)
        let text = ServerForm.json(o)
        let back = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? ServerForm.Options)
        XCTAssertTrue(NSDictionary(dictionary: o).isEqual(to: back), "what the tab shows is what the options are")
        XCTAssertTrue(text.contains("\"short_id\""))
    }

    func testFieldsShownTogetherHaveUniqueIDs() throws {
        for kind in ServerForm.kinds {
            for transport in ["", "ws", "http", "grpc", "httpupgrade"] {
                var o: ServerForm.Options = ["type": kind, "tls": ["enabled": true, "reality": ["enabled": true]] as ServerForm.Options]
                if !transport.isEmpty { o["transport"] = ["type": transport] }
                let ids = ServerForm.sections(kind).flatMap(\.fields).filter { $0.visible(o) }.map(\.id)
                XCTAssertFalse(ids.isEmpty, kind)
                XCTAssertEqual(Set(ids).count, ids.count, "\(kind) over \(transport)")
            }
        }
    }
}
