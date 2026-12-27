import AppKit
import SwiftUI

struct SessionContextSettings: View {
    @ObservedObject var settings: SettingsStore
    var discover: @Sendable () -> [SessionContextSource] = {
        SessionSourceDiscovery.standardSources(home: FileManager.default.homeDirectoryForCurrentUser)
    }
    @State private var detected: [SessionContextSource] = []
    @State private var manualCandidates: [SessionContextSource] = []
    @State private var selected: Set<String> = []
    @State private var candidateNicknames: [String: String] = [:]
    @State private var editingProfile: SessionContextSource?
    @State private var editingCapacity: SessionContextSource?
    @State private var capacityText = ""
    @State private var nickname = ""
    @State private var isDiscovering = true
    @State private var discoveryMessage: String?
    @State private var advanced = false

    private var profiles: [SessionContextSource] {
        settings.sessionContext.profileCandidates(discovered: detected + manualCandidates).map { profile in
            guard let nickname = candidateNicknames[profile.id] else { return profile }
            var renamed = profile
            renamed.nickname = nickname
            return renamed
        }
    }

    private var enrolledIDs: Set<String> { Set(settings.sessionContext.sources.filter(\.isEnabled).map(\.id)) }
    private var checkedIDs: Set<String> { selected.intersection(profiles.map(\.id)) }
    private var isClearingActiveProfiles: Bool {
        settings.sessionContext.isEnabled && !enrolledIDs.isEmpty && checkedIDs.isEmpty
    }

