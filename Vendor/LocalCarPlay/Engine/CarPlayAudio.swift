// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AVFoundation
import AudioToolbox
import CryptoKit
import Darwin
import Network

private final class AudioDatagramPort {
    let port: UInt16
    private var source: DispatchSourceRead?
    var onPacket: ((Data) -> Void)?
    init(queue: DispatchQueue, peerAddress: String) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var receiveBuffer: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        var allowed = in_addr()
        guard inet_pton(AF_INET, peerAddress, &allowed) == 1 else { close(fd); throw ProtocolError.malformed(CWL("音频对端地址")) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
        var count = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &count) } }
        guard named == 0 else { close(fd); throw POSIXError(.EIO) }
        port = UInt16(bigEndian: address.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue); self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // Bound the work per dispatch so media cannot starve control traffic.
            var bytes = [UInt8](repeating: 0, count: 65536)
            for _ in 0..<32 {
                var peer = sockaddr_in(); var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let length = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, 65536, 0, $0, &size) } }
                guard length > 0 else { break }
                guard peer.sin_addr.s_addr == allowed.s_addr else { continue }
                self.onPacket?(Data(bytes.prefix(length)))
            }
        }
        source.setCancelHandler { close(fd) }; source.resume()
    }
    func stop() { source?.cancel(); source = nil; onPacket = nil }
    deinit { stop() }
}

