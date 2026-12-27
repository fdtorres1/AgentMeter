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
    @State private var nickname = ""
    @State private var isDiscovering = true
    @State private var discoveryMessage: String?
    @State private var advanced = false

    private var profiles: [SessionContextSource] {
        let codex = SessionSourceDiscovery.codexSources(accounts: settings.codexExtraAccounts)
        return settings.sessionContext.profileCandidates(discovered: codex + detected + manualCandidates).map { profile in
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
                if isDiscovering {
                    ProgressView(L("Looking for profiles…")).controlSize(.small)
                }
                ForEach(profiles) { profile in
                    HStack {
                        Toggle(profileName(profile), isOn: Binding(
                            get: { selected.contains(profile.id) },
                            set: { if $0 { selected.insert(profile.id) } else { selected.remove(profile.id) } }
                        ))
                        .toggleStyle(.checkbox)
                        Spacer()
                        Button(L("Rename…")) {
                            nickname = profile.friendlyName ?? ""
                            editingProfile = profile
                        }
                        .accessibilityLabel(String(format: L("Rename %@"), profileName(profile)))
                    }
                }
            } header: {
                Text(L("Profiles")).accessibilityAddTraits(.isHeader)
            } footer: {
                if !profiles.isEmpty {
                    Text(L("Codex lists the default home and configured accounts, even if no sessions exist. Showing quotas does not enable monitoring."))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
    }

    private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(L("Add Antigravity folder…")) { chooseFolder(profiles: false) }
            Button(L("Choose T3 profiles folder…")) { chooseFolder(profiles: true) }
            if let discoveryMessage { Text(discoveryMessage).font(.caption).foregroundStyle(.secondary) }
            ForEach(settings.sessionContext.sources) { source in
                HStack {
                    Text(profileName(source))
                    Spacer()
                    Button(L("Remove")) { remove(source) }
                        .accessibilityLabel(String(format: L("Remove %@"), profileName(source)))
                }
            }
            Divider()
            Stepper(value: Binding(
                get: { Int(settings.sessionContext.validatedTTL / 60) },
                set: { var value = settings.sessionContext; value.cacheTTL = Double($0 * 60); settings.sessionContext = value }
            ), in: 1...60) {
                Text(String(format: L("Antigravity cache lifetime: %d minutes"), Int(settings.sessionContext.validatedTTL / 60)))
            }
            HStack {
                Text(L("User-configured capacity"))
                TextField(L("Off / unknown"), value: Binding(
                    get: { settings.sessionContext.contextCapacity ?? 0 },
                    set: { var value = settings.sessionContext; value.contextCapacity = $0 > 0 ? min($0, 1_000_000_000) : nil; settings.sessionContext = value }
                ), format: .number)
                .frame(width: 100)
                .accessibilityLabel(L("User-configured capacity"))
            }
            Text(L("Enter 0 to use the reported Codex window when available. Otherwise capacity is unknown."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }

    private func profileName(_ source: SessionContextSource) -> String {
        SessionContextPresentation.source(source, accounts: settings.codexExtraAccounts)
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
