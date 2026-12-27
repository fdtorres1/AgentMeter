import Foundation
import Combine
import AppKit
import AgentMeterStatusKit

/// Holds the latest usage for all providers and refreshes them on a timer,
/// plus a file watcher so Codex numbers update right after CLI activity.
@MainActor
final class UsageStore: ObservableObject {
    /// Per-provider state, keyed by provider id.
    @Published private(set) var states: [String: ProviderState] = [:]
    @Published private(set) var refreshStatus: RefreshStatus = .empty
    private(set) var lastSuccessfulChecks: [String: Date] = [:]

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
    private let clock: () -> Date
    private let writeSnapshot: @MainActor (UsageStore, SettingsStore) -> Bool
    private var pendingChecks: [String: UUID] = [:]
    private var checkedIDs: Set<String> = []
    private var waitingReceipts: Set<RefreshReceipt> = []
    private var watcherRead: UUID?
    private var needsWatcherRead = false

    init(
        settings: SettingsStore,
        providers: [any UsageProvider]? = nil,
        clock: @escaping () -> Date = Date.init,
        writeSnapshot: @escaping @MainActor (UsageStore, SettingsStore) -> Bool = StatusSnapshotWriter.writeIfEnabled
    ) {
        self.settings = settings
        self.clock = clock
        self.writeSnapshot = writeSnapshot
        self.providers = providers ?? Self.defaultProviders(for: settings)
        for provider in self.providers {
            states[provider.id] = .loading
        }
        refresh()
        rescheduleTimer()
        // Only the default provider list is dynamic. Replacing an injected
        // set on a settings change could start real credential and CLI reads.
        if providers == nil {
            codexAccountsObserver = settings.$codexExtraAccounts
                .dropFirst()
                .removeDuplicates()
                .sink { [weak self] accounts in
                    self?.rebuildProviders(extraAccounts: accounts)
                }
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
        ) { [weak self] notification in
            let receipt = notification.object as? RefreshReceipt
            MainActor.assumeIsolated {
                guard let self else { return }
                if let receipt {
                    guard self.settings.agentAccessEnabled else { return }
                    self.waitingReceipts.insert(receipt)
                }
                self.refresh(forceRefresh: true)
            }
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
            lastSuccessfulChecks.removeValue(forKey: removed)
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
            Task { @MainActor in self.refreshOnTimer() }
        }
    }

    /// A slow check can outlast a complete timer interval. Give it time to
    /// finish, especially when it is bypassing a provider's success cache.
    func refreshOnTimer() {
        guard pendingChecks.isEmpty else { return }
        refresh()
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
        lastSuccessfulChecks.removeValue(forKey: providerID)
        states[providerID] = .loading
        refresh()
    }

    /// Changing the Claude Code update preference must not fetch other providers.
    private func refreshClaudeUsage() {
        guard let claude = providers.first(where: { $0 is ClaudeProvider }),
              settings.mode(for: claude.id).isVisible(detected: claude.isDetected) else { return }
        refreshSingleProvider(claude, forceRefresh: false)
    }

    func refresh(forceRefresh: Bool = false) {
        let providers = visibleProviders
        // Reserve every provider on the main actor before any fetch can run.
        // A superseding full check inherits CLI waiters, never old results.
        pendingChecks.removeAll()
        checkedIDs.removeAll()
        watcherRead = nil
        needsWatcherRead = false
        if settings.quotaRecoveryEnabled {
            for hidden in self.providers where !providers.contains(where: { $0.id == hidden.id }) {
                settings.resetAlerts.clearPendingRecovery(for: hidden.id)
            }
        }
        if let claude = self.providers.first(where: { $0 is ClaudeProvider }),
           !providers.contains(where: { $0.id == claude.id }) {
            // If the profile disappeared or was turned off, also clear diagnostics
            // and invalidate any CLI request that was already running.
            lastSuccessfulChecks.removeValue(forKey: claude.id)
            if states[claude.id] != .loading { states[claude.id] = .loading }
        }
        watchNewestCodexSession()
        for provider in providers {
            refreshSingleProvider(provider, forceRefresh: forceRefresh)
        }
        if providers.isEmpty { finishRefresh() }
    }

