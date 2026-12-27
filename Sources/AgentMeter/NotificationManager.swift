import Foundation
import UserNotifications

/// Tracks which usage windows have crossed a notification threshold.
struct ThresholdTracker {
    private var lastSeenPercents: [String: Double] = [:]
    private var lastSeenResetsAt: [String: Date] = [:]
    private var lastNotifiedPercents: [String: Double]
    private let defaults: UserDefaults

    private static let stateKey = "thresholdTrackerState"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.lastNotifiedPercents = defaults.dictionary(forKey: Self.stateKey) as? [String: Double] ?? [:]
    }

    mutating func crossings(
        providerID: String,
        usage: ProviderUsage,
        threshold: Double
    ) -> [UsageWindow] {
        var result: [UsageWindow] = []

        for window in usage.windows {
            let key = "\(providerID)|\(window.label)"
            let reset = windowDidReset(
                key: key,
                newPercent: window.usedPercent,
                newResetsAt: window.resetsAt
            )
            // Any observation below the threshold re-arms, in addition to the
            // drop/reset heuristics. This covers windows that reset while the
            // app wasn't running, where the in-memory last-seen state is empty
            // but the fired-state persisted.
            if reset || window.usedPercent < threshold {
                lastNotifiedPercents.removeValue(forKey: key)
            }

            let wasBelow = lastNotifiedPercents[key].map { $0 < threshold } ?? true
            if window.usedPercent >= threshold, wasBelow {
                result.append(window)
                lastNotifiedPercents[key] = window.usedPercent
            }

            lastSeenPercents[key] = window.usedPercent
            if let resetsAt = window.resetsAt {
                lastSeenResetsAt[key] = resetsAt
            }
        }

        defaults.set(lastNotifiedPercents, forKey: Self.stateKey)
        return result
    }

    mutating func balanceCrossings(
        providerID: String,
        balance: BalanceInfo,
        threshold: Double
    ) -> Bool {
        guard balance.kind == .remaining else { return false }
        let key = "balance.\(providerID)"
        let remaining = balance.remaining

        if remaining >= threshold {
            lastNotifiedPercents.removeValue(forKey: key)
        }

        let wasAbove = lastNotifiedPercents[key].map { $0 >= threshold } ?? true
        if remaining < threshold, wasAbove {
            lastNotifiedPercents[key] = remaining
            defaults.set(lastNotifiedPercents, forKey: Self.stateKey)
            return true
        }

        defaults.set(lastNotifiedPercents, forKey: Self.stateKey)
        return false
    }

    private func windowDidReset(
        key: String,
        newPercent: Double,
        newResetsAt: Date?
    ) -> Bool {
        if let lastSeen = lastSeenPercents[key], lastSeen - newPercent > 10 {
            return true
        }
        if let lastResets = lastSeenResetsAt[key],
           let newResets = newResetsAt,
           newResets > lastResets {
            return true
        }
        return false
    }
}

/// Tracks which renewal dates have already triggered a reminder notification.
struct RenewalTracker {
    private var lastRenewalNotified: [String: Date] = [:]
    private let defaults: UserDefaults

    private static let stateKey = "renewalTrackerState"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.dictionary(forKey: Self.stateKey) as? [String: Double] {
            lastRenewalNotified = raw.mapValues { Date(timeIntervalSince1970: $0) }
        }
    }

    mutating func pendingNotification(
        providerID: String,
        renewal: SubscriptionRenewal,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Date? {
        let nextRenewalDate = renewal.nextRenewal(after: now, calendar: calendar)
        guard let reminderDate = renewal.reminderDate(for: nextRenewalDate, calendar: calendar) else {
            return nil
        }
        guard now >= reminderDate else { return nil }

        if let notifiedFor = lastRenewalNotified[providerID],
           calendar.isDate(notifiedFor, inSameDayAs: nextRenewalDate) {
            return nil
        }

        lastRenewalNotified[providerID] = nextRenewalDate
        let raw = lastRenewalNotified.mapValues { $0.timeIntervalSince1970 }
        defaults.set(raw, forKey: Self.stateKey)
        return nextRenewalDate
    }
}

@MainActor
final class NotificationManager {
    private var tracker = ThresholdTracker()
    private var renewalTracker = RenewalTracker()
    private let status: () async -> UNAuthorizationStatus
    private let requestPermission: () async -> Bool
    private let sendReset: (UNNotificationRequest) -> Void
    private var requestingPermission = false

