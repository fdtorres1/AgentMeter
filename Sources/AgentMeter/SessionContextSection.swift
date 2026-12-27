import SwiftUI

enum SessionContextPresentation {
    struct CapacityReading {
        let contextTokens: Int
        let capacity: Int
        let direction: CountDirection

        init?(contextTokens: Int?, capacity: Int?, direction: CountDirection) {
            guard let contextTokens, contextTokens >= 0, let capacity, capacity > 0 else { return nil }
            self.contextTokens = contextTokens
            self.capacity = capacity
            self.direction = direction
        }

        var label: String { direction == .used ? L("Context used") : L("Context remaining") }
        var displayedTokens: Int { direction == .used ? contextTokens : max(0, capacity - contextTokens) }
        var fraction: Double { Double(displayedTokens) / Double(capacity) }
        var fillFraction: Double { min(1, fraction) }
        var overage: Int { max(0, contextTokens - capacity) }

        var counts: String {
            String(format: L("%@ / %@ tokens"), count(displayedTokens), count(capacity))
        }
    }

    static func count(_ value: Int?) -> String { value.map { $0.formatted() } ?? L("Unavailable") }

    static func source(_ source: SessionContextSource, accounts: [CodexAccountConfig] = []) -> String {
        if let nickname = source.friendlyName { return nickname }
        switch source.kind {
        case .antigravity: return String(format: L("Antigravity %d"), source.number)
        case .t3Profile: return String(format: L("T3 profile %d"), source.number)
        case .antigravityCLI: return String(format: L("Antigravity CLI %d"), source.number)
        case .codex:
            if source.rootPath == CodexPath.defaultHome.path { return L("Codex · Default") }
            let name = String(format: L("Codex profile %d"), source.number)
            guard let account = accounts.first(where: { $0.expandedHomeURL().path == source.rootPath }),
                  !account.label.isEmpty else { return name }
            return String(format: L("%@ · %@"), name, String(account.label.prefix(40)))
        }
    }

    static func session(_ session: SessionContextEntry) -> String {
        String(format: L("Session %d"), session.number)
    }

    static func activity(_ session: SessionContextEntry, now: Date) -> String {
        let name = self.session(session)
        guard let recency = recency(session.modifiedAt, now: now) else { return name }
        return String(format: L("%@ · updated %@"), name, recency)
    }

    static func requestRecency(_ observedAt: Date?, now: Date) -> String {
        recency(observedAt, now: now).map { String(format: L("Last request %@"), $0) }
            ?? L("Last request (time unavailable)")
    }

    static func usageRecency(_ observedAt: Date?, now: Date) -> String {
        recency(observedAt, now: now).map { String(format: L("Reported %@"), $0) }
            ?? L("Report time unavailable")
    }

    static func sourceNotice(checkedAt: Date?, now: Date, ttl: TimeInterval) -> String? {
        guard let checkedAt, checkedAt <= now else { return L("Source check time unavailable") }
        return now.timeIntervalSince(checkedAt) > ttl ? L("Source check is stale") : nil
    }

    static func percent(_ ratio: Double) -> String {
        ratio.formatted(.percent.precision(.fractionLength(0)))
    }

