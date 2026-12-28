import AgentMeterCoordinatorKit
import Foundation
import XCTest

final class CoordinatorReservationTests: XCTestCase {
    private var directory: URL!
    private var bindings: URL!
    private var snapshot: URL!
    private var ledger: URL!
    private var request: Data!
    private var instant = Date(timeIntervalSince1970: 1_767_268_800)

    override func setUpWithError() throws {
        let examples = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/coordinator")
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        bindings = examples.appendingPathComponent("bindings.json")
        snapshot = directory.appendingPathComponent("status.json")
        ledger = directory.appendingPathComponent("ledger")
        request = try Data(contentsOf: examples.appendingPathComponent("request.json"))
        try FileManager.default.copyItem(at: examples.appendingPathComponent("status.json"), to: snapshot)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    private func perform(
        _ command: String, body: Data? = nil, id: String? = nil, exit: Int32 = 0
    ) throws -> [String: Any] {
        var arguments = [command, "--json"]
        if command == "reserve" || command == "plan" {
            arguments += ["--bindings", bindings.path, "--request", "-"]
        }
        if let id { arguments += ["--id", id] }
        let inputURL = directory.appendingPathComponent("stdin")
        try (body ?? request).write(to: inputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        defer { try? input.close() }
        let result = CoordinatorCommand.run(arguments: arguments, input: input, snapshotURL: snapshot,
                                            ledgerDirectory: ledger, now: { [instant] in instant })
        XCTAssertEqual(result.exitCode, exit, result.stderr ?? "")
        XCTAssertNil(exit == 0 ? result.stderr : result.stdout)
        let json = try XCTUnwrap(result.stdout ?? result.stderr)
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(output["coordinatorVersion"] as? Int, 1)
        return output
    }

    private func rows(_ result: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(result["reservations"] as? [[String: Any]])
    }

    func testInspectionPreviewAndInvalidInputDoNotCreateState() throws {
        XCTAssertTrue(try rows(perform("reservations")).isEmpty)
        XCTAssertNil(try perform("plan")["reservations"])
        _ = try perform("reserve", body: Data("{}".utf8), exit: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
    }

    func testHoldBlocksPreviewAndSecondReservationUntilExplicitRelease() throws {
        let result = try perform("reserve")
        XCTAssertEqual(result["dryRun"] as? Bool, false)
        let held = try rows(result)
        XCTAssertEqual(held.count, 1)
        XCTAssertEqual(held.first?["jobId"] as? String, "j2")
        let id = try XCTUnwrap(held.first?["id"] as? String)
        let conflict = try perform("reserve", exit: 1)
        XCTAssertEqual((conflict["error"] as? [String: String])?["code"], "reservation_job_conflict")
        let other = Data(String(decoding: request, as: UTF8.self).replacingOccurrences(of: "j2", with: "j3").utf8)
        for command in ["plan", "reserve"] {
            let blocked = try perform(command, body: other)
            XCTAssertEqual((blocked["targets"] as? [Any])?.count, 0)
            if command == "reserve" { XCTAssertTrue(try rows(blocked).isEmpty) }
        }
        XCTAssertEqual(try rows(perform("reservations")).count, 1)
        let released = try perform("release", id: id)
        XCTAssertEqual((released["released"] as? [String: Any])?["id"] as? String, id)
        XCTAssertEqual(try rows(perform("reserve", body: other)).first?["jobId"] as? String, "j3")
    }

    func testLostSnapshotAndExpiredAdviceDoNotReleaseOrRequireFreshDataToCancel() throws {
        let held = try rows(perform("reserve"))
        let id = try XCTUnwrap(held.first?["id"] as? String)
        instant.addTimeInterval(600)
        try FileManager.default.removeItem(at: snapshot)
        XCTAssertEqual(try rows(perform("reservations")).count, 1)
        _ = try perform("release", id: id)
        _ = try perform("release", id: id, exit: 2)
        XCTAssertTrue(try rows(perform("reservations")).isEmpty)
    }
}
