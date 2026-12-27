import Foundation
import Combine

/// Independent of UsageStore: file events never fetch quota or write agent snapshots.
@MainActor
final class SessionContextStore: ObservableObject {
    typealias Read = @Sendable (URL) async -> SessionTranscriptReadResult
    typealias CatalogLoader = @Sendable (SessionContextSource) async -> SessionSourceDiscovery.Catalog

    @Published private(set) var sessions: [SessionContextEntry] = []
    @Published private(set) var selectedSessionID: String?
    @Published private(set) var selectedSource: SessionContextSource?
    @Published private(set) var transcript = SessionTranscriptState()
    @Published private(set) var availability: SessionContextAvailability = .disabled
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var historyLimited = false
    @Published private(set) var catalogLimited = false
    @Published private(set) var detailsFocusRequest: UInt = 0
    private(set) var hasIncompleteRecord = false
    private var predictionHistoryLimited = false
    private var caughtUp = false

    private(set) var configuration: SessionContextConfiguration
    private let settings: SettingsStore
    private let clock: () -> Date
    private let loadCatalog: CatalogLoader
    private let makeRead: (SessionContextSource) -> Read
    private let pollInterval: TimeInterval?
    private var read: Read
    private var parser: any SessionMetadataParser = AntigravitySessionParser()
    private var observedURL: URL?
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var continuation: Task<Void, Never>?
    private var monitor: SessionSourceMonitor?
    private var timer: Timer?
    private var observer: AnyCancellable?
    private var inFlight = false
    private var pending = false

    init(settings: SettingsStore, clock: @escaping () -> Date = Date.init,
         pollInterval: TimeInterval? = 15,
         loadCatalog: @escaping CatalogLoader = { source in
             await Task.detached(priority: .utility) { SessionSourceDiscovery.sessions(in: source) }.value
         }, makeRead: @escaping (SessionContextSource) -> Read = SessionContextStore.defaultRead) {
        self.settings = settings
        self.configuration = settings.sessionContext
        self.clock = clock
        self.pollInterval = pollInterval
        self.loadCatalog = loadCatalog
        self.makeRead = makeRead
        self.read = { _ in .init(lines: [], didReset: false, hasMore: false, isAvailable: false, historyTruncated: false) }
        observer = settings.$sessionContext.dropFirst().removeDuplicates().sink { [weak self] value in
            self?.updateConfiguration(value)
        }
        configure(configuration)
    }

    nonisolated private static func defaultRead(_ source: SessionContextSource) -> Read {
        let reader = SessionTranscriptReader(scopeRoot: source.rootURL)
        return { url in await reader.read(url: url) }
    }

    deinit {
        task?.cancel()
        continuation?.cancel()
        monitor?.cancel()
        timer?.invalidate()
    }

    var isCodex: Bool { selectedSource?.kind == .codex }
    var sourceCheckLifetime: TimeInterval { isCodex ? 300 : configuration.validatedTTL }

    /// The same manual override and reported window drive all three surfaces.
    var effectiveCapacity: Int? {
        configuration.effectiveCapacity(for: selectedSource) ?? transcript.lastRequest?.codex?.reportedCapacity
    }

    func prediction(now: Date) -> SessionCachePrediction {
        guard !isCodex else { return .init(kind: .unknown, remainingSeconds: nil, reason: .unsupported) }
        var state = transcript
        if hasIncompleteRecord { state.invalidationReason = .incompleteRequest }
        else if predictionHistoryLimited, state.invalidationReason == nil || state.invalidationReason == .missingTelemetry {
            state.invalidationReason = .partialHistory
        }
        return SessionCachePrediction.evaluate(state: state, now: now,
            lastCheckedAt: availability == .ready ? lastCheckedAt : nil, ttl: configuration.validatedTTL)
    }

    func selectSource(_ id: String) {
        var value = settings.sessionContext
        guard id != selectedSource?.id, value.sources.contains(where: { $0.id == id && $0.isEnabled }) else { return }
        value.selectedSourceID = id
        value.selectedSessionID = nil
        settings.sessionContext = value
    }

    /// nil explicitly means follow most recently modified; it never means foreground focus.
    func selectSession(_ id: String?) {
        guard let source = selectedSource,
              id == nil || id == configuration.selectedSessionID || sessions.contains(where: { $0.id == id }) else { return }
        var value = settings.sessionContext
        value.selectedSessionID = id
        value.selectedSourceID = source.id
        settings.sessionContext = value
    }

    func focusDetails() {
        detailsFocusRequest &+= 1
    }

