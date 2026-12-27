import Darwin
import Foundation

/// A signed-in Claude Code profile and any usable quota windows. The account
/// identifier is used only during decoding, never retained with the reading.
struct ClaudeUsageRecord: Sendable {
    let usage: ProviderUsage?

    private static let maxBytes = 8 * 1024 * 1024

    static func configURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let directory: URL
        if let override = environment["CLAUDE_CONFIG_DIR"], !override.isEmpty {
            guard override.hasPrefix("/"), !override.utf8.contains(0),
                  !override.split(separator: "/").contains("..") else { return nil }
            directory = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            directory = home
        }
        return directory.appendingPathComponent(".claude.json", isDirectory: false)
    }

    static func read(from url: URL, now: Date) throws -> ClaudeUsageRecord {
        let path = url.path
        guard url.isFileURL, url.host?.isEmpty ?? true,
              path.hasPrefix("/"), !path.utf8.contains(0) else { throw ClaudeError.invalidRecord }
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { throw ClaudeError.invalidRecord }
        defer { Darwin.close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              (0...Int64(maxBytes)).contains(metadata.st_size) else { throw ClaudeError.invalidRecord }

        var data = Data(capacity: Int(metadata.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        // Recheck the limit during the read in case the file grows after fstat.
        while data.count <= maxBytes {
            let requested = min(buffer.count, maxBytes + 1 - data.count)
            let count = Darwin.read(descriptor, &buffer, requested)
            if count == 0 {
                let record = try decode(data, now: now)
                // A sign-out or account switch can replace the file while we read it.
                var current = stat()
                guard lstat(path, &current) == 0, current.st_dev == metadata.st_dev,
                      current.st_ino == metadata.st_ino, current.st_size == data.count,
                      current.st_mtimespec.tv_sec == metadata.st_mtimespec.tv_sec,
                      current.st_mtimespec.tv_nsec == metadata.st_mtimespec.tv_nsec else {
                    throw ClaudeError.invalidRecord
                }
                return record
            }
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        throw ClaudeError.invalidRecord
    }

    static func decode(_ data: Data, now: Date) throws -> ClaudeUsageRecord {
        guard data.count <= maxBytes, let config = try? JSONDecoder().decode(Config.self, from: data) else {
            throw ClaudeError.invalidRecord
        }
        guard let accountID = config.oauthAccount?.accountUuid,
              !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClaudeError.notSignedIn
        }

        let usage = config.cachedUsageUtilization.flatMap { cache -> ProviderUsage? in
            guard cache.accountUuid.utf8.elementsEqual(accountID.utf8) else { return nil }
            return cache.usage(now: now)
        }
        return ClaudeUsageRecord(usage: usage)
    }

    private struct Config: Decodable {
        struct OAuthAccount: Decodable {
            let accountUuid: String?
        }

        let oauthAccount: OAuthAccount?
        let cachedUsageUtilization: CachedUsage?

        private enum CodingKeys: String, CodingKey {
            case oauthAccount, cachedUsageUtilization
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            oauthAccount = try fields.decodeIfPresent(OAuthAccount.self, forKey: .oauthAccount)
            cachedUsageUtilization = try? fields.decode(CachedUsage.self, forKey: .cachedUsageUtilization)
        }
    }

    private struct CachedUsage: Decodable {
        let accountUuid: String
        let fetchedAtMs: Double
        let utilization: Windows

        func usage(now: Date) -> ProviderUsage? {
            guard fetchedAtMs.isFinite, fetchedAtMs > 0 else { return nil }
            let fetchedAt = Date(timeIntervalSince1970: fetchedAtMs / 1_000)
            guard (-60...86_400).contains(now.timeIntervalSince(fetchedAt)) else { return nil }

            let windows = [
                utilization.fiveHour?.window(L("5h limit"), duration: 5 * 3_600, now: now),
                utilization.sevenDay?.window(L("Weekly limit"), duration: 7 * 86_400, now: now),
                utilization.sevenDayOpus?.window(L("Weekly (Opus)"), duration: 7 * 86_400, now: now, pool: .opus),
            ].compactMap { $0 }
            guard !windows.isEmpty else { return nil }
            return ProviderUsage(planName: nil, windows: windows, asOf: fetchedAt)
        }
    }

    private struct Windows: Decodable {
        let fiveHour: Window?
        let sevenDay: Window?
        let sevenDayOpus: Window?

        private enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            fiveHour = try? fields.decode(Window.self, forKey: .fiveHour)
            sevenDay = try? fields.decode(Window.self, forKey: .sevenDay)
            sevenDayOpus = try? fields.decode(Window.self, forKey: .sevenDayOpus)
        }
    }

    private struct Window: Decodable {
        let utilization: Double
        let resetsAt: String?

        private enum CodingKeys: String, CodingKey {
            case utilization
            case utilizationPrecise = "utilization_precise"
            case resetsAt = "resets_at"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let percentKey: CodingKeys = fields.contains(.utilization) ? .utilization : .utilizationPrecise
            utilization = try fields.decode(Double.self, forKey: percentKey)
            resetsAt = try fields.decodeIfPresent(String.self, forKey: .resetsAt)
        }

        func window(_ label: String, duration: TimeInterval, now: Date, pool: UsageWindow.Pool = .shared) -> UsageWindow? {
            guard (0...100).contains(utilization) else { return nil }
            var reset: Date?
            if let resetsAt {
                guard let parsed = ISO8601DateFormatter.flexible.date(from: resetsAt)
                        ?? ISO8601DateFormatter.plain.date(from: resetsAt), parsed > now else { return nil }
                reset = parsed
            }
            return UsageWindow(label: label, usedPercent: utilization, resetsAt: reset, windowDuration: duration, pool: pool)
        }
    }
}
