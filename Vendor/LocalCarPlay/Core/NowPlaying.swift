import Foundation

/// iAP2 schema cross-checked with upstream LIVI/Redline messages.cpp: media group 0,
/// title=1, durationMs=4, album=6, artist=12; playback group 1, state=0, elapsedMs=1, app=7.
/// No standard timed-lyric field is assumed. Partial updates preserve absent values.
public struct IAP2NowPlayingState: Equatable {
    public private(set) var title = "", artist = "", album = "", app = "", identifier = ""
    public private(set) var durationMS: UInt32 = 0, elapsedMS: UInt32 = 0
    public private(set) var playbackState: UInt8?
    public private(set) var updates = 0
    public init() {}
    public mutating func apply(_ parameters: [IAP2Parameter]) throws {
        var next = self
        func text(_ d: Data) throws -> String {
            guard d.count <= 4096, let value = String(data: d.prefix(while: { $0 != 0 }), encoding: .utf8) else { throw ProtocolError.malformed("NowPlaying string") }
            return value
        }
        func u32(_ d: Data) throws -> UInt32 {
            guard d.count == 4 else { throw ProtocolError.malformed("NowPlaying uint32") }; return d.be32(0)
        }
        for group in parameters where group.id == 0 {
            let fields = try IAP2Parameter.parse(group.value)
            if let id = fields.first(where: { $0.id == 0 }) {
                guard id.value.count == 8 else { throw ProtocolError.malformed("NowPlaying persistent ID") }
                let value = id.value.map { String(format: "%02x", $0) }.joined()
                if !next.identifier.isEmpty && next.identifier != value {
                    next.title = ""; next.artist = ""; next.album = ""; next.durationMS = 0; next.elapsedMS = 0
                }
                next.identifier = value
            }
            for p in fields {
                switch p.id {
                case 1: next.title = try text(p.value)
                case 4: next.durationMS = try u32(p.value)
                case 6: next.album = try text(p.value)
                case 12: next.artist = try text(p.value)
                default: break
                }
            }
        }
        for group in parameters where group.id == 1 {
            for p in try IAP2Parameter.parse(group.value) {
                switch p.id {
                case 0: guard p.value.count == 1 else { throw ProtocolError.malformed("NowPlaying status") }; next.playbackState = p.value.first
                case 1: next.elapsedMS = try u32(p.value)
                case 7: next.app = try text(p.value)
                default: break
                }
            }
        }
        next.updates += 1; self = next
    }
    public static func subscription() throws -> IAP2Message {
        func group(_ id: UInt16, _ fields: [UInt16]) throws -> IAP2Parameter {
            IAP2Parameter(id: id, value: try fields.reduce(into: Data()) { $0.append(try IAP2Parameter(id: $1, value: Data()).encoded()) })
        }
        return IAP2Message(id: 0x5000, parameters: [try group(0, [0,1,4,6,12]), try group(1, [0,1,7])])
    }
}
