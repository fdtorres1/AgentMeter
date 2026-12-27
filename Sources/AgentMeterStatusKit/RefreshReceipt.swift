import Foundation
import notify

/// Correlate a waiting CLI with an atomic snapshot write, even when two
/// snapshots have the same ISO 8601 second. The signal carries no usage data.
public struct RefreshReceipt: Hashable, Sendable {
    private let id: UUID

    public init() { id = UUID() }

    public init?(url: URL) {
        guard url.scheme == "agentmeter", url.host == "refresh",
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "request" })?.value,
              let id = UUID(uuidString: value) else { return nil }
        self.id = id
    }

    public var urlString: String { "agentmeter://refresh?request=\(id.uuidString)" }

    private var name: String { "\(StatusPaths.appBundleIdentifier).refresh.\(id.uuidString)" }

    public func acknowledge() {
        notify_post(name)
    }

    /// CLI only. Register before opening the URL so even an empty refresh
    /// cannot finish before the listener is ready.
    public func requestAndWait(timeout: TimeInterval, send: (String) -> Void) -> Bool {
        let signal = DispatchSemaphore(value: 0)
        var token: Int32 = 0
        let result = notify_register_dispatch(name, &token, .global()) { _ in signal.signal() }
        guard result == NOTIFY_STATUS_OK else { return false }
        defer { notify_cancel(token) }
        send(urlString)
        return signal.wait(timeout: .now() + timeout) == .success
    }
}
