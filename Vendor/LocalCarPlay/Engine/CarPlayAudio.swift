// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif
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
    /// 最近一次真正解出帧的帧数（48k AAC 实测是 960 帧/包，不是 1024）。静音填充按它补，长度才对得上。
    private var sampledFrames: AVAudioFrameCount = 0
    private var microphone: NativeMicrophone?
    /// v2.0.3r3：采集麦克风要用到这两样（回送 dataPort 的 UDP 对端 + 封包密钥）。
    private let voiceSecret: SymmetricKey
    private let voicePeer: String
    private var queuedFrames = 0
    private var active = true
    private var playing = false
    private var rejected = 0
    private var firstTimestamp: UInt32?
    private var lastTimestamp: UInt32?
    private var buffering = true
    private var packets = 0
    private var decoded = 0
    private var silentDecoded = 0
    private var tinyPackets = 0
    private var realPackets = 0
    private var startupFailures = 0
    private var lastPacketAt: Double = 0
    private var monitor: DispatchSourceTimer?
    private var stallReported = false
    private var latePackets = 0
    private var overflowPackets = 0
    private var underruns = 0
    private var nextStatistics = 0.0
    private var retryPlaybackAt = 0.0
    private let feedbackLock = NSLock()
    private var renderedSampleTime: UInt32?
    /// CarMix 加的：走互联通道时不在本机播放，也要让 feedback 的播放位置往前走，
    /// 否则 iOS 认为配件没在播，只发 6 字节静音填充。
    private var consumedFrames: UInt32 = 0
    private var browserClock: (rtp: UInt32, host: UInt64)?
    private static let renderQueue = DispatchQueue(label: "TDSCarKit.audio", qos: .userInteractive)
    /// AAC-LC 每包固定 1024 帧，批量解码时用它回退这批 PCM 的起点时间。
    static let framesPerPacket = 1024
    // Audio decoding never blocks the video/RTSP queue. All streams share this queue.
    private static var playingStreams = 0
    /// v1.8.8：一旦用过麦克风，会话类别就锁在 playAndRecord，任何流都不许再切回 playback。
    /// 类别来回切一次 = 音频路由变化 = 后台保活失效 + CarPlay 音频流重建，用户就是「断连接」。
    static var recordHeld = false
    /// v2.0.3r7：要开麦前先把所有正在出音的引擎停掉。
    /// 根因（2026-12-29 01:29:46 日志）：音乐正在播时引擎持有正在跑的音频 I/O，
    /// 这时 setCategory(.playAndRecord) 必被拒 560557684('!act')；
    /// 紧接着 try? setActive(false) 也静默失败（引擎还占着 I/O），于是重试三次全撞同一错，
    /// 兜底独占类别再激活也失败，最后麦克风引擎 -10868 / 2003329396 起不来。
    /// 第一次能成，是因为那一刻音乐还没在出自己的声。
    private static let registryLock = NSLock()
    private final class WeakAudio { weak var value: CarPlayAudio?; init(_ v: CarPlayAudio) { value = v } }
    private static var liveInstances: [WeakAudio] = []
    #if os(iOS)
    private static var hasSpeakerOverride = false
    /// CarMix 加的：App 播 CarPlay 音频时往哪儿送。
    enum OutputPreference { case followSystem, phoneSpeaker }
    static var outputPreference: OutputPreference = .followSystem
    #endif
    var onLog: ((String) -> Void)?
    var onBrowserAudio: ((AVAudioPCMBuffer, UInt64) -> Void)?
    /// 麦克风静音判定录完时回调（给上层把 voice_hold 关掉、补播放键）。
    var onVoiceSilent: (() -> Void)?
    init(secret: SymmetricKey, peerAddress: String, connectionID: UInt64, format: ReceiverAudioFormat, microphonePort: UInt16? = nil) throws {
        self.queue = Self.renderQueue; self.connectionID = connectionID; self.format = format
        self.voiceSecret = secret; self.voicePeer = peerAddress
        decoder = try NativeAudioDecoder(format: format)
        decoder.onLog = onLog
        output = decoder.output
        cipher = AudioStream(secret: secret, connectionID: connectionID)
        data = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        control = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        dataPort = data.port; controlPort = control.port
        // v2.0.0：跟随 OpenXPlay —— 我们不再接管麦克风。
        // 依据：OpenXPlay 的 iPhone 系统日志 2026-12-28 03:08:43~03:13:06 里，
        // 它的会话全程 category = MediaPlayback（5 条，从没变），全篇 "IsRecording":false（32 条，
        // 一次 true 都没有），语音那 10 秒只是 IsPlayingOutput=NO(03:09:28)→YES(03:09:38)；
        // 录音控制权在微信 sid:0x9f48004 WeChat(16547) 手里（86 次）。
        // 也就是说：微信发语音是微信自己用手机麦克风录，车机端只负责把它播出来。
        // 我们以前抢着开麦 → 切 playAndRecord → iOS 重新仲裁 → RTSP TEARDOWN →
        // 102 音乐流丢、进程被结束（1.9.1 日志 04:05:12/04:05:14）。
        if let microphonePort, !format.isAAC, format.channels == 1 {
            onLog?("语音上行 dataPort=\(microphonePort) 已按协议回给 iOS，准备采集麦克风回送")
        }
        data.onPacket = { [weak self] in self?.receive($0) }
        // 没有包也要定期看一眼：iPhone 停发音频时靠这个告警，不然日志里一片空白。
        let timer = DispatchSource.makeTimerSource(queue: Self.renderQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.reportIfDue() }
        monitor = timer
        timer.resume()
        Self.registryLock.lock()
        Self.liveInstances.removeAll { $0.value == nil || $0.value === self }
        Self.liveInstances.append(WeakAudio(self))
        Self.registryLock.unlock()
    }
    /// v2.0.3r7：开麦前把所有正在出音的引擎停下来，让 setActive(false) 真能成功。
    /// 音乐本来就要让出（用户要求录音时先停），所以这不是新增副作用。
    static func standDownPlaybackForCapture(reason: String) {
        registryLock.lock()
        let list = liveInstances.compactMap { $0.value }
        registryLock.unlock()
        for audio in list { audio.pauseEngineForCapture(reason: reason) }
    }
    private func pauseEngineForCapture(reason: String) {
        guard let engine, playing else { return }
        engine.stop()
        playing = false
        if Self.playingStreams > 0 { Self.playingStreams -= 1 }
        onLog?(CWL("播放引擎已让出（{1}）：会话停用后再切 playAndRecord", [reason]))
    }
    /// 静音填充包补一块等长静音：不补输出时间轴就出现空洞，车机端直接断粮。
    /// 只处理 ≤8 字节的填充包；真正的解码失败（大包）不在这里兜，免得把故障听成安静。
    private func silentFill(packet: AudioStream.Packet, arrival: UInt64) {
        guard let onBrowserAudio, packet.samples.count <= 8 else { return }
        let frames = sampledFrames > 0 ? sampledFrames : AVAudioFrameCount(Self.framesPerPacket)
        guard let silent = AVAudioPCMBuffer(pcmFormat: decoder.output, frameCapacity: frames) else { return }
        silent.frameLength = frames
        if let channels = silent.floatChannelData {
            for channel in 0..<Int(silent.format.channelCount) {
                memset(channels[channel], 0, Int(frames) * MemoryLayout<Float>.size)
            }
        }
        consumedFrames = consumedFrames &+ UInt32(truncatingIfNeeded: frames)
        feedbackLock.lock(); renderedSampleTime = consumedFrames; feedbackLock.unlock()
        let lead = Double(max(0, Int(frames) - Self.framesPerPacket)) / Double(format.sampleRate)
        let stamp = browserTimestamp(packet.timestamp, arrival: arrival)
        let back = UInt64(max(0, lead * 1_000_000))
        onBrowserAudio(silent, stamp > back ? stamp - back : stamp)
    }

    private func receive(_ wire: Data) {
        guard active else { return }
        lastPacketAt = ProcessInfo.processInfo.systemUptime
        do {
            let packet = try cipher.receive(wire)
            let arrival = DispatchTime.now().uptimeNanoseconds / 1000
            // Decode every accepted compressed packet to preserve the codec's overlap state.
            packets += 1
            // CarMix 加的：6 字节的 AAC 包是 iOS 的静音填充，大于 100 字节才是真音乐。
            if packet.samples.count <= 8 { tinyPackets += 1 } else if packet.samples.count >= 100 { realPackets += 1 }
            if packets <= 10 || packets == 100 || packets == 1000 {
                onLog?(CWL("音频包 #{1}：{2}，{3} 字节", [String(describing: packets), String(describing: format.name), String(describing: packet.samples.count)]))
            }
            reportIfDue()
            // CarMix 改过：以前这里只要时间戳不比上一包新就整包丢掉。
            // CarPlay 的 AAC 静音预热包时间戳是重复的，结果除第 1 包外全被当“迟到”扔掉，
            // 日志就停在「音频解码 #1」、PCM 只送出去一块。现在只丢明显过期（0.5 秒以外）的包，
            // 其余照常解码，保证 AAC 解码器的重叠状态连续。
            if let lastTimestamp {
                let age = Int32(bitPattern: packet.timestamp &- lastTimestamp)
                if age < -22050 { latePackets += 1; return }
                if age > 0 { self.lastTimestamp = packet.timestamp }
            } else {
                lastTimestamp = packet.timestamp
            }
            guard let buffer = try decoder.decode(packet.samples) else {
                if packet.samples.count >= 100 || packets % 500 == 0 {
                    onLog?(CWL("音频未出帧 #{1}：{2} 字节", [String(describing: packets),
                        String(describing: packet.samples.count)]))
                }
                // 1.8.1 主修：静音填充包（6 字节 AAC）解不出帧，时间轴就断一截，而且断了就没人补。
                // 实测 04:13:58→04:15:04：数据包 3259、解码 1916，缺的 1343 包全是静音填充，
                // 等于 26.9 秒一块都没交给车机；车机那边 PCM 时钟照跑 → 断粮 →「一个字卡成三半」。
                // 静音包必须补一块等长静音，输出才会恒定 48000 帧/秒。
                silentFill(packet: packet, arrival: arrival)
                return
            }
            decoded += 1
            sampledFrames = buffer.frameLength
            let peak = Self.peak(of: buffer)
            if peak < 0.0005 { silentDecoded += 1 }
            if decoded <= 3 || decoded % 100 == 0 {
                onLog?(CWL("音频解码 #{1}：{2} 帧，峰值 {3}", [String(describing: decoded), String(describing: buffer.frameLength), String(format: "%.3f", peak)]))
            }
            if let onBrowserAudio {
                // 真实音频已经送出去了，把消费进度记下来给 /feedback 用。
                consumedFrames = consumedFrames &+ UInt32(truncatingIfNeeded: buffer.frameLength)
                feedbackLock.lock(); renderedSampleTime = consumedFrames; feedbackLock.unlock()
                // CarMix 改：批量解码后这块 PCM 覆盖的是「当前包往前若干包」的音频，
                // 直接按当前包时间戳交给混音器会整体错位 160ms，听感就是周期性卡顿。
                let lead = Double(max(0, Int(buffer.frameLength) - Self.framesPerPacket)) / Double(format.sampleRate)
                let stamp = browserTimestamp(packet.timestamp, arrival: arrival)
                let back = UInt64(max(0, lead * 1_000_000))
                onBrowserAudio(buffer, stamp > back ? stamp - back : stamp)
                return
            }
            let frames = Int(buffer.frameLength)
            guard queuedFrames + frames <= format.sampleRate * 2 else { overflowPackets += 1; return }
            if !playing {
                let now = ProcessInfo.processInfo.systemUptime
                guard now >= retryPlaybackAt else { return }
                retryPlaybackAt = now + 0.5
                // 启动失败只影响这一包，不能把整条接收链路带崩。
                if !startPlayback(packetTimestamp: packet.timestamp) { return }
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
            // v2.0.6：垫子照 CarMode 实测值加厚。参考日志（2026-12-28 17:16 那份）里
            // 「Audio 100/speechrecognition: queued=460ms, underruns=0」从头到尾一条都没欠载，
            // 我们原来 Opus 只垫 40ms、AAC 180ms，Wi-Fi 一抖就 underrun —— 听感就是导航吞字、
            // 音乐断续。这里 Opus 垫 460ms、AAC 垫 320ms，与参考的 460~480ms 同量级。
            let prebuffer = format.sampleRate * (format.isAAC ? 320 : 460) / 1000
            if buffering, queuedFrames >= prebuffer {
                player.play(); buffering = false
            }
            updateFeedback()

        } catch {
            rejected += 1
            if rejected <= 3 { onLog?(CWL("音频数据包被拒绝：{1}", [String(describing: error.localizedDescription)])) }
        }
    }

    /// 采每 64 帧估算峰值，够用又便宜。
    private static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let planes = buffer.floatChannelData else { return 0 }
        var peak: Float = 0
        for frame in stride(from: 0, to: Int(buffer.frameLength), by: 64) {
            for channel in 0..<Int(buffer.format.channelCount) { peak = max(peak, abs(planes[channel][frame])) }
        }
        return peak
    }

    /// 每 5 秒一条：包数、解出的帧、静音包、队列、溢出、拒绝，没解出来也照打，方便判断卡在哪。
    private func reportIfDue() {
        let now = ProcessInfo.processInfo.systemUptime
        if packets > 0, !stallReported, now - lastPacketAt > 3 {
            stallReported = true
            onLog?(CWL("音频停流：{1} 秒没有收到音频包，iPhone 那边把音频接到别处了", [String(describing: Int(now - lastPacketAt))]))
        }
        guard now >= nextStatistics else { return }
        nextStatistics = now + 5
        onLog?(CWL("音频状态：数据包={1}，解码={2}，静音包={3}，队列={4}ms，欠载={5}，延迟={6}，溢出={7}，拒绝={8}",
            [String(describing: packets), String(describing: decoded), String(describing: silentDecoded),
             String(describing: queuedFrames * 1000 / format.sampleRate), String(describing: underruns),
             String(describing: latePackets), String(describing: overflowPackets), String(describing: rejected)]))
        onLog?(CWL("音频包分布：静音填充 {1}，真实音频 {2}", [String(describing: tinyPackets), String(describing: realPackets)]))
        if realPackets == 0, tinyPackets > 50 {
            // 别再误导成「蓝牙抢走了」：实测 04:13:58 建流后前 26 秒全是这种 6 字节占位包，
            // 26 秒 × 50 包 ≈ 1300 包，正好等于当时「数据包-解码」的差额。这就是 iOS 建流预热，
            // 或者当前根本没有音频在播，不是路由错了。
            onLog?(CWL("音频未混入：连续 {1} 个静音填充包、没有真实音频包——多半是建流预热或当前没在放声音", [String(describing: tinyPackets)]))
        }
        if decoded > 0, silentDecoded == decoded {
            onLog?("音频全是静音帧：CarPlay 音频流是通的，但 iPhone 没把音乐混进来，声音还留在手机上")
        }
    }


    /// CarMix 加的：语音上行（type 100 带 input/dataPort）不等播放启动就开采集。
    /// 之前挂在 startPlayback 里，导航/微信只来几个包，播放没起来麦克风就一直没启动，
    /// 表现就是微信发语音对方听不到。
    func beginVoiceCapture(microphonePort: UInt16? = nil) {
        // v2.0.3r3：用户要求「我录的时候对方要听到」。2.0.0 把这里掏空成只打一行日志，
        // 所以 2.0.3 虽然恢复了 requestsMicrophone，麦克风却一次都没建起来（日志 mic_udp=0）。
        #if os(iOS)
        guard format.channels == 1 else {
            onLog?("语音上行：这条流是 \(format.channels) 声道，不走麦克风上行")
            return
        }
        guard let port = microphonePort, port > 0 else {
            onLog?("语音上行：iOS 没给 dataPort，本次不采集")
            return
        }
        if let existing = microphone {
            existing.onLog = onLog
            existing.updatePort(port)
            existing.start()
            onLog?("语音上行：麦克风已在跑，端口切到 \(port)")
            return
        }
        let made = NativeMicrophone(secret: voiceSecret, connectionID: connectionID,
                                    address: voicePeer, port: port, format: format)
        made.onLog = onLog
        made.onSilence = { [weak self] in self?.onVoiceSilent?() }
        microphone = made
        made.start()
        onLog?("语音上行：开始采集 iPhone 麦克风 → Opus → 回送 \(port)（录完自动停）")
        #else
        onLog?("语音上行：非 iOS 目标，不采集")
        #endif
    }

    /// v1.9.1：同一条 100 流重新 SETUP 只换上行端口，麦克风与引擎保持不动。
    func updateMicrophonePort(_ port: UInt16) {
        microphone?.updatePort(port)
    }

    /// 启动本机播放。每一步单独兜错并记日志，失败返回 false，下一包再试。
    private func startPlayback(packetTimestamp: UInt32) -> Bool {
        var step = "准备"
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            if Self.recordHeld {
                // v2.0.3r7：用过麦克风后类别已经锁在 playAndRecord，这里只激活、只重启引擎。
                // 再调 setCategory(.playback) 必被拒 560557684，而且一改类别 iOS 就重新仲裁整条会话。
                try? session.setActive(true)
            } else {
            switch Self.outputPreference {
            case .followSystem:
                // 由 iPhone 输出：跟随系统当前路由 —— 接了车机蓝牙就走 A2DP，没接就走扬声器。
                step = "设置播放类别"
                var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
                if BackgroundKeepAlive.holdsAudioSession { options.insert(.mixWithOthers) }
                if Self.hasSpeakerOverride {
                    try? session.overrideOutputAudioPort(.none)
                    Self.hasSpeakerOverride = false
                }
                // v2.0.0：永不切 playAndRecord。OpenXPlay 全篇只有 MediaPlayback，
                // 这就是它发微信语音不断连的根本原因 —— 类别一动，iOS 就要重新仲裁整条会话。
                try session.setCategory(.playback, mode: .default, options: options)
                step = "激活音频会话"
                try session.setActive(true)
                var ports = session.currentRoute.outputs
                onLog?(CWL("音频输出路由：{1}", [ports.map { $0.portType.rawValue }.joined(separator: ", ")]))
                // carAudio 是本机这个接收端自己的虚拟路由，喂回去只有静音；这时退回扬声器并说明。
                if !ports.contains(where: { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE }) {
                    onLog?(CWL("车机蓝牙还没接上，声音先由 iPhone 扬声器出"))
                    step = "退回扬声器"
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
                step = "锁扬声器"
                var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker]
                if BackgroundKeepAlive.holdsAudioSession { options.insert(.mixWithOthers) }
                try? session.overrideOutputAudioPort(.none)
                try session.setCategory(.playAndRecord, mode: .default, options: options)
                try session.setActive(true)
                try? session.overrideOutputAudioPort(.speaker)
                Self.hasSpeakerOverride = true
                onLog?(CWL("音频输出：iPhone 扬声器"))
            }
            }
            #endif
            step = "建播放图"
            let engine: AVAudioEngine
            if let existing = self.engine { engine = existing }
            else {
                engine = AVAudioEngine()
                let player = AVAudioPlayerNode()
                engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: output)
                self.engine = engine; self.player = player
            }
            step = "启动 AVAudioEngine"
            try engine.start()
            playing = true; Self.playingStreams += 1
            if let microphone {
                microphone.onLog = onLog
                DispatchQueue.main.async { microphone.start() }
            }
            firstTimestamp = packetTimestamp
            onLog?(CWL("原生 {1} 播放已开始：{2} Hz，{3} 声道", [String(describing: format.name), String(describing: format.sampleRate), String(describing: format.channels)]))
            #if os(iOS)
            onLog?(CWL("音频输出路由：{1}", [String(describing: AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ", "))]))
            #endif
            return true
        } catch {
            startupFailures += 1
            if startupFailures <= 3 {
                onLog?(CWL("音频播放启动失败（{1}）：{2}", [step, String(describing: error.localizedDescription)]))
            }
            #if os(iOS)
            Self.deactivateSessionIfIdle()
            #endif
            return false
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
        monitor?.setEventHandler {}; monitor?.cancel(); monitor = nil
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
    /// CarMix 加的：AAC 解码失败时把状态码打出来，不然只能看到“未出帧”。
    var onLog: ((String) -> Void)? {
        didSet { aac?.onLog = onLog }
    }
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
            let decoder = try AACFrameDecoder(sampleRate: format.sampleRate, channels: format.channels, cookie: cookie)
            decoder.onLog = onLog
            aac = decoder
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
private final class NativeMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    /// v1.9.2：引擎改成可替换。原来是一个 let 常量，起不来时只在同一台「半死」的引擎上
    /// 反复 stop/start，五次都是同一个错误码（2003329396 'what'）；现在失败就换一台新引擎。
    private var engine = AVAudioEngine()
    private let packetizer: MicrophonePacketizer
    private var connection: NWConnection
    private let peerHost: String
    private var port: UInt16
    private let rate: Int
    private let format: ReceiverAudioFormat
    private var opusEncoder: NativeOpusEncoder?
    private let slots = DispatchSemaphore(value: 4)
    private var converter: AVAudioConverter?
    private var active = true
    private var starting = false
    /// v1.9.2：麦克风启动走一条自己的串行队列，避免主线程被 Thread.sleep 堵住，
    /// 也保证不会两条 100 流同时进来抢着起引擎。
    private let captureQueue = DispatchQueue(label: "carmix.mic.capture")
    private var micRetries = 0
    private var installedTap = false
    /// v2.0.5r19：AVCaptureSession 采集路径。
    /// 之前一直用 AVAudioEngine.inputNode 采麦，而 CarPlay 自己的播放图正占着同一条音频 I/O，
    /// 每次发语音必报 2003329396('what') 起不来（20:49、23:19 日志里各五次）。
    /// AVCaptureSession 走摄像头/麦克风的采集栈，不需要把会话切成 playAndRecord、
    /// 也不需要停音乐，录音和 CarPlay 播放互不抢 I/O。
    /// v2.0.5r27：AudioQueue 采集（AVAudioEngine 永远 2003329396，换底层栈）。
    private var aqMic: AudioQueueMic?
    private var avSession: AVCaptureSession?
    private var avOutput: AVCaptureAudioDataOutput?
    private let micQueue = DispatchQueue(label: "carmix.mic.avcapture")
    private var pending = Data()
    private var failures = 0
    /// 上行统计：日志里从来没有麦克风发出去的证据，微信没声音时无法判断是没采集还是没发出去。
    private var micPackets = 0
    /// v2.0.3r6：录音结束没有明确信号（100 流会一直开着）。用麦克风输入电平判断：
    /// 连续 1.2 秒没声音 = 这句录完了 → 停采集、把音乐接回。
    private var lastLoudAt = ProcessInfo.processInfo.systemUptime
    var onSilence: (() -> Void)?
    private var micBytes = 0
    var onLog: ((String) -> Void)?
    init(secret: SymmetricKey, connectionID: UInt64, address: String, port: UInt16, format: ReceiverAudioFormat) {
        self.rate = format.sampleRate; self.format = format
        packetizer = MicrophonePacketizer(secret: secret, connectionID: connectionID)
        self.peerHost = address; self.port = port
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        super.init()
    }
    /// v1.9.1：同一条 100 流重新 SETUP 只换了上行端口，就只换 UDP 连接，引擎和 tap 一律不动。
    func updatePort(_ newPort: UInt16) {
        guard newPort != port else { return }
        port = newPort
        connection.cancel()
        connection = NWConnection(host: NWEndpoint.Host(peerHost), port: NWEndpoint.Port(rawValue: newPort)!, using: .udp)
        connection.start(queue: .main)
        onLog?(CWL("麦克风上行端口已切换到 {1}（麦克风不重启）", [String(newPort)]))
    }
    func start() {
        // v1.9.1：防重入。一条语音会连发多条 100 SETUP，重复 start 会反复切类别、重装 tap。
        guard active, !starting else { return }
        starting = true
        #if os(iOS)
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                if granted { self.beginCapture() }
                else { self.starting = false; self.onLog?(CWL("麦克风权限被拒绝，语音输入不可用")) }
            }
        }
        #else
        onLog?(CWL("麦克风采集需要使用 iPhone/iPad 目标"))
        #endif
    }
    private func beginCapture() {
        // v1.9.2：切换会话 + 起引擎整段挪到后台队列。原来这段在主线程跑，里面还有
        // Thread.sleep(0.1/0.15/0.2)，微信一发语音主线程就被堵住，界面无响应、
        // 连 iOS 送进来的 requestUI（点车辆图标）都排不上队 —— 1.9.1 日志里那条
        // 「car_ui_tapped 零命中」就是死在这里的。
        captureQueue.async { [weak self] in
            guard let self else { return }
            guard self.active else {
                DispatchQueue.main.async { self.starting = false }
                return
            }
            self.beginCaptureOnWorker()
            DispatchQueue.main.async { self.starting = false }
        }
    }
    private func beginCaptureOnWorker() {
        // v2.0.5r19：先走 AVCapture 采麦。不动 AVAudioSession、不切 playAndRecord、不停音乐，
        // 成功了就直接上行，走不到下面那套 AVAudioEngine（那套已经被 CarPlay 的播放 I/O 占死）。
        #if os(iOS)
        // AVCapture 在后台（微信在前台、我们在后台）起不来：01:16 日志就是
        // `mic_avcapture_failed 采集会话没跑起来`。所以只在 App 处于前台时试，
        // 后台一律走 AVAudioEngine + 内置麦（已钉首选输入）。
        let appActive = (UIApplication.shared.applicationState == .active)
        // 前台 App（微信）正在用麦克风时不要去抢：抢了它录不进去，我们也起不来。
        if BackgroundKeepAlive.isYielding {
            onLog?(CWL("mic_skip_yield 前台 App 正占着音频会话（微信录音），这次不抢麦克风"))
            return
        }
        if !appActive {
            onLog?(CWL("mic_avcapture_skip 后台运行，AVCapture 起不来，走 AVAudioEngine 内置麦"))
        }
        if appActive, startAVCapture() {
            self.micRetries = 0
            onLog?(CWL("mic_avcapture_started 用 AVCaptureSession 采麦：不切 playAndRecord、音乐不中断"))
            onLog?(CWL("{1} 麦克风已启动：{2} Hz 单声道（采集栈=AVCapture）", [
                String(describing: format.name), String(describing: rate)]))
            return
        }
        #endif
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            // 1.7.9 的教训：这里原来先 setActive(false) 让出会话，结果把 BackgroundKeepAlive 的
            // 静音保活播放器一起停了 —— 实测日志紧接着就是「后台保持恢复失败（音频路由变化）」
            // 「后台保持恢复失败（后台音频维护）」，用户报「退到后台 3 秒就断连」。
            // 保活靠的就是这个会话一直活着，所以任何时候都不许 deactivate，只切类别。
            // v2.0.3r2（用户 2026-12-28 拍板：录音时音乐让出、录完立刻接回）：
            // 会话处于「激活 + playback」时直接 setCategory(.playAndRecord) 一定被 iOS 拒，
            // 报 560557684（'!act'，含义就是“会话还激活着，不能改类别”）——1.9.x 日志里反复撞的就是这条。
            // 唯一可行顺序：先 setActive(false) 让出 → setCategory → 再 setActive(true)。
            // 让出这一刻音乐本来就要停（用户要求），所以这里不再是副作用。
            // v2.0.3r7（2026-12-29 日志根因）：第一条语音能成，后面全没声音，是因为
            // 音乐正在播时我们的 AVAudioEngine 还占着正在跑的音频 I/O：
            // setCategory(.playAndRecord) 必被拒 560557684('!act')，紧跟的 try? setActive(false)
            // 静默失败，重试三次撞同一个错，兜底把类别改成独占再激活也失败，
            // 麦克风引擎最后报 -10868 / 2003329396 起不来（01:29:49、01:30:14、01:30:30 三段）。
            // 正确顺序：先停自家播放引擎让出 I/O → setActive(false) 真停用 → setCategory → setActive(true)。
            // v2.0.5r2：先把后台投屏音轨让出去（02:37:17 就是它占着 AVAudioEngine，
            // 导致采集图五次 2003329396 起不来），再让出我们自己的播放引擎。
            // v2.0.5r14（2026-12-29 20:49 日志根因）：这里的顺序是
            //   standDown → setActive(false) → setCategory → setActive(true)
            // 日志里每次发语音都是：`会话已停用（播放引擎已让出）` → `麦克风会话已切到
            // playAndRecord 并激活` → `麦克风引擎启动失败 ×5 2003329396('what')`。
            // 会话本来就是 playAndRecord 的时候再把整条会话拆掉重开，等于把 CarPlay 的
            // 配件输出路由也一起拆了；重新激活回来的路由没有输入能力，inputNode 拿不到
            // 硬件格式，engine.start 就报 'what'（100 流回来的包峰值全是 0.000，对方听不到）。
            // 所以：类别已经是 playAndRecord 就绝不 deactivate，只让出播放引擎后直接开麦。
            BackgroundKeepAlive.standDownAllForCapture()
            Thread.sleep(forTimeInterval: 0.12)
            CarPlayAudio.standDownPlaybackForCapture(reason: "录音开始，音乐让出")
            Thread.sleep(forTimeInterval: 0.08)
            var categoryOK = false
            if session.category == .playAndRecord {
                categoryOK = true
                onLog?(CWL("mic_keep_session 会话本来就是 playAndRecord，不拆会话直接开麦（不再 setActive(false)）"))
                do { try session.setActive(true) }
                catch {
                    onLog?(CWL("mic_keep_session 激活失败：{1}", [String(describing: error.localizedDescription)]))
                    categoryOK = false
                }
            }
            if !categoryOK {
            do {
                try session.setActive(false, options: [])
                onLog?(CWL("会话已停用（播放引擎已让出），准备切 playAndRecord"))
            } catch {
                onLog?(CWL("会话停用失败：{1}（继续尝试切类别）", [String(describing: error.localizedDescription)]))
            }
            categoryOK = false
            do {
                try session.setCategory(.playAndRecord, mode: .default,
                                        options: [.defaultToSpeaker, .mixWithOthers, .allowBluetooth])
                categoryOK = true
            } catch {
                onLog?(CWL("麦克风会话类别被拒：{1}", [String(describing: error.localizedDescription)]))
                try? session.setActive(false, options: [])
                Thread.sleep(forTimeInterval: 0.12)
                for attempt in 1...3 {
                    do {
                        try session.setCategory(.playAndRecord, mode: .default,
                                                options: [.defaultToSpeaker, .mixWithOthers, .allowBluetooth])
                        categoryOK = true
                        onLog?(CWL("音乐已让出，会话切到 playAndRecord（第 {1} 次）", [String(attempt)]))
                        break
                    } catch {
                        onLog?(CWL("让出后切 playAndRecord 仍失败（第 {1} 次）：{2}", [String(attempt), String(describing: error.localizedDescription)]))
                        if attempt < 3 { Thread.sleep(forTimeInterval: 0.2) }
                    }
                }
            }
            if !categoryOK {
                // 兜底：不带 mixWithOthers，至少把麦克风拉起来，宁可短暂打断音乐也别让微信没声音。
                try? session.setActive(false, options: [])
                Thread.sleep(forTimeInterval: 0.1)
                do {
                    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                    categoryOK = true
                    onLog?(CWL("麦克风会话改用独占 playAndRecord（不混音）兜底"))
                } catch {
                    onLog?(CWL("麦克风会话类别最终失败：{1}", [String(describing: error.localizedDescription)]))
                }
            }
            if categoryOK {
                var activeOK = false
                for attempt in 1...3 {
                    do { try session.setActive(true); activeOK = true; break }
                    catch {
                        onLog?(CWL("麦克风会话激活失败（第 {1} 次）：{2}", [String(attempt), String(describing: error.localizedDescription)]))
                        if attempt < 3 { Thread.sleep(forTimeInterval: 0.15) }
                    }
                }
                if activeOK {
                    onLog?(CWL("麦克风会话已切到 playAndRecord 并激活"))
                } else {
                    categoryOK = false
                    onLog?(CWL("麦克风会话最终未激活，本次语音上行不可用"))
                }
            }
            }
            if categoryOK {
                CarPlayAudio.recordHeld = true
                // v2.0.5r22（2026-12-30 01:11 日志根因）：mic_input_probe 显示
                // in=24000 Hz/1 声道 route=CarAudio —— iOS 把输入设备指给了 CarPlay 配件，
                // 也就是「等我们自己送麦进来」。这条路由下的 inputNode 起不来（2003329396 ×5），
                // 而 iPhone 内置麦根本没被用上。
                // 用户要的就是「像正常用 iPhone 一样录」，所以这里显式把首选输入钉在 iPhone 麦克风上。
                if let inputs = session.availableInputs,
                   let builtin = inputs.first(where: { $0.portType == .builtInMic }) ?? inputs.first {
                    do {
                        try session.setPreferredInput(builtin)
                        onLog?(CWL("mic_preferred_input port={1} 输入钉到 iPhone 麦克风（不再等配件送麦）",
                                   [builtin.portName]))
                    } catch {
                        onLog?(CWL("mic_preferred_input_failed {1}", [String(describing: error.localizedDescription)]))
                    }
                } else {
                    onLog?(CWL("mic_preferred_input_none availableInputs 为空，继续用当前路由"))
                }
            }
            // 诊断：看 inputNode 到底有没有硬件格式。sampleRate=0 说明这条路由没有输入能力，
            // engine.start 必然报 'what'，重试再多次也没用。
            let probe = engine.inputNode.inputFormat(forBus: 0)
            onLog?(CWL("mic_input_probe in={1} Hz/{2} 声道 category={3} route={4}", [
                String(describing: Int(probe.sampleRate)), String(describing: probe.channelCount),
                String(describing: session.category.rawValue),
                String(describing: session.currentRoute.inputs.first?.portType.rawValue ?? "-")]))
            #endif
            if format.isOpus { opusEncoder = try NativeOpusEncoder(rate: rate) }
            connection.start(queue: .main)
            // v2.0.5r27（2026-12-30 13:58 日志）：categoryOK 之后 AVAudioEngine 仍然五次
            // 2003329396、一次 -10868，measurement 模式也没起来 —— 这台机器上 AVAudioEngine
            // 的采集图根本建不起来。改走 AudioQueue（底层输入栈，不吃 AVAudioEngine 的图）。
            if categoryOK {
                let mic = AudioQueueMic(sampleRate: 48000)
                mic.onLog = { [weak self] line in self?.onLog?(line) }
                mic.onPCM = { [weak self] pointer, count in self?.feedInt16(pointer, count: count) }
                do {
                    try mic.start()
                    self.aqMic = mic
                    onLog?(CWL("mic_route_audioqueue 改走 AudioQueue 采麦（{1} Hz 单声道，不吃 AVAudioEngine）", [
                        String(describing: format.name)]))
                    onLog?(CWL("{1} 麦克风已启动：{2} Hz 单声道（采集栈=AudioQueue）", [
                        String(describing: format.name), String(describing: rate)]))
                    return
                } catch {
                    onLog?(CWL("mic_aq_failed {1}，回落 AVAudioEngine", [String(describing: error.localizedDescription)]))
                }
            }
            let slots = self.slots
            // 关键：tap 的格式交给系统自己定（format: nil），转换器等第一次拿到真实 buffer 再建。
            // 之前在这里直接用 inputNode.outputFormat 建 converter，会话刚从 Playback 切到
            // playAndRecord 时那个格式还没就绪，就会抛「麦克风格式」，麦克风一直起不来 ——
            // 微信发语音对方就听不到。
            installTap(slots: slots)
            // 1.7.9 日志：setCategory 已经成功（「麦克风会话已切到 playAndRecord 并激活」），
            // 但紧接着 engine.start() 抛 2003329396（'what'）—— 会话刚切完，inputNode 的硬件
            // 格式还没生效，tap 装在旧格式上，引擎起不来。这里退避重装再起，三次都不行才放弃。
            // v1.9.2：退避从 3 次 / 0.15~0.2 秒 拉到 5 次 / 0.3 秒起，并且每次失败换一台新引擎。
            // iOS 刚把音频路由交给 playAndRecord 时，inputNode 的硬件格式要 200~400ms 才生效，
            // 原来三次都挤在同一秒里撞完，必然全失败。
            var started = false
            for attempt in 1...5 {
                do {
                    try engine.start()
                    started = true
                    break
                } catch {
                    onLog?(CWL("麦克风引擎启动失败（第 {1} 次）：{2}", [String(attempt), String(describing: error.localizedDescription)]))
                    if attempt < 5 {
                        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
                        engine.stop()
                        Thread.sleep(forTimeInterval: 0.3 * Double(attempt))
                        engine = AVAudioEngine()
                        converter = nil
                        installTap(slots: slots)
                    }
                }
            }
            if !started {
                // v2.0.3r5：五次都起不来时，再按 iOS 的语音采集模式重来一遍。
                // 'what'(2003329396) 多半是 inputNode 的硬件格式和当前会话模式对不上：
                // 默认模式的采集图和 .measurement（关掉系统音效处理）用的格式不一样，
                // 换模式重开一次是唯一还能自救的办法。
                onLog?(CWL("麦克风引擎五次都没起来，改用 measurement 模式重试"))
                #if os(iOS)
                try? session.setActive(false, options: [])
                Thread.sleep(forTimeInterval: 0.2)
                try? session.setCategory(.playAndRecord, mode: .measurement,
                                         options: [.defaultToSpeaker, .allowBluetooth])
                Thread.sleep(forTimeInterval: 0.1)
                try? session.setActive(true)
                #endif
                if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
                engine.stop()
                engine = AVAudioEngine()
                converter = nil
                installTap(slots: slots)
                for attempt in 1...3 {
                    do {
                        try engine.start()
                        started = true
                        onLog?(CWL("麦克风改用 measurement 模式后启动成功（第 {1} 次）", [String(attempt)]))
                        break
                    } catch {
                        onLog?(CWL("measurement 模式启动仍失败（第 {1} 次）：{2}", [String(attempt), String(describing: error.localizedDescription)]))
                        Thread.sleep(forTimeInterval: 0.3 * Double(attempt))
                    }
                }
            }
            guard started else {
                // v2.0.5r14：以前这里直接 stop()，一次失败整条语音就废了（日志里 20:58:31、
                // 21:01:16 两次都是这样）。现在不放弃：隔 1.2 秒再试，最多 3 次，
                // 期间不再拆会话、不再切类别，只重装 tap 再起引擎。
                self.micRetries += 1
                if self.micRetries <= 3 {
                    onLog?(CWL("mic_start_later 第 {1} 次没起来，1.2 秒后再试（不结束本次语音）", [String(self.micRetries)]))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                        guard let self, self.active else { return }
                        self.captureQueue.async { self.beginCaptureOnWorker() }
                    }
                } else {
                    onLog?(CWL("麦克风连续 4 次起不来，本次语音上行不可用（下次发语音会再试）"))
                    self.micRetries = 0
                    stop()
                }
                return
            }
            self.micRetries = 0
            #if os(iOS)
            let live = engine.inputNode.inputFormat(forBus: 0)
            onLog?(CWL("麦克风环境：category={1} mode={2} 输入={3} Hz/{4} 声道", [
                String(describing: session.category.rawValue), String(describing: session.mode.rawValue),
                String(describing: Int(live.sampleRate)), String(describing: live.channelCount)]))
            #endif
            onLog?(CWL("{1} 麦克风已启动：{2} Hz 单声道", [String(describing: format.name), String(describing: rate)]))
        } catch { onLog?(CWL("无法启动麦克风：{1}", [String(describing: error.localizedDescription)])); stop() }
    }
    /// 起一条 AVCaptureSession 采麦克风。返回 true 表示已经在出数据。
    /// 只碰采集栈，不碰 AVAudioSession 的类别/激活状态。
    private func startAVCapture() -> Bool {
        #if os(iOS)
        if let session = avSession, session.isRunning, avOutput != nil { return true }
        guard AVCaptureDevice.default(for: .audio) != nil else {
            onLog?(CWL("mic_avcapture_no_device 拿不到麦克风设备"))
            return false
        }
        // 上行通道（Opus 编码器 + UDP）先备好，采集一有数据就能直接发。
        do { try prepareUplink() } catch {
            onLog?(CWL("mic_avcapture_uplink_failed {1}", [String(describing: error.localizedDescription)]))
            return false
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) != .denied else {
            onLog?(CWL("mic_avcapture_permission_denied"))
            return false
        }
        let session = AVCaptureSession()
        var committed = false
        session.beginConfiguration()
        session.sessionPreset = .medium
        do {
            guard let device = AVCaptureDevice.default(for: .audio) else { throw ProtocolError.malformed("无麦克风") }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { throw ProtocolError.malformed("采集输入被拒") }
            session.addInput(input)
            let output = AVCaptureAudioDataOutput()
            // 不能设 audioSettings：那是 macOS 才有的接口，iOS 上直接编译报
            // 「'audioSettings' is unavailable in iOS」。iOS 给的是设备原生格式，
            // 统一交给 send() 里的 AVAudioConverter 转成 48k 单声道，多一次重采样但稳。
            output.setSampleBufferDelegate(self, queue: micQueue)
            guard session.canAddOutput(output) else { throw ProtocolError.malformed("采集输出被拒") }
            session.addOutput(output)
            session.commitConfiguration(); committed = true
            session.startRunning()
            guard session.isRunning else { throw ProtocolError.malformed("采集会话没跑起来") }
            avSession = session
            avOutput = output
            let dev = session.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device.localizedName }.first ?? "-"
            onLog?(CWL("mic_avcapture_running device={1} format=48k/1ch/16bit", [dev]))
            return true
        } catch {
            // 只有还没 commit 过才能再 commit，否则 AVCapture 会抛异常直接崩。
            if !committed { session.commitConfiguration() }
            if session.isRunning { session.stopRunning() }
            onLog?(CWL("mic_avcapture_failed {1}，回落 AVAudioEngine 采集", [String(describing: error.localizedDescription)]))
            return false
        }
        #else
        return false
        #endif
    }
    /// 上行准备：Opus 编码器 + UDP 起连接。两条采集路径共用。
    private func prepareUplink() throws {
        if format.isOpus, opusEncoder == nil { opusEncoder = try NativeOpusEncoder(rate: rate) }
        connection.start(queue: .main)
    }
    /// AVCapture 回调（后台 micQueue）：把采集到的 PCM 交给同一条发送链路。
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, failures < 20 else { return }
        guard let buffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.send(buffer)
        }
    }
    /// CMSampleBuffer → AVAudioPCMBuffer。只处理单缓冲（AVCapture 音频就是单缓冲）。
    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        // AVAudioFormat(cmAudioFormatDescription:) 不是 Optional，写成 guard let 会编译失败。
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        var blockBuffer: CMBlockBuffer?
        var list = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: &list,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuffer)
        guard status == noErr else { return nil }
        let target = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let source = UnsafeMutableAudioBufferListPointer(&list)
        for index in 0..<min(target.count, source.count) {
            guard let src = source[index].mData, let dst = target[index].mData else { continue }
            let bytes = min(Int(source[index].mDataByteSize), Int(target[index].mDataByteSize))
            if bytes > 0 { memcpy(dst, src, bytes) }
        }
        return buffer
    }

    /// 装麦克风 tap。格式交给系统自己定（format: nil），转换器等第一次拿到真实 buffer 再建：
    /// 会话刚从 Playback 切到 playAndRecord 时 inputNode 格式还没就绪，提前建会抛「麦克风格式」。
    private func installTap(slots: DispatchSemaphore) {
        guard !installedTap else { return }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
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
    }
    /// 第一次拿到真实 buffer 时按它建转换器，之后一直复用。
    private func makeConverter(for input: AVAudioFormat) -> AVAudioConverter? {
        guard let output = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let made = AVAudioConverter(from: input, to: output) else { return nil }
        converter = made
        onLog?(CWL("麦克风格式已就绪：{1} Hz / {2} 声道 → {3} Hz 单声道", [
            String(describing: Int(input.sampleRate)),
            String(describing: input.channelCount),
            String(describing: rate)]))
        return made
    }

    private func send(_ input: AVAudioPCMBuffer) {
        trackSilence(input)
        let converter: AVAudioConverter
        if let existing = self.converter { converter = existing }
        else if let made = makeConverter(for: input.format) { converter = made }
        else {
            failures += 1
            if failures <= 3 { onLog?(CWL("麦克风转换器建立失败：{1} Hz / {2} 声道", [String(describing: Int(input.format.sampleRate)), String(describing: input.format.channelCount)])) }
            return
        }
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
                micPackets += 1; micBytes += wire.count
                if micPackets == 50 || micPackets % 250 == 0 {
                    onLog?(CWL("mic_udp 已上行 {1} 包 / {2} 字节", [String(micPackets), String(micBytes)]))
                }
                connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.stop() }
                })
            }
        } catch {
            failures += 1
            if failures <= 3 { onLog?(CWL("麦克风转换失败：{1}", [String(describing: error.localizedDescription)])) }
        }
    }
    /// AudioQueue 送来的是 48k / 单声道 / 16bit 原始 PCM，包成 AVAudioPCMBuffer 走同一条
    /// 转换 + Opus 打包 + UDP 上行链路。
    private func feedInt16(_ pointer: UnsafePointer<Int16>, count: Int) {
        guard count > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000,
                                         channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        channel.update(from: pointer, count: count)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.send(buffer)
        }
    }

    private func trackSilence(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        var peak: Float = 0
        for index in 0..<frames {
            let value = abs(channel[index])
            if value > peak { peak = value }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if peak > 0.004 { lastLoudAt = now; return }
        // v2.0.5r11：这里原来「连续 1.2 秒没声音就停麦」——微信里说话中间停顿是常态，
        // 18:10:37 日志就是 mic_udp 刚发 50 包、紧接着 mic_silence_stop 把麦停掉，
        // 后半句直接被吞。现在只在日志里记「安静」，不再停麦；停麦只由 iOS 关流决定。
    }
    func stop() {
        guard active else { return }; active = false
        // v2.0.5r19：采集路径收尾。AVCapture 只停自己的会话，不动 AVAudioSession，
        // 音乐该继续继续（以前一停麦就切类别，音乐必断）。
        if let avOutput { avOutput.setSampleBufferDelegate(nil, queue: nil); self.avOutput = nil }
        if let session = avSession {
            session.stopRunning()
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
            avSession = nil
            onLog?(CWL("mic_avcapture_stopped 仅停采集栈，音频会话与音乐未动"))
        }
        aqMic?.stop(); aqMic = nil
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        engine.stop(); connection.cancel(); converter = nil; pending.removeAll()
        #if os(iOS)
        // v1.8.8：这里不再把类别从 playAndRecord 切回 playback。
        // 实测（1.8.4 日志）四次微信语音，每一次「音频会话恢复为播放」后面 0~2 秒都紧跟
        // 「后台保持恢复失败（音频路由变化 / 后台音频维护）」，CarPlay 102 音频流随即整条重建，
        // 车机 7 条通道掉线重连 —— 用户看到的就是「微信发语音就断连接」。
        // CarMode 同场景不断，因为它 100 流常驻、麦克风一直开着，类别从不来回切。
        // 类别只允许单向走到 playAndRecord（带 mixWithOthers + mode default，不会被当成通话）。
        onLog?(CWL("麦克风已停止（保留 playAndRecord 类别，不再切回播放）"))
        BackgroundKeepAlive.restoreAllAfterCapture()
        #endif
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

/// AAC-LC 解码：AudioConverter + decompression magic cookie，一次喂多包、批量出 PCM。
/// 一包一喂时解码器一直出不了帧（只有预热那一帧），所以先把包攒起来再交出去。
final class AACFrameDecoder {
    private let converter: AudioConverterRef
    private let format: AVAudioFormat
    private let channels: Int
    private let capacity = 1024
    private let outList: UnsafeMutableAudioBufferListPointer
    private var acc = [UInt8]()
    private var descs: [AudioStreamPacketDescription] = []
    private var pending: [Data] = []
    private var current: AACFeed?
    private var delivered = false
    private var failures = 0
    var onLog: ((String) -> Void)?
    private(set) var lastStatus: OSStatus = 0
    private(set) var decodedFrames = 0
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
        _ = AudioConverterSetProperty(created, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), &cookie)
        outList = AudioBufferList.allocate(maximumBuffers: channels)
        for index in 0..<channels {
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: capacity * 4, alignment: 4)
            outList[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(capacity * 4), mData: bytes)
        }
    }
    deinit {
        AudioConverterDispose(converter)
        for index in 0..<channels { outList[index].mData?.deallocate() }
        outList.unsafeMutablePointer.deallocate()
    }
    /// CarMix 改：以前每包单独喂一次 FillComplexBuffer，第一次喂完 inputProc 就报“没数据了”（等于流结束），
    /// AudioConverter 从此认定到 EOS，后面每包都返回 0 帧（日志里「解码=1」永不增长）。
    /// 现在攒 7 个新包再解，并且把上一批最后一包重复放在批首：Reset 后解码器先吃掉这一包做预热，
    /// 输出正好 7168 帧 = 7 个新包，帧率和时间轴都不缺，声音才连续。
    private let batchNew = 1
    func decode(_ payload: Data) -> AVAudioPCMBuffer? {
        guard !payload.isEmpty, payload.count <= 8192 else { return nil }
        pending.append(payload)
        guard pending.count >= batchNew else { return nil }
        let batch = Array(pending.prefix(batchNew))
        guard let output = drain(batch) else {
            pending.removeFirst(min(batchNew, pending.count))
            return nil
        }
        pending.removeFirst(batchNew)
        return output
    }
    private func drain(_ batch: [Data]) -> AVAudioPCMBuffer? {
        var output: AVAudioPCMBuffer?
        let take = batch.count
        acc.removeAll(keepingCapacity: true)
        descs.removeAll(keepingCapacity: true)
        for index in 0..<take {
            let chunk = batch[index]
            descs.append(AudioStreamPacketDescription(mStartOffset: Int64(acc.count), mVariableFramesInPacket: 1024,
                mDataByteSize: UInt32(chunk.count)))
            acc.append(contentsOf: chunk)
        }
        acc.withUnsafeMutableBytes { raw in
            descs.withUnsafeMutableBufferPointer { dp in
                guard let base = raw.baseAddress, let dbase = dp.baseAddress else { return }
                current = AACFeed(data: base, descs: dbase, count: dp.count); delivered = false
                for index in 0..<channels { outList[index].mDataByteSize = UInt32(capacity * 4) }
                var framesOut = UInt32(capacity)
                lastStatus = AudioConverterFillComplexBuffer(converter, aacInput,
                    Unmanaged.passUnretained(self).toOpaque(), &framesOut, outList.unsafeMutablePointer, nil)
                current = nil
                guard lastStatus == noErr, framesOut > 0,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)),
                      let planes = buffer.floatChannelData else { return }
                buffer.frameLength = framesOut
                for index in 0..<min(channels, Int(outList.count)) {
                    guard let data = outList[index].mData else { continue }
                    memcpy(planes[index], data, Int(framesOut) * 4)
                }
                output = buffer
                decodedFrames += Int(framesOut)
            }
        }
        if output == nil {
            failures += 1
            if failures <= 6 {
                onLog?(CWL("AAC 解码失败第 {1} 次：状态 {2}，{3} 包 / {4} 字节",
                    [String(describing: failures), String(describing: lastStatus),
                     String(describing: take), String(describing: acc.count)]))
            }
        }
        return output
    }
    func supply(_ packets: UnsafeMutablePointer<UInt32>, _ ioData: UnsafeMutablePointer<AudioBufferList>,
                _ outDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
        guard let feed = current, !delivered else { packets.pointee = 0; return noErr }
        delivered = true
        let asked = max(1, min(Int(packets.pointee), feed.count))
        let total = Int(feed.descs[asked - 1].mStartOffset) + Int(feed.descs[asked - 1].mDataByteSize)
        let list = UnsafeMutableAudioBufferListPointer(ioData)
        list[0].mNumberChannels = UInt32(channels)
        list[0].mData = feed.data
        list[0].mDataByteSize = UInt32(total)
        packets.pointee = UInt32(asked)
        if let outDescription { outDescription.pointee = feed.descs }
        return noErr
    }
}

/// 一次交给 AudioConverter 的连续包块。
private final class AACFeed {
    let data: UnsafeMutableRawPointer
    let descs: UnsafeMutablePointer<AudioStreamPacketDescription>
    let count: Int
    init(data: UnsafeMutableRawPointer, descs: UnsafeMutablePointer<AudioStreamPacketDescription>, count: Int) {
        self.data = data; self.descs = descs; self.count = count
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
