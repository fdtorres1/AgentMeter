import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import SwiftUI

struct T3WorkerEditor: View {
    @Binding var draft: T3SetupDraft
    let row: T3SetupCatalog.Row
    let profiles: [T3SetupProfile]
    @State private var custom = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(row.title).font(.headline).textSelection(.enabled).accessibilityAddTraits(.isHeader)
            if let reason = row.reason {
                Label(reason, systemImage: "minus.circle")
            } else if let choice = draft.choice(row.id) {
                mapping(choice)
                Divider()
                tasks
                Divider()
                Toggle(L("I verified this worker, model, profile, funding, pool and allowed tasks."), isOn: Binding(
                    get: { draft.confirmed.contains(row.id) },
                    set: {
                        draft.confirm(row.id, $0)
                        AccessibilityNotification.Announcement($0 ? L("Confirmed") : L("Needs confirmation")).post()
                    }
                ))
                .disabled(!draft.canConfirm(row.id))
                Button(L("Remove Route"), role: .destructive) { draft.remove(row.id) }
            } else {
                Text(L("Check the actual T3 login and billing independently. A label or model name cannot identify the account."))
                Button(L("Add Route")) { draft.add(row.id) }
                    .buttonStyle(.borderedProminent).disabled(draft.full)
                if draft.full { Text(L("Route limit reached. Remove a route first.")) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private func field(_ key: WritableKeyPath<T3SetupDraft.Choice, String>) -> Binding<String> {
        Binding(get: { draft.choice(row.id)?[keyPath: key] ?? "" }, set: { value in
            draft.set(key, value, for: row.id)
        })
    }

    @ViewBuilder private func mapping(_ choice: T3SetupDraft.Choice) -> some View {
        Text(L("Verify the actual login and billing in T3. Profile and funding apply to every model on this worker."))
            .foregroundStyle(.secondary)
        Grid(alignment: .leading, verticalSpacing: 8) {
            GridRow {
                Text(L("AgentMeter profile"))
                Picker(L("AgentMeter profile"), selection: field(\.provider)) {
                    Text(L("Choose…")).tag("")
                    ForEach(profiles) { profile in Text(profile.title(in: profiles)).tag(profile.id) }
                }.labelsHidden()
            }
            GridRow {
                Text(L("Funding"))
                Picker(L("Funding"), selection: field(\.funding)) {
                    Text(L("Choose…")).tag("")
                    Text(L("Included subscription")).tag("included")
                    Text(L("Metered wallet")).tag("metered")
                }.labelsHidden()
            }
            GridRow {
                Text(L("Quota pool"))
                Picker(L("Quota pool"), selection: field(\.pool)) {
                    Text(L("Choose…")).tag("")
                    Text(L("Shared")).tag("shared")
                    Text(L("Gemini")).tag("gemini")
                    Text(L("Third-party models")).tag("thirdParty")
                    Text(L("Wallet")).tag("wallet")
                }.labelsHidden()
            }
        }
        if !choice.provider.isEmpty && !choice.pool.isEmpty && !choice.funding.isEmpty &&
            draft.catalog?.supports(choice) != true {
            Label(L("Incompatible model, profile, funding or pool. Check the worker’s actual allowance."),
                  systemImage: "exclamationmark.triangle")
        }
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Allowed tasks")).font(.headline)
            ForEach(draft.orders) { order in
                Toggle(taskTitle(order.id), isOn: Binding(
                    get: { order.selectors.contains(row.id) },
                    set: { draft.allow(order.id, for: row.id, enabled: $0) }
                ))
                .disabled(order.selectors.isEmpty && draft.activeOrders.count >= WorkloadRequest.maxRoutes)
            }
            HStack {
                TextField(L("Custom task ID"), text: $custom).onSubmit(addCustom)
                Button(L("Add Task"), action: addCustom).disabled(!draft.canAddTask(custom))
            }
            Text(L("Use a unique, nonprivate ID of 1–64 ASCII letters or digits. After the first character, - and _ are also allowed."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func addCustom() {
        guard draft.canAddTask(custom) else { return }
        draft.allow(custom, for: row.id, enabled: true)
        custom = ""
    }
}

struct T3OrderPreview: View {
    @Binding var draft: T3SetupDraft
    let profiles: [T3SetupProfile]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            Label(L("Validated for the coordinator. Move alternatives up or down. Planning policy and available quota can affect the final order."),
                  systemImage: "checkmark.circle")
            Text(L("Routes on one allowance share quota, even across profiles. Keep old files for active jobs. Metered routes still need separate spending approval."))
                .foregroundStyle(.secondary)
            ForEach(draft.activeOrders) { order in
                GroupBox {
                    ForEach(order.selectors, id: \.self) { id in
                        if let index = order.selectors.firstIndex(of: id), let row = draft.row(id),
                           let choice = draft.choice(id) {
                            route(row, choice, order, index)
                        }
                    }
                } label: {
                    Text(taskTitle(order.id)).font(.headline).accessibilityAddTraits(.isHeader)
                }
            }
        }
        .padding(20)
    }

    private func route(_ row: T3SetupCatalog.Row, _ choice: T3SetupDraft.Choice,
                       _ order: T3SetupDraft.Order, _ index: Int) -> some View {
        let profile = profiles.first { $0.id == choice.provider }?.title(in: profiles) ?? choice.provider
        let funding = choice.funding == "included" ? L("Included subscription") : L("Metered wallet")
        let pool = switch choice.pool {
        case "shared": L("Shared")
        case "gemini": L("Gemini")
        case "thirdParty": L("Third-party models")
        case "wallet": L("Wallet")
        default: choice.pool
        }
        let scope = [profile, funding, pool].joined(separator: " · ")
        let position = String(format: L("%d. %@"), index + 1, row.title)
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(position).fontWeight(.medium)
                Text(scope).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(position).accessibilityValue(scope)
            Spacer()
            Button { move(row.id, order, -1) } label: { Image(systemName: "arrow.up") }
                .accessibilityLabel(String(format: L("Move %@ up for %@"), row.title, order.id))
                .disabled(index == 0)
            Button { move(row.id, order, 1) } label: { Image(systemName: "arrow.down") }
                .accessibilityLabel(String(format: L("Move %@ down for %@"), row.title, order.id))
                .disabled(index + 1 == order.selectors.count)
        }.padding(6)
    }

    private func move(_ id: String, _ order: T3SetupDraft.Order, _ delta: Int) {
        draft.move(id, in: order.id, by: delta)
        if let index = order.selectors.firstIndex(of: id) {
            AccessibilityNotification.Announcement(String(format: L("Moved to position %d"), index + delta + 1)).post()
        }
    }
}

func taskTitle(_ id: String, localize: (String.LocalizationValue) -> String = L) -> String {
    switch id {
    case "coding": localize("coding")
    case "review": localize("review")
    case "research": localize("research")
    default: id
    }
}
