import XCTest
@testable import AgentMeter

final class SessionCachePredictionTests: XCTestCase {
    func testPredictionUsesClockAndFreshnessWithoutChangingMeasurement() {
        var p = AntigravitySessionParser()
        p.consume(line: Data(#"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:00Z","model":"test-high","input_tokens":100,"cache_read_tokens":0}"#.utf8))
        let start = ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z")!
        func predict(_ seconds: TimeInterval, checked: Date?) -> SessionCachePrediction {
            .evaluate(state: p.state, now: start.addingTimeInterval(seconds), lastCheckedAt: checked, ttl: 300)
        }
        XCTAssertEqual(predict(0, checked: start).kind, .likelyWarm)
        XCTAssertEqual(predict(240, checked: start.addingTimeInterval(240)).kind, .expiring)
        XCTAssertEqual(predict(300, checked: start.addingTimeInterval(300)).kind, .likelyCold)
        XCTAssertEqual(predict(301, checked: start).reason, .sourceStale)
        XCTAssertEqual(predict(-1, checked: start).reason, .clockInvalid)
        XCTAssertEqual(predict(0, checked: nil).reason, .sourceUnavailable)
        XCTAssertEqual(p.state.lastRequest?.reuseRatio, 0)
    }

    func testEmptyStateInvalidTTLAndFutureRequest() {
        let now = Date(timeIntervalSince1970: 0)
        let empty = SessionTranscriptState()
        XCTAssertEqual(SessionCachePrediction.evaluate(state: empty, now: now, lastCheckedAt: now).reason, .noRequest)
        XCTAssertEqual(SessionCachePrediction.evaluate(state: empty, now: now, lastCheckedAt: now, ttl: 0).reason, .invalidTTL)
        var p = AntigravitySessionParser()
        p.consume(line: Data(#"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:00Z","model":"a","input_tokens":1,"cache_read_tokens":0}"#.utf8))
        XCTAssertEqual(SessionCachePrediction.evaluate(state: p.state, now: now, lastCheckedAt: now).reason, .clockInvalid)
    }
}
