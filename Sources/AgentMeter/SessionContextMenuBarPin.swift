import Foundation

/// A presentation of the independently monitored session's last measured context.
struct SessionContextMenuBarPin {
    enum Status: Equatable { case measured, overCapacity, inactive, unavailable, loading, stale, invalidClock }

    let text: String
    let accessibilityDescription: String
    let status: Status

    var severity: MenuBarSeverity {
        switch status {
        case .overCapacity: return .warning
        case .stale, .invalidClock: return .stale
        default: return .normal
        }
    }

    private init(value: String, spoken: String, status: Status) {
        text = String(format: L("Ctx %@"), value)
        accessibilityDescription = "\(L("Session Context")). \(spoken)"
        self.status = status
    }

    init(
        availability: SessionContextAvailability,
        hasApprovedProfiles: Bool,
        transcript: SessionTranscriptState,
        capacity: Int?,
        direction: CountDirection,
        checkedAt: Date?,
        now: Date,
        ttl: TimeInterval,
        locale: Locale = .current
    ) {
        guard availability == .ready else {
            switch availability {
            case .disabled where hasApprovedProfiles:
                self.init(value: L("paused"), spoken: L("Session monitoring is paused"), status: .inactive)
            case .disabled:
                self.init(value: L("Off"), spoken: L("Session context disabled"), status: .inactive)
            case .loading:
                self.init(value: "…", spoken: SessionContextPresentation.availability(availability), status: .loading)
            default:
                self.init(value: "—", spoken: SessionContextPresentation.availability(availability), status: .unavailable)
            }
            return
        }
        guard let checkedAt, now.timeIntervalSince(checkedAt).isFinite, checkedAt <= now,
              transcript.invalidationReason != .clockInvalid,
              transcript.lastRequest?.observedAt.map({ $0 <= checkedAt }) ?? true else {
            self.init(value: "—", spoken: L("Session timestamps are unavailable or invalid"), status: .invalidClock)
            return
        }
        guard now.timeIntervalSince(checkedAt) <= ttl else {
            self.init(value: L("stale"), spoken: L("Source check is stale"), status: .stale)
            return
        }
        guard let request = transcript.lastRequest else {
            self.init(value: "—", spoken: L("Waiting for a completed request."), status: .unavailable)
            return
        }
        guard let count = request.contextTokens, count >= 0 else {
            self.init(value: "—", spoken: L("Context tokens unavailable"), status: .unavailable)
            return
        }
        let measured = String(format: L("%@ context tokens"), count.formatted(.number.locale(locale)))
        var spoken = [L("Last completed request"), measured]
        guard let reading = SessionContextPresentation.CapacityReading(
            contextTokens: count, capacity: capacity, direction: direction
        ) else {
            let compactCount = count.formatted(.number.notation(.compactName)
                .precision(.significantDigits(1...3)).locale(locale))
            self.init(value: compactCount, spoken: spoken.joined(separator: ". "), status: .measured)
            return
        }
        // Rounding can otherwise imply that the last few tokens are gone.
        let style = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0)).locale(locale)
        let fraction = reading.fillFraction
        let percent: String
        if fraction > 0 && fraction < 0.01 {
            percent = String(format: L("<%@"), 0.01.formatted(style))
        } else if fraction > 0.99 && fraction < 1 {
            percent = String(format: L(">%@"), 0.99.formatted(style))
        } else {
            percent = fraction.formatted(style)
        }
        spoken.append(String(format: L("%@, %@"), reading.label, reading.counts))
        let visible: String
        if reading.overage > 0 {
            let overage = reading.overage.formatted(.number.locale(locale))
            spoken.append(String(format: L("%@ tokens over capacity"), overage))
            visible = String(format: direction == .used ? L("%@+ used") : L("%@ left (over)"), percent)
        } else {
            visible = String(format: direction == .used ? L("%@ used") : L("%@ left"), percent)
        }
        self.init(value: visible, spoken: spoken.joined(separator: ". "),
                  status: reading.overage > 0 ? .overCapacity : .measured)
    }
}
