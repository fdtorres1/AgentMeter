import AgentMeterStatusKit
import SwiftUI

struct RoutingDashboard: View {
    static let windowID = "routing-preview"
    @ObservedObject var settings: SettingsStore
    @State private var session = RoutingSession()

    var body: some View {
        let revision = session.revision
        let enabled = settings.agentAccessEnabled
        let policy = settings.workloadPolicy
        let deadline = session.advice?.expires
        RoutingPanel(session: $session, enabled: enabled)
            .onChange(of: enabled) { session.invalidate() }
            .onChange(of: policy) { session.invalidate() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                session.invalidate()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                session.invalidate()
            }
            .onDisappear { session = RoutingSession() }
            .task(id: revision) {
                guard session.file != nil else { return }
                while !Task.isCancelled, revision == session.revision {
                    let result = await session.checked(enabled: enabled, policy: policy)
                    guard enabled == settings.agentAccessEnabled, policy == settings.workloadPolicy else { return }
                    session.accept(result, at: Date())
                    guard enabled, result.problem != .changed, result.problem != .preferences else { return }
                    try? await Task.sleep(for: .seconds(5))
                }
            }
            // A slow file read must never extend advice beyond its exclusive expiry.
            .task(id: deadline) {
                guard let deadline else { return }
                do {
                    try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                    session.expire(at: Date())
                } catch {}
            }
    }
}

struct RoutingPanel: View {
    @Binding var session: RoutingSession
    let enabled: Bool
    var copy = RoutingCopy()
    @Environment(\.openWindow) private var openWindow
    private var localize: (String.LocalizationValue) -> String { copy.localize }

