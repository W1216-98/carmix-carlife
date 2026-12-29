import Foundation

/// Incremental USB decoder. Chunks can end at any byte, including inside either header.
/// Offset-based parsing avoids indexing a Data slice as though its startIndex were zero.
final class CarLifeUSBDecoder {
    private var bytes: [UInt8] = []
    private var offset = 0
    let maxFrameBytes: Int
    let format: CarLifeWireFormat

    init(maxFrameBytes: Int = 4 * 1024 * 1024, format: CarLifeWireFormat = .standard) {
        self.maxFrameBytes = maxFrameBytes
        self.format = format
    }

    func reset() { bytes.removeAll(keepingCapacity: true); offset = 0 }

    func append(_ data: Data) throws -> [CarLifeMessage] {
        bytes.append(contentsOf: data)
        var messages: [CarLifeMessage] = []
        defer {
            if offset > 0 { bytes.removeFirst(offset); offset = 0 }
        }
        if format == .externalAccessory { return try appendAccessory() }
        while bytes.count - offset >= 8 {
            let channel = Int(u32(offset))
            let total = Int(u32(offset + 4))
            let header = try CarLifeFraming.headerSize(channel: channel)
            guard total >= header, total <= maxFrameBytes else {
                throw CarLifeFramingError.invalidPayloadLength
            }
            // Validate the inner length as soon as the inner header is available.
            guard bytes.count - offset >= 8 + header else { break }
            let inner = offset + 8
            let length = header == 8
                ? Int(bytes[inner]) << 8 | Int(bytes[inner + 1])
                : Int(u32(inner))
            guard length == total - header else { throw CarLifeFramingError.usbLengthMismatch }
            guard bytes.count - offset >= 8 + total else { break }
            let id = Int(Int32(bitPattern: u32(inner + header - 4)))
            messages.append(CarLifeMessage(
                channel: channel, id: id,
                payload: Data(bytes[(inner + header)..<(inner + total)]),
                timestamp: header == 12 ? u32(inner + 4) : 0
            ))
            offset += 8 + total
        }
        return messages
    }

    /// EA control/input headers end with [u16 scope][u16 command]. Their earlier
    /// u16 field is packet metadata, NOT a second copy of the outer channel id.
    /// The build-142 constructor/encoder proof is in artifacts/v0.9.1/control-init.asm.
    private func appendAccessory() throws -> [CarLifeMessage] {
        var messages: [CarLifeMessage] = []
        while bytes.count - offset >= 8 {
            let channel = Int(u32(offset))
            let total = Int(u32(offset + 4))
            let header = try CarLifeFraming.headerSize(channel: channel)
            guard total >= header, total <= maxFrameBytes else {
                throw CarLifeFramingError.invalidPayloadLength
            }
            guard bytes.count - offset >= 8 + header else { break }
            let inner = offset + 8
            let length = header == 8
                ? Int(bytes[inner]) << 8 | Int(bytes[inner + 1])
                : Int(u32(inner))
            guard length == total - header else { throw CarLifeFramingError.usbLengthMismatch }
            guard bytes.count - offset >= 8 + total else { break }
            // Do not confuse the scope or packet type with the multiplexed outer lane.
            let raw = Int(bytes[inner + header - 2]) << 8 | Int(bytes[inner + header - 1])
            let controlChannel = header == 8
                ? Int(bytes[inner + 4]) << 8 | Int(bytes[inner + 5]) : nil
            let controlSubtype = header == 8
                ? Int(bytes[inner + 2]) << 8 | Int(bytes[inner + 3]) : nil
            messages.append(CarLifeMessage(channel: channel, id: channel << 16 | raw,
                payload: Data(bytes[(inner + header)..<(inner + total)]),
                controlChannel: controlChannel, controlSubtype: controlSubtype,
                timestamp: header == 12 ? u32(inner + 4) : 0))
            offset += 8 + total
        }
        return messages
    }

    private func u32(_ p: Int) -> UInt32 {
        UInt32(bytes[p]) << 24 | UInt32(bytes[p + 1]) << 16
            | UInt32(bytes[p + 2]) << 8 | UInt32(bytes[p + 3])
    }
}

