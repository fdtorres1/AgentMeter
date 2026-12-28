import Darwin
import Foundation

struct CLIToolInstaller: Sendable {
    enum Helper: String, CaseIterable, Identifiable, Sendable {
        case cli = "agentmeter"
        case coordinator = "agentmeter-coordinator"

        var id: String { rawValue }
    }

    struct Entry: Identifiable, Sendable {
        enum Kind: Equatable, Sendable {
            case current
            case stale(repairable: Bool)
            case conflict
            case inaccessible
        }

        let path: String
        let target: String?
        let kind: Kind
        let isExecutable: Bool

        var id: String { path }
    }

    struct Status: Identifiable, Sendable {
        let helper: Helper
        let bundledPath: String?
        let entries: [Entry]
        let inheritedCommand: Entry?

        var id: Helper { helper }
        var installation: Entry? { entries.first { $0.kind == .current } }

        var directCommand: String? {
            bundledPath.map { Self.shellQuote($0) + " --help" }
        }

        private static func shellQuote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
    }

    enum Outcome: Equatable, Sendable {
        case alreadyInstalled, installed, repaired, bundleUnavailable, blocked, failed, cancelled
    }

    struct Report: Sendable {
        let statuses: [Status]
        let outcomes: [Helper: Outcome]
    }

    let home: URL
    let bundleURL: URL
    let inheritedPATH: String?
    let systemDirectories: [String]

    static var runningApp: Self {
        Self(
            home: FileManager.default.homeDirectoryForCurrentUser,
            bundleURL: Bundle.main.bundleURL,
            inheritedPATH: ProcessInfo.processInfo.environment["PATH"],
            systemDirectories: ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        )
    }

    var installDirectory: String { home.appendingPathComponent(".local/bin", isDirectory: true).path }

    private var inheritedDirectories: [String] {
        inheritedPATH?.components(separatedBy: ":").filter { $0.hasPrefix("/") } ?? []
    }

    func check() -> [Status] {
        let inherited = inheritedDirectories.map(Self.directoryPath)
        let known = [installDirectory, home.appendingPathComponent("bin", isDirectory: true).path] + systemDirectories
        var seen = Set<String>()
        let directories = (inherited + known.map(Self.directoryPath)).filter { seen.insert($0).inserted }
        return Helper.allCases.map { helper in
            let bundledPath = bundledPath(for: helper)
            let entries = directories.compactMap { directory in
                inspect(Self.childPath(helper.rawValue, in: directory), bundledPath: bundledPath, helper: helper)
            }
            let inheritedPaths = Set(inherited.map { Self.childPath(helper.rawValue, in: $0) })
            return Status(helper: helper, bundledPath: bundledPath, entries: entries,
                          inheritedCommand: entries.first { inheritedPaths.contains($0.path) && $0.isExecutable })
        }
    }

    func install(isCancelled: (Helper) -> Bool = { _ in false }) -> Report {
        var outcomes: [Helper: Outcome] = [:]
        let before = check()
        for status in before {
            if isCancelled(status.helper) {
                outcomes[status.helper] = .cancelled
            } else {
                outcomes[status.helper] = install(status)
            }
        }
        let after = check()
        for status in after where status.installation == nil {
            switch outcomes[status.helper] {
            case .installed, .repaired, .alreadyInstalled: outcomes[status.helper] = .failed
            default: break
            }
        }
        return Report(statuses: after, outcomes: outcomes)
    }

    private func bundledPath(for helper: Helper) -> String? {
        guard bundleURL.pathExtension.lowercased() == "app",
              let bundle = Self.resolvedPath(bundleURL.path) else { return nil }
        let suffix = "/Contents/Helpers/" + helper.rawValue
        let path = bundleURL.path + suffix
        guard Self.isExecutable(path), Self.resolvedPath(path) == bundle + suffix else { return nil }
        return path
    }

    private func inspect(_ path: String, bundledPath: String?, helper: Helper) -> Entry? {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            guard errno != ENOENT, errno != ENOTDIR else { return nil }
            return Entry(path: path, target: nil, kind: .inaccessible, isExecutable: false)
        }

