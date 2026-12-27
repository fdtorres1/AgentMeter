import SwiftUI

enum RefreshStatus: Equatable {
    case empty
    case checking
    case checked(Date)
    case targeted(Date)
    case partial(Date)
    case failed(Date)

    var message: String {
        switch self {
        case .empty: return L("No providers to check")
        case .checking: return L("Checking usage…")
        case .checked(let date): return L("Last checked \(Self.time(date))")
        case .targeted(let date): return L("Provider checked \(Self.time(date))")
        case .partial(let date): return L("Some checks failed · \(Self.time(date))")
        case .failed(let date): return L("All checks failed · \(Self.time(date))")
        }
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }
}

struct RefreshStatusView: View {
    let status: RefreshStatus

    var body: some View {
        HStack(spacing: 5) {
            if status == .checking {
                ProgressView().controlSize(.mini)
            }
            Text(status.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(L("Refresh status"))
        .accessibilityValue(status.message)
        .onChange(of: status) { _, value in
            AccessibilityNotification.Announcement(value.message).post()
        }
    }
}
