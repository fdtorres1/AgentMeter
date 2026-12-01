import XCTest
@testable import AgentMeter

final class ClaudeProviderTests: XCTestCase {
    func testDecodeCredentialsMillisecondExpiry() throws {
        let json = """
        {"claudeAiOauth":{"accessToken":"at","refreshToken":"rt","expiresAt":1770073758676,"subscriptionType":"max"}}
        """
        let creds = try XCTUnwrap(ClaudeProvider.decodeCredentials(Data(json.utf8)))
        XCTAssertEqual(creds.accessToken, "at")
        XCTAssertEqual(creds.refreshToken, "rt")
        XCTAssertEqual(creds.subscriptionType, "max")
        // 1770073758676 ms == 2026-02-02, well in the past -> expired.
        XCTAssertTrue(creds.isExpired)
    }

    func testUsageMappingFromResponse() throws {
        let json = """
        {
          "five_hour": {"utilization": 12.5, "resets_at": "2026-07-01T20:24:41Z"},
          "seven_day": {"utilization": 5.0, "resets_at": "2026-07-08T00:00:00Z"},
          "seven_day_opus": {"utilization": 40.0, "resets_at": "2026-07-08T00:00:00Z"}
        }
        """
        let response = try JSONDecoder().decode(ClaudeProvider.UsageResponse.self, from: Data(json.utf8))
        let usage = ClaudeProvider.usage(from: response, plan: "max", now: Date())
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(usage.windows.map(\.label), ["5h limit", "Weekly limit", "Weekly (Opus)"])
        XCTAssertEqual(usage.windows.map(\.windowDuration), [18_000, 604_800, 604_800])
        XCTAssertEqual(usage.worstWindow?.label, "Weekly (Opus)")
        XCTAssertEqual(usage.worstWindow?.usedPercent, 40.0)
        XCTAssertNotNil(usage.windows[0].resetsAt)
    }

    func testUsageMappingSkipsMissingWindows() throws {
        let json = #"{"five_hour": {"utilization": 3.0, "resets_at": "2026-07-01T20:24:41Z"}}"#
        let response = try JSONDecoder().decode(ClaudeProvider.UsageResponse.self, from: Data(json.utf8))
        let usage = ClaudeProvider.usage(from: response, plan: nil, now: Date())
        XCTAssertEqual(usage.windows.count, 1)
    }

    // MARK: - decodeCredentials (issue #6)

    func testDecodeCredentialsAllowsMissingNullOrEmptyRefreshToken() throws {
        let missing = #"{"claudeAiOauth":{"accessToken":"at","expiresAt":1770073758676}}"#
        let null = #"{"claudeAiOauth":{"accessToken":"at","refreshToken":null,"expiresAt":1770073758676}}"#
        let empty = #"{"claudeAiOauth":{"accessToken":"at","refreshToken":"","expiresAt":1770073758676}}"#
        for json in [missing, null, empty] {
            let creds = try XCTUnwrap(ClaudeProvider.decodeCredentials(Data(json.utf8)), json)
            XCTAssertEqual(creds.accessToken, "at")
            XCTAssertNil(creds.refreshToken, json)
        }
    }

    func testDecodeCredentialsRejectsEmptyAccessTokenAndInvalidJSON() {
        let empty = #"{"claudeAiOauth":{"accessToken":"","refreshToken":"rt","expiresAt":1770073758676}}"#
        XCTAssertNil(ClaudeProvider.decodeCredentials(Data(empty.utf8)))
        XCTAssertNil(ClaudeProvider.decodeCredentials(Data("not json".utf8)))
    }

    // MARK: - fetch() credential source selection (issue #6)

