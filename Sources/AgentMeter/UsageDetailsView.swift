import SwiftUI

struct UsageDetailsView: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    var sessionStore: SessionContextStore? = nil

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if settings.sessionContext.isEnabled, let sessionStore {
                        SessionContextDetails(store: sessionStore, settings: settings) {
                            scroll.scrollTo(Anchor.sessionContext, anchor: .top)
                        }
                        .id(Anchor.sessionContext)
                    }
                    NextQuotaSummary(sources: store.nextQuotaSources, showAll: true)
                    ProviderUsageSections(store: store, settings: settings)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .paceTooltipOverlay()
        .frame(minWidth: 360, minHeight: 500)
    }

    private enum Anchor { case sessionContext }
}