    var body: some View {
        ScrollView {
            content
        }
        .frame(minWidth: 360, minHeight: 430)
        .onChange(of: session.problem) {
            if let problem = session.problem { AccessibilityNotification.Announcement(copy.problem(problem)).post() }
        }
        .onChange(of: session.advice) {
            if let advice = session.advice { AccessibilityNotification.Announcement(copy.summary(advice)).post() }
        }
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            if session.menu == nil {
                Label(localize("Who can take this task?"), systemImage: "arrow.triangle.branch")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(localize("Set up workers in T3 Routing Setup, then open the preferences file you saved."))
                setup.buttonStyle(.borderedProminent)
                choose
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack { choose; setup; Spacer(); recheck }
                    VStack(alignment: .leading, spacing: 8) { choose; HStack { setup; recheck } }
                }
            }
            if !enabled {
                problem(.disabled)
                SettingsLink { Text(localize("Open Settings…")) }
            }
            if let issue = session.problem, issue != .disabled {
                problem(issue)
            } else if enabled, session.file != nil, session.advice == nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(localize("Checking local files…"))
                }
            }
            if let menu = session.menu {
                Divider()
                if let advice = session.advice {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(copy.summary(advice)).font(.headline).accessibilityAddTraits(.isHeader)
                        Text(copy.capacity(advice))
                        Text(advice.policy.prioritizeExpiringQuota
                             ? localize("Earlier resets take priority. Routes can shift to fit more tasks.")
                             : localize("Saved order takes priority. Routes can shift to fit more tasks."))
                        if let expires = advice.expires {
                            Label(copy.expiry(expires), systemImage: "clock")
                        }
                    }.font(.callout)
                }
                Text(localize("Higher priority goes first. Ties favor tasks with fewer available quotas."))
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(Array(session.jobs.enumerated()), id: \.element.id) { index, job in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            controls(index, job, tasks: menu.tasks)
                            if let advice = session.advice, advice.rows.indices.contains(index) {
                                result(advice.rows[index], policy: advice.policy)
                            }
                        }
                        .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Menu {
                    ForEach(menu.tasks, id: \.self) { task in
                        Button(taskTitle(task, localize: localize)) {
                            session.edit(session.jobs + [RoutingJob(task: task)])
                        }
                    }
                } label: {
                    Label(localize("Add Task"), systemImage: "plus")
                }
                .fixedSize().disabled(session.jobs.count >= RoutingSession.maximumJobs)
            }
            Label(localize("Included quota only. This preview never starts work, reserves slots or authorizes spending."),
                  systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
    }

    private var choose: some View {
        Button(localize("Open Preferences…")) {
            if let file = T3PreferencesFile.choose() { session.choose(file) }
        }
        .keyboardShortcut("o", modifiers: .command)
    }

    private var setup: some View {
        Button(localize("Set Up T3 Routing…")) { openWindow(id: T3SetupView.windowID) }
    }

    private var recheck: some View {
        Button(localize("Recheck")) { session.invalidate() }
            .keyboardShortcut("r", modifiers: .command)
            .help(localize("Read local files again without contacting providers."))
            .disabled(!enabled)
    }

    private func problem(_ issue: RoutingSession.Problem) -> some View {
        Label(copy.problem(issue), systemImage: "exclamationmark.triangle")
            .fixedSize(horizontal: false, vertical: true)
    }

    private func controls(_ index: Int, _ job: RoutingJob, tasks: [String]) -> some View {
        let number = index + 1
        let picker = Picker(String(format: localize("Task %d"), number), selection: Binding(
            get: { job.task }, set: { update(job.id, task: $0) }
        )) {
            ForEach(tasks, id: \.self) { task in Text(taskTitle(task, localize: localize)).tag(task) }
        }
        .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
        let priority = Stepper(value: Binding(
            get: { job.priority }, set: { update(job.id, priority: $0) }
        ), in: -1_000_000...1_000_000) {
            Text(String(format: localize("Priority %d"), job.priority)).monospacedDigit()
        }
        .fixedSize()
        // The native macOS stepper can report zero even for a nonzero priority.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: localize("Priority for task %d"), number))
        .accessibilityValue(String(job.priority))
        .accessibilityAdjustableAction { direction in
            guard let current = session.jobs.first(where: { $0.id == job.id }) else { return }
            switch direction {
            case .increment: update(job.id, priority: current.priority + 1)
            case .decrement: update(job.id, priority: current.priority - 1)
            @unknown default: break
            }
        }
        let remove = Button {
            session.edit(session.jobs.filter { $0.id != job.id })
        } label: {
            Image(systemName: "minus.circle")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(String(format: localize("Remove task %d"), number))
        .disabled(session.jobs.count == 1)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { picker; priority; remove }
            VStack(alignment: .leading) { picker; HStack { priority; Spacer(); remove } }
        }
    }

    private func update(_ id: UUID, task: String? = nil, priority: Int? = nil) {
        var jobs = session.jobs
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if let task { jobs[index].task = task }
        if let priority { jobs[index].priority = priority }
        session.edit(jobs)
    }

    @ViewBuilder
    private func result(_ row: RoutingAdvice.Row, policy: WorkloadPolicy) -> some View {
        if let selected = row.suggested {
            route(selected, title: localize("Suggested"), policy: policy)
        } else if let first = row.blocked.first {
            route(first, title: localize("Deferred"), policy: policy)
        }
        let blocked = row.blocked.dropFirst(row.suggested == nil ? 1 : 0)
        let count = row.alternatives.count + blocked.count
        if count > 0 {
            DisclosureGroup(String(format: localize("Other routes (%d)"), count)) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(row.alternatives) {
                        route($0, title: localize("Alternative"), policy: policy, alternative: true)
                    }
                    ForEach(blocked) { route($0, title: localize("Unavailable"), policy: policy) }
                }.padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func route(_ option: RoutingAdvice.Option, title: String, policy: WorkloadPolicy,
                       alternative: Bool = false) -> some View {
        let worker = "\(option.worker.instance) · \(option.worker.model)"
        let details = copy.details(option, policy: policy, alternative: alternative)
        return VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: option.blocker == nil ? "checkmark.circle" : "pause.circle")
                .font(.callout.weight(.semibold))
            Text(worker).fontWeight(.medium)
            Text(details).font(.callout).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) · \(worker)")
        .accessibilityValue(details)
    }
}
