// CarLife wire framing, independent of transport and video.

import Foundation

struct CarLifeMessage {
    let channel: Int
    let id: Int
    let payload: Data
    /// Build-142 separates the EA outer lane (always 1 for Control) from the control
    /// message's own channel field. `nil` keeps the pre-0.9.6 encoding, where the high
    /// 16 bits of `id` were written into that field.
    var controlChannel: Int? = nil
    /// Build-142 writes a per-message subtype. `nil` keeps the legacy packet-type table.
    var controlSubtype: Int? = nil
    /// Audio frames carry a millisecond timestamp in the second u32 of the 12-byte header.
    /// Video frames leave it zero.
    var timestamp: UInt32 = 0
}

enum CarLifeFramingError: Error, Equatable {
    case invalidChannel(Int)
    case invalidPayloadLength
    case truncatedHeader
    case truncatedPayload
    case usbLengthMismatch
}

enum CarLifeFraming {
    static let maxMessageBytes = 67_108_864

    /// Channel 1 (control) and 6 use a 16-bit length; every other channel uses 32 bits.
    static func headerSize(channel: Int) throws -> Int {
        guard (1...7).contains(channel) else { throw CarLifeFramingError.invalidChannel(channel) }
        return (channel == 1 || channel == 6) ? 8 : 12
    }

    static func encode(_ message: CarLifeMessage) throws -> Data {
        let header = try headerSize(channel: message.channel)
        guard message.payload.count <= maxMessageBytes - header else {
            throw CarLifeFramingError.invalidPayloadLength
        }
        if header == 8 {
            guard message.payload.count <= 65535 else {
                throw CarLifeFramingError.invalidPayloadLength
            }
        }
        var out = Data()
        out.reserveCapacity(header + message.payload.count)
        if header == 8 {
            out.append(contentsOf: be16(UInt16(message.payload.count)))
            out.append(contentsOf: be16(0))
        } else {
            out.append(contentsOf: be32(UInt32(message.payload.count)))
            out.append(contentsOf: be32(0))
        }
        out.append(contentsOf: be32(UInt32(bitPattern: Int32(message.id))))
        out.append(message.payload)
        return out
    }

    /// CarLife's outer USB header is a separate write; the inner frame follows in 16 KiB pieces.
    static func usbChunks(_ message: CarLifeMessage) throws -> [Data] {
        let body = try encode(message)
        var chunks = [Data(be32(UInt32(message.channel)) + be32(UInt32(body.count)))]
        for offset in stride(from: 0, to: body.count, by: 16_384) {
            chunks.append(body.subdata(in: offset..<min(offset + 16_384, body.count)))
        }
        return chunks
    }

    /// Reads one message from `input`; returns nil on a clean EOF before any header byte.
    static func read(_ input: CarLifeInputStream, channel: Int) throws -> CarLifeMessage? {
        let size = try headerSize(channel: channel)
        guard let header = try exact(input, size, allowEOF: true) else { return nil }
        let bytes = [UInt8](header)
        let length: Int
        var cursor = 0
        if size == 8 {
            length = Int(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
            cursor = 4
        } else {
            length = Int(beUInt32(bytes, 0))
            cursor = 8
        }
        let id = Int(Int32(bitPattern: beUInt32(bytes, cursor)))
        guard length >= 0 && length <= maxMessageBytes - size else {
            throw CarLifeFramingError.invalidPayloadLength
        }
        guard let payload = try exact(input, length, allowEOF: false) else { return nil }
        return CarLifeMessage(channel: channel, id: id, payload: payload,
            timestamp: size == 12 ? beUInt32(bytes, 4) : 0)
    }

    /// USB carries an outer channel + total-length header before the normal frame.
    static func readUsb(_ input: CarLifeInputStream) throws -> CarLifeMessage? {
        guard let outer = try exact(input, 8, allowEOF: true) else { return nil }
        let outerBytes = [UInt8](outer)
        let channel = Int(Int32(bitPattern: beUInt32(outerBytes, 0)))
        let total = Int(Int32(bitPattern: beUInt32(outerBytes, 4)))
        let size = try headerSize(channel: channel)
        guard total >= size && total <= maxMessageBytes else {
            throw CarLifeFramingError.invalidPayloadLength
        }
        guard let header = try exact(input, size, allowEOF: false) else { return nil }
        let bytes = [UInt8](header)
        let payloadLength: Int
        var cursor = 0
        if size == 8 {
            payloadLength = Int(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
            cursor = 4
        } else {
            payloadLength = Int(beUInt32(bytes, 0))
            cursor = 8
        }
        let id = Int(Int32(bitPattern: beUInt32(bytes, cursor)))
        guard payloadLength == total - size else { throw CarLifeFramingError.usbLengthMismatch }
        guard let payload = try exact(input, payloadLength, allowEOF: false) else { return nil }
        return CarLifeMessage(channel: channel, id: id, payload: payload,
            timestamp: size == 12 ? beUInt32(bytes, 4) : 0)
    }

    private static func exact(
        _ input: CarLifeInputStream,
        _ count: Int,
        allowEOF: Bool
    ) throws -> Data? {
        if count == 0 { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let read = try input.read(&buffer, offset: offset, count: count - offset)
            if read <= 0 {
                if offset == 0 && allowEOF { return nil }
                throw offset == 0 ? CarLifeFramingError.truncatedHeader
                    : CarLifeFramingError.truncatedPayload
            }
            offset += read
        }
        return Data(buffer)
    }

    private static func be16(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    private static func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff),
         UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    private static func beUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }
}

/// Blocking byte source used by the framing layer.
protocol CarLifeInputStream: AnyObject {
    func read(_ buffer: inout [UInt8], offset: Int, count: Int) throws -> Int
}
