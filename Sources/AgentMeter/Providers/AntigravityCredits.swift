import Foundation

struct AntigravityCredits: Equatable, Sendable {
    let remaining: Double
    let asOf: Date
    var upgrade: AntigravityCreditUpgrade?
}

enum AntigravityCreditUpgrade: String, Sendable {
    case googleOne = "https://antigravity.google/g1-upgrade"
    case googleOneCredits = "https://antigravity.google/g1-credits"

    var url: URL { URL(string: rawValue)! }
}

extension AntigravityCLIClient {
    struct CreditsReading: Equatable, Sendable {
        let remaining: Double
        var upgrade: AntigravityCreditUpgrade?
    }

    nonisolated static func fetchRemainingCredits() async throws -> CreditsReading {
        guard let executable = verifiedCreditsExecutable() else { throw AntigravityCLIError.cliOutdated }
        return try await fetchRemainingCredits(executable: executable)
    }

    nonisolated static func fetchRemainingCredits(
        executable: URL, timeout: TimeInterval = defaultHardTimeout
    ) async throws -> CreditsReading {
        let output = try await runProcess(
            executable: executable,
            arguments: ["-p", "/credits", "--output-format", "json", "--print-timeout", "\(defaultPrintTimeoutSeconds)s"],
            timeout: timeout
        )
        return try parseRemainingCredits(output)
    }

    nonisolated static func parseRemainingCredits(_ output: ProcessOutput) throws -> CreditsReading {
        // Accept only a successful slash-command result. There is no chat or
        // plain-text fallback and no response body is propagated to callers.
        guard output.exitCode == 0,
              let report = try? JSONDecoder().decode(CreditsReport.self, from: output.stdout),
              report.status == "SUCCESS", report.command.name == "credits",
              report.numTurns == nil || report.numTurns == 0,
              report.command.data.remainingCredits.isFinite, report.command.data.remainingCredits >= 0 else {
            throw AntigravityCLIError.unexpectedResponse
        }
        return CreditsReading(remaining: max(0, report.command.data.remainingCredits), upgrade: report.command.data.upgrade)
    }

    private struct CreditsReport: Decodable {
        let status: String
        let command: Command
        let numTurns: Int?

        private enum CodingKeys: String, CodingKey {
            case status, command
            case numTurns = "num_turns"
        }

        struct Command: Decodable {
            let name: String
            let data: CreditsData
        }

        struct CreditsData: Decodable {
            let remainingCredits: Double
            let upgrade: AntigravityCreditUpgrade?

            private enum CodingKeys: String, CodingKey {
                case remainingCredits = "remaining_credits"
                case upgradeURI = "upgrade_uri"
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                remainingCredits = try values.decode(Double.self, forKey: .remainingCredits)
                upgrade = (try? values.decode(String.self, forKey: .upgradeURI))
                    .flatMap(AntigravityCreditUpgrade.init(rawValue:))
            }
        }
    }
}

actor AntigravityCreditsCache {
    private static let successTTL: TimeInterval = 300
    private static let failureCooldown: TimeInterval = 60

    private var cached: AntigravityCredits?
    private var failedAt: Date?
    private var inFlight: Task<AntigravityCredits?, Never>?
    private var generation = 0

    func current(at now: Date) -> AntigravityCredits? {
        guard let cached, now >= cached.asOf,
              now.timeIntervalSince(cached.asOf) < Self.successTTL else { return nil }
        return cached
    }

    func fetch(
        clock: @escaping @Sendable () -> Date,
        forceRefresh: Bool,
        load: @escaping @Sendable () async throws -> AntigravityCLIClient.CreditsReading
    ) async -> AntigravityCredits? {
        guard !Task.isCancelled else { return nil }
        if let inFlight { return await inFlight.value }
        let now = clock()
        if let failedAt, now >= failedAt,
           now.timeIntervalSince(failedAt) < Self.failureCooldown { return nil }
        if !forceRefresh, let cached = current(at: now) { return cached }

        let startingGeneration = generation
        let task = Task<AntigravityCredits?, Never> {
            let reading = try? await load()
            guard generation == startingGeneration else { return nil }
            inFlight = nil
            let measuredAt = clock()
            guard let reading, reading.remaining.isFinite, reading.remaining >= 0 else {
                cached = nil
                failedAt = measuredAt
                return nil
            }
            let result = AntigravityCredits(remaining: reading.remaining, asOf: measuredAt, upgrade: reading.upgrade)
            cached = result
            failedAt = nil
            return result
        }
        inFlight = task
        return await task.value
    }

    func reset(keepCooldown: Bool = false) {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        cached = nil
        if !keepCooldown { failedAt = nil }
    }
}