    func testValidFileSucceedsWithoutReadingKeychain() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .valid, plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid, plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(h.keychainReadCount, 0)
        XCTAssertEqual(h.usageTokens, ["file-at"])
        XCTAssertEqual(h.refreshTokens, [])
        XCTAssertEqual(h.requestCount, 1)
    }

    func testValidFileWithoutRefreshTokenSucceedsDirectly() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: nil, expires: .valid, plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid, plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(h.keychainReadCount, 0)
        XCTAssertEqual(h.usageTokens, ["file-at"])
        XCTAssertEqual(h.refreshTokens, [])
    }

    func testExpiredFileWithoutRefreshTokenAndNoKeychainThrowsNotSignedIn() async {
        let h = ClaudeHarness(file: .creds("file-at", refresh: nil, expires: .expired(100)), keychain: nil)
        await assertFetchThrows(h.provider(), .notSignedIn)
        XCTAssertEqual(h.requestCount, 0)
    }

    func testExpiredFilePrefersValidKeychainWithoutRefresh() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100), plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid, plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(h.usageTokens, ["kc-at"])
        XCTAssertEqual(h.refreshTokens, [])
        XCTAssertEqual(h.requestCount, 1)
    }

    func testMissingFileFallsBackToKeychain() async throws {
        let h = ClaudeHarness(file: nil,
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid, plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(h.usageTokens, ["kc-at"])
        XCTAssertEqual(h.refreshTokens, [])
    }

    func testInvalidJSONFileFallsBackToKeychain() async throws {
        let h = ClaudeHarness(file: .raw("{ not valid json"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid, plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(h.usageTokens, ["kc-at"])
        XCTAssertEqual(h.refreshTokens, [])
    }

    func testBothExpiredPrefersNewerKeychain() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(5000), plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .expired(100), plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(h.refreshTokens, ["kc-rt"])
        XCTAssertEqual(h.usageTokens, ["refreshed-kc-rt"])
    }

    func testBothExpiredPrefersNewerFile() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100), plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .expired(5000), plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(h.refreshTokens, ["file-rt"])
        XCTAssertEqual(h.usageTokens, ["refreshed-file-rt"])
    }

    func testBothExpiredPrefersRefreshableSourceOverNewerNonRefreshable() async throws {
        // File expired more recently but has no refresh token; Keychain is refreshable.
        let h = ClaudeHarness(file: .creds("file-at", refresh: nil, expires: .expired(100), plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .expired(5000), plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(h.refreshTokens, ["kc-rt"])
        XCTAssertEqual(h.usageTokens, ["refreshed-kc-rt"])
    }

    func testBothExpiredPrefersRefreshableFileOverNewerNonRefreshableKeychain() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(5000), plan: "max"),
                              keychain: .creds("kc-at", refresh: nil, expires: .expired(100), plan: "pro"))
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(h.refreshTokens, ["file-rt"])
    }

    // MARK: - Fallback on auth failures (issue #6)

    func testRefresh400FallsBackFromFileToKeychain() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100), plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .expired(5000), plan: "pro"))
        h.refreshStatus = { $0 == "file-rt" ? 400 : 200 }
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(h.refreshTokens, ["file-rt", "kc-rt"])
        XCTAssertEqual(h.usageTokens, ["refreshed-kc-rt"])
    }

    func testRefresh401FallsBackFromKeychainToFile() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(5000), plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .expired(100), plan: "pro"))
        h.refreshStatus = { $0 == "kc-rt" ? 401 : 200 }
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(h.refreshTokens, ["kc-rt", "file-rt"])
        XCTAssertEqual(h.usageTokens, ["refreshed-file-rt"])
    }

    func testUsage401OnValidFileLazilyReadsKeychain() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .valid, plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid, plan: "pro"))
        h.usageStatus = { $0 == "file-at" ? 401 : 200 }
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Pro")
        XCTAssertEqual(h.keychainReadCount, 1)
        XCTAssertEqual(h.usageTokens, ["file-at", "kc-at"])
        XCTAssertEqual(h.refreshTokens, [])
    }

    func testUsage401OnKeychainFallsBackToExpiredFileAndRefreshes() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100), plan: "max"),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid, plan: "pro"))
        h.usageStatus = { $0 == "kc-at" ? 401 : 200 }
        let usage = try await h.provider().fetch()
        XCTAssertEqual(usage.planName, "Max")
        XCTAssertEqual(h.usageTokens, ["kc-at", "refreshed-file-rt"])
        XCTAssertEqual(h.refreshTokens, ["file-rt"])
    }

    // MARK: - No-retry guards (issue #6)

    func testRefresh429DoesNotFallBack() async {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100)),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .expired(5000)))
        h.refreshStatus = { _ in 429 }
        await assertFetchThrows(h.provider(), .rateLimited)
        XCTAssertEqual(h.requestCount, 1)
    }

    func testUsage429OnValidFileDoesNotReadKeychain() async {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .valid),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid))
        h.usageStatus = { _ in 429 }
        await assertFetchThrows(h.provider(), .rateLimited)
        XCTAssertEqual(h.keychainReadCount, 0)
        XCTAssertEqual(h.requestCount, 1)
    }

    func testUsage429OnKeychainDoesNotRefreshFile() async {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100)),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid))
        h.usageStatus = { _ in 429 }
        await assertFetchThrows(h.provider(), .rateLimited)
        XCTAssertEqual(h.requestCount, 1)
        XCTAssertEqual(h.refreshTokens, [])
    }

    func testRefresh500DoesNotFallBack() async {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100)),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .expired(5000)))
        h.refreshStatus = { _ in 500 }
        await assertFetchThrows(h.provider(), .refreshFailed(500))
        XCTAssertEqual(h.requestCount, 1)
    }

    func testUsage500DoesNotFallBack() async {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .valid),
                              keychain: .creds("kc-at", refresh: "kc-rt", expires: .valid))
        h.usageStatus = { _ in 500 }
        await assertFetchThrows(h.provider(), .httpStatus(500))
        XCTAssertEqual(h.keychainReadCount, 0)
        XCTAssertEqual(h.requestCount, 1)
    }

    func testIdenticalRefreshTokenIsNotAttemptedTwice() async {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "same-rt", expires: .expired(100)),
                              keychain: .creds("kc-at", refresh: "same-rt", expires: .expired(5000)))
        h.refreshStatus = { _ in 400 }
        await assertFetchThrows(h.provider(), .refreshFailed(400))
        XCTAssertEqual(h.requestCount, 1)
        XCTAssertEqual(h.refreshTokens, ["same-rt"])
    }

    // MARK: - Request shape

    func testRequestsTargetExpectedEndpoints() async throws {
        let h = ClaudeHarness(file: .creds("file-at", refresh: "file-rt", expires: .expired(100)), keychain: nil)
        _ = try await h.provider().fetch()
        let requests = h.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].url?.absoluteString, "https://platform.claude.com/v1/oauth/token")
        XCTAssertEqual(requests[0].httpMethod, "POST")
        XCTAssertEqual(requests[1].url?.absoluteString, "https://api.anthropic.com/api/oauth/usage")
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer refreshed-file-rt")
    }

    // MARK: - isDetected

    func testIsDetectedShortCircuitsWhenFileExists() {
        let h = ClaudeHarness(file: .raw("x"), keychain: nil)
        XCTAssertTrue(h.provider().isDetected)
        XCTAssertEqual(h.keychainExistsCount, 0)
    }

    func testIsDetectedTrueWhenOnlyKeychainExists() {
        let h = ClaudeHarness(file: nil, keychain: .raw("x"))
        XCTAssertTrue(h.provider().isDetected)
        XCTAssertEqual(h.keychainExistsCount, 1)
    }

    func testIsDetectedFalseWhenNeitherExists() {
        let h = ClaudeHarness(file: nil, keychain: nil)
        XCTAssertFalse(h.provider().isDetected)
    }

    // MARK: - Helpers

    private func assertFetchThrows(
        _ provider: ClaudeProvider, _ expected: ClaudeError,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await provider.fetch()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ClaudeError, expected, file: file, line: line)
        }
    }
}

