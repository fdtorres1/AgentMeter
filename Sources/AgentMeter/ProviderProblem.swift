import Foundation

/// Classify provider failures before they reach UI, diagnostics, or snapshots.
/// Messages here are app-owned and never include a response body or request URL.
enum ProviderProblem: Equatable {
    case setup(String)
    case claudeAPIKeyRejected
    case claudeAPIReportingDenied
    case zaiCodingPlanRequired
    case claudeAPIRateLimited
    case temporary

    init(_ error: Error) {
        switch error {
        case let error as ProviderKeyError:
            self = .setup(error.localizedDescription)
        case ClaudeAPIError.unauthorized:
            self = .claudeAPIKeyRejected
        case ClaudeAPIError.forbidden:
            self = .claudeAPIReportingDenied
        case ClaudeAPIError.rateLimited:
            self = .claudeAPIRateLimited
        case ZaiError.noCodingPlan:
            self = .zaiCodingPlanRequired
        case CodexAppServerError.notSignedIn:
            self = .setup(L("Sign in to this account in the Codex CLI."))
        case ZaiError.invalidKey, OpenRouterError.invalidKey, DeepSeekError.invalidKey,
             MoonshotError.invalidKey, VeniceError.invalidKey,
             CodexAppServerError.codexNotFound, CursorFetchError.tokenNotFound,
             CursorFetchError.invalidToken, CursorFetchError.notAuthenticated,
             GeminiError.notSignedIn, AntigravityCLIError.notSignedIn,
             AntigravityCLIError.cliNotFound, AntigravityCLIError.cliOutdated,
             CodexReadError.noSessions, CodexReadError.noRateLimitsFound:
            self = .setup(error.localizedDescription)
        case let error as ClaudeError:
            self = .setup(error.localizedDescription)
        default:
            self = .temporary
        }
    }

    var message: String {
        switch self {
        case .setup(let message): return message
        case .claudeAPIKeyRejected:
            return L("Claude API rejected the reporting key. Review the key in Settings.")
        case .claudeAPIReportingDenied:
            return L("Claude API reporting requires an eligible Claude Console organization and key with reporting access.")
        case .zaiCodingPlanRequired:
            return L("Z.ai usage requires an active GLM Coding Plan on this account.")
        case .claudeAPIRateLimited:
            return L("Claude API reporting is temporarily rate limited. Try again shortly.")
        case .temporary:
            return L("Usage is temporarily unavailable. Try again shortly.")
        }
    }

    var retainsPreviousUsage: Bool {
        switch self {
        case .claudeAPIRateLimited, .temporary: return true
        case .setup, .claudeAPIKeyRejected, .claudeAPIReportingDenied, .zaiCodingPlanRequired: return false
        }
    }
}
