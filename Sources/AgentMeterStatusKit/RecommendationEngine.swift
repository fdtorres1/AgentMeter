import Foundation

/// Pure, advisory evaluation. Only fixed identifiers and validated observations
/// cross into the report. No display strings, account metadata or errors.
public enum RecommendationEngine {
    public static func evaluate(_ snapshot: StatusSnapshot, at now: Date) -> RecommendationReport {
        var report = RecommendationReport(evaluatedAt: now, generatedAt: snapshot.generatedAt,
                                          decision: "defer", ranked: [], metered: [], excluded: [])
        let rows = Dictionary(grouping: snapshot.providers, by: { QuotaRules.isCodex($0.id) ? $0.id.lowercased() : $0.id })
        var quotaProviders: [ProviderStatus] = []
        for entries in rows.values {
            guard let provider = entries.min(by: { $0.id < $1.id }) else { continue }
            let quota = QuotaRules.isCodex(provider.id) || ["claude", "antigravity"].contains(provider.id)
            let wallet = ["openrouter", "deepseek", "venice", "moonshot", "claude-api"].contains(provider.id)
            guard quota || wallet || ["cursor", "gemini", "zai"].contains(provider.id) else { continue }

            let issue: String
            if snapshot.schemaVersion != statusSnapshotSchemaVersion { issue = "unsupported_schema" }
            else if snapshot.generatedAt > now { issue = "future_snapshot" }
            else if entries.count != 1 { issue = "duplicate_provider" }
            else if quota {
                quotaProviders.append(provider)
                continue
            } else if wallet {
                let observation = balance(provider, at: now)
                if observation.reasonCodes == ["metered_balance"] { report.metered.append(observation) }
                else { report.excluded.append(observation) }
                continue
            } else { issue = "unsupported_provider" }

            let pool = wallet ? "wallet" : "shared"
            report.excluded.append(RecommendationPool(
                poolKey: "\(provider.id)/\(pool)", providerId: provider.id, providerIds: [provider.id],
                pool: pool, funding: "unsupported", measuredAt: nil, validUntil: nil,
                reasonCodes: [issue]
            ))
        }

        for item in QuotaRules.ranked(quotaProviders, at: now) {
            let pool = quota(item, at: now)
            if item.reason == nil { report.ranked.append(pool) }
            else { report.excluded.append(pool) }
        }
        report.metered.sort { $0.poolKey < $1.poolKey }
        report.excluded.sort { $0.poolKey < $1.poolKey }
        if !report.ranked.isEmpty { report.decision = "recommend" }
        return report
    }

    private static func quota(_ item: QuotaRules.Assessment, at now: Date) -> RecommendationPool {
        let provider = item.provider
        let ids = [provider.id] + item.aliases.sorted()
        let windows = item.limits.map { limit in
            let source = limit.source
            return RecommendationWindow(
                window: limit.window.code, remainingPercent: 100 - limit.used, resetsAt: limit.reset,
                pace: source.pace.flatMap { ["under", "on", "ahead"].contains($0) ? $0 : nil },
                projectedLimitAt: source.projectedLimitAt.flatMap { $0 < limit.reset ? $0 : nil },
                projectedEndPercent: source.projectedEndPercent.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            )
        }
        let tightest = windows.min { $0.remainingPercent < $1.remainingPercent }
        var reasons = [item.reason ?? "included_quota"]
        if item.grouped { reasons.append("grouped_profiles") }
        if provider.id == "claude", provider.windows.contains(where: { $0.pool == "opus" }) {
            reasons.append("excludes_opus")
        }
        return RecommendationPool(
            poolKey: "\(ids.min() ?? provider.id)/\(item.pool)", providerId: provider.id, providerIds: ids,
            pool: item.pool, funding: "included", measuredAt: provider.asOf, validUntil: item.validUntil,
            earliestResetAt: windows.first?.resetsAt, limitingWindow: tightest?.window,
            remainingPercent: tightest?.remainingPercent, windows: windows,
            resources: credits(provider, at: now).map { [$0] } ?? [], reasonCodes: reasons
        )
    }

    private static func credits(_ provider: ProviderStatus, at now: Date) -> RecommendationResource? {
        guard provider.state == "ready" else { return nil }
        let measured: Date
        let unit: String
        let amount: Double?
        let unlimited: Bool
        if provider.id == "antigravity", let credits = provider.antigravityCredits {
            (measured, unit, amount, unlimited) = (credits.asOf, "antigravity_ai_premium_credit",
                                                    credits.remainingCredits, false)
        } else if QuotaRules.isCodex(provider.id), let credits = provider.codexCredits {
            (measured, unit, amount, unlimited) = (credits.asOf, "codex_credit",
                                                    credits.remainingCredits, credits.unlimited)
        } else { return nil }
        let expiry = measured.addingTimeInterval(QuotaRules.freshness)
        guard measured <= now, now < expiry else { return nil }
        let value = amount.flatMap(decimal)
        guard unlimited ? amount == nil : value != nil else { return nil }
        return RecommendationResource(kind: unlimited ? "unlimited" : "remaining", unit: unit,
                                      scope: "account", amount: value, measuredAt: measured, validUntil: expiry)
    }

    private static func balance(_ provider: ProviderStatus, at now: Date) -> RecommendationPool {
        var result = RecommendationPool(
            poolKey: "\(provider.id)/wallet", providerId: provider.id, providerIds: [provider.id],
            pool: "wallet", funding: "metered", measuredAt: provider.asOf, validUntil: nil
        )
        if let problem = QuotaRules.observationProblem(provider, at: now) {
            result.reasonCodes = [problem]
        } else if provider.apiUsage != nil || provider.id == "claude-api" || provider.balance?.kind == "spent" {
            result.reasonCodes = ["spend_only"]
        } else if provider.balance?.scope == "key" {
            result.reasonCodes = ["key_cap"]
        } else if let balance = provider.balance, balance.kind == "remaining", balance.scope == "account",
                  balance.unit == "USD", provider.windows.isEmpty, let measured = provider.asOf,
                  let amount = decimal(balance.amount) {
            result.validUntil = measured.addingTimeInterval(QuotaRules.freshness)
            result.resources = [RecommendationResource(kind: "remaining", unit: "USD", scope: "account",
                                                       amount: amount, measuredAt: measured, validUntil: result.validUntil)]
            result.reasonCodes = [amount > 0 ? "metered_balance" : "empty_balance"]
        } else {
            result.reasonCodes = ["unsupported_balance"]
        }
        return result
    }

    private static func decimal(_ amount: Double) -> Decimal? {
        guard amount.isFinite, amount >= 0,
              let value = Decimal(string: String(amount), locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN, Double(NSDecimalNumber(decimal: value).stringValue) == amount else { return nil }
        return value
    }
}
