import Darwin
import Foundation

extension SessionSourceDiscovery {
    /// Candidate construction is preference-only. Never enumerate other homes,
    /// consult quota visibility or check for credentials or session files here.
    static func codexSources(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                             accounts: [CodexAccountConfig]) -> [SessionContextSource] {
        guard home.isFileURL, home.path != "/" else { return [] }
        let primary = home.appendingPathComponent(".codex", isDirectory: true)
        var sources = [SessionContextSource(rootURL: primary, kind: .codex, number: 1)]
        var seen = Set([primary.path])
        for (index, account) in accounts.prefix(maximumProfiles - 1).enumerated() {
            let path = account.codexHomePath
            guard (path.hasPrefix("/") || path.hasPrefix("~/")), !path.utf8.contains(0),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { continue }
            let root = path.hasPrefix("~/")
                ? home.appendingPathComponent(String(path.dropFirst(2)), isDirectory: true)
                : URL(fileURLWithPath: path, isDirectory: true)
            guard root.path != "/", root.path != home.path, seen.insert(root.path).inserted else { continue }
            sources.append(SessionContextSource(rootURL: root, kind: .codex, number: index + 2))
        }
        return sources
    }
}

/// Inspect metadata in recent date folders first. One shared budget covers
/// all four levels, including malformed or unrelated entries on every level.
struct CodexSessionCatalog {
    private var remaining = 2048
    private var files: [(file: URL, modified: Date)] = []

    static func load(_ source: SessionContextSource) -> SessionSourceDiscovery.Catalog {
        var scan = Self()
        scan.visit(source.sessionsURL, depth: 0)
        let limit = SessionSourceDiscovery.maximumSessions
        scan.files.sort { $0.modified == $1.modified ? $0.file.path < $1.file.path : $0.modified > $1.modified }
        let found = scan.files.prefix(limit).map { file, modified in
            (SessionContextSource.digest(source.id + ":" + file.path), file, modified)
        }
        return SessionSourceDiscovery.catalog(found, wasLimited: scan.remaining == 0 || scan.files.count > limit)
    }

    private mutating func visit(_ url: URL, depth: Int) {
        guard remaining > 0, !Task.isCancelled else { return }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return }
        guard let directory = fdopendir(fd) else { close(fd); return }
        defer { closedir(directory) }
        var folders: [String] = []
        while remaining > 0, !Task.isCancelled, let entry = readdir(directory) {
            remaining -= 1
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingUTF8: $0) }
            }
            guard let name else { continue }
            if depth < 3 {
                guard name.utf8.count == (depth == 0 ? 4 : 2),
                      name.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int(name), (1...[9999, 12, 31][depth]).contains(value) else { continue }
                folders.append(name)
                continue
            }
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"), name.count > "rollout-.jsonl".count else { continue }
            var metadata = stat()
            guard fstatat(fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else { continue }
            let file = url.appendingPathComponent(name, isDirectory: false)
            let modified = metadata.st_mtimespec
            let date = Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
            files.append((file, date))
        }
        for folder in folders.sorted(by: >) {
            guard remaining > 0 else { break }
            visit(url.appendingPathComponent(folder, isDirectory: true), depth: depth + 1)
        }
    }
}