    private static func recency(_ date: Date?, now: Date) -> String? {
        guard let date, date <= now, date != .distantPast else { return nil }
        if now.timeIntervalSince(date) < 60 { return L("just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func prediction(_ kind: SessionCachePrediction.Kind) -> String {
        switch kind {
        case .likelyWarm: return L("Likely warm")
        case .expiring: return L("Expiring")
        case .likelyCold: return L("Likely cold")
        case .unknown: return L("Unavailable")
        case .reset: return L("Reset")
        }
    }

    static func availability(_ state: SessionContextAvailability) -> String {
        switch state {
        case .disabled: return L("Session context disabled")
        case .noSource: return L("Choose a monitored profile or manage profiles in Settings.")
        case .noSessions: return L("No sessions found in this profile.")
        case .loading: return L("Reading session metadata…")
        case .ready: return L("Session context ready")
        case .unavailable: return L("Selected session unavailable.")
        }
    }

    static func blocker(_ prediction: SessionCachePrediction, availability: SessionContextAvailability) -> String? {
        if availability != .ready { return self.availability(availability) }
        guard prediction.kind == .unknown || prediction.kind == .reset else { return nil }
        switch prediction.reason {
        case .noRequest: return L("Waiting for a completed request.")
        case .incompleteRequest: return L("A request record is incomplete.")
        case .partialHistory: return L("Limited history. Waiting for a new completed request.")
        case .missingTelemetry: return L("Request token counts are unavailable.")
        case .missingIdentity: return L("Missing model or request time")
        case .clockInvalid: return L("Invalid timestamp")
        case .sourceUnavailable: return L("Source unavailable")
        case .sourceStale: return L("Source check is stale")
        case .invalidTTL: return L("Invalid cache lifetime")
        case .checkpoint: return L("Checkpoint detected")
        case .modelChanged: return L("Model changed")
        case .effortChanged: return L("Effort changed")
        case .phaseChanged: return L("Phase changed")
        case .priorTTL, .unsupported: return nil
        }
    }
}

struct SessionContextSummary: View {
    @ObservedObject var store: SessionContextStore
    @ObservedObject var settings: SettingsStore
    let openDetails: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("Session Context")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button(L("Details"), action: openDetails)
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityLabel(L("Open Session Context in Usage Details"))
            }
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let now = timeline.date
                VStack(alignment: .leading, spacing: 4) {
                    SessionContextSwitcher(store: store, settings: settings, now: now)
                    SessionContextReadout(store: store, direction: settings.countDirection, now: now)
                }
                .font(.caption)
            }
            Divider().padding(.top, 2)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SessionContextReadout: View {
    @ObservedObject var store: SessionContextStore
    let direction: CountDirection
    let now: Date

    var body: some View {
        if store.availability == .ready {
            measuredContext
        } else if !missingPinAlreadyShown {
            Text(SessionContextPresentation.availability(store.availability)).foregroundStyle(.secondary)
        }
    }

    private var missingPinAlreadyShown: Bool {
        store.availability == .unavailable && store.configuration.selectedSessionID != nil
            && !store.sessions.contains { $0.id == store.selectedSessionID }
    }

    private var measuredContext: some View {
        // A source check can finish between timeline ticks.
        let now = max(now, Date())
        let request = store.transcript.lastRequest
        let count = request?.contextTokens
        let reading = SessionContextPresentation.CapacityReading(
            contextTokens: count, capacity: store.effectiveCapacity, direction: direction
        )
        let label = reading?.label ?? L("Context tokens")
        let missing: String
        if store.isCodex, store.transcript.invalidationReason == .checkpoint {
            missing = L("Context reset. Waiting for new usage.")
        } else if store.isCodex, store.transcript.invalidationReason == .modelChanged {
            missing = L("Model changed. Waiting for new usage.")
        } else if store.isCodex {
            missing = L("Last request total unavailable")
        } else {
            missing = request == nil ? L("No completed request available.") : L("Context tokens unavailable")
        }
        let tokens = reading?.counts ?? count.map { String(format: L("%@ context tokens"), $0.formatted()) } ?? missing
        let observedAt = request?.observedAt.flatMap { observed -> Date? in
            guard store.transcript.invalidationReason != .clockInvalid,
                  let checkedAt = store.lastCheckedAt, observed <= checkedAt else { return nil }
            return observed
        }
        let recency = request.map { _ in
            store.isCodex ? SessionContextPresentation.usageRecency(observedAt, now: now)
                : SessionContextPresentation.requestRecency(observedAt, now: now)
        }
        let partial = store.isCodex && store.hasIncompleteRecord ? L("A request record is incomplete.") : nil
        let notice = SessionContextPresentation.sourceNotice(checkedAt: store.lastCheckedAt, now: now,
                                                              ttl: store.sourceCheckLifetime)
        let overage = reading.flatMap { reading in
            reading.overage > 0 ? String(format: L("%@ tokens over capacity"), reading.overage.formatted()) : nil
        }
        let percent = reading.map { SessionContextPresentation.percent($0.fraction) }
        return VStack(alignment: .leading, spacing: 3) {
            if let reading, let percent {
                HStack {
                    Text(label).fontWeight(.medium)
                    Spacer(minLength: 8)
                    Text(percent).monospacedDigit()
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.12))
                        Capsule().fill(Color.accentColor)
                            .frame(width: proxy.size.width * reading.fillFraction)
                    }
                }
                .frame(height: 6)
            }
            if let recency {
                Text(String(format: L("%@ · %@"), tokens, recency)).foregroundStyle(.secondary)
            } else {
                Text(tokens).foregroundStyle(.secondary)
            }
            if let overage { Text(overage).foregroundStyle(.secondary) }
            if let partial { Text(partial).foregroundStyle(.secondary) }
            if let notice { Text(notice).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue([percent, tokens, recency, overage, partial, notice].compactMap { $0 }.joined(separator: ". "))
        .onChange(of: store.isCodex ? [tokens, partial] : []) { _, values in
            if !values.isEmpty { AccessibilityNotification.Announcement(values.compactMap { $0 }.joined(separator: ". ")).post() }
        }
        .onChange(of: notice) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }
}

