import Foundation
import Combine
import AppKit

/// Holds the latest usage for all providers and refreshes them on a timer,
/// plus a file watcher so Codex numbers update right after CLI activity.
@MainActor
final class UsageStore: ObservableObject {
    /// Per-provider state, keyed by provider id.
    @Published private(set) var states: [String: ProviderState] = [:]
    @Published var lastRefreshed: Date?

    @Published private(set) var providers: [any UsageProvider]
    let settings: SettingsStore
    lazy var notificationManager = NotificationManager()

    private let codexReader = CodexUsageReader()
    private var timer: Timer?
    private var sessionWatcher: DispatchSourceFileSystemObject?
    private var watchedFile: URL?

    private var credentialsObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var refreshRequestObserver: NSObjectProtocol?
    private var codexAccountsObserver: AnyCancellable?
    private var claudeUpdatesObserver: AnyCancellable?
    private var credentialGenerations: [String: Int] = [:]

    init(
        settings: SettingsStore,
        providers: [any UsageProvider]? = nil
    ) {
        self.settings = settings
        self.providers = providers ?? Self.defaultProviders(for: settings)
        for provider in self.providers {
            states[provider.id] = .loading
        }
        refresh()
        rescheduleTimer()
        codexAccountsObserver = settings.$codexExtraAccounts
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] accounts in
                self?.rebuildProviders(extraAccounts: accounts)
            }
        claudeUpdatesObserver = settings.$claudeCLIUpdatesEnabled
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.refreshClaudeUsage() }
        credentialsObserver = NotificationCenter.default.addObserver(
            forName: .providerCredentialsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refreshRequestObserver = NotificationCenter.default.addObserver(
            forName: .agentMeterRefreshRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh(forceRefresh: true) }
        }
    }

    nonisolated static var defaultProviders: [any UsageProvider] {
        defaultProviders(extraAccounts: [])
    }

    private static func defaultProviders(
        for settings: SettingsStore, extraAccounts: [CodexAccountConfig]? = nil
    ) -> [any UsageProvider] {
        let claude = ClaudeProvider(updatesEnabled: {
            settings.claudeCLIUpdatesEnabled && settings.mode(for: "claude") != .off
        })
        return defaultProviders(extraAccounts: extraAccounts ?? settings.codexExtraAccounts, claude: claude)
    }

    nonisolated static func defaultProviders(
        extraAccounts: [CodexAccountConfig], claude: ClaudeProvider = ClaudeProvider()
    ) -> [any UsageProvider] {
        var result: [any UsageProvider] = [CodexProvider()]
        for config in extraAccounts {
            result.append(CodexProvider(accountConfig: config))
        }
        let others: [any UsageProvider] = [
            CursorProvider(), claude, ClaudeAPIProvider(), GeminiProvider(), AntigravityProvider(),
            OpenRouterProvider(), DeepSeekProvider(), MoonshotProvider(),
            ZaiProvider(), VeniceProvider(),
        ]
        result.append(contentsOf: others)
        return result
    }

    private func rebuildProviders(extraAccounts: [CodexAccountConfig]) {
        let newProviders = Self.defaultProviders(for: settings, extraAccounts: extraAccounts)
        let oldIDs = Set(providers.map(\.id))
        let newIDs = Set(newProviders.map(\.id))
        providers = newProviders
        for removed in oldIDs.subtracting(newIDs) {
            settings.resetAlerts.clearPendingRecovery(for: removed)
            credentialGenerations[removed, default: 0] += 1
            states.removeValue(forKey: removed)
            CodexAccountCache.shared.clear(providerID: removed)
        }
        for added in newIDs.subtracting(oldIDs) {
            states[added] = .loading
        }
        refresh()
    }

    deinit {
        timer?.invalidate()
        sessionWatcher?.cancel()
        if let credentialsObserver {
            NotificationCenter.default.removeObserver(credentialsObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let refreshRequestObserver {
            NotificationCenter.default.removeObserver(refreshRequestObserver)
        }
    }

    func rescheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(
            withTimeInterval: settings.refreshInterval,
            repeats: true
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.refresh() }
        }
    }

    /// Providers currently visible per settings (mode + detection).
    var visibleProviders: [any UsageProvider] {
        providers.filter { settings.mode(for: $0.id).isVisible(detected: $0.isDetected) }
    }

    func state(for providerID: String) -> ProviderState {
        states[providerID] ?? .loading
    }

    /// A replacement key may identify a different organization. Clear the old
    /// report and prevent an in-flight request from restoring it afterwards.
    func credentialDidChange(for providerID: String) {
        settings.resetAlerts.clearPendingRecovery(for: providerID)
        credentialGenerations[providerID, default: 0] += 1
        states[providerID] = .loading
        refresh()
    }

    /// Changing the Claude Code update preference must not fetch other providers.
    private func refreshClaudeUsage() {
        guard let claude = providers.first(where: { $0 is ClaudeProvider }),
              settings.mode(for: claude.id).isVisible(detected: claude.isDetected) else { return }
        Task {
            await refreshProvider(claude, forceRefresh: false)
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings)
        }
    }

    func refresh(forceRefresh: Bool = false) {
        let providers = visibleProviders
        if settings.quotaRecoveryEnabled {
            for hidden in self.providers where !providers.contains(where: { $0.id == hidden.id }) {
                settings.resetAlerts.clearPendingRecovery(for: hidden.id)
            }
        }
        if let claude = self.providers.first(where: { $0 is ClaudeProvider }),
           !providers.contains(where: { $0.id == claude.id }) {
            // If the profile disappeared or was turned off, also clear diagnostics
            // and invalidate any CLI request that was already running.
            credentialGenerations[claude.id, default: 0] += 1
            if states[claude.id] != .loading { states[claude.id] = .loading }
        }
        watchNewestCodexSession()
        let startedAt = Date()
        lastRefreshed = startedAt
        Task {
            await withTaskGroup(of: Void.self) { group in
                for provider in providers {
                    group.addTask {
                        await self.refreshProvider(provider, forceRefresh: forceRefresh)
                        DebugLog.write("refresh: \(provider.id) done")
                    }
                }
            }
            DebugLog.write("refresh: all done, writing snapshot")
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings)
            // Quota state and the primary snapshot are already available, even
            // if the optional Antigravity command runs until its hard timeout.
            if let antigravity = providers.compactMap({ $0 as? AntigravityProvider }).first {
                Task { await refreshAntigravityCredits(for: antigravity, forceRefresh: forceRefresh, startedAt: startedAt) }
            }
        }
    }

    private func refreshAntigravityCredits(
        for provider: AntigravityProvider, forceRefresh: Bool, startedAt: Date
    ) async {
        let id = provider.id
        let generation = credentialGenerations[id, default: 0]
        guard lastRefreshed == startedAt, case .ready = state(for: id),
              settings.mode(for: id).isVisible(detected: provider.isDetected) else { return }
        let credits = await provider.refreshCredits(forceRefresh: forceRefresh)
        guard lastRefreshed == startedAt, credentialGenerations[id, default: 0] == generation,
              settings.mode(for: id).isVisible(detected: provider.isDetected),
              case .ready(var usage) = state(for: id), usage.antigravityCredits != credits else { return }
        usage.antigravityCredits = credits
        states[id] = .ready(usage)
        StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings)
    }

    private func refreshProvider(_ provider: any UsageProvider, forceRefresh: Bool) async {
        // A local account switch can happen during a CLI read.
        // Only the most recently started read may publish a result.
        if provider is ClaudeProvider || provider is CodexProvider || provider is AntigravityProvider {
            guard providers.contains(where: { $0.id == provider.id }),
                  settings.mode(for: provider.id).isVisible(detected: provider.isDetected) else { return }
            credentialGenerations[provider.id, default: 0] += 1
        }
        let generation = credentialGenerations[provider.id, default: 0]
        do {
            let usage = try await provider.fetch(forceRefresh: forceRefresh)
            guard credentialGenerations[provider.id, default: 0] == generation else { return }
            let previousCodexIdentity = states[provider.id]?.usage?.codexAccountIdentity
            states[provider.id] = .ready(usage)
            await notificationManager.notifyIfNeeded(
                provider: provider,
                usage: usage,
                settings: settings,
                previousCodexIdentity: previousCodexIdentity
            ) {
                self.credentialGenerations[provider.id, default: 0] == generation &&
                    self.states[provider.id] == .ready(usage) &&
                    self.providers.contains(where: { $0.id == provider.id }) &&
                    self.settings.mode(for: provider.id).isVisible(detected: provider.isDetected)
            }
        } catch {
            guard credentialGenerations[provider.id, default: 0] == generation else { return }
            if (error as? CodexAppServerError) == .notSignedIn ||
                (error as? AntigravityCLIError) == .notSignedIn {
                settings.resetAlerts.clearPendingRecovery(for: provider.id)
            }
            if let claudeError = error as? ClaudeError {
                if case .error = claudeError.providerState {
                    settings.resetAlerts.clearPendingRecovery(for: provider.id)
                }
                states[provider.id] = claudeError.providerState
                return
            }
            var previous = states[provider.id] ?? .loading
            if provider is AntigravityProvider, case .ready(var usage) = previous {
                usage.antigravityCredits = nil
                previous = .ready(usage)
            }
            states[provider.id] = ProviderState.nextState(
                after: previous,
                failure: error.localizedDescription,
                at: Date()
            )
        }
    }

    private var titleProviders: [any UsageProvider] {
        visibleProviders.filter { settings.showsInMenuBar($0.id) }
    }

    /// Colored menu bar segments with per-provider severity.
    var menuBarEntries: [(text: String, severity: MenuBarSeverity)] {
        let providers = titleProviders
        guard !providers.isEmpty else { return [("AgentMeter", .normal)] }

        switch settings.menuBarStyle {
        case .full:
            return providers.map { providerMenuBarEntry(for: $0) }
        case .compact:
            if let entry = mostConstrainedMenuBarEntry(from: providers) {
                return [entry]
            }
            return providers.map { providerMenuBarEntry(for: $0) }
        case .icon:
            return []
        }
    }

    /// Worst severity across title providers (for icon-only menu bar style).
    var worstMenuBarSeverity: MenuBarSeverity {
        let providers = titleProviders
        guard !providers.isEmpty else { return .normal }

        let severities = providers.map {
            MenuBarTitleRenderer.severity(
                for: state(for: $0.id),
                balanceThreshold: settings.balanceNotificationThreshold
            )
        }
        return Self.worstSeverity(severities)
    }

    /// Menu bar text, e.g. "Cx 5% · Cu 20%". Only visible providers with menu-bar
    /// visibility appear; compact mode shows the single most constrained entry.
    var menuBarTitle: String {
        menuBarEntries.map(\.text).joined(separator: " · ")
    }

    /// Spoken summary for the raster menu bar title (VoiceOver).
    var menuBarAccessibilityDescription: String {
        MenuBarAccessibilitySummary.build(
            providers: menuBarSummaryProviders.map {
                MenuBarAccessibilitySummary.ProviderInput(
                    displayName: $0.displayName,
                    state: state(for: $0.id)
                )
            },
            countDirection: settings.countDirection,
            balanceThreshold: settings.balanceNotificationThreshold
        )
    }

    /// Providers included in the spoken menu bar summary (icon mode always lists all).
    private var menuBarSummaryProviders: [any UsageProvider] {
        let providers = titleProviders
        guard !providers.isEmpty else { return [] }

        switch settings.menuBarStyle {
        case .full, .icon:
            return providers
        case .compact:
            if let provider = mostConstrainedMenuBarProvider(from: providers) {
                return [provider]
            }
            return providers
        }
    }

    private func providerMenuBarEntry(for provider: any UsageProvider) -> (text: String, severity: MenuBarSeverity) {
        let providerState = state(for: provider.id)
        return (
            providerEntryText(for: provider, state: providerState),
            MenuBarTitleRenderer.severity(
                for: providerState,
                balanceThreshold: settings.balanceNotificationThreshold
            )
        )
    }

    private func providerEntryText(for provider: any UsageProvider, state: ProviderState) -> String {
        switch state {
        case .loading:
            return "\(provider.shortCode) …"
        case .error:
            return "\(provider.shortCode) !"
        case .ready(let usage), .stale(let usage, _, _):
            guard let summary = usage.menuSummary(direction: settings.countDirection) else {
                return "\(provider.shortCode) ?"
            }
            return "\(provider.shortCode) \(summary)"
        }
    }

    private func mostConstrainedMenuBarProvider(
        from providers: [any UsageProvider]
    ) -> (any UsageProvider)? {
        var bestPercent: (provider: any UsageProvider, used: Double)?
        var firstBalance: (provider: any UsageProvider, usage: ProviderUsage)?

        for provider in providers {
            guard let usage = state(for: provider.id).usage else { continue }
            if let worst = usage.worstWindow {
                if bestPercent == nil || worst.usedPercent > bestPercent!.used {
                    bestPercent = (provider, worst.usedPercent)
                }
            } else if usage.balance != nil, firstBalance == nil {
                firstBalance = (provider, usage)
            }
        }

        if let best = bestPercent {
            return best.provider
        }
        if let balance = firstBalance {
            return balance.provider
        }
        return nil
    }

    private func mostConstrainedMenuBarEntry(
        from providers: [any UsageProvider]
    ) -> (text: String, severity: MenuBarSeverity)? {
        guard let provider = mostConstrainedMenuBarProvider(from: providers) else { return nil }
        return providerMenuBarEntry(for: provider)
    }

    nonisolated private static func worstSeverity(_ severities: [MenuBarSeverity]) -> MenuBarSeverity {
        let rank: (MenuBarSeverity) -> Int = { severity in
            switch severity {
            case .critical: return 3
            case .warning: return 2
            case .stale: return 1
            case .normal: return 0
            }
        }
        return severities.max(by: { rank($0) < rank($1) }) ?? .normal
    }

    // MARK: - Codex session file watching

    /// Watches the newest rollout file so appended token_count events update the
    /// Codex meter immediately, without waiting for the next timer tick.
    private func watchNewestCodexSession() {
        let primaryCodex = providers.first { $0.id == "codex" }
        guard let primaryCodex,
              settings.mode(for: "codex").isVisible(detected: primaryCodex.isDetected),
              let newest = codexReader.recentSessionFiles(limit: 1).first,
              newest != watchedFile else {
            return
        }

        sessionWatcher?.cancel()
        sessionWatcher = nil
        watchedFile = nil

        let descriptor = open(newest.path, O_EVTONLY)
        guard descriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .delete, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.refreshProvider(primaryCodex, forceRefresh: false) }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        sessionWatcher = source
        watchedFile = newest
    }
}
