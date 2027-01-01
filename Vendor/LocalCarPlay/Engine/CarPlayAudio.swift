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
    /// v2.1.9：语音采集是否进行中（给 102 看门狗守卫用）。
    /// NativeMicrophone 是文件内 private，跨文件只能从这个入口问。
    static var voiceCapturingNow: Bool { NativeMicrophone.voiceCapturingNow }
    /// v2.3.6（P0-B 3a）：区分「真语音采集中」与「热栈待命」。
    static var voiceCaptureHasAudio: Bool { NativeMicrophone.voiceCaptureHasAudio }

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
                CarLifeDiag.shared.audioPacketArrived(streamType: 102, bytes: packet.samples.count,
                                                     isSilentFill: true, peak: 0)
                silentFill(packet: packet, arrival: arrival)
                return
            }
            decoded += 1
            sampledFrames = buffer.frameLength
            let peak = Self.peak(of: buffer)
            CarLifeDiag.shared.audioPacketArrived(streamType: 102, bytes: packet.samples.count,
                                                 isSilentFill: peak < 0.0005, peak: peak)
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
                // v2.1.6（21:03 日志）：这一支是「声音又回 iPhone」的真凶。
                // 21:04:40 routeChange reason=override outs=[扬声器|Speaker]，就是这里调了
                // overrideOutputAudioPort(.speaker)。CarPlay 互联时输出是 CarAudio（不是蓝牙），
                // 于是每次 startPlayback 都把音乐抢到手机扬声器上。CarAudio 在就直接用，绝不 override。
                if ports.contains(where: { $0.portType == .carAudio }) {
                    onLog?(CWL("音频输出走 CarPlay 配件（CarAudio），不做扬声器 override"))
                } else {
                    // v2.1.9（22:18 日志）：22:19:28 / 22:19:34 两次 routeChange reason=override
                    // outs=[扬声器|Speaker]，就是旧代码在这个 else 里改 playAndRecord 再 override 出来的。
                    // 语音刚停时配件路由还没回来，读一次 currentRoute 只看到 Speaker 就判「没接车机」，
                    // 于是把音乐永久搬到手机扬声器 —— 用户听到的就是「声音还留在手机上」。
                    // 这个 App 的输出目标只有一个：CarLife 车机。路由暂时不在就保持 playback 等它回来，
                    // 绝不抢扬声器（真要手机外放，用户可以在设置里选「手机外放」）。
                    onLog?(CWL("配件路由暂未就绪（当前 {1}），保持播放类别等它回来，不 override 扬声器",
                        [ports.map { $0.portType.rawValue }.joined(separator: ", ")]))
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
    /// v2.0.5r28：这次语音是否已经把会话切到采集模式（用于「先彻底停用」那一步）。
    /// v2.1.9：给 ProbeModel 的 102 看门狗用 —— 语音采集期间不许重建整条链路。
    static var voiceCapturingNow = false
    /// v2.3.6（P0-B 3a）：最近一次「真的有声音」的上行时刻。
    /// 热栈待命（100 流挂着、没人说话）不算语音采集中 —— 2.3.5 把两者混成一个
    /// voiceCapturingNow，于是 03:24:56 一 SETUP 就恒真，11 次代播全被它压掉。
    fileprivate static var lastLoudUplinkAt: TimeInterval = 0
    /// 上行有真实语音才算「采集中」。3 秒内没响过就当作热栈待命。
    static var voiceCaptureHasAudio: Bool {
        guard voiceCapturingNow, lastLoudUplinkAt > 0 else { return false }
        return ProcessInfo.processInfo.systemUptime - lastLoudUplinkAt < 3.0
    }
    private var micModeActive = false
    private var avSession: AVCaptureSession?
    /// v2.2.6：每次 startMicCapture 自增，用来作废上一条语音留下的延时拆栈/退回动作。
    private var hotToken = 0
    /// v2.2.9（语音补丁 P0-4 新 a：会话级常驻热栈）。
    /// 100 流每条语音都会重建、实例随流销毁，栈挂在静态上才能跨语音复用：
    /// 语音来时只把 sampleBuffer delegate 换成当前实例（0 空窗），语音收尾不拆。
    /// 只在 CarPlay 断开 / 会话结束 / 进后台被系统回收时由 releaseHotStack 释放。
    fileprivate static var hotStack: AVCaptureSession?
    fileprivate static var hotOutput: AVCaptureAudioDataOutput?
    fileprivate static var hotQueue: DispatchQueue?
    fileprivate static var onHotLog: ((String) -> Void)?
    fileprivate static var hotStackRunning: Bool { hotStack?.isRunning == true }
    /// v2.2.9（P0-4 新 c）：本轮语音 SETUP 100 的时刻，用来量「首个真实 Opus 包」耗时。
    fileprivate static var voiceSetupAt: TimeInterval?
    fileprivate static var firstPacketLogged = false
    private var avOutput: AVCaptureAudioDataOutput?
    /// v2.2.5（用户 01:48 日志 P0-a）：语音收尾退回 playback 要躲开 iOS 的重排窗口。
    /// 原来一句说完立刻切 playback，下一句 1 秒内又切回 playAndRecord，两次类别切换就把
    /// 102 流拆了两次（日志里 102 TEARDOWN 与 SETUP 间隔只有 87~1761ms）。
    /// 现在延迟 350ms 再退回，期间若又来了新的 100 流就取消，不来回折腾类别。
    private var pendingPlaybackRestore: DispatchWorkItem?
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
    /// v2.0.5r28（用户 2026-12-30 给定实现）：收到 100 流 SETUP 就干净重建一次采集，
    /// 不在上一次残留的会话/引擎上接着改。
    private func beginCaptureOnWorker() {
        #if os(iOS)
        // 录音期间音乐让出（用户要求），也把占着音频 I/O 的播放图停掉，
        // 否则下面 setActive(false) / setCategory 会被 iOS 拒。
        // v2.2.0（23:00 日志）：不再让出音乐、不再等引擎松 I/O。
        // 23:01:12 的证据：第 2 句采麦时正好撞上「后台保持切换 AVAudioEngine（第 3 次）／
        // 后台投屏音轨已恢复（第 4 次）」，两条抢同一条音频 I/O，setCategory 必被拒；
        // 音乐被打成 status=2 暂停 → 102 流没了音频 → iOS 自己 TEARDOWN 102 →
        // 23:01:36 之后 1s 聚合归零、23:01:41 七条通道整体重连，就是用户说的「第三句断连接」。
        // 现在采集只走 AVCapture，会话和音乐一概不动。
        do {
            try startMicCapture()
            onLog?(CWL("{1} 麦克风已启动：{2} Hz 单声道（采集栈=AVCapture）", [
                String(describing: format.name), String(describing: rate)]))
        } catch {
            // 用户裁定：一次干净重建仍失败就直接上报，不再原地连测 measurement、
            // 也不再五次重试同一台引擎。
            logSessionSnapshot(stage: "mic_capture_failed", error: error)
            onLog?(CWL("本次语音上行不可用：{1}", [String(describing: error.localizedDescription)]))
        }
        #else
        onLog?(CWL("麦克风采集需要使用 iPhone/iPad 目标"))
        #endif
    }

    /// v2.2.0：语音采集不再碰 AVAudioSession 类别、不再激活会话、不再抢首选输入。
    /// 依据（三条实测）：
    /// ① 2.1.6 首条语音日志里 cat 还是 Playback，AVCapture 照样 running 成功 —— 说明
    ///    AVCaptureSession 有自己的采集栈，根本不需要 playAndRecord；
    /// ② 2.1.9 第 1 句切成功、第 2 句被后台保活音轨抢 I/O 后必失败；
    /// ③ 每切一次类别，配件路由被拆一次，音乐变静音帧，102 流被 iOS TEARDOWN，整条链路重连。
    /// 所以这里只做三件事：记下 dataPort、备好上行、起 AVCapture。
    private func startMicCapture() throws {
        #if os(iOS)
        // v2.2.5：新语音进来，作废上一条的延迟退回，避免 350ms 内类别来回切。
        pendingPlaybackRestore?.cancel()
        pendingPlaybackRestore = nil
        let startedAt = ProcessInfo.processInfo.systemUptime
        // v2.2.6（用户收口单：第一句没声）：先把「正在采音」标志置上。
        // BackgroundKeepAlive 的中断处理读它决定让不让位，置晚了那一手已经把音频会话抢走
        // （02:36:52 就是 mic_category_switch_failed 与 background_yield 同秒）。
        NativeMicrophone.voiceCapturingNow = true
        hotToken &+= 1
        NativeMicrophone.voiceSetupAt = startedAt
        NativeMicrophone.firstPacketLogged = false
        // v2.2.9（语音补丁 P0-4 新 a）：会话级热栈还在跑 → 只换 delegate 放行上行。
        // 不切类别、不起栈、不等 100ms，SETUP 100 之后第一帧就是真实包（不再有 45 字节空窗）。
        if let stack = NativeMicrophone.hotStack, stack.isRunning,
           let out = NativeMicrophone.hotOutput, let q = NativeMicrophone.hotQueue {
            active = true
            micModeActive = true
            avSession = stack
            avOutput = out
            out.setSampleBufferDelegate(self, queue: q)
            try prepareUplink()
            onLog?(CWL("mic_hot_reuse 会话级热栈在跑，只放行上行：0 空窗、不切类别"))
            CarLifeDiag.shared.micStage("hot_reuse", error: nil, device: "内置麦",
                                        format: "attempt=1 waited=0ms")
            return
        }
        // v2.2.6（P0-3 空闲保热）：上一句留下的采集栈还在跑就直接复用：
        // attempt=1、不切音频类别、不动音乐路由 —— 「隔一会儿再开口又没声」就是冷启动造成的。
        if let warm = avSession, warm.isRunning, hasBuiltInMicrophoneInput(warm) {
            try prepareUplink()
            onLog?(CWL("mic_hot_reuse 热备采集栈仍在跑，直接复用：attempt=1、不切类别"))
            CarLifeDiag.shared.micStage("hot_reuse", error: nil, device: "内置麦", format: "attempt=1")
            return
        }
        let session = AVAudioSession.sharedInstance()
        // v2.2.6：先激活、再切类别（CarMode 的顺序）。反着做时 iOS 还要再重排一次输入端口，
        // 日志里就是「类别切完 ins=[] → AVCapture 起不来」的那一串 560557684（!act）。
        try? session.setActive(true)
        if session.category != .playAndRecord {
            // v2.2.9（P0-4 新 b）：统一走串行化+去重入口；刻意不带 .defaultToSpeaker ——
            // 带了音乐就全程打手机扬声器（2.2.7 语音期间 outs=[Speaker]）。
            NativeMicrophone.setCategorySerialized(.playAndRecord,
                options: [.mixWithOthers, .allowBluetoothA2DP], log: onLog)
            CarLifeDiag.shared.sessionStage("mic_category_switch", error: nil)
        }
        // 串行：类别切完再激活，激活后等 100ms 让输入端口真的挂上内置麦。
        // 不等就会出现「类别是 PlayAndRecord 但 ins=[]」，AVCapture 依旧起不来。
        try? session.setActive(true)
        Thread.sleep(forTimeInterval: 0.1)
        // v2.3.10（P0）：只把「真内置麦」设为首选输入。原来这里按 portType 取第一个，
        // 车机口与内置麦在某些排列下都会被报成 builtInMic，一旦选中车机口就把
        // 车机音频输入占死，102 直接被拆（03:22:09→03:23:18，69264ms）。
        if let port = session.availableInputs?.first(where: {
            $0.portType == .builtInMic && !Self.looksLikeAccessoryMic($0.portName)
        }) {
            try? session.setPreferredInput(port)
        }
        NativeMicrophone.voiceCapturingNow = true
        logSessionSnapshot(stage: "category_ready", error: nil)
        CarLifeDiag.shared.sessionStage("category_ready", error: nil)
        try prepareUplink()
        guard startAVCapture() else {
            throw NSError(domain: "CarMixMic", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "AVCapture 起不来（详见 mic_avcapture_failed）"])
        }
        // v2.2.6：SETUP 100 → 真的能采音的实测耗时，验收口径 ≤200ms。
        let readyMS = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        onLog?(CWL("mic_ready_ms SETUP100→可采音 {1} ms", [String(readyMS)]))
        #else
        throw NSError(domain: "CarMixMic", code: -2,
                      userInfo: [NSLocalizedDescriptionKey: "非 iOS 目标"])
        #endif
    }

    /// v2.2.6：热备复用判定 —— 只认内置麦，配件输入（CarAudio）一律不算。
    private func hasBuiltInMicrophoneInput(_ session: AVCaptureSession) -> Bool {
        session.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.deviceType == .builtInMicrophone }
    }

    /// 失败时打完整音频会话快照，不再只报一个裸错误码。
    private func logSessionSnapshot(stage: String, error: Error?) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let code = error.map { String(($0 as NSError).code) } ?? "-"
        let inputs = session.availableInputs?.count ?? -1
        let route = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: "/")
        let ins = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: "/")
        onLog?(CWL("[mic] stage={1} err={2} cat={3} mode={4} rate={5} inputs={6} route={7} in={8}", [
            stage, code, session.category.rawValue, session.mode.rawValue,
            String(describing: Int(session.sampleRate)), String(inputs), route, ins]))
        #endif
    }

    private func startAVCapture() -> Bool {
        #if os(iOS)
        // v2.1.1：19:48 日志的三条语音里只有第二条成，差别就在「起之前先把上一套采集栈彻底拆掉」。
        // 第一条直接起 → `mic_avcapture_failed 采集会话没跑起来`；第二条前面刚好有一次 stop → 成。
        // 所以这里每次都先拆干净，再起。
        teardownAVCapture()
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
        // 一次干净重建仍失败时再来一次（AVCapture 首次 startRunning 偶发不跑起来，DiPlay 也是这么兜的）。
        // v2.2.5（用户 01:48 日志：mic_avcapture_failed ×36、4 连败/轮）：4 次硬测改成 3 次、
        // 且每次退避翻倍（0.35s / 0.9s），避免在 iOS 重排音频路由的 200ms 窗口里硬撞 4 次全灭。
        for attempt in 1...3 {
            if attempt > 1 {
                teardownAVCapture()
                Thread.sleep(forTimeInterval: attempt == 2 ? 0.35 : 0.9)
            }
            if let built = buildAVCapture(attempt: attempt) { return built }
        }
        return false
        #else
        return false
        #endif
    }

    /// 建一套全新的 AVCapture 采集（只在 captureQueue 上调用）。
    private func buildAVCapture(attempt: Int) -> Bool? {
        #if os(iOS)
        let session = AVCaptureSession()
        var committed = false
        session.beginConfiguration()
        session.sessionPreset = .medium
        do {
            // v2.1.8（21:30 日志）：第二条语音 `device=CarPlay车载` —— 内置麦取不到时
            // 这里退回了 AVCaptureDevice.default(for: .audio)，拿到的是 CarAudio 配件输入，
            // 采出来全是静音，对方必然听不到。现在只认内置麦，取不到就上报，绝不退回配件输入。
            guard let device = Self.preferredBuiltInMic() else {
                throw ProtocolError.malformed("内置麦不可用（配件路由占用中）")
            }
            // v2.1.6（21:03 日志）：这里原来直接 AVCaptureDeviceInput(device:)，第二条语音必崩。
            // 它抛的是 Objective-C 异常，Swift 的 throws 拦不住，进程直接被杀。
            var reason: NSString?
            guard let input = CarMixSafeCaptureInput(device, &reason) else {
                onLog?(CWL("mic_input_exception device={1} reason={2}", [
                    device.localizedName, (reason as String?) ?? "-"]))
                throw ProtocolError.malformed("采集输入初始化异常")
            }
            guard session.canAddInput(input) else { throw ProtocolError.malformed("采集输入被拒") }
            session.addInput(input)
            let output = AVCaptureAudioDataOutput()
            // 不能设 audioSettings：那是 macOS 才有的接口。iOS 给的是设备原生格式，
            // 统一交给 send() 里的 AVAudioConverter 转成 48k 单声道。
            output.setSampleBufferDelegate(self, queue: micQueue)
            guard session.canAddOutput(output) else { throw ProtocolError.malformed("采集输出被拒") }
            session.addOutput(output)
            session.commitConfiguration(); committed = true
            session.startRunning()
            // startRunning 是异步生效的：刚调用完 isRunning 常常还是 false，
            // 原来这里立刻判断就判死（第一条语音就是这么失败的）。轮询等它真跑起来。
            // v2.1.6：第一次 startRunning 在配件音频路由刚建立时基本不跑起来，
            // 原来等满 1500ms 才判死 —— 首条语音的开头就这样被吞掉 1.5 秒。
            // 现在只等 500ms，不跑立刻拆栈重建（第二次实测 0ms 就 running）。
            var waited = 0
            while !session.isRunning && waited < 500 {
                Thread.sleep(forTimeInterval: 0.05); waited += 50
            }
            guard session.isRunning else {
                if !committed { session.commitConfiguration() }
                session.stopRunning()
                throw ProtocolError.malformed("采集会话没跑起来")
            }
            avSession = session
            avOutput = output
            let dev = session.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device.localizedName }.first ?? "-"
            onLog?(CWL("mic_avcapture_running device={1} attempt={2} waited={3}ms format=48k/1ch/16bit", [
                dev, String(attempt), String(waited)]))
            // v2.3.9（P0-4）：CarPlay 会话激活时 AVCaptureDevice.default(.builtInMicrophone)
            // 会把车机的虚拟音频口一起报成「内置麦」—— 02:51:34 拿到的就是「CarPlay车载」。
            // 这里只做判定与标注，不改选设备的顺序：能不能拿到真内置麦取决于 iOS 有没有
            // 把麦让出来，得按实测日志判断，不能在代码里硬猜。
            if Self.looksLikeAccessoryMic(dev) {
                onLog?(CWL("mic_device_is_accessory device={1} 这不是 iPhone 内置麦，采到的多半是静音", [dev]))
            }
            CarLifeDiag.shared.micStage("running", error: nil, device: dev,
                                        format: "48k/1ch/16bit waited=\(waited)ms attempt=\(attempt)")
            return true
        } catch {
            if !committed { session.commitConfiguration() }
            if session.isRunning { session.stopRunning() }
            onLog?(CWL("mic_avcapture_failed attempt={1} {2}", [
                String(attempt), String(describing: error.localizedDescription)]))
            CarLifeDiag.shared.micStage("failed", error: error, device: "-",
                                        format: "attempt=\(attempt)")
            return nil
        }
        #else
        return nil
        #endif
    }

    /// v2.1.6：只认 iPhone 内置麦克风。原来 AVCaptureDevice.default(for: .audio) 会拿到
    /// CarPlay 配件的 CarAudio 输入（日志里 ins=[CarPlay车载|CarAudio]），这种虚拟输入
    /// 既采不到人声，还会让 AVCaptureSession 起不来。用户要求「微信语音让 iPhone 自己录」。
    static func preferredBuiltInMic() -> AVCaptureDevice? {
        // v2.3.10（P0）：原来这里是「default 拿第一个就返回」，而 CarPlay 会话激活时
        // `AVCaptureDevice.default(.builtInMicrophone)` 报回来的正是车机的虚拟口
        // 「CarPlay车载」—— 03:22:16 热栈装的就是它，把车机音频输入占死，
        // 102 从 03:22:09 一直拆到 03:23:18（gapFromTeardownMs=69264），
        // 而同一秒的路由快照里 `ins=2` 说明系统同时给了两路输入：
        //   ins=[iPhone麦克风|MicrophoneBuiltIn] / ins=[CarPlay车载|CarAudio]
        // 所以不再「取第一个」，而是列全部候选、剔掉配件口、只认真内置麦。
        // 拿不到真麦时返回 nil（上层不装栈、不起采集），宁可这一句没声，
        // 也绝不占车机口把画面拆了。
        let candidates = builtInMicCandidates()
        let names = candidates.map { $0.localizedName }.joined(separator: "/")
        onHotLog?("mic_candidates count=\(candidates.count) names=[\(names)]")
        guard let real = candidates.first(where: { !looksLikeAccessoryMic($0.localizedName) }) else {
            // v2.3.10：区分两种失败 —— 系统有没有把内置麦作为「端口」给出来。
            // sessionPortHasBuiltin=1 但 AVCaptureDevice 拿不到，说明是 AVCapture 层被占；
            // =0 说明 iOS 连端口都没让出来，那只能等通话/录音结束后再说。
            let sessionPortHasBuiltin = (AVAudioSession.sharedInstance().availableInputs ?? [])
                .contains { $0.portType == .builtInMic && !looksLikeAccessoryMic($0.portName) }
            onHotLog?("mic_candidates_no_real 候选里没有 iPhone 内置麦，只有配件口：[\(names)] sessionPortHasBuiltin=\(sessionPortHasBuiltin ? 1 : 0) 不装栈、不占车机口")
            return nil
        }
        if looksLikeAccessoryMic(candidates.first?.localizedName ?? "") {
            onHotLog?("mic_candidates_pick_builtin skipped=[\(candidates.first?.localizedName ?? "-")] pick=\(real.localizedName)")
        }
        return real
    }

    /// 列出所有 builtInMicrophone 候选，去重。默认设备与 DiscoverySession 各报一份时合并。
    static func builtInMicCandidates() -> [AVCaptureDevice] {
        var result: [AVCaptureDevice] = []
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInMicrophone],
                                                         mediaType: .audio,
                                                         position: .unspecified)
        for device in discovery.devices { result.append(device) }
        if let def = AVCaptureDevice.default(.builtInMicrophone, for: .audio, position: .unspecified),
           !result.contains(where: { $0.uniqueID == def.uniqueID }) {
            result.insert(def, at: 0)
        }
        return result
    }

    /// v2.3.9（P0-4）：车机/配件路由的虚拟麦在设备名里带这些字样，iPhone 内置麦不会带。
    /// v2.3.10 起参与选设备：只在「真内置麦」里挑，选不到就不装栈。
    static func looksLikeAccessoryMic(_ name: String) -> Bool {
        let blocked = ["CarPlay", "CarAudio", "车载", "车机", "Head Unit", "AirPlay"]
        return blocked.contains { name.localizedCaseInsensitiveContains($0) }
    }

    /// 拆掉当前采集栈。AVCapture 的 start/stop 必须在同一条串行队列上，否则会直接抛
    /// NSInternalInconsistencyException 崩掉 —— 19:49:42 那条 `last_exit=abnormal` 就是
    /// 第三条语音时主线程 stop、采集团队 start 撞在一起造成的。
    private func teardownAVCapture() {
        #if os(iOS)
        guard let session = avSession else {
            if let output = avOutput { output.setSampleBufferDelegate(nil, queue: nil); avOutput = nil }
            return
        }
        if let output = avOutput { output.setSampleBufferDelegate(nil, queue: nil); avOutput = nil }
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        session.commitConfiguration()
        avSession = nil
        onLog?(CWL("mic_avcapture_stopped 仅停采集栈，音频会话与音乐未动"))
        #endif
    }

    #if os(iOS)
    /// v2.2.9（P0-4 新 b）：setCategory 全局串行化 + 同目标去重。
    /// 以前 Playback ↔ PlayAndRecord 来回切：语音结束切回播放、下一句再切回来，
    /// 每切一次 iOS 重排输入端口（mic_category_switch_failed 560557684）和配件路由（-50）。
    /// 现在只允许切到常驻目标，同目标直接 noop。
    fileprivate static let categoryLock = NSLock()
    fileprivate static func setCategorySerialized(_ target: AVAudioSession.Category,
                                      options: AVAudioSession.CategoryOptions,
                                      log: ((String) -> Void)?) {
        categoryLock.lock()
        defer { categoryLock.unlock() }
        let session = AVAudioSession.sharedInstance()
        if session.category == target {
            log?("audio_category_noop 已是 \(target.rawValue)，同目标去重不切")
            return
        }
        do {
            try session.setCategory(target, mode: .default, options: options)
            log?("audio_category_set \(target.rawValue)")
        } catch {
            log?("audio_category_failed \(target.rawValue) \(error.localizedDescription)")
        }
    }

    /// v2.2.9（语音补丁 P0-4 新 a）：会话建立后一次把音频会话＋采集栈备好并挂起。
    /// 单一常驻类别 playAndRecord（可录可播），全程不再来回切；刻意不带 .defaultToSpeaker ——
    /// 带了音乐就全程打到手机扬声器（2.2.7 语音期间 outs=[Speaker] 就是它）。
    /// 内部有 startRunning 的同步等待，调用方需在后台队列。
    fileprivate static func armHotStack() {
        let log = onHotLog
        if hotStackRunning, hotStack?.inputs.contains(where: {
            ($0 as? AVCaptureDeviceInput)?.device.deviceType == .builtInMicrophone
        }) == true {
            log?("voice_hotstack_ready already_running 采集栈已在跑，直接复用")
            return
        }
        releaseHotStack(reason: "arm_reset")
        // v2.3.10（P0）：先确认「能拿到 iPhone 内置麦」再动音频会话。
        // 拿不到就整段放弃：不切类别、不装栈、不占车机口 —— 保画面优先。
        // 原来顺序反了（先切 playAndRecord 再找麦），找不到麦时类别已经挂在
        // playAndRecord 上却没输入，既采不到音又搅乱路由。
        guard let device = preferredBuiltInMic() else {
            log?("voice_hotstack_no_real_mic 没有 iPhone 内置麦可达，不切类别、不装栈、不占车机口（画面优先）")
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(true)
        if session.category != .playAndRecord {
            setCategorySerialized(.playAndRecord,
                                  options: [.mixWithOthers, .allowBluetoothA2DP], log: log)
        }
        try? session.setActive(true)
        // v2.3.10（P0）：同 startMicCapture —— 首选输入只认真内置麦，别选到车机口。
        if let port = session.availableInputs?.first(where: {
            $0.portType == .builtInMic && !looksLikeAccessoryMic($0.portName)
        }) {
            try? session.setPreferredInput(port)
        }
        guard let input = try? AVCaptureDeviceInput(device: device) else {
            log?("voice_hotstack_input_failed 内置麦装不进去")
            return
        }
        let stack = AVCaptureSession()
        stack.beginConfiguration()
        guard stack.canAddInput(input) else {
            log?("voice_hotstack_input_rejected 采集会话拒收内置麦")
            return
        }
        stack.addInput(input)
        let out = AVCaptureAudioDataOutput()
        guard stack.canAddOutput(out) else {
            log?("voice_hotstack_output_rejected 采集会话拒收音频输出")
            return
        }
        stack.addOutput(out)
        stack.commitConfiguration()
        stack.startRunning()
        var waited = 0
        while !stack.isRunning, waited < 400 {
            Thread.sleep(forTimeInterval: 0.02)
            waited += 20
        }
        guard stack.isRunning else {
            log?("voice_hotstack_start_failed 400ms 内采集栈没跑起来")
            return
        }
        hotStack = stack
        hotOutput = out
        hotQueue = DispatchQueue(label: "carmix.mic.hotstack")
        let route = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: "/")
        let inputs = session.availableInputs?.count ?? -1
        log?("voice_hotstack_armed category=\(session.category.rawValue) route=\(route) ins=\(inputs) mic=\(device.localizedName) accessory=\(looksLikeAccessoryMic(device.localizedName) ? 1 : 0) 常驻可采音，等 100 到来")
    }

    /// 只在 CarPlay 断开 / 会话结束 / 进后台被系统回收时调用；语音收尾不调它。
    fileprivate static func releaseHotStack(reason: String) {
        guard let stack = hotStack else { return }
        hotOutput?.setSampleBufferDelegate(nil, queue: nil)
        if stack.isRunning { stack.stopRunning() }
        stack.beginConfiguration()
        for input in stack.inputs { stack.removeInput(input) }
        for output in stack.outputs { stack.removeOutput(output) }
        stack.commitConfiguration()
        hotStack = nil
        hotOutput = nil
        hotQueue = nil
        onHotLog?("voice_hotstack_released reason=\(reason)")
    }
    #endif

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
                // v2.2.9（P0-4 新 c）：首句必须是真实 Opus 包，3/45 字节静音包不算。
                if !NativeMicrophone.firstPacketLogged, payload.count > 12,
                   let setup = NativeMicrophone.voiceSetupAt {
                    NativeMicrophone.firstPacketLogged = true
                    let ms = Int((ProcessInfo.processInfo.systemUptime - setup) * 1000)
                    onLog?(CWL("mic_first_packet SETUP100→首个真实 Opus 包 {1} ms（{2} 字节，验收 ≤200）",
                               [String(ms), String(payload.count)]))
                }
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
        if peak > 0.004 { lastLoudAt = now; NativeMicrophone.lastLoudUplinkAt = now; return }
        // v2.3.6（P0-B 3b）：100 流一路挂着却没人说话 —— 主动收上行。
        // 本轮 mic_udp 从 50 包涨到 11500 包 / 1.02MB，全段没有任何真实语音判定，
        // 100 流从 03:24:56 挂到 03:28:49 不结束，voiceCapturingNow 就永远为真。
        // 判据用「SETUP 之后连续 45 秒没有真实声音」，不是「没包」（静音包一直在发）。
        if let setup = NativeMicrophone.voiceSetupAt, now - setup > 45,
           now - lastLoudAt > 45 {
            onLog?(CWL("mic_uplink_idle sinceSetupMs={1} 连续 45 秒无真实语音，主动收上行（热栈保留）",
                       [String(Int((now - setup) * 1000))]))
            NativeMicrophone.lastLoudUplinkAt = 0
            stop()
            return
        }
        // v2.0.5r11：这里原来「连续 1.2 秒没声音就停麦」——微信里说话中间停顿是常态，
        // 18:10:37 日志就是 mic_udp 刚发 50 包、紧接着 mic_silence_stop 把麦停掉，
        // 后半句直接被吞。现在只在日志里记「安静」，不再停麦；停麦只由 iOS 关流决定。
    }
    func stop() {
        guard active else { return }
        active = false
        // v2.2.9（语音补丁 P0-4 新 a）：收尾只停上行编码。
        // 旧逻辑在这里 teardownAVCapture + 350ms 后退回 .playback，正是每轮 SETUP 100 前
        // 1~2 秒空窗、mic_category_switch_failed 560557684 ×4、-50 ×3 的来源。
        // 现在采集栈与类别会话级常驻，收尾不 setCategory、不拆 AVCapture、不退回播放。
        micModeActive = false
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        engine.stop(); connection.cancel(); converter = nil; pending.removeAll()
        NativeMicrophone.voiceCapturingNow = false
        #if os(iOS)
        // v2.3.10（P1 口径统一）：xingge 7.log 03:23:18 同秒既有「类别退回播放」又有本行
        // 「类别保持」，两句话互相打架。现在如实上报三件事：只停了上行编码、
        // 会话类别有没有动、采集栈还在不在。热栈在跑就照实说在跑。
        let hotAlive = NativeMicrophone.hotStackRunning
        let cat = AVAudioSession.sharedInstance().category.rawValue
        onLog?(CWL("mic_uplink_paused 收尾只停上行：category={1} hotstack={2} 类别未切换、AVCapture 未拆",
                   [cat, hotAlive ? "running" : "idle"]))
        BackgroundKeepAlive.restoreAllAfterCapture()
        #endif
    }

    func schedulePlaybackRestore() {
        // v2.2.9：语音收尾不再退回 playAndRecord → playback，本函数保留只为兼容调用点，
        // 实际不再做任何类别切换（常驻类别由热栈负责）。
        onLog?(CWL("mic_stop_keep_category 收尾不动会话（会话级常驻类别）"))
    }
}

