import AgentMeterStatusKit
import SwiftUI

struct ProviderUsageSections: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let visible = store.visibleProviders
        if visible.isEmpty {
            Text(L("No providers enabled. Open Settings to turn some on."))
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, provider in
                if index > 0 { Divider() }
                ProviderSection(
                    provider: provider,
                    state: store.state(for: provider.id),
                    lastSuccessfulCheck: store.lastSuccessfulChecks[provider.id],
                    settings: settings,
                    isRefreshing: store.isRefreshing(provider.id),
                    review: {
                        settings.providerReviewRequest = .init(providerID: provider.id)
                        MenuContent.closeMenuBarWindow()
                        openSettings()
                        NSApp.activate(ignoringOtherApps: true)
                    },
                    retry: { store.retryProvider(provider.id) },
                    pause: { store.setProviderMode(.off, for: provider.id) }
                )
            }
        }
    }
}

struct ProviderSection: View {
    let provider: any UsageProvider
    let state: ProviderState
    let lastSuccessfulCheck: Date?
    @ObservedObject var settings: SettingsStore
    let isRefreshing: Bool
    let review: () -> Void
    let retry: () -> Bool
    let pause: () -> Void
    @State private var retryRequested = false

    var body: some View {
        sectionContent
            .accessibilityElement(children: .contain)
            .accessibilityLabel(provider.displayName)
            .modifier(ProviderSectionAccessibilityValue(value: sectionAccessibilityValue))
            .onChange(of: isRefreshing) { _, refreshing in
                guard !refreshing, retryRequested else { return }
                retryRequested = false
                let message: String
                if case .ready = state {
                    message = L("\(provider.displayName) usage updated.")
                } else {
                    message = L("\(provider.displayName) still needs attention.")
                }
                AccessibilityNotification.Announcement(message).post()
            }
    }

