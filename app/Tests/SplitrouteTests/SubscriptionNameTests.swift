import XCTest
@testable import Splitroute

final class SubscriptionNameTests: XCTestCase {
    func testTheProviderNameComesFromTheHeaders() {
        XCTAssertEqual(Fetch.title(from: ["profile-title": "My Provider"]), "My Provider")
        XCTAssertEqual(Fetch.title(from: ["profile-title": "My%20Provider%20%F0%9F%87%A9%F0%9F%87%AA"]), "My Provider 🇩🇪")
        XCTAssertEqual(Fetch.title(from: ["profile-title": "base64:" + Data("Provider ✓".utf8).base64EncodedString()]), "Provider ✓")
        XCTAssertEqual(Fetch.title(from: ["profile-title": "base64:" + Data("No padding".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")]), "No padding")
        XCTAssertNil(Fetch.title(from: ["profile-title": "base64:!!!"]), "a bad encoding is no name, not garbage")
        XCTAssertEqual(Fetch.title(from: ["content-disposition": "attachment; filename=\"Fast Net.yaml\""]), "Fast Net")
        XCTAssertEqual(Fetch.title(from: ["content-disposition": "attachment; filename*=UTF-8''Caf%C3%A9.txt"]), "Café")
        XCTAssertEqual(Fetch.title(from: ["profile-title": "A", "content-disposition": "attachment; filename=b.txt"]), "A", "the title beats the file name")
        XCTAssertNil(Fetch.title(from: [:]))
        XCTAssertNil(Fetch.title(from: ["profile-title": "   "]))
        XCTAssertNil(Fetch.title(from: ["content-disposition": "inline"]))
    }

    func testABlankServerHasItsTypeAndTheUsualPort() {
        XCTAssertEqual(ServerForm.blank("vless")["server_port"] as? Int, 443)
        XCTAssertNil(ServerForm.blank("vless")["tls"], "no security until the person turns it on")
        XCTAssertEqual(ServerForm.blank("socks")["server_port"] as? Int, 1080)
        XCTAssertNil(ServerForm.blank("socks")["tls"])
        XCTAssertEqual(ServerForm.bool(ServerForm.blank("hysteria2"), ["tls", "enabled"]), true)
        let wg = ServerForm.blank("wireguard")
        XCTAssertNil(wg["server_port"])
        XCTAssertEqual(ServerForm.value(wg, ["peers", "0", "port"]) as? Int, 51820)
        for kind in ServerForm.order { XCTAssertEqual(ServerForm.blank(kind)["type"] as? String, kind) }
    }
}
