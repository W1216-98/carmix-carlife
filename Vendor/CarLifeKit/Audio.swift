import Foundation

enum CarLifeAudioRoute: String, CaseIterable {
    /// 参考同类车载 App 的三条音源，底层只有两种：走车机蓝牙 A2DP，或走 CarLife 的 PCM 通道。
    case bluetooth      // 原厂蓝牙：车机音源选蓝牙，iPhone 连车机蓝牙，音乐根本不进 CarLife
    case usbPCM         // USB PCM：车机音源选 USB，PCM 走 CarLife 第 3 条音频道
    case carPlay        // CarPlay 车载：车机音源选手机图标，PCM 同样走 CarLife 第 3 条音频道

    var title: String {
        switch self {
        case .bluetooth: return "原厂蓝牙"
        case .usbPCM: return "USB PCM"
        case .carPlay: return "CarPlay 车载"
        }
    }
    var badge: String {
        switch self {
        case .bluetooth: return "无线"
        case .usbPCM: return "推荐"
        case .carPlay: return "稳定"
        }
    }
    var detail: String {
        switch self {
        case .bluetooth: return "车机选蓝牙 + 手机蓝牙"
        case .usbPCM: return "车机选 USB + Playback Inactive"
        case .carPlay: return "车机选手机图标 + CarPlay 车载"
        }
    }
    /// 车机那边应该把音源切成什么，用于「当前音源」面板。
    var carHeadUnitSource: String {
        switch self {
        case .bluetooth: return "蓝牙"
        case .usbPCM: return "USB"
        case .carPlay: return "CarPlay 车载"
        }
    }
    var explanation: String {
        switch self {
        case .bluetooth:
            return "车机音源选蓝牙，手机连车机蓝牙，音乐不经过 CarLife；CarLife 只负责画面、触控和歌词。App 会重新激活车机蓝牙路由，请别在控制中心选 CarPlay 车载。"
        case .usbPCM:
            return "车机音源选 USB，CarPlay 的音频在手机上解成 PCM，逐包送进 CarLife 第 3 条音频道，声音更稳但要求链路别丢包。"
        case .carPlay:
            return "车机音源选手机图标 / CarPlay 车载，PCM 同样走 CarLife 第 3 条音频道，有线无线都能送。"
        }
    }
    /// 是否要把声音塞进 CarLife 的 PCM 通道（第 3 条音频道）。
    var usesCarLifeAudio: Bool { self != .bluetooth }
    /// 是否向 CarPlay 要音轨。原厂蓝牙要不到也不能要：一要 iOS 就把音乐扣在 CarPlay 里。
    var requestsCarPlayAudio: Bool { self != .bluetooth }
    var icon: String {
        switch self {
        case .bluetooth: return "dot.radiowaves.left.and.right"
        case .usbPCM: return "cable.connector"
        case .carPlay: return "car.fill"
        }
    }
    /// 旧版本存的是 auto/bluetooth/usbPCM/speaker/phone/interconnect。
    static func decode(_ raw: String?) -> CarLifeAudioRoute {
        switch raw {
        case "usbPCM", "interconnect": return .usbPCM
        case "carPlay", "carPlayOnboard": return .carPlay
        default: return .bluetooth
        }
    }
}

/// Build-142 opens exactly one wired music lane: channel 3, 48 kHz, two channels,
/// signed 16-bit little-endian, 4096-byte chunks (1024 frames / ~21.3 ms).
/// Navigation prompts and voice are mixed into the same PCM stream by the phone.
enum CarLifeAudioLane: Int, CaseIterable {
    case music = 3
    var rate: Int { 48_000 }
    var channels: Int { 2 }
    var initID: Int { rawValue << 16 | 1 }
    var dataID: Int { rawValue << 16 | 6 }
    var stopID: Int { rawValue << 16 | 2 }
    var packetBytes: Int { 4096 }
    var frameBytes: Int { 4 }
    var packetFrames: Int { packetBytes / frameBytes }
    static func classify(type: Int, audioType: String) -> Self { .music }
    var initialization: Data {
        CarLifeProtoWriter().number(1, Int64(rate)).number(2, Int64(channels))
            .number(3, 16).build()
    }
}

struct CarLifeMediaMetadata: Equatable {
    var source = "", title = "", artist = "", album = "", identifier = ""
    /// CarLife's field 6 is seconds; the iAP2 source is milliseconds.
    var durationMS: UInt32 = 0
    func encoded() -> Data {
        CarLifeProtoWriter().text(1, String(source.prefix(128))).text(2, String(title.prefix(512)))
            .text(3, String(artist.prefix(256))).text(4, String(album.prefix(256))).data(5, Data())
            .number(6, Int64(durationMS / 1000)).number(7, 0)
            .text(8, String(identifier.prefix(128))).number(9, 0).build()
    }
}

