import XCTest
import AgentMeterStatusKit

final class RefreshReceiptTests: XCTestCase {
    func testOnlyTheRequestedReceiptCanReleaseWaiter() throws {
        let request = RefreshReceipt()
        let url = try XCTUnwrap(URL(string: request.urlString))
        XCTAssertEqual(RefreshReceipt(url: url), request)
        XCTAssertNil(RefreshReceipt(url: URL(string: "agentmeter://refresh")!))
        XCTAssertNil(RefreshReceipt(url: URL(string: "agentmeter://refresh?request=invalid")!))
        XCTAssertFalse(request.requestAndWait(timeout: 0.05) { _ in RefreshReceipt().acknowledge() })
        XCTAssertTrue(request.requestAndWait(timeout: 2) { _ in request.acknowledge() })
    }
}
