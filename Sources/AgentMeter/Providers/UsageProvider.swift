import Foundation

/// How a provider authenticates, which determines its Settings UI.
enum ProviderAuthKind: Equatable {
    /// Reads usage recorded independently by the provider's own app.
    case localUsage
    /// Reads credentials another app already stores locally (original model).
    case localCredentials
    /// User pastes an API key, stored in the app's own Keychain items.
    /// `keyURL` is where the user can create one.
    case apiKey(keyURL: String)
    /// Browser OAuth flow that provisions a key (e.g. OpenRouter PKCE).
    case oauth
}

/// A usage source shown in the menu bar (Codex, Cursor, Claude, Gemini, ...).
protocol UsageProvider: Sendable {
    /// Stable identifier used for settings persistence.
    var id: String { get }
    var displayName: String { get }
    /// Short code shown in the menu bar, e.g. "Cx".
    var shortCode: String { get }
    /// Whether this provider's local credentials/data appear to exist on this
    /// machine. Used by the "Auto" visibility mode. Must be cheap and must not
    /// trigger permission prompts (no network; own-app Keychain items only,
    /// which never prompt).
    var isDetected: Bool { get }
    var authKind: ProviderAuthKind { get }
    var credentialHelpText: String? { get }
    var apiKeyPlaceholder: String { get }
    func fetch() async throws -> ProviderUsage
    /// Explicit user refresh. Providers without a cache can use the default.
    func fetch(forceRefresh: Bool) async throws -> ProviderUsage
    /// Retry from a problem row, respecting the provider's cooldown and without
    /// starting an interactive sign-in or credential prompt.
    func retryUsage() async throws -> ProviderUsage
    var dashboardURL: URL? { get }
}

/// Only providers whose normal automatic fetch has a fixed quota cache lifetime.
/// A session log, a credits update and a successful cache hit cannot extend it.
protocol CachedQuotaProvider: UsageProvider {
    @MainActor func quotaRefreshDate(for usage: ProviderUsage) -> Date?
}

extension UsageProvider {
    func fetch(forceRefresh: Bool) async throws -> ProviderUsage { try await fetch() }
    func retryUsage() async throws -> ProviderUsage { try await fetch(forceRefresh: true) }

    var authKind: ProviderAuthKind { .localCredentials }

    /// Keychain account name for API-key providers.
    var keychainAccount: String { "apikey.\(id)" }

    /// Optional provider-specific guidance shown beside credential setup.
    var credentialHelpText: String? { nil }

    var apiKeyPlaceholder: String { L("API key") }

    var dashboardURL: URL? { nil }
}

enum ProviderKeyError: LocalizedError {
    case missingKey(String)

    var errorDescription: String? {
        switch self {
        case .missingKey(let name):
            return L("No \(name) API key set — add one in Settings")
        }
    }
}

/// Per-provider visibility preference.
enum ProviderMode: String, CaseIterable, Identifiable {
    /// Show when the provider is detected on this machine.
    case auto
    case on
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return L("Auto")
        case .on: return L("On")
        case .off: return L("Off")
        }
    }

    /// Explicit modes do not need to probe the provider's local files or Keychain.
    func isVisible(detected: @autoclosure () -> Bool) -> Bool {
        switch self {
        case .auto: return detected()
        case .on: return true
        case .off: return false
        }
    }
}
