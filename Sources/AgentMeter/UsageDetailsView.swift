import SwiftUI

struct UsageDetailsView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    var sessionStore: SessionContextStore? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if settings.sessionContext.isEnabled, let sessionStore {
                    SessionContextSection(store: sessionStore, settings: settings)
                }
                ProviderUsageSections(store: store, settings: settings)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .paceTooltipOverlay()
        .frame(minWidth: 360, minHeight: 500)
    }
}
