import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import Darwin
import Foundation
import XCTest

final class T3RouteDiscoveryTests: XCTestCase {
    private let discover = ["routes", "discover", "--catalog", "CATALOG", "--json"]
    private let generate = ["preferences", "generate", "--json", "--catalog", "CATALOG", "--verified", "VERIFIED"]

    func testDiscoveryReportsExactPairsPartialCoverageAndCapabilityRestrictions() throws {
        let result = try run(discover)
        let inventory = try json(output(result))
        XCTAssertEqual(inventory["inventoryVersion"] as? Int, 1)
        XCTAssertEqual(inventory["partial"] as? Bool, true)
        let main = try instance("codex-main:1", inventory)
        let alt = try instance("codex-alt.2", inventory)
        XCTAssertEqual(main["omittedModels"] as? Int, 2)
        XCTAssertEqual(main["partial"] as? Bool, true)
        XCTAssertEqual(alt["partial"] as? Bool, false)
        XCTAssertNotEqual(try model("demo-coding-model", main)["selector"] as? String,
                          try model("demo-coding-model", alt)["selector"] as? String)
        XCTAssertEqual(try model("vendor/demo.dev:1", main)["status"] as? String, "candidate")
        XCTAssertEqual(try model("auto", main)["status"] as? String, "unsupported_model_id")
        let empty = try instance("demo-empty", inventory)
        XCTAssertEqual(empty["partial"] as? Bool, true)
        XCTAssertEqual(try rows("models", empty).count, 0)
        let claude = try instance("claude.local:2", inventory)
        XCTAssertEqual(try model("claude-sonnet-5-5", claude)["status"] as? String, "cross_provider_unavailable")
        XCTAssertEqual(try instance("demo-disabled", inventory)["status"] as? String, "child_task_unavailable")
        let antigravity = try instance("antigravity_antigravity_main", inventory)
        XCTAssertEqual(try model("gemini-demo-research-model", antigravity)["status"] as? String, "candidate")
        for metadata in ["Privé", "Création", "effort", "synthetic-thread", "Synthetic restriction", "displayName"] {
            XCTAssertFalse(try XCTUnwrap(result.stdout).contains(metadata))
        }
        XCTAssertEqual(try run(["routes", "discover", "--json", "--catalog", "-"]).stdout, result.stdout)

        let unknown = try changeCatalog { $0["inheritedProviderInstanceId"] = NSNull() }
        let noParent = try json(output(run(discover, catalog: unknown)))
        XCTAssertEqual(try instance("codex-main:1", noParent)["status"] as? String, "inherited_instance_unknown")
        XCTAssertEqual(try instance("codex-alt.2", noParent)["status"] as? String, "candidate")

        let similar = try replace(fixture("t3-capabilities"), "codex-main:1", "K-main:1")
        let different = try replace(similar, #""inheritedProviderInstanceId": "K-main:1""#,
                                    #""inheritedProviderInstanceId": "K-main:1""#)
        let exact = try json(output(run(discover, catalog: different)))
        XCTAssertEqual(try instance("K-main:1", exact)["status"] as? String, "cross_provider_unavailable")
    }

    func testOfflineExampleDetectsDriftGeneratesValidPreferencesAndPlans() throws {
        let changed = try replace(fixture("t3-capabilities"), "demo-coding-model", "demo-coding-model-v2")
        try check(run(generate, catalog: changed), "t3_selector_mismatch")

        let preferences = try output(run(generate))
        XCTAssertEqual(try output(run(generate.map { $0 == "CATALOG" ? "-" : $0 })), preferences)
        let generated = try json(preferences)
        XCTAssertEqual(Set(generated.keys), ["preferencesVersion", "routes", "tasks"])
        let routes = try rows("routes", generated)
        XCTAssertEqual(routes.map { $0["instanceId"] as? String },
                       ["codex-main:1", "codex-alt.2", "codex-main:1", "antigravity_antigravity_main"])
        XCTAssertEqual(routes[2]["model"] as? String, "vendor/demo.dev:1")
        let routeIds = try routes.map { try XCTUnwrap($0["routeId"] as? String) }
        XCTAssertEqual(Set(routeIds).count, 4)
        XCTAssertEqual(try rows("tasks", generated)[0]["eligibleRouteIds"] as? [String], Array(routeIds.prefix(2)))
        let validate = ["preferences", "validate", "--preferences", "VERIFIED", "--json"]
        XCTAssertEqual(try json(output(run(validate, verified: preferences)))["valid"] as? Bool, true)

        let planArgs = ["plan", "--json", "--preferences", "VERIFIED", "--request", "-"]
        let result = try run(planArgs, verified: preferences, planning: true)
        let preview = try json(output(result))
        XCTAssertEqual(preview["dryRun"] as? Bool, true)
        XCTAssertEqual(preview["targets"] as? [[String: String]], [
            ["jobId": "j2", "routeId": routeIds[0], "instanceId": "codex-main:1", "model": "demo-coding-model"]
        ])
    }

    func testSelectorsSurviveReorderingAndIgnoreMetadataButRejectChangedContextOrDriver() throws {
        let original = try run(discover)
        let reordered = try changeCatalog { catalog in
            catalog["parentThreadId"] = "different-synthetic-thread"
            catalog["providers"] = try rows("providers", catalog).reversed().map { provider in
                var updated = provider
                updated["models"] = Array(try rows("models", provider).reversed())
                updated["displayName"] = "別の名前"
                return updated
            }
        }
        XCTAssertEqual(try run(discover, catalog: reordered).stdout, original.stdout)
        XCTAssertEqual(try run(generate, catalog: reordered).stdout, try run(generate).stdout)

        let otherParent = try changeCatalog { $0["inheritedProviderInstanceId"] = "codex-alt.2" }
        try check(run(generate, catalog: otherParent), "t3_selector_mismatch")
        let changedDriver = try replace(fixture("t3-capabilities"), #""driverKind": "codex""#,
                                        #""driverKind": "codexDifferent""#)
        try check(run(generate, catalog: changedDriver), "t3_selector_mismatch")
        let otherRuntime = try changeCatalog { $0["runtimeMode"] = "approval-required" }
        try check(run(generate, catalog: otherRuntime), "t3_selector_mismatch")
    }

    func testGenerationRechecksCurrentCapabilityAndExistingBindingScope() throws {
        var catalog = try fixture("t3-capabilities")
        let inventory = try json(output(run(discover, catalog: catalog)))
        let claude = try instance("claude.local:2", inventory)
        let opus = try attestation(claude, model: "claude-opus-5-5", provider: "claude")
        try check(run(generate, catalog: catalog, verified: opus), "t3_route_unavailable")
        let disabled = try instance("demo-disabled", inventory)
        let disabledBinding = try attestation(disabled, model: "demo-disabled-model", provider: "codex")
        try check(run(generate, verified: disabledBinding), "t3_route_unavailable")
        let root = try instance("codex-main:1", inventory)
        try check(run(generate, verified: attestation(root, model: "auto", provider: "codex")), "t3_route_unavailable")
        catalog = try replace(catalog, #""canRunCrossProviderChildTask": false"#,
                              #""canRunCrossProviderChildTask": true"#)
        try check(run(generate, catalog: catalog, verified: opus), "invalid_routing_route")
        let sonnet = try attestation(claude, model: "claude-sonnet-5-5", provider: "claude")
        XCTAssertEqual(try run(generate, catalog: catalog, verified: sonnet).exitCode, 0)

        let antigravity = try instance("antigravity_antigravity_main", inventory)
        let wrongPool = try attestation(antigravity, model: "gemini-demo-research-model", provider: "antigravity",
                                        pool: "thirdParty")
        try check(run(generate, verified: wrongPool), "invalid_routing_route")
        let lostCrossProvider = try replace(catalog, #""canRunCrossProviderChildTask": true"#,
                                            #""canRunCrossProviderChildTask": false"#)
        try check(run(generate, catalog: lostCrossProvider), "t3_route_unavailable")
    }

    func testGenerationRequiresDistinctProfileFundingPoolAndTaskConfirmations() throws {
        var verified = try json(fixture("t3-verified"))
        let originalProfiles = try rows("profiles", verified)
        verified["profiles"] = Array(originalProfiles.dropFirst())
        try check(run(generate, verified: encode(verified)), "t3_profile_unverified")
        var conflict = originalProfiles[0]
        conflict["providerId"] = "openrouter"
        verified["profiles"] = originalProfiles + [conflict]
        try check(run(generate, verified: encode(verified)), "conflicting_t3_verification")
        verified["profiles"] = originalProfiles

        let routes = try rows("routes", verified)
        verified["routes"] = routes + [routes[0]]
        try check(run(generate, verified: encode(verified)), "conflicting_t3_verification")
        verified["routes"] = routes
        verified["tasks"] = [["taskType": "coding", "eligibleAliases": ["no-such-alias"]]]
        try check(run(generate, verified: encode(verified)), "unknown_t3_route_alias")
        verified["tasks"] = [["taskType": "coding", "eligibleAliases": ["build", "build"]]]
        try check(run(generate, verified: encode(verified)), "invalid_routing_task")
        verified.removeValue(forKey: "tasks")
        try check(run(generate, verified: encode(verified)), "invalid_t3_verification")

        let root = try instance("codex-main:1", json(output(run(discover))))
        let wrongFunding = try attestation(root, model: "vendor/demo.dev:1", provider: "openrouter", pool: "wallet")
        try check(run(generate, verified: wrongFunding), "t3_funding_mismatch")
        let wallet = try attestation(root, model: "vendor/demo.dev:1", provider: "openrouter", pool: "wallet",
                                     funding: "metered")
        let preferences = try output(run(generate, verified: wallet))
        let queue = Data(#"{"queueVersion":1,"inFlight":[],"jobs":[{"jobId":"one","taskType":"coding","priority":1}]}"#.utf8)
        let expanded = try RoutingPreferences.expand(queueData: queue, preferencesData: preferences)
        let request = try json(expanded.workloadData)
        XCTAssertNil(request["policy"])
        XCTAssertNil(try rows("routes", request).first?["maxCostUSD"])
        let profileChanged = try attestation(root, model: "vendor/demo.dev:1", provider: "venice", pool: "wallet",
                                             funding: "metered")
        let other = try json(output(run(generate, verified: profileChanged)))
        XCTAssertNotEqual(try rows("routes", json(preferences))[0]["routeId"] as? String,
                          try rows("routes", other)[0]["routeId"] as? String)
    }

    func testBadCatalogsAndUnsafeIdentifiersHaveFixedDiagnostics() throws {
        let catalog = try fixture("t3-capabilities")
        let duplicateKey = try replace(catalog, #""id": "demo-disabled-model""#,
                                       #""id": "demo-disabled-model", "\u0069d": "private-value""#)
        try check(run(discover, catalog: duplicateKey), "invalid_t3_catalog")
        let equivalentKey = try replace(catalog, #""driverKind": "claudeAgent""#,
                                        #""driverKind": "claudeAgent", "driver\u212Aind": "private-value""#)
        try check(run(discover, catalog: equivalentKey), "invalid_t3_catalog")
        let repeated = try replace(catalog, "vendor/demo.dev:1", "demo-coding-model")
        try check(run(discover, catalog: repeated), "ambiguous_t3_catalog")
        let ambiguous = try replace(catalog, "codex-alt.2", "codex-main:1")
        try check(run(discover, catalog: ambiguous), "ambiguous_t3_catalog")
        try check(run(discover, catalog: encode(["structuredContent": try json(catalog)])), "invalid_t3_catalog")
        try check(run(discover, catalog: Data(#"{"myKey":"secret-token"}"#.utf8)), "invalid_t3_catalog")
        let deep = try replace(catalog, #""Privé — synthetic""#,
                              String(repeating: "[", count: 32) + "0" + String(repeating: "]", count: 32))
        try check(run(discover, catalog: deep), "invalid_t3_catalog")
        let unsafe = try replace(catalog, "vendor/demo.dev:1", "private@example.invalid")
        let inventory = try json(output(run(discover, catalog: unsafe)))
        let models = try rows("models", instance("codex-main:1", inventory))
        XCTAssertTrue(models.contains { $0["status"] as? String == "unsupported_model_id" && $0["model"] == nil })
        XCTAssertFalse(try XCTUnwrap(run(discover, catalog: unsafe).stdout).contains("private@example.invalid"))
    }

    func testRegularFilesStdinBoundsAndStrictFlags() throws {
        let catalog = try fixture("t3-capabilities")
        let limit = 1_048_576
        let full = catalog + Data(repeating: 32, count: limit - catalog.count)
        XCTAssertEqual(try run(discover, catalog: full).exitCode, 0)
        for args in [discover, ["routes", "discover", "--catalog", "-", "--json"]] {
            try check(run(args, catalog: full + Data([32])), "t3_catalog_too_large")
        }
        let tooLarge = Data(repeating: 32, count: RoutingPreferences.maxInputBytes + 1)
        try check(run(generate, verified: tooLarge), "t3_verification_too_large")
        let unknownKey = try replace(fixture("t3-verified"), #""verificationVersion": 1"#,
                                     #""verificationVersion": 1, "allowMetered": true"#)
        try check(run(generate, verified: unknownKey), "invalid_t3_verification")
        let future = try replace(fixture("t3-verified"), #""verificationVersion": 1"#, #""verificationVersion": 2"#)
        try check(run(generate, verified: future), "unsupported_t3_verification_version", exit: 5)
        try check(run(discover + ["--json"]), "invalid_arguments")
        try check(run(discover + ["--verified", "VERIFIED"]), "invalid_arguments")
        try check(run(Array(generate.dropLast(2))), "invalid_arguments")
        try check(run(generate.map { $0 == "VERIFIED" ? "-" : $0 }), "invalid_arguments")
        try check(run(discover.map { $0 == "CATALOG" ? "SYMLINK" : $0 }), "t3_catalog_unreadable")
        try check(run(generate.map { $0 == "VERIFIED" ? "FIFO" : $0 }), "t3_verification_unreadable")
    }

    private func run(
        _ args: [String], catalog: Data? = nil, verified: Data? = nil, planning: Bool = false
    ) throws -> CoordinatorCommand.Result {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let catalogFile = directory.appendingPathComponent("catalog.json")
        let verifiedFile = directory.appendingPathComponent("verified.json")
        let statusFile = directory.appendingPathComponent("status.json")
        let inputFile = directory.appendingPathComponent("stdin")
        let ledger = directory.appendingPathComponent("ledger")
        let symlink = directory.appendingPathComponent("symlink")
        let fifo = directory.appendingPathComponent("fifo")
        let data = try catalog ?? fixture("t3-capabilities")
        try data.write(to: catalogFile)
        try (verified ?? fixture("t3-verified")).write(to: verifiedFile)
        if planning { try fixture("status").write(to: statusFile) }
        try (planning ? fixture("t3-queue") : data).write(to: inputFile)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: catalogFile)
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let input = try FileHandle(forReadingFrom: inputFile)
        defer { try? input.close() }
        let paths = ["CATALOG": catalogFile, "VERIFIED": verifiedFile, "SYMLINK": symlink, "FIFO": fifo]
        let result = CoordinatorCommand.run(arguments: args.map { paths[$0]?.path ?? $0 }, input: input,
                                            snapshotURL: statusFile, ledgerDirectory: ledger) {
            XCTAssertTrue(planning, "Offline setup must not use the planning clock")
            return Date(timeIntervalSince1970: 1_767_268_800)
        }
        if !planning { XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path)) }
        return result
    }

    private func fixture(_ name: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("docs/coordinator/\(name).json"))
    }

    private func replace(_ data: Data, _ from: String, _ to: String) throws -> Data {
        let source = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(source.contains(from))
        return Data(source.replacingOccurrences(of: from, with: to).utf8)
    }

    private func changeCatalog(_ update: (inout [String: Any]) throws -> Void) throws -> Data {
        var catalog = try json(fixture("t3-capabilities"))
        try update(&catalog)
        return try encode(catalog)
    }

    private func attestation(
        _ instance: [String: Any], model id: String, provider: String, pool: String = "shared", funding: String = "included"
    ) throws -> Data {
        let instanceSelector = try XCTUnwrap(instance["instanceSelector"] as? String)
        let selector = try XCTUnwrap(model(id, instance)["selector"] as? String)
        return try encode([
            "verificationVersion": 1,
            "profiles": [["instanceSelector": instanceSelector, "providerId": provider, "funding": funding]],
            "routes": [["alias": "picked", "selector": selector, "pool": pool]],
            "tasks": [["taskType": "coding", "eligibleAliases": ["picked"]]]
        ])
    }

    private func output(_ result: CoordinatorCommand.Result) throws -> Data {
        XCTAssertEqual(result.exitCode, 0, result.stderr ?? "")
        return Data(try XCTUnwrap(result.stdout).utf8)
    }

    private func check(_ result: CoordinatorCommand.Result, _ code: String, exit: Int32 = 1) throws {
        XCTAssertEqual(result.exitCode, exit)
        XCTAssertNil(result.stdout)
        XCTAssertEqual(result.stderr, #"{"coordinatorVersion":1,"error":{"code":"\#(code)"}}"#)
    }

    private func instance(_ id: String, _ inventory: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(rows("instances", inventory).first { $0["instanceId"] as? String == id })
    }

    private func model(_ id: String, _ instance: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(rows("models", instance).first { $0["model"] as? String == id })
    }

    private func rows(_ name: String, _ object: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(object[name] as? [[String: Any]])
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
}
