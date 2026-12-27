import SwiftUI

struct AntigravityCreditsRow: View {
    let credits: AntigravityCredits?

    nonisolated static var label: String { L("AI Premium credits") }

    nonisolated static func value(_ credits: AntigravityCredits?, locale: Locale = .current) -> String {
        guard let amount = credits?.remaining else { return L("Unavailable") }
        let useScientificNotation = (amount > 0 && amount < 0.000001) || amount >= 1_000_000_000
        let number = amount.formatted(.number.locale(locale)
            .precision(.significantDigits(1...15))
            .notation(useScientificNotation ? .scientific : .automatic))
        return String(format: L("%@ remaining"), number)
    }

    nonisolated static func spokenSummary(_ credits: AntigravityCredits) -> String {
        String(format: L("%@: %@"), label, value(credits))
    }

    var body: some View {
        let value = Self.value(credits)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(Self.label)
                Spacer(minLength: 0)
                Text(value)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.label)
            .accessibilityValue(value)

            if let upgrade = credits?.upgrade {
                Link(L("View credit options"), destination: upgrade.url)
            }
        }
        .font(.caption)
        .onChange(of: value) { _, newValue in
            AccessibilityNotification.Announcement(String(format: L("%@: %@"), Self.label, newValue)).post()
        }
    }
}