/// Fixed clock for deterministic expiry math.
private let claudeTestNow = Date(timeIntervalSince1970: 1_800_000_000)

private enum ClaudeExpiry {
    case valid
    /// Expired this many seconds before `claudeTestNow`.
    case expired(Double)

    var date: Date {
        switch self {
        case .valid: return claudeTestNow.addingTimeInterval(3600)
        case .expired(let s): return claudeTestNow.addingTimeInterval(-s)
        }
    }
}

private enum ClaudeStored {
    case creds(String, refresh: String?, expires: ClaudeExpiry, plan: String = "max")
    case raw(String)

    var data: Data {
        switch self {
        case .raw(let s): return Data(s.utf8)
        case .creds(let access, let refresh, let expires, let plan):
            let ms = Int64(expires.date.timeIntervalSince1970 * 1000)
            let refreshPart = refresh.map { #""refreshToken":"\#($0)","# } ?? ""
            let json = #"{"claudeAiOauth":{"accessToken":"\#(access)",\#(refreshPart)"expiresAt":\#(ms),"subscriptionType":"\#(plan)"}}"#
            return Data(json.utf8)
        }
    }
}

/// Thread-safe mock of file, Keychain and network for `ClaudeProvider`.
private final class ClaudeHarness: @unchecked Sendable {
    private let lock = NSLock()
    private let fileData: Data?
    private let keychainData: Data?
    private var _requests: [URLRequest] = []
    private var _keychainReads = 0
    private var _keychainExistsCalls = 0

