import AgentMeterCoordinatorKit
import AppKit
import Darwin
import UniformTypeIdentifiers

/// Setup and other local consumers share an explicit selection, never an automatic search.
enum T3PreferencesFile {
    static let suggestedName = "routing-preferences.json"

    @MainActor static func choose(catalog: Bool = false, replacingDraft: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.title = catalog ? L("Open T3 Catalog") : L("Open Routing Preferences")
        if replacingDraft {
            panel.message = catalog ? L("A new catalog clears the draft and all confirmations.") :
                L("Replace this draft with unconfirmed choices from a saved file.")
        }
        panel.allowedContentTypes = [.json]
        panel.resolvesAliases = false
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor static func destination() -> URL? {
        let panel = NSSavePanel()
        panel.title = L("Save Routing Preferences")
        panel.message = L("Choose a private local folder. Keep old routes until active jobs finish.")
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = suggestedName
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func read(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw RoutingPreferencesError.invalidPreferences }
        return try CoordinatorCommand.readPreferences(url.path)
    }

    /// NSSavePanel asks before replacing. Only replace a regular preferences file,
    /// never the source catalog. Publish after the private sibling is fully written.
    static func save(_ data: Data, to url: URL) async throws {
        try RoutingPreferences.validate(data)
        let failure = CocoaError(.fileWriteUnknown)
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw failure }
        var info = stat()
        let replacing = lstat(url.path, &info) == 0
        if replacing {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else { throw failure }
            try RoutingPreferences.validate(read(url))
        } else if errno != ENOENT {
            throw failure
        }

        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        defer { if !published { unlink(temporary.path) } }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        try Task.checkCancellation()
        if replacing {
            var current = stat()
            guard lstat(url.path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
                  current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
                  rename(temporary.path, url.path) == 0 else { throw failure }
        } else {
            guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw failure }
        }
        published = true
    }
}
