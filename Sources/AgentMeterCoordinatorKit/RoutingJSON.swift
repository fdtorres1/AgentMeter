import Foundation

/// The wire formats use literal ASCII strings and plain decimals, like the
/// workload request. Preflight the vocabulary and duplicate keys before the
/// typed decoder checks JSON structure and field types.
enum RoutingJSON {
    static func decode<Value: Decodable>(
        _ type: Value.Type, data: Data, fields: [String: Set<String>],
        tooLarge: RoutingPreferencesError, invalid: RoutingPreferencesError
    ) throws -> Value {
        guard data.count <= RoutingPreferences.maxInputBytes else { throw tooLarge }
        let bytes = Array(data)
        var objects: [Set<String>] = []
        var section = ""
        var depth = 0
        var index = 0
        var afterComma = false
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if isWhitespace(byte) { continue }
            switch byte {
            case 123, 91: // { [
                depth += 1
                guard depth <= 4 else { throw invalid }
                if byte == 123 { objects.append([]) }
            case 125, 93: // } ]
                guard !afterComma, depth > 0 else { throw invalid }
                depth -= 1
                if byte == 125, objects.popLast() == nil { throw invalid }
            case 34: // "
                let start = index
                while index < bytes.count, bytes[index] != 34 {
                    guard (32...126).contains(bytes[index]), bytes[index] != 92,
                          index - start < 128 else { throw invalid }
                    index += 1
                }
                guard index < bytes.count else { throw invalid }
                let token = bytes[start..<index]
                index += 1
                while index < bytes.count, isWhitespace(bytes[index]) { index += 1 }
                if index < bytes.count, bytes[index] == 58 {
                    let name = String(decoding: token, as: UTF8.self)
                    let object = objects.count - 1
                    guard object >= 0, fields[object == 0 ? "" : section]?.contains(name) == true,
                          objects[object].insert(name).inserted else { throw invalid }
                    if object == 0 { section = name }
                }
            case 45, 48...57: // minus and digits
                let start = index - 1
                while index < bytes.count, (48...57).contains(bytes[index]) || bytes[index] == 46 {
                    index += 1
                }
                guard index - start <= 16 else { throw invalid }
            case 116, 102: // true and false
                let literal = byte == 116 ? "true" : "false"
                guard bytes[(index - 1)...].starts(with: literal.utf8) else { throw invalid }
                index += literal.utf8.count - 1
            default:
                guard byte == 44 || byte == 58 else { throw invalid }
            }
            afterComma = byte == 44
        }
        guard depth == 0, objects.isEmpty,
              let decoded = try? JSONDecoder().decode(type, from: data) else { throw invalid }
        return decoded
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }
}
