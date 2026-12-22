// Decodes head-unit touch and key messages into normalised events.

import Foundation

enum CarLifeInputError: Error, Equatable {
    case unsupportedTouchAction(Int)
    case malformedTouch
}

enum CarLifeInput {
    /// `raw` is true for message 425998 (packed binary), false for 425985 (protobuf).
    static func touch(
        payload: Data,
        raw: Bool,
        width: Int,
        height: Int,
        previous: [CarLifeTouchContact] = []
    ) throws -> CarLifeTouchEvent {
        guard width > 0, height > 0 else { throw CarLifeInputError.malformedTouch }
        var contacts: [(id: Int, x: Int, y: Int)] = []
        let action: Int
        if raw {
            let bytes = [UInt8](payload)
            guard bytes.count >= 4, (bytes.count - 4) % 5 == 0, (bytes.count - 4) / 5 <= 10 else {
                throw CarLifeInputError.malformedTouch
            }
            action = Int(Int32(bitPattern: beUInt32(bytes, 0)))
            var cursor = 4
            while cursor + 5 <= bytes.count {
                contacts.append((Int(bytes[cursor]),
                                 Int(beUInt16(bytes, cursor + 1)),
                                 Int(beUInt16(bytes, cursor + 3))))
                cursor += 5
            }
        } else {
            let proto = try CarLifeProto.parse(payload)
            guard let value = proto.number(1) else { throw CarLifeInputError.malformedTouch }
            action = Int(value)
            let x = proto.number(2).map(Int.init)
            let y = proto.number(3).map(Int.init)
            if let x, let y {
                contacts.append((0, x, y))
            } else if action & 255 != 1, action & 255 != 3, action & 255 != 6 {
                throw CarLifeInputError.malformedTouch
            }
            let pointerX = proto.number(4).map(Int.init) ?? 0
            let pointerY = proto.number(5).map(Int.init) ?? 0
            if pointerX != 0 || pointerY != 0 { contacts.append((1, pointerX, pointerY)) }
        }

        let masked = action & 255
        guard [0, 1, 2, 3, 5, 6].contains(masked) else {
            throw CarLifeInputError.unsupportedTouchAction(masked)
        }
        let releasedIndex = masked == 6 ? (action >> 8) & 255 : -1
        let normalized: [CarLifeTouchContact] = contacts.enumerated().compactMap { index, item in
            guard (0...9).contains(item.id) else { return nil }
            return CarLifeTouchContact(
                id: item.id,
                x: min(max(Double(item.x) / Double(width), 0), 1),
                y: min(max(Double(item.y) / Double(height), 0), 1),
                pressed: masked != 1 && masked != 3 && index != releasedIndex
            )
        }
        var unique: [CarLifeTouchContact] = []
        var seen = Set<Int>()
        for contact in normalized where !seen.contains(contact.id) {
            seen.insert(contact.id)
            unique.append(contact)
        }

        let result: [CarLifeTouchContact]
        switch masked {
        case 1, 3:
            // Preserve release positions so a downstream HID layer does not release at a default spot.
            var retained: [Int: CarLifeTouchContact] = [:]
            var order: [Int] = []
            for contact in previous where retained[contact.id] == nil {
                retained[contact.id] = contact
                order.append(contact.id)
            }
            for contact in unique {
                if retained[contact.id] == nil { order.append(contact.id) }
                retained[contact.id] = contact
            }
            result = order.compactMap { retained[$0]?.withPressed(false) }
        case 6:
            var retained: [Int: CarLifeTouchContact] = [:]
            var order: [Int] = []
            for contact in previous where retained[contact.id] == nil {
                retained[contact.id] = contact
                order.append(contact.id)
            }
            for contact in unique {
                if retained[contact.id] == nil { order.append(contact.id) }
                retained[contact.id] = contact
            }
            let releasedId = contacts.indices.contains(releasedIndex)
                ? contacts[releasedIndex].id
                : (previous.indices.contains(releasedIndex) ? previous[releasedIndex].id : nil)
            result = order.compactMap { id in
                retained[id].map { $0.withPressed($0.id != releasedId) }
            }
        default:
            result = unique
        }
        return CarLifeTouchEvent(contacts: result)
    }

    static func key(payload: Data) -> CarLifeKey? {
        guard let proto = try? CarLifeProto.parse(payload) else { return nil }
        return CarLifeKey.from(androidCode: proto.number(1).map(Int.init))
    }

    private static func beUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private static func beUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }
}

private extension CarLifeTouchContact {
    func withPressed(_ value: Bool) -> CarLifeTouchContact {
        CarLifeTouchContact(id: id, x: x, y: y, pressed: value)
    }
}
