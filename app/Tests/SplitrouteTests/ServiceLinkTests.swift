import XCTest
@testable import Splitroute

/// The snapshot is the contract with the service (daemon/internal/api). `goldenSnapshot` is the same JSON the Go test
/// `TestSnapshotFromTheApp` decodes and validates: change both together.
@MainActor
final class ServiceLinkTests: XCTestCase {
    var dir: URL!

    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("sr-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    static let goldenSnapshot = ##"{"block_ipv6":true,"block_quic":true,"block_stun":true,"lists":[{"action":"direct","format":"rules","name":"Office","rules":{"domain_suffix":["example.com"],"ip_cidr":["8.8.8.0\/24"]}},{"action":"block","name":"malware"},{"action":"tunnel","format":"rules","name":"Work list","rules":{"domain":["a.example.com"],"mode":"and","port":[443]},"tunnel":"Work"}],"lists_on":true,"retry":["*"],"selected":"t1","stats":true,"tunnels":[{"id":"t1","name":"Proxy","needs_auth":false,"options":{"server":"example.com","server_port":443,"type":"vless"},"protocol":"vless"},{"id":"t2","name":"Work","needs_auth":true,"password":"pw","profile":"client\n","protocol":"openvpn","username":"alice"}],"vpn":true}"##

    func make() throws -> (Store, AppFiles, ServiceLink) {
        let files = AppFiles(root: dir)
        let s = try Store(path: files.databasePath)
        return (s, files, ServiceLink(store: s, files: files))
    }

    func add(_ s: Store, _ files: AppFiles, _ name: String, kind: String, source: String, needsAuth: Bool = false) throws -> StoreTunnel {
        let data = Data(source.utf8)
        var t = StoreTunnel(id: 0, name: name, kind: kind, sha: AppFiles.sha256(data), remotes: [])
        t.needsAuth = needsAuth
        t = try s.addTunnels([t]).tunnels[0]
        try files.writeTunnelSource(t, data)
        return t
    }

    /// Disconnect on sleep: the snapshot says the VPN is off while the saved switch stays on.
    func testSuspendedSnapshotSaysVPNIsOffAndTheSavedSwitchStaysOn() throws {
        let (s, files, link) = try make()
        let proxy = try add(s, files, "Proxy", kind: "vless", source: #"{"type":"vless","server":"example.com","server_port":443}"#)
        try s.setSelected(proxy.id)
        try s.setVPN(on: true)
        XCTAssertTrue(try link.snapshot().vpn)
        link.suspended = true
        XCTAssertFalse(try link.snapshot().vpn)
        XCTAssertTrue(try s.vpn().on, "the saved switch is the user's: sleep never writes it")
        link.suspended = false
        XCTAssertTrue(try link.snapshot().vpn)
    }

    func testSnapshotMatchesTheServicesContract() throws {
        let (s, files, link) = try make()
        let proxy = try add(s, files, "Proxy", kind: "vless", source: #"{"type":"vless","server":"example.com","server_port":443}"#)
        let work = try add(s, files, "Work", kind: "openvpn", source: "client\n", needsAuth: true)
        try s.setSelected(proxy.id)
        try s.setVPN(on: true)
        try s.update { c in
            var c = try c.creating("Office", .direct)
            c.blockQUIC = true; c.blockSTUN = true // off by default; the golden pins both on the wire
            var office = RuleSpec(); office.domainSuffix = ["example.com"]; office.ipCIDR = ["8.8.8.0/24"]
            c = try c.settingRules("Office", office)
            c = try c.enablingRelease("malware", .block)
            c = try c.creating("Work list", .tunnel)
            c.lists[c.lists.count - 1].tunnel = "Work"
            var work = RuleSpec(); work.mode = "and"; work.domain = ["a.example.com"]; work.port = [443]
            return try c.settingRules("Work list", work)
        }
        try s.update { try $0.removing("ir-cidr") }
        link.credentials = { $0 == work.id ? TunnelSecrets(username: "alice", password: "pw", keyPassword: "") : nil }
        link.retry("*")
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let json = String(decoding: try enc.encode(try link.snapshot()), as: UTF8.self)
        XCTAssertEqual(json, Self.goldenSnapshot)
        XCTAssertEqual(link.sentCredentials, [work.id])
    }

    func testKillSwitchIsSentOnlyWhenOnAndTheLANFlagOnlyWithIt() throws {
        let (s, _, link) = try make()
        XCTAssertEqual(try s.killSwitch(), Store.KillSwitch(on: false, lan: true), "off by default, LAN allowed")
        var snap = try link.snapshot()
        XCTAssertNil(snap.killSwitch)
        XCTAssertNil(snap.killSwitchLAN)
        try s.setKillSwitch(on: true)
        snap = try link.snapshot()
        XCTAssertEqual(snap.killSwitch, true)
        XCTAssertEqual(snap.killSwitchLAN, true)
        try s.setKillSwitch(lan: false)
        snap = try link.snapshot()
        XCTAssertEqual(snap.killSwitch, true)
        XCTAssertNil(snap.killSwitchLAN)
        try s.setKillSwitch(on: false, lan: true)
        snap = try link.snapshot()
        XCTAssertNil(snap.killSwitch)
        XCTAssertNil(snap.killSwitchLAN, "a stale LAN flag is never sent while the kill switch is off")
    }

    func testBootstrapIsSentOnlyWhenChosen() throws {
        let (s, _, link) = try make()
        XCTAssertEqual(try s.bootstrap(), "")
        XCTAssertNil(try link.snapshot().bootstrap)
        try s.setBootstrap("8.8.8.8")
        XCTAssertEqual(try link.snapshot().bootstrap, "8.8.8.8")
        try s.setBootstrap("")
        XCTAssertNil(try link.snapshot().bootstrap)
    }

    func testATunnelWhoseFileIsGoneIsReportedNotSent() throws {
        let (s, files, link) = try make()
        let a = try add(s, files, "A", kind: "vless", source: #"{"type":"vless"}"#)
        let b = try add(s, files, "B", kind: "vless", source: #"{"type":"vless"}"#)
        try s.setSelected(a.id)
        try s.setVPN(on: true)
        files.removeTunnelFiles(a.id)
        try Data("{}".utf8).write(to: files.tunnelFile(b)) // changed after import
        let snap = try link.snapshot()
        XCTAssertEqual(snap.tunnels.count, 0)
        XCTAssertNil(snap.selected, "a selected tunnel that can't be sent is not named")
        XCTAssertEqual(Set(link.problems.keys), [a.coreID, b.coreID])
    }

    /// OpenConnect is a login session whose options hold no sign-in: the snapshot carries the user name and password beside them.
    func testOpenConnectSignInTravelsBesideItsOptionsAndOnlyWhenKept() throws {
        let (s, files, link) = try make()
        let oc = try add(s, files, "Office", kind: "openconnect", source: #"{"type":"openconnect","server":"vpn.example.com","flavor":"gp"}"#, needsAuth: true)
        link.credentials = { $0 == oc.id ? TunnelSecrets(username: "alice", password: "pw", keyPassword: "") : nil }
        var snap = try link.snapshot()
        XCTAssertEqual(snap.tunnels[0].protocol, "openconnect")
        XCTAssertEqual(snap.tunnels[0].username, "alice")
        XCTAssertEqual(snap.tunnels[0].password, "pw")
        XCTAssertNil(snap.tunnels[0].profile)
        XCTAssertEqual(link.sentCredentials, [oc.id])
        let saved = String(decoding: try files.tunnelSource(try XCTUnwrap(try s.tunnels().first)), as: UTF8.self)
        XCTAssertFalse(saved.contains("pw"), "the saved options never hold the sign-in")
        link.credentials = { _ in nil } // refused by the server: not sent again
        snap = try link.snapshot()
        XCTAssertNil(snap.tunnels[0].username)
        XCTAssertNil(snap.tunnels[0].password)
    }

    func testARefusedSignInIsRecognizedInEveryWording() {
        for e in ["username or password refused by the server: Login failed", "username or password is wrong", "authentication failed: bad credentials",
                  "the key password is wrong"] {
            XCTAssertTrue(AppModel.credentialsRefused(e), e)
        }
        for e in ["dial tcp: i/o timeout", "this server asks for a browser sign-in (single sign-on), which isn't supported yet", ""] {
            XCTAssertFalse(AppModel.credentialsRefused(e), e)
        }
        XCTAssertFalse(AppModel.credentialsRefused(nil))
    }

    /// The DNS and tun settings are sent only when they aren't the defaults, so the snapshot of a person who never touched them is the
    /// golden one, and an older service has nothing to ignore.
    func testDNSAndTunSettingsAreSentOnlyWhenSet() throws {
        let (s, _, link) = try make()
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        var json = String(decoding: try enc.encode(try link.snapshot()), as: UTF8.self)
        XCTAssertFalse(json.contains("\"dns\"") || json.contains("\"tun\""), json)
        try s.update { var c = $0; c.dnsType = "https"; return c }
        json = String(decoding: try enc.encode(try link.snapshot()), as: UTF8.self)
        XCTAssertTrue(json.contains(#""dns":{"type":"https"}"#), json)
        XCTAssertFalse(json.contains("\"tun\""))
        try s.update { var c = $0; c.dnsType = ""; c.dnsServer = "9.9.9.9"; c.tunStack = "mixed"; c.tunMTU = 1500; return c }
        json = String(decoding: try enc.encode(try link.snapshot()), as: UTF8.self)
        XCTAssertTrue(json.contains(#""dns":{"server":"9.9.9.9"}"#) && json.contains(#""tun":{"mtu":1500,"stack":"mixed"}"#), json)
    }

    func testRefusedCredentialsAreNotResent() throws {
        let (s, files, link) = try make()
        _ = try add(s, files, "Work", kind: "openvpn", source: "client\n", needsAuth: true)
        link.credentials = { _ in nil } // the model returns nil for a tunnel whose saved credentials the server refused
        let snap = try link.snapshot()
        XCTAssertNil(snap.tunnels[0].username)
        XCTAssertTrue(link.sentCredentials.isEmpty)
    }

    func testNothingIsPushedBeforeTheServiceHasAnswered() throws {
        let (_, _, link) = try make()
        XCTAssertFalse(link.heard, "its revision is unknown: a chain would be left out as if it were old")
        link.saw(bootID: "a", apiRev: 25)
        XCTAssertTrue(link.heard)
        XCTAssertEqual(link.serviceRev, 25)
        link.saw(bootID: "a", apiRev: 24)
        XCTAssertEqual(link.serviceRev, 24, "a service that restarts older is noticed")
        XCTAssertTrue(link.dirty)
    }

    func testPushesOnlyWhenSomethingChangedOrTheServiceRestarted() throws {
        let (_, _, link) = try make()
        XCTAssertTrue(link.dirty, "the first snapshot goes out")
        link.saw(bootID: "a", apiRev: 25)
        link.saw(bootID: "a", apiRev: 25)
        XCTAssertEqual(link.bootID, "a")
    }
}

final class StatusDecodeTests: XCTestCase {
    /// A fresh service has applied nothing: Go sends null for the unset slice and map. That must not read as "outdated".
    func testStatusWithNullListsAndTunnelsDecodes() throws {
        let json = #"{"version":"dev","api_rev":3,"boot_id":"x","running":false,"connected":0,"tunnels":null,"lists":null}"#
        let s = try JSONDecoder().decode(ServiceStatus.self, from: Data(json.utf8))
        XCTAssertEqual(s.lists, [])
        XCTAssertTrue(s.tunnels.isEmpty)
    }
}

final class SavedCredentialsTests: XCTestCase {
    /// Credentials saved by name (before 0.11) move to their tunnel's folder; a file whose tunnel is gone is dropped.
    func testNamedFilesMoveToTheirTunnel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AppFiles(root: root)
        let old = root.appendingPathComponent("credentials")
        let saved = try JSONEncoder().encode(TunnelSecrets(username: "alice", password: "pw", keyPassword: ""))
        try files.writePrivate(saved, to: old.appendingPathComponent(AppFiles.sha256(Data("Work".utf8)) + ".json"))
        try files.writePrivate(saved, to: old.appendingPathComponent(AppFiles.sha256(Data("Gone".utf8)) + ".json"))
        let work = StoreTunnel(id: 7, name: "Work", kind: "openvpn", sha: String(repeating: "0", count: 64))
        SavedCredentials.migrateNamedFiles([work], files: files)
        let moved = try Data(contentsOf: SavedCredentials.file(7, in: files))
        XCTAssertEqual(try JSONDecoder().decode(TunnelSecrets.self, from: moved).username, "alice")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "the old folder goes once everything moved")
        SavedCredentials.migrateNamedFiles([work], files: files) // a second launch changes nothing
        XCTAssertNotNil(try? Data(contentsOf: SavedCredentials.file(7, in: files)))
    }
}

// MARK: Chains

extension ServiceLinkTests {
    private func chainLink(rev: Int?) throws -> (Store, ServiceLink, [StoreTunnel]) {
        let (s, files, link) = try make()
        let a = try add(s, files, "A", kind: "vless", source: #"{"type":"vless","server":"a.example.com","server_port":443}"#)
        let b = try add(s, files, "B", kind: "trojan", source: #"{"type":"trojan","server":"b.example.com","server_port":443}"#)
        let c = try add(s, files, "C", kind: "vless", source: #"{"type":"vless","server":"c.example.com","server_port":443,"shadowtls":{"version":1,"server_name":"x.example.com"}}"#)
        let d = try add(s, files, "D", kind: "vmess", source: #"{"type":"vmess","server":"d.example.com","server_port":443}"#)
        try s.setVia(a.id, b.id)
        try s.setVia(d.id, c.id) // D goes through C, which is behind ShadowTLS
        link.assume(apiRev: rev)
        return (s, link, [a, b, c, d])
    }

    func testAChainGoesToAServiceThatHasIt() throws {
        let (_, link, t) = try chainLink(rev: 25)
        let snap = try link.snapshot()
        XCTAssertEqual(snap.tunnels.map(\.id), t.map(\.coreID))
        XCTAssertEqual(snap.tunnels.first { $0.id == t[0].coreID }?.via, t[1].coreID)
        XCTAssertEqual(snap.tunnels.first { $0.id == t[3].coreID }?.via, t[2].coreID)
        XCTAssertNil(snap.tunnels.first { $0.id == t[1].coreID }?.via)
        XCTAssertTrue(link.problems.isEmpty)
    }

    /// An older service ignores the route (the server would connect straight out) or refuses the ShadowTLS key (no server would start):
    /// it is sent neither, and each server left out says why, with whatever goes through it.
    func testAnOlderServiceGetsNoChainAndNoShadowTLS() throws {
        let (_, link, t) = try chainLink(rev: 25)
        for rev in [24, nil] as [Int?] {
            link.assume(apiRev: rev)
            let snap = try link.snapshot()
            XCTAssertEqual(snap.tunnels.map(\.id), [t[1].coreID], "only B, which has neither (rev \(String(describing: rev)))")
            XCTAssertEqual(Set(link.problems.keys), [t[0].coreID, t[2].coreID, t[3].coreID])
            XCTAssertTrue(link.problems[t[0].coreID]?.contains("newer service") == true)
        }
    }

    func testWhatGoesThroughAServerThatCantBeSentIsLeftOutToo() throws {
        let (s, files, link) = try make()
        let a = try add(s, files, "A", kind: "vless", source: #"{"type":"vless","server":"a.example.com","server_port":443}"#)
        let b = try add(s, files, "B", kind: "trojan", source: #"{"type":"trojan","server":"b.example.com","server_port":443}"#)
        let c = try add(s, files, "C", kind: "vmess", source: #"{"type":"vmess","server":"c.example.com","server_port":443}"#)
        try s.setVia(a.id, b.id)
        try s.setVia(b.id, c.id)
        link.assume(apiRev: 25)
        try FileManager.default.removeItem(at: files.tunnelFile(c)) // C's saved file is gone: it can't be sent
        let snap = try link.snapshot()
        XCTAssertEqual(snap.tunnels.map(\.id), [], "B goes through C and A through B: none can be sent, none may connect directly")
        XCTAssertEqual(Set(link.problems.keys), [a.coreID, b.coreID, c.coreID])
    }
}