struct SessionContextDetails: View {
    @ObservedObject var store: SessionContextStore
    @ObservedObject var settings: SettingsStore
    var focus: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Session Context")).font(.headline).accessibilityAddTraits(.isHeader)
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        SessionContextSwitcher(store: store, settings: settings, now: timeline.date)
                        Text(L("Follow latest update uses transcript file modification times."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if store.isCodex {
                        SessionContextReadout(store: store, direction: settings.countDirection, now: timeline.date)
                            .font(.caption)
                    } else {
                        SessionContextEstimate(store: store, now: timeline.date)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            requestDetails
            Group {
                if store.catalogLimited {
                    Text(L("Following and selection use only the shown subset of sessions."))
                }
                if store.historyLimited {
                    Text(L("Only recent history was read."))
                }
                if store.isCodex {
                    Text(L("Context uses the last reported request total. Input includes cached tokens. Follow tracks file updates even in background sessions."))
                } else {
                    Text(String(format: L("Estimate uses a %d-minute assumption and the last request time."),
                                Int(settings.sessionContext.validatedTTL / 60)))
                    Text(L("Routing, eviction, or prompt changes can affect cache reuse. Cold does not mean the conversation is lost."))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Divider()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: store.detailsFocusRequest, focus)
    }

    private var requestDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Last completed request")).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let request = store.transcript.lastRequest, !store.isCodex || store.availability == .ready {
                if let codex = request.codex {
                    row(L("Last request total"), SessionContextPresentation.count(codex.totalTokens))
                    row(L("Input tokens"), SessionContextPresentation.count(codex.inputTokens))
                } else {
                    row(L("Context tokens"), SessionContextPresentation.count(request.contextTokens))
                }
                row(L("New input tokens"), SessionContextPresentation.count(request.newInputTokens))
                row(L("Cache read tokens"), SessionContextPresentation.count(request.cacheReadTokens))
                row(L("Output tokens"), SessionContextPresentation.count(request.outputTokens))
                row(L("Measured reuse"), request.reuseRatio.map(SessionContextPresentation.percent) ?? L("Unavailable"))
                row(L("Model"), request.model ?? L("Unavailable"))
                if let effort = request.effort { row(L("Effort"), effort) }
                if !store.isCodex { row(L("Phase"), phase(request.phase)) }
                let observed = request.observedAt.flatMap { date in
                    !store.isCodex || date <= (store.lastCheckedAt ?? .distantPast) ? date.formatted() : nil
                }
                row(L("Observed"), observed ?? L("Unavailable"))
                if let codex = request.codex {
                    row(L("Reported context window"), SessionContextPresentation.count(codex.reportedCapacity))
                }
                if let capacity = store.configuration.effectiveCapacity(for: store.selectedSource) {
                    row(store.isCodex ? L("Manual capacity in use") : L("User-configured capacity"), capacity.formatted())
                } else if !store.isCodex {
                    row(L("Context capacity"), L("Unknown"))
                }
            } else {
                Text(L("No completed request available.")).font(.caption).foregroundStyle(.secondary)
            }
            row(L("Checked"), store.lastCheckedAt.map { $0.formatted() } ?? L("Unavailable"))
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
            Spacer(minLength: 0)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private func phase(_ value: SessionPhase) -> String {
        switch value {
        case .planning: return L("Planning")
        case .execution: return L("Execution")
        case .unknown: return L("Unknown")
        }
    }
}

private struct SessionContextEstimate: View {
    @ObservedObject var store: SessionContextStore
    let now: Date

    var body: some View {
        let prediction = store.prediction(now: max(now, Date()))
        let status = SessionContextPresentation.prediction(prediction.kind)
        let title = String(format: L("Cache estimate: %@"), status)
        let blocker = SessionContextPresentation.blocker(prediction, availability: store.availability)
        let announcement = [title, blocker].compactMap { $0 }.joined(separator: ". ")
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: symbol(prediction.kind))
                .fontWeight(.medium)
            if let blocker { Text(blocker).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Estimated cache warmth"))
        .accessibilityValue([status, blocker].compactMap { $0 }.joined(separator: ". "))
        .onChange(of: announcement) { _, message in AccessibilityNotification.Announcement(message).post() }
    }

    private func symbol(_ kind: SessionCachePrediction.Kind) -> String {
        switch kind {
        case .likelyWarm: return "checkmark.circle"
        case .expiring: return "clock"
        case .likelyCold: return "snowflake"
        case .unknown: return "questionmark.circle"
        case .reset: return "arrow.counterclockwise"
        }
    }
}

private struct SessionContextSwitcher: View {
    @ObservedObject var store: SessionContextStore
    @ObservedObject var settings: SettingsStore
    let now: Date

    private var enabledSources: [SessionContextSource] { settings.sessionContext.sources.filter(\.isEnabled) }

    var body: some View {
        if !enabledSources.isEmpty {
            Menu {
                if enabledSources.count > 1 || store.selectedSource == nil {
                    Menu(L("Profile")) {
                        Picker(L("Profile"), selection: Binding(
                            get: { store.selectedSource?.id },
                            set: { if let id = $0 { store.selectSource(id) } }
                        )) {
                            if store.selectedSource == nil {
                                Text(L("Choose a monitored profile")).tag(nil as String?)
                            }
                            ForEach(enabledSources) { source in
                                Text(SessionContextPresentation.source(source, accounts: settings.codexExtraAccounts)).tag(Optional(source.id))
                            }
                        }
                        .pickerStyle(.inline)
                    }
                }
                if store.selectedSource != nil {
                    Picker(L("Session"), selection: Binding(
                        get: { settings.sessionContext.selectedSessionID },
                        set: { store.selectSession($0) }
                    )) {
                        Text(L("Follow latest update")).tag(nil as String?)
                        if let pinned = settings.sessionContext.selectedSessionID,
                           !store.sessions.contains(where: { $0.id == pinned }) {
                            Text(L("Pinned session unavailable")).tag(Optional(pinned))
                        }
                        ForEach(store.sessions) { session in
                            Text(SessionContextPresentation.activity(session, now: now)).tag(Optional(session.id))
                        }
                    }
                    .pickerStyle(.inline)
                }
            } label: {
                Text(selectionLabel).fixedSize(horizontal: false, vertical: true)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(L("Switch monitored session"))
            .accessibilityValue(selectionLabel)
        }
    }

    private var selectionLabel: String {
        guard let source = store.selectedSource else { return L("Choose a monitored profile") }
        let mode: String
        if let selected = store.sessions.first(where: { $0.id == store.selectedSessionID }) {
            let session = SessionContextPresentation.session(selected)
            mode = settings.sessionContext.selectedSessionID == nil
                ? String(format: L("Following %@"), session)
                : String(format: L("Pinned %@"), session)
        } else {
            mode = settings.sessionContext.selectedSessionID == nil
                ? L("Follow latest update") : L("Pinned session unavailable")
        }
        let profile = SessionContextPresentation.source(source, accounts: settings.codexExtraAccounts)
        return String(format: L("%@ · %@"), profile, mode)
    }
}