    var body: some View {
        Form {
            Section {
                Toggle(L("Pin session context in the menu bar"), isOn: $settings.sessionContext.pinsContextInMenuBar)
            } footer: {
                Text(L("Shows context when monitoring is active. In Icon only mode, VoiceOver reads the context and the icon stays the same."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                if isDiscovering && profiles.isEmpty {
                    ProgressView(L("Looking for profiles…")).controlSize(.small)
                } else if profiles.isEmpty {
                    Text(L("No supported profiles found. Add a folder in Advanced for a custom Antigravity layout."))
                        .foregroundStyle(.secondary)
                }
                ForEach(profiles) { profile in
                    HStack {
                        Toggle(SessionContextPresentation.source(profile), isOn: Binding(
                            get: { selected.contains(profile.id) },
                            set: { if $0 { selected.insert(profile.id) } else { selected.remove(profile.id) } }
                        ))
                        .toggleStyle(.checkbox)
                        Spacer()
                        Button(L("Rename…")) {
                            nickname = profile.friendlyName ?? ""
                            editingProfile = profile
                        }
                        .accessibilityLabel(String(format: L("Rename %@"), SessionContextPresentation.source(profile)))
                    }
                }
            } header: {
                Text(L("Profiles")).accessibilityAddTraits(.isHeader)
            } footer: {
                if !profiles.isEmpty {
                    Text(L("Choose the profiles you want to monitor. AgentMeter reads transcript records, which can contain conversation text, only for the session selected in AgentMeter. Usage metadata stays local."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if settings.sessionContext.isEnabled || !profiles.isEmpty {
                Section {
                    HStack {
                        if settings.sessionContext.isEnabled {
                            Button(L("Pause monitoring")) {
                                var value = settings.sessionContext
                                value.isEnabled = false
                                settings.sessionContext = value
                            }
                        }
                        if !profiles.isEmpty {
                            Button(isClearingActiveProfiles ? L("Stop monitoring profiles") : L("Monitor selected profiles")) {
                                confirmSelection()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(settings.sessionContext.isEnabled ? checkedIDs == enrolledIDs : checkedIDs.isEmpty)
                        }
                    }
                }
            }
            DisclosureGroup(L("Advanced"), isExpanded: $advanced) {
                advancedOptions
            }
        }
        .formStyle(.grouped)
        .task {
            selected = enrolledIDs
            isDiscovering = true
            let discover = self.discover
            let profiles = await Task.detached(priority: .utility, operation: discover).value
            guard !Task.isCancelled else { return }
            detected = profiles
            isDiscovering = false
        }
        .sheet(item: $editingProfile) { profile in
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Profile nickname")).font(.headline)
                TextField(L("Optional nickname"), text: $nickname)
                HStack {
                    Spacer()
                    Button(L("Cancel")) { editingProfile = nil }.keyboardShortcut(.cancelAction)
                    Button(L("Save")) { rename(profile) }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 320)
        }
        .sheet(item: $editingCapacity) { profile in
            capacityEditor(for: profile)
        }
    }

    private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(L("Add Antigravity folder…")) { chooseFolder(profiles: false) }
            Button(L("Choose T3 profiles folder…")) { chooseFolder(profiles: true) }
            if let discoveryMessage { Text(discoveryMessage).font(.caption).foregroundStyle(.secondary) }
            ForEach(settings.sessionContext.sources) { source in
                HStack {
                    VStack(alignment: .leading) {
                        Text(SessionContextPresentation.source(source))
                        let capacity = settings.sessionContext.effectiveCapacity(for: source)
                        Text(String(format: L("Context capacity: %@"), capacity?.formatted() ?? L("Unknown")))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L("Set capacity…")) {
                        capacityText = settings.sessionContext.effectiveCapacity(for: source).map(String.init) ?? ""
                        editingCapacity = source
                    }
                    .accessibilityLabel(String(format: L("Set context capacity for %@"), SessionContextPresentation.source(source)))
                    Button(L("Remove")) { remove(source) }
                        .accessibilityLabel(String(format: L("Remove %@"), SessionContextPresentation.source(source)))
                }
            }
            Divider()
            Stepper(value: Binding(
                get: { Int(settings.sessionContext.validatedTTL / 60) },
                set: { var value = settings.sessionContext; value.cacheTTL = Double($0 * 60); settings.sessionContext = value }
            ), in: 1...60) {
                Text(String(format: L("Assumed cache lifetime: %d minutes"), Int(settings.sessionContext.validatedTTL / 60)))
            }
            Text(L("Set a capacity in tokens for each enrolled profile. AgentMeter uses the measured count when the capacity is unknown."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }

    private func capacityEditor(for profile: SessionContextSource) -> some View {
        let capacity = Int(capacityText.trimmingCharacters(in: .whitespacesAndNewlines))
        let canSave = capacity.map(SessionContextConfiguration.capacityRange.contains) ?? false
        return VStack(alignment: .leading, spacing: 12) {
            Text(String(format: L("Set context capacity for %@"), SessionContextPresentation.source(profile)))
                .font(.headline)
            TextField(L("User-configured capacity"), text: $capacityText)
                .accessibilityLabel(L("User-configured capacity"))
            Text(L("Enter a whole number of tokens from 1 to 1 billion, without separators."))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button(L("Clear capacity")) { saveCapacity(nil, for: profile) }
                    .disabled(settings.sessionContext.effectiveCapacity(for: profile) == nil)
                Spacer()
                Button(L("Cancel")) { editingCapacity = nil }.keyboardShortcut(.cancelAction)
                Button(L("Save")) { saveCapacity(capacity, for: profile) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func saveCapacity(_ capacity: Int?, for profile: SessionContextSource) {
        settings.sessionContext.setCapacity(capacity, for: profile)
        editingCapacity = nil
    }

    private func confirmSelection() {
        var value = settings.sessionContext
        value.confirmMonitoring(selected: checkedIDs, candidates: profiles)
        settings.sessionContext = value
    }

    private func rename(_ profile: SessionContextSource) {
        var renamed = profile
        renamed.nickname = nickname
        var value = settings.sessionContext
        if let index = value.sources.firstIndex(where: { $0.id == profile.id }) {
            candidateNicknames.removeValue(forKey: profile.id)
            value.sources[index].nickname = renamed.friendlyName
            settings.sessionContext = value
        } else {
            candidateNicknames[profile.id] = renamed.friendlyName
        }
        editingProfile = nil
    }

    private func remove(_ profile: SessionContextSource) {
        var value = settings.sessionContext
        value.selectedSourceID = value.selectedSourceID ?? value.sources.first(where: \.isEnabled)?.id
        value.sources.removeAll { $0.id == profile.id }
        value.isEnabled = value.isEnabled && value.sources.contains(where: \.isEnabled)
        settings.sessionContext = value
        selected.remove(profile.id)
        manualCandidates.removeAll { $0.id == profile.id }
        candidateNicknames.removeValue(forKey: profile.id)
    }

    private func chooseFolder(profiles: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Choose Folder")
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let kind: SessionContextSource.Kind = profiles ? .t3Profile : .antigravity
        Task { @MainActor in
            let found = await Task.detached(priority: .utility) {
                SessionSourceDiscovery.roots(in: selected, profiles: profiles).map {
                    SessionContextSource(rootURL: $0, kind: kind, number: 0)
                }
            }.value
            guard !found.isEmpty else {
                discoveryMessage = L("No supported Antigravity app-data folder was found there.")
                return
            }
            let before = self.profiles.count
            let existing = Set(self.profiles.map(\.id))
            manualCandidates.append(contentsOf: found.filter { !existing.contains($0.id) }.prefix(
                max(0, SessionSourceDiscovery.maximumProfiles - before)
            ))
            discoveryMessage = self.profiles.count > before
                ? L("New profiles are ready to select above.")
                : L("No new sources found, or the source limit was reached.")
        }
    }
}
