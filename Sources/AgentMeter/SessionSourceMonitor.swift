import Darwin
import Dispatch
import Foundation

/// Coalesces changes on selected files or directories. Watching the nearest
/// existing parent also detects creation and replacement at the original path.
final class SessionSourceMonitor: @unchecked Sendable {
    private struct Watch {
        let identity: SessionSourceFileIdentity
        let source: DispatchSourceFileSystemObject
    }

    private let paths: Set<String>
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "AgentMeter.SessionSourceMonitor")
    private let queueKey = DispatchSpecificKey<Bool>()

    // Accessed exclusively on queue, including cancellation.
    private var watches: [String: Watch] = [:]
    private var pendingChange: DispatchWorkItem?
    private var cancelled = false

    init(urls: [URL], onChange: @escaping @Sendable () -> Void) {
        paths = Set(urls.filter(\.isFileURL).map(\.path))
        self.onChange = onChange
        queue.setSpecific(key: queueKey, value: true)
        queue.sync { reconcile() }
    }

    deinit {
        cancel()
    }

    func cancel() {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            stop()
        } else {
            queue.sync { stop() }
        }
    }

    private func stop() {
        cancelled = true
        pendingChange?.cancel()
        pendingChange = nil
        for watch in watches.values { watch.source.cancel() }
        watches.removeAll()
    }

    private func scheduleChange() {
        guard !cancelled, pendingChange == nil else { return }
        // Keep the first deadline in each window so repeated appends still
        // get delivered while a transcript is actively being written.
        let change = DispatchWorkItem { [weak self] in
            guard let self, !self.cancelled else { return }
            self.pendingChange = nil
            self.reconcile()
            self.onChange()
        }
        pendingChange = change
        queue.asyncAfter(deadline: .now() + .milliseconds(200), execute: change)
    }

    private func reconcile() {
        var desiredWatches: [String: SessionSourceFileIdentity] = [:]
        for path in paths {
            if let identity = Self.identity(at: path) {
                desiredWatches[path] = identity
            }
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty, parent != path {
                if let identity = Self.identity(at: parent, directoryOnly: true) {
                    desiredWatches[parent] = identity
                    break
                }
                let ancestor = (parent as NSString).deletingLastPathComponent
                guard ancestor != parent else { break }
                parent = ancestor
            }
        }

        for (path, watch) in watches where desiredWatches[path] != watch.identity {
            watch.source.cancel()
            watches.removeValue(forKey: path)
        }
        for (path, identity) in desiredWatches where watches[path] == nil {
            startWatch(path: path, identity: identity)
        }
    }

    private func startWatch(path: String, identity: SessionSourceFileIdentity) {
        let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { return }
        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0,
              SessionSourceFileIdentity(metadata) == identity else {
            Darwin.close(descriptor)
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .delete, .rename, .revoke, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self] in self?.scheduleChange() }
        source.setCancelHandler { Darwin.close(descriptor) }
        watches[path] = Watch(identity: identity, source: source)
        source.resume()
    }

    private static func identity(at path: String, directoryOnly: Bool = false) -> SessionSourceFileIdentity? {
        let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0 else { return nil }
        let kind = metadata.st_mode & S_IFMT
        guard kind == S_IFDIR || (!directoryOnly && kind == S_IFREG) else { return nil }
        return SessionSourceFileIdentity(metadata)
    }
}