    /// Status for a refresh call given the refresh token; defaults to 200.
    var refreshStatus: @Sendable (String) -> Int = { _ in 200 }
    /// Status for a usage call given the access token; defaults to 200.
    var usageStatus: @Sendable (String) -> Int = { _ in 200 }

    init(file: ClaudeStored?, keychain: ClaudeStored?) {
        self.fileData = file?.data
        self.keychainData = keychain?.data
    }

    var requests: [URLRequest] { lock.withLock { _requests } }
    var requestCount: Int { requests.count }
    var keychainReadCount: Int { lock.withLock { _keychainReads } }
    var keychainExistsCount: Int { lock.withLock { _keychainExistsCalls } }

    var refreshTokens: [String] {
        requests.compactMap { request in
            guard request.url?.host == "platform.claude.com",
                  let body = request.httpBody.flatMap({ String(data: $0, encoding: .utf8) }) else { return nil }
            var components = URLComponents()
            components.percentEncodedQuery = body
            return components.queryItems?.first { $0.name == "refresh_token" }?.value
        }
    }

    var usageTokens: [String] {
        requests.compactMap { request in
            guard request.url?.host == "api.anthropic.com",
                  let auth = request.value(forHTTPHeaderField: "Authorization") else { return nil }
            return String(auth.dropFirst("Bearer ".count))
        }
    }

    func provider() -> ClaudeProvider {
        ClaudeProvider(
            credentialsPath: "/fake/.credentials.json",
            keychainService: "fake-service",
            fileReader: { [self] _ in fileData },
            fileExists: { [self] _ in fileData != nil },
            keychainExists: { [self] _ in
                lock.withLock { _keychainExistsCalls += 1 }
                return keychainData != nil
            },
            keychainReader: { [self] _ in
                lock.withLock { _keychainReads += 1 }
                return keychainData
            },
            clock: { claudeTestNow },
            transport: { [self] request in try handle(request) }
        )
    }

    private func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
        lock.withLock { _requests.append(request) }
        let url = request.url!
        let status: Int
        var body = Data("{}".utf8)
        if url.host == "platform.claude.com" {
            var components = URLComponents()
            components.percentEncodedQuery = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
            let rt = components.queryItems?.first { $0.name == "refresh_token" }?.value ?? ""
            status = refreshStatus(rt)
            if status == 200 {
                body = Data(#"{"access_token":"refreshed-\#(rt)","refresh_token":"\#(rt)","expires_in":3600}"#.utf8)
            }
        } else {
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            status = usageStatus(String(auth.dropFirst("Bearer ".count)))
            if status == 200 {
                body = Data(#"{"five_hour":{"utilization":10.0,"resets_at":"2026-07-01T20:24:41Z"}}"#.utf8)
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }
}
