import XCTest
@testable import AgentMeter

final class SessionContextPresentationTests: XCTestCase {
    func testUnknownAndZeroCountsAreDistinct() {
        XCTAssertEqual(SessionContextPresentation.count(nil), L("Unavailable"))
        XCTAssertEqual(SessionContextPresentation.count(0), "0")
    }

    func testPredictionLabelsAndReasonsRemainDistinct() {
        XCTAssertNotEqual(SessionContextPresentation.prediction(.likelyWarm), SessionContextPresentation.prediction(.unknown))
        XCTAssertNotEqual(SessionContextPresentation.prediction(.reset), SessionContextPresentation.prediction(.likelyCold))
        let reset = SessionCachePrediction(kind: .reset, remainingSeconds: nil, reason: .modelChanged)
        let recovered = SessionCachePrediction(kind: .likelyWarm, remainingSeconds: 60, reason: .priorTTL)
        XCTAssertEqual(SessionContextPresentation.blocker(reset, availability: .ready), L("Model changed"))
        XCTAssertNil(SessionContextPresentation.blocker(recovered, availability: .ready))
    }

    func testActiveBlockersAreDistinctFromLastRequestMeasurements() {
        let date = Date(timeIntervalSinceReferenceDate: 1000)
        let request = SessionRequestMeasurement(contextTokens: 120_000, newInputTokens: 2400, cacheReadTokens: 117_600,
            outputTokens: 48, reuseRatio: 0.98, observedAt: date, model: "example-model", effort: "high", phase: .execution)
        let summary = SessionContextPresentation.measurement(request, now: date.addingTimeInterval(60), compact: true)
        XCTAssertTrue(summary.contains(SessionContextPresentation.percent(0.98)))
        XCTAssertTrue(summary.contains(120_000.formatted(.number.notation(.compactName))))
        XCTAssertFalse(summary.contains("example-model"))
        let reasons: [(SessionPredictionReason, String)] = [
            (.partialHistory, L("Limited history. Waiting for a new completed request.")),
            (.incompleteRequest, L("A request record is incomplete.")),
            (.missingTelemetry, L("Request token counts are unavailable.")),
            (.missingIdentity, L("Missing model or request time")),
            (.sourceStale, L("Source check is stale")),
        ]
        for (reason, copy) in reasons {
            let prediction = SessionCachePrediction(kind: .unknown, remainingSeconds: nil, reason: reason)
            XCTAssertEqual(SessionContextPresentation.blocker(prediction, availability: .ready), copy)
            XCTAssertEqual(SessionContextPresentation.blocker(prediction, availability: .unavailable),
                           L("Selected session unavailable."))
        }
    }

    func testSourceLabelsDoNotExposePath() {
        let source = SessionContextSource(rootURL: URL(fileURLWithPath: "/private/example"), kind: .t3Profile, number: 2)
        let label = SessionContextPresentation.source(source)
        XCTAssertFalse(label.contains(source.rootPath))
        XCTAssertFalse(label.contains(source.id))
        XCTAssertTrue(label.contains("2"))
        var renamed = source
        renamed.nickname = "  Example profile  "
        XCTAssertEqual(SessionContextPresentation.source(renamed), "Example profile")
    }

    func testSessionContextStringsHaveEnglishAndSpanishTranslations() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let catalogURL = root.appendingPathComponent("Sources/AgentMeter/Resources/Localizable.xcstrings")
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let expression = try NSRegularExpression(pattern: #"L\(\"([^\"]+)\"\)"#)
        for file in ["SessionContextSection.swift", "SessionContextSettings.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent("Sources/AgentMeter/\(file)"), encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            for match in expression.matches(in: source, range: range) {
                let key = String(source[Range(match.range(at: 1), in: source)!])
                let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
                let locales = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
                for locale in ["en", "es"] { XCTAssertNotNil(locales[locale], "\(key): \(locale)") }
            }
        }
    }
}
