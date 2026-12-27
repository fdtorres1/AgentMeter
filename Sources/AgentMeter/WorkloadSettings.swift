import SwiftUI
import AgentMeterStatusKit

/// The draft never changes the saved policy or the CLI snapshot until Save.
struct WorkloadSettingsDraft {
    var policy: WorkloadPolicy
    var amount: String
    let locale: Locale

    init(policy: WorkloadPolicy, locale: Locale = .current) {
        self.policy = policy
        self.locale = locale
        var value = policy.maxSpendUSD
        amount = value > 0 ? NSDecimalString(&value, locale) : ""
    }

    var validated: WorkloadPolicy? {
        var result = policy
        if policy.allowMetered {
            // Decimal(string:) alone accepts partial parses, e.g. "1.2.3".
            let text = amount.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf8.count <= 16 else { return nil }
            let parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
            guard parts.count <= 2,
                  parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  parts.count == 1 || parts[1].count <= 2,
                  let cap = Decimal(string: text, locale: locale), cap > 0 else { return nil }
            result.maxSpendUSD = cap
        } else {
            result.maxSpendUSD = 0
        }
        guard (try? result.validate()) != nil else { return nil }
        return result
    }
}

struct WorkloadSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: WorkloadSettingsDraft
    private let save: (WorkloadPolicy) -> Void

    init(policy: WorkloadPolicy, save: @escaping (WorkloadPolicy) -> Void) {
        _draft = State(initialValue: WorkloadSettingsDraft(policy: policy))
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(L("Workload planning")).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                hint(L("These defaults help local agents distribute jobs. Agents can adjust quota preferences in each request."))
            }
            Divider()
            Toggle(L("Prefer included quota"), isOn: $draft.policy.preferSubscriptions)
            Toggle(L("Prefer earlier resets"), isOn: $draft.policy.prioritizeExpiringQuota)
            Stepper(value: $draft.policy.minimumRemainingPercent, in: 0...100) {
                HStack {
                    Text(L("Minimum remaining per window"))
                    Spacer()
                    Text(reserveLabel).monospacedDigit()
                }
            }
            .accessibilityLabel(L("Minimum remaining per window"))
            .accessibilityValue(reserveLabel)
            VStack(alignment: .leading, spacing: 5) {
                Stepper(value: $draft.policy.maxConcurrentPerPool, in: 1...64) {
                    HStack {
                        Text(L("Concurrent jobs per pool"))
                        Spacer()
                        Text(draft.policy.maxConcurrentPerPool, format: .number).monospacedDigit()
                    }
                }
                .accessibilityLabel(L("Concurrent jobs per pool"))
                .accessibilityValue(draft.policy.maxConcurrentPerPool.formatted())
                hint(L("Count running jobs toward the limit. Profiles that share a quota count together."))
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Toggle(L("Allow paid suggestions"), isOn: $draft.policy.allowMetered)
                if draft.policy.allowMetered {
                    LabeledContent(L("Maximum per plan (USD)")) {
                        TextField("", text: $draft.amount)
                            .accessibilityLabel(L("Maximum per plan (USD)"))
                            .multilineTextAlignment(.trailing)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                    }
                    if draft.validated == nil {
                        Label(L("Enter an amount from 0.01 to 1,000,000 USD with up to two decimal places."),
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                hint(L("Paid suggestions also require a budget and cost limit in the request. AgentMeter suggests assignments. Your agent controls spending."))
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Save")) {
                    guard let policy = draft.validated else { return }
                    save(policy)
                    dismiss()
                }
                .disabled(draft.validated == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 456)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var reserveLabel: String { L("\(Int(draft.policy.minimumRemainingPercent))%") }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
