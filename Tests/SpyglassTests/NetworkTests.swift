import XCTest
@testable import Spyglass

final class NetworkTests: XCTestCase {
    /// 1.2 crashed here: the total went backwards, wrapped to almost 2^64, and Int64() trapped.
    func testRateSurvivesHugeAndInvalidValues() {
        for v in [Double(UInt64.max) / 2, .infinity, -.infinity, .nan, -1] {
            XCTAssertTrue(SystemStats.rate(v).hasSuffix("/s"))
        }
    }

    private let t0 = Date(timeIntervalSince1970: 0), t2 = Date(timeIntervalSince1970: 2)

    func testNormalTraffic() {
        var c = NetworkCounters()
        XCTAssertTrue(c.rates(["en0": (100, 50)], at: t0) == (0, 0))
        XCTAssertTrue(c.rates(["en0": (2100, 1050)], at: t2) == (1000, 500))
    }
    func testCounterRollsOverAt4GB() {
        var c = NetworkCounters()
        _ = c.rates(["en0": (UInt32.max - 999, 0)], at: t0)
        XCTAssertTrue(c.rates(["en0": (1000, 0)], at: t2) == (1000, 0))
    }
    func testInterfaceDisappearsAndComesBack() {
        var c = NetworkCounters()
        _ = c.rates(["en0": (100, 100), "utun4": (9_000_000, 9_000_000)], at: t0)
        XCTAssertTrue(c.rates(["en0": (300, 300)], at: t2) == (100, 100))
        XCTAssertTrue(c.rates(["en0": (300, 300), "utun4": (5_000, 5_000)], at: t2.addingTimeInterval(2)) == (0, 0))
    }
    func testInterfaceResetIsNotTraffic() {
        XCTAssertEqual(NetworkCounters.delta(from: 9_000_000, to: 10), 0)
    }
    func testLiveReadingsFromSeveralThreads() {
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            let n = SystemStats.network(), c = SystemStats.cpu()
            XCTAssertTrue(n.0 >= 0 && n.0 < 1e12 && n.1 >= 0 && n.1 < 1e12)
            XCTAssertTrue((0...1).contains(c))
        }
    }
}
