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
    private(set) var problems: [String: ProviderProblem] = [:]

    private struct ProviderRefresh {
        let credentialGeneration: Int
        let pauseGeneration: Int
        let task: Task<Void, Never>
    }

    @Published private var providerRefreshes: [String: ProviderRefresh] = [:]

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
            problems.removeValue(forKey: removed)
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

    func isRefreshing(_ providerID: String) -> Bool {
        providerRefreshes[providerID] != nil
    }

    /// Retry only this provider, preserving any stale reading during the attempt.
    @discardableResult
    func retryProvider(_ providerID: String) -> Bool {
        guard !isRefreshing(providerID), let provider = providers.first(where: { $0.id == providerID }),
              let task = startProviderRefresh(provider, forceRefresh: true, promptFree: true) else { return false }
        writeSnapshot(after: task)
        return true
    }

    func setProviderMode(_ mode: ProviderMode, for providerID: String) {
        guard let provider = providers.first(where: { $0.id == providerID }) else { return }
        let previous = settings.mode(for: providerID)
        guard mode != previous else { return }
        settings.setMode(mode, for: providerID)
        if providerID == "codex" { watchNewestCodexSession() }
        if mode == .off {
            problems.removeValue(forKey: providerID)
            states[providerID] = .loading
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings)
        } else if let task = startProviderRefresh(
            provider, forceRefresh: previous == .off, promptFree: previous == .off
        ) {
            writeSnapshot(after: task)
        } else {
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings)
        }
    }

    /// A replacement key may identify a different organization. Clear the old
    /// report and prevent an in-flight request from restoring it afterwards.
    func credentialDidChange(for providerID: String) {
        settings.resetAlerts.clearPendingRecovery(for: providerID)
        credentialGenerations[providerID, default: 0] += 1
        problems.removeValue(forKey: providerID)
        states[providerID] = .loading
        refresh()
    }

    /// Changing the Claude Code update preference must not fetch other providers.
    private func refreshClaudeUsage() {
        guard let claude = providers.first(where: { $0 is ClaudeProvider }),
              let task = startProviderRefresh(claude, forceRefresh: false) else { return }
        writeSnapshot(after: task)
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
            if settings.mode(for: claude.id) != .off {
                credentialGenerations[claude.id, default: 0] += 1
            }
            problems.removeValue(forKey: claude.id)
            if states[claude.id] != .loading { states[claude.id] = .loading }
        }
        watchNewestCodexSession()
        lastRefreshed = Date()
        let refreshes = providers.compactMap { startProviderRefresh($0, forceRefresh: forceRefresh) }
        Task {
            for refresh in refreshes { await refresh.value }
            DebugLog.write("refresh: all done, writing snapshot")
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings)
        }
    }

    private func writeSnapshot(after task: Task<Void, Never>) {
        Task {
            await task.value
            StatusSnapshotWriter.writeIfEnabled(store: self, settings: settings)
        }
    }

    /// All entry points see the same in-flight task. A changed credential may
    /// start immediately. Resuming with the same credential waits for the old
    /// task, so a provider cache cannot join the request started before Pause.
    private func startProviderRefresh(
        _ provider: any UsageProvider, forceRefresh: Bool, promptFree: Bool = false
    ) -> Task<Void, Never>? {
        let id = provider.id
        guard providers.contains(where: { $0.id == id }),
              settings.mode(for: id).isVisible(detected: provider.isDetected) else { return nil }
        let credentialGeneration = credentialGenerations[id, default: 0]
        let pauseGeneration = settings.pauseGeneration(for: id)
        let previous = providerRefreshes[id]
        if let previous, previous.credentialGeneration == credentialGeneration,
           previous.pauseGeneration == pauseGeneration { return previous.task }

        let task = Task {
            defer {
                if providerRefreshes[id]?.credentialGeneration == credentialGeneration,
                   providerRefreshes[id]?.pauseGeneration == pauseGeneration {
                    providerRefreshes.removeValue(forKey: id)
                }
            }
            if let previous, previous.credentialGeneration == credentialGeneration {
                await previous.task.value
            }
            let isCurrent = {
                self.credentialGenerations[id, default: 0] == credentialGeneration &&
                    self.settings.pauseGeneration(for: id) == pauseGeneration &&
                    self.providers.contains(where: { $0.id == id }) &&
                    self.settings.mode(for: id).isVisible(detected: provider.isDetected)
            }
            guard isCurrent() else { return }
            await refreshProvider(provider, forceRefresh: forceRefresh, promptFree: promptFree, isCurrent: isCurrent)
        }
        providerRefreshes[id] = ProviderRefresh(
            credentialGeneration: credentialGeneration, pauseGeneration: pauseGeneration, task: task
        )
        return task
    }

    private func refreshProvider(
        _ provider: any UsageProvider, forceRefresh: Bool, promptFree: Bool, isCurrent: @escaping () -> Bool
    ) async {
        do {
            let usage: ProviderUsage
            if promptFree {
                usage = try await provider.retryUsage()
            } else {
                usage = try await provider.fetch(forceRefresh: forceRefresh)
            }
            guard isCurrent() else { return }
            let previousCodexIdentity = states[provider.id]?.usage?.codexAccountIdentity
            problems.removeValue(forKey: provider.id)
            states[provider.id] = .ready(usage)
            await notificationManager.notifyIfNeeded(
                provider: provider,
                usage: usage,
                settings: settings,
                previousCodexIdentity: previousCodexIdentity
            ) {
                isCurrent() && self.states[provider.id] == .ready(usage)
            }
        } catch {
            guard isCurrent(), !(error is CancellationError) else { return }
            let problem = ProviderProblem(error)
            problems[provider.id] = problem
            if let claudeError = error as? ClaudeError {
                if case .error = claudeError.providerState {
                    settings.resetAlerts.clearPendingRecovery(for: provider.id)
                }
                states[provider.id] = claudeError.providerState
                return
            }
            guard problem.retainsPreviousUsage else {
                settings.resetAlerts.clearPendingRecovery(for: provider.id)
                states[provider.id] = .error(problem.message)
                return
            }
            let previous = states[provider.id] ?? .loading
            states[provider.id] = ProviderState.nextState(
                after: previous,
                failure: problem.message,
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
              let newest = codexReader.recentSessionFiles(limit: 1).first else {
            sessionWatcher?.cancel()
            sessionWatcher = nil
            watchedFile = nil
            return
        }
        guard newest != watchedFile else { return }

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
            Task { self.startProviderRefresh(primaryCodex, forceRefresh: false) }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        sessionWatcher = source
        watchedFile = newest
    }
}