    init(
        status: @escaping () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        },
        requestPermission: @escaping () async -> Bool = {
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
        },
        sendReset: @escaping (UNNotificationRequest) -> Void = { UNUserNotificationCenter.current().add($0) }
    ) {
        self.status = status
        self.requestPermission = requestPermission
        self.sendReset = sendReset
    }

    /// Only a deliberate change to the master switch can trigger a prompt.
    func canDeliver(requestIfNeeded: Bool = false) async -> Bool {
        switch await status() {
        case .authorized, .provisional: return true
        case .notDetermined where requestIfNeeded && !requestingPermission:
            requestingPermission = true
            defer { requestingPermission = false }
            return await requestPermission()
        default: return false
        }
    }

    func notifyIfNeeded(
        provider: any UsageProvider,
        usage: ProviderUsage,
        settings: SettingsStore,
        previousCodexIdentity: CodexAccountIdentity? = nil,
        isCurrent: () -> Bool
    ) async {
        // A profile can switch logins without changing its provider ID. Do not
        // carry exhaustion from the previous login into the new account.
        if provider is CodexProvider, settings.quotaRecoveryEnabled,
           usage.codexAccountIdentity == nil || (previousCodexIdentity != nil &&
               previousCodexIdentity?.comparisonEmail != usage.codexAccountIdentity?.comparisonEmail) {
            settings.resetAlerts.clearPendingRecovery(for: provider.id)
        }
        guard settings.notificationsEnabled, await canDeliver(),
              settings.notificationsEnabled, isCurrent() else { return }

        if settings.thresholdAlertsEnabled {
            let crossings = tracker.crossings(
                providerID: provider.id,
                usage: usage,
                threshold: settings.notificationThreshold
            )
            for window in crossings {
                postNotification(provider: provider, window: window)
            }

            if let balance = usage.balance,
               tracker.balanceCrossings(
                   providerID: provider.id,
                   balance: balance,
                   threshold: settings.balanceNotificationThreshold
               ) {
                postBalanceNotification(provider: provider, balance: balance)
            }
        }

        if let renewal = settings.renewal(for: provider.id),
           let renewalDate = renewalTracker.pendingNotification(
               providerID: provider.id,
               renewal: renewal
           ) {
            postRenewalNotification(
                provider: provider,
                renewal: renewal,
                renewalDate: renewalDate
            )
        }

        guard settings.approachingResetEnabled || settings.quotaRecoveryEnabled else { return }
        let now = Date()
        // A recent session log can still supply the meter after sign-out.
        if provider is CodexProvider, CodexAccountIdentity.current(in: .ready(usage), at: now) == nil {
            return
        }
        for reading in ResetGuidance.readings(providerID: provider.id, usage: usage, now: now) {
            guard let event = settings.resetAlerts.event(
                for: reading, now: now, approaching: settings.approachingResetEnabled,
                recovery: settings.quotaRecoveryEnabled
            ) else { continue }
            let content = UNMutableNotificationContent()
            content.title = event.title(for: reading)
            content.body = reading.summary(now: now)
            content.sound = .default
            sendReset(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func postNotification(provider: any UsageProvider, window: UsageWindow) {
        let content = UNMutableNotificationContent()
        content.title = L("\(provider.displayName) usage alert")
        var body = L("\(window.label) at \(String(Int(window.usedPercent.rounded())))%")
        if let remaining = window.remainingDescription {
            body += " — \(remaining)"
        }
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "\(provider.id)-\(window.label)-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func postBalanceNotification(provider: any UsageProvider, balance: BalanceInfo) {
        let content = UNMutableNotificationContent()
        content.title = L("\(provider.displayName) balance alert")
        content.body = L("\(balance.currencySymbol)\(BalanceInfo.format(balance.remaining)) remaining")
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "\(provider.id)-balance-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func postRenewalNotification(
        provider: any UsageProvider,
        renewal: SubscriptionRenewal,
        renewalDate: Date
    ) {
        let content = UNMutableNotificationContent()
        content.title = L("Subscription renews soon")
        let formattedDate = renewalDate.formatted(date: .abbreviated, time: .omitted)
        content.body = String(
            format: L("%@ renews %@ via %@."),
            provider.displayName,
            formattedDate,
            renewal.platform.displayName
        )
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "\(provider.id)-renewal-\(renewalDate.timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
