import Foundation
import AgentMeterStatusKit

/// Shared cache-free HTTP session. Responses are tiny JSON blobs fetched once
/// a minute; URLCache would only hold memory for data we never reuse.
enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()
}

struct UsagePace: Equatable {
    enum Status: String {
        case under, on, ahead
    }

    let status: Status
    let expectedUsedPercent: Double
    let projectedEndPercent: Double?
    let projectedLimitAt: Date?

    func markerFraction(direction: CountDirection) -> Double {
        direction.displayPercent(expectedUsedPercent) / 100
    }
}

/// One rate-limit window (e.g. Codex 5h window, Cursor monthly plan usage).
struct UsageWindow: Equatable {
    /// Internal grouping for reset guidance. Display labels can change with locale.
    enum Pool: String {
        case shared, opus, gemini, thirdParty
    }

    let label: String
    let usedPercent: Double
    let resetsAt: Date?
    let windowDuration: TimeInterval?
    let pool: Pool

    init(label: String, usedPercent: Double, resetsAt: Date?, windowDuration: TimeInterval? = nil,
         pool: Pool = .shared) {
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.windowDuration = windowDuration
        self.pool = pool
    }

    func pace(at now: Date) -> UsagePace? {
        guard let resetsAt, let windowDuration, windowDuration.isFinite,
              windowDuration > 0, usedPercent.isFinite else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0, remaining <= windowDuration else { return nil }
        let elapsed = windowDuration - remaining
        let elapsedFraction = elapsed / windowDuration
        guard elapsedFraction >= 0.01 else { return nil }

        let expectedUsedPercent = elapsedFraction * 100
        let delta = usedPercent - expectedUsedPercent
        let status: UsagePace.Status
        switch delta {
        case ..<(-5): status = .under
        case ...5: status = .on
        default: status = .ahead
        }

        var projectedEndPercent: Double?
        var projectedLimitAt: Date?
        if usedPercent > 0, usedPercent < 100, (elapsed >= 300 || elapsedFraction >= 0.02) {
            // Extrapolate the average rate over the whole window.
            let endPercent = usedPercent / elapsedFraction
            projectedEndPercent = endPercent
            if endPercent > 100 {
                let windowStart = resetsAt.addingTimeInterval(-windowDuration)
                let timeToFull = windowDuration * (100 / endPercent)
                let limitAt = windowStart.addingTimeInterval(timeToFull)
                if limitAt < resetsAt { projectedLimitAt = limitAt }
            }
        }

        return UsagePace(
            status: status,
            expectedUsedPercent: expectedUsedPercent,
            projectedEndPercent: projectedEndPercent,
            projectedLimitAt: projectedLimitAt
        )
    }

    var remainingDescription: String? {
        resetDescription(style: .relative)
    }

    /// Keep 30-second pace updates, aligned with the countdown minute boundaries
    /// even if the menu was opened between two ticks.
    static let meterInterval: TimeInterval = 30

    func meterStart(at now: Date) -> Date {
        guard let resetsAt else { return now }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0 else { return now }
        let interval = Self.meterInterval
        return resetsAt.addingTimeInterval(-ceil(remaining / interval) * interval)
    }

    /// Both the provider meter and the next-reset summary round up to the
    /// next minute. A window still open for a few seconds must not read 0m.
    static func countdown(until reset: Date, now: Date, spoken: Bool = false) -> String? {
        let seconds = reset.timeIntervalSince(now)
        guard seconds.isFinite, seconds > 0 else { return nil }
        if seconds < 60 { return spoken ? L("less than a minute") : L("<1m") }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 2
        formatter.zeroFormattingBehavior = .dropAll
        formatter.unitsStyle = spoken ? .full : .abbreviated
        return formatter.string(from: ceil(seconds / 60) * 60)
    }

    func resetDescription(style: ResetTimeStyle, now: Date = Date()) -> String? {
        guard let resetsAt else { return nil }
        switch style {
        case .relative:
            guard let duration = Self.countdown(until: resetsAt, now: now) else { return L("resets soon") }
            return L("resets in \(duration)")
        case .absolute:
            let calendar = Calendar.current
            let includeYear = calendar.component(.year, from: resetsAt)
                != calendar.component(.year, from: now)
            var format = Date.FormatStyle().month(.abbreviated).day().hour().minute()
            if includeYear { format = format.year() }
            let date = resetsAt.formatted(format)
            let interval = resetsAt.timeIntervalSince(now)
            guard interval > 0 else { return L("resets soon") }
            let duration: String
            if interval < 60 {
                duration = L("less than a minute")
            } else if interval >= 86_400 {
                var days = Int(interval) / 86_400
                var hours = Int(((interval - Double(days * 86_400)) / 3_600).rounded())
                if hours == 24 { days += 1; hours = 0 }
                duration = "\(days) \(L(days == 1 ? "day" : "days")) \(hours) \(L(hours == 1 ? "hour" : "hours"))"
            } else if interval >= 3_600 {
                var hours = Int(interval) / 3_600
                var minutes = Int(((interval - Double(hours * 3_600)) / 60).rounded())
                if minutes == 60 { hours += 1; minutes = 0 }
                if hours == 24 {
                    duration = "1 \(L("day")) 0 \(L("hours"))"
                } else {
                    duration = "\(hours) \(L(hours == 1 ? "hour" : "hours")) \(minutes) \(L(minutes == 1 ? "minute" : "minutes"))"
                }
            } else {
                let minutes = Int((interval / 60).rounded())
                if minutes == 60 {
                    duration = "1 \(L("hour")) 0 \(L("minutes"))"
                } else {
                    duration = "\(max(1, minutes)) \(L(minutes == 1 ? "minute" : "minutes"))"
                }
            }
            return L("resets \(date) (\(duration))")
        }
    }
}

