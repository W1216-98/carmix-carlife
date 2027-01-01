// SPDX-License-Identifier: GPL-3.0-or-later
// Native event/video session adapted from PlayPort's AirPlaySession and media engine.
import Foundation
import CryptoKit
import AVFoundation

final class CarPlayMediaSession {
    /// Shared by media instances on one pair-verified RTSP connection, including full TEARDOWN.
    final class VerifiedMediaStreams {
        enum Refusal: Error { case reusedID, exhausted }
        private var screenIDs: Set<UInt64> = []
        private var eventAccepted = false
        func claimEvent() -> Bool {
            guard !eventAccepted else { return false }
            eventAccepted = true
            return true
        }
        func checkScreenID(_ id: UInt64) throws {
            guard !screenIDs.contains(id) else { throw Refusal.reusedID }
            // Bound storage per verified control session without evicting retired IDs.
            guard screenIDs.count < 4096 else { throw Refusal.exhausted }
        }
        func rememberScreenID(_ id: UInt64) { screenIDs.insert(id) }
    }
    private let queue: DispatchQueue
    private let verifiedStreams: VerifiedMediaStreams?
    private let secret: SymmetricKey
    private let peerAddress: String
    private var eventListener: MediaTCPListener?
    private var videoListener: MediaTCPListener?
    private var event: MediaTCPConnection?
    private var video: MediaTCPConnection?
    private var timing: MediaTiming?
    private var audio: [Int: CarPlayAudio] = [:]
    private var hadAudio = false
    private let audioEnabled: Bool
    private let hevc: Bool
    private var eventCipher: ControlCipher?
    private var eventParser = RTSPParser(allowResponses: true)
    private var screen: ScreenStream?
    private var screenConnectionID: UInt64?
    private var cseq = 0
    private var videoPackets = 0
    private var videoBytes = 0
    private(set) var videoSourceID: UUID?
    private(set) var videoSourceActive = false
    var onLog: ((String) -> Void)?
    /// v2.2.5（用户 01:48 日志 P0-a）：102 TEARDOWN 的 hold 上限令牌。
    /// 每次 102 被拆就 +1，并排一个 2.5 秒定时；期间重新 SETUP 102 会再 +1 把旧定时作废。
    /// 只做观测与状态收敛，不重建、不停画面。
    private var holdToken = 0
    /// v2.0.3r7：先放音、后开麦的间隔（对齐 CarMode 的 1.7 秒）。
    /// v2.0.5r11：取消 1.5 秒延迟。iOS 的 100 流只活 1~2 秒，延迟等于整句都错过。
    static var voiceUplinkDelay: TimeInterval = 0
    /// 麦克风静音判定「这句录完了」：往上告诉接收器，把音乐让位结束、补播放键。
    var onVoiceFinished: (() -> Void)?
    var onBrowserAudio: ((Int, AVAudioPCMBuffer, UInt64) -> Void)?
    var onUSBAudio: ((CarPlayPCMDescriptor, AVAudioPCMBuffer, UInt64) -> Void)?
    var onUSBAudioEnd: ((UUID) -> Void)?
    private var audioDescriptors: [Int: CarPlayPCMDescriptor] = [:]
    /// v1.9.1：记住每条音频流当前的 streamConnectionID，用来分辨「同一条流重新 SETUP」
    /// 和「真的换了一条流」。微信一次语音 iOS 会连发多条 type=100 SETUP。
    private var audioConnectionIDs: [Int: UInt64] = [:]
    private func stopAudio(_ type: Int) {
        audio.removeValue(forKey: type)?.stop()
        audioConnectionIDs.removeValue(forKey: type)
        if let descriptor = audioDescriptors.removeValue(forKey: type) { onUSBAudioEnd?(descriptor.id) }
    }
    var onVideo: ((Data, VideoCodec) -> Void)?
    /// Queue-confined source lifecycle. No timer: a quiet TCP stream can be a static page.
    /// Consumers opt in; existing output transports keep their current stop policies.
    var onVideoSourceState: ((UUID, Bool) -> Void)?
    init(queue: DispatchQueue, secret: SymmetricKey, peerAddress: String, audioEnabled: Bool, hevc: Bool,
         verifiedStreams: VerifiedMediaStreams? = nil) {
        self.queue = queue; self.secret = secret; self.peerAddress = peerAddress
        self.audioEnabled = audioEnabled; self.hevc = hevc
        self.verifiedStreams = verifiedStreams
    }
    func setup(_ data: Data) throws -> Data {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ProtocolError.malformed(CWL("SETUP 属性列表"))
        }
        onLog?(CWL("SETUP 字段：{1}", [String(describing: values.keys.sorted().joined(separator: ", "))]))
        var response: [String: Any] = [:]
        if let streams = values["streams"] as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for stream in streams {
                guard let type = stream["type"] as? NSNumber else { throw ProtocolError.malformed(CWL("媒体流类型")) }
                onLog?(CWL("已请求媒体流 {1}，音频格式 {2}", [String(describing: type), String(describing: (stream["audioFormat"] as? NSNumber)?.stringValue ?? CWL("无"))]))
                CarLifeDiag.shared.stream102Setup(streamType: type.intValue,
                    format: (stream["audioFormat"] as? NSNumber)?.stringValue ?? "none")
                // v2.2.5：102 回来了，作废刚才排的 hold 超时。
                if type.intValue == 102 { holdToken &+= 1 }
                if [100, 101, 102].contains(type.intValue), audioEnabled {
                    guard eventListener != nil, let connectionID = stream["streamConnectionID"] as? NSNumber,
                          let bits = stream["audioFormat"] as? NSNumber else { throw ProtocolError.malformed(CWL("音频 SETUP 字段")) }
                    let format = try ReceiverAudioFormat(bits: bits.uint64Value)
                    let audioType = (stream["audioType"] as? String ?? "").lowercased()
                    if type.intValue == 100 {
                        // 微信发语音/通话时 iOS 会单独 SETUP 一条 type=100 流；
                        // 只有它带了 dataPort 或 input 才说明 iPhone 想让本机（车机侧）上行麦克风。
                        let inFlag = (stream["input"] as? Bool) == true
                        let portNum = (stream["dataPort"] as? NSNumber)?.intValue ?? 0
                        onLog?(CWL("语音流字段：type=100 audioType={1} input={2} dataPort={3}", [audioType, String(inFlag), String(portNum)]))
                    }
                    // 微信发语音时 iOS 也会开 type=100，但 audioType 不一定是 telephony/speechrecognition/default。
                    // 只要对端明确要 input 或给了 dataPort，就按「需要麦克风上行」处理，否则对方听不到。
                    let wantsInput = (stream["input"] as? Bool) == true
                        || (stream["dataPort"] as? NSNumber)?.intValue ?? 0 > 0
                    // v2.0.3r2：用户要求「我录的时候对方要听到」。
                    // 2.0.2 曾在这里强制 false，结果 iOS 给的 dataPort（日志里 59315/55516）
                    // 我方一次都没用，mic 包 0 个，对方必然静音。
                    // 现在 100 带 input/dataPort 就按车机供麦处理：采集 iPhone 麦克风 → Opus → UDP 回送。
                    // v2.0.5r19：撤销 r16 的「不接管麦克风」。那版让 iOS 判定配件无音频能力
                    // （`已请求媒体流 110，音频格式 无`），声音全跑 iPhone 扬声器。
                    // 现在照常接管 100 流的麦克风请求，采集改走 AVCaptureSession（不再和
                    // CarPlay 的 AVAudioEngine 抢 I/O，也不再切 playAndRecord 拆会话）。
                    let requestsMicrophone = type.intValue == 100 && wantsInput
                    let microphonePort = requestsMicrophone ? (stream["dataPort"] as? NSNumber).flatMap { UInt16(exactly: $0.intValue) }.flatMap { $0 > 0 ? $0 : nil } : nil
                    // v1.9.1：同一条流（streamConnectionID 未变）重新 SETUP，只换上行端口，绝不重建。
                    // 1.8.7 日志 01:55:39 一秒内 7 条 type=100 SETUP，每条都把上一条杀掉重建，
                    // 连带 102 音乐流重建、麦克风引擎反复起不来、mic_udp 一个包都没发出去。
                    if let existing = audio[type.intValue],
                       audioConnectionIDs[type.intValue] == connectionID.uint64Value {
                        if let microphonePort, requestsMicrophone {
                            existing.updateMicrophonePort(microphonePort)
                            // v2.0.5r11：iOS 每次重协商都换 streamConnectionID 时也会走到下面新建，
                            // 但只要还复用同一条流，就把麦克风保证在跑（重复调用无副作用）。
                            existing.beginVoiceCapture(microphonePort: microphonePort)
                        }
                        replies.append(["type": type, "dataPort": existing.dataPort, "controlPort": existing.controlPort,
                                        "streamConnectionID": connectionID])
                        onLog?(CWL("音频流 {1} 复用（streamConnectionID 未变），不重建、不重启麦克风", [String(describing: type)]))
                        continue
                    }
                    stopAudio(type.intValue)
                    let output = try CarPlayAudio(secret: secret, peerAddress: peerAddress,
                        connectionID: connectionID.uint64Value, format: format, microphonePort: microphonePort)
                    audioConnectionIDs[type.intValue] = connectionID.uint64Value
                    output.onLog = { [weak self] in self?.onLog?($0) }
                    output.onVoiceSilent = { [weak self] in self?.onVoiceFinished?() }
                    // Keep calls and Siri on the iPhone; only intended playback goes to LAN viewers.
                    if let onUSBAudio {
                        let descriptor = CarPlayPCMDescriptor(id: UUID(), type: type.intValue, audioType: audioType)
                        audioDescriptors[type.intValue] = descriptor
                        output.onBrowserAudio = { buffer, stamp in onUSBAudio(descriptor, buffer, stamp) }
                    } else if let onBrowserAudio, !requestsMicrophone, !["telephony", "speechrecognition"].contains(audioType) {
                        let streamType = type.intValue
                        output.onBrowserAudio = { buffer, stamp in onBrowserAudio(streamType, buffer, stamp) }
                    }
                    audio[type.intValue] = output
                    hadAudio = true
                    if requestsMicrophone {
                        // v2.0.3r7（对齐 CarMode）：对方的声音先放出来，1.5 秒后再开麦。
                        // 参考日志：17:16:08.068「Started playing decoded audio」→ 17:16:09.807
                        // 「Opus microphone started」，隔了 1.7 秒；我们是同一秒里抢着切类别。
                        if Self.voiceUplinkDelay > 0 {
                            self.onLog?(CWL("voice_uplink_delayed 100 流先放音，{1} 秒后再开麦", [String(format: "%.1f", Self.voiceUplinkDelay)]))
                            DispatchQueue.main.asyncAfter(deadline: .now() + Self.voiceUplinkDelay) { [weak output] in
                                output?.beginVoiceCapture(microphonePort: microphonePort)
                            }
                        } else {
                            output.beginVoiceCapture(microphonePort: microphonePort)
                        }
                    }
                    replies.append(["type": type, "dataPort": output.dataPort, "controlPort": output.controlPort,
                                    "streamConnectionID": connectionID])
                    onLog?(CWL("音频流 {1} 已就绪：{2} {3} Hz / {4} 声道", [String(describing: type), String(describing: format.name), String(describing: format.sampleRate), String(describing: format.channels)]))
                    continue
                }
                guard type.intValue == 110, let connectionID = stream["streamConnectionID"] as? NSNumber,
                      verifiedStreams == nil || (CFGetTypeID(connectionID) == CFNumberGetTypeID() && !CFNumberIsFloatType(connectionID)) else {
                    throw ProtocolError.malformed(CWL("不支持的媒体流类型 {1}", [String(describing: type)]))
                }
                guard eventListener != nil else { throw ProtocolError.malformed(CWL("初始 SETUP 前请求了屏幕流")) }
                replies.append(["type": 110, "dataPort": try setupScreen(connectionID.uint64Value)])
            }
            response["streams"] = replies
        } else {
            guard eventListener == nil else { throw ProtocolError.malformed(CWL("重复的初始 SETUP")) }
            let timingPort = (values["timingPort"] as? NSNumber)?.intValue ?? 0
            guard (0...65535).contains(timingPort) else { throw ProtocolError.malformed(CWL("时钟同步端口")) }
            timing = try MediaTiming(queue: queue, peerAddress: peerAddress, peerPort: UInt16(timingPort))
            let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); eventListener = listener
            listener.onConnection = { [weak self, weak listener] connection in
                guard let self else { return }
                guard self.verifiedStreams == nil || self.eventListener === listener else { connection.stop(); return }
                self.acceptEvent(connection)
            }
            if let proposed = values["features"] as? [String] {
                onLog?(CWL("iPhone 提议的会话功能：{1}", [String(describing: proposed.joined(separator: ", "))]))
            }
            let features = hevc ? ["hevc", "viewAreas"] : ["viewAreas"]
            response = ["eventPort": listener.port, "timingPort": timing!.port, "enabledFeatures": features]
            onLog?(CWL("事件/时钟同步监听器已就绪：{1}/{2}", [String(describing: listener.port), String(describing: timing!.port)]))
        }
        return try PropertyListSerialization.data(fromPropertyList: response, format: .binary, options: 0)
    }

    private func setupScreen(_ id: UInt64) throws -> UInt16 {
        guard let verifiedStreams else { return try setupLegacyScreen(id) }
        // A repeated SETUP for the live stream may reuse its reply, never a fresh cipher.
        if screenConnectionID == id, let videoListener { return videoListener.port }
        try verifiedStreams.checkScreenID(id)
        let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress)
        verifiedStreams.rememberScreenID(id)
        stopVideoSource()
        let sourceID = UUID()
        videoListener = listener; videoSourceID = sourceID; screenConnectionID = id
        listener.onConnection = { [weak self, weak listener] connection in
            guard let self, let listener, self.videoListener === listener, self.video == nil else { connection.stop(); return }
            self.acceptVideo(connection, id: id, sourceID: sourceID)
        }
        onLog?(CWL("视频监听器已在端口 {1} 就绪", [String(describing: listener.port)]))
        return listener.port
    }

    private func setupLegacyScreen(_ id: UInt64) throws -> UInt16 {
        video?.stop(); video = nil; videoListener?.stop()
        screen = ScreenStream(secret: secret, connectionID: id, tracksOpeningPicture: false)
        videoPackets = 0
        videoBytes = 0
        let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); videoListener = listener
        listener.onConnection = { [weak self] connection in
            guard let self, self.video == nil else { connection.stop(); return }
            self.videoBytes = 0
            self.videoPackets = 0
            self.video = connection; self.onLog?(CWL("视频 TCP 通道已连接"))
            connection.onBytes = { [weak self] bytes in
                guard let self, let screen = self.screen else { return }
                self.videoBytes += bytes.count
                do {
                    for unit in try screen.append(bytes) {
                        self.videoPackets += 1
                        if self.videoPackets <= 2 {
                            self.onLog?(CWL("已解码 {1} 访问单元 {2}（{3} 字节）", [String(describing: screen.codec.displayName), String(describing: self.videoPackets), String(describing: unit.count)]))
                        }
                        self.onVideo?(unit, screen.codec)
                    }
                } catch { self.onLog?(CWL("视频数据被拒绝：{1}", [String(describing: error)])); throw error }
            }
            connection.onClose = { [weak self] _ in self?.video = nil; self?.onLog?(CWL("视频通道已关闭")) }
            connection.start()
            self.armFirstVideoRecovery()
        }
        onLog?(CWL("视频监听器已在端口 {1} 就绪", [String(describing: listener.port)]))
        return listener.port
    }

    private func acceptVideo(_ connection: MediaTCPConnection, id: UInt64, sourceID: UUID) {
        let screen = ScreenStream(secret: secret, connectionID: id)
        self.screen = screen; video = connection
        connection.reportsTerminalState = true
        videoBytes = 0; videoPackets = 0
        onLog?(CWL("视频 TCP 通道已连接"))
        videoSourceActive = true
        onVideoSourceState?(sourceID, true)
        connection.onBytes = { [weak self, weak connection] bytes in
            guard let self, let connection, self.video === connection else { return }
            self.videoBytes += bytes.count
            do {
                for unit in try screen.append(bytes) {
                    self.videoPackets += 1
                    if self.videoPackets <= 2 {
                        self.onLog?(CWL("已解码 {1} 访问单元 {2}（{3} 字节）", [screen.codec.displayName, String(self.videoPackets), String(unit.count)]))
                    }
                    self.onVideo?(unit, screen.codec)
                }
            } catch { self.onLog?(CWL("视频数据被拒绝：{1}", [String(describing: error)])); throw error }
        }
        connection.onClose = { [weak self, weak connection] reason in
            guard let self, let connection, self.video === connection else { return }
            let framing = screen.finish()
            switch reason {
            case .rejectedInput: self.onLog?("CarPlay screen: rejected record; waiting for new SETUP")
            case .ioError(let code): self.onLog?("CarPlay screen: TCP error \(code), partial=\(framing == .partialRecord); waiting for new SETUP")
            case .eof: self.onLog?(framing == .partialRecord ? "CarPlay screen: EOF inside record; waiting for new SETUP"
                                                              : "CarPlay screen: EOF at record boundary; waiting for new SETUP")
            }
            self.stopVideoSource()
        }
        connection.start()
        armFirstVideoRecovery()
    }

    private func armFirstVideoRecovery() {
        guard let video, let event else { return }
        recoverFirstVideoUnit(on: video, event: event, attempt: 1)
    }

    private func recoverFirstVideoUnit(on connection: MediaTCPConnection, event: MediaTCPConnection, attempt: Int) {
        queue.asyncAfter(deadline: .now() + (attempt == 1 ? 2 : 3)) { [weak self, weak connection, weak event] in
            guard let self, let connection, let event, self.video === connection, self.event === event, (self.verifiedStreams == nil ? self.videoPackets == 0 : self.screen?.hasOpeningPicture == false) else { return }
            let sent = self.requestKeyFrame()
            self.onLog?(CWL("等待首帧：视频 TCP 已读 {1} 字节，第 {2} 次关键帧请求{3}", [String(describing: self.videoBytes), String(describing: attempt), String(describing: sent ? CWL("已发送") : CWL("未发送"))]))
            if attempt < 2 { self.recoverFirstVideoUnit(on: connection, event: event, attempt: attempt + 1) }
        }
    }
    private func acceptEvent(_ connection: MediaTCPConnection) {
        guard event == nil else { connection.stop(); return }
        // Event keys derive from Pair-Verify alone. A second TCP socket under the
        // same secret cannot safely restart the counters for forceKeyFrame or HID.
        guard verifiedStreams?.claimEvent() != false else {
            onLog?("CarPlay event: retired channel; a new verified control session is required")
            connection.stop()
            return
        }
        event = connection
        connection.reportsTerminalState = verifiedStreams != nil
        eventCipher = ControlCipher(readKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key"),
            writeKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key"))
        onLog?(CWL("加密事件通道已连接"))
        connection.onBytes = { [weak self, weak connection] bytes in
            guard let self, let connection, self.verifiedStreams == nil || self.event === connection, let cipher = self.eventCipher else { return }
            for request in try self.eventParser.append(cipher.receive(bytes)) {
                if request.method.hasPrefix("RTSP/") || request.method.hasPrefix("HTTP/") {
                    // Answer to one of our commands; only failures are worth a log line.
                    if request.target != "200" { self.onLog?(CWL("iPhone 拒绝了事件命令（状态 {1}，CSeq {2}）", [String(describing: request.target), String(describing: request.headers["cseq"] ?? "?")])) }
                    continue
                }
                try connection.send(cipher.encrypt(RTSPResponse().encoded(for: request)))
            }
        }
        connection.onClose = { [weak self, weak connection] _ in
            guard let self, self.verifiedStreams == nil || self.event === connection else { return }
            self.event = nil; self.eventCipher = nil; self.onLog?(CWL("事件通道已关闭"))
        }
        connection.start()
        flushNightMode()
        armFirstVideoRecovery()
    }
    var hasEventChannel: Bool { event != nil && eventCipher != nil }
    /// Full multitouch state: every slot is reported each time; missing slots report up.
    func touch(_ contacts: [CarPlayInfo.TouchContact]) {
        _ = sendHID(CarPlayInfo.HID.touch, CarPlayInfo.touchReport(contacts), label: CWL("触控"))
    }
    /// Momentary HID key: the press report followed by the all-released report.
    func pressHID(_ uuid: String, _ report: Data, release: Data) {
        guard sendHID(uuid, report, label: CWL("按键")) else { onLog?(CWL("按键未发送：事件通道尚未连接")); return }
        _ = sendHID(uuid, release, label: CWL("按键"))
    }
    func requestSiri() {
        guard sendCommand(["type": "requestSiri", "params": ["siriAction": 2]], label: "Siri") else {
            onLog?(CWL("Siri 未发送：事件通道尚未连接")); return
        }
        _ = sendCommand(["type": "requestSiri", "params": ["siriAction": 3]], label: "Siri")
    }
    /// Latest wanted day/night state; kept until the event channel can carry it.
    private var pendingNightMode: Bool?
    func setNightMode(_ night: Bool) {
        pendingNightMode = night
        flushNightMode()
    }
    private func flushNightMode() {
        guard let night = pendingNightMode, hasEventChannel else { return }
        if sendCommand(["type": "setNightMode", "params": ["nightMode": night]], label: CWL("夜间模式")) {
            pendingNightMode = nil
            onLog?(CWL("已通知 iPhone 切换为{1}外观", [String(describing: night ? CWL("夜间") : CWL("白天"))]))
        }
    }
    private func sendHID(_ uuid: String, _ report: Data, label: String) -> Bool {
        sendCommand(["type": "hidSendReport", "uuid": uuid, "hidReport": report], label: label)
    }
    /// Asks the iPhone to encode an IDR/IRAP picture now. CarPlay only sends one keyframe at stream
    /// start, so every decoder recovery and every late browser viewer depends on this command.
    func requestKeyFrame() -> Bool { sendCommand(["type": "forceKeyFrame"], label: CWL("关键帧请求")) }
    /// Car-initiated command on the encrypted event channel (same framing as HID reports).
    private func sendCommand(_ command: [String: Any], label: String) -> Bool {
        guard let event, let eventCipher else { return false }
        do {
            let body = try PropertyListSerialization.data(fromPropertyList: command, format: .binary, options: 0)
            cseq += 1
            let header = "POST /command RTSP/1.0\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: \(body.count)\r\nCSeq: \(cseq)\r\n\r\n"
            try event.send(eventCipher.encrypt(Data(header.utf8) + body))
            return true
        } catch {
            onLog?(CWL("{1}写入失败：{2}", [String(describing: label), String(describing: error)]))
            event.stop()
            if verifiedStreams != nil { self.event = nil; self.eventCipher = nil }
            return false
        }
    }
    func stop() {
        guard verifiedStreams == nil || eventListener != nil || timing != nil else { return }
        for type in Array(audio.keys) { stopAudio(type) }
        if verifiedStreams == nil || hadAudio { hadAudio = false; CarPlayAudio.endMediaSession() }
        stopVideoSource()
        eventListener?.stop(); event?.stop(); timing?.stop()
        eventListener = nil; videoListener = nil; event = nil; video = nil; timing = nil; screen = nil; eventCipher = nil
    }
    func feedback() throws -> Data? {
        guard !audio.isEmpty, let timing else { return nil }
        let streams = audio.map { $0.value.feedback(type: $0.key, ntp: timing.timestamp()) }
        return try PropertyListSerialization.data(fromPropertyList: ["streams": streams], format: .binary, options: 0)
    }
    /// v2.0.1：对齐 OpenXPlay —— iPhone 发来的 TEARDOWN 只停它点名的音频流，
    /// 画面流（110）、屏幕连接、解码器状态一律原地保留。
    ///
    /// 实测日志（2026-12-28 2.0.0）里，微信一发语音 iOS 就发一条 TEARDOWN，
    /// 以前我们跟着把它当成整条会话结束（`onStopReason(.videoEnded)`），
    /// 于是桥重建、画面黑一下、102 音乐流重来一遍，用户看到的就是「点图标黑屏」「语音后没声音」。
    /// OpenXPlay 的做法是：声音输出停 10 秒再开（IsPlayingOutput NO→YES），会话从不拆。
    /// 这里照它的思路做：只停音频，别的都不动。
    func teardownHolding(_ body: Data) -> Bool {
        guard !body.isEmpty,
              let parsed = try? PropertyListSerialization.propertyList(from: body, format: nil),
              let values = parsed as? [String: Any],
              let streams = values["streams"] as? [[String: Any]] else {
            for type in Array(audio.keys) { stopAudio(type) }
            onLog?("carplay_teardown_hold 收到空 TEARDOWN：只停音频，画面/解码器原地保留")
            return false
        }
        var types: [Int] = []
        for stream in streams {
            guard let type = stream["type"] as? NSNumber else { continue }
            types.append(type.intValue)
            if type.intValue == 110 {
                // 屏幕流是真被停了，这个必须跟着停；iPhone 重开会重新 SETUP 110，
                // 我们已经把显示层和解码器保住了，回来时不用重建。
                stopVideoSource()
            } else if type.intValue == 100 {
                // v2.1.2（20:07 日志）：麦克风不能再常驻。常驻意味着音频类别一直挂在
                // playAndRecord 上，iOS 就不会把音乐重新仲裁回配件路由 —— 整段日志里
                // 全是「音频全是静音帧 · 声音还留在手机上」。这里改成：先补播放键，
                // 再真正停掉 100 流麦克风（stop() 会把类别退回 playback 并重新激活）。
                onVoiceFinished?()
                stopAudio(100)
                onLog?("carplay_voice_end 100 流 TEARDOWN：停麦克风、类别退回播放，音乐回配件路由")
            } else {
                stopAudio(type.intValue)
            }
        }
        CarLifeDiag.shared.stream102Teardown(types: types)
        // v2.2.5：102 被拆后最多等 2.5 秒；超时只落一条日志（画面继续用缓存帧），不重建链路。
        if types.contains(102) {
            holdToken &+= 1
            let token = holdToken
            let teardownStartedAt = Date()
            queue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, self.holdToken == token else { return }
                self.onLog?("teardown_hold_timeout 2.5 秒内没等到 102 重新 SETUP，画面继续用缓存帧，不重建链路")
                // v2.3.9（P0-1）：这里不能"催 102" —— App 是 RTSP 接收端，SETUP 只能由
                // iPhone 源侧发起（同一条路径上 `carplay_teardown_hold ... 等 iPhone 重新 SETUP`
                // 就是原话）。能做的是把「还在等」这件事如实上报，让上层与日志都看得见，
                // 而不是只留一行 timeout 就没了下文。
                self.onLog?("teardown_hold_timeout action=report_still_waiting 102 由源侧发起，接收端无法主动催，如实上报在等")
                // v2.3.10（P0-1 后半）：不能只有一条「还在等」就断线。之后每 10 秒再报一次，
                // 最多 3 次（累计约 32 秒）；到上限打一条 escalate，明确「已到上报上限、仍无源侧
                // SETUP、画面继续用缓存帧、不重建链路」，让日志能一眼区分「短暂拆一下」和
                // 「一直没回来」——69264ms 那种空窗以前就是这样被埋掉的。
                self.scheduleTeardownHoldReport(token: token, attempt: 1, startedAt: teardownStartedAt)
            }
        }
        onLog?(CWL("carplay_teardown_hold 收到 TEARDOWN types={1}：画面保留，等 iPhone 重新 SETUP 复用解码器", [String(describing: types)]))
        return false
    }

    /// v2.3.10（P0-1 后半）：102 被拆后的「还在等」要有节奏、有上限地报出来。
    /// 每 10 秒一次，第 1~2 次报进度，第 3 次升级成 escalate 并停止再报
    /// （累计约 32 秒）。`holdToken` 一旦被新的 SETUP 或下一轮 TEARDOWN 递增，
    /// 这里就自动失效 —— 102 回来了不留下过期噪音。
    private func scheduleTeardownHoldReport(token: Int, attempt: Int, startedAt: Date) {
        queue.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            guard let self, self.holdToken == token else { return }
            let gapMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            if attempt < 3 {
                self.onLog?(CWL("teardown_hold_report attempt={1} gapMs={2} 102 仍未 SETUP，画面继续用缓存帧、不重建链路",
                                [String(attempt), String(gapMs)]))
                self.scheduleTeardownHoldReport(token: token, attempt: attempt + 1, startedAt: startedAt)
            } else {
                self.onLog?(CWL("teardown_hold_escalate gapMs={1} action=keep_cached_and_wait 已到上报上限，102 仍无源侧 SETUP：不重建链路、不改尺寸，画面保持缓存帧直到 SETUP 回来",
                                [String(gapMs)]))
            }
        }
    }

    /// A stream-specific teardown must not terminate the other live streams.
    func teardown(_ body: Data) throws -> Bool {
        guard !body.isEmpty, let values = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any],
              let streams = values["streams"] as? [[String: Any]] else { stop(); return true }
        for stream in streams {
            guard let type = stream["type"] as? NSNumber else { continue }
            if type.intValue == 110 { stopVideoSource() }
            stopAudio(type.intValue)
        }
        return false
    }
    private func stopVideoSource() {
        let sourceID = videoSourceID, wasActive = videoSourceActive
        let oldVideo = video, oldListener = videoListener
        // Invalidate ownership before closing. A delayed close from the old connection
        // must not clear a newly accepted connection or end its source generation.
        if verifiedStreams != nil { screen?.finish() }
        video = nil; videoListener = nil; screen = nil; screenConnectionID = nil
        videoSourceID = nil; videoSourceActive = false
        oldVideo?.stop(); oldListener?.stop()
        if wasActive, let sourceID { onVideoSourceState?(sourceID, false) }
    }
    deinit { stop() }
}
