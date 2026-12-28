import AgentMeterStatusKit
import XCTest

final class CLIDiscoveryTests: XCTestCase {
    func testDiscoveryArguments() {
        XCTAssertEqual(CLIArgumentParser.parse(["capabilities"]), .success(.capabilities(json: false)))
        XCTAssertEqual(CLIArgumentParser.parse(["capabilities", "--json"]), .success(.capabilities(json: true)))
        XCTAssertEqual(CLIArgumentParser.parse(["schema", "recommendation"]), .success(.schema(.recommendation)))
        XCTAssertEqual(CLIArgumentParser.parse(["schema", "workload-request"]), .success(.schema(.workloadRequest)))
        XCTAssertEqual(CLIArgumentParser.parse(["schema", "workload-response"]), .success(.schema(.workloadResponse)))
        XCTAssertTrue(CLIHelp.text.contains("agentmeter capabilities [--json]"))
        XCTAssertTrue(CLIHelp.text.contains("agentmeter schema <name>"))
    }

    func testDiscoveryRejectsMalformedArgumentsAndPaths() {
        for arguments in [
            ["capabilities", "extra"],
            ["capabilities", "--help"],
            ["capabilities", "--json", "--json"],
            ["capabilities", "--json=true"],
            ["schema"],
            ["schema", "--json"],
            ["schema", "status"],
            ["schema", "Recommendation"],
            ["schema", "recommendation.schema.json"],
            ["schema", "./recommendation"],
            ["schema", "docs/schemas/recommendation.schema.json"],
            ["schema", "recommendation", "--json"],
            ["schema", "recommendation", "workload-request"]
        ] {
            XCTAssertEqual(CLIArgumentParser.parse(arguments), .failure(.usage), "\(arguments)")
        }
    }

    func testCapabilitiesJSONIsDeterministicAndVersioned() throws {
        let capabilities = CLICapabilities(cliVersion: "9.8.7")
        let json = try capabilities.render(json: true)
        XCTAssertEqual(json, try CLICapabilities(cliVersion: "9.8.7").render(json: true))
        XCTAssertTrue(try capabilities.render(json: false).contains("agentmeter capabilities --json"))

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), [
            "capabilitiesVersion", "cliVersion", "commands", "schemas", "schemaVersions",
            "workloadLimits", "discovery", "recommendations"
        ])
        XCTAssertEqual(object["capabilitiesVersion"] as? Int, 1)
        XCTAssertEqual(object["cliVersion"] as? String, "9.8.7")
        XCTAssertEqual(object["schemas"] as? [String], ["recommendation", "workload-request", "workload-response"])
        let versions = try XCTUnwrap(object["schemaVersions"] as? [String: Int])
        XCTAssertEqual(versions, [
            "status": 1, "recommendation": 1, "workload-request": 1, "workload-response": 1
        ])
        for name in CLISchemaName.allCases {
            XCTAssertNotNil(versions[name.rawValue], name.rawValue)
        }
        XCTAssertEqual(object["workloadLimits"] as? [String: Int], [
            "maxRequestBytes": 524_288, "maxRoutes": 128, "maxJobs": 512, "maxInFlight": 512,
            "maxEligibilityEntries": 8_192, "maxEligibleRoutesPerJob": 128,
            "maxConcurrentPerPool": 64, "maxConcurrentTotal": 64,
            "maxCostUSD": 1_000_000, "maxPriority": 1_000_000,
            "maxIdentifierBytes": 64, "maxProviderIDBytes": 128, "maxNumericLiteralBytes": 16,
            "maxJSONDepth": 4
        ])
        XCTAssertEqual(object["discovery"] as? [String: Bool], ["offline": true, "readOnly": true])
        XCTAssertEqual(object["recommendations"] as? [String: Bool], [
            "advisory": true, "readOnly": true, "executesJobs": false,
            "spendsMoney": false, "reservesCapacity": false
        ])

        let commands = try XCTUnwrap(object["commands"] as? [String: [[String]]])
        XCTAssertEqual(commands, [
            "capabilities": [[], ["--json"]], "schema": [["<name>"]],
            "status": [[], ["--json"]], "recommend": [[], ["--json"], ["--json", "--request", "-"], ["--help"]],
            "refresh": [[], ["--wait", "<seconds>"]], "doctor": [[]], "skill": [[]],
            "--version": [[]], "--help": [[]]
        ])
        for (command, forms) in commands {
            for form in forms {
                let substituted = form.map { ["<name>": "recommendation", "<seconds>": "5"][$0] ?? $0 }
                _ = try CLIArgumentParser.parse([command] + substituted).get()
            }
        }
    }

    func testEmbeddedSchemasMatchCanonicalFileBytes() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let schemasDirectory = repoRoot.appendingPathComponent("docs/schemas", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: schemasDirectory.path)
        XCTAssertEqual(Set(files.filter { $0.hasSuffix(".schema.json") }),
                       Set(CLISchemaName.allCases.map { $0.rawValue + ".schema.json" }))
        for name in CLISchemaName.allCases {
            let file = schemasDirectory.appendingPathComponent("\(name.rawValue).schema.json")
            let embedded = Data(name.document.utf8)
            XCTAssertEqual(embedded, try Data(contentsOf: file), "Run python3 scripts/embed-cli-docs.py")
            XCTAssertEqual(embedded.last, 0x0A, name.rawValue)
            XCTAssertTrue(try JSONSerialization.jsonObject(with: embedded) is [String: Any], name.rawValue)
        }
    }
}
