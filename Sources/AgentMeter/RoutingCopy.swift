import AgentMeterStatusKit
import Foundation

struct RoutingCopy {
    var localize: (String.LocalizationValue) -> String = L
    var locale: Locale = .current

    func problem(_ issue: RoutingSession.Problem) -> String {
        switch issue {
        case .disabled:
            localize("To preview usage, enable agent & CLI access in Settings → General. You can set up routes with access off.")
        case .preferences:
            localize("Can’t open valid routing preferences. Choose the JSON file saved by T3 Routing Setup.")
        case .changed:
            localize("Preferences changed. Check the new routes and open the file again to start a new queue.")
        case .missingSnapshot:
            localize("No saved usage yet. Check agent access in Settings → General and wait for the next update.")
        case .invalidSnapshot:
            localize("Can’t read saved usage. Check Usage Details and try again after the next update.")
        case .policyChanged:
            localize("Planning settings changed. Waiting for a matching usage update.")
        case .reservations:
            localize("Can’t read reservations safely. Check the coordinator’s local files. Retrying automatically.")
        case .heldEvidence:
            localize("A reserved slot needs fresh usage or a verified profile. Check active jobs and wait for updated readings.")
        case .expired:
            localize("Preview expired. Checking current readings and reservations…")
        }
    }

    func summary(_ advice: RoutingAdvice) -> String {
        let count = advice.rows.filter { $0.suggested != nil }.count
        return String(format: localize("Suggested %@ of %@ · Deferred %@"), String(count),
                      String(advice.rows.count), String(advice.rows.count - count))
    }

    func capacity(_ advice: RoutingAdvice) -> String {
        var parts = [String(format: localize("Reserved slots %@"), String(advice.reserved)),
                     String(format: localize("Per quota %@"), String(advice.policy.maxConcurrentPerPool))]
        if let total = advice.policy.maxConcurrentTotal {
            parts.append(String(format: localize("Total limit %@"), String(total)))
        }
        if advice.committedUSD > 0 {
            let amount = advice.committedUSD.formatted(.number.locale(locale).precision(.fractionLength(2)))
            parts.append(String(format: localize("Reserved cost up to %@ USD"), amount))
        }
        return parts.joined(separator: " · ")
    }

    func expiry(_ date: Date) -> String {
        String(format: localize("Recheck by %@"), time(date))
    }

    private func time(_ date: Date) -> String {
        date.formatted(.dateTime.locale(locale).month(.abbreviated).day().hour().minute().second())
    }

    private func percent(_ number: Double) -> String {
        (number / 100).formatted(.percent.locale(locale).precision(.fractionLength(0...2)))
    }

    func details(_ option: RoutingAdvice.Option, policy: WorkloadPolicy, alternative: Bool = false) -> String {
        if option.worker.wallet {
            return localize("Wallet routes need separate spending approval, a budget, a cost limit and fresh account funds. Choose an included worker here.")
        }
        var lines: [String] = []
        if let blocker = option.blocker {
            lines.append(reason(blocker, policy: policy))
            if let retry = option.retry?.recheckAfter {
                lines.append(String(format: localize("Check fresh usage after %@."), time(retry)))
            }
        } else {
            let floor = percent(policy.minimumRemainingPercent)
            let explanation = alternative
                ? localize("This worker can replace the suggested worker for this task. Every window has more than %@ left.")
                : localize("A slot is available and every window has more than %@ left.")
            lines.append(String(format: explanation, floor))
        }
        if let window = option.limiting {
            let label: String
            switch window.window {
            case "5h": label = localize("5-hour limit")
            case "weekly": label = localize("Weekly limit")
            default: label = localize("30-day limit")
            }
            lines.append(String(format: localize("%@ · %@ left · Resets %@"), label,
                                percent(window.remainingPercent), time(window.resetsAt)))
        }
        if option.shared { lines.append(localize("Profiles share this quota.")) }
        if option.held > 0 {
            lines.append(String(format: localize("Reserved on this quota %@ of %@"), String(option.held), String(option.limit)))
        }
        return lines.joined(separator: "\n")
    }

    private func reason(_ code: String, policy: WorkloadPolicy) -> String {
        switch code {
        case "pool_slots_full":
            return localize("This quota’s slots are full. Wait for a slot or remove a competing task.")
        case "total_slots_full":
            return localize("The total worker limit is reached. Wait for any slot or remove a competing task.")
        case "exhausted", "quota_exhausted", "below_reserve":
            if policy.minimumRemainingPercent == 100 {
                return localize("A 100% reserve blocks every task. Review Planning preferences.")
            }
            if code != "below_reserve" { return localize("Quota exhausted. A reset alone doesn’t confirm recovery.") }
            return String(format: localize("Every window must have more than %@ left. Wait for fresh usage."),
                          percent(policy.minimumRemainingPercent))
        case "stale_observation", "expired_reset", "reset_passed", "window_expired":
            return localize("Usage expired. Wait for a new reading in Usage Details.")
        case "unverified_identity", "unknown_identity", "expired_identity", "ambiguous_identity", "identity_unverified":
            return localize("The profile needs a current sign-in check. Check Usage Details and wait for updated usage.")
        case "unknown_pool", "ambiguous_pool", "unsupported_pool", "duplicate_provider":
            return localize("Can’t match this quota. Check the provider in Usage Details and verify the route in setup.")
        case "incomplete_windows", "missing_reset", "invalid_window", "invalid_windows":
            return localize("Quota windows or reset times are incomplete. Wait for a complete reading.")
        case "unsupported_usage", "unsupported_provider", "excludes_opus":
            return localize("This route isn’t supported. Verify another worker in setup.")
        default:
            return localize("No reliable usage for this route. Check Usage Details and verify the worker in setup.")
        }
    }
}
