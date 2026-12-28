import AppKit
import SwiftUI

struct CLIHelperSetupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var statuses: [CLIToolInstaller.Status] = []
    @State private var outcomes: [CLIToolInstaller.Helper: CLIToolInstaller.Outcome] = [:]
    @State private var checking = true
    @State private var installTask: Task<CLIToolInstaller.Report, Never>?

    private let installer = CLIToolInstaller.runningApp

    var body: some View {
        CLIHelperSetupView(
            statuses: statuses, outcomes: outcomes, checking: checking, installing: installTask != nil,
            check: { Task { await check(announce: true) } }, install: install, stop: { installTask?.cancel() },
            done: { dismiss() }
        )
        .interactiveDismissDisabled(installTask != nil)
        .task { await check(announce: false) }
    }

    private func check(announce: Bool) async {
        checking = true
        let installer = installer
        statuses = await Task.detached(priority: .userInitiated) { installer.check() }.value
        outcomes = [:]
        checking = false
        if announce { AccessibilityNotification.Announcement(L("Command-line tool status checked.")).post() }
    }

    private func install() {
        guard installTask == nil, !checking else { return }
        let installer = installer
        let task = Task.detached(priority: .userInitiated) {
            installer.install { _ in Task.isCancelled }
        }
        installTask = task
        Task {
            let report = await task.value
            statuses = report.statuses
            outcomes = report.outcomes
            installTask = nil
            let messages = report.statuses.compactMap { status in
                report.outcomes[status.helper].map {
                    String(format: L("%@: %@"), status.helper.rawValue, CLIHelperSetupView.message(for: $0, localize: L))
                }
            }
            AccessibilityNotification.Announcement(messages.joined(separator: " ")).post()
        }
    }
}

struct CLIHelperSetupView: View {
    let statuses: [CLIToolInstaller.Status]
    let outcomes: [CLIToolInstaller.Helper: CLIToolInstaller.Outcome]
    let checking: Bool
    let installing: Bool
    var localize: (String.LocalizationValue) -> String = L
    let check: () -> Void
    let install: () -> Void
    let stop: () -> Void
    let done: () -> Void

    private var canInstall: Bool {
        statuses.contains { $0.bundledPath != nil && $0.installation == nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(localize("Command-Line Tools")).font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(localize("Installs missing links in ~/.local/bin. Check command lookup in your own terminal."))
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(statuses, content: helperRow)
                    if !statuses.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(localize("Check which commands your shell finds in Terminal."))
                            Text(verbatim: "command -v agentmeter agentmeter-coordinator")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 3)
            }
            .defaultScrollAnchor(.top)

            Divider()
            HStack {
                Button(localize("Check Again"), action: check).disabled(checking || installing)
                if checking || installing {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(checking ? localize("Checking command-line tools…") : localize("Installing command-line tools…"))
                }
                Spacer()
                if installing {
                    Button(localize("Stop"), action: stop)
                } else {
                    Button(localize("Install or Repair Tools"), action: install)
                        .buttonStyle(.borderedProminent)
                        .disabled(checking || !canInstall)
                }
                Button(localize("Done"), action: done)
                    .keyboardShortcut(.cancelAction)
                    .disabled(installing)
            }
        }
        .padding(20)
        .frame(width: 510, height: 510)
    }

    private func helperRow(_ status: CLIToolInstaller.Status) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    if let installation = status.installation {
                        let label = installation.target == nil
                            ? localize("Bundled command found at %@")
                            : localize("Linked to this app at %@")
                        Text(String(format: label, installation.path))
                    } else {
                        Text(localize("No link to this app found."))
                    }

                    if status.bundledPath == nil {
                        Text(localize("Bundled tool unavailable. Open a complete copy of AgentMeter.app."))
                    } else if status.installation != nil, status.inheritedCommand == nil {
                        Text(localize("The link is outside the app’s PATH."))
                    }

                    ForEach(status.entries.filter { $0.kind != .current }) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            let selectedByPATH = entry.path == status.inheritedCommand?.path
                            Text(String(format: entryLabel(entry.kind, selectedByPATH: selectedByPATH), entry.path))
                            if let target = entry.target {
                                Text(String(format: localize("Link points to %@"), target))
                            }
                        }
                    }

                    if let outcome = outcomes[status.helper], outcome != .bundleUnavailable, outcome != .alreadyInstalled {
                        Text(Self.message(for: outcome, localize: localize))
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .accessibilityElement(children: .combine)

                if let command = status.directCommand {
                    Button(localize("Copy Bundled Command")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                        AccessibilityNotification.Announcement(L("Bundled command copied.")).post()
                    }
                    .accessibilityLabel(String(format: localize("Copy bundled command for %@"), status.helper.rawValue))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(verbatim: status.helper.rawValue)
                .font(.headline.monospaced())
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func entryLabel(_ kind: CLIToolInstaller.Entry.Kind, selectedByPATH: Bool) -> String {
        switch kind {
        case .current: localize("Linked to this app at %@")
        case .stale(repairable: true): localize("Broken AgentMeter link at %@")
        case .stale(repairable: false): localize("Broken AgentMeter link at %@. Repair it through its original installation.")
        case .conflict where selectedByPATH: localize("The app’s PATH finds a different command at %@")
        case .conflict: localize("Another file or link occupies %@")
        case .inaccessible: localize("Could not check %@")
        }
    }

    static func message(for outcome: CLIToolInstaller.Outcome, localize: (String.LocalizationValue) -> String) -> String {
        switch outcome {
        case .alreadyInstalled: localize("Existing command verified.")
        case .installed: localize("Link installed.")
        case .repaired: localize("Link repaired.")
        case .bundleUnavailable: localize("Install unavailable. Open a complete copy of AgentMeter.app.")
        case .blocked: localize("Install blocked. Review the entry in ~/.local/bin or copy the bundled command.")
        case .failed: localize("Could not verify installation. Check that ~/.local/bin is writable and try again.")
        case .cancelled: localize("Stopped before updating this tool.")
        }
    }
}
