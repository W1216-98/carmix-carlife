import Foundation

/// Per-link choice: an EA session must never change the encoding of live TCP links.
enum CarLifeWireFormat { case standard, externalAccessory }

/// iPhone EA packets, reconstructed from the supplied build-142 executable.
/// Control.init (0x1002775d4) packs channel at bits 0, subtype at 16, command at 32.
/// Control.encode (0x100276924) therefore writes length/channel/subtype/command,
/// NOT length/channel/command/subtype as incorrectly assumed in 0.9.0.
/// Here `packetType` names that inner channel field to distinguish it from the outer lane.
enum CarLifeEAFraming {
    static func encode(_ message: CarLifeMessage) throws -> Data {
        let header = try CarLifeFraming.headerSize(channel: message.channel)
        guard message.payload.count <= CarLifeFraming.maxMessageBytes - header else {
            throw CarLifeFramingError.invalidPayloadLength
        }
        var inner = Data()
        if header == 8 {
            guard message.payload.count <= 65535 else { throw CarLifeFramingError.invalidPayloadLength }
            append16(UInt16(message.payload.count), to: &inner)
            // Build-142 handle()/tick() call sites: MATCH, MD_AUTHEN_RESULT and progress use 2;
            // FEATURE_CONFIG uses 1; device info, foreground and subscription ACK use 3.
            let legacySubtype: UInt16
            switch message.id {
            case 0x10002, 0x1004b, 0x10036: legacySubtype = 2
            case 0x10051: legacySubtype = 1
            default: legacySubtype = 3
            }
            // Control.encode: BE16(length) BE16(subtype) BE16(channel) BE16(command).
            // The audio startup sequence uses channel 3 / subtype 0 even though the
            // 16-bit command is 0x001B, 0x0026 or 0x0035. Legacy messages keep the
            // channel encoded in the high half of `id`.
            append16(message.controlSubtype.map(UInt16.init) ?? legacySubtype, to: &inner)
            append16(message.controlChannel.map(UInt16.init)
                ?? UInt16(truncatingIfNeeded: message.id >> 16), to: &inner)
            append16(UInt16(truncatingIfNeeded: message.id), to: &inner)
        } else {
            // Media.encode (0x100276b0c): u32 length, two zero u16s, channel, flag.
            // Thus an H.264 packet remains 12 bytes + payload, with no 64 KiB limit.
            // Audio.encode (0x100276d10) reuses the second u32 as a millisecond clock.
            append32(UInt32(message.payload.count), to: &inner)
            append32(message.timestamp, to: &inner)
            append16(UInt16(message.channel), to: &inner)
            append16(UInt16(truncatingIfNeeded: message.id), to: &inner)
        }
        var packet = Data()
        packet.reserveCapacity(8 + inner.count + message.payload.count)
        append32(UInt32(message.channel), to: &packet)
        append32(UInt32(inner.count + message.payload.count), to: &packet)
        packet.append(inner)
        packet.append(message.payload)
        // The EA stream writer queues a complete frame. The Android AOA bulk-transfer
        // boundary workaround does not apply to iPhone's EASession byte stream.
        return packet
    }

    private static func append16(_ n: UInt16, to data: inout Data) {
        data.append(contentsOf: [UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])
    }
    private static func append32(_ n: UInt32, to data: inout Data) {
        data.append(contentsOf: [UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16),
            UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])
    }
}