final class CarPlayAudio {
    let dataPort: UInt16
    let controlPort: UInt16
    let format: ReceiverAudioFormat
    let connectionID: UInt64
    private let queue: DispatchQueue
    private let data: AudioDatagramPort
    private let control: AudioDatagramPort
    private let cipher: AudioStream
    // Construct the playback graph only when authenticated audio actually arrives. Creating
    // it during RTSP SETUP can block for seconds while iOS switches the CarPlay audio route.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let output: AVAudioFormat
    private let decoder: NativeAudioDecoder
    private var microphone: NativeMicrophone?
    private var queuedFrames = 0
    private var active = true
    private var playing = false
    private var rejected = 0
    private var firstTimestamp: UInt32?
    private var lastTimestamp: UInt32?
    private var buffering = true
    private var packets = 0
    private var decoded = 0
    private var latePackets = 0
    private var overflowPackets = 0
    private var underruns = 0
    private var nextStatistics = 0.0
    private var retryPlaybackAt = 0.0
    private let feedbackLock = NSLock()
    private var renderedSampleTime: UInt32?
    private var browserClock: (rtp: UInt32, host: UInt64)?
    private static let renderQueue = DispatchQueue(label: "TDSCarKit.audio", qos: .userInteractive)
    // Audio decoding never blocks the video/RTSP queue. All streams share this queue.
    private static var playingStreams = 0
    #if os(iOS)
    private static var hasSpeakerOverride = false
    /// CarMix 加的：App 播 CarPlay 音频时往哪儿送。
    enum OutputPreference { case followSystem, phoneSpeaker }
    static var outputPreference: OutputPreference = .followSystem
    #endif
    var onLog: ((String) -> Void)?
    var onBrowserAudio: ((AVAudioPCMBuffer, UInt64) -> Void)?
    init(secret: SymmetricKey, peerAddress: String, connectionID: UInt64, format: ReceiverAudioFormat, microphonePort: UInt16? = nil) throws {
        self.queue = Self.renderQueue; self.connectionID = connectionID; self.format = format
        decoder = try NativeAudioDecoder(format: format)
        output = decoder.output
        cipher = AudioStream(secret: secret, connectionID: connectionID)
        data = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        control = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        dataPort = data.port; controlPort = control.port
        if let microphonePort, !format.isAAC, format.channels == 1 {
            microphone = NativeMicrophone(secret: secret, connectionID: connectionID, address: peerAddress, port: microphonePort, format: format)
        }
        data.onPacket = { [weak self] in self?.receive($0) }
    }
    private func receive(_ wire: Data) {
        guard active else { return }
        do {
            let packet = try cipher.receive(wire)
            let arrival = DispatchTime.now().uptimeNanoseconds / 1000
            // Decode every accepted compressed packet to preserve the codec's overlap state.
            packets += 1
            if packets <= 5 {
                onLog?(CWL("音频包 #{1}：{2}，{3} 字节", [String(describing: packets), String(describing: format.name), String(describing: packet.samples.count)]))
            }
            if let lastTimestamp, Int32(bitPattern: packet.timestamp &- lastTimestamp) <= 0 { latePackets += 1; return }
            lastTimestamp = packet.timestamp
            guard let buffer = try decoder.decode(packet.samples) else { return }
            decoded += 1
            if decoded <= 3, let planes = buffer.floatChannelData {
                var peak: Float = 0
                for frame in stride(from: 0, to: Int(buffer.frameLength), by: 8) {
                    for channel in 0..<Int(buffer.format.channelCount) {
                        peak = max(peak, abs(planes[channel][frame]))
                    }
                }
                onLog?(CWL("音频解码 #{1}：{2} 帧，峰值 {3}", [String(describing: decoded), String(describing: buffer.frameLength), String(format: "%.3f", peak)]))
            }
            if let onBrowserAudio {
                onBrowserAudio(buffer, browserTimestamp(packet.timestamp, arrival: arrival))
                return
            }
            let frames = Int(buffer.frameLength)
            guard queuedFrames + frames <= format.sampleRate * 2 else { overflowPackets += 1; return }
            if !playing {
                let now = ProcessInfo.processInfo.systemUptime
                guard now >= retryPlaybackAt else { return }
                retryPlaybackAt = now + 0.5
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                switch Self.outputPreference {
                case .followSystem:
                    // 由 iPhone 输出：跟随系统当前路由 —— 接了车机蓝牙就走 A2DP，没接就走扬声器。
                    var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
                    if BackgroundKeepAlive.holdsAudioSession { options.insert(.mixWithOthers) }
                    if Self.hasSpeakerOverride {
                        try? session.overrideOutputAudioPort(.none)
                        Self.hasSpeakerOverride = false
                    }
                    try session.setCategory(.playback, mode: .default, options: options)
                    try session.setActive(true)
                    var ports = session.currentRoute.outputs
                    onLog?(CWL("音频输出路由：{1}", [ports.map { $0.portType.rawValue }.joined(separator: ", ")]))
                    // carAudio 是本机这个接收端自己的虚拟路由，喂回去只有静音；这时退回扬声器并说明。
                    if !ports.contains(where: { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE }) {
                        onLog?(CWL("车机蓝牙还没接上，声音先由 iPhone 扬声器出"))
                        var fallback: AVAudioSession.CategoryOptions = [.defaultToSpeaker]
                        if BackgroundKeepAlive.holdsAudioSession { fallback.insert(.mixWithOthers) }
                        try? session.setCategory(.playAndRecord, mode: .default, options: fallback)
                        try session.setActive(true)
                        try? session.overrideOutputAudioPort(.speaker)
                        Self.hasSpeakerOverride = true
                        ports = session.currentRoute.outputs
                        onLog?(CWL("音频输出路由：{1}", [ports.map { $0.portType.rawValue }.joined(separator: ", ")]))
                    }
                case .phoneSpeaker:
                    // 手机外放：锁死 iPhone 扬声器，先把过期的 override 清掉再设。
                    var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker]
                    if BackgroundKeepAlive.holdsAudioSession { options.insert(.mixWithOthers) }
                    try? session.overrideOutputAudioPort(.none)
                    try session.setCategory(.playAndRecord, mode: .default, options: options)
                    try session.setActive(true)
                    try? session.overrideOutputAudioPort(.speaker)
                    Self.hasSpeakerOverride = true
                    onLog?(CWL("音频输出：iPhone 扬声器"))
                }
                #endif
                let engine: AVAudioEngine
                if let existing = self.engine { engine = existing }
                else {
                    engine = AVAudioEngine()
                    let player = AVAudioPlayerNode()
                    engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: output)
                    self.engine = engine; self.player = player
                }
                do { try engine.start() } catch {
                    #if os(iOS)
                    Self.deactivateSessionIfIdle()
                    #endif
                    throw error
                }
                playing = true; Self.playingStreams += 1
                if let microphone {
                    microphone.onLog = onLog
                    DispatchQueue.main.async { microphone.start() }
                }
                firstTimestamp = packet.timestamp
                onLog?(CWL("原生 {1} 播放已开始：{2} Hz，{3} 声道", [String(describing: format.name), String(describing: format.sampleRate), String(describing: format.channels)]))
                #if os(iOS)
                onLog?(CWL("音频输出路由：{1}", [String(describing: AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ", "))]))
                #endif
            }
            guard let player else { return }
            queuedFrames += frames
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.active else { return }
                    self.queuedFrames = max(0, self.queuedFrames - frames)
                    if self.queuedFrames == 0, !self.buffering {
                        self.player?.pause(); self.buffering = true; self.underruns += 1
                    }
                }
            }
            let prebuffer = format.sampleRate * (format.isAAC ? 180 : 40) / 1000
            if buffering, queuedFrames >= prebuffer {
                player.play(); buffering = false
            }
            updateFeedback()
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextStatistics {
                nextStatistics = now + 5
                onLog?(CWL("音频状态：数据包={1}，队列={2}ms，欠载={3}，延迟={4}，溢出={5}，拒绝={6}", [String(describing: packets), String(describing: queuedFrames * 1000 / format.sampleRate), String(describing: underruns), String(describing: latePackets), String(describing: overflowPackets), String(describing: rejected)]))
            }

        } catch {
            rejected += 1
            if rejected <= 3 { onLog?(CWL("音频数据包被拒绝：{1}", [String(describing: error.localizedDescription)])) }
        }
    }
    private func browserTimestamp(_ rtp: UInt32, arrival: UInt64) -> UInt64 {
        if let anchor = browserClock {
            let samples = Int64(Int32(bitPattern: rtp &- anchor.rtp))
            let position = Int64(anchor.host) + samples * 1_000_000 / Int64(format.sampleRate)
            // Keep source timing through packet bursts, and re-anchor after a genuine clock reset.
            if samples >= 0, position >= 0, abs(position - Int64(arrival)) < 500_000 {
                return UInt64(position)
            }
        }
        browserClock = (rtp, arrival)
        return arrival
    }

    private func updateFeedback() {
        guard let firstTimestamp, let player, let render = player.lastRenderTime,
              let position = player.playerTime(forNodeTime: render) else { return }
        let rendered = firstTimestamp &+ UInt32(truncatingIfNeeded: max(0, position.sampleTime))
        feedbackLock.lock()
        renderedSampleTime = rendered
        feedbackLock.unlock()
    }

    func feedback(type: Int, ntp: UInt64) -> [String: Any] {
        // Never wait for AVAudioEngine or an iOS route transition on the RTSP/video queue.
        feedbackLock.lock()
        let rendered = renderedSampleTime
        feedbackLock.unlock()
        var info: [String: Any] = ["type": type, "sampleRate": format.sampleRate]
        if let rendered {
            info["sampleTime"] = NSNumber(value: rendered)
            info["timestamp"] = NSNumber(value: ntp)
            info["streamConnectionID"] = NSNumber(value: connectionID)
        }
        return info
    }

    func stop() {
        // Keep this stream alive until its queued teardown completes; a replacement stream may
        // negotiate immediately, but the render queue always observes the old stop first.
        queue.async { self.stopOnQueue() }
    }
    static func endMediaSession() {
        #if os(iOS)
        renderQueue.async { deactivateSessionIfIdle(releaseSpeakerOverride: true) }
        #endif
    }
    private func stopOnQueue() {
        guard active else { return }; active = false
        if let microphone { DispatchQueue.main.async { microphone.stop() } }; microphone = nil
        data.stop(); control.stop(); player?.stop(); engine?.stop(); queuedFrames = 0
        if playing {
            playing = false; Self.playingStreams -= 1
            #if os(iOS)
            Self.deactivateSessionIfIdle()
            #endif
        }
    }
    #if os(iOS)
    /// Releases the shared session after the last stream, unless the background keep-alive still
    /// plays in it: deactivating would stop that player too and iOS would suspend the app.
    private static func deactivateSessionIfIdle(releaseSpeakerOverride: Bool = false) {
        guard playingStreams == 0 else { return }
        let session = AVAudioSession.sharedInstance()
        let keepAlive = BackgroundKeepAlive.holdsAudioSession
        if hasSpeakerOverride {
            // A CarPlay audio format change tears down the old RTP stream. Keep the
            // output route through that replacement so iOS does not renegotiate again.
            guard releaseSpeakerOverride else { return }
            hasSpeakerOverride = false
            try? session.overrideOutputAudioPort(.none)
            try? session.setCategory(.playback, mode: .default, options: keepAlive ? [.mixWithOthers] : [])
        }
        guard !keepAlive else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
    #endif
}

