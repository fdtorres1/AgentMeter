import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class T3SetupTests: XCTestCase {
    private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/coordinator")
    private var catalog: URL { fixtures.appendingPathComponent("t3-capabilities.json") }
    private var renderDirectory: URL? {
        ProcessInfo.processInfo.environment["AGENTMETER_122_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
    }
    private let profiles = [
        T3SetupProfile(id: "codex", name: "Codex"),
        T3SetupProfile(id: "codex:11111111-1111-4111-8111-111111111111", name: "Codex — Demo"),
        T3SetupProfile(id: "antigravity", name: "Antigravity")
    ]

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func example() async throws -> T3SetupDraft {
        var draft = try await T3SetupDraft.load(catalog)
        XCTAssertFalse(draft.ready)
        let rows = try XCTUnwrap(draft.catalog?.rows)
        let choices = [
            ("codex-main:1", "demo-coding-model", 0, "shared", "coding"),
            ("codex-alt.2", "demo-coding-model", 1, "shared", "coding"),
            ("codex-main:1", "vendor/demo.dev:1", 0, "shared", "review"),
            ("antigravity_antigravity_main", "gemini-demo-research-model", 2, "gemini", "research")
        ]
        for (worker, model, profile, pool, task) in choices {
            let id = try XCTUnwrap(rows.first { $0.instance == worker && $0.model == model }?.id)
            draft.add(id)
            draft.set(\.provider, profiles[profile].id, for: id)
            draft.set(\.funding, "included", for: id)
            draft.set(\.pool, pool, for: id)
            draft.allow(task, for: id, enabled: true)
        }
        draft.allow("review", for: draft.choices[0].id, enabled: true)
        for choice in draft.choices { draft.confirm(choice.id, true) }
        XCTAssertTrue(draft.ready)
        return draft
    }

    func testSyntheticWalkthroughMatchesCoordinatorAndReopensWithoutTrust() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let draft = try await example()
        let data = try await draft.preview()
        let file = (renderDirectory ?? directory).appendingPathComponent("setup-preferences.json")
        try await T3PreferencesFile.save(data, to: file)
        let saved = try T3PreferencesFile.read(file)
        let command = CoordinatorCommand.run(arguments: [
            "preferences", "generate", "--catalog", catalog.path,
            "--verified", fixtures.appendingPathComponent("t3-verified.json").path, "--json"
        ], input: .nullDevice)
        XCTAssertEqual(command.exitCode, 0)
        XCTAssertEqual(String(decoding: saved, as: UTF8.self), command.stdout)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("Demo"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        var opened = try await draft.reopening(file, profiles: profiles)
        XCTAssertTrue(opened.confirmed.isEmpty)
        XCTAssertTrue(opened.choices.allSatisfy { $0.funding.isEmpty })
        do { _ = try await opened.preview(); XCTFail("Unconfirmed draft exported") } catch {}
        for choice in opened.choices {
            opened.set(\.funding, "included", for: choice.id)
            opened.confirm(choice.id, true)
        }
        let regenerated = try await opened.preview()
        XCTAssertEqual(regenerated, data)
        do { _ = try await draft.reopening(file, profiles: []); XCTFail("Missing profile accepted") }
        catch { XCTAssertEqual(error as? T3RouteError, .missingProfile) }
    }

    func testRoutingPreviewOfSavedSetupMatchesThreeJobCLIPlan() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("preferences.json")
        let snapshot = fixtures.appendingPathComponent("status.json")
        let queue = fixtures.appendingPathComponent("t3-queue.json")
        let ledger = directory.appendingPathComponent("ledger")
        let now = Date(timeIntervalSince1970: 1_767_268_800)
        let draft = try await example()
        let data = try await draft.preview()
        try await T3PreferencesFile.save(data, to: file)
        let input = try FileHandle(forReadingFrom: queue)
        defer { try? input.close() }
        let cli = CoordinatorCommand.run(arguments: ["plan", "--preferences", file.path, "--json", "--request", "-"],
                                         input: input, snapshotURL: snapshot, ledgerDirectory: ledger, now: { now })
        let evaluation = try CoordinatorPlanning.previewIncluded(
            queue: Data(contentsOf: queue), preferences: T3PreferencesFile.read(file),
            snapshot: StatusJSON.decode(Data(contentsOf: snapshot)), active: [], now: { now }
        )
        XCTAssertEqual(cli.exitCode, 0)
        XCTAssertEqual(try StatusJSON.makeEncoder().encode(evaluation.preview), Data(try XCTUnwrap(cli.stdout).utf8))
        XCTAssertEqual(evaluation.preview.targets.map(\.jobId), ["j2"])
        let expected = try RoutingAdvice(evaluation, menu: RoutingPreferences.Menu(data))
        var session = RoutingSession()
        session.choose(file)
        session = await session.checked(enabled: true, policy: .init(), snapshotURL: snapshot,
                                        ledgerDirectory: ledger, now: { now })
        XCTAssertEqual(Set(session.menu?.tasks ?? []), ["coding", "review", "research"])
        session.edit([RoutingJob(task: "coding"), RoutingJob(task: "coding", priority: 3),
                      RoutingJob(task: "research", priority: 2)])
        session = await session.checked(enabled: true, policy: .init(), snapshotURL: snapshot,
                                        ledgerDirectory: ledger, now: { now })
        // The example turns off reset ordering. This fixture has just one usable pool,
        // so the UI's unmodified local policy produces the same decisions.
        XCTAssertEqual(session.advice?.rows, expected.rows)
        XCTAssertEqual(expected.rows[0].blocked.first?.retry?.actions, [.waitForSlot])
        XCTAssertEqual(expected.rows[1].suggested?.worker.instance, "codex-main:1")
        XCTAssertEqual(expected.rows[1].suggested?.worker.model, "demo-coding-model")
        XCTAssertEqual(expected.rows[2].blocked.first?.retry?.actions, [.fixBinding])
        XCTAssertEqual(try T3PreferencesFile.read(file), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["preferences.json"])
    }

    func testPartialCatalogDisabledWorkersAndDrift() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let draft = try await example()
        let inventory = try XCTUnwrap(draft.catalog)
        XCTAssertTrue(inventory.partial)
        XCTAssertTrue(inventory.rows.contains { $0.omitted == 2 })
        XCTAssertEqual(inventory.rows.filter(\.available).count, 4)
        var empty = try await T3SetupDraft.load(catalog)
        for row in inventory.rows where !row.available {
            XCTAssertNotNil(row.reason)
            empty.add(row.id)
        }
        XCTAssertTrue(empty.choices.isEmpty)
        XCTAssertTrue(empty.confirmed.isEmpty)
        let data = try await draft.preview()
        let original = try String(contentsOf: catalog, encoding: .utf8)
        let input = directory.appendingPathComponent("catalog.json")
        for (from, to) in [("demo-coding-model", "demo-coding-model-v2"), ("\"runtimeMode\": \"auto\"", "\"runtimeMode\": \"plan\""),
                           ("\"canRunChildTask\": true", "\"canRunChildTask\": false")] {
            try Data(original.replacingOccurrences(of: from, with: to).utf8).write(to: input)
            let changed = try await T3SetupDraft.load(input)
            let updated = try XCTUnwrap(changed.catalog)
            XCTAssertThrowsError(try updated.reopen(data)) { XCTAssertEqual($0 as? T3RouteError, .selectorMismatch) }
        }
        for (contents, failure) in [
            (original.replacingOccurrences(of: "codex-alt.2", with: "codex-main:1"), T3RouteError.ambiguousCatalog),
            (original.replacingOccurrences(of: "vendor/demo.dev:1", with: "demo-coding-model"), .ambiguousCatalog),
            ("{}", .invalidCatalog), (String(repeating: " ", count: 1_048_577), .catalogTooLarge)
        ] {
            try Data(contents.utf8).write(to: input)
            XCTAssertThrowsError(try T3SetupCatalog(file: input)) { XCTAssertEqual($0 as? T3RouteError, failure) }
        }
        XCTAssertThrowsError(try T3SetupCatalog(file: directory))
    }

    func testWorkerScopeTaskEditsAndConflicts() async throws {
        var draft = try await example()
        let ids = draft.choices.map(\.id)
        let inventory = try XCTUnwrap(draft.catalog)
        var conflicting = draft.choices
        conflicting[2].provider = profiles[1].id
        XCTAssertThrowsError(try inventory.generate(conflicting, orders: draft.activeOrders)) {
            XCTAssertEqual($0 as? T3RouteError, .conflictingVerification)
        }
        draft.set(\.provider, profiles[1].id, for: ids[0])
        XCTAssertEqual(draft.confirmed, Set([ids[1], ids[3]]))
        XCTAssertEqual(draft.choice(ids[2])?.provider, profiles[1].id)
        XCTAssertEqual(draft.choice(ids[2])?.pool, "")
        draft.set(\.funding, "metered", for: ids[0])
        draft.set(\.pool, "shared", for: ids[0])
        draft.confirm(ids[0], true)
        XCTAssertFalse(draft.ready)
        XCTAssertFalse(draft.canConfirm(ids[0]))
        draft.set(\.pool, "thirdParty", for: ids[3])
        XCTAssertFalse(draft.canConfirm(ids[3]))
        draft.set(\.provider, "openrouter", for: ids[0])
        draft.set(\.funding, "metered", for: ids[0])
        draft.set(\.pool, "wallet", for: ids[0])
        XCTAssertTrue(draft.canConfirm(ids[0]))
        draft = try await example()
        draft.move(ids[1], in: "coding", by: -1)
        XCTAssertEqual(draft.orders.first?.selectors, [ids[1], ids[0]])
        var newOrder = try await draft.preview()
        XCTAssertEqual(try inventory.reopen(newOrder).orders.first?.selectors, [ids[1], ids[0]])
        for bad in ["", "coding", "x y", "_start", "x@", String(repeating: "a", count: 65)] {
            XCTAssertFalse(draft.canAddTask(bad))
        }
        draft.allow("classify_1", for: ids[1], enabled: true)
        XCTAssertFalse(draft.ready)
        draft.confirm(ids[1], true)
        draft.remove(ids[0])
        XCTAssertFalse(draft.orders.contains { $0.selectors.contains(ids[0]) })
        newOrder = try await draft.preview()
        XCTAssertEqual(try inventory.reopen(newOrder).orders.last?.id, "classify_1")
        draft.add(ids[0])
        XCTAssertFalse(draft.ready)
        XCTAssertFalse(draft.canConfirm(ids[0]))
        draft.profilesChanged()
        XCTAssertTrue(draft.confirmed.isEmpty)
        XCTAssertTrue(draft.choices.allSatisfy { $0.provider.isEmpty && $0.funding.isEmpty && $0.pool.isEmpty })
        for choice in draft.choices {
            draft.confirm(choice.id, true)
            XCTAssertFalse(draft.canConfirm(choice.id))
        }
        XCTAssertTrue(draft.confirmed.isEmpty)
        XCTAssertFalse(draft.ready)
        draft.allow("classify_1", for: ids[1], enabled: false)
        XCTAssertFalse(draft.orders.contains { $0.id == "classify_1" })
        let duplicates = [profiles[1], T3SetupProfile(id: "codex", name: profiles[1].name)]
        XCTAssertNotEqual(duplicates[0].title(in: duplicates), duplicates[1].title(in: duplicates))
    }

    func testSafeReplacementAndReadErrors() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("saved.json")
        let link = directory.appendingPathComponent("link.json")
        let original = RoutingPreferences.examplePreferences
        try original.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let draft = try await example()
        let data = try await draft.preview()
        XCTAssertThrowsError(try T3PreferencesFile.read(link))
        XCTAssertThrowsError(try T3SetupCatalog(file: link))
        for (input, target) in [(Data(), file), (data, link), (data, directory)] {
            do { try await T3PreferencesFile.save(input, to: target); XCTFail("Unsafe replacement") } catch {}
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await T3PreferencesFile.save(data, to: file)
        }
        do { try await cancelled.value; XCTFail("Cancelled save succeeded") } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
        try await T3PreferencesFile.save(data, to: file)
        XCTAssertEqual(try Data(contentsOf: file), data)
        for invalid in [Data("{}".utf8), Data(repeating: 32, count: 524_289)] {
            try invalid.write(to: file)
            do { _ = try await draft.reopening(file, profiles: profiles); XCTFail("Invalid preferences accepted") } catch {}
            do { try await T3PreferencesFile.save(data, to: file); XCTFail("Replaced unrelated file") } catch {}
            XCTAssertEqual(try Data(contentsOf: file), invalid)
        }
    }

    @MainActor
    func testSetupTranslationsAndAccessibleActions() throws {
        let keys = ["Open T3 Catalog…", "Set Up T3 Routing…", "Verify workers", "Reopen Preferences…",
                    "Copy Request for T3", "Export format", "Copy File Path", "Copied to Clipboard",
                    "Needs confirmation", "Move %@ up for %@", "Move %@ down for %@", "Moved to position %d",
                    "Preview and Order…", "Save Preferences…", "Routing preferences saved",
                    "I verified this worker, model, profile, funding, pool and allowed tasks.",
                    "coding", "review", "research", "Metered wallet", "Included subscription"]
        for language in ["en", "es"] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "Localizable", withExtension: "strings",
                                                      subdirectory: nil, localization: language))
            let values = try XCTUnwrap(try PropertyListSerialization.propertyList(
                from: Data(contentsOf: url), format: nil) as? [String: String])
            for key in keys {
                let value = try XCTUnwrap(values[key], key)
                XCTAssertFalse(value.isEmpty)
                if language == "es" { XCTAssertNotEqual(value, key) }
                for token in ["%@", "%d"] {
                    XCTAssertEqual(key.components(separatedBy: token).count, value.components(separatedBy: token).count)
                }
            }
        }
    }

    @MainActor
    private func accessibleText(_ element: NSObject, depth: Int = 0) -> [String] {
        guard depth < 20 else { return [] }
        func read(_ key: String) -> Any? {
            element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
        }
        let labels = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { read($0) as? String }
        let children = read("accessibilityChildren") as? [NSObject] ?? []
        return labels + children.flatMap { accessibleText($0, depth: depth + 1) }
    }

    // Offscreen NSScrollView documents can omit SwiftUI accessibility nodes.
    // Host the actual scroll contents directly to inspect the controls as well.
    @MainActor
    func testAccessibleSetupControls() async throws {
        _ = NSApplication.shared
        XCTAssertTrue(T3SetupView.catalogRequest.contains("orchestrator_capabilities"))
        XCTAssertTrue(T3SetupView.catalogRequest.contains("structuredContent"))
        let populated = try await example()
        let row = try XCTUnwrap(populated.row(populated.choices[0].id))
        let controls = [
            (AnyView(T3SetupView(profiles: profiles).onboarding), L("Open T3 Catalog…")),
            (AnyView(T3SetupView(profiles: profiles).onboarding), L("Copy Request for T3")),
            (AnyView(T3WorkerEditor(draft: .constant(populated), row: row, profiles: profiles)),
             L("I verified this worker, model, profile, funding, pool and allowed tasks.")),
            (AnyView(T3OrderPreview(draft: .constant(populated), profiles: profiles)),
             String(format: L("Move %@ down for %@"), "codex-main:1 · demo-coding-model", "coding"))
        ]
        for (content, label) in controls {
            let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 650),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            for _ in 0..<20 where !accessibleText(host).contains(label) {
                try await Task.sleep(for: .milliseconds(25))
            }
            let labels = accessibleText(host)
            XCTAssertTrue(labels.contains(label), "\(labels)")
        }
    }

    @MainActor
    func testOffscreenSetup() async throws {
        _ = NSApplication.shared
        let populated = try await example()
        let examplePath = URL(fileURLWithPath: "/Example/Coordinator Settings/routing-preferences.json")
        for name in ["onboarding", "workers", "order", "saved"] {
            let setup = T3SetupView(profiles: profiles, draft: name == "onboarding" ? T3SetupDraft() : populated,
                                    selection: populated.choices[0].id, reviewing: name == "order",
                                    saved: name == "saved" ? examplePath : nil)
            let size = NSSize(width: 860, height: 640)
            let host = NSHostingView(rootView: setup.background(Color(nsColor: .windowBackgroundColor))
                .environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            for _ in 0..<5 {
                host.setFrameSize(size)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertLessThanOrEqual(host.frame.width, size.width + 1)
            XCTAssertLessThanOrEqual(host.frame.height, size.height + 1)
            if name == "workers" { XCTAssertTrue(accessibleText(host).contains(L("Preview and Order…"))) }
            if name == "order" { XCTAssertTrue(accessibleText(host).contains(L("Save Preferences…"))) }
            if name == "saved" {
                let labels = accessibleText(host)
                XCTAssertTrue(labels.contains(L("Copy File Path")))
                XCTAssertTrue(labels.contains(L("Show in Finder")))
            }
            if let renderDirectory {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: renderDirectory.appendingPathComponent("setup-\(name).png"))
            }
        }
    }
}
