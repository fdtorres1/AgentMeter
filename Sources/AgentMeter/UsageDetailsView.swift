import SwiftUI

struct UsageDetailsView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    var sessionStore: SessionContextStore? = nil
    var readReservations: (() async -> ReservationObservation)? = nil
    @State private var reservations = ReservationObservation.empty

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        openWindow(id: RoutingDashboard.windowID)
                    } label: {
                        Label(L("Preview T3 Routing…"), systemImage: "arrow.triangle.branch")
                    }
                    if settings.sessionContext.isEnabled, let sessionStore {
                        SessionContextDetails(store: sessionStore, settings: settings) {
                            scroll.scrollTo(Anchor.sessionContext, anchor: .top)
                        }
                        .id(Anchor.sessionContext)
                    }
                    NextQuotaSummary(sources: store.nextQuotaSources, showAll: true)
                    ReservationSummary(observation: reservations)
                    ProviderUsageSections(store: store, settings: settings)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .paceTooltipOverlay()
        .frame(minWidth: 360, minHeight: 500)
        .task {
            guard let readReservations else { return }
            while !Task.isCancelled {
                let next = await readReservations()
                guard !Task.isCancelled else { return }
                if next != reservations {
                    reservations = next
                    AccessibilityNotification.Announcement(ReservationSummary(observation: next).announcement).post()
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onDisappear { reservations = .empty }
    }

    private enum Anchor { case sessionContext }
}