/// Converts one authenticated RTP payload to native Float32 PCM.
/// AAC payloads are raw access units, not ADTS containers.
final class NativeAudioDecoder {
    let output: AVAudioFormat
    private let format: ReceiverAudioFormat
    private var converter: AVAudioConverter?
    private var compressed: AVAudioFormat?
    /// AAC 走 AudioToolbox 直解；AVAudioConverter 对「一包一帧」的 AAC 稳定报 -50。
    private var aac: AACFrameDecoder?
    init(format: ReceiverAudioFormat) throws {
        self.format = format
        output = AVAudioFormat(standardFormatWithSampleRate: Double(format.sampleRate), channels: AVAudioChannelCount(format.channels))!
        if format.isAAC {
            // AAC-LC 的 AudioSpecificConfig：0x12 0x10 = 44.1kHz 双声道，0x11 0x90 = 48kHz 双声道。
            let cookie: [UInt8] = format.sampleRate == 44100 ? [0x12, 0x10] : [0x11, 0x90]
            aac = try AACFrameDecoder(sampleRate: format.sampleRate, channels: format.channels, cookie: cookie)
            return
        }
        if format.isOpus {
            var description = AudioStreamBasicDescription(mSampleRate: Double(format.sampleRate), mFormatID: kAudioFormatOpus,
                mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(format.sampleRate / 50), mBytesPerFrame: 0,
                mChannelsPerFrame: UInt32(format.channels), mBitsPerChannel: 0, mReserved: 0)
            guard let input = AVAudioFormat(streamDescription: &description), let codec = AVAudioConverter(from: input, to: output) else {
                throw ProtocolError.malformed(CWL("{1} 解码器不可用", [String(describing: format.name)]))
            }
            codec.primeMethod = .none
            compressed = input; converter = codec
        }
    }
    func decode(_ payload: Data) throws -> AVAudioPCMBuffer? {
        guard !payload.isEmpty, payload.count <= 65507 else { throw ProtocolError.malformed(CWL("音频载荷大小")) }
        // 空帧/同步标记不是真的音频，别当成解码失败。
        if payload.count < 4 { return nil }
        if let aac { return aac.decode(payload) }
        if let converter, let compressed {
            let input = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: payload.count)
            input.packetCount = 1; input.byteLength = UInt32(payload.count)
            payload.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: payload.count) }
            input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: format.isOpus ? 0 : 1024, mDataByteSize: UInt32(payload.count))
            guard let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: format.isOpus ? AVAudioFrameCount(format.sampleRate * 120 / 1000) : 1024) else { throw ProtocolError.malformed(CWL("AAC 输出缓冲区")) }
            var supplied = false, error: NSError?
            let status = converter.convert(to: pcm, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return input
            }
            if status == .error { throw error ?? NSError(domain: "TDSAudio", code: 1) }
            return pcm.frameLength > 0 ? pcm : nil
        }
        let frameBytes = format.channels * 2
        guard payload.count % frameBytes == 0 else { throw ProtocolError.malformed(CWL("PCM 帧大小")) }
        let frames = payload.count / frameBytes
        guard frames <= format.sampleRate / 4,
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(frames)), let planes = buffer.floatChannelData else {
            throw ProtocolError.malformed(CWL("PCM 输出缓冲区"))
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        payload.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for frame in 0..<frames {
                for channel in 0..<format.channels {
                    let index = (frame * format.channels + channel) * 2
                    let sample = Int16(bitPattern: UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1]))
                    planes[channel][frame] = Float(sample) / 32768
                }
            }
        }
        return buffer
    }
}

