import Foundation
import CryptoKit
import Darwin

/// Local opt-in only. Paths and identity digests must never enter snapshots or diagnostics.
struct SessionContextSource: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case antigravity, t3Profile, antigravityCLI, codex }
    let id: String
    let kind: Kind
    private(set) var number: Int
    let rootPath: String
    var isEnabled: Bool
    var nickname: String? = nil

    init(rootURL: URL, kind: Kind, number: Int, isEnabled: Bool = false) {
        // Codex candidates come from preferences. Don't probe or resolve a home
        // before consent, or silently enroll the destination of a symlink.
        let path = kind == .codex ? rootURL.path : Self.canonicalPath(rootURL)
        self.id = Self.digest(kind == .codex ? "codex:" + path : path)
        self.kind = kind
        self.number = number
        self.rootPath = path
        self.isEnabled = isEnabled
    }

    var rootURL: URL { URL(fileURLWithPath: rootPath, isDirectory: true) }
    var sessionsURL: URL { rootURL.appendingPathComponent(kind == .codex ? "sessions" : "brain", isDirectory: true) }

    var friendlyName: String? {
        guard let nickname else { return nil }
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(40))
    }

    func numbered(_ number: Int) -> Self {
        var source = self
        source.number = number
        return source
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// POSIX canonical paths preserve /private aliases required by scoped openat reads.
    static func canonicalPath(_ url: URL) -> String {
        var current = url.standardizedFileURL
        var missing: [String] = []
        while true {
            if let buffer = realpath(current.path, nil) {
                defer { free(buffer) }
                let base = String(cString: buffer)
                return missing.reversed().reduce(base) { $0 + ($0 == "/" ? "" : "/") + $1 }
            }
            guard current.path != "/" else { return url.standardizedFileURL.path }
            missing.append(current.lastPathComponent)
            current.deleteLastPathComponent()
        }
    }
}

struct SessionContextConfiguration: Codable, Equatable, Sendable {
    var isEnabled = false
    var sources: [SessionContextSource] = []
    var selectedSourceID: String?
    /// nil follows the most recently modified transcript in the selected profile.
    var selectedSessionID: String?
    var cacheTTL: TimeInterval = 300
    /// Manual capacity takes precedence over a window reported with the request.
    var contextCapacity: Int?

    var validatedTTL: TimeInterval {
        cacheTTL.isFinite && (60...3600).contains(cacheTTL) ? cacheTTL : 300
    }
    var validatedCapacity: Int? {
        guard let contextCapacity, (1...1_000_000_000).contains(contextCapacity) else { return nil }
        return contextCapacity
    }

    /// Confirmation enrolls only checked candidates. Previously enrolled sources stay
    /// editable, and an explicit profile/pin is preserved when monitoring is paused.
    mutating func confirmMonitoring(selected: Set<String>, candidates: [SessionContextSource]) {
        let previouslySelected = selectedSourceID ?? sources.first(where: \.isEnabled)?.id
        for index in sources.indices {
            sources[index].isEnabled = selected.contains(sources[index].id)
        }
        var existing = Set(sources.map(\.id))
        for candidate in candidates where selected.contains(candidate.id) && sources.count < SessionSourceDiscovery.maximumProfiles {
            guard existing.insert(candidate.id).inserted else { continue }
            var source = candidate
            source.isEnabled = true
            sources.append(source)
        }
        selectedSourceID = previouslySelected ?? sources.first(where: \.isEnabled)?.id
        isEnabled = sources.contains(where: \.isEnabled)
    }

    /// Combined display list; unchecked discoveries remain in memory until confirmed.
    func profileCandidates(discovered: [SessionContextSource]) -> [SessionContextSource] {
        var profiles = sources
        var seen = Set(sources.map(\.id))
        for detected in discovered where profiles.count < SessionSourceDiscovery.maximumProfiles {
            guard seen.insert(detected.id).inserted else { continue }
            let used = Set(profiles.lazy.filter { $0.kind == detected.kind }.map(\.number))
            let number = detected.number > 0 && !used.contains(detected.number)
                ? detected.number : (used.max() ?? 0) + 1
            profiles.append(detected.numbered(number))
        }
        return profiles
    }
}

/// Safe catalog entries contain no title, prompt, raw session ID, or source path.
struct SessionContextEntry: Identifiable, Equatable, Sendable {
    let id: String
    let number: Int
    let modifiedAt: Date
}

enum SessionContextAvailability: Equatable, Sendable {
    case disabled, noSource, noSessions, loading, ready, unavailable
}
