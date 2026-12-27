import Foundation
import Darwin

/// Directory-metadata-only discovery. Never opens a transcript.
enum SessionSourceDiscovery {
    static let maximumProfiles = 64
    static let maximumSessions = 256

    /// Probe only known default locations; no transcript or configuration is opened.
    /// Callers decide whether to enroll these disabled candidates.
    static func standardSources(home: URL) -> [SessionContextSource] {
        guard home.isFileURL,
              home.standardizedFileURL.path != "/",
              (try? home.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return [] }
        let homeRoot = URL(fileURLWithPath: SessionContextSource.canonicalPath(home), isDirectory: true)
        guard homeRoot.path != "/", isDirectory(homeRoot) else { return [] }
        var sources: [SessionContextSource] = []
        let standalone: [(String, SessionContextSource.Kind)] = [
            (".gemini/antigravity", .antigravity), (".gemini/antigravity-cli", .antigravityCLI),
        ]
        for (path, kind) in standalone {
            let root = homeRoot.appendingPathComponent(path, isDirectory: true)
            if let source = standardSource(at: root, kind: kind, number: 1) { sources.append(source) }
        }
        let profiles = homeRoot.appendingPathComponent(".t3/userdata/providers/antigravity", isDirectory: true)
        var number = 0
        for profile in childDirectories(profiles, limit: maximumProfiles).urls {
            guard sources.count < maximumProfiles else { break }
            let name = profile.lastPathComponent
            guard name.utf8.count == 64,
                  name.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
            let root = profile.appendingPathComponent("antigravity-acp", isDirectory: true)
            guard let source = standardSource(at: root, kind: .t3Profile, number: number + 1) else { continue }
            number += 1
            sources.append(source)
        }
        return sources
    }

    private static func standardSource(at root: URL, kind: SessionContextSource.Kind, number: Int) -> SessionContextSource? {
        guard isDirectory(root.appendingPathComponent("brain")) else { return nil }
        let source = SessionContextSource(rootURL: root, kind: kind, number: number)
        // Discard a path that acquired a symlink between probing and canonicalization.
        return source.rootPath == root.path ? source : nil
    }

    /// Supports a selected app-data folder, Gemini home, or a T3 profiles parent.
    /// Host directory layouts are not a telemetry contract; custom folders use the same probes.
    static func roots(in selected: URL, profiles: Bool) -> [URL] {
        let approvedRoot = URL(fileURLWithPath: SessionContextSource.canonicalPath(selected), isDirectory: true)
        var candidates = appDataRoots(in: approvedRoot)
        if profiles {
            for child in childDirectories(approvedRoot, limit: maximumProfiles).urls {
                for suffix in ["", "home", "gemini", ".gemini"] {
                    let base = suffix.isEmpty ? child : child.appendingPathComponent(suffix)
                    candidates.append(contentsOf: appDataRoots(in: base))
                }
            }
        }
        var seen = Set<String>()
        let selectedPath = SessionContextSource.canonicalPath(selected)
        return candidates.filter {
            let path = SessionContextSource.canonicalPath($0)
            return (path == selectedPath || path.hasPrefix(selectedPath + "/")) && seen.insert(path).inserted
        }
            .prefix(maximumProfiles).map { $0 }
    }

    private static func appDataRoots(in root: URL) -> [URL] {
        var candidates = [root]
        for suffix in [".gemini", "gemini"] {
            candidates.append(root.appendingPathComponent(suffix, isDirectory: true))
        }
        var result: [URL] = []
        for base in candidates {
            if isDirectory(base.appendingPathComponent("brain")) { result.append(base) }
            for child in childDirectories(base, limit: 16).urls {
                if isDirectory(child.appendingPathComponent("brain")) { result.append(child) }
            }
        }
        return result
    }

    struct Catalog: Sendable {
        let entries: [SessionContextEntry]
        /// Opaque lookup, kept only inside the source/store boundary.
        let transcriptURLs: [String: URL]
        let wasLimited: Bool
    }

    static func sessions(in source: SessionContextSource) -> Catalog {
        if source.kind == .codex { return CodexSessionCatalog.load(source) }
        let listing = childDirectories(source.sessionsURL, limit: maximumSessions + 1)
        let directories = listing.urls
        var found: [(String, URL, Date)] = []
        for directory in directories.prefix(maximumSessions) {
            let logs = directory.appendingPathComponent(".system_generated/logs", isDirectory: true)
            guard isDirectory(logs) else { continue }
            for name in ["transcript_full.jsonl", "transcript.jsonl"] {
                let file = logs.appendingPathComponent(name)
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      SessionContextSource.canonicalPath(file).hasPrefix(source.rootPath + "/"),
                      FileManager.default.isReadableFile(atPath: file.path) else { continue }
                let id = SessionContextSource.digest(source.id + ":" + directory.lastPathComponent)
                found.append((id, file, values.contentModificationDate ?? .distantPast))
                break
            }
        }
        return catalog(found, wasLimited: listing.wasLimited || directories.count > maximumSessions)
    }

    static func catalog(_ found: [(String, URL, Date)], wasLimited: Bool) -> Catalog {
        // Numbers are assigned by identity, rather than title, folder name or changing recency.
        let numbers = Dictionary(uniqueKeysWithValues: found.map(\.0).sorted().enumerated().map { ($1, $0 + 1) })
        let entries = found.map { SessionContextEntry(id: $0.0, number: numbers[$0.0]!, modifiedAt: $0.2) }
            .sorted { $0.modifiedAt == $1.modifiedAt ? $0.id < $1.id : $0.modifiedAt > $1.modifiedAt }
        return Catalog(entries: entries, transcriptURLs: Dictionary(uniqueKeysWithValues: found.map { ($0.0, $0.1) }),
                       wasLimited: wasLimited)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    /// POSIX streaming enumeration bounds directory entries too, even in a huge parent.
    private static func childDirectories(_ url: URL, limit: Int) -> (urls: [URL], wasLimited: Bool) {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return ([], false) }
        guard let directory = fdopendir(descriptor) else { close(descriptor); return ([], false) }
        defer { closedir(directory) }
        var children: [URL] = []
        var visited = 0
        while let entry = readdir(directory), visited < 2048, children.count < limit {
            visited += 1
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard name != ".", name != ".." else { continue }
            let child = url.appendingPathComponent(name, isDirectory: true)
            if isDirectory(child) { children.append(child) }
        }
        return (children.sorted { $0.lastPathComponent < $1.lastPathComponent },
                visited >= 2048 || children.count >= limit)
    }
}
