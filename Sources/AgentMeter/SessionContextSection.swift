import SwiftUI

enum SessionContextPresentation {
    static func count(_ value: Int?) -> String { value.map { $0.formatted() } ?? L("Unavailable") }
    static func source(_ source: SessionContextSource) -> String {
        switch source.kind {
        case .antigravity: return String(format: L("Antigravity %d"), source.number)
        case .t3Profile: return String(format: L("T3 profile %d"), source.number)
        }
    }
    static func prediction(_ kind: SessionCachePrediction.Kind) -> String {
        switch kind {
        case .likelyWarm: return L("Likely warm")
        case .expiring: return L("Expiring")
        case .likelyCold: return L("Likely cold")
        case .unknown: return L("Unknown")
        case .reset: return L("Reset")
        }
    }
    static func availability(_ state: SessionContextAvailability) -> String {
        switch state {
        case .disabled: return L("Session context disabled")
        case .noSource: return L("Enable a source in Session Context settings.")
        case .noSessions: return L("No sessions found.")
        case .loading: return L("Loading session context…")
        case .ready: return L("Session context ready")
        case .unavailable: return L("Selected session unavailable.")
        }
    }
    static func reason(_ reason: SessionPredictionReason) -> String {
        switch reason {
        case .noRequest: return L("No request")
        case .incompleteRequest: return L("Incomplete request")
        case .missingTelemetry: return L("Missing telemetry")
        case .missingIdentity: return L("Missing model or request time")
        case .clockInvalid: return L("Invalid timestamp")
        case .sourceUnavailable: return L("Source unavailable")
        case .sourceStale: return L("Source check is stale")
        case .invalidTTL: return L("Invalid cache lifetime")
        case .checkpoint: return L("Checkpoint detected")
        case .modelChanged: return L("Model changed")
        case .effortChanged: return L("Effort changed")
        case .phaseChanged: return L("Phase changed")
        case .priorTTL: return L("Based on assumed lifetime")
        }
    }
}

struct SessionContextSection: View {
    @ObservedObject var store: SessionContextStore
    @ObservedObject var settings: SettingsStore
    @State private var announcedKind: SessionCachePrediction.Kind?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Session Context")).font(.headline)
            if !settings.sessionContext.sources.filter(\.isEnabled).isEmpty {
                Picker(L("Source"), selection: Binding(
                    get: { store.selectedSource?.id ?? "" }, set: { store.selectSource($0) })) {
                    Text(L("Choose a source")).tag("")
                    ForEach(settings.sessionContext.sources.filter(\.isEnabled)) { source in
                        Text(SessionContextPresentation.source(source)).tag(source.id)
                    }
                }
                Picker(L("Session"), selection: Binding(
                    get: { settings.sessionContext.selectedSessionID ?? "" },
                    set: { store.selectSession($0.isEmpty ? nil : $0) })) {
                    Text(L("Follow most recent")).tag("")
                    if let pinned = settings.sessionContext.selectedSessionID,
                       !store.sessions.contains(where: { $0.id == pinned }) {
                        Text(L("Selected session unavailable.")).tag(pinned)
                    }
                    ForEach(store.sessions) { session in
                        Text(String(format: L("Session %d"), session.number)).tag(session.id)
                    }
                }
                Text(L("Most recent is based on file modification, not foreground activity."))
                    .font(.caption).foregroundStyle(.secondary)
                if settings.sessionContext.selectedSessionID == nil,
                   let selected = store.sessions.first(where: { $0.id == store.selectedSessionID }) {
                    Text(String(format: L("Following Session %d"), selected.number))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if store.availability != .ready {
                Text(SessionContextPresentation.availability(store.availability)).foregroundStyle(.secondary)
            } else {
                if let request = store.transcript.lastRequest {
                    Text(L("Last completed request")).font(.subheadline)
                    row(L("Context tokens"), SessionContextPresentation.count(request.contextTokens))
                    if let capacity = settings.sessionContext.validatedCapacity, let count = request.contextTokens {
                        ProgressView(value: min(1, Double(count) / Double(capacity)))
                            .accessibilityLabel(L("User-configured capacity"))
                            .accessibilityValue("\(count.formatted()) / \(capacity.formatted())")
                        row(L("User-configured capacity"), capacity.formatted())
                    }
                    row(L("New input tokens"), SessionContextPresentation.count(request.newInputTokens))
                    row(L("Cache read tokens"), SessionContextPresentation.count(request.cacheReadTokens))
                    row(L("Output tokens"), SessionContextPresentation.count(request.outputTokens))
                    row(L("Measured reuse"), request.reuseRatio.map { "\(Int(($0 * 100).rounded()))%" } ?? L("Unavailable"))
                    if let model = request.model { row(L("Model"), model) }
                    if let effort = request.effort { row(L("Effort"), effort) }
                    switch request.phase {
                    case .planning: row(L("Phase"), L("Planning"))
                    case .execution: row(L("Phase"), L("Execution"))
                    case .unknown: EmptyView()
                    }
                    if let observed = request.observedAt { row(L("Observed"), observed.formatted()) }
                } else { Text(L("No completed request available.")).foregroundStyle(.secondary) }
                if let checked = store.lastCheckedAt { row(L("Checked"), checked.formatted()) }
            }
            if store.catalogLimited { Text(L("Following and selection use only the shown subset of sessions.")).font(.caption) }
            if store.historyLimited { Text(L("Only recent history was read. Estimates resume after a fresh complete request.")).font(.caption) }
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                let prediction = store.prediction(now: timeline.date)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Estimated cache warmth")).fontWeight(.semibold)
                    let title = SessionContextPresentation.prediction(prediction.kind)
                    Label(title, systemImage: symbol(prediction.kind))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(L("Estimated cache warmth"))
                        .accessibilityValue(title)
                    Text(SessionContextPresentation.reason(prediction.reason))
                    if let remaining = prediction.remainingSeconds, remaining > 0 {
                        Text(String(format: L("Approximately %d seconds remaining"), Int(ceil(remaining))))
                    }
                    Text(String(format: L("Estimate uses a %d-minute assumption and the last request time."), Int(settings.sessionContext.validatedTTL / 60)))
                    Text(L("Routing, eviction, or prompt changes can affect cache reuse. Cold does not mean the conversation is lost."))
                }
                .font(.caption).foregroundStyle(.secondary)
                .onChange(of: prediction.kind) { _, kind in
                    if announcedKind != kind {
                        announcedKind = kind
                        AccessibilityNotification.Announcement(SessionContextPresentation.prediction(kind)).post()
                    }
                }
            }
            Divider()
        }
        .onChange(of: store.availability) { _, value in
            AccessibilityNotification.Announcement(SessionContextPresentation.availability(value)).post()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label); Spacer(); Text(value).textSelection(.enabled) }
            .font(.caption)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label).accessibilityValue(value)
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