    /// Targeted checks replace only their own slot in a running refresh.
    func refreshSingleProvider(_ provider: any UsageProvider, forceRefresh: Bool) {
        let id = provider.id
        let generation = UUID()
        if id == "codex" { watcherRead = nil }
        pendingChecks[id] = generation
        checkedIDs.insert(id)
        if refreshStatus != .checking { refreshStatus = .checking }
        Task {
            await refreshProvider(provider, forceRefresh: forceRefresh, generation: generation)
            guard pendingChecks[id] == generation else { return }
            pendingChecks.removeValue(forKey: id)
            if pendingChecks.isEmpty { finishRefresh() }
            if id == "codex", needsWatcherRead {
                needsWatcherRead = false
                refreshWatchedCodex()
            }
        }
    }

    private func finishRefresh() {
        let visible = visibleProviders
        let successful = visible.filter { provider in
            if case .ready = states[provider.id] { return true }
            return false
        }
        let completedAt = clock()
        if visible.isEmpty {
            refreshStatus = .empty
        } else if successful.isEmpty {
            refreshStatus = .failed(completedAt)
        } else if successful.count < visible.count {
            refreshStatus = .partial(completedAt)
        } else if visible.allSatisfy({ checkedIDs.contains($0.id) }) {
            refreshStatus = .checked(completedAt)
        } else {
            refreshStatus = .targeted(completedAt)
        }
        checkedIDs.removeAll()
        let receipts = waitingReceipts
        waitingReceipts.removeAll()
        if settings.agentAccessEnabled, writeSnapshot(self, settings) {
            receipts.forEach { $0.acknowledge() }
        }
    }

    private func refreshProvider(_ provider: any UsageProvider, forceRefresh: Bool, generation: UUID) async {
        func isCurrent() -> Bool {
            pendingChecks[provider.id] == generation || watcherRead == generation
        }
        guard isCurrent(), providers.contains(where: { $0.id == provider.id }),
              settings.mode(for: provider.id).isVisible(detected: provider.isDetected) else { return }
        do {
            let usage = try await provider.fetch(forceRefresh: forceRefresh)
            guard isCurrent() else { return }
            let previousCodexIdentity = states[provider.id]?.usage?.codexAccountIdentity
            lastSuccessfulChecks[provider.id] = clock()
            states[provider.id] = .ready(usage)
            await notificationManager.notifyIfNeeded(
                provider: provider,
                usage: usage,
                settings: settings,
                previousCodexIdentity: previousCodexIdentity
            ) {
                isCurrent() &&
                    self.states[provider.id] == .ready(usage) &&
                    self.providers.contains(where: { $0.id == provider.id }) &&
                    self.settings.mode(for: provider.id).isVisible(detected: provider.isDetected)
            }
        } catch {
            guard isCurrent() else { return }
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
            let previous = states[provider.id] ?? .loading
            states[provider.id] = ProviderState.nextState(
                after: previous,
                failure: error.localizedDescription,
                at: clock()
            )
        }
    }

    private var titleProviders: [any UsageProvider] {
        visibleProviders.filter { settings.showsInMenuBar($0.id) }
    }

    /// Colored menu bar segments with per-provider severity.
    var menuBarEntries: [(text: String, severity: MenuBarSeverity)] {
        let entries = menuBarProviderEntries
        return entries.isEmpty && titleProviders.isEmpty ? [(L("AgentMeter"), .normal)] : entries
    }

    var menuBarProviderEntries: [(text: String, severity: MenuBarSeverity)] {
        let providers = titleProviders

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

    /// Coalesce writes during a Codex check without waiting for unrelated
    /// providers. A busy transcript must never supersede a requested check.
    private func refreshWatchedCodex() {
        guard let codex = providers.first(where: { $0.id == "codex" }) else { return }
        guard pendingChecks["codex"] == nil else {
            needsWatcherRead = true
            return
        }
        let generation = UUID()
        watcherRead = generation
        Task {
            await refreshProvider(codex, forceRefresh: false, generation: generation)
            if watcherRead == generation { watcherRead = nil }
        }
    }

    /// Watches the newest rollout file so appended token_count events update the
    /// Codex meter immediately, without waiting for the next timer tick.
    private func watchNewestCodexSession() {
        let primaryCodex = providers.first { $0.id == "codex" && $0 is CodexProvider }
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
            Task { @MainActor in self.refreshWatchedCodex() }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        sessionWatcher = source
        watchedFile = newest
    }
}
