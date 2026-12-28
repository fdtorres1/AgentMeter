import AgentMeterCoordinatorKit
import SwiftUI

enum ReservationObservation: Equatable, Sendable {
    case empty
    case held(ReservationTotals)
    case unavailable

    static func read(
        using load: @escaping @Sendable () throws -> ReservationTotals = { try ReservationLedger().totals() }
    ) async -> Self {
        await Task.detached(priority: .utility) {
            do {
                let totals = try load()
                return totals.slots == 0 ? Self.empty : .held(totals)
            } catch {
                return Self.unavailable
            }
        }.value
    }
}

struct ReservationSummary: View {
    let observation: ReservationObservation
    var localize: (String.LocalizationValue) -> String = L
    var locale: Locale = .current

    private var title: String { localize("Local reservations") }
    private var slots: String { localize("Slots held") }
    private var cost: String { localize("Maximum total cost (USD)") }
    private var expired: String { localize("Expired recommendations") }
    private var guidance: String {
        localize("These slots stay reserved. Check job outcomes before releasing them.")
    }
    private var unavailable: String { localize("Can’t read reservations. Retrying automatically.") }

    private func amount(_ totals: ReservationTotals) -> String {
        totals.maxCostUSD.formatted(.number.locale(locale).precision(.fractionLength(2)))
    }

    var announcement: String {
        switch observation {
        case .empty: return localize("No local reservations.")
        case .unavailable: return unavailable
        case .held(let totals):
            var text = "\(title). \(slots), \(totals.slots). \(cost), \(amount(totals))."
            if totals.expiredAdvice > 0 { text += " \(expired), \(totals.expiredAdvice). \(guidance)" }
            return text
        }
    }

    var body: some View {
        if observation != .empty {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                switch observation {
                case .held(let totals):
                    row(slots, String(totals.slots))
                    row(cost, amount(totals))
                    if totals.expiredAdvice > 0 {
                        row(expired, String(totals.expiredAdvice), warning: true)
                        Text(guidance).foregroundStyle(.secondary)
                    }
                case .unavailable:
                    Label(unavailable, systemImage: "exclamationmark.triangle")
                case .empty:
                    EmptyView()
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
    }

    private func row(_ label: String, _ value: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if warning { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
            Text(label)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}
