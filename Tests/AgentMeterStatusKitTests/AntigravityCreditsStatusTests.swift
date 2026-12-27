import AgentMeterStatusKit
import XCTest

final class AntigravityCreditsStatusTests: XCTestCase {
    func testSchemaV1CreditFixtureRoundTripsAndOlderFixtureStillDecodes() throws {
        let data = try fixture("schema-v1-antigravity-credits")
        let snapshot = try StatusJSON.decode(data)
        let provider = try XCTUnwrap(snapshot.providers.first)
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertEqual(provider.antigravityCredits?.remainingCredits, 0)
        XCTAssertEqual(provider.antigravityCredits?.asOf, provider.asOf?.addingTimeInterval(10))
        XCTAssertEqual(provider.windows.first?.usedPercent, 25)
        XCTAssertNil(provider.balance)

        let encoded = try StatusJSON.encode(snapshot)
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
        let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? NSDictionary)
        XCTAssertEqual(actual, expected)

        let olderSnapshot = try StatusJSON.decode(fixture("schema-v1-minimal"))
        XCTAssertEqual(olderSnapshot.schemaVersion, 1)
        let oldProvider = try XCTUnwrap(olderSnapshot.providers.first)
        XCTAssertNil(oldProvider.antigravityCredits)
        XCTAssertFalse(try StatusJSON.encodeString(olderSnapshot).contains("antigravityCredits"))
    }

    func testTextOutputShowsDistinctCreditValuesWithNoCurrency() throws {
        var snapshot = try StatusJSON.decode(fixture("schema-v1-antigravity-credits"))
        let asOf = try XCTUnwrap(snapshot.providers[0].antigravityCredits?.asOf)
        let cases: [(Double?, String)] = [
            (nil, "AI Premium credits: unavailable"),
            (0, "AI Premium credits: 0 remaining"),
            (2.75, "AI Premium credits: 2.75 remaining"),
            (1e-9, "AI Premium credits: 1e-09 remaining"),
        ]
        for (amount, expected) in cases {
            snapshot.providers[0].antigravityCredits = amount.map {
                AntigravityCreditsStatus(remainingCredits: $0, asOf: asOf)
            }
            let text = StatusTable.renderStatusTable(snapshot, now: snapshot.generatedAt)
            XCTAssertTrue(text.contains(expected), text)
            XCTAssertTrue(text.contains("Gemini (5h): 25% used"), text)
            XCTAssertEqual(text.contains("as of 2026-12-27T17:00:10Z"), amount != nil)
            XCTAssertFalse(text.contains("$"))
        }
    }

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }
}