/// v2.2.9（语音补丁 P0-4 新 a）：对外入口挂在 CarPlayAudio 上（ProbeModel 只认它），
/// 实现放在 NativeMicrophone 的静态热栈里 —— 采集栈要跨 100 流复用，必须挂在静态上。
extension CarPlayAudio {
    #if os(iOS)
    static func armVoiceHotStack() {
        DispatchQueue.global(qos: .userInitiated).async { NativeMicrophone.armHotStack() }
    }
    static func releaseVoiceHotStack(reason: String) {
        NativeMicrophone.releaseHotStack(reason: reason)
    }
    /// v2.3.9（P0-4）：CarLife 会话结束时**不**释放语音热栈，只落一条说明。
    /// 热栈是挂在 CarPlay 会话上的「会话级常驻」：CarLife 断开时 CarPlay 侧可能还在反复要麦，
    /// 这时候把栈拆了，下一轮就得重新切类别 + 起栈（02:52:43~46 实测 800~1600ms，
    /// 采集设备还会退成配件麦）。真正该释放的只有用户主动停止和 CarPlay 断开两处。
    static func keepVoiceHotStackForSessionEnded() {
        if NativeMicrophone.hotStackRunning {
            NativeMicrophone.onHotLog?("voice_hotstack_kept reason=carlife_session_ended 会话级常驻，CarLife 断开不拆栈")
        }
    }
    static var hotLog: ((String) -> Void)? {
        get { NativeMicrophone.onHotLog }
        set { NativeMicrophone.onHotLog = newValue }
    }
    static var voiceHotStackRunning: Bool { NativeMicrophone.hotStackRunning }
    #endif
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
