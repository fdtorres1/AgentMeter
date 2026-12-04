import AppKit
import SwiftUI

struct SessionContextSettings: View {
    @ObservedObject var settings: SettingsStore
    @State private var discoveryMessage: String?

    var body: some View {
        Form {
            Section {
                Toggle(L("Enable Session Context"), isOn: binding(\.isEnabled))
                Text(L("Transcript records contain conversation text. AgentMeter retains only usage metadata locally and does not export it."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Button(L("Add Antigravity folder…")) { chooseFolder(profiles: false) }
                Button(L("Discover T3 profiles…")) { chooseFolder(profiles: true) }
                if let discoveryMessage { Text(discoveryMessage).font(.caption).foregroundStyle(.secondary) }
                ForEach(settings.sessionContext.sources) { source in
                    HStack {
                        Toggle(SessionContextPresentation.source(source), isOn: Binding(
                            get: { settings.sessionContext.sources.first { $0.id == source.id }?.isEnabled ?? false },
                            set: { enabled in
                                var config = settings.sessionContext
                                if let index = config.sources.firstIndex(where: { $0.id == source.id }) {
                                    config.sources[index].isEnabled = enabled
                                    settings.sessionContext = config
                                }
                            }))
                        Button(L("Remove")) {
                            var config = settings.sessionContext
                            config.sources.removeAll { $0.id == source.id }
                            if config.selectedSourceID == source.id {
                                config.selectedSourceID = nil
                                config.selectedSessionID = nil
                            }
                            settings.sessionContext = config
                        }
                    }
                }
                Text(L("New sources are disabled until individually enabled. Up to 64 sources can be added."))
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text(L("Sources")) }
            Section {
                Stepper(value: Binding(
                    get: { Int(settings.sessionContext.validatedTTL / 60) },
                    set: { var value = settings.sessionContext; value.cacheTTL = Double($0 * 60); settings.sessionContext = value }
                ), in: 1...60) {
                    Text(String(format: L("Assumed cache lifetime: %d minutes"), Int(settings.sessionContext.validatedTTL / 60)))
                }
                Text(L("This is a manual prior, not a server guarantee."))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(L("User-configured capacity"))
                    TextField(L("Off / unknown"), value: Binding(
                        get: { settings.sessionContext.contextCapacity ?? 0 },
                        set: { var value = settings.sessionContext; value.contextCapacity = $0 > 0 ? min($0, 1_000_000_000) : nil; settings.sessionContext = value }
                    ), format: .number)
                    .frame(width: 130)
                }
                Text(L("Enter 0 for unknown. No model capacity is inferred."))
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text(L("Estimates")) }
        }
        .formStyle(.grouped)
    }

    private func binding<T>(_ keyPath: WritableKeyPath<SessionContextConfiguration, T>) -> Binding<T> {
        Binding(get: { settings.sessionContext[keyPath: keyPath] }, set: { newValue in
            var value = settings.sessionContext
            value[keyPath: keyPath] = newValue
            settings.sessionContext = value
        })
    }

    private func chooseFolder(profiles: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Choose Folder")
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let found = SessionSourceDiscovery.roots(in: selected, profiles: profiles)
        let roots = !profiles && found.isEmpty ? [selected] : found
        var config = settings.sessionContext
        var seen = Set(config.sources.map(\.id))
        let kind: SessionContextSource.Kind = profiles ? .t3Profile : .antigravity
        var number = config.sources.filter { $0.kind == kind }.map(\.number).max() ?? 0
        var added = 0
        for root in roots where config.sources.count < 64 {
            let candidate = SessionContextSource(rootURL: root, kind: kind, number: number + 1)
            guard seen.insert(candidate.id).inserted else { continue }
            number += 1
            config.sources.append(candidate)
            added += 1
        }
        settings.sessionContext = config
        if !profiles && found.isEmpty && added > 0 {
            discoveryMessage = L("Folder added disabled; session data was not found yet.")
        } else if added == 0 {
            discoveryMessage = L("No new sources found, or the source limit was reached.")
        } else {
            discoveryMessage = L("Sources added disabled. Enable each source you want to use.")
        }
    }
}
