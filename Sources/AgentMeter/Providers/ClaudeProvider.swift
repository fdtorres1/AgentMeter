import Foundation
import Security

/// Claude Code usage from Anthropic's OAuth usage endpoint, authenticated with
/// the token that the Claude CLI stores locally (credentials file or Keychain).
///
/// The token is read fresh on each fetch, refreshed in memory when expired, and
/// never written back to disk by this app.
struct ClaudeProvider: UsageProvider {
    let id = "claude"
    let displayName = "Claude"
    let shortCode = "Cl"

    var credentialsPath: String
    var keychainService: String
    private let fileReader: @Sendable (String) -> Data?
    private let fileExists: @Sendable (String) -> Bool
    private let keychainExists: @Sendable (String) -> Bool
    private let keychainReader: @Sendable (String) -> Data?
    private let clock: @Sendable () -> Date
    private let transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    static let oauthClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let betaHeader = "oauth-2025-04-20"
    static let userAgent = "claude-code/2.1.0"

    init(
        credentialsPath: String = NSHomeDirectory() + "/.claude/.credentials.json",
        keychainService: String = "Claude Code-credentials",
        fileReader: @escaping @Sendable (String) -> Data? = { FileManager.default.contents(atPath: $0) },
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        keychainExists: @escaping @Sendable (String) -> Bool = { ClaudeProvider.keychainItemExists(service: $0) },
        keychainReader: @escaping @Sendable (String) -> Data? = { ClaudeProvider.keychainSecret(service: $0) },
        clock: @escaping @Sendable () -> Date = { Date() },
        transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
            try await HTTP.session.data(for: request)
        }
    ) {
        self.credentialsPath = credentialsPath
        self.keychainService = keychainService
        self.fileReader = fileReader
        self.fileExists = fileExists
        self.keychainExists = keychainExists
        self.keychainReader = keychainReader
        self.clock = clock
        self.transport = transport
    }

    var isDetected: Bool {
        fileExists(credentialsPath) || keychainExists(keychainService)
    }

    var dashboardURL: URL? {
        URL(string: "https://claude.ai/settings/usage")
    }

    func fetch() async throws -> ProviderUsage {
        let now = clock()
        let selection = try selectPrimaryAndLoadedFallback(at: now)
        var attemptedRefreshTokens = Set<String>()
        var attemptedAccessTokens = Set<String>()

        do {
            return try await fetch(
                using: selection.primary, now: now,
                attemptedRefreshTokens: &attemptedRefreshTokens,
                attemptedAccessTokens: &attemptedAccessTokens
            )
        } catch let primaryError as ClaudeError where primaryError.allowsCredentialFallback {
            let fallback = selection.fallback ?? (selection.keychainLoaded ? nil : loadKeychainCredentials().map {
                SourcedCredentials(source: .keychain, credentials: $0)
            })
            guard let fallback, fallback.credentials.canAuthenticate(at: now) else { throw primaryError }

            if fallback.credentials.isExpired(at: now) {
                guard let refreshToken = fallback.credentials.refreshToken,
                      !attemptedRefreshTokens.contains(refreshToken) else { throw primaryError }
            } else {
                guard !attemptedAccessTokens.contains(fallback.credentials.accessToken) else { throw primaryError }
            }

            DebugLog.write("claude: \(selection.primary.source.rawValue) auth failed; falling back to \(fallback.source.rawValue)")
            return try await fetch(
                using: fallback, now: now,
                attemptedRefreshTokens: &attemptedRefreshTokens,
                attemptedAccessTokens: &attemptedAccessTokens
            )
        }
    }

    private func fetch(
        using sourced: SourcedCredentials,
        now: Date,
        attemptedRefreshTokens: inout Set<String>,
        attemptedAccessTokens: inout Set<String>
    ) async throws -> ProviderUsage {
        var creds = sourced.credentials
        if creds.isExpired(at: now) {
            guard let refreshToken = creds.refreshToken else { throw ClaudeError.notSignedIn }
            attemptedRefreshTokens.insert(refreshToken)
            creds = try await Self.refresh(
                refreshToken: refreshToken, plan: creds.subscriptionType, now: now, transport: transport
            )
        }
        attemptedAccessTokens.insert(creds.accessToken)
        let response = try await Self.fetchUsage(accessToken: creds.accessToken, transport: transport)
        return Self.usage(from: response, plan: creds.subscriptionType, now: now)
    }

    // MARK: - Credentials

    enum CredentialSource: String, Equatable, Sendable {
        case file, keychain
    }

    private struct SourcedCredentials: Equatable {
        let source: CredentialSource
        var credentials: Credentials
    }

    private struct CredentialSelection {
        let primary: SourcedCredentials
        let fallback: SourcedCredentials?
        let keychainLoaded: Bool
    }

    struct Credentials: Equatable, Sendable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var subscriptionType: String?

        func isExpired(at now: Date) -> Bool {
            guard let expiresAt else { return false }
            // Refresh a minute early to avoid racing the expiry.
            return expiresAt.timeIntervalSince(now) < 60
        }

        var isExpired: Bool { isExpired(at: Date()) }

        func canAuthenticate(at now: Date) -> Bool {
            !isExpired(at: now) || refreshToken != nil
        }
    }

    private struct CredentialsFile: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let refreshToken: String?
            let expiresAt: Double?
            let subscriptionType: String?
        }
        let claudeAiOauth: OAuth
    }

    func loadCredentials() throws -> Credentials {
        try selectPrimaryAndLoadedFallback(at: clock()).primary.credentials
    }

    private func loadFileCredentials() -> Credentials? {
        fileReader(credentialsPath).flatMap(Self.decodeCredentials)
    }

    private func loadKeychainCredentials() -> Credentials? {
        keychainReader(keychainService).flatMap(Self.decodeCredentials)
    }

    private func selectPrimaryAndLoadedFallback(at now: Date) throws -> CredentialSelection {
        let file = loadFileCredentials().map { SourcedCredentials(source: .file, credentials: $0) }
        if let file, !file.credentials.isExpired(at: now) {
            return CredentialSelection(primary: file, fallback: nil, keychainLoaded: false)
        }

        let keychain = loadKeychainCredentials().map { SourcedCredentials(source: .keychain, credentials: $0) }
        guard let file, let keychain else {
            guard let primary = file ?? keychain else { throw ClaudeError.notSignedIn }
            return CredentialSelection(primary: primary, fallback: nil, keychainLoaded: true)
        }

        let preferKeychain: Bool
        let fileCanRefresh = file.credentials.refreshToken != nil
        let keychainCanRefresh = keychain.credentials.refreshToken != nil
        if !keychain.credentials.isExpired(at: now) {
            preferKeychain = true
        } else if fileCanRefresh != keychainCanRefresh {
            preferKeychain = keychainCanRefresh
        } else if let keychainExpiry = keychain.credentials.expiresAt, let fileExpiry = file.credentials.expiresAt {
            preferKeychain = keychainExpiry > fileExpiry
        } else {
            preferKeychain = keychain.credentials.expiresAt != nil && file.credentials.expiresAt == nil
        }

        return CredentialSelection(
            primary: preferKeychain ? keychain : file,
            fallback: preferKeychain ? file : keychain,
            keychainLoaded: true
        )
    }

    static func decodeCredentials(_ data: Data) -> Credentials? {
        guard let file = try? JSONDecoder().decode(CredentialsFile.self, from: data),
              !file.claudeAiOauth.accessToken.isEmpty else {
            return nil
        }
        let refreshToken = file.claudeAiOauth.refreshToken.flatMap { $0.isEmpty ? nil : $0 }
        let expiresAt = file.claudeAiOauth.expiresAt.map {
            // Anthropic stores expiry in milliseconds since epoch.
            Date(timeIntervalSince1970: $0 / 1000)
        }
        return Credentials(
            accessToken: file.claudeAiOauth.accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            subscriptionType: file.claudeAiOauth.subscriptionType
        )
    }

    // MARK: - Networking

    static func refresh(
        refreshToken: String,
        plan: String?,
        now: Date = Date(),
        transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await HTTP.session.data(for: $0) }
    ) async throws -> Credentials {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken),
            URLQueryItem(name: "client_id", value: oauthClientID),
        ]
        request.httpBody = (components.percentEncodedQuery ?? "").data(using: .utf8)

        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw ClaudeError.badResponse }
        guard http.statusCode == 200 else {
            if http.statusCode == 429 { throw ClaudeError.rateLimited }
            throw ClaudeError.refreshFailed(http.statusCode)
        }

        struct TokenResponse: Decodable {
            let accessToken: String
            let refreshToken: String?
            let expiresIn: Double?
            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case refreshToken = "refresh_token"
                case expiresIn = "expires_in"
            }
        }
        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        return Credentials(
            accessToken: token.accessToken,
            refreshToken: token.refreshToken ?? refreshToken,
            expiresAt: token.expiresIn.map { now.addingTimeInterval($0) },
            subscriptionType: plan
        )
    }

    static func fetchUsage(
        accessToken: String,
        transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await HTTP.session.data(for: $0) }
    ) async throws -> UsageResponse {
        var request = URLRequest(url: usageURL)
        request.timeoutInterval = 20
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw ClaudeError.badResponse }
        if http.statusCode == 401 { throw ClaudeError.notSignedIn }
        if http.statusCode == 429 { throw ClaudeError.rateLimited }
        guard http.statusCode == 200 else { throw ClaudeError.httpStatus(http.statusCode) }
        return try JSONDecoder().decode(UsageResponse.self, from: data)
    }

    // MARK: - Response mapping

    /// Windows are keyed dynamically; we pull the ones we display.
    struct UsageResponse: Decodable {
        struct Window: Decodable {
            let utilization: Double?
            let resetsAt: String?
            enum CodingKeys: String, CodingKey {
                case utilization
                case resetsAt = "resets_at"
            }
        }
        let fiveHour: Window?
        let sevenDay: Window?
        let sevenDayOpus: Window?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
        }
    }

    static func usage(from response: UsageResponse, plan: String?, now: Date) -> ProviderUsage {
        func window(_ w: UsageResponse.Window?, _ label: String, duration: TimeInterval) -> UsageWindow? {
            guard let w, let utilization = w.utilization else { return nil }
            let resetsAt = w.resetsAt.flatMap {
                ISO8601DateFormatter.flexible.date(from: $0) ?? ISO8601DateFormatter.plain.date(from: $0)
            }
            return UsageWindow(
                label: label,
                usedPercent: max(0, min(100, utilization)),
                resetsAt: resetsAt,
                windowDuration: duration
            )
        }

        let windows = [
            window(response.fiveHour, L("5h limit"), duration: 5 * 3_600),
            window(response.sevenDay, L("Weekly limit"), duration: 7 * 86_400),
            window(response.sevenDayOpus, L("Weekly (Opus)"), duration: 7 * 86_400),
        ].compactMap { $0 }

        return ProviderUsage(planName: plan?.capitalized, windows: windows, asOf: now)
    }

    // MARK: - Keychain

    static func keychainItemExists(service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func keychainSecret(service: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
}

enum ClaudeError: LocalizedError, Equatable {
    case notSignedIn
    case rateLimited
    case refreshFailed(Int)
    case badResponse
    case httpStatus(Int)

    var allowsCredentialFallback: Bool {
        switch self {
        case .notSignedIn, .refreshFailed(400), .refreshFailed(401):
            return true
        case .rateLimited, .refreshFailed, .badResponse, .httpStatus:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return L("Not signed in to Claude Code")
        case .rateLimited: return L("Anthropic rate-limited the usage request")
        case .refreshFailed(let code): return L("Claude token refresh failed (HTTP \(code))")
        case .badResponse: return L("Unexpected response from Anthropic")
        case .httpStatus(let code): return L("Anthropic returned HTTP \(code))")
        }
    }
}
