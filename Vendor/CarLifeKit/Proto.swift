// Minimal proto2 reader/writer for the CarLife handshake messages.
//
// Only the fields the CarLife handshake actually uses are interpreted: varint
// integers and length-delimited payloads. Unknown fields are skipped, never
// interpreted, which matches the reference receiver.

import Foundation

enum CarLifeProtoError: Error, Equatable {
    case malformed
}

/// Presence-aware subset of proto2; unknown fields are skipped, never interpreted.
struct CarLifeProto {
    private let integers: [Int: Int64]
    private let strings: [Int: [Data]]

    func number(_ field: Int) -> Int64? { integers[field] }

    func text(_ field: Int) -> String? {
        strings[field]?.last.flatMap { String(data: $0, encoding: .utf8) }
    }

    func messages(_ field: Int) -> [CarLifeProto] {
        (strings[field] ?? []).compactMap { try? CarLifeProto.parse($0) }
    }

    static func parse(_ bytes: Data) throws -> CarLifeProto {
        var integers: [Int: Int64] = [:]
        var strings: [Int: [Data]] = [:]
        var offset = 0
        let base = [UInt8](bytes)

        func require(_ condition: Bool) throws {
            if !condition { throw CarLifeProtoError.malformed }
        }

        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0...9 {
                try require(offset < base.count)
                let next = base[offset]
                offset += 1
                if index == 9 { try require(next <= 1) }
                value |= UInt64(next & 127) << (UInt64(index) * 7)
                if next < 128 { return value }
            }
            throw CarLifeProtoError.malformed
        }

        func skip(_ count: Int) throws {
            try require(count >= 0 && count <= base.count - offset)
            offset += count
        }

        func field(_ tag: UInt64, _ depth: Int, _ collect: Bool) throws {
            try require(depth < 32 && (tag >> 3) >= 1 && (tag >> 3) <= 536_870_911)
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                let value = try varint()
                if collect { integers[number] = Int64(bitPattern: value) }
            case 1:
                try skip(8)
            case 2:
                let length = try varint()
                try require(length <= UInt64(base.count - offset))
                let end = offset + Int(length)
                if collect {
                    strings[number, default: []].append(Data(base[offset..<end]))
                }
                offset = end
            case 3:
                while true {
                    let nested = try varint()
                    if nested & 7 == 4 {
                        try require(nested >> 3 == UInt64(number))
                        break
                    }
                    try field(nested, depth + 1, false)
                }
            case 5:
                try skip(4)
            default:
                throw CarLifeProtoError.malformed
            }
        }

        while offset < base.count { try field(try varint(), 0, true) }
        return CarLifeProto(integers: integers, strings: strings)
    }
}

/// Presence-aware proto2 writer for the handshake messages the receiver sends.
struct CarLifeProtoWriter {
    private let bytes: [UInt8]

    init(bytes: [UInt8] = []) { self.bytes = bytes }

    /// Returns a copy of `base` with `number` appended as a varint.
    private static func appending(_ number: UInt64, to base: [UInt8]) -> [UInt8] {
        var out = base
        var value = number
        while value & ~UInt64(127) != 0 {
            out.append(UInt8(value & 127) | 128)
            value >>= 7
        }
        out.append(UInt8(value))
        return out
    }

    func number(_ field: Int, _ number: Int64) -> Self {
        let tag = CarLifeProtoWriter.appending(UInt64(field) << 3, to: bytes)
        return CarLifeProtoWriter(
            bytes: CarLifeProtoWriter.appending(UInt64(bitPattern: number), to: tag)
        )
    }

    func text(_ field: Int, _ text: String) -> Self {
        data(field, Data(text.utf8))
    }

    func data(_ field: Int, _ data: Data) -> Self {
        let tag = CarLifeProtoWriter.appending((UInt64(field) << 3) | 2, to: bytes)
        let length = CarLifeProtoWriter.appending(UInt64(data.count), to: tag)
        return CarLifeProtoWriter(bytes: length + [UInt8](data))
    }

    func build() -> Data { Data(bytes) }
}
