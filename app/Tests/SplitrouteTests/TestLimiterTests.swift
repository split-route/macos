import XCTest
@testable import Splitroute

final class TestLimiterTests: XCTestCase {
    func testNoMoreThanTheLimitRunsAtOnce() async {
        let limiter = TestLimiter(2)
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    await limiter.acquire()
                    await counter.enter()
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    await counter.leave()
                    await limiter.release()
                }
            }
        }
        let peak = await counter.peak
        XCTAssertLessThanOrEqual(peak, 2)
        XCTAssertEqual(peak, 2, "and it does run two at a time")
    }
}

private actor Counter {
    private var now = 0
    private(set) var peak = 0
    func enter() { now += 1; peak = max(peak, now) }
    func leave() { now -= 1 }
}
