import AgentMeterCoordinatorKit
import Combine
import SwiftUI

@MainActor
struct T3SetupView: View {
    static let windowID = "t3-routing-setup"
    let profiles: [T3SetupProfile]
    var profileChanges: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()
    @State var draft = T3SetupDraft()
    @State var selection: String?
    @State var reviewing = false
    @State var saved: URL?
    @State private var copied = false
    @State private var operation: UUID?
    @State private var saveTask: Task<Void, Never>?
    @State private var notice: String?
    @State private var discard = false
    @State private var search = ""
    @State private var chosenOnly = false

    var body: some View {
        VStack(spacing: 0) {
            if let saved {
                completion(saved)
            } else if let catalog = draft.catalog {
                header
                Divider()
                if reviewing {
                    ScrollView { T3OrderPreview(draft: $draft, profiles: profiles) }
                } else {
                    HStack(spacing: 0) {
                        inventory(catalog)
                        Divider()
                        if let selection, let row = draft.row(selection) {
                            ScrollView {
                                T3WorkerEditor(draft: $draft, row: row, profiles: profiles)
                            }.id(selection)
                        } else {
                            ContentUnavailableView(L("Choose a worker and model"), systemImage: "list.bullet")
                        }
                    }
                }
            } else {
                ScrollView { onboarding }
            }
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(.quaternary)
            }
            Divider()
            footer
        }
        .frame(minWidth: 760, minHeight: 530)
        .disabled(operation != nil)
        .confirmationDialog(L("Discard this draft and start over?"), isPresented: $discard) {
            Button(L("Start Over"), role: .destructive) { reset() }
        }
        .onChange(of: profiles) { invalidate() }
        .onReceive(profileChanges) { invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: .providerCredentialsChanged)) { _ in invalidate() }
        .onDisappear { reset() }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }

    static var catalogRequest: String {
        L("Use this T3 environment’s orchestrator_capabilities result to save only its structuredContent object as a new private .json file for AgentMeter outside my repositories. Exclude chat, prompts and credentials. Tell me where you saved it without printing its contents. Leave settings unchanged and do not launch workers.")
    }

    private func copyButton(_ label: String, value: String) -> some View {
        Button {
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(value, forType: .string) else {
                copied = false
                report(L("Could not copy to the clipboard. Try again."))
                return
            }
            if notice == L("Could not copy to the clipboard. Try again.") { notice = nil }
            copied = true
            AccessibilityNotification.Announcement(L("Copied to Clipboard")).post()
        } label: {
            Label(copied ? L("Copied to Clipboard") : label,
                  systemImage: copied ? "checkmark" : "doc.on.doc")
        }
    }

    var onboarding: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label(L("Set up T3 routing"), systemImage: "arrow.triangle.branch")
                .font(.largeTitle.bold()).foregroundStyle(.primary)
            Text(L("Choose which workers can handle each task and put them in order."))
                .font(.title3)
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L("1. Ask the agent that will assign work in T3 Code to save a catalog of workers and models."))
                    copyButton(L("Copy Request for T3"), value: Self.catalogRequest)
                    Text(L("2. Open the JSON file your agent saved. To edit existing preferences, start with a current catalog."))
                    DisclosureGroup(L("Export format")) {
                        Text(L("Save the structuredContent object from orchestrator_capabilities. Omit the response wrapper, chat, credentials and prompts."))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .fixedSize(horizontal: false, vertical: true).padding(10)
            }
            openCatalog.buttonStyle(.borderedProminent).controlSize(.large)
            Label(L("Keep the export private. Setup works offline and never enables agent access, launches workers or authorizes spending."),
                  systemImage: "lock").foregroundStyle(.secondary)
        }
        .frame(maxWidth: 570, alignment: .leading).padding(36)
        .frame(maxWidth: .infinity)
    }

    private var openCatalog: some View {
        Button(L("Open T3 Catalog…")) { open(catalog: true) }
            .keyboardShortcut("o", modifiers: .command)
    }

    private var header: some View {
        HStack {
            Text(reviewing ? L("Preview task order") : L("Verify workers"))
                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Spacer()
            if !reviewing {
                Button(L("Reopen Preferences…")) { open(catalog: false) }
                    .help(L("Replace this draft with unconfirmed choices from a saved file."))
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                openCatalog.help(L("A new catalog clears the draft and all confirmations."))
            }
        }.padding()
    }

    private func inventory(_ catalog: T3SetupCatalog) -> some View {
        let rows = catalog.rows.filter { row in
            (!chosenOnly || draft.choice(row.id) != nil) &&
                (search.isEmpty || row.title.localizedCaseInsensitiveContains(search))
        }
        return VStack(alignment: .leading, spacing: 10) {
            if catalog.partial {
                Label(L("Partial catalog. Export again for missing models."), systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            TextField(L("Filter workers or models"), text: $search)
                .textFieldStyle(.roundedBorder)
            Toggle(L("Selected routes only"), isOn: $chosenOnly)
            List(rows, selection: $selection) { row in
                let state = draft.confirmed.contains(row.id) ? L("Confirmed") :
                    (draft.choice(row.id) != nil ? L("Needs confirmation") : row.reason)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.instanceTitle).fontWeight(.medium)
                    if let model = row.model { Text(model).foregroundStyle(.secondary) }
                    if let state {
                        Label(state, systemImage: draft.confirmed.contains(row.id) ? "checkmark.circle" :
                                (row.available ? "circle.dashed" : "minus.circle"))
                            .font(.caption)
                    }
                }
                .lineLimit(2).padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.title)
                .accessibilityValue(state ?? L("Available"))
                .tag(row.id)
            }
            .listStyle(.inset)
            .accessibilityLabel(L("Workers and models"))
            .overlay { if rows.isEmpty { Text(L("No matching workers")).foregroundStyle(.secondary) } }
            .onChange(of: rows.map(\.id)) { _, ids in
                if let selection, !ids.contains(selection) { self.selection = nil }
            }
        }
        .padding(14).frame(width: 292)
    }

    private var footer: some View {
        HStack {
            if draft.catalog != nil {
                Button(L("Start Over")) { discard = true }
            }
            if operation != nil { ProgressView().controlSize(.small).accessibilityLabel(L("Checking files")) }
            Spacer()
            if saved != nil {
                Button(L("Edit Routes")) { saved = nil; reviewing = false; draft.invalidate() }
            } else if reviewing {
                Button(L("Back")) { reviewing = false; notice = nil }
                    .keyboardShortcut(.cancelAction)
                Button(L("Save Preferences…")) { save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
            } else if draft.catalog != nil {
                Text(String(format: L("%d of %d routes confirmed"), draft.confirmed.count, draft.choices.count))
                    .foregroundStyle(.secondary)
                Button(L("Preview and Order…")) { preview() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent).disabled(!draft.ready)
            } else {
                Text(L("Catalog limit 1 MiB  ·  Preferences limit 512 KiB")).foregroundStyle(.secondary)
            }
        }.padding(14)
    }

    private func completion(_ file: URL) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(L("Routing preferences saved"), systemImage: "checkmark.circle").font(.title.bold())
            Text(L("Use --preferences with agentmeter-coordinator or select this file when previewing a queue."))
            Text(file.path).font(.body.monospaced()).textSelection(.enabled)
            HStack {
                copyButton(L("Copy File Path"), value: file.path)
                Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
            Text(L("Recheck after changing a login, billing, model or T3 environment. Saving grants no spending permission."))
                .foregroundStyle(.secondary)
        }.frame(maxWidth: 560).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reset() {
        copied = false
        saveTask?.cancel()
        saveTask = nil
        operation = nil
        draft = T3SetupDraft()
        selection = nil
        reviewing = false
        saved = nil
        notice = nil
        search = ""
        chosenOnly = false
    }

    private func invalidate() {
        guard draft.catalog != nil else { return }
        saveTask?.cancel()
        saveTask = nil
        operation = nil
        draft.profilesChanged()
        reviewing = false
        report(L("Local profiles changed. Check each worker and confirm again."))
    }

    private func report(_ message: String) {
        notice = message
        AccessibilityNotification.Announcement(message).post()
    }

    private func open(catalog: Bool) {
        guard let url = T3PreferencesFile.choose(catalog: catalog, replacingDraft: !draft.choices.isEmpty) else { return }
        let token = UUID()
        operation = token
        Task {
            do {
                let next: T3SetupDraft
                if catalog { next = try await T3SetupDraft.load(url) }
                else { next = try await draft.reopening(url, profiles: profiles) }
                guard operation == token else { return }
                reset()
                draft = next
                selection = next.choices.first?.id ?? next.catalog?.rows.first(where: \.available)?.id
                if catalog {
                    AccessibilityNotification.Announcement(L("Catalog opened. Verify workers.")).post()
                } else {
                    chosenOnly = true
                    report(L("Preferences reopened. Check each profile, choose funding and confirm every route again."))
                }
            } catch {
                guard operation == token else { return }
                operation = nil
                draft.invalidate()
                switch error {
                case T3RouteError.ambiguousCatalog:
                    report(L("Duplicate worker or model IDs. Export a unique catalog and try again."))
                case T3RouteError.selectorMismatch:
                    report(L("Saved routes no longer match this catalog. Check the environment or build a new draft."))
                case T3RouteError.missingProfile:
                    report(L("A saved profile is missing. Check Providers or build a new draft."))
                default:
                    report(catalog ? L("Could not open the catalog. Choose the structuredContent JSON file up to 1 MiB.") :
                            L("Could not open preferences. Choose a valid routing preferences file up to 512 KiB."))
                }
            }
        }
    }

    private func preview() {
        let token = UUID()
        operation = token
        Task {
            defer { if operation == token { operation = nil } }
            do {
                _ = try await draft.preview()
                guard operation == token else { return }
                notice = nil
                reviewing = true
                AccessibilityNotification.Announcement(L("Preferences validated. Preview task order.")).post()
            } catch {
                guard operation == token else { return }
                report(L("Validation failed. Check the routes and reduce the number of alternatives."))
            }
        }
    }

    private func save() {
        guard let url = T3PreferencesFile.destination(), draft.ready, reviewing else { return }
        let token = UUID()
        operation = token
        saveTask = Task {
            defer {
                if operation == token {
                    operation = nil
                    saveTask = nil
                }
            }
            do {
                let data = try await draft.preview()
                guard operation == token else { return }
                try await T3PreferencesFile.save(data, to: url)
                guard operation == token else { return }
                notice = nil
                saved = url
                AccessibilityNotification.Announcement(L("Routing preferences saved")).post()
            } catch {
                guard operation == token else { return }
                report(L("Could not save. Choose a new file in a writable private folder. Existing files were preserved."))
            }
        }
    }
}

extension T3SetupCatalog.Row {
    var instanceTitle: String { instance ?? L("Unsupported worker ID") }
    var title: String { [instanceTitle, model].compactMap { $0 }.joined(separator: " · ") }

    var reason: String? {
        let problem: String?
        switch status {
        case .candidate: problem = nil
        case .unsupportedInstanceId: problem = L("Unsupported worker ID")
        case .unsupportedModelId: problem = L("Unsupported model ID or automatic alias")
        case .childTaskUnavailable: problem = L("Child tasks unavailable")
        case .crossProviderUnavailable: problem = L("Cross-provider tasks unavailable")
        case .inheritedInstanceUnknown: problem = L("Inherited worker unknown")
        }
        guard let omitted else { return problem }
        let missing = omitted > 0 ? String(format: L("Omitted models: %@"), String(omitted)) : L("No models listed")
        return [missing, problem].compactMap { $0 }.joined(separator: " · ")
    }
}