/// On-demand mono PCM/Opus capture for a negotiated voice uplink. All state is main-thread.
/// Music streams never request microphone permission or activate recording.
private final class NativeMicrophone {
    private let engine = AVAudioEngine()
    private let packetizer: MicrophonePacketizer
    private let connection: NWConnection
    private let rate: Int
    private let format: ReceiverAudioFormat
    private var opusEncoder: NativeOpusEncoder?
    private let slots = DispatchSemaphore(value: 4)
    private var converter: AVAudioConverter?
    private var active = true
    private var installedTap = false
    private var pending = Data()
    private var failures = 0
    var onLog: ((String) -> Void)?
    init(secret: SymmetricKey, connectionID: UInt64, address: String, port: UInt16, format: ReceiverAudioFormat) {
        self.rate = format.sampleRate; self.format = format
        packetizer = MicrophonePacketizer(secret: secret, connectionID: connectionID)
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
    }
    func start() {
        guard active else { return }
        #if os(iOS)
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                if granted { self.beginCapture() }
                else { self.onLog?(CWL("麦克风权限被拒绝，语音输入不可用")) }
            }
        }
        #else
        onLog?(CWL("麦克风采集需要使用 iPhone/iPad 目标"))
        #endif
    }
    private func beginCapture() {
        do {
            if format.isOpus { opusEncoder = try NativeOpusEncoder(rate: rate) }
            let input = engine.inputNode.outputFormat(forBus: 0)
            guard input.sampleRate > 0, input.channelCount > 0,
                  let output = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
                  let converter = AVAudioConverter(from: input, to: output) else { throw ProtocolError.malformed(CWL("麦克风格式")) }
            self.converter = converter
            connection.start(queue: .main)
            let slots = self.slots
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: input) { [weak self] buffer, _ in
                guard slots.wait(timeout: .now()) == .success else { return }
                guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { slots.signal(); return }
                copy.frameLength = buffer.frameLength
                let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
                for index in 0..<source.count {
                    if let src = source[index].mData, let dst = target[index].mData {
                        dst.copyMemory(from: src, byteCount: Int(source[index].mDataByteSize))
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    defer { slots.signal() }
                    guard let self, self.active else { return }
                    self.send(copy)
                }
            }
            installedTap = true
            try engine.start()
            onLog?(CWL("{1} 麦克风已启动：{2} Hz 单声道", [String(describing: format.name), String(describing: rate)]))
        } catch { onLog?(CWL("无法启动麦克风：{1}", [String(describing: error.localizedDescription)])); stop() }
    }
    private func send(_ input: AVAudioPCMBuffer) {
        guard let converter else { return }
        do {
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * Double(rate) / input.format.sampleRate)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
            var supplied = false, error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return input
            }
            if status == .error { throw error ?? NSError(domain: "TDSMicrophone", code: 1) }
            guard let samples = output.floatChannelData?[0] else { return }
            for index in 0..<Int(output.frameLength) {
                let scaled = samples[index].isFinite ? max(-32768, min(32767, samples[index] * 32768)) : 0
                let sample = UInt16(bitPattern: Int16(scaled))
                pending.append(UInt8(truncatingIfNeeded: sample >> 8)); pending.append(UInt8(truncatingIfNeeded: sample))
            }
            let frames = rate / 50, bytes = frames * 2
            while pending.count >= bytes {
                let pcm = Data(pending.prefix(bytes))
                pending.removeFirst(bytes)
                let payload: Data
                if let opusEncoder {
                    guard let encoded = try opusEncoder.encode(pcm) else { continue }
                    payload = encoded
                } else { payload = pcm }
                let wire = try packetizer.seal(payload, frames: UInt32(frames))
                connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.stop() }
                })
            }
        } catch {
            failures += 1
            if failures <= 3 { onLog?(CWL("麦克风转换失败：{1}", [String(describing: error.localizedDescription)])) }
        }
    }
    func stop() {
        guard active else { return }; active = false
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        engine.stop(); connection.cancel(); converter = nil; pending.removeAll()
    }
}

