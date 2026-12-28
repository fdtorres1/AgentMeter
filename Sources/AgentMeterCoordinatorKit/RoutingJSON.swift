import AgentMeterStatusKit
import Foundation

enum RoutingJSON {
    static func decode<Value: Decodable>(
        _ type: Value.Type, data: Data, fields: [String: Set<String>],
        tooLarge: RoutingPreferencesError, invalid: RoutingPreferencesError
    ) throws -> Value {
        guard data.count <= RoutingPreferences.maxInputBytes else { throw tooLarge }
        do {
            try WorkloadRequest.checkTokens(Array(data), fields: fields)
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw invalid
        }
    }
}
