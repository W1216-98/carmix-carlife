import Foundation

struct CarLifeReceiverFeature: Equatable {
    let key: String
    let value: Int64
}

enum CarLifeReceiverFeatures {
    /// Original HU_FEATURE_CONFIG_RESPONSE (0x18052) schema: repeated field 2, key=1/value=2.
    /// An absent feature is not proof that an OEM cluster cannot display it.
    static func parse(_ data: Data) throws -> [CarLifeReceiverFeature] {
        let proto = try CarLifeProto.parse(data)
        var values: [String: Int64] = [:]
        for entry in proto.messages(2).prefix(64) {
            guard let key = entry.text(1), !key.isEmpty, key.utf8.count <= 128,
                  key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  let value = entry.number(2) else { continue }
            values[key] = value
        }
        return values.keys.sorted().map { CarLifeReceiverFeature(key: $0, value: values[$0]!) }
    }
}