/// One 20-ms mono voice packet. Uses Apple's codec, with no Ogg/container header.
final class NativeOpusEncoder {
    private let converter: AVAudioConverter
    private let pcm: AVAudioFormat
    private let compressed: AVAudioFormat
    private let frames: Int
    init(rate: Int) throws {
        frames = rate / 50
        pcm = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        var description = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let format = AVAudioFormat(streamDescription: &description),
              let codec = AVAudioConverter(from: pcm, to: format) else { throw ProtocolError.malformed(CWL("Opus 编码器不可用")) }
        compressed = format; converter = codec
        converter.primeMethod = .none
        converter.bitRate = rate == 48000 ? 64000 : 32000
    }
    func encode(_ bigEndianPCM: Data) throws -> Data? {
        guard bigEndianPCM.count == frames * 2,
              let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames)) else {
            throw ProtocolError.malformed(CWL("Opus 麦克风帧大小"))
        }
        input.frameLength = AVAudioFrameCount(frames)
        bigEndianPCM.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in 0..<frames {
                input.floatChannelData![0][index] = Float(Int16(bitPattern: UInt16(bytes[index * 2]) << 8 | UInt16(bytes[index * 2 + 1]))) / 32768
            }
        }
        let packet = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: 4096)
        var supplied = false, error: NSError?
        let status = converter.convert(to: packet, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        if status == .error { throw error ?? NSError(domain: "TDSOpus", code: 1) }
        guard packet.packetCount > 0, packet.byteLength > 0 else { return nil }
        return Data(bytes: packet.data, count: Int(packet.byteLength))
    }
}

