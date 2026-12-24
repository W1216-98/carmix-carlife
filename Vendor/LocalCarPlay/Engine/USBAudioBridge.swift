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
        /// 手写重采样用：上一包最后一帧的左右声道，保证包与包之间插值连续，不出爆音。
        var lastLeft: Float = 0
        var lastRight: Float = 0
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
    /// CarMix 加的：解出来的 PCM 不再“有多少发多少”，先攒 3 块（约 64ms）再用定时器匀速发，
    /// 否则每个包一到就发一块，Wi-Fi 一抖车机就欠载，听感是一卡一卡。
    private var outQueue: [(Data, Int64)] = []
    private var primed48 = false
    private var clockStart: Double?
    private var emittedFrames: Int64 = 0
    private var timer: DispatchSourceTimer?
    private var debugIn: Int64 = 0
    private var debugOut: Int64 = 0
    private var debugNs: Int64 = 0
    private var debugDrop: Int64 = 0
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
        streams.removeAll(); ended.removeAll(); startMicros = nil; nextFrame = 0; stopTicker()
        timer?.setEventHandler {}
        timer?.cancel(); timer = nil
        if !streams.isEmpty || sink != nil { sink?(.music, nil, 0) }
    }

    func append(_ descriptor: CarPlayPCMDescriptor, _ buffer: AVAudioPCMBuffer,
                timestampMicros: UInt64, epoch: UUID) {
        lock.lock(); guard self.epoch == epoch, pending < 48 else {
            lock.unlock()
            queue.async { self.debugDrop += 1 }
            return
        }
        pending += 1; lock.unlock()
        queue.async {
            defer { self.lock.lock(); self.pending -= 1; self.lock.unlock() }
            self.lock.lock(); let current = self.epoch == epoch; self.lock.unlock()
            guard current, !self.ended.contains(descriptor.id) else { return }
            let tBeg = ProcessInfo.processInfo.systemUptime
            do {
                let stream: Stream
                if let existing = self.streams[descriptor.id] {
                    stream = existing
                } else {
                    stream = try Stream(descriptor, input: buffer.format)
                    self.streams[descriptor.id] = stream
                    self.onLog?("usb_audio_stream type=\(descriptor.type) input=\(buffer.format.sampleRate)/\(buffer.format.channelCount) output=48000/2 format=s16le")
                }
                guard let data = self.resample48Stereo16(buffer, through: stream) else { return }
                if self.startMicros == nil { self.startMicros = timestampMicros }
                let frames48 = data.count / (CarLifePCMAccumulator.channels * 2)
                self.debugIn += Int64(buffer.frameLength); self.debugOut += Int64(frames48)
                if self.debugIn >= 1024 * 100 {
                    self.onLog?("usb_pcm_frames in=\(self.debugIn) out=\(self.debugOut) sent=\(self.emittedFrames) q=\(self.outQueue.count) rs_us=\(self.debugNs) drop=\(self.debugDrop)")
                    self.debugNs = 0; self.debugDrop = 0
                    self.debugIn = 0; self.debugOut = 0
                }
                self.mixer.add(data, atFrame: self.nextFrame, boost: descriptor.type == 100)
                self.nextFrame += Int64(frames48)
                stream.lastAt = ProcessInfo.processInfo.systemUptime
                self.outQueue.append(contentsOf: self.mixer.drain())
                // 积压太多说明下游跟不上，丢掉旧的保住实时性。
                if self.outQueue.count > 12 { self.outQueue.removeFirst(self.outQueue.count - 4) }
                self.pump()
                self.debugNs += Int64((ProcessInfo.processInfo.systemUptime - tBeg) * 1_000_000)
            } catch {
                self.onLog?("usb_audio_error \(error.localizedDescription)")
                self.endOnQueue(descriptor.id, epoch: epoch)
            }
        }
    }

    /// 44.1k（AAC 解出来的）转 48k 双声道 Int16。
    /// 之前用 AVAudioConverter 一次 convert：它报 inputRanDry 时只吐出半包（约 557/1115 帧），
    /// Logger 实测 43 包/秒只发出 23 块/秒（应 47 块），声音被拉长一倍、越走越不同步、车机欠载卡顿。
    /// 现在改成手写线性插值：每包严格出 round(1024×48000/44100)=1115 帧，跨包用上一包末帧衔接。
    private func resample48Stereo16(_ buffer: AVAudioPCMBuffer, through stream: Stream) -> Data? {
        let inFrames = Int(buffer.frameLength)
        guard inFrames > 0 else { return nil }
        let fmt = buffer.format
        let inCh = Int(fmt.channelCount)
        let inRate = fmt.sampleRate
        guard inRate > 0, inCh > 0 else { return nil }
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        // work[0] 是上一包的最后一帧，本包第 f 帧落在 (f+1)。
        var work = [Float](repeating: 0, count: (inFrames + 1) * 2)
        work[0] = stream.lastLeft
        work[1] = stream.lastRight
        var wrote = false
        if fmt.commonFormat == .pcmFormatFloat32 {
            if fmt.isInterleaved, let raw = list[0].mData {
                let p = raw.assumingMemoryBound(to: Float.self)
                for f in 0..<inFrames {
                    for c in 0..<inCh {
                        let v = p[f * inCh + c]
                        work[(f + 1) * 2 + min(c, 1)] += v
                    }
                }
                wrote = true
            } else {
                for c in 0..<min(inCh, list.count) {
                    guard let raw = list[c].mData else { continue }
                    let p = raw.assumingMemoryBound(to: Float.self)
                    for f in 0..<inFrames { work[(f + 1) * 2 + min(c, 1)] += p[f] }
                }
                wrote = true
            }
        } else if fmt.commonFormat == .pcmFormatInt16 {
            for c in 0..<(fmt.isInterleaved ? 1 : min(inCh, list.count)) {
                guard let raw = list[c].mData else { continue }
                let p = raw.assumingMemoryBound(to: Int16.self)
                for f in 0..<inFrames {
                    let channel = fmt.isInterleaved ? 0 : c
                    if fmt.isInterleaved {
                        for cc in 0..<inCh {
                            work[(f + 1) * 2 + min(cc, 1)] += Float(p[f * inCh + cc]) / 32768
                        }
                    } else {
                        work[(f + 1) * 2 + min(channel, 1)] += Float(p[f]) / 32768
                    }
                }
            }
            wrote = true
        }
        guard wrote else { return nil }
        stream.lastLeft = work[inFrames * 2]
        stream.lastRight = work[inFrames * 2 + 1]
        let ratio = inRate / Double(CarLifePCMAccumulator.sampleRate)
        let outFrames = max(1, Int((Double(inFrames) / ratio).rounded()))
        // 之前逐字节 append（每包 2230 次），47 包/秒下把处理线程拖死，
        // pending 上限一超就开始丢包 —— 实测只剩 17 包/秒进桥，声音又卡又拖。改成一次成型。
        var pcm = [Int16](repeating: 0, count: outFrames * 2)
        work.withUnsafeBufferPointer { w in
            pcm.withUnsafeMutableBufferPointer { dst in
                for n in 0..<outFrames {
                    let pos = 1.0 + Double(n) * ratio
                    var i = Int(pos)
                    if i > inFrames { i = inFrames }
                    if i < 1 { i = 1 }
                    let frac = Float(pos - Double(i))
                    let j = min(i + 1, inFrames)
                    let a0 = w[i * 2], b0 = w[j * 2]
                    let a1 = w[i * 2 + 1], b1 = w[j * 2 + 1]
                    let v0 = a0 + (b0 - a0) * frac
                    let v1 = a1 + (b1 - a1) * frac
                    dst[n * 2] = Int16(max(-32768, min(32767, v0 * 32767)))
                    dst[n * 2 + 1] = Int16(max(-32768, min(32767, v1 * 32767)))
                }
            }
        }
        return pcm.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// 按主机时钟追平：累计播放位置当作“允许发到哪里”，到点就发一块，绝不超发。
    /// 之前用定时器，实测只跑到 24 块/秒（应有 47 块/秒），车机就一直欠载、一卡一卡。
    private func pump() {
        let now = ProcessInfo.processInfo.systemUptime
        if clockStart == nil { clockStart = now; emittedFrames = 0 }
        // 起播先垫 3 块（64ms），之后按真实时间放行。
        if !primed48 {
            guard outQueue.count >= 3 else { return }
            primed48 = true
            emittedFrames = 0
            clockStart = now
        }
        var allowed = Int64(max(0, now - (clockStart ?? now)) * Double(CarLifePCMAccumulator.sampleRate))
            + Int64(CarLifePCMAccumulator.packetFrames * 3)
        // 队列堆到 8 块（170ms）说明我们已经落后，直接快发回到 4 块，不然延迟只会越滚越大。
        if outQueue.count > 8 {
            allowed = max(allowed, emittedFrames + Int64((outQueue.count - 4) * CarLifePCMAccumulator.packetFrames))
        }
        while !outQueue.isEmpty, emittedFrames + Int64(CarLifePCMAccumulator.packetFrames) <= allowed {
            let item = outQueue.removeFirst()
            let ms = UInt32(max(0, item.1) * 1000 / Int64(CarLifePCMAccumulator.sampleRate))
            sink?(.music, item.0, ms)
            emittedFrames += Int64(CarLifePCMAccumulator.packetFrames)
        }
    }

    private func stopTicker() {
        primed48 = false
        clockStart = nil
        emittedFrames = 0
        outQueue.removeAll(keepingCapacity: true)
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
        startMicros = nil; nextFrame = 0; stopTicker()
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
        mixer.reset(); startMicros = nil; nextFrame = 0; stopTicker()
        sink?(.music, nil, 0)
    }

    deinit { timer?.cancel() }
}