enum BalanceKind: Equatable {
    case remaining
    case spent
}

/// Monetary usage for pay-as-you-go providers. Most report a remaining
/// balance; key-scoped APIs may only report spend.
struct BalanceInfo: Equatable {
    let remaining: Double
    /// Lifetime or period spend, when the provider reports it.
    let used: Double?
    /// e.g. "$", "¥", or "VCU " — prefixed to amounts as-is.
    let currencySymbol: String
    let kind: BalanceKind
    /// Supplied by the provider adapter only when supported by its response.
    let unit: String?
    let scope: String?

    init(
        remaining: Double,
        used: Double?,
        currencySymbol: String,
        kind: BalanceKind = .remaining,
        unit: String? = nil,
        scope: String? = nil
    ) {
        self.remaining = remaining
        self.used = used
        self.currencySymbol = currencySymbol
        self.kind = kind
        self.unit = unit
        self.scope = scope
    }

    var display: String {
        switch kind {
        case .remaining:
            L("\(currencySymbol)\(Self.format(remaining)) left")
        case .spent:
            L("\(currencySymbol)\(Self.format(remaining)) used")
        }
    }

    /// Compact form for the menu bar, e.g. "$12".
    var shortDisplay: String {
        "\(currencySymbol)\(Self.format(remaining, compact: true))"
    }

    static func format(_ value: Double, compact: Bool = false) -> String {
        if compact, value >= 10 {
            return String(format: "%.0f", value)
        }
        return value == value.rounded() && value < 1000
            ? String(format: "%.0f", value)
            : String(format: "%.2f", value)
    }
}

/// Organization API reporting for a UTC calendar-month interval. Token
/// categories are disjoint; prepaid credits are not available in this report.
struct APIUsageSummary: Equatable, Sendable {
    let costUSD: Double
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let cacheCreationTokens: Int
    let periodStart: Date
    let periodEnd: Date

    func isAwaitingCurrentDay(now: Date = Date()) -> Bool {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        return periodEnd <= utc.startOfDay(for: now)
    }
}

/// Normalized usage snapshot for one provider.
struct ProviderUsage: Equatable {
    let planName: String?
    let windows: [UsageWindow]
    /// When the underlying data was produced. For API reports without a source
    /// freshness timestamp, this is the last check; apiUsage.periodEnd is coverage.
    let asOf: Date?
    /// Balance readout for pay-as-you-go providers (may coexist with windows).
    var balance: BalanceInfo?
    var apiUsage: APIUsageSummary?
    var antigravityCredits: AntigravityCredits?
    var codexAccountIdentity: CodexAccountIdentity?
    var codexCredits: CodexCreditsStatus?

    init(planName: String?, windows: [UsageWindow], asOf: Date?, balance: BalanceInfo? = nil, apiUsage: APIUsageSummary? = nil) {
        self.planName = planName
        self.windows = windows
        self.asOf = asOf
        self.balance = balance
        self.apiUsage = apiUsage
    }

    /// The most constrained window, used for the menu bar summary.
    var worstWindow: UsageWindow? {
        windows.max(by: { $0.usedPercent < $1.usedPercent })
    }

    /// Menu bar summary: percent when windows exist, balance otherwise.
    func menuSummary(direction: CountDirection) -> String? {
        if let worst = worstWindow {
            return direction.percentLabel(worst.usedPercent, menuBar: true)
        }
        return balance?.shortDisplay
    }
}

enum ProviderState: Equatable {
    case loading
    case ready(ProviderUsage)
    /// Last-known data shown dimmed after a fetch failure.
    case stale(ProviderUsage, error: String, since: Date)
    case error(String)

    var usage: ProviderUsage? {
        switch self {
        case .ready(let usage), .stale(let usage, _, _):
            return usage
        case .loading, .error:
            return nil
        }
    }

    /// Pure transition when a provider fetch fails.
    nonisolated static func nextState(
        after previous: ProviderState,
        failure message: String,
        at date: Date
    ) -> ProviderState {
        switch previous {
        case .ready(let usage):
            return .stale(usage, error: message, since: date)
        case .stale(let usage, _, let since):
            return .stale(usage, error: message, since: since)
        case .loading, .error:
            return .error(message)
        }
    }
}
