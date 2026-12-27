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
            UsageDetailsView(store: store, settings: settings, sessionStore: sessionStore)
        }
        .defaultSize(width: 360, height: 500)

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
    @State private var clockChangeCount = 0

    var body: some View {
        Group {
            if settings.sessionContext.pinsContextInMenuBar {
                TimelineView(.periodic(from: .now, by: 5)) { _ in
                    // Compare with the current wall clock, including after a backward jump.
                    let pin = sessionPin(now: Date())
                    label(pin: pin)
                        .onChange(of: pin.status) { _, _ in
                            AccessibilityNotification.Announcement(pin.accessibilityDescription).post()
                        }
                }
                .id(clockChangeCount)
                .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange).receive(on: RunLoop.main)) { _ in
                    clockChangeCount &+= 1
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
            capacity: sessionStore.configuration.effectiveCapacity(for: sessionStore.selectedSource),
            direction: settings.countDirection,
            checkedAt: sessionStore.lastCheckedAt,
            now: now,
            ttl: sessionStore.configuration.validatedTTL
        )
    }

    private func label(pin: SessionContextMenuBarPin?) -> some View {
        let rendered = image(pin: pin)
        return Image(nsImage: rendered).accessibilityLabel(rendered.accessibilityDescription ?? L("AgentMeter"))
    }

    func image(pin: SessionContextMenuBarPin?) -> NSImage {
        let description = [store.menuBarAccessibilityDescription, pin?.accessibilityDescription]
            .compactMap { $0 }.joined(separator: ". ")
        if settings.menuBarStyle == .icon {
            return MenuBarTitleRenderer.iconImage(severity: store.worstMenuBarSeverity, accessibilityDescription: description)
        }
        var entries = store.menuBarProviderEntries
        if let pin { entries.append((pin.text, pin.severity)) }
        if entries.isEmpty { entries.append((L("AgentMeter"), .normal)) }
        return MenuBarTitleRenderer.image(entries: entries, accessibilityDescription: description)
    }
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
