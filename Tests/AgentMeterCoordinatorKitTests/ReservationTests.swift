import AgentMeterStatusKit
import Darwin
import XCTest
@testable import AgentMeterCoordinatorKit

final class ReservationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000.123)
    private let alias = "codex:11111111-1111-4111-8111-111111111111"
    private let fm = FileManager.default
    private var root: URL!
    private var directory: URL { root.appendingPathComponent("coordinator") }
    private var data: URL { directory.appendingPathComponent("reservations.json") }
    private var lock: URL { directory.appendingPathComponent("reservations.lock") }
    private var ledger: ReservationLedger { ReservationLedger(directory: directory, clock: { self.now }) }

    override func setUpWithError() throws {
        // Foundation may shorten /private/var to its /var symlink on macOS.
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    private func report(at time: Date, balance: Double = 10, aliasOnly: Bool = false) -> RecommendationReport {
        var providers = (aliasOnly ? [alias] : ["codex", alias]).map { id in
            ProviderStatus(id: id, displayName: "PRIVATE LABEL", state: "ready", windows: [
                WindowStatus(label: "PRIVATE WINDOW", usedPercent: 12, resetsAt: time.addingTimeInterval(900),
                             windowDurationSeconds: 18000, pool: "shared")
            ], asOf: time, accountEmail: "private@example.com", codexIdentity: .init(
                groupId: aliasOnly ? alias : "codex", observedAt: time, expiresAt: time.addingTimeInterval(120)
            ))
        }
        for id in ["openrouter", "deepseek"] {
            providers.append(ProviderStatus(id: id, displayName: "PRIVATE WALLET", state: "ready",
                balance: .init(amount: balance, currency: "USD", kind: "remaining", unit: "USD", scope: "account"),
                asOf: time))
        }
        return RecommendationEngine.evaluate(.init(generatedAt: time, appVersion: "test", providers: providers), at: time)
    }

    // Run a real single-job plan, deliberately leaving other work to the second admission check.
    private func proposal(_ job: String, provider: String = "codex", slots: Int = 1,
                          cost: Decimal? = nil, cap: Decimal = 0, evidence: RecommendationReport? = nil,
                          other: [ReservationInFlight] = []) throws -> ReservationProposal {
        let report = evidence ?? report(at: now)
        let pool = cost == nil ? "shared" : "wallet"
        let policy = WorkloadPolicy(maxConcurrentPerPool: slots, allowMetered: cap > 0, maxSpendUSD: cap)
        let bound = cost.map { ",\"maxCostUSD\":\($0)" } ?? ""
        let input = """
        {"requestVersion":1,"policy":{"allowMetered":true,"maxSpendUSD":\(cap)},
         "routes":[{"routeId":"privateRoute","providerId":"\(provider)","pool":"\(pool)"}],
         "inFlight":[],"jobs":[{"jobId":"\(job)","priority":1,"eligibleRouteIds":["privateRoute"]\(bound)}]}
        """
        let plan = try WorkloadPlanner.plan(request: Data(input.utf8), report: report, defaults: policy)
        let selected = try XCTUnwrap(plan.decisions.first { $0.decision == "recommend" })
        return ReservationProposal(report: report, policy: policy, claims: [
            ReservationClaim(decision: selected, providerId: provider, pool: pool)
        ], inFlight: other)
    }

    private func fails<T>(_ expected: ReservationError, _ body: @autoclosure () throws -> T,
                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? ReservationError, expected, file: file, line: line)
        }
    }

    func testSystemAliasesShareOneLedgerButNestedLinksRemainRejected() throws {
        let shortened = URL(fileURLWithPath: String(directory.path.dropFirst("/private".count)))
        let other = ReservationLedger(directory: shortened, clock: { self.now })
        let held = try ledger.reserve { _, _ in try self.proposal("same") }
        XCTAssertEqual(try other.reservations(), held)
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        let linked = ReservationLedger(directory: link.appendingPathComponent("coordinator"))
        XCTAssertThrowsError(try linked.reservations()) {
            XCTAssertEqual($0 as? ReservationError, .unsafeStorage)
        }
        _ = try other.release(id: XCTUnwrap(held.first?.id))
        XCTAssertTrue(try ledger.reservations().isEmpty)
    }

    func testInspectionAndReleaseDoNotActivateStorageAndRowsAreMinimal() throws {
        XCTAssertEqual(try ledger.reservations(), [])
        fails(.notFound, try ledger.release(id: UUID().uuidString))
        XCTAssertFalse(fm.fileExists(atPath: directory.path))
        let rows = try ledger.reserve { active, date in
            XCTAssertTrue(active.isEmpty)
            XCTAssertEqual(date, now)
            return try proposal("build", provider: alias)
        }
        XCTAssertEqual(try ledger.reservations(), rows)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.providerId, alias)
        XCTAssertEqual(row.poolKey, "codex/shared")
        for url in [directory, lock, data] {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, url == directory ? 0o700 : 0o600)
        }
        let contents = try String(contentsOf: data, encoding: .utf8)
        for field in ["PRIVATE", "privateRoute", "example.com", "accountEmail", "instanceId", "model", "prompt"] {
            XCTAssertFalse(contents.contains(field))
        }
        fails(.invalid, try ledger.release(id: "../invalid"))
        XCTAssertEqual(try ledger.release(id: row.id), row)
        fails(.notFound, try ledger.release(id: row.id))
        XCTAssertEqual(try ledger.reservations(), [])
    }

    func testExpiryIsNotCompletionAndRestartDoesNotLoosenLimits() throws {
        let rows = try ledger.reserve { _, _ in try proposal("one") }
        let future = now.addingTimeInterval(3600)
        let restart = ReservationLedger(directory: directory, clock: { future })
        fails(.full, try restart.reserve { active, date in
            XCTAssertEqual(active, rows)
            return try proposal("two", provider: alias, slots: 64, evidence: report(at: date))
        })
        XCTAssertEqual(try restart.reservations(), rows)
        try restart.release(id: rows[0].id)
        XCTAssertEqual(try restart.reserve { _, date in
            try proposal("two", provider: alias, evidence: report(at: date))
        }.count, 1)
    }

    func testGroupChangeRequiresBothOriginalAddresses() throws {
        let rows = try ledger.reserve { _, _ in
            try proposal("one", provider: alias, evidence: report(at: now, aliasOnly: true))
        }
        fails(.full, try ledger.reserve { _, _ in try proposal("two", slots: 3) })
        try ledger.release(id: rows[0].id)
        _ = try ledger.reserve { _, _ in try proposal("one", provider: alias) }
        fails(.unavailable, try ledger.reserve { _, _ in
            try proposal("two", provider: alias, slots: 3, evidence: report(at: now, aliasOnly: true))
        })
    }

    func testDisjointJobsAndAllOrNothingAdmission() throws {
        let work = ReservationInFlight(jobId: "live", providerId: alias, pool: "shared")
        fails(.full, try ledger.reserve { _, _ in try proposal("new", other: [work]) })
        fails(.conflict, try ledger.reserve { _, _ in try proposal("live", slots: 2, other: [work]) })
        let p = try proposal("new", slots: 2)
        fails(.conflict, try ledger.reserve { _, _ in
            .init(report: p.report, policy: p.policy, claims: p.claims + p.claims)
        })
        let q = try proposal("second", provider: alias)
        fails(.full, try ledger.reserve { _, _ in
            .init(report: q.report, policy: q.policy, claims: p.claims + q.claims)
        })
        XCTAssertEqual(try ledger.reservations(), [])
        let rows = try ledger.reserve { _, _ in p }
        fails(.conflict, try ledger.reserve { _, _ in try proposal("new", provider: alias, slots: 2) })
        XCTAssertEqual(try ledger.reservations(), rows)
    }

    func testStaleReportClockRollbackAndExpiryDuringPlanningAbort() throws {
        let rows = try ledger.reserve { _, _ in try proposal("one", slots: 2) }
        let previous = try Data(contentsOf: data)
        fails(.expired, try ledger.reserve { _, _ in
            try proposal("two", slots: 2, evidence: report(at: now.addingTimeInterval(-1)))
        })
        for offset in [-1.0, 120.0] {
            var clock = now
            let moving = ReservationLedger(directory: directory, clock: { clock })
            fails(.expired, try moving.reserve { _, _ in
                clock.addTimeInterval(offset)
                return try proposal("two", slots: 2)
            })
        }
        XCTAssertThrowsError(try ledger.reserve { _, _ in throw CancellationError() })
        XCTAssertEqual(try ledger.reservations(), rows)
        XCTAssertEqual(try Data(contentsOf: data), previous)
    }

    func testAmbiguousProfileStaleDecisionAndTighterReserveRejectTheBatch() throws {
        let p = try proposal("one")
        var ambiguous = p.report
        ambiguous.excluded += ambiguous.ranked
        fails(.unavailable, try ledger.reserve { _, _ in
            .init(report: ambiguous, policy: p.policy, claims: p.claims)
        })
        let earlier = try proposal("old", evidence: report(at: now.addingTimeInterval(-5)))
        fails(.invalid, try ledger.reserve { _, _ in
            .init(report: p.report, policy: p.policy, claims: earlier.claims)
        })
        fails(.unavailable, try ledger.reserve { _, _ in
            .init(report: p.report, policy: .init(minimumRemainingPercent: 88), claims: p.claims)
        })
        let none = try ledger.reserve { _, _ in
            ReservationProposal(report: p.report, policy: p.policy, claims: [])
        }
        XCTAssertTrue(none.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: data.path))
    }

    func testBatchOfDistinctHoldsAndMissingLockFailClosed() throws {
        let a = try proposal("one", slots: 2)
        let b = try proposal("two", provider: alias, slots: 2)
        let rows = try ledger.reserve { _, _ in
            ReservationProposal(report: a.report, policy: a.policy, claims: a.claims + b.claims)
        }
        XCTAssertEqual(rows.map(\.jobId), ["one", "two"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertEqual(try ledger.reservations(), rows)
        try ledger.release(id: rows[0].id)
        XCTAssertEqual(try ledger.reservations(), [rows[1]])
        let saved = try Data(contentsOf: data)
        try fm.removeItem(at: lock)
        fails(.unsafeStorage, try ledger.reservations())
        fails(.unsafeStorage, try ledger.reserve { _, _ in a })
        XCTAssertFalse(fm.fileExists(atPath: lock.path))
        XCTAssertEqual(try Data(contentsOf: data), saved)
    }

    func testPaidLimitsSurviveRestartsAndApplyGloballyInExactCents() throws {
        let a = try ledger.reserve { _, _ in
            try proposal("one", provider: "openrouter", slots: 4, cost: 0.10, cap: 0.30)
        }
        let b = try ledger.reserve { _, _ in
            try proposal("two", provider: "deepseek", slots: 4, cost: 0.20, cap: 1)
        }
        XCTAssertEqual(try ledger.reservations(), a + b)
        fails(.budget, try ledger.reserve { _, _ in
            try proposal("three", provider: "deepseek", slots: 4, cost: 0.01, cap: 1)
        })
        try ledger.release(id: a[0].id)
        fails(.budget, try ledger.reserve { _, _ in
            try proposal("three", provider: "openrouter", slots: 4, cost: 0.11, cap: 0.30)
        })
        XCTAssertEqual(try ledger.reservations(), b)
    }

    func testWalletDoesNotRoundUpOrIgnoreExternalAndStoredWork() throws {
        let work = ReservationInFlight(jobId: "live", providerId: "openrouter", pool: "wallet", maxCostUSD: 0.10)
        let p = try proposal("one", provider: "openrouter", slots: 4, cost: 0.10, cap: 1)
        fails(.budget, try ledger.reserve { _, _ in
            .init(report: p.report, policy: .init(maxConcurrentPerPool: 4, maxSpendUSD: 1), claims: p.claims)
        })
        _ = try ledger.reserve { _, _ in p }
        fails(.balance, try ledger.reserve { _, _ in
            try proposal("two", provider: "openrouter", slots: 4, cost: 0.10, cap: 1,
                         evidence: report(at: now, balance: 0.2999), other: [work])
        })
        fails(.budget, try ledger.reserve { _, _ in
            try proposal("two", provider: "deepseek", slots: 4, cost: 0.10, cap: 0.29, other: [work])
        })
        let invalid = ReservationInFlight(jobId: "live", providerId: "openrouter", pool: "wallet", maxCostUSD: 0.001)
        fails(.invalid, try ledger.reserve { _, _ in try proposal("two", other: [invalid]) })
        XCTAssertEqual(try ledger.reserve { _, _ in
            try proposal("two", provider: "openrouter", slots: 4, cost: 0.10, cap: 0.30,
                         evidence: report(at: now, balance: 0.30), other: [work])
        }.count, 1)
    }

    func testDamageAndMissingInitializedFileNeverResetLedger() throws {
        let rows = try ledger.reserve { _, _ in try proposal("one") }
        let original = try String(contentsOf: data, encoding: .utf8)
        for replacement in ["", "{}", original.replacingOccurrences(of: "\"one\"", with: "\"two\""),
                            original.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
                            String(repeating: " ", count: 512 * 1024 + 1)] {
            let bytes = Data(replacement.utf8)
            try bytes.write(to: data)
            fails(.corrupt, try ledger.reservations())
            fails(.corrupt, try ledger.release(id: rows[0].id))
            fails(.corrupt, try ledger.reserve { _, _ in
                XCTFail("Corruption must block planning")
                return try proposal("two")
            })
            XCTAssertEqual(try Data(contentsOf: data), bytes)
        }
        try fm.removeItem(at: data)
        fails(.corrupt, try ledger.reservations())
        fails(.corrupt, try ledger.reserve { _, _ in try proposal("two") })
    }

    func testRejectsSymlinksHardlinksAndInsecureModes() throws {
        let target = root.appendingPathComponent("target")
        try Data("untouched".utf8).write(to: target)
        try fm.createSymbolicLink(at: directory, withDestinationURL: root)
        fails(.unsafeStorage, try ledger.reserve { _, _ in try proposal("one") })
        try fm.removeItem(at: directory)
        _ = try ledger.reserve { _, _ in try proposal("one", slots: 2) }
        for url in [directory, lock, data] {
            try fm.setAttributes([.posixPermissions: url == directory ? 0o755 : 0o644], ofItemAtPath: url.path)
            fails(.unsafeStorage, try ledger.reservations())
            try fm.setAttributes([.posixPermissions: url == directory ? 0o700 : 0o600], ofItemAtPath: url.path)
        }
        for file in [lock, data] {
            let saved = root.appendingPathComponent("saved")
            try fm.linkItem(at: file, to: saved)
            fails(.unsafeStorage, try ledger.reservations())
            try fm.removeItem(at: file)
            try fm.createSymbolicLink(at: file, withDestinationURL: target)
            fails(.unsafeStorage, try ledger.reserve { _, _ in try proposal("two", slots: 2) })
            try fm.removeItem(at: file)
            try fm.moveItem(at: saved, to: file)
        }
        let pending = directory.appendingPathComponent(".reservations.pending")
        try fm.createSymbolicLink(at: pending, withDestinationURL: target)
        fails(.unsafeStorage, try ledger.reserve { _, _ in try proposal("two", slots: 2) })
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "untouched")
        XCTAssertEqual(try ledger.reservations().map(\.jobId), ["one"])
    }

    func testInterruptedReplacementNeverPromotesStagedData() throws {
        let rows = try ledger.reserve { _, _ in try proposal("one", slots: 2) }
        let pending = directory.appendingPathComponent(".reservations.pending")
        XCTAssertTrue(fm.createFile(atPath: pending.path, contents: Data("{".utf8),
                                    attributes: [.posixPermissions: 0o600]))
        XCTAssertEqual(try ledger.reservations(), rows)
        let next = try ledger.reserve { active, _ in
            XCTAssertEqual(active, rows)
            return try proposal("two", slots: 2)
        }
        XCTAssertEqual(try ledger.reservations(), rows + next)
        XCTAssertFalse(fm.fileExists(atPath: pending.path))
    }

    func testColdStartReopensOnlyTheCompetingCreatorsLockOnce() throws {
        var attempts = [Int32]()
        let storage = ReservationStorage(directory: directory) { dir, name, flags in
            attempts.append(flags)
            if attempts.count == 1 {
                let winner = Darwin.openat(dir, name, flags | O_EXCL, 0o600)
                XCTAssertGreaterThanOrEqual(winner, 0)
                Darwin.close(winner)
                errno = ENOENT
                return -1
            }
            return Darwin.openat(dir, name, flags, 0o600)
        }
        XCTAssertEqual(try storage.withLock(.reserve) { try $0.read() }, [])
        XCTAssertEqual(attempts.count, 2)
        let initial = O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW | O_CREAT
        XCTAssertEqual(attempts, [initial, initial & ~O_CREAT])
        try fm.removeItem(at: lock)
        var failed = ReservationStorage(directory: directory)
        failed.openLock = { _, _, flags in
            attempts.append(flags)
            errno = ENOENT
            return -1
        }
        attempts = []
        fails(.unsafeStorage, try failed.withLock(.reserve) { try $0.read() })
        XCTAssertEqual(attempts, [initial, initial & ~O_CREAT])
        _ = try ledger.reserve { _, _ in try proposal("established") }
        try fm.removeItem(at: lock)
        attempts = []
        fails(.unsafeStorage, try failed.withLock(.reserve) { try $0.read() })
        XCTAssertEqual(attempts, [initial & ~O_CREAT])
    }

    func testIndependentAdmissionCountsHoldsOutsideWorkAndEveryNewClaim() throws {
        let held = try ledger.reserve { _, _ in try proposal("held", provider: alias, slots: 4) }
        let outside = ReservationInFlight(jobId: "external", providerId: "codex", pool: "shared")
        let a = try proposal("a", provider: "openrouter", cost: 1, cap: 3)
        let b = try proposal("b", provider: "deepseek", cost: 2, cap: 3)
        func batch(_ limit: Int) -> ReservationProposal {
            let policy = WorkloadPolicy(maxConcurrentPerPool: 4, maxConcurrentTotal: limit,
                                        allowMetered: true, maxSpendUSD: 3)
            return ReservationProposal(report: a.report, policy: policy, claims: a.claims + b.claims,
                                       inFlight: [outside])
        }
        fails(.full, try ledger.reserve { _, _ in batch(3) })
        XCTAssertEqual(try ledger.reservations(), held)
        let admitted = try ledger.reserve { _, _ in batch(4) }
        XCTAssertEqual(admitted.map(\.jobId), ["a", "b"])
        XCTAssertEqual(try ledger.reservations(), held + admitted)
        XCTAssertFalse(try String(contentsOf: data, encoding: .utf8).contains("maxConcurrentTotal"))
    }

    func testConcurrentIndependentPoolsCompeteForOneTotalSlot() throws {
        let proposals = try (0..<12).map { index -> ReservationProposal in
            let job = "job\(index)"
            let p = index.isMultiple(of: 2) ? try proposal(job, slots: 12)
                : try proposal(job, provider: "openrouter", slots: 12, cost: 1, cap: 12)
            var policy = p.policy
            policy.maxConcurrentTotal = 1
            return .init(report: p.report, policy: policy, claims: p.claims)
        }
        DispatchQueue.concurrentPerform(iterations: proposals.count) { index in
            do {
                _ = try self.ledger.reserve { _, _ in proposals[index] }
            } catch {
                XCTAssertEqual(error as? ReservationError, .full)
            }
        }
        XCTAssertEqual(try ledger.reservations().count, 1)
    }

    func testConcurrentFirstAdmissionsThroughBothAliases() throws {
        let proposals = try (0..<12).map { try proposal("job\($0)", provider: $0.isMultiple(of: 2) ? alias : "codex") }
        DispatchQueue.concurrentPerform(iterations: proposals.count) { index in
            do {
                _ = try self.ledger.reserve { _, _ in proposals[index] }
            } catch {
                XCTAssertEqual(error as? ReservationError, .full)
            }
        }
        XCTAssertEqual(try ledger.reservations().count, 1)
    }

    func testReadersShareAndObserverSkipsContendedWrites() throws {
        XCTAssertEqual(try ledger.totals(), ReservationTotals())
        XCTAssertFalse(fm.fileExists(atPath: directory.path))
        let rows = try ledger.reserve { _, _ in try proposal("one") }
        let storage = ReservationStorage(directory: directory)
        let batch = try ReservationOutcomes.decode(Data("""
        {"outcomesVersion":1,"outcomes":[{"jobId":"one","reservationId":"\(rows[0].id)","outcome":"completed"}]}
        """.utf8))
        try storage.withLock(.inspect) { _ in
            XCTAssertEqual(try ledger.totals().slots, 1)
            XCTAssertEqual(try ledger.reconcile(batch, apply: false).results, [.wouldRelease])
            XCTAssertEqual(try ledger.reservations(), rows)
        }
        try storage.withLock(.release) { _ in
            fails(.busy, try ledger.totals())
        }
    }

    func testWaitingWriterDefersNewObserversUntilCurrentReaderFinishes() throws {
        let row = try XCTUnwrap(ledger.reserve { _, _ in try proposal("one") }.first)
        let done = expectation(description: "writer released slot")
        try ReservationStorage(directory: directory).withLock(.inspect) { _ in
            DispatchQueue.global().async {
                defer { done.fulfill() }
                do { try self.ledger.release(id: row.id) }
                catch { XCTFail("Release failed \(error)") }
            }
            // The current reader still owns a shared lock. A waiting writer
            // must stop incoming readers before it can replace the ledger.
            let deadline = DispatchTime.now() + 2
            while DispatchTime.now() < deadline {
                do {
                    let totals = try ledger.totals()
                    XCTAssertEqual(totals.slots, 1)
                }
                catch ReservationError.busy { return }
                usleep(1_000)
            }
            XCTFail("New readers were still admitted while a writer waited")
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try ledger.totals().slots, 0)
    }

    func testTotalsCountAllSlotsAndExpiredBoundsAtExclusiveDeadline() throws {
        let a = try ledger.reserve { _, _ in try proposal("one") }
        _ = try ledger.reserve { _, _ in try proposal("two", provider: "deepseek", cost: 0.10, cap: 1) }
        _ = try ledger.reserve { _, _ in try proposal("three", provider: "openrouter", cost: 0.20, cap: 1) }
        let current = try ledger.totals()
        XCTAssertEqual(current.slots, 3)
        XCTAssertEqual(current.expiredAdvice, 0)
        XCTAssertEqual(current.maxCostUSD, 0.30)
        let later = ReservationLedger(directory: directory, clock: { a[0].validUntil })
        XCTAssertEqual(try later.totals().expiredAdvice, 1)
        let expired = ReservationLedger(directory: directory, clock: { self.now.addingTimeInterval(600) })
        XCTAssertEqual(try expired.totals().expiredAdvice, 3)
        XCTAssertEqual(try expired.totals().maxCostUSD, 0.30)
        XCTAssertEqual(try expired.totals().slots, 3)
    }

    func testApplyWaitsForAdmissionAndPreservesTheNewRow() throws {
        let first = try ledger.reserve { _, _ in try proposal("one", slots: 2) }
        let batch = try ReservationOutcomes.decode(Data("""
        {"outcomesVersion":1,"outcomes":[{"jobId":"one","reservationId":"\(first[0].id)","outcome":"cancelled"}]}
        """.utf8))
        XCTAssertEqual(try ledger.reconcile(batch, apply: false).results, [.wouldRelease])
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let second = try ledger.reserve { _, _ in
            DispatchQueue.global().async {
                defer { finished.signal() }
                started.signal()
                do {
                    let applied = try self.ledger.reconcile(batch, apply: true)
                    XCTAssertEqual(applied.results, [.released])
                } catch { XCTFail("Apply failed \(error)") }
            }
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(finished.wait(timeout: .now() + 0.1), .timedOut)
            return try proposal("two", provider: alias, slots: 2)
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(try ledger.reservations(), second)
    }

    func testSeparateInstancesSerializeWithinOneProcess() throws {
        let started = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let done = expectation(description: "second instance reads committed row")
        _ = try ledger.reserve { _, _ in
            DispatchQueue.global().async {
                defer { done.fulfill() }
                started.signal()
                do {
                    _ = try self.ledger.reserve { active, _ in
                        entered.signal()
                        XCTAssertEqual(active.map(\.jobId), ["first"])
                        return try self.proposal("second", provider: self.alias)
                    }
                    XCTFail("Two instances acquired one slot")
                } catch {
                    XCTAssertEqual(error as? ReservationError, .full)
                }
            }
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(entered.wait(timeout: .now() + 0.1), .timedOut)
            return try proposal("first")
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try ledger.reservations().map(\.jobId), ["first"])
    }

    // Run this very XCTest in a second process. The child probes the held lock
    // before signaling, then competes through the public API for the same slot.
    func testCrossProcessContentionAndProcessDeath() throws {
        let envName = "AGENTMETER_RESERVATION_TEST_ROOT"
        if let path = ProcessInfo.processInfo.environment[envName] {
            let shared = URL(fileURLWithPath: path, isDirectory: true)
            guard shared.deletingLastPathComponent().path == root.deletingLastPathComponent().path,
                  UUID(uuidString: shared.lastPathComponent) != nil else { return XCTFail("Unexpected test root") }
            let dir = shared.appendingPathComponent("coordinator")
            let fd = Darwin.open(dir.appendingPathComponent("reservations.lock").path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return XCTFail("Missing parent lock") }
            let result = flock(fd, LOCK_EX | LOCK_NB)
            let error = errno
            XCTAssertEqual(result, -1)
            XCTAssertEqual(error, EWOULDBLOCK)
            Darwin.close(fd)
            try Data().write(to: shared.appendingPathComponent("contending"))
            let contender = ReservationLedger(directory: dir, clock: { self.now })
            fails(.full, try contender.reserve { active, _ in
                XCTAssertEqual(active.map(\.jobId), ["parent"])
                return try proposal("child", provider: alias)
            })
            guard testRun?.failureCount == 0 else { return }
            var started = false
            let interrupted = ReservationLedger(directory: dir, clock: {
                // The second clock read is after the stage sync, immediately
                // before rename. Bypass all Swift cleanup while holding the lock.
                if started {
                    try? self.fm.removeItem(at: self.root)
                    Darwin._exit(73)
                }
                started = true
                return self.now
            })
            _ = try interrupted.reserve { _, _ in
                try proposal("interrupted", provider: "deepseek", cost: 1, cap: 1)
            }
            return
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest",
                           "AgentMeterCoordinatorKitTests.ReservationTests/testCrossProcessContentionAndProcessDeath",
                           Bundle(for: Self.self).bundleURL.path]
        child.environment = ProcessInfo.processInfo.environment.merging([envName: root.path]) { _, new in new }
        let finished = expectation(description: "process exit while holding lock")
        child.terminationHandler = { _ in finished.fulfill() }
        defer { if child.isRunning { child.terminate() } }
        let rows = try ledger.reserve { _, _ in
            try child.run()
            let until = Date().addingTimeInterval(15)
            let signal = root.appendingPathComponent("contending").path
            while !fm.fileExists(atPath: signal), child.isRunning, Date() < until { usleep(10_000) }
            XCTAssertTrue(fm.fileExists(atPath: signal))
            return try proposal("parent")
        }
        wait(for: [finished], timeout: 10)
        guard !child.isRunning else { return XCTFail("Child did not finish") }
        XCTAssertEqual(child.terminationStatus, 73)
        let pending = directory.appendingPathComponent(".reservations.pending")
        XCTAssertTrue(fm.fileExists(atPath: pending.path))
        XCTAssertEqual(try ledger.reservations(), rows)
        try ledger.release(id: rows[0].id)
        XCTAssertFalse(fm.fileExists(atPath: pending.path))
        XCTAssertEqual(try ledger.reservations(), [])
    }
}
