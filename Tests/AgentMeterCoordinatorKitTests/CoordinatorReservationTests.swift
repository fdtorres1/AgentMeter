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
        _ command: String, body: Data? = nil, id: String? = nil, apply: Bool = false, exit: Int32 = 0
    ) throws -> [String: Any] {
        var arguments = [command, "--json"]
        if command == "reserve" || command == "plan" {
            arguments += ["--bindings", bindings.path, "--request", "-"]
        }
        if let id { arguments += ["--id", id] }
        if command == "reconcile" { arguments += ["--request", "-"] }
        if apply { arguments += ["--apply"] }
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

    private func outcomes(_ reports: [(String, String, String)]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "outcomesVersion": 1,
            "outcomes": reports.map { ["jobId": $0.0, "reservationId": $0.1, "outcome": $0.2] }
        ])
    }

    private func fileIdentity() throws -> NSNumber {
        let path = ledger.appendingPathComponent("reservations.json").path
        return try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber)
    }

    private func reserveTwo() throws -> (String, String) {
        let queue = Data(String(decoding: request, as: UTF8.self)
            .replacingOccurrences(of: #""routes":"#, with: #""policy":{"maxConcurrentPerPool":2},"routes":"#).utf8)
        let held = try rows(perform("reserve", body: queue))
        let first = try XCTUnwrap(held.first { $0["jobId"] as? String == "j1" }?["id"] as? String)
        let second = try XCTUnwrap(held.first { $0["jobId"] as? String == "j2" }?["id"] as? String)
        return (first, second)
    }

    func testMixedBatchReleasesOnlyUncontestedMatches() throws {
        let (first, second) = try reserveTwo()
        let reports = try outcomes([("j1", first, "running"), ("j2", second, "completed"),
                                    ("j1", first, "cancelled"), ("j2", first, "completed")])
        let applied = try perform("reconcile", body: reports, apply: true)
        XCTAssertEqual(applied["results"] as? [String], ["conflict", "released", "conflict", "mismatch"])
        XCTAssertEqual(applied["releasedCount"] as? Int, 1)
        XCTAssertEqual(try rows(perform("reservations")).compactMap { $0["id"] as? String }, [first])
    }

    func testPreviewThenApplyConfirmedBatchOfflineAndReplayAfterReuse() throws {
        let (first, second) = try reserveTwo()
        let saved = try Data(contentsOf: snapshot)
        try FileManager.default.removeItem(at: snapshot)
        let reports = try outcomes([("j1", first, "completed"), ("j2", second, "cancelled"),
                                    ("j1", first, "completed")])
        let original = try fileIdentity()
        let preview = try perform("reconcile", body: reports)
        XCTAssertEqual(Set(preview.keys), ["coordinatorVersion", "dryRun", "results", "releasedCount"])
        XCTAssertEqual(preview["dryRun"] as? Bool, true)
        XCTAssertEqual(preview["results"] as? [String], ["would_release", "would_release", "duplicate"])
        XCTAssertEqual(preview["releasedCount"] as? Int, 0)
        XCTAssertEqual(try fileIdentity(), original)
        XCTAssertEqual(try rows(perform("reservations")).count, 2)
        let applied = try perform("reconcile", body: reports, apply: true)
        XCTAssertEqual(applied["dryRun"] as? Bool, false)
        XCTAssertEqual(applied["results"] as? [String], ["released", "released", "duplicate"])
        XCTAssertEqual(applied["releasedCount"] as? Int, 2)
        XCTAssertTrue(try rows(perform("reservations")).isEmpty)
        let empty = try fileIdentity()
        let replay = try perform("reconcile", body: reports, apply: true)
        XCTAssertEqual(replay["releasedCount"] as? Int, 0)
        XCTAssertEqual(replay["results"] as? [String], ["not_found", "not_found", "not_found"])
        XCTAssertEqual(try fileIdentity(), empty)
        try saved.write(to: snapshot)
        let new = try XCTUnwrap(rows(perform("reserve")).first?["id"] as? String)
        XCTAssertNotEqual(new, second)
        let stale = try perform("reconcile", body: reports, apply: true)
        XCTAssertEqual(stale["results"] as? [String], ["not_found", "mismatch", "not_found"])
        XCTAssertEqual(try rows(perform("reservations")).first?["id"] as? String, new)
        _ = try perform("release", id: new)
        XCTAssertEqual((try perform("plan")["targets"] as? [Any])?.count, 1)
    }

    func testUnconfirmedOrConflictingReportsPreserveExpiredHolds() throws {
        let id = try XCTUnwrap(rows(perform("reserve")).first?["id"] as? String)
        let original = try fileIdentity()
        instant.addTimeInterval(900)
        let other = UUID().uuidString
        for outcome in ["running", "unknown", "interrupted"] {
            let body = try outcomes([("j2", id, outcome), ("J2", id, "completed"),
                                     ("j2", other, "cancelled"), ("missing", other, "completed")])
            let result = try perform("reconcile", body: body, apply: true)
            XCTAssertEqual(result["results"] as? [String], [outcome, "mismatch", "mismatch", "not_found"])
            XCTAssertEqual(result["releasedCount"] as? Int, 0)
        }
        for outcome in ["running", "interrupted", "unknown", "cancelled"] {
            let body = try outcomes([("j2", id, "completed"), ("j2", id, outcome)])
            let result = try perform("reconcile", body: body, apply: true)
            XCTAssertEqual(result["results"] as? [String], ["conflict", "conflict"])
        }
        XCTAssertEqual(try fileIdentity(), original)
        XCTAssertEqual(try rows(perform("reservations")).first?["id"] as? String, id)
        let body = try outcomes([("j2", id, "cancelled")])
        XCTAssertEqual(try perform("reconcile", body: body, apply: true)["releasedCount"] as? Int, 1)
    }

    func testReconciliationRejectsAmbiguousRowsAndUnsafeStorageWithoutChangingAnything() throws {
        let id = try XCTUnwrap(rows(perform("reserve")).first?["id"] as? String)
        let original = try fileIdentity()
        let valid = try outcomes([("j2", id, "completed")])
        for invalid in [
            try outcomes([("j2", id, "completed"), ("j2", id, "timeout")]),
            try outcomes([("j2", id, "completed"), ("invalid job", id, "running")]),
            try outcomes([("j2", id, "completed"), ("j2", "invalid", "unknown")])
        ] {
            let result = try perform("reconcile", body: invalid, apply: true, exit: 1)
            XCTAssertEqual(result["error"] as? [String: String], ["code": "invalid_outcomes"])
        }
        let file = ledger.appendingPathComponent("reservations.json")
        let contents = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        for apply in [false, true] {
            let result = try perform("reconcile", body: valid, apply: apply, exit: 2)
            XCTAssertEqual(result["error"] as? [String: String], ["code": "reservation_unsafe_storage"])
        }
        XCTAssertEqual(try fileIdentity(), original)
        XCTAssertEqual(try Data(contentsOf: file), contents)
    }

    func testInspectionPreviewAndInvalidInputDoNotCreateState() throws {
        XCTAssertTrue(try rows(perform("reservations")).isEmpty)
        XCTAssertNil(try perform("plan")["reservations"])
        _ = try perform("reserve", body: Data("{}".utf8), exit: 1)
        let example = try Data(contentsOf: bindings.deletingLastPathComponent().appendingPathComponent("outcomes.json"))
        for apply in [false, true] {
            let result = try perform("reconcile", body: example, apply: apply)
            XCTAssertEqual(result["results"] as? [String], ["not_found", "not_found", "not_found"])
        }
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