protocol CarLifeByteOutput: AnyObject {
    var hasSpaceAvailable: Bool { get }
    func write(_ buffer: UnsafePointer<UInt8>, maxLength: Int) -> Int
}

extension OutputStream: CarLifeByteOutput {}

enum CarLifeOutputError: Error { case writeFailed, invalidWriteCount }

/// Run-loop-owned, bounded output queue. Never waits for space: the next stream event resumes
/// the partially written packet. Completion means every byte of that packet was written.
final class CarLifeOutputQueue {
    private struct Packet {
        var chunks: [Data]
        var chunk = 0
        var offset = 0
        var completion: (() -> Void)?
        var video = false
        var audio = false
    }
    private var packets: [Packet] = []
    private(set) var pendingBytes = 0
    private(set) var pendingAudioBytes = 0
    private(set) var writtenPackets: Int64 = 0
    private(set) var writtenBytes: Int64 = 0
    var isEmpty: Bool { packets.isEmpty }
    let limitBytes: Int
    let format: CarLifeWireFormat

    init(limitBytes: Int = 2 * 1024 * 1024, format: CarLifeWireFormat = .standard) {
        self.limitBytes = limitBytes
        self.format = format
    }

    func reset() {
        packets.removeAll(); pendingBytes = 0; pendingAudioBytes = 0
        writtenPackets = 0; writtenBytes = 0
    }

    @discardableResult
    func enqueue(_ message: CarLifeMessage, completion: (() -> Void)? = nil) throws -> Bool {
        let chunks = format == .externalAccessory
            ? [try CarLifeEAFraming.encode(message)]
            : try CarLifeFraming.usbChunks(message)
        let size = chunks.reduce(0) { $0 + $1.count }
        // EA video is droppable (build142 append calls write(droppable:true)). Preserve a
        // small control reserve so a slow display cannot starve handshake/keepalive/navigation.
        // The standard TCP/Android queue contract is deliberately unchanged.
        let video = format == .externalAccessory && message.channel == 2 && message.id == 131073
        let audio = format == .externalAccessory && message.id == 0x30006
        let reserve = video ? min(64 * 1024, max(0, limitBytes / 8)) : 0
        guard size <= limitBytes - reserve - pendingBytes else { return false }
        if audio, size > min(32 * 1024 - pendingAudioBytes, limitBytes - 16 * 1024 - pendingBytes) { return false }
        let packet = Packet(chunks: chunks, completion: completion, video: video, audio: audio)
        if format == .externalAccessory, !video {
            // Prioritise controls between complete frames, never inside a partially written AU.
            var index = packets.first.map { $0.offset > 0 || $0.chunk > 0 } == true ? 1 : 0
            while index < packets.count, !packets[index].video && (audio || !packets[index].audio) { index += 1 }
            packets.insert(packet, at: index)
        } else { packets.append(packet) }
        pendingBytes += size
        if audio { pendingAudioBytes += size }
        return true
    }

    /// A new recovery IDR supersedes queued-but-not-started video. Keep any partial packet
    /// and every control packet intact, so stale video cannot delay touch/nav for seconds.
    @discardableResult
    func discardUnstartedVideo() -> Int {
        var removed = 0
        packets.removeAll { packet in
            guard packet.video, packet.chunk == 0, packet.offset == 0 else { return false }
            pendingBytes -= packet.chunks.reduce(0) { $0 + $1.count }
            removed += 1
            return true
        }
        return removed
    }