/// The head unit draws CarLife's `title` at a fixed width and does not marquee it. 汽水音乐
/// publishes the current lyric line as the Now Playing title, so sliding that title through
/// a fixed-width window produces the same visible scroll as the Bluetooth media card without
/// inventing lyric text or scraping a lyric service.
struct CarLifeLyricMarquee: Equatable {
    static let defaultWidth = 10
    static let defaultInterval: TimeInterval = 0.35

    private let characters: [Character]
    let width: Int
    private(set) var start = 0

    init(_ text: String, width: Int = defaultWidth) {
        let cleaned = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        characters = Array(cleaned)
        self.width = max(1, width)
    }

    var maxStart: Int { max(0, characters.count - width) }

    var current: String {
        guard !characters.isEmpty else { return "" }
        let end = min(characters.count, start + width)
        return String(characters[start..<end])
    }

    mutating func advance() {
        start = start < maxStart ? start + 1 : 0
    }
}

/// Time-aligned mixer for the single wired PCM lane. Inputs are Int16 little-endian,
/// 48 kHz, stereo and interleaved. Complete 4096-byte packets are emitted in order;
/// the accumulator never grows without bound if a stream stalls.
struct CarLifePCMAccumulator {
    static let sampleRate = 48_000
    static let channels = 2
    static let packetFrames = 1024
    private(set) var baseFrame: Int64 = 0
    private var samples: [Int32] = []

    mutating func reset() {
        baseFrame = 0
        samples.removeAll(keepingCapacity: true)
    }

    /// Adds `data` at `frame` (48 kHz frames since the first buffer). A negative or
    /// already-drained position is dropped rather than replayed out of order.
    mutating func add(_ data: Data, atFrame frame: Int64, boost: Bool = false) {
        let frames = data.count / 4
        guard frames > 0 else { return }
        if samples.isEmpty { baseFrame = frame }
        var start = frame - baseFrame
        if start > Int64(Self.sampleRate * 2) {
            samples.removeAll(keepingCapacity: true)
            baseFrame = frame
            start = 0
        }
        guard start + Int64(frames) > 0 else { return }
        if start < 0 { return }
        let needed = Int(start + Int64(frames)) * 2
        if samples.count < needed { samples.append(contentsOf: repeatElement(0, count: needed - samples.count)) }
        // Two seconds is already far beyond the output queue's 32 KiB audio budget.
        if samples.count > Self.sampleRate * 2 * Self.channels {
            let dropFrames = samples.count / 2 - Self.sampleRate * Self.channels
            samples.removeFirst(dropFrames * 2)
            baseFrame += Int64(dropFrames)
        }
        let offset = Int(start) * 2
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in 0..<frames {
                for channel in 0..<Self.channels {
                    let p = index * 4 + channel * 2
                    let value = Int32(Int16(bitPattern: UInt16(bytes[p]) | UInt16(bytes[p + 1]) << 8))
                    let scaled = boost ? max(-26_000, min(26_000, value * 2)) : value
                    let at = offset + index * 2 + channel
                    samples[at] = max(-32_768, min(32_767, samples[at] + scaled))
                }
            }
        }
    }

    /// Emits every complete packet and reports the 48 kHz start frame of each one.
    mutating func drain() -> [(Data, Int64)] {
        var out: [(Data, Int64)] = []
        let packetSamples = Self.packetFrames * Self.channels
        while samples.count >= packetSamples {
            var data = Data(capacity: packetSamples * 2)
            for index in 0..<packetSamples {
                let value = Int16(max(-32_768, min(32_767, samples[index])))
                let bits = UInt16(bitPattern: value)
                data.append(UInt8(bits & 0xff))
                data.append(UInt8(bits >> 8))
            }
            out.append((data, baseFrame))
            samples.removeFirst(packetSamples)
            baseFrame += Int64(Self.packetFrames)
        }
        return out
    }

    /// Pads the final partial packet with silence so the head unit never receives a
    /// short PCM block, matching build-142's finish path.
    mutating func finish() -> (Data, Int64)? {
        let packetSamples = Self.packetFrames * Self.channels
        guard !samples.isEmpty else { return nil }
        let start = baseFrame
        if samples.count < packetSamples {
            samples.append(contentsOf: repeatElement(0, count: packetSamples - samples.count))
        }
        var data = Data(capacity: packetSamples * 2)
        for index in 0..<packetSamples {
            let value = Int16(max(-32_768, min(32_767, samples[index])))
            let bits = UInt16(bitPattern: value)
            data.append(UInt8(bits & 0xff))
            data.append(UInt8(bits >> 8))
        }
        samples.removeAll(keepingCapacity: true)
        baseFrame += Int64(Self.packetFrames)
        return (data, start)
    }
}
