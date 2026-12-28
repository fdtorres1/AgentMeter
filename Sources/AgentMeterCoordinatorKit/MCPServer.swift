import AgentMeterStatusKit
import Darwin
import Foundation

/// One serial stdio connection. Only the legacy handshake has session state.
struct MCPServer {
    typealias Object = [String: Any]
    static let modern = "2026-07-28"
    static let legacy = "2025-11-25"
    static let versions = [modern, legacy]
    static let maxLineBytes = 1024 * 1024
    private static let prefix = "io.modelcontextprotocol/"
    private static let info = ["name": "agentmeter-coordinator", "version": CLIInstalledVersion.current ?? "dev"]
    private static let capabilities = ["tools": ["listChanged": false]]

    private enum LegacyState { case initial, initializing, ready }
    private var legacyState = LegacyState.initial
    private let tools: MCPTools

    init(arguments: ArraySlice<String>, snapshotURL: URL? = nil, ledgerDirectory: URL? = nil,
         now: @escaping () -> Date = Date.init) throws {
        var preferences: String?
        var policy: String?
        var args = arguments.makeIterator()
        while let flag = args.next() {
            guard let path = args.next(), !path.isEmpty, !path.hasPrefix("-") else {
                throw CoordinatorFailure.invalidArguments
            }
            switch flag {
            case "--preferences" where preferences == nil: preferences = path
            case "--quota-policy" where policy == nil: policy = path
            default: throw CoordinatorFailure.invalidArguments
            }
        }
        guard policy == nil || preferences != nil else { throw CoordinatorFailure.invalidArguments }
        tools = MCPTools(preferences: preferences, policy: policy, snapshotURL: snapshotURL,
                         ledgerDirectory: ledgerDirectory, now: now)
    }

    mutating func serve(input: FileHandle, output: FileHandle) {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var frame = Data()
        var oversized = false
        while true {
            let count = Darwin.read(input.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return } // Drop any interrupted final line.
            var start = 0
            while start < count {
                let end = buffer[start..<count].firstIndex(of: 10) ?? count
                if !oversized {
                    oversized = frame.count + end - start > Self.maxLineBytes
                    if !oversized { frame.append(contentsOf: buffer[start..<end]) }
                }
                if end < count {
                    let sent = autoreleasepool {
                        let response = oversized ? Self.failure(-32600, "Message too large") : reply(to: frame)
                        guard var response else { return true }
                        response.append(10)
                        do { try output.write(contentsOf: response); return true }
                        catch { return false } // Client closed its reader.
                    }
                    if !sent { return }
                    frame.removeAll(keepingCapacity: true)
                    oversized = false
                }
                start = end + 1
            }
        }
    }

    private static func failure(_ code: Int, _ message: String, id: Any? = nil, data: Object? = nil) -> Data? {
        var error: Object = ["code": code, "message": message]
        error["data"] = data
        var response: Object = ["jsonrpc": "2.0", "error": error]
        response["id"] = id
        return try? JSONSerialization.data(withJSONObject: response)
    }

    private static func validID(_ id: Any) -> Bool {
        if let string = id as? String {
            // Correlation tokens only. Never reflect arbitrary text, paths or controls.
            return (1...128).contains(string.utf8.count) &&
                string.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || [45, 46, 58, 95].contains($0) }
        }
        guard let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return ["i", "q", "s", "l"].contains(String(cString: number.objCType))
    }

    private static func implementation(_ value: Any?) -> Bool {
        guard let info = value as? Object else { return false }
        return info["name"] is String && info["version"] is String
    }

    mutating func reply(to frame: Data) -> Data? {
        let object: Any
        let arguments: Data?
        do {
            arguments = try JSONFrameGuard.check(frame, maxDepth: 32, capture: ["params", "arguments"])
            object = try JSONSerialization.jsonObject(with: frame, options: .fragmentsAllowed)
        } catch { return Self.failure(-32700, "Parse error") }

        guard let request = object as? Object, request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String, request["result"] == nil, request["error"] == nil else {
            return Self.failure(-32600, "Invalid request")
        }
        guard let id = request["id"] else {
            if method == "notifications/initialized", legacyState == .initializing,
               request["params"] == nil || request["params"] is Object {
                legacyState = .ready
            }
            return nil
        }
        guard Self.validID(id) else { return Self.failure(-32600, "Invalid request ID") }
        func invalid() -> Data? { Self.failure(-32602, "Invalid params", id: id) }
        guard let params = (request["params"] ?? Object()) as? Object,
              let meta = (params["_meta"] ?? Object()) as? Object else { return invalid() }
        let versionKey = Self.prefix + "protocolVersion"
        let capabilitiesKey = Self.prefix + "clientCapabilities"
        let infoKey = Self.prefix + "clientInfo"
        let modern = method == "server/discover" || meta[versionKey] != nil ||
            meta[capabilitiesKey] != nil || meta[infoKey] != nil
        if modern {
            guard let version = meta[versionKey] as? String, meta[capabilitiesKey] is Object,
                  meta[infoKey] == nil || Self.implementation(meta[infoKey]) else { return invalid() }
            if version != Self.modern {
                guard version.utf8.count == 10,
                      version.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil else { return invalid() }
                return Self.failure(-32022, "Unsupported protocol version", id: id,
                                    data: ["supported": Self.versions, "requested": version])
            }
        } else if method != "initialize" && method != "ping" && legacyState != .ready {
            return Self.failure(-32602, "Supply MCP request metadata or complete legacy initialization", id: id)
        }

        var result: Object
        do {
            switch method {
            case "initialize" where !modern:
                guard legacyState == .initial, params["protocolVersion"] is String,
                      params["capabilities"] is Object, Self.implementation(params["clientInfo"]) else { return invalid() }
                legacyState = .initializing
                result = ["protocolVersion": Self.legacy, "serverInfo": Self.info, "capabilities": Self.capabilities]
            case "server/discover":
                result = ["supportedVersions": Self.versions, "capabilities": Self.capabilities]
            case "ping":
                result = [:]
            case "tools/list":
                guard params.keys.allSatisfy({ $0 == "_meta" }) else { return invalid() }
                result = ["tools": try MCPTools.list()]
            case "tools/call":
                guard params.keys.allSatisfy({ ["_meta", "name", "arguments"].contains($0) }),
                      let name = params["name"] as? String, MCPTools.names.contains(name),
                      params["arguments"] == nil || (params["arguments"] is Object && arguments != nil)
                else { return invalid() }
                result = try tools.call(name, arguments: arguments ?? Data("{}".utf8))
            default:
                return Self.failure(-32601, "Method not found", id: id)
            }
            if modern {
                result["resultType"] = "complete"
                result["_meta"] = [Self.prefix + "serverInfo": Self.info]
            }
            let response: Object = ["jsonrpc": "2.0", "id": id, "result": result]
            let data = try JSONSerialization.data(withJSONObject: response, options: .withoutEscapingSlashes)
            guard data.count <= Self.maxLineBytes else {
                return Self.failure(-32603, "Result too large. Try a smaller queue.", id: id)
            }
            return data
        } catch {
            return Self.failure(-32603, "Unable to produce result", id: id)
        }
    }
}
