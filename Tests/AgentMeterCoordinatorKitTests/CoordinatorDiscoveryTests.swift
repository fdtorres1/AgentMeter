@testable import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import XCTest

final class CoordinatorDiscoveryTests: XCTestCase {
    private typealias Object = [String: Any]
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var examples: URL { root.appendingPathComponent("docs/coordinator") }
    private var directory: URL!
    private var ledger: URL { directory.appendingPathComponent("ledger") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    private func json(_ text: String?) throws -> Object {
        let data = Data(try XCTUnwrap(text).utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
    }

    func testDiscoveryWithBlockingStdinAndNoState() throws {
        let pipe = Pipe()
        let done = expectation(description: "discovery finished before EOF")
        let missing = directory.appendingPathComponent("missing")
        let ledger = self.ledger
        DispatchQueue.global().async {
            defer { done.fulfill() }
            func run(_ args: [String]) -> CoordinatorCommand.Result {
                CoordinatorCommand.run(arguments: args, input: pipe.fileHandleForReading,
                                       snapshotURL: missing, ledgerDirectory: ledger) {
                    XCTFail("Discovery should never evaluate usage")
                    return .distantPast
                }
            }
            let capabilities = run(["capabilities", "--json"])
            XCTAssertEqual(capabilities.exitCode, 0)
            XCTAssertNil(capabilities.stderr)
            XCTAssertEqual(capabilities.stdout, run(["capabilities", "--json"]).stdout)
            for schema in CoordinatorSchema.allCases {
                let result = run(["schema", schema.rawValue])
                XCTAssertEqual(result.exitCode, 0)
                XCTAssertNil(result.stderr)
                XCTAssertEqual(Data(((result.stdout ?? "") + "\n").utf8), Data(schema.document.utf8))
            }
            for args in [
                ["capabilities"], ["capabilities", "--json", "--json"], ["capabilities", "--help"],
                ["capabilities", "--json=true"], ["capabilities", "--json", "--request", "-"],
                ["schema"], ["schema", ""], ["schema", "-"], ["schema", "--json"], ["schema", "unknown"],
                ["schema", "Bindings"], ["schema", "bindings.schema.json"], ["schema", "../bindings"],
                ["schema", "/private/sensitive"], ["schema", "bindings", "--json"],
                ["schema", "bindings", "error"], ["schema", "--request", "-"]
            ] {
                let result = run(args)
                XCTAssertEqual(result.exitCode, 1, "\(args)")
                XCTAssertNil(result.stdout)
                XCTAssertEqual(result.stderr, #"{"coordinatorVersion":1,"error":{"code":"invalid_arguments"}}"#)
            }
        }
        wait(for: [done], timeout: 5)
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testCanonicalBytesAndManifest() throws {
        let folders = [examples.appendingPathComponent("schemas"), root.appendingPathComponent("docs/schemas")]
        var names = [String]()
        for folder in folders {
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path)
                where file.hasSuffix(".schema.json") {
                let name = String(file.dropLast(".schema.json".count))
                names.append(name)
                let schema = try XCTUnwrap(CoordinatorSchema(rawValue: name))
                let bytes = try Data(contentsOf: folder.appendingPathComponent(file))
                XCTAssertEqual(bytes.last, 10)
                XCTAssertEqual(Data(schema.document.utf8), bytes, "Run python3 scripts/embed-cli-docs.py")
                XCTAssertEqual(try json(schema.document)["$schema"] as? String,
                               "https://json-schema.org/draft/2020-12/schema")
            }
        }
        XCTAssertEqual(names.sorted(), CoordinatorSchema.allCases.map(\.rawValue))
        let manifest = try json(CoordinatorCapabilities.render())
        XCTAssertEqual(manifest["cliVersion"] as? String, "dev")
        XCTAssertEqual(manifest["schemas"] as? [String], names.sorted())
        let versions = try XCTUnwrap(manifest["schemaVersions"] as? [String: Int])
        XCTAssertEqual(versions, Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }))
        let fields = try XCTUnwrap(json(CoordinatorSchema.capabilities.document)["properties"] as? [String: Object])
        XCTAssertEqual(Set(fields.keys), Set(manifest.keys))
        for (key, field) in fields where key != "cliVersion" {
            XCTAssertEqual(manifest[key] as? NSObject, field["const"] as? NSObject, key)
        }
        let codes = try XCTUnwrap(manifest["errorExitCodes"] as? [String: Int])
        let envelope = try XCTUnwrap(json(CoordinatorSchema.error.document)["properties"] as? [String: Object])
        let error = try XCTUnwrap(envelope["error"]?["properties"] as? [String: Object])
        XCTAssertEqual(error["code"]?["enum"] as? [String], codes.keys.sorted())
        XCTAssertEqual(Set(codes.values), [1, 2, 5])
    }

    // Run the advertised vectors against only the repository examples, fixed
    // time and an injected private ledger. Never send writes to an installed CLI.
    func testAdvertisedCommandsAndResponseFixtures() throws {
        let manifest = try json(CoordinatorCapabilities.render())
        let commands = try XCTUnwrap(manifest["commands"] as? [String: [Object]])
        let aliases = ["--help", "-h", "--version", "-V"]
        let order = aliases + ["capabilities", "schema", "mcp", "routes discover", "preferences generate",
                               "preferences example", "preferences validate", "plan", "reserve",
                               "reservations", "release", "reconcile"]
        XCTAssertEqual(Set(commands.keys), Set(order))
        var fixtures = [String: [Object]]()
        var held = [String]()
        let otherLedger = directory.appendingPathComponent("other")
        let snapshot = examples.appendingPathComponent("status.json")
        let input = directory.appendingPathComponent("input")
        let inputs = ["t3-catalog": "t3-capabilities", "t3-verification": "t3-verified",
                      "workload-request": "request"]
        func file(_ schema: String) -> URL {
            examples.appendingPathComponent((inputs[schema] ?? schema) + ".json")
        }
        func run(_ args: [String], _ body: Data, status: URL) throws -> CoordinatorCommand.Result {
            try body.write(to: input)
            let handle = try FileHandle(forReadingFrom: input)
            defer { try? handle.close() }
            var clock = ObservationWaitClock()
            var instant = ContinuousClock.now
            clock.instant = { instant }
            clock.sleep = { instant += $0 }
            let second = args.first == "reconcile" || (args.first == "reserve" && !held.isEmpty)
            return CoordinatorCommand.run(arguments: args, input: handle, snapshotURL: status,
                                          ledgerDirectory: second ? otherLedger : ledger, waitClock: clock) {
                Date(timeIntervalSince1970: 1_767_268_800)
            }
        }
        for command in order {
            for form in try XCTUnwrap(commands[command]) {
                let args = try XCTUnwrap(form["args"] as? [String])
                let optional = form["optional"] as? [[String]] ?? []
                let files = form["files"] as? [String: String] ?? [:]
                let output = try XCTUnwrap(form["stdout"] as? String)
                let writes = ["reserve", "release"].contains(command) || args.contains("--apply")
                XCTAssertEqual(form["readOnly"] as? Bool, !writes)
                XCTAssertEqual(form["requiresSnapshot"] as? Bool, ["plan", "reserve"].contains(command))
                var arguments = command.components(separatedBy: " ")
                for token in args + optional.flatMap({ $0 }) {
                    switch token {
                    case "<name>": arguments.append("error")
                    case "<id>": arguments.append(try XCTUnwrap(held.first))
                    case "<seconds>": arguments.append("1")
                    case "<file>":
                        let schema = try XCTUnwrap(files[try XCTUnwrap(arguments.last)])
                        arguments.append(file(schema).path)
                    default: arguments.append(token)
                    }
                }
                var body = Data()
                if command == "mcp" {
                    XCTAssertEqual(form["stdin"] as? String, "mcp-stdio")
                    XCTAssertEqual(output, "mcp-stdio")
                    XCTAssertEqual(form["protocolVersions"] as? [String], MCPServer.versions)
                    XCTAssertEqual(form["maxLineBytes"] as? Int, MCPServer.maxLineBytes)
                    let tools = try XCTUnwrap(form["tools"] as? Object)
                    XCTAssertEqual(Set(tools.keys), Set(MCPTools.names))
                    XCTAssertEqual(form["ledger"] as? String, args.isEmpty ? "none" : "inspect")
                    // EOF exits immediately. MCPServerTests drives a live pipe.
                    let result = try run(arguments, body, status: snapshot)
                    XCTAssertEqual(result.exitCode, 0)
                    XCTAssertNil(result.stdout)
                    XCTAssertNil(result.stderr)
                    continue
                }
                if let schema = form["stdin"] as? String {
                    body = try Data(contentsOf: file(schema))
                    if schema == "outcomes" {
                        let id = try XCTUnwrap(held.last)
                        body = Data(#"{"outcomesVersion":1,"outcomes":[{"jobId":"j2","reservationId":"\#(id)","outcome":"completed"}]}"#.utf8)
                    }
                }
                let result = try run(arguments, body, status: snapshot)
                XCTAssertEqual(result.exitCode, 0, "\(arguments) \(result.stderr ?? "")")
                XCTAssertNil(result.stderr)
                if output == "text" || output == "json-schema" { continue }
                let response = try json(result.stdout)
                fixtures[output, default: []].append(response)
                XCTAssertEqual(response["dryRun"] as? Bool, form["dryRun"] as? Bool)
                if command == "reserve" {
                    let rows = try XCTUnwrap(response["reservations"] as? [Object])
                    held.append(try XCTUnwrap(rows.first?["id"] as? String))
                }
                if command == "reconcile" {
                    XCTAssertEqual(response["results"] as? [String], [writes ? "released" : "would_release"])
                }
            }
        }
        XCTAssertTrue(try ReservationLedger(directory: ledger).reservations().isEmpty)
        XCTAssertTrue(try ReservationLedger(directory: otherLedger).reservations().isEmpty)
        let badVersion = Data(#"{"outcomesVersion":2,"outcomes":[]}"#.utf8)
        let plan = ["plan", "--bindings", file("bindings").path, "--request", "-", "--json"]
        let exhausted = directory.appendingPathComponent("exhausted.json")
        let text = try String(contentsOf: snapshot, encoding: .utf8)
        try text.replacingOccurrences(of: #""usedPercent": 40"#, with: #""usedPercent": 100"#)
            .write(to: exhausted, atomically: true, encoding: .utf8)
        let deferred = try run(plan, Data(contentsOf: file("workload-request")), status: exhausted)
        XCTAssertTrue(try XCTUnwrap(deferred.stdout).contains("recheckAfter"))
        fixtures["planning-response", default: []].append(try json(deferred.stdout))
        let limited = try run(plan, Data(contentsOf: file("workload-request")), status: file("status-total-limit"))
        XCTAssertTrue(try XCTUnwrap(limited.stdout).contains("total_slots_full"))
        fixtures["planning-response", default: []].append(try json(limited.stdout))
        let missing = directory.appendingPathComponent("missing")
        let failures = [
            try run(["schema", "missing"], Data(), status: missing),
            try run(plan, Data(contentsOf: file("workload-request")), status: missing),
            try run(["reconcile", "--json", "--request", "-"], badVersion, status: missing)
        ]
        let codes = try XCTUnwrap(manifest["errorExitCodes"] as? [String: Int])
        XCTAssertEqual(failures.map(\.exitCode), [1, 2, 5])
        for failure in failures {
            XCTAssertNil(failure.stdout)
            let response = try json(failure.stderr)
            let code = try XCTUnwrap((response["error"] as? [String: String])?["code"])
            XCTAssertEqual(codes[code], Int(failure.exitCode))
            fixtures["error", default: []].append(response)
        }
        if ProcessInfo.processInfo.environment["AGENTMETER_SCHEMA_CHECK"] == "1" {
            let path = directory.appendingPathComponent("fixtures.json")
            try JSONSerialization.data(withJSONObject: fixtures).write(to: path)
            let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
                .appendingPathComponent("agentmeter-coordinator")
            for (mode, url) in [("--fixtures", path), ("--helper", helper)] {
                let child = Process()
                child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                child.arguments = ["node", root.appendingPathComponent("scripts/check-coordinator-schemas.cjs").path,
                                   mode, url.path]
                try child.run()
                child.waitUntilExit()
                XCTAssertEqual(child.terminationStatus, 0, mode)
            }
        }
    }
}
