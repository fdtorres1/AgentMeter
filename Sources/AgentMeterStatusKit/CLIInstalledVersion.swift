import Darwin
import Foundation

package enum CLIInstalledVersion {
    package static var current: String? {
        // proc_pidpath identifies the running executable independently of argv[0].
        // PROC_PIDPATHINFO_MAXSIZE (4 * MAXPATHLEN) is not imported into Swift.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(getpid(), &path, UInt32(path.count)) > 0 else { return nil }
        return version(for: URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil))
    }

    static func version(for executableURL: URL) -> String? {
        let helpers = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers",
              contents.lastPathComponent == "Contents",
              app.pathExtension.lowercased() == "app",
              let bundle = Bundle(url: app),
              bundle.bundleIdentifier == StatusPaths.appBundleIdentifier,
              let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
              !version.isEmpty else { return nil }
        return version
    }
}