        let target = Self.readLink(path, relativeTo: AT_FDCWD)
        let isExecutable = Self.isExecutable(path)
        let kind: Entry.Kind
        if isExecutable, let bundledPath,
           let resolvedBundleHelper = Self.resolvedPath(bundledPath),
           Self.resolvedPath(path) == resolvedBundleHelper {
            kind = .current
        } else if let target, Self.isStale(target, from: path, for: helper) {
            kind = .stale(repairable: path == Self.childPath(helper.rawValue, in: installDirectory))
        } else {
            kind = .conflict
        }
        return Entry(path: path, target: target, kind: kind, isExecutable: isExecutable)
    }

    private static func isStale(_ target: String, from path: String, for helper: Helper) -> Bool {
        let suffix = "/AgentMeter.app/Contents/Helpers/" + helper.rawValue
        let parent = (path as NSString).deletingLastPathComponent
        let absolute = target.hasPrefix("/") ? target : childPath(target, in: parent)
        // Homebrew paths can have different spellings on case-insensitive volumes.
        let components = absolute.split(separator: "/").map { $0.lowercased() }
        guard absolute.hasSuffix(suffix), !components.contains("caskroom"), !components.contains("cellar") else {
            return false
        }
        let formerBundle = String(absolute.dropLast(("/Contents/Helpers/" + helper.rawValue).count))
        var metadata = stat()
        // Only a direct link to a missing AgentMeter.app qualifies. A surviving
        // app or a symlink at that path may belong to another install.
        guard lstat(formerBundle, &metadata) == -1, errno == ENOENT else { return false }
        // A dangling app name behind an intermediate symlink may be managed
        // elsewhere. Require the existing ancestors in this spelling to be real directories.
        var ancestor = (formerBundle as NSString).deletingLastPathComponent
        while !ancestor.isEmpty, ancestor != "/" {
            if lstat(ancestor, &metadata) == 0 {
                let isSystemAlias = (ancestor == "/var" || ancestor == "/tmp")
                    && resolvedPath(ancestor) == "/private" + ancestor
                guard metadata.st_mode & S_IFMT == S_IFDIR || isSystemAlias else { return false }
            } else if errno != ENOENT {
                return false
            }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        return true
    }

    private func install(_ status: Status) -> Outcome {
        if status.installation != nil { return .alreadyInstalled }
        guard let source = status.bundledPath, bundledPath(for: status.helper) == source else { return .bundleUnavailable }
        let name = status.helper.rawValue
        let destination = Self.childPath(name, in: installDirectory)
        let expected = status.entries.first { $0.path == destination }
        if let expected, expected.kind != .stale(repairable: true) { return .blocked }

        // Anchor changes in real directories under the supplied home. Refuse a
        // redirected .local or bin directory, including a link into a package manager.
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        let homeFD = open(home.path, flags)
        guard homeFD >= 0 else { return .failed }
        defer { close(homeFD) }
        let local = Self.openOrCreateDirectory(".local", in: homeFD, flags: flags)
        guard local >= 0 else { return .failed }
        defer { close(local) }
        let bin = Self.openOrCreateDirectory("bin", in: local, flags: flags)
        guard bin >= 0 else { return .failed }
        defer { close(bin) }

        if let expected, let target = expected.target {
            guard Self.isStale(target, from: destination, for: status.helper),
                  Self.readLink(name, relativeTo: bin) == target else { return .blocked }
            guard unlinkat(bin, name, 0) == 0 else { return .failed }
        }
        // symlinkat creates a new name or fails with EEXIST. A file that has
        // appeared since inspection never gets replaced by link creation.
        guard symlinkat(source, bin, name) == 0 else { return errno == EEXIST ? .blocked : .failed }
        return expected == nil ? .installed : .repaired
    }

    private static func openOrCreateDirectory(_ name: String, in parent: Int32, flags: Int32) -> Int32 {
        let directory = openat(parent, name, flags | O_NOFOLLOW)
        guard directory == -1, errno == ENOENT else { return directory }
        guard mkdirat(parent, name, 0o755) == 0 || errno == EEXIST else { return -1 }
        return openat(parent, name, flags | O_NOFOLLOW)
    }

    private static func readLink(_ name: String, relativeTo directory: Int32) -> String? {
        let capacity = Int(MAXPATHLEN)
        var bytes = [CChar](repeating: 0, count: capacity)
        let count = readlinkat(directory, name, &bytes, capacity)
        guard count > 0, count < capacity else { return nil }
        return bytes.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.flatMap { String(validatingUTF8: $0) }
        }
    }

    private static func isExecutable(_ path: String) -> Bool {
        var metadata = stat()
        return stat(path, &metadata) == 0 && (metadata.st_mode & S_IFMT) == S_IFREG && access(path, X_OK) == 0
    }

    private static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingUTF8: resolved)
    }

    private static func directoryPath(_ path: String) -> String {
        var path = path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func childPath(_ name: String, in directory: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }
}
