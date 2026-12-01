import XCTest
@testable import AgentMeter

final class UsagePaceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    func testDeadbandIncludesBothFivePointBoundaries() {
        XCTAssertEqual(pace(used: 44.99, elapsed: 500)?.status, .under)
        XCTAssertEqual(pace(used: 45, elapsed: 500)?.status, .on)
        XCTAssertEqual(pace(used: 55, elapsed: 500)?.status, .on)
        XCTAssertEqual(pace(used: 55.01, elapsed: 500)?.status, .ahead)
    }

    func testMarkerTracksExpectedUsageInEitherCountDirection() throws {
        let result = try XCTUnwrap(pace(used: 10, elapsed: 250))
        XCTAssertEqual(result.expectedUsedPercent, 25)
        XCTAssertEqual(result.markerFraction(direction: .used), 0.25)
        XCTAssertEqual(result.markerFraction(direction: .remaining), 0.75)
    }

    func testProjectionEstimatesLimitOnlyBeforeReset() throws {
        let ahead = try XCTUnwrap(pace(used: 80, elapsed: 500))
        XCTAssertEqual(ahead.projectedEndPercent, 160)
        XCTAssertEqual(ahead.projectedLimitAt, start.addingTimeInterval(625))

        let on = try XCTUnwrap(pace(used: 50, elapsed: 500))
        XCTAssertEqual(on.projectedEndPercent, 100)
        XCTAssertNil(on.projectedLimitAt)

        let under = try XCTUnwrap(pace(used: 14, elapsed: 500))
        XCTAssertEqual(under.projectedEndPercent, 28)
        XCTAssertNil(under.projectedLimitAt)
    }

    func testProjectionCanCrossLimitWithinPaceDeadband() throws {
        let result = try XCTUnwrap(pace(used: 52, elapsed: 500))
        let projectedLimit = try XCTUnwrap(result.projectedLimitAt)
        XCTAssertEqual(result.status, .on)
        XCTAssertEqual(result.projectedEndPercent, 104)
        XCTAssertEqual(projectedLimit.timeIntervalSince(start), 1000 * 50.0 / 52, accuracy: 0.001)
    }

    func testProjectionSampleFloorUsesEitherTimeOrElapsedFraction() throws {
        let early = try XCTUnwrap(pace(used: 10, elapsed: 299, duration: 24_000))
        XCTAssertEqual(early.status, .ahead)
        XCTAssertNil(early.projectedEndPercent)
        XCTAssertNil(early.projectedLimitAt)
        XCTAssertNotNil(pace(used: 10, elapsed: 300, duration: 24_000)?.projectedLimitAt)
        XCTAssertNil(pace(used: 10, elapsed: 19)?.projectedEndPercent)
        XCTAssertEqual(pace(used: 10, elapsed: 20)?.projectedEndPercent, 500)
    }

    func testNoProjectionWhenUnusedOrAlreadyAtLimit() throws {
        let unused = try XCTUnwrap(pace(used: 0, elapsed: 500))
        XCTAssertEqual(unused.status, .under)
        XCTAssertNil(unused.projectedEndPercent)

        let full = try XCTUnwrap(pace(used: 100, elapsed: 500))
        XCTAssertEqual(full.status, .ahead)
        XCTAssertNil(full.projectedEndPercent)
        XCTAssertNil(full.projectedLimitAt)
    }

    func testPaceNeedsAnActiveWindowWithOnePercentElapsed() {
        let reset = start.addingTimeInterval(1000)
        XCTAssertNil(UsageWindow(label: "Weekly", usedPercent: 50, resetsAt: reset).pace(at: start))
        XCTAssertNil(UsageWindow(label: "Weekly", usedPercent: 50, resetsAt: nil, windowDuration: 1000).pace(at: start))
        XCTAssertNil(pace(used: 20, elapsed: 0, duration: 0))
        XCTAssertNil(pace(used: 20, elapsed: 0, duration: -.infinity))
        XCTAssertNil(pace(used: .nan, elapsed: 500))
        XCTAssertNil(pace(used: 20, elapsed: -1))
        XCTAssertNil(pace(used: 20, elapsed: 9))
        XCTAssertNotNil(pace(used: 20, elapsed: 10))
        XCTAssertNil(pace(used: 20, elapsed: 1000))
        XCTAssertNil(pace(used: 20, elapsed: 1001))
    }

    private func pace(used: Double, elapsed: TimeInterval, duration: TimeInterval = 1000) -> UsagePace? {
        UsageWindow(
            label: "Weekly",
            usedPercent: used,
            resetsAt: start.addingTimeInterval(duration),
            windowDuration: duration
        ).pace(at: start.addingTimeInterval(elapsed))
    }
}
