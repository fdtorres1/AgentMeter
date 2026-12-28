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
    private var quotaTimer: Task<Void, Never>?
    private var quotaDeadlines: [String: Date] = [:]
    private var sleeping = false
    private var sessionWatcher: DispatchSourceFileSystemObject?
    private var watchedFile: URL?

    private var credentialsObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var refreshRequestObserver: NSObjectProtocol?
    private var codexAccountsObserver: AnyCancellable?
    private var claudeUpdatesObserver: AnyCancellable?
    private let clock: () -> Date
    private let writeSnapshot: @MainActor (UsageStore, SettingsStore) -> Bool
    private(set) var problems: [String: ProviderProblem] = [:]

    /// Superseded requests may still be running inside a provider cache.
    /// Keep their handles until completion so Resume cannot join pre-pause work.
    private struct Flight {
        let id: String
        let pause: Int
        let retry: Bool
        let due: Bool
        let task: Task<Void, Never>
    }
    private var flights: [UUID: Flight] = [:]
    private var lastCompletion: (date: Date, ids: Set<String>)?
    @Published private var pendingChecks: [String: UUID] = [:]
    private var checkedIDs: Set<String> = []
    private var waitingReceipts: Set<RefreshReceipt> = []
    @Published private var watcherRead: UUID?
    private var needsWatcherRead = false
    private var pendingCredits: (provider: AntigravityProvider, forceRefresh: Bool)?
    private var creditsTask: Task<Void, Never>?
    private var creditsReset: Task<Void, Never>?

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
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareForSleep() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAfterWake() }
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
            problems.removeValue(forKey: removed)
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
        quotaTimer?.cancel()
        sessionWatcher?.cancel()
        if let credentialsObserver {
            NotificationCenter.default.removeObserver(credentialsObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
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
        // A targeted expiry check must not cost every other provider a
        // regular tick. The full refresh below will adopt those flights.
        guard !sleeping, pendingChecks.values.allSatisfy({ flights[$0]?.due == true }) else { return }
        refresh()
    }

    func prepareForSleep() {
        sleeping = true
        quotaTimer?.cancel()
        quotaDeadlines.removeAll()
    }

    func refreshAfterWake() {
        sleeping = false
        refresh()
    }

    var nextQuotaCheck: Date? { quotaDeadlines.values.min() }

    /// The repeating timer can hit a 300s cache at 299.99s. Arm one wakeup
    /// just after the earliest deadline, collecting nearby profiles without
    /// ever rounding a provider's deadline down.
    private func scheduleQuotaCheck() {
        quotaTimer?.cancel()
        guard !sleeping, let date = nextQuotaCheck else { return }
        let delay = max(0, date.timeIntervalSince(clock())) + 0.05
        quotaTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.refreshDueQuotas()
        }
    }

    func refreshDueQuotas() {
        guard !sleeping else { return }
        let now = clock()
        let due = quotaDeadlines.filter { $0.value <= now }
        for id in due.keys {
            quotaDeadlines[id] = nil
            guard !isRefreshing(id), let provider = providers.first(where: { $0.id == id }),
                  settings.mode(for: id).isVisible(detected: provider.isDetected) else { continue }
            refreshSingleProvider(provider, forceRefresh: false, due: true)
        }
        scheduleQuotaCheck()
    }

    /// Providers currently visible per settings (mode + detection).
    var visibleProviders: [any UsageProvider] {
        providers.filter { settings.mode(for: $0.id).isVisible(detected: $0.isDetected) }
    }

    func state(for providerID: String) -> ProviderState {
        states[providerID] ?? .loading
    }

    func isRefreshing(_ id: String) -> Bool {
        pendingChecks[id] != nil || (id == "codex" && watcherRead != nil)
    }

    /// Preserve the original reading until the targeted attempt finishes.
    @discardableResult
    func retryProvider(_ id: String) -> Bool {
        guard !isRefreshing(id), let provider = providers.first(where: { $0.id == id }),
              settings.mode(for: id).isVisible(detected: provider.isDetected) else { return false }
        refreshSingleProvider(provider, forceRefresh: true, promptFree: true)
        return true
    }

    func setProviderMode(_ mode: ProviderMode, for id: String) {
        guard let provider = providers.first(where: { $0.id == id }) else { return }
        let previous = settings.mode(for: id)
        guard mode != previous else { return }
        settings.setMode(mode, for: id)
        if id == "codex" { watchNewestCodexSession() }
        if mode.isVisible(detected: provider.isDetected) {
            if !isRefreshing(id) {
                refreshSingleProvider(provider, forceRefresh: previous == .off, promptFree: previous == .off)
            }
            return
        }

        if let antigravity = provider as? AntigravityProvider {
            invalidateCredits()
            // Resume must not join a credits request from before Pause.
            creditsReset = Task { await antigravity.discardCredits() }
        }
        if quotaDeadlines.removeValue(forKey: id) != nil { scheduleQuotaCheck() }
        let wasChecking = pendingChecks.removeValue(forKey: id) != nil
        checkedIDs.remove(id)
        if id == "codex" {
            watcherRead = nil
            needsWatcherRead = false
        }
        settings.resetAlerts.clearPendingRecovery(for: id)
        lastSuccessfulChecks.removeValue(forKey: id)
        problems.removeValue(forKey: id)
        states[id] = .loading
        if wasChecking, pendingChecks.isEmpty {
            finishRefresh()
        } else {
            // Remove the paused provider promptly. This visibility-only write
            // cannot acknowledge a CLI request still waiting for another check.
            if pendingChecks.isEmpty { updateRefreshStatus() }
            if settings.agentAccessEnabled { _ = writeSnapshot(self, settings) }
        }
    }

    /// A replacement key may identify a different organization. Clear the old
    /// report and prevent an in-flight request from restoring it afterwards.
    func credentialDidChange(for providerID: String) {
        settings.resetAlerts.clearPendingRecovery(for: providerID)
        pendingChecks.removeValue(forKey: providerID)
        problems.removeValue(forKey: providerID)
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
        quotaTimer?.cancel()
        quotaDeadlines.removeAll()
        // Reserve every provider on the main actor before any fetch can run.
        // A superseding full check inherits CLI waiters, never old results.
        // A normal refresh can share a retry or a cached quota check. An explicit
        // refresh must own its work so older completions cannot signal it.
        pendingChecks = pendingChecks.filter { id, generation in
            guard !forceRefresh, let flight = flights[generation],
                  flight.pause == settings.pauseGeneration(for: id) else { return false }
            return providers.contains { $0.id == id && (flight.retry || $0 is CachedQuotaProvider) }
        }
        checkedIDs = Set(pendingChecks.keys)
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
            problems.removeValue(forKey: claude.id)
            lastSuccessfulChecks.removeValue(forKey: claude.id)
            if states[claude.id] != .loading { states[claude.id] = .loading }
        }
        watchNewestCodexSession()
        for provider in providers where pendingChecks[provider.id] == nil {
            refreshSingleProvider(provider, forceRefresh: forceRefresh)
        }
        if providers.isEmpty { finishRefresh() }
    }

    /// Targeted checks replace only their own slot in a running refresh.
    func refreshSingleProvider(
        _ provider: any UsageProvider, forceRefresh: Bool, promptFree: Bool = false, due: Bool = false
    ) {
        let id = provider.id
        if id == "codex" { watcherRead = nil }
        checkedIDs.insert(id)
        if refreshStatus != .checking { refreshStatus = .checking }
        startCheck(provider, forceRefresh: forceRefresh, promptFree: promptFree, watched: false, due: due)
    }

    private func startCheck(
        _ provider: any UsageProvider, forceRefresh: Bool, promptFree: Bool, watched: Bool, due: Bool = false
    ) {
        let id = provider.id
        let generation = UUID()
        let pause = settings.pauseGeneration(for: id)
        let previousDeadline = quotaDeadlines.removeValue(forKey: id)
        if previousDeadline != nil { scheduleQuotaCheck() }
        if provider is AntigravityProvider { invalidateCredits() }
        let draining = flights.values.filter { $0.id == id && $0.pause != pause }.map(\.task)
        if watched { watcherRead = generation } else { pendingChecks[id] = generation }
        let task = Task {
            defer { flights.removeValue(forKey: generation) }
            for previous in draining { await previous.value }
            if provider is AntigravityProvider { await creditsReset?.value }
            let isCurrent = {
                (watched ? self.watcherRead : self.pendingChecks[id]) == generation &&
                    self.settings.pauseGeneration(for: id) == pause &&
                    self.providers.contains(where: { $0.id == id }) &&
                    self.settings.mode(for: id).isVisible(detected: provider.isDetected)
            }
            let started = clock()
            if isCurrent() {
                await refreshProvider(provider, forceRefresh: forceRefresh, promptFree: promptFree, isCurrent: isCurrent)
            }
            // A cached read may finish just across expiry. Catch it up once,
            // but never re-arm an already overdue result from a due check.
            if isCurrent(), let cached = provider as? CachedQuotaProvider,
               case .ready(let usage) = states[id],
               let deadline = cached.quotaRefreshDate(for: usage), deadline > started {
                quotaDeadlines[id] = deadline
                scheduleQuotaCheck()
            }
            if watched {
                guard watcherRead == generation else { return }
                watcherRead = nil
                // The watcher can win the race to an expired app-server cache.
                // Publish that observation without completing a refresh receipt.
                if let previousDeadline, previousDeadline <= clock(), pendingChecks.isEmpty,
                   settings.agentAccessEnabled {
                    _ = writeSnapshot(self, settings)
                }
            } else {
                guard pendingChecks[id] == generation else { return }
                if let antigravity = provider as? AntigravityProvider, isCurrent(), case .ready = states[id] {
                    pendingCredits = (antigravity, forceRefresh)
                }
                pendingChecks.removeValue(forKey: id)
                if pendingChecks.isEmpty { finishRefresh() }
            }
            if id == "codex", needsWatcherRead {
                needsWatcherRead = false
                refreshWatchedCodex()
            }
        }
        flights[generation] = Flight(id: id, pause: pause, retry: promptFree, due: due, task: task)
    }

    private func finishRefresh() {
        if !checkedIDs.isEmpty { lastCompletion = (clock(), checkedIDs) }
        checkedIDs.removeAll()
        updateRefreshStatus()
        let receipts = waitingReceipts
        waitingReceipts.removeAll()
        if settings.agentAccessEnabled, writeSnapshot(self, settings) {
            receipts.forEach { $0.acknowledge() }
        }
        // A slow optional command must never hold up quotas or CLI callers.
        if let request = pendingCredits {
            pendingCredits = nil
            creditsTask = Task {
                await refreshCredits(for: request.provider, forceRefresh: request.forceRefresh)
            }
        }
    }

    private func invalidateCredits() {
        pendingCredits = nil
        creditsTask?.cancel()
        creditsTask = nil
    }

    private func refreshCredits(for provider: AntigravityProvider, forceRefresh: Bool) async {
        let id = provider.id
        func isCurrent() -> Bool {
            !Task.isCancelled && settings.mode(for: id).isVisible(detected: provider.isDetected)
        }
        guard isCurrent(), case .ready = states[id] else { return }
        let credits = await provider.refreshCredits(forceRefresh: forceRefresh)
        guard isCurrent(), case .ready(var usage) = states[id], usage.antigravityCredits != credits else { return }
        usage.antigravityCredits = credits
        states[id] = .ready(usage)
        // An unrelated check in progress will pick up the new credits when
        // it completes. Never complete a receipt or change the quota clock here.
        if pendingChecks.isEmpty, settings.agentAccessEnabled {
            _ = writeSnapshot(self, settings)
        }
    }

    private func updateRefreshStatus() {
        let visible = visibleProviders
        guard let lastCompletion, !visible.isEmpty else {
            refreshStatus = .empty
            return
        }
        let successful = visible.filter { provider in
            if case .ready = states[provider.id] { return true }
            return false
        }
        let completedAt = lastCompletion.date
        if successful.isEmpty {
            refreshStatus = .failed(completedAt)
        } else if successful.count < visible.count {
            refreshStatus = .partial(completedAt)
        } else if visible.allSatisfy({ lastCompletion.ids.contains($0.id) }) {
            refreshStatus = .checked(completedAt)
        } else {
            refreshStatus = .targeted(completedAt)
        }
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
            lastSuccessfulChecks[provider.id] = clock()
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
            guard isCurrent() else { return }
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
            var previous = states[provider.id] ?? .loading
            if provider is AntigravityProvider, case .ready(var usage) = previous {
                usage.antigravityCredits = nil
                previous = .ready(usage)
            }
            states[provider.id] = ProviderState.nextState(
                after: previous,
                failure: problem.message,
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
        guard let codex = providers.first(where: { $0.id == "codex" && $0 is CodexProvider }),
              settings.mode(for: codex.id).isVisible(detected: codex.isDetected) else { return }
        guard !isRefreshing("codex") else {
            needsWatcherRead = true
            return
        }
        startCheck(codex, forceRefresh: false, promptFree: false, watched: true)
    }

    /// Watches the newest rollout file so appended token_count events update the
    /// Codex meter immediately, without waiting for the next timer tick.
    private func watchNewestCodexSession() {
        let primaryCodex = providers.first { $0.id == "codex" && $0 is CodexProvider }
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
