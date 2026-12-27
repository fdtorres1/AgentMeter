import Foundation

public enum StatusJSON {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encode(_ snapshot: StatusSnapshot) throws -> Data {
        var wire = snapshot
        for index in wire.providers.indices {
            wire.providers[index].subseconds = ObservationFractions(snapshot.providers[index])
        }
        return try makeEncoder().encode(wire)
    }

    public static func decode(_ data: Data) throws -> StatusSnapshot {
        var snapshot = try makeDecoder().decode(StatusSnapshot.self, from: data)
        for index in snapshot.providers.indices {
            if let fractions = snapshot.providers[index].subseconds {
                fractions.restore(&snapshot.providers[index])
                snapshot.providers[index].subseconds = nil
            }
        }
        return snapshot
    }

    public static func encodeString(_ snapshot: StatusSnapshot) throws -> String {
        let data = try encode(snapshot)
        guard let string = String(data: data, encoding: .utf8) else {
            throw StatusJSONError.invalidUTF8
        }
        return string
    }
}

public enum StatusJSONError: Error {
    case invalidUTF8
}

/// Older v1 readers require ISO dates without fractional seconds. Retain
/// subsecond ordering for sign-in checks, measurements and reset boundaries
/// so two profiles polled together do not spuriously tie after a round trip.
struct ObservationFractions: Codable, Equatable, Sendable {
    let asOf: Double?
    let observedAt: Double?
    let expiresAt: Double?
    let creditsAsOf: Double?
    let resetsAt: [Double?]?

    init?(_ provider: ProviderStatus) {
        func fraction(_ date: Date?) -> Double? {
            guard let time = date?.timeIntervalSinceReferenceDate else { return nil }
            let value = time - floor(time)
            return value > 0 ? value : nil
        }
        asOf = fraction(provider.asOf)
        observedAt = fraction(provider.codexIdentity?.observedAt)
        expiresAt = fraction(provider.codexIdentity?.expiresAt)
        creditsAsOf = fraction(provider.codexCredits?.asOf ?? provider.antigravityCredits?.asOf)
        let resets = provider.windows.map { fraction($0.resetsAt) }
        resetsAt = resets.contains(where: { $0 != nil }) ? resets : nil
        if asOf == nil && observedAt == nil && expiresAt == nil && creditsAsOf == nil && resetsAt == nil {
            return nil
        }
    }

    func restore(_ provider: inout ProviderStatus) {
        func offset(_ value: Double?) -> Double {
            guard let value, (0..<1).contains(value) else { return 0 }
            return value
        }
        provider.asOf?.addTimeInterval(offset(asOf))
        provider.codexIdentity?.observedAt.addTimeInterval(offset(observedAt))
        provider.codexIdentity?.expiresAt.addTimeInterval(offset(expiresAt))
        provider.codexCredits?.asOf.addTimeInterval(offset(creditsAsOf))
        provider.antigravityCredits?.asOf.addTimeInterval(offset(creditsAsOf))
        if let resetsAt, resetsAt.count == provider.windows.count {
            for index in provider.windows.indices {
                provider.windows[index].resetsAt?.addTimeInterval(offset(resetsAt[index]))
            }
        }
    }
}
