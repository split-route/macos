import XCTest
@testable import Splitroute

final class SubscriptionOptionsTests: XCTestCase {
    private func node(_ name: String, _ kind: String, _ options: String) throws -> WireNode {
        WireNode(name: name, protocol: kind, options: try JSONDecoder().decode(JSONValue.self, from: Data(options.utf8)), server: "a:1", warning: nil)
    }

    private func dict(_ n: WireNode) throws -> ServerForm.Options {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(n.options)) as? ServerForm.Options)
    }

    func testTheFilterKeepsWhatMatchesAndDropsWhatItExcludes() {
        var o = SubscriptionOptions()
        XCTAssertTrue(o.keeps("Anything"))
        o.include = "de|nl"
        XCTAssertTrue(o.keeps("Berlin DE 1")); XCTAssertTrue(o.keeps("amsterdam NL")); XCTAssertFalse(o.keeps("Paris FR"))
        o.exclude = "trial"
        XCTAssertFalse(o.keeps("Berlin DE Trial"), "an exclusion beats an inclusion, whatever the case")
        o.include = "("
        XCTAssertNotNil(o.problem, "a pattern that doesn't compile is refused before it is saved")
    }

    func testTheMaximumCountsAfterTheFilter() throws {
        let nodes = try ["A de", "B fr", "C de", "D de"].map { try node($0, "trojan", #"{"type":"trojan","server":"a","server_port":1,"password":"p"}"#) }
        var o = SubscriptionOptions()
        o.include = "de"
        o.maxServers = 2
        XCTAssertEqual(o.shaping(nodes).map(\.name), ["A de", "C de"])
        XCTAssertEqual(SubscriptionOptions().shaping(nodes).count, 4, "no options, no change")
    }

    func testForcedSettingsApplyOnlyWhereTheProtocolHasThem() throws {
        var o = SubscriptionOptions()
        o.udpRelay = .off; o.allowInsecure = .on; o.tcpFastOpen = .on
        let vless = try dict(o.forcing(try node("v", "vless", #"{"type":"vless","server":"a","server_port":1,"uuid":"u","tls":{"enabled":true}}"#)))
        XCTAssertEqual(vless["network"] as? String, "tcp")
        XCTAssertEqual(vless["tcp_fast_open"] as? Bool, true)
        XCTAssertEqual(ServerForm.bool(vless, ["tls", "insecure"]), true)
        let anytls = try dict(o.forcing(try node("a", "anytls", #"{"type":"anytls","server":"a","server_port":1,"password":"p","tls":{"enabled":true}}"#)))
        XCTAssertNil(anytls["tcp_fast_open"], "the engine refuses it on AnyTLS")
        XCTAssertNil(anytls["network"])
        let plain = try dict(o.forcing(try node("t", "trojan", #"{"type":"trojan","server":"a","server_port":1,"password":"p"}"#)))
        XCTAssertNil((plain["tls"] as? [String: Any])?["insecure"], "no TLS, nothing to allow")
        o.udpRelay = .on; o.allowInsecure = .off
        let back = try dict(o.forcing(try node("v", "vless", #"{"type":"vless","server":"a","server_port":1,"uuid":"u","network":"tcp","tls":{"enabled":true,"insecure":true}}"#)))
        XCTAssertNil(back["network"]); XCTAssertNil((back["tls"] as? [String: Any])?["insecure"])
    }

    func testTheOptionsAreStoredWithTheSubscription() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try Store(path: dir.appendingPathComponent("db.sqlite").path)
        let (sub, _) = try s.addTunnels([StoreTunnel(id: 0, name: "A", kind: "vless", sha: String(repeating: "a", count: 64), remotes: ["a:1"])], subscription: "P")
        XCTAssertEqual(try s.subscriptions().first?.options, SubscriptionOptions(), "a new subscription changes nothing")
        let o = SubscriptionOptions(userAgent: "clash", maxServers: 30, include: "de", exclude: "x", udpRelay: .off, allowInsecure: .on, tcpFastOpen: .off)
        try s.setSubscriptionOptions(try XCTUnwrap(sub).id, o)
        XCTAssertEqual(try s.subscriptions().first?.options, o)
        // A family emoji is one letter but seven code points: 200 of them are 1400, and the column allows 200.
        try s.setSubscriptionOptions(sub!.id, SubscriptionOptions(userAgent: String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", count: 200)))
        XCTAssertEqual(try s.subscriptions().first?.options.userAgent.unicodeScalars.count, 200, "cut to what the column allows, not refused")
        try s.setSubscriptionOptions(sub!.id, o)
        XCTAssertThrowsError(try s.setSubscriptionOptions(sub!.id, SubscriptionOptions(include: "(")))
        XCTAssertEqual(try s.subscriptions().first?.options, o, "a bad filter stores nothing")
    }
}
