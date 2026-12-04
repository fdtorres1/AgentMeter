import Foundation
import CryptoKit
import Darwin

/// Local opt-in only. Paths and identity digests must never enter snapshots or diagnostics.
struct SessionContextSource: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case antigravity, t3Profile }
    let id: String
    let kind: Kind
    let number: Int
    let rootPath: String
    var isEnabled: Bool

    init(rootURL: URL, kind: Kind, number: Int, isEnabled: Bool = false) {
        let path = Self.canonicalPath(rootURL)
        self.id = Self.digest(path)
        self.kind = kind
        self.number = number
        self.rootPath = path
        self.isEnabled = isEnabled
    }

    var rootURL: URL { URL(fileURLWithPath: rootPath, isDirectory: true) }
    var brainURL: URL { rootURL.appendingPathComponent("brain", isDirectory: true) }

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
    /// Only this explicit user value permits a percentage; no model-capacity guesses.
    var contextCapacity: Int?

    var validatedTTL: TimeInterval {
        cacheTTL.isFinite && (60...3600).contains(cacheTTL) ? cacheTTL : 300
    }
    var validatedCapacity: Int? {
        guard let contextCapacity, (1...1_000_000_000).contains(contextCapacity) else { return nil }
        return contextCapacity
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