/// 一包一帧的 AAC-LC 解码：AudioConverter + decompression magic cookie，
/// 和 DiPlay 那类 CarPlay 接收端一致 —— 原始 AAC 访问单元直接喂系统解码器，出来就是 PCM。
final class AACFrameDecoder {
    private let converter: AudioConverterRef
    private let frames: AVAudioFrameCount = 1024
    private let capacity = 2048
    private let channels: Int
    private let format: AVAudioFormat
    private let packet = UnsafeMutablePointer<UInt8>.allocate(capacity: 65536)
    private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    private let outList: UnsafeMutableAudioBufferListPointer
    private var packetSize: UInt32 = 0
    private var delivered = true
    private(set) var lastStatus: OSStatus = 0
    private(set) var swallowed = 0
    init(sampleRate: Int, channels: Int, cookie: [UInt8]) throws {
        self.channels = channels
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: AVAudioChannelCount(channels)) else {
            throw ProtocolError.malformed(CWL("AAC 输出格式"))
        }
        self.format = format
        var source = AudioStreamBasicDescription(mSampleRate: Double(sampleRate), mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        var target = AudioStreamBasicDescription(mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var created: AudioConverterRef?
        let status = AudioConverterNew(&source, &target, &created)
        guard status == noErr, let created else { throw ProtocolError.malformed(CWL("AAC 解码器创建失败：{1}", [String(describing: status)])) }
        converter = created
        var cookie = cookie
        let cookieStatus = AudioConverterSetProperty(created, kAudioConverterDecompressionMagicCookie,
            UInt32(cookie.count), &cookie)
        if cookieStatus != noErr { swallowed = Int(cookieStatus) }
        outList = AudioBufferList.allocate(maximumBuffers: channels)
        for index in 0..<channels {
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: capacity * 4, alignment: 4)
            outList[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(capacity * 4), mData: bytes)
        }
    }
    deinit {
        AudioConverterDispose(converter)
        for index in 0..<channels { outList[index].mData.map { free($0) } }
        outList.unsafeMutablePointer.deallocate()
        packet.deallocate(); description.deallocate()
    }
    func supply(_ packets: UnsafeMutablePointer<UInt32>, _ ioData: UnsafeMutablePointer<AudioBufferList>,
                _ outDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
        guard !delivered else { packets.pointee = 0; return noErr }
        delivered = true
        let list = UnsafeMutableAudioBufferListPointer(ioData)
        list[0].mNumberChannels = UInt32(channels)
        list[0].mData = UnsafeMutableRawPointer(packet)
        list[0].mDataByteSize = packetSize
        packets.pointee = 1
        if let outDescription {
            description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 1024, mDataByteSize: packetSize)
            outDescription.pointee = description
        }
        return noErr
    }
    func decode(_ payload: Data) -> AVAudioPCMBuffer? {
        guard payload.count <= 65536 else { return nil }
        payload.copyBytes(to: packet, count: payload.count)
        packetSize = UInt32(payload.count)
        delivered = false
        for index in 0..<channels { outList[index].mDataByteSize = UInt32(capacity * 4) }
        var framesOut = UInt32(capacity)
        lastStatus = AudioConverterFillComplexBuffer(converter, aacInput, Unmanaged.passUnretained(self).toOpaque(),
            &framesOut, outList.unsafeMutablePointer, nil)
        if lastStatus != noErr { return nil }
        guard framesOut > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)),
              let planes = buffer.floatChannelData else { return nil }
        buffer.frameLength = framesOut
        for index in 0..<min(channels, Int(outList.count)) {
            guard let data = outList[index].mData else { continue }
            memcpy(planes[index], data, Int(framesOut) * 4)
        }
        return buffer
    }
}

private func aacInput(_ converter: AudioConverterRef,
                      _ packets: UnsafeMutablePointer<UInt32>,
                      _ ioData: UnsafeMutablePointer<AudioBufferList>,
                      _ outDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                      _ userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let userData else { packets.pointee = 0; return noErr }
    return Unmanaged<AACFrameDecoder>.fromOpaque(userData).takeUnretainedValue().supply(packets, ioData, outDescription)
}
