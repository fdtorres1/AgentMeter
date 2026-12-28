import Combine
import SwiftUI

@main
struct AgentMeterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings: SettingsStore
    @StateObject private var store: UsageStore
    @StateObject private var sessionStore: SessionContextStore

    init() {
        let settings = SettingsStore()
        let store = UsageStore(settings: settings)
        _settings = StateObject(wrappedValue: settings)
        _store = StateObject(wrappedValue: store)
        _sessionStore = StateObject(wrappedValue: SessionContextStore(settings: settings))
        appDelegate.configure(settings: settings)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(store: store, settings: settings, sessionStore: sessionStore)
        } label: {
            MenuBarLabel(store: store, settings: settings, sessionStore: sessionStore)
        }
        .menuBarExtraStyle(.window)

        Window(L("Usage Details"), id: "usage-details") {
            UsageDetailsView(store: store, settings: settings, sessionStore: sessionStore,
                             readReservations: { await ReservationObservation.read() })
        }
        .defaultSize(width: 360, height: 500)

        Window(L("Routing Preview"), id: RoutingDashboard.windowID) {
            RoutingDashboard(settings: settings)
        }
        .defaultSize(width: 640, height: 640)
        .defaultPosition(.center)

        Window(L("T3 Routing Setup"), id: T3SetupView.windowID) {
            T3SetupView(profiles: T3SetupProfile.options(store.providers),
                        profileChanges: settings.$codexExtraAccounts.dropFirst().map { _ in () }.eraseToAnyPublisher())
        }
        .defaultSize(width: 860, height: 640)
        .defaultPosition(.center)

        Window("About AgentMeter", id: "about") {
            AboutView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            SettingsRootView(store: store, settings: settings)
        }
    }
}

/// The menu bar label is the only view guaranteed to exist for the app's whole
/// lifetime, so it also hosts the observer that opens the Usage Details window
/// for agentmeter://details (MenuContent only exists while the dropdown is open).
struct MenuBarLabel: View {
    @ObservedObject var store: UsageStore
    @ObservedObject var settings: SettingsStore
    @ObservedObject var sessionStore: SessionContextStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if settings.sessionContext.pinsContextInMenuBar || (settings.showNextReset && settings.menuBarStyle != .icon) {
                MenuBarClockLabel { now in
                    let pin = settings.sessionContext.pinsContextInMenuBar ? sessionPin(now: now) : nil
                    let reset = nextReset(at: now)
                    label(pin: pin, reset: reset, now: now)
                        .onChange(of: pin?.status) { _, _ in
                            if let pin { AccessibilityNotification.Announcement(pin.accessibilityDescription).post() }
                        }
                        .onChange(of: reset?.id) { _, _ in
                            if let reset {
                                AccessibilityNotification.Announcement(reset.pinAccessibilityDescription(at: now)).post()
                            }
                        }
                }
            } else {
                label(pin: nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentMeterOpenUsageDetails)) { _ in
            openWindow(id: "usage-details")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func sessionPin(now: Date) -> SessionContextMenuBarPin {
        SessionContextMenuBarPin(
            availability: sessionStore.availability,
            hasApprovedProfiles: sessionStore.configuration.sources.contains(where: \.isEnabled),
            transcript: sessionStore.transcript,
            capacity: sessionStore.effectiveCapacity,
            direction: settings.countDirection,
            checkedAt: sessionStore.lastCheckedAt,
            now: now,
            ttl: sessionStore.sourceCheckLifetime
        )
    }

    func nextReset(at now: Date) -> NextQuota.Choice? {
        guard settings.showNextReset, settings.menuBarStyle != .icon else { return nil }
        return NextQuota.rank(store.nextQuotaSources, at: now).choices.first {
            settings.showsInMenuBar($0.reading.providerID)
        }
    }

    private func label(pin: SessionContextMenuBarPin?, reset: NextQuota.Choice? = nil, now: Date = Date()) -> some View {
        let rendered = image(pin: pin, reset: reset, now: now)
        return Image(nsImage: rendered).accessibilityLabel(rendered.accessibilityDescription ?? L("AgentMeter"))
    }

    func image(pin: SessionContextMenuBarPin?, reset: NextQuota.Choice? = nil, now: Date = Date()) -> NSImage {
        let summary = reset?.pinAccessibilityDescription(at: now) ?? store.menuBarAccessibilityDescription
        let description = [summary, pin?.accessibilityDescription]
            .compactMap { $0 }.joined(separator: ". ")
        if settings.menuBarStyle == .icon {
            return MenuBarTitleRenderer.iconImage(severity: store.worstMenuBarSeverity, accessibilityDescription: description)
        }
        var entries: [(text: String, severity: MenuBarSeverity)] = reset.map {
            [($0.pinTitle(at: now), .normal)]
        } ?? store.menuBarProviderEntries
        if let pin { entries.append((pin.text, pin.severity)) }
        if entries.isEmpty { entries.append((L("AgentMeter"), .normal)) }
        return MenuBarTitleRenderer.image(entries: entries, accessibilityDescription: description)
    }
}

/// MenuBarExtra extracts a status image from its label. A TimelineView in
/// that label can stall AppKit when the pin is toggled while the menu is
/// closed. Keep the label as an image and invalidate only its presentation.
struct MenuBarClockLabel<Content: View>: View {
    @ViewBuilder let content: (Date) -> Content
    @StateObject private var clock = MenuBarClock()

    var body: some View {
        content(clock.now)
            .onReceive(Timer.publish(every: 5, tolerance: 1, on: .main, in: .common).autoconnect()) { _ in
                clock.objectWillChange.send()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange).receive(on: RunLoop.main)) { _ in
                clock.objectWillChange.send()
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                clock.objectWillChange.send()
            }
    }
}

private final class MenuBarClock: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    // Always use wall time, including when a source update arrives between ticks.
    var now: Date { Date() }
}

extension Notification.Name {
    /// Posted when a provider credential changes (e.g. OAuth connect finished),
    /// so usage refreshes without waiting for the next timer tick.
    static let providerCredentialsChanged = Notification.Name("providerCredentialsChanged")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private weak var settings: SettingsStore?

    func configure(settings: SettingsStore) {
        self.settings = settings
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu-bar-only app: no Dock icon even when run unbundled via swift run.
        NSApp.setActivationPolicy(.accessory)
    }

    /// URL-scheme callbacks (agentmeter://...) arrive here; MenuBarExtra views
    /// may not exist at that moment, so this cannot live in onOpenURL.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            for url in urls {
                if OpenRouterAuthFlow.shared.handleCallback(url, onComplete: { result in
                    if case .success = result {
                        NotificationCenter.default.post(name: .providerCredentialsChanged, object: nil)
                    }
                }) {
                    continue
                }
                if let settings, AgentMeterURLRouter.handle(url, settings: settings) {
                    continue
                }
            }
        }
    }
}