    /// One event drains a bounded number of chunks, leaving time for input, ticks and Stop.
    ///
    /// A chunk is never split across writes. The head unit reads the 8-byte AOA outer header
    /// with one `bulkTransfer(mEpIn, head, 8, 0)` and treats a short read as fatal:
    /// AOAHostSetup.java:352-356 throws on `dataLen != len`, and AOAConnectManager.java:266-290
    /// then breaks its read thread, which has no reconnect. Splitting the header across
    /// transfers therefore kills the receiver permanently and presents as the head unit
    /// resending HU_VERSION forever. `CarLifeFraming.usbChunks` already makes chunk 0 the
    /// 8-byte outer header and the rest the body, so writing each chunk whole reproduces the
    /// reference two-transfer contract (aoa.c:631-657).
    @discardableResult
    func drain(to output: CarLifeByteOutput, maxChunks: Int = 4) throws -> Int {
        var sent = 0
        var chunks = 0
        while !packets.isEmpty, chunks < maxChunks, output.hasSpaceAvailable {
            let chunk = packets[0].chunks[packets[0].chunk]
            // Finish the current chunk before advancing. A short write resumes the same chunk,
            // so the outer header never reaches the wire as a partial transfer.
            while packets[0].offset < chunk.count {
                // build142 writes at most 8192 bytes at once. EA is a byte stream: resume
                // the saved offset next turn, never monopolise the loop with a large IDR
                // or discard a packet's partially written prefix.
                let remaining = format == .externalAccessory
                    ? min(8192, chunk.count - packets[0].offset)
                    : chunk.count - packets[0].offset
                let count = chunk.withUnsafeBytes { raw in
                    output.write(raw.bindMemory(to: UInt8.self).baseAddress! + packets[0].offset,
                                 maxLength: remaining)
                }
                guard count >= 0 else { throw CarLifeOutputError.writeFailed }
                guard count <= remaining else { throw CarLifeOutputError.invalidWriteCount }
                if count == 0 { break }
                packets[0].offset += count
                pendingBytes -= count
                if packets[0].audio { pendingAudioBytes -= count }
                sent += count
                writtenBytes += Int64(count)
                if format == .externalAccessory { break }
            }
            guard packets[0].offset == chunk.count else { break }
            chunks += 1
            packets[0].chunk += 1
            packets[0].offset = 0
            // The head unit reads the 8-byte outer header with its own
            // `bulkTransferIn(msgHead, 8)` and the body with a second transfer
            // (AOAConnectManager.java:271-289). A short header read is fatal there: it breaks a
            // read thread that has no reconnect. iOS does not promise that two OutputStream
            // writes stay two USB transfers, so the boundary between the header chunk and the
            // body chunk is held open here until the stream reports space again. That turns the
            // header into its own completed transfer whenever the transport allows it, instead
            // of coalescing header+body into one transfer the receiver would misread.
            if packets[0].chunk == 1, packets[0].chunks.count > 1, Self.holdChunkBoundary {
                break
            }
            if packets[0].chunk == packets[0].chunks.count {
                writtenPackets += 1
                let completed = packets.removeFirst().completion
                completed?()
            }
        }
        return sent
    }

    /// Set false by the host replay harness, which feeds one byte at a time and has no USB
    /// transfer boundary to preserve.
    static var holdChunkBoundary = true
}

/// v2.0.6：视频在飞帧上限从 2 放宽到 8。
///
/// 参考 CarMode 那份日志（2026-12-28 17:16）里，视频拥塞的处理是
/// 「Video delivery queue overflow; waiting for a video keyframe」——
/// 队列允许加深、溢出才丢，丢了立刻向 iPhone 要 IDR，画面「跳一下继续往前」。
/// 我们原来只放 2 帧在飞：30fps 下平均每帧只有 66ms 写完的余量，Wi-Fi 一慢就每两帧丢一帧，
/// 车机看到的画面是「一顿一顿」，而且丢帧频率高到关键帧来不及补。
/// 现在放宽到 8 帧（约 266ms 余量），溢出仍按原策略丢到关键帧为止。
final class CarLifeVideoGate {
    static let maxPending = 8
    private let lock = NSLock()
    private var pending = 0
    private var needsKeyframe = false
    func submit(keyframe: Bool) -> (accepted: Bool, requestKeyframe: Bool) {
        lock.lock(); defer { lock.unlock() }
        if pending >= Self.maxPending {
            let request = !needsKeyframe
            needsKeyframe = true
            return (false, request)
        }
        if needsKeyframe, !keyframe { return (false, false) }
        if keyframe { needsKeyframe = false }
        pending += 1
        return (true, false)
    }
    func complete() { lock.lock(); pending = max(0, pending - 1); lock.unlock() }
    func reset() { lock.lock(); pending = 0; needsKeyframe = false; lock.unlock() }
}
