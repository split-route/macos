import XCTest
@testable import Splitroute

final class RelativeTimeTests: XCTestCase {
    func testAMomentEitherWayIsJustNow() {
        let now = Date()
        XCTAssertEqual(relative(now, now: now), "just now")
        XCTAssertEqual(relative(now.addingTimeInterval(1), now: now), "just now", "never \"in 0 seconds\"")
        XCTAssertEqual(relative(now.addingTimeInterval(-3), now: now), "just now")
        XCTAssertNotEqual(relative(now.addingTimeInterval(-3600), now: now), "just now")
    }
}
