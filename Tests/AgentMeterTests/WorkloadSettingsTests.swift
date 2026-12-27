import AppKit
import SwiftUI
import XCTest
import AgentMeterStatusKit
@testable import AgentMeter

final class WorkloadSettingsTests: XCTestCase {
    func testWritingPlanningDefaultsKeepsStatusSchemaCompatible() throws {
        let policy = WorkloadPolicy(minimumRemainingPercent: 40, maxConcurrentPerPool: 5)
        let snapshot = StatusSnapshotWriter.makeSnapshot(providers: [], appVersion: "test", planningPolicy: policy)
        let wire = try StatusJSON.encode(snapshot)
        let restored = try StatusJSON.decode(wire)
        XCTAssertEqual(restored.schemaVersion, 1)
        XCTAssertEqual(restored.planningPolicy, policy)
        XCTAssertEqual(restored.planningPolicy?.allowMetered, false)
        XCTAssertNil(StatusSnapshotWriter.makeSnapshot(providers: [], appVersion: "legacy").planningPolicy)
    }

    func testDraftUsesLocalDecimalSeparatorAndClearsDisabledCap() throws {
        let initial = WorkloadPolicy(allowMetered: true, maxSpendUSD: Decimal(225) / 100)
        for (locale, separator) in [("en_US", "."), ("es_ES", ",")] {
            var draft = WorkloadSettingsDraft(policy: initial, locale: Locale(identifier: locale))
            XCTAssertEqual(draft.amount, "2\(separator)25")
            XCTAssertEqual(draft.validated, initial)
            for invalid in ["", "0", "-1", "+1", "2e3", "2x", "1.0.1", "1,0,1", "1000001",
                            "0\(separator)001", "1\(separator)000", "1\(separator)", "NaN",
                            separator == "." ? "1,25" : "1.25"] {
                draft.amount = invalid
                XCTAssertNil(draft.validated, invalid)
            }
            draft.amount = " 0\(separator)01 "
            XCTAssertEqual(draft.validated?.maxSpendUSD, Decimal(1) / 100)
            draft.policy.allowMetered = false
            XCTAssertEqual(draft.validated, WorkloadPolicy())
        }
    }

    @MainActor
    func testOptInIsLocalAndInvalidPreferencesFailClosed() async throws {
        let name = "WorkloadSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.workloadPolicy, WorkloadPolicy())
        XCTAssertFalse(store.agentAccessEnabled)
        let saved = WorkloadPolicy(preferSubscriptions: false, prioritizeExpiringQuota: false,
                                   minimumRemainingPercent: 25, maxConcurrentPerPool: 3,
                                   allowMetered: true, maxSpendUSD: Decimal(375) / 100)
        store.saveWorkloadPolicy(saved)
        XCTAssertEqual(SettingsStore(defaults: defaults).workloadPolicy, saved)
        XCTAssertFalse(store.agentAccessEnabled)
        for bad in [Data("{}".utf8), try JSONEncoder().encode(WorkloadPolicy(allowMetered: true)),
                    try JSONEncoder().encode(WorkloadPolicy(maxConcurrentPerPool: 0, allowMetered: true, maxSpendUSD: 1))] {
            defaults.set(bad, forKey: "workloadPolicy.v1")
            XCTAssertEqual(SettingsStore(defaults: defaults).workloadPolicy, WorkloadPolicy())
        }
    }

    @MainActor
    func testNativePlanningSheetFitsWithAndWithoutPaidSuggestions() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 456, height: 580),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for (name, policy) in [("included", WorkloadPolicy()), ("invalid", WorkloadPolicy(allowMetered: true)),
                               ("paid", WorkloadPolicy(minimumRemainingPercent: 100, maxConcurrentPerPool: 64,
                                                      allowMetered: true, maxSpendUSD: 1_000_000))] {
            let host = NSHostingView(rootView: WorkloadSettings(policy: policy) { _ in XCTFail("Unexpected save") })
            window.contentView = host
            for _ in 0..<4 {
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(host.fittingSize.width, 456, accuracy: 1)
            XCTAssertGreaterThan(host.fittingSize.height, 300)
            XCTAssertLessThan(host.fittingSize.height, 550)
            if let path = ProcessInfo.processInfo.environment["AGENTMETER_118_RENDER_DIR"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("planning-\(name).png"))
            }
        }
    }
}
