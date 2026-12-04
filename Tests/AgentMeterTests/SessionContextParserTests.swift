import XCTest
@testable import AgentMeter

final class SessionContextParserTests: XCTestCase {
    private func feed(_ parser: inout AntigravitySessionParser, _ text: String) {
        parser.consume(line: Data(text.utf8))
    }

    func testAdditiveCountsAndMissingValues() {
        var parser = AntigravitySessionParser()
        feed(&parser, #"{"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:00Z","model":"gemini-4-high","input_tokens":200,"cache_read_tokens":800,"output_tokens":3,"content":"private","tool_calls":[{"name":"other","args":{"secret":"private"}}]}"#)
        XCTAssertEqual(parser.state.lastRequest?.contextTokens, 1000)
        XCTAssertEqual(parser.state.lastRequest?.reuseRatio, 0.8)
        XCTAssertEqual(parser.state.lastRequest?.model, "gemini-4")
        XCTAssertEqual(parser.state.lastRequest?.effort, "high")
        for invalid in ["true", "1.5", "-1", "9223372036854775808", "null", "\"7\""] {
            feed(&parser, "{\"type\":\"PLANNER_RESPONSE\",\"input_tokens\":\(invalid),\"cache_read_tokens\":0}")
            XCTAssertNil(parser.state.lastRequest?.contextTokens, invalid)
            XCTAssertEqual(parser.state.invalidationReason, .missingTelemetry)
        }
        feed(&parser, #"{"type":"PLANNER_RESPONSE","input_tokens":9223372036854775807,"cache_read_tokens":1}"#)
        XCTAssertNil(parser.state.lastRequest?.contextTokens)
    }

    func testTransitionsAndIncomplete() {
        var p = AntigravitySessionParser()
        let base = #"{"type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-01-01T00:00:00Z","model":"a-high","input_tokens":10,"cache_read_tokens":0}"#
        feed(&p, base)
        XCTAssertNil(p.state.invalidationReason)
        feed(&p, #"{"type":"CHECKPOINT","status":"RUNNING"}"#)
        XCTAssertNil(p.state.invalidationReason)
        feed(&p, #"{"type":"CHECKPOINT","status":"DONE"}"#)
        XCTAssertEqual(p.state.invalidationReason, .checkpoint)
        feed(&p, base)
        XCTAssertNil(p.state.invalidationReason)
        feed(&p, base.replacingOccurrences(of: "a-high", with: "a-low"))
        XCTAssertEqual(p.state.invalidationReason, .effortChanged)
        feed(&p, base.replacingOccurrences(of: "a-high", with: "b-low"))
        XCTAssertEqual(p.state.invalidationReason, .modelChanged)
        feed(&p, #"{"type":"PLANNER_RESPONSE","status":"ERROR"}"#)
        XCTAssertEqual(p.state.invalidationReason, .incompleteRequest)
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:01Z","model":"b-low","input_tokens":10,"cache_read_tokens":0,"tool_calls":[{"name":"exit_plan_mode","args":{"content":"ignored"}}]}"#)
        XCTAssertEqual(p.state.invalidationReason, .phaseChanged)
        feed(&p, base)
        XCTAssertEqual(p.state.lastRequest?.phase, .execution)
        p.reset()
        XCTAssertNil(p.state.lastRequest)
    }

    func testIncompleteAndMalformedRecordsInvalidateWithoutReplacingCompletedRequest() {
        var p = AntigravitySessionParser()
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:00Z","model":"a","input_tokens":10,"cache_read_tokens":0}"#)
        let completed = p.state.lastRequest
        feed(&p, #"{"type":"PLANNER_RESPONSE","input_tokens":0,"cache_read_tokens":0}"#)
        XCTAssertEqual(p.state.lastRequest, completed)
        XCTAssertEqual(p.state.invalidationReason, .incompleteRequest)
        feed(&p, #"{"type":"PLANNER_RESPONSE","status":"RUNNING"}"#)
        XCTAssertEqual(p.state.lastRequest, completed)
        feed(&p, "{")
        XCTAssertEqual(p.state.invalidationReason, .missingTelemetry)
        feed(&p, #"{"type":false}"#)
        XCTAssertEqual(p.state.invalidationReason, .missingTelemetry)
        feed(&p, #"{"type":"OTHER","content":"not retained"}"#)
        XCTAssertEqual(p.state.lastRequest, completed)
    }

    func testMissingAndBackwardsDatesAndOptionalOutput() {
        var p = AntigravitySessionParser()
        feed(&p, #"{"type":"PLANNER_RESPONSE","model":"a","input_tokens":1,"cache_read_tokens":0}"#)
        XCTAssertNil(p.state.lastRequest?.outputTokens)
        XCTAssertEqual(p.state.invalidationReason, .missingIdentity)
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"bad","model":"a","input_tokens":1,"cache_read_tokens":0}"#)
        XCTAssertEqual(p.state.invalidationReason, .missingIdentity)
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:02Z","model":"a","input_tokens":1,"cache_read_tokens":0}"#)
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:01Z","model":"a","input_tokens":1,"cache_read_tokens":0}"#)
        XCTAssertEqual(p.state.invalidationReason, .clockInvalid)
    }

    func testExplicitInputAfterExecutionReturnsToPlanning() {
        var p = AntigravitySessionParser()
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:00Z","model":"a","input_tokens":1,"cache_read_tokens":0,"tool_calls":[{"name":"exit_plan_mode"}]}"#)
        feed(&p, #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"secret"}"#)
        XCTAssertEqual(p.state.invalidationReason, .phaseChanged)
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:01Z","model":"a","input_tokens":1,"cache_read_tokens":0}"#)
        XCTAssertEqual(p.state.lastRequest?.phase, .planning)
        XCTAssertNil(p.state.invalidationReason)
    }

    func testStatuslessCheckpointAndUserInputVariants() {
        for input in [#"{"type":"USER_INPUT"}"#, #"{"type":"OTHER","source":"USER_EXPLICIT"}"#] {
            var p = AntigravitySessionParser()
            feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:00Z","model":"a-xlow","input_tokens":1,"cache_read_tokens":0,"tool_calls":[{"name":"exit_plan_mode"}]}"#)
            feed(&p, input)
            XCTAssertEqual(p.state.invalidationReason, .phaseChanged)
            feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:01Z","model":"a-minimal","input_tokens":1,"cache_read_tokens":0}"#)
            XCTAssertEqual(p.state.lastRequest?.phase, .planning)
            XCTAssertEqual(p.state.lastRequest?.effort, "minimal")
            feed(&p, #"{"type":"CHECKPOINT","output_tokens":7}"#)
            XCTAssertEqual(p.state.invalidationReason, .checkpoint)
        }
    }

    func testBackwardsTimeSurvivesPhaseResetAndBareResponseRetainsMeasurement() {
        var p = AntigravitySessionParser()
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:30Z","model":"a-high","input_tokens":10,"cache_read_tokens":0}"#)
        let completed = p.state.lastRequest
        feed(&p, #"{"type":"PLANNER_RESPONSE"}"#)
        XCTAssertEqual(p.state.lastRequest, completed)
        feed(&p, #"{"type":"CHECKPOINT","output_tokens":7}"#)
        feed(&p, #"{"type":"PLANNER_RESPONSE","created_at":"2026-01-01T00:00:10Z","model":"a-high","input_tokens":10,"cache_read_tokens":0,"tool_calls":[{"name":"exit_plan_mode"}]}"#)
        XCTAssertEqual(p.state.invalidationReason, .clockInvalid)
    }
}