    func refresh() {
        guard configuration.isEnabled, let source = selectedSource else { return }
        if inFlight { pending = true; return }
        inFlight = true
        let ticket = generation
        let selection = configuration.selectedSessionID
        task = Task { [weak self, loadCatalog] in
            let catalog = await loadCatalog(source)
            guard let self, self.generation == ticket, !Task.isCancelled else { return }
            self.sessions = catalog.entries
            self.catalogLimited = catalog.wasLimited
            let target = selection ?? catalog.entries.first?.id
            self.selectedSessionID = target
            guard let target, let url = catalog.transcriptURLs[target] else {
                self.observedURL = nil
                self.parser.reset()
                self.read = self.makeRead(source)
                self.hasIncompleteRecord = false
                self.historyLimited = false
                self.predictionHistoryLimited = false
                self.caughtUp = false
                self.transcript = SessionTranscriptState()
                self.lastCheckedAt = nil
                self.availability = selection == nil ? .noSessions : .unavailable
                self.installMonitor(source: source, transcriptURL: nil)
                self.finish(ticket: ticket)
                return
            }
            if url != self.observedURL {
                self.observedURL = url
                self.parser.reset()
                self.transcript = self.parser.state
                self.historyLimited = false
                self.predictionHistoryLimited = false
                self.hasIncompleteRecord = false
                self.caughtUp = false
                self.lastCheckedAt = nil
                self.read = self.makeRead(source)
                self.installMonitor(source: source, transcriptURL: url)
            }
            let read = self.read
            let result = await read(url)
            guard self.generation == ticket, !Task.isCancelled else { return }
            if result.didReset {
                self.parser.reset()
                self.lastCheckedAt = nil
                self.caughtUp = false
                self.predictionHistoryLimited = result.historyTruncated
            }
            let newHistoryGap = result.didDropRecord || (result.historyTruncated && !self.historyLimited)
            if newHistoryGap { self.predictionHistoryLimited = true }
            self.historyLimited = result.historyTruncated
            self.hasIncompleteRecord = result.hasIncompleteRecord
            if result.isAvailable {
                let previousRequest = self.parser.state.lastRequest
                // One pass is at most one record limit, so an oversized
                // record always starts in a prior pass and precedes all lines.
                if result.didDropRecord { self.parser.lostRecord() }
                for line in result.lines { self.parser.consume(line: line) }
                if self.caughtUp, !newHistoryGap, self.parser.state.lastRequest != previousRequest,
                   self.parser.state.invalidationReason == nil, !result.hasIncompleteRecord {
                    self.predictionHistoryLimited = false
                }
                self.transcript = self.parser.state
                if result.hasMore {
                    self.availability = .loading
                    self.lastCheckedAt = nil
                    self.scheduleContinuation(ticket: ticket)
                } else {
                    self.caughtUp = true
                    self.lastCheckedAt = self.clock()
                    self.availability = .ready
                }
            } else {
                self.transcript = SessionTranscriptState()
                self.lastCheckedAt = nil
                self.availability = .unavailable
            }
            self.finish(ticket: ticket)
        }
    }

    func stop() {
        generation &+= 1
        task?.cancel(); task = nil
        continuation?.cancel(); continuation = nil
        monitor?.cancel(); monitor = nil
        timer?.invalidate(); timer = nil
        inFlight = false
        pending = false
        // Drop the actor and its bounded raw partial-line buffer at opt-out/teardown.
        read = { _ in .init(lines: [], didReset: false, hasMore: false, isAvailable: false, historyTruncated: false) }
    }

    private func configure(_ value: SessionContextConfiguration) {
        stop()
        configuration = value
        sessions = []
        selectedSessionID = nil
        transcript = SessionTranscriptState()
        selectedSource = nil
        lastCheckedAt = nil
        historyLimited = false
        catalogLimited = false
        hasIncompleteRecord = false
        predictionHistoryLimited = false
        caughtUp = false
        observedURL = nil
        parser.reset()
        guard value.isEnabled else { availability = .disabled; return }
        selectedSource = Self.activeSource(in: value)
        guard let source = selectedSource else { availability = .noSource; return }
        if source.kind == .codex {
            let allowed = SessionSourceDiscovery.codexSources(accounts: settings.codexExtraAccounts)
            guard allowed.contains(where: { $0.id == source.id && $0.rootPath == source.rootPath }) else {
                selectedSource = nil
                availability = .noSource
                return
            }
            parser = CodexSessionParser()
        } else {
            parser = AntigravitySessionParser()
        }
        read = makeRead(source)
        availability = .loading
        installMonitor(source: source, transcriptURL: nil)
        if let pollInterval {
            timer = Timer.scheduledTimer(withTimeInterval: max(1, pollInterval), repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        refresh()
    }

    private func updateConfiguration(_ value: SessionContextConfiguration) {
        let source = Self.activeSource(in: value)
        if configuration.isEnabled != value.isEnabled || selectedSource?.id != source?.id ||
            selectedSource?.rootPath != source?.rootPath || selectedSource?.kind != source?.kind ||
            configuration.selectedSessionID != value.selectedSessionID {
            configure(value)
        } else {
            configuration = value
            selectedSource = source
        }
    }

    private static func activeSource(in value: SessionContextConfiguration) -> SessionContextSource? {
        guard value.isEnabled else { return nil }
        let enabled = value.sources.filter(\.isEnabled)
        if let id = value.selectedSourceID { return enabled.first { $0.id == id } }
        return enabled.first
    }

    private func installMonitor(source: SessionContextSource, transcriptURL: URL?) {
        monitor?.cancel()
        let ticket = generation
        let urls = [source.sessionsURL] + (transcriptURL.map { [$0, $0.deletingLastPathComponent()] } ?? [])
        monitor = SessionSourceMonitor(urls: urls) { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == ticket else { return }
                self.refresh()
            }
        }
    }

    private func scheduleContinuation(ticket: UInt64) {
        continuation?.cancel()
        continuation = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.generation == ticket else { return }
            self.refresh()
        }
    }

    private func finish(ticket: UInt64) {
        guard generation == ticket else { return }
        inFlight = false
        if pending { pending = false; refresh() }
    }
}