    @ViewBuilder
    private var sectionContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        ProviderBadge(provider: provider, size: 18)
                        if let url = provider.dashboardURL {
                            Link(destination: url) {
                                Text(provider.displayName)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                            }
                        } else {
                            Text(provider.displayName).font(.headline)
                        }
                    }
                    if let codex = provider as? CodexProvider,
                       !codex.isPrimary,
                       let email = codex.accountEmail {
                        Text(email)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let usage = state.usage, let plan = usage.planName {
                    Text(plan)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }

            switch state {
            case .loading:
                Text(L("Loading…")).font(.caption).foregroundStyle(.secondary)
            case .error(let message):
                problemRow(message)
            case .ready(let usage):
                UsageMetersView(
                    providerName: provider.displayName,
                    usage: usage,
                    settings: settings
                )
                antigravityCreditsRow(usage)
                ResetGuidanceRows(providerID: provider.id, usage: usage)
                subscriptionRenewalRow
            case .stale(let usage, let error, let since):
                UsageMetersView(
                    providerName: provider.displayName,
                    usage: usage,
                    settings: settings,
                    includeObservationDate: true
                )
                .opacity(0.55)
                antigravityCreditsRow(usage)
                subscriptionRenewalRow
                VStack(alignment: .leading, spacing: 2) {
                    if let lastSuccessfulCheck {
                        Text(L("Last successful check \(RefreshStatus.time(lastSuccessfulCheck))"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(L("Stale since \(since.formatted(date: .abbreviated, time: .shortened))"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                problemRow(error)
            }
        }
    }

    private func problemRow(_ message: String) -> some View {
        ProviderProblemRow(
            providerName: provider.displayName,
            message: message,
            isRefreshing: isRefreshing,
            review: review,
            retry: {
                guard retry() else { return }
                retryRequested = true
                AccessibilityNotification.Announcement(L("Retrying \(provider.displayName)…")).post()
            },
            pause: {
                pause()
                AccessibilityNotification.Announcement(
                    L("\(provider.displayName) paused. Resume in Settings under Providers.")
                ).post()
            }
        )
    }

    @ViewBuilder
    private func antigravityCreditsRow(_ usage: ProviderUsage) -> some View {
        if provider.id == "antigravity" {
            AntigravityCreditsRow(credits: usage.antigravityCredits)
        }
    }

    @ViewBuilder
    private var subscriptionRenewalRow: some View {
        if provider.id == "codex" || provider.id.hasPrefix("codex:"),
           let renewal = settings.renewal(for: provider.id) {
            SubscriptionRenewalRow(renewal: renewal)
        }
    }

    private var sectionAccessibilityValue: String? {
        switch state {
        case .stale:
            return L("data is stale")
        case .error:
            return L("error")
        case .loading, .ready:
            return nil
        }
    }
}

struct ResetGuidanceRows: View {
    let providerID: String
    let usage: ProviderUsage

    var body: some View {
        let now = Date()
        let assessments = ResetGuidance.assessments(providerID: providerID, usage: usage, now: now)
        let readings = assessments.compactMap(ResetGuidance.init)
        let missingResetText = Self.missingResetText(assessments)
        ForEach(readings, id: \.pool) { reading in
            // Expire even if the menu stays open between provider refreshes.
            let expiry = min(reading.nextReset, reading.measured.addingTimeInterval(ResetGuidance.freshness))
            let lead = reading.nextReset.addingTimeInterval(-ResetGuidance.reminderLead)
            let dates = lead > now && lead < expiry ? [now, lead, expiry] : [now, expiry]
            TimelineView(.explicit(dates)) { context in
                if context.date < expiry && reading.shouldShow(at: context.date) {
                    let summary = reading.summary(now: context.date)
                    let label = reading.poolName ?? L("Before reset")
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            if let name = reading.poolName { Text(name).fontWeight(.medium) }
                            Text(summary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.caption)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(label)
                    .accessibilityValue(summary)
                    .onChange(of: reading.exhausted) { _, _ in
                        AccessibilityNotification.Announcement(L("\(label) · \(summary)")).post()
                    }
                }
            }
        }
        if let missingResetText, let measured = usage.asOf {
            let expiry = measured.addingTimeInterval(ResetGuidance.freshness)
            TimelineView(.explicit([now, expiry])) { context in
                if context.date < expiry {
                    let nextStep = L("Check /usage in Antigravity, then refresh AgentMeter before planning work.")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(missingResetText).fontWeight(.medium)
                        Text(nextStep)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(missingResetText)
                    .accessibilityValue(nextStep)
                    .onChange(of: missingResetText) { _, label in
                        AccessibilityNotification.Announcement("\(label) \(nextStep)").post()
                    }
                }
            }
        }
    }

    static func missingResetText(_ assessments: [QuotaRules.Assessment]) -> String? {
        let pools = Set(assessments.filter { $0.reason == QuotaRules.missingReset }.map(\.pool))
        switch pools {
        case ["gemini"]: return L("Gemini reset times unavailable")
        case ["thirdParty"]: return L("Claude & GPT reset times unavailable")
        case ["gemini", "thirdParty"]: return L("Gemini and Claude & GPT reset times unavailable")
        default: return nil
        }
    }
}

struct SubscriptionRenewalRow: View {
    let renewal: SubscriptionRenewal

    var body: some View {
        let next = renewal.nextRenewal(after: Date())
        let dateText = next.formatted(date: .abbreviated, time: .omitted)
        let statusText = renewal.needsReconfirmation ? L("(expected)") : L("(confirmed)")

        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "calendar")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(String(format: L("Renews %@"), dateText))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(renewal.platform.displayName) \(statusText)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Subscription renewal"))
        .accessibilityValue("\(dateText), \(renewal.platform.displayName), \(statusText)")
    }
}

private struct ProviderSectionAccessibilityValue: ViewModifier {
    let value: String?

    func body(content: Content) -> some View {
        if let value {
            content.accessibilityValue(value)
        } else {
            content
        }
    }
}

struct UsageMetersView: View {
    let providerName: String
    let usage: ProviderUsage
    @ObservedObject var settings: SettingsStore
    var includeObservationDate = false

    var body: some View {
        Group {
            if usage.windows.isEmpty && usage.balance == nil && usage.apiUsage == nil {
                Text(L("No usage data")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(usage.windows, id: \.label) { window in
                WindowMeter(
                    providerName: providerName,
                    window: window,
                    settings: settings
                )
            }
            if let apiUsage = usage.apiUsage {
                APIUsageRows(summary: apiUsage)
            } else if let balance = usage.balance {
                BalanceRow(
                    providerName: providerName,
                    balance: balance,
                    settings: settings
                )
            }
            if let asOf = usage.asOf {
                let measured = asOf.formatted(date: includeObservationDate ? .abbreviated : .omitted, time: .shortened)
                Text(usage.apiUsage == nil
                     ? L("Data as of \(measured)")
                     : L("Last checked \(measured)"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// Usage reported by the Claude Console Admin API. These values are kept
/// separate from prepaid credits because the API does not report credit balance.
private struct APIUsageRows: View {
    let summary: APIUsageSummary

    private static let prepaidCreditsURL = URL(string: "https://platform.claude.com/settings/billing")!

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Month to date (UTC)"))
                .font(.caption2)
                .foregroundStyle(.secondary)
            valueRow(label: L("API spending"), value: summary.costUSD.formatted(.currency(code: "USD")))
            valueRow(label: L("Input tokens"), value: summary.inputTokens.formatted())
            valueRow(label: L("Output tokens"), value: summary.outputTokens.formatted())
            valueRow(label: L("Cache read tokens"), value: summary.cacheReadTokens.formatted())
            valueRow(label: L("Cache creation tokens"), value: summary.cacheCreationTokens.formatted())
            if summary.isAwaitingCurrentDay() {
                Text(L("Today's totals are not yet fully reported by Anthropic."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
            }
            Text(L("Reports before \(summary.periodEnd.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: TimeZone(secondsFromGMT: 0)!))) UTC"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            valueRow(label: L("Prepaid credits"), value: L("Unavailable via API"))
            Link(L("View prepaid credits"), destination: Self.prepaidCreditsURL)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("Reporting may lag the Anthropic website. Priority Tier costs excluded."))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func valueRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.monospacedDigit())
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

private struct BalanceRow: View {
    let providerName: String
    let balance: BalanceInfo
    @ObservedObject var settings: SettingsStore

    private var isLowBalance: Bool {
        balance.kind == .remaining && balance.remaining < settings.balanceNotificationThreshold
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(balance.kind == .remaining ? L("Balance") : L("Usage")).font(.caption)
                Spacer()
                HStack(spacing: 4) {
                    Text(balance.display)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(balanceColor)
                    if isLowBalance {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                }
            }
            if balance.kind == .remaining, let used = balance.used {
                Text(L("\(balance.currencySymbol)\(BalanceInfo.format(used)) used all-time"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(balanceAccessibilityLabel)
        .accessibilityValue(balanceAccessibilityValue)
    }

    private var balanceColor: Color {
        switch balance.kind {
        case .spent:
            return .secondary
        case .remaining:
            return isLowBalance ? .orange : .green
        }
    }

    private var balanceAccessibilityLabel: String {
        String(format: L("%@ balance"), providerName)
    }

    private var balanceAccessibilityValue: String {
        var value = balance.accessibilityPhrase
        if isLowBalance {
            value = MenuBarAccessibilitySummary.appendQualifier(value, L("low balance"))
        }
        return value
    }
}

private struct WindowMeter: View {
    let providerName: String
    let window: UsageWindow
    @ObservedObject var settings: SettingsStore

    var body: some View {
        TimelineView(.periodic(from: window.meterStart(at: .now), by: UsageWindow.meterInterval)) { _ in
            meter(at: Date())
        }
    }

    private func meter(at now: Date) -> some View {
        let pace = settings.showPaceIndicator ? window.pace(at: now) : nil
        let projection = pace.flatMap { projectionText(for: $0, at: now) }
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(window.label).font(.caption)
                Spacer()
                HStack(spacing: 4) {
                    Text(settings.countDirection.percentLabel(window.usedPercent))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(color)
                    if let symbol = severity.symbolName {
                        Image(systemName: symbol)
                            .font(.caption2)
                            .foregroundStyle(color)
                            .accessibilityHidden(true)
                    }
                    if let pace {
                        PaceTooltipTrigger(
                            symbolName: paceSymbol(for: pace.status),
                            message: paceHelp(pace, projection: projection)
                        )
                    }
                }
            }
            meterBar(pace: pace)
            if let reset = window.resetDescription(style: settings.resetTimeStyle, now: now) {
                Text(reset)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(meterAccessibilityLabel)
        .accessibilityValue(meterAccessibilityValue(at: now, pace: pace, projection: projection))
    }

    private func meterBar(pace: UsagePace?) -> some View {
        let direction = settings.countDirection
        let fillFraction = min(1, max(0, direction.displayPercent(window.usedPercent) / 100))
        let markerWidth: CGFloat = 4
        return GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                    .frame(height: 6)
                Capsule()
                    .fill(color)
                    .frame(width: width * fillFraction, height: 6)
                if let pace {
                    let markerCenter = width * pace.markerFraction(direction: direction)
                    let markerOffset = max(0, min(width - markerWidth, markerCenter - markerWidth / 2))
                    Capsule()
                        .fill(.white)
                        .overlay { Capsule().strokeBorder(.black, lineWidth: 1) }
                        .frame(width: markerWidth, height: 12)
                        .offset(x: markerOffset)
                }
            }
            .frame(height: 12)
        }
        .frame(height: 12)
        .accessibilityHidden(true)
    }

    private var severity: UsageMeterSeverity {
        UsageMeterSeverity.forUsedPercent(window.usedPercent)
    }

    private var color: Color {
        switch severity {
        case .normal: return .green
        case .warning: return .yellow
        case .critical: return .red
        }
    }

    private var meterAccessibilityLabel: String {
        String(format: L("%@, %@"), providerName, window.label)
    }

    private func meterAccessibilityValue(at now: Date, pace: UsagePace?, projection: String?) -> String {
        var value = settings.countDirection.accessibilityPercentPhrase(window.usedPercent)
        if let reset = window.resetDescription(style: settings.resetTimeStyle, now: now) {
            value = "\(value), \(reset)"
        }
        if let qualifier = severity.qualifier {
            value = MenuBarAccessibilitySummary.appendQualifier(value, qualifier)
        }
        if let pace { value += ", \(paceStatusText(pace.status))" }
        if let projection { value += ", \(projection)" }
        return value
    }

    private func paceStatusText(_ status: UsagePace.Status) -> String {
        switch status {
        case .under: return L("Under pace")
        case .on: return L("On pace")
        case .ahead: return L("Ahead of pace")
        }
    }

    private func paceSymbol(for status: UsagePace.Status) -> String {
        switch status {
        case .under: return "arrow.down.right"
        case .on: return "equal"
        case .ahead: return "arrow.up.right"
        }
    }

    private func projectionText(for pace: UsagePace, at now: Date) -> String? {
        if pace.status == .ahead {
            guard let limitAt = pace.projectedLimitAt else { return nil }
            var format = Date.FormatStyle().weekday(.abbreviated).hour().minute()
            if limitAt.timeIntervalSince(now) >= 6 * 86_400 {
                format = format.month(.abbreviated).day()
            }
            return L("Estimated limit \(limitAt.formatted(format))")
        }
        guard let projected = pace.projectedEndPercent else { return nil }
        return L("~\(formattedPercent(projected)) projected by reset")
    }

    private func paceHelp(_ pace: UsagePace, projection: String?) -> String {
        let context = pace.status == .under
            ? L("Headroom remains for the rest of the window")
            : L("Expected usage \(formattedPercent(pace.expectedUsedPercent))")
        return [paceStatusText(pace.status), projection, context].compactMap { $0 }.joined(separator: ". ")
    }

    private func formattedPercent(_ value: Double) -> String {
        (value / 100).formatted(.percent.precision(.fractionLength(0)))
    }
}
