import Foundation

/// Same AirPlay discovery fields as CarWithin's native receiver. Values here are public
/// service metadata; no Wi-Fi password, pairing secret or private key enters the TXT record.
public enum CarPlayBonjourAdvertisement {
    public static let serviceType = "_airplay._tcp"
    public static func record(deviceID: String, features: UInt64, identifier: String, publicKey: Data) throws -> [String: String] {
        guard deviceID.range(of: "^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$", options: .regularExpression) != nil,
              !identifier.isEmpty, publicKey.count == 32 else { throw ProtocolError.malformed("AirPlay Bonjour metadata") }
        return ["deviceid": deviceID,
            "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
            "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
            "pi": identifier, "pk": publicKey.map { String(format: "%02x", $0) }.joined()]
    }
}
