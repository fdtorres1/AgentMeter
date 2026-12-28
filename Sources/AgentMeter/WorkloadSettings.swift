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

    var limitsTotal: Bool {
        get { policy.maxConcurrentTotal != nil }
        set { policy.maxConcurrentTotal = newValue ? totalLimit : nil }
    }

    var totalLimit: Int {
        get { policy.maxConcurrentTotal ?? 1 }
        set { policy.maxConcurrentTotal = newValue }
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
    private let localize: (String.LocalizationValue) -> String
    private let limits = 1...WorkloadPolicy.maxSupportedConcurrency

    init(policy: WorkloadPolicy, locale: Locale = .current,
         localize: @escaping (String.LocalizationValue) -> String = L,
         save: @escaping (WorkloadPolicy) -> Void) {
        _draft = State(initialValue: WorkloadSettingsDraft(policy: policy, locale: locale))
        self.localize = localize
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localize("Workload planning")).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Divider()
            Toggle(localize("Prefer included quota"), isOn: $draft.policy.preferSubscriptions)
            Toggle(localize("Prefer earlier resets"), isOn: $draft.policy.prioritizeExpiringQuota)
            Stepper(value: $draft.policy.minimumRemainingPercent, in: 0...100) {
                HStack {
                    Text(localize("Minimum remaining per window"))
                    Spacer()
                    Text(reserveLabel).monospacedDigit()
                }
            }
            .accessibilityLabel(localize("Minimum remaining per window"))
            .accessibilityValue(reserveLabel)
            VStack(alignment: .leading, spacing: 5) {
                workerLimit(localize("Concurrent jobs per pool"), value: $draft.policy.maxConcurrentPerPool)
                hint(localize("Profiles that share a quota count together. Agents can adjust this limit per request."))
            }
            VStack(alignment: .leading, spacing: 5) {
                Toggle(localize("Limit total workers across all pools"), isOn: $draft.limitsTotal)
                if draft.limitsTotal {
                    workerLimit(localize("Maximum total workers"), value: $draft.totalLimit)
                }
                hint(localize("Counts reported work, including paid jobs. Coordinators also count this user’s local reservations. Running jobs keep their slots."))
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Toggle(localize("Allow paid suggestions"), isOn: $draft.policy.allowMetered)
                if draft.policy.allowMetered {
                    LabeledContent(localize("Maximum per plan (USD)")) {
                        TextField("", text: $draft.amount)
                            .accessibilityLabel(localize("Maximum per plan (USD)"))
                            .multilineTextAlignment(.trailing)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                    }
                    if draft.validated == nil {
                        Label(localize("Enter an amount from 0.01 to 1,000,000 USD with up to two decimal places."),
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                hint(localize("Paid suggestions also require a budget and cost limit in the request. AgentMeter suggests assignments. Your agent controls spending."))
            }
            HStack {
                Spacer()
                Button(localize("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(localize("Save")) {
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

    private var reserveLabel: String { localize("\(Int(draft.policy.minimumRemainingPercent))%") }

    private func workerLimit(_ label: String, value: Binding<Int>) -> some View {
        Stepper(value: value, in: limits) {
            HStack {
                Text(label)
                Spacer()
                Text(value.wrappedValue, format: .number).monospacedDigit()
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue(value.wrappedValue.formatted())
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
