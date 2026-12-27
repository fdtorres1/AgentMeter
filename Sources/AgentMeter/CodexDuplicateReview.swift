import SwiftUI

struct ProviderVisibilityPicker: View {
    let providerID: String
    let store: UsageStore
    @ObservedObject var settings: SettingsStore

    var body: some View {
        Picker(L("Mode"), selection: Binding(
            get: { settings.mode(for: providerID) },
            set: { mode in
                settings.setMode(mode, for: providerID)
                store.refresh()
            }
        )) {
            ForEach(ProviderMode.allCases) { mode in
                Text(mode.label).tag(mode)
            }
        }
    }
}

struct CodexDuplicateReview<VisibilityPicker: View>: View {
    let matches: [CodexDuplicateProfiles.Match]
    @State var isExpanded = false
    @ViewBuilder let visibilityPicker: (CodexDuplicateProfiles.Profile) -> VisibilityPicker

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Profiles grouped below reported the same sign-in email and may share a usage limit. Set a profile’s mode to Off to hide it."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(matches) { match in
                    if match.id != matches.first?.id { Divider() }
                    ForEach(match.profiles) { profile in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.title)
                                Text(profile.homePath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                            Spacer()
                            visibilityPicker(profile)
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .accessibilityLabel(String(format: L("Visibility for %@ at %@"), profile.title, profile.homePath))
                        }
                    }
                }
            }
            .font(.caption)
            .padding(.vertical, 5)
        } label: {
            Label(L("Review possible duplicate Codex profiles"), systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.primary)
        }
    }
}
