import AppKit
import Combine
import SwiftUI

/// Recalculate the open menu and details at countdown and freshness boundaries.
struct NextQuotaClock<Content: View>: View {
    let sources: [NextQuota.Source]
    @ViewBuilder let content: (NextQuota.Ranking, Date) -> Content
    @State private var clockRevision = 0

    var body: some View {
        TimelineView(.explicit(NextQuota.updateDates(sources, at: Date()))) { _ in
            // The scheduled date can be behind the actual clock after sleep.
            let now = Date()
            content(NextQuota.rank(sources, at: now), now)
        }
        .id(clockRevision)
        .onReceive(clockChanges) { _ in
            clockRevision += 1
        }
    }

    private var clockChanges: some Publisher<Notification, Never> {
        NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main)
    }
}

struct NextQuotaSummary: View {
    let sources: [NextQuota.Source]
    var showAll = false

    var body: some View {
        NextQuotaClock(sources: sources) { ranking, now in
            Group {
                if showAll || !ranking.choices.isEmpty {
                    section(ranking, now: now)
                }
            }
            .onChange(of: ranking.choices.first?.id) { _, _ in
                let message = ranking.choices.first.map { "\($0.name). \($0.spokenValue(at: now))" }
                    ?? L("No fresh usable quota with a known reset.")
                AccessibilityNotification.Announcement(message).post()
            }
        }
    }

    @ViewBuilder
    private func section(_ ranking: NextQuota.Ranking, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("What to use next"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            if ranking.choices.isEmpty {
                Text(L("No fresh usable quota with a known reset."))
                    .foregroundStyle(.secondary)
            }
            ForEach(ranking.choices.prefix(showAll ? ranking.choices.count : 2)) { choice in
                NextQuotaRow(
                    name: choice.name,
                    limit: choice.firstLimit(at: now),
                    overlap: choice.overlap(),
                    spokenValue: choice.spokenValue(at: now)
                )
            }
            if ranking.groupedCodexProfiles {
                Text(L("Codex profiles with the same recent sign-in are grouped."))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        Divider()
    }
}

struct NextQuotaRow: View {
    let name: String
    let limit: String
    let overlap: String?
    let spokenValue: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name).fontWeight(.semibold)
            Text(limit).foregroundStyle(.secondary)
            if let overlap {
                Text(overlap).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(spokenValue)
    }
}
