import AVFoundation
import Foundation

struct CarPlayPCMDescriptor {
    let id: UUID
    let type: Int
    let audioType: String
}

/// Converts every CarPlay audio stream to build-142's single wired format
/// (48 kHz, 2 channels, Int16 interleaved), mixes them on the host clock and
/// emits 4096-byte packets. The Bluetooth route never constructs this bridge.
final class CarLifeUSBAudioBridge {
    private final class Stream {
        let descriptor: CarPlayPCMDescriptor
        let converter: AVAudioConverter?
        let output: AVAudioFormat
        var ended = false
        var lastAt: Double = 0
        init(_ descriptor: CarPlayPCMDescriptor, input: AVAudioFormat) throws {
            self.descriptor = descriptor
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                sampleRate: Double(CarLifePCMAccumulator.sampleRate),
                channels: AVAudioChannelCount(CarLifePCMAccumulator.channels),
                interleaved: true) else { throw ProtocolError.malformed("USB PCM format") }
            output = format
            converter = input == format ? nil : AVAudioConverter(from: input, to: format)
            if input != format && converter == nil { throw ProtocolError.malformed("USB PCM converter") }
        }
    }

    private let queue = DispatchQueue(label: "xingge.usb.pcm", qos: .userInitiated)
    private let lock = NSLock()
    private var epoch: UUID?
    private var pending = 0
    private var streams: [UUID: Stream] = [:]
    private var ended: Set<UUID> = []
    private var mixer = CarLifePCMAccumulator()
    private var startMicros: UInt64?
    /// CarMix 改：PCM 按「累计帧」定位，不按 RTP 时间戳算。
    /// 批量解码后一个 7168 帧的块带的是它末尾的时间戳，换算成帧位置会比上一块末尾还早，
    /// 累加器把整块当“过期”扔掉，听感就是一顿一顿。累计帧永远接在上一块后面，不会重叠也不会丢。
    private var nextFrame: Int64 = 0
    private var timer: DispatchSourceTimer?
    private var sink: ((CarLifeAudioLane, Data?, UInt32) -> Void)?
    var onLog: ((String) -> Void)?

    func setSink(_ sink: ((CarLifeAudioLane, Data?, UInt32) -> Void)?) {
        queue.async { self.sink = sink }
    }

    func begin(_ id: UUID) {
        lock.lock(); epoch = id; lock.unlock()
        queue.async {
            self.clear()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.2, repeating: 0.2, leeway: .milliseconds(30))
            timer.setEventHandler { [weak self] in self?.expireIdle() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        lock.lock(); epoch = nil; lock.unlock()
        queue.async { self.clear() }
    }

    private func clear() {
        if let packet = mixer.finish() { emit([packet]) }
        mixer.reset()
        streams.removeAll(); ended.removeAll(); startMicros = nil; nextFrame = 0
        timer?.setEventHandler {}
        timer?.cancel(); timer = nil
        if !streams.isEmpty || sink != nil { sink?(.music, nil, 0) }
    }

    func append(_ descriptor: CarPlayPCMDescriptor, _ buffer: AVAudioPCMBuffer,
                timestampMicros: UInt64, epoch: UUID) {
        lock.lock(); guard self.epoch == epoch, pending < 6 else { lock.unlock(); return }
        pending += 1; lock.unlock()
        queue.async {
            defer { self.lock.lock(); self.pending -= 1; self.lock.unlock() }
            self.lock.lock(); let current = self.epoch == epoch; self.lock.unlock()
            guard current, !self.ended.contains(descriptor.id) else { return }
            do {
                let stream: Stream
                if let existing = self.streams[descriptor.id] {
                    stream = existing
                } else {
                    stream = try Stream(descriptor, input: buffer.format)
                    self.streams[descriptor.id] = stream
                    self.onLog?("usb_audio_stream type=\(descriptor.type) input=\(buffer.format.sampleRate)/\(buffer.format.channelCount) output=48000/2 format=s16le")
                }
                let converted = try self.convert(buffer, through: stream)
                guard let data = self.interleaved16(converted) else { return }
                if self.startMicros == nil { self.startMicros = timestampMicros }
                let frames48 = data.count / (CarLifePCMAccumulator.channels * 2)
                self.mixer.add(data, atFrame: self.nextFrame, boost: descriptor.type == 100)
                self.nextFrame += Int64(frames48)
                stream.lastAt = ProcessInfo.processInfo.systemUptime
                self.emit(self.mixer.drain())
            } catch {
                self.onLog?("usb_audio_error \(error.localizedDescription)")
                self.endOnQueue(descriptor.id, epoch: epoch)
            }
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, through stream: Stream) throws -> AVAudioPCMBuffer {
        guard let converter = stream.converter else { return buffer }
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) *
            stream.output.sampleRate / buffer.format.sampleRate) + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: stream.output, frameCapacity: capacity) else {
            throw ProtocolError.malformed("USB PCM output buffer")
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return buffer
        }
        guard status != .error else { throw error ?? ProtocolError.malformed("USB PCM conversion") }
        return out
    }

    private func interleaved16(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let base = buffer.audioBufferList.pointee.mBuffers.mData else { return nil }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return nil }
        if buffer.format.commonFormat == .pcmFormatInt16, buffer.format.isInterleaved {
            let bytes = frames * Int(buffer.format.channelCount) * 2
            return Data(bytes: base, count: bytes)
        }
        // The converter normally returns the requested interleaved Int16 format.
        // If a fast path handed us a non-interleaved buffer, downmix it here.
        let channels = Int(buffer.format.channelCount)
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        guard list.count >= channels else { return nil }
        var data = Data(capacity: frames * 2 * 2)
        for frame in 0..<frames {
            for channel in 0..<2 {
                let source = min(channel, channels - 1)
                guard let raw = list[source].mData else { return nil }
                let value: Int16
                if buffer.format.commonFormat == .pcmFormatFloat32 {
                    let samples = raw.assumingMemoryBound(to: Float.self)
                    value = Int16(max(-1, min(1, samples[frame])) * 32767)
                } else {
                    let samples = raw.assumingMemoryBound(to: Int16.self)
                    value = samples[frame]
                }
                let bits = UInt16(bitPattern: value)
                data.append(UInt8(bits & 0xff)); data.append(UInt8(bits >> 8))
            }
        }
        return data
    }

    private func emit(_ packets: [(Data, Int64)]) {
        for (data, frame) in packets {
            let ms = UInt32(max(0, frame) * 1000 / Int64(CarLifePCMAccumulator.sampleRate))
            sink?(.music, data, ms)
        }
    }

    func end(_ id: UUID, epoch: UUID) {
        queue.async { self.endOnQueue(id, epoch: epoch) }
    }

    private func endOnQueue(_ id: UUID, epoch: UUID) {
        lock.lock(); let current = self.epoch == epoch; lock.unlock()
        guard current else { return }
        ended.insert(id)
        guard let removed = streams.removeValue(forKey: id) else { return }
        removed.ended = true
        // A prompt stream ending must not cut the music stream mid-packet.
        guard streams.isEmpty else { return }
        if let packet = mixer.finish() { emit([packet]) }
        mixer.reset()
        startMicros = nil; nextFrame = 0
        sink?(.music, nil, 0)
    }

    private func expireIdle() {
        let now = ProcessInfo.processInfo.systemUptime
        // A paused player may stop sending RTP for a while without tearing the stream
        // down. Drop only the converter state; a later packet recreates it.
        let expired = streams.filter { now - $0.value.lastAt > 2.0 }.map(\.key)
        guard !expired.isEmpty else { return }
        for id in expired { streams.removeValue(forKey: id) }
        guard streams.isEmpty else { return }
        if let packet = mixer.finish() { emit([packet]) }
        mixer.reset(); startMicros = nil; nextFrame = 0
        sink?(.music, nil, 0)
    }

    deinit { timer?.cancel() }
}
