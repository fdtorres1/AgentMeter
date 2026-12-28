import Foundation

enum RecommendationTable {
    static func render(_ report: RecommendationReport) -> String {
        let dates = ISO8601DateFormatter()
        var sections: [String] = [
            report.ranked.isEmpty ? "Defer. No eligible included quota pool." : "Eligible included quota pools"
        ]

        if !report.ranked.isEmpty {
            let rows = report.ranked.enumerated().map { index, pool in
                let limit = pool.remainingPercent.map { percent in
                    [pool.limitingWindow, "\(StatusTable.formatAmount(percent))% left"]
                        .compactMap { $0 }.joined(separator: " ")
                }
                return [
                    String(index + 1), profile(pool), pool.pool, limit ?? "-",
                    pool.earliestResetAt.map(dates.string(from:)) ?? "-",
                    pool.validUntil.map(dates.string(from:)) ?? "-"
                ]
            }
            sections.append(table(["#", "PROFILE", "POOL", "LIMITING WINDOW", "NEXT RESET (UTC)", "VALID UNTIL (UTC)"], rows))
        }

        if !report.metered.isEmpty {
            let rows = report.metered.map { pool in
                let resources = pool.resources.map { resource in
                    let amount = resource.amount.map { NSDecimalNumber(decimal: $0).stringValue } ?? "unavailable"
                    return "\(resource.kind) \(amount) \(resource.unit) (\(resource.scope))"
                }
                return [profile(pool), pool.pool, resources.joined(separator: ", "),
                        pool.validUntil.map(dates.string(from:)) ?? "-"]
            }
            sections.append("\nMetered observations (authorization required)")
            sections.append(table(["PROFILE", "POOL", "RESOURCES", "VALID UNTIL (UTC)"], rows))
        }

        if !report.excluded.isEmpty {
            let rows = report.excluded.map { pool in
                [profile(pool), pool.pool, pool.reasonCodes.joined(separator: ", ")]
            }
            sections.append("\nExcluded pools")
            sections.append(table(["PROFILE", "POOL", "REASONS"], rows))
            if report.excluded.contains(where: { $0.reasonCodes.contains(QuotaRules.missingReset) }) {
                sections.append("\nAntigravity did not report all reset times for the affected pools. Check /usage in Antigravity, then refresh AgentMeter and run the recommendation again.")
            }
        }
        return sections.joined(separator: "\n")
    }

    private static func profile(_ pool: RecommendationPool) -> String {
        let aliases = pool.providerIds.count - 1
        let label = aliases > 0 ? "\(pool.providerId) (+\(aliases))" : pool.providerId
        return pool.reasonCodes.contains("excludes_opus") ? label + " (excludes Opus)" : label
    }

    private static func table(_ headings: [String], _ rows: [[String]]) -> String {
        let allRows = [headings] + rows
        let widths = headings.indices.dropLast().map { column in
            allRows.map { $0[column].utf16.count }.max() ?? 0
        }
        return allRows.map { row in
            let padded = zip(row, widths).map { cell, width in
                cell.padding(toLength: width, withPad: " ", startingAt: 0)
            }
            return (padded + row.suffix(1)).joined(separator: "  ")
        }.joined(separator: "\n")
    }
}
