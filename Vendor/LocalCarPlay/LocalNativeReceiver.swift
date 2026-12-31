// SPDX-License-Identifier: AGPL-3.0-only
// Minimal local receiver, adapted from CarWithin NativeReceiver (see ThirdParty/CarWithin).
import Foundation
import AVFoundation
import Network

/// Only the current phone may connect. Every socket/session mutation is queue-confined.
final class LocalNativeReceiver {
    var onUSBAudio: ((CarPlayPCMDescriptor, AVAudioPCMBuffer, UInt64) -> Void)?
    var onUSBAudioEnd: ((UUID) -> Void)?
    /// A defunct listener is rebuilt in place; only an exhausted budget stops the run.
    private let queue = DispatchQueue(label: "xingge.carplay.receiver")
    private var listener: NWListener?
    /// v2.0.6：额外通告的 `_tds-carkit._tcp` 服务（参考 CarMode 双服务广播）。
    private var carKitService: NetService?
    private var sessions: [UUID: Session] = [:]
    private var credentials: AirPlayCredentials?
    /// The port iOS was told to use. A rebuild that keeps it needs no new accessory handshake.
    private var listeningPort: UInt16?
    private var listenerRecovery = CarLifeListenerRecovery()
    private var rebuildToken = UUID()
    /// Retained so a foreground revival can rebuild a listener iOS tore down while suspended.
    private var lastConfiguration: ReceiverConfiguration?
    private var lastIdentity: AccessoryIdentity?
    private var generation = UUID()
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var dimensions = (1280, 720)
    private var lastKeyframeRequest = -Double.infinity
    /// v2.2.5（用户 01:48 日志：modesChanged ×470）：同类型 command 只记首条，避免刷屏。
    private var lastLoggedCommandType = ""
    private var rejectedPeerCount = 0
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)? // receiver queue, never the main queue
    /// A structured stop reason. The source decides whether to restart; the receiver never does.
    var onStopReason: ((CarLifeSourceStopReason) -> Void)?
    /// CarMix 加的：iOS 通过 /command 的 requestUI 告诉车机“回你自己的界面”，
    /// 这才是点 CarPlay 首页那个自有软件图标的正规路径。
    var onRequestCarUI: (() -> Void)?
    /// CarMix 加的：iOS 会直接下 duckAudio / unduckAudio 命令告诉我们压低/恢复音乐。
    /// 以前完全没解析，只靠自己按 alertUntil 猜 0.8 秒，导航播报尾音一长就被提前抬起。
    /// 参数：目标增益（0~1）、持续毫秒（0 表示一直到 unduck）。
    var onDuckAudio: ((Float, Int) -> Void)?

    private final class Session {
        let connection: NWConnection
        let verifiedStreams = CarPlayMediaSession.VerifiedMediaStreams()
        var parser = RTSPParser()
        var authenticated = false
        let setup: PairSetup
        let verify: PairVerify
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        /// CarMix 加的：车机主动告诉 iPhone 现在是白天还是夜间。
        func applyNightMode(_ night: Bool) { media?.setNightMode(night) }
        let peer: String
        init(_ connection: NWConnection, peer: String, credentials: AirPlayCredentials) {
            self.connection = connection; self.peer = peer
            setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                try credentials.saveController($0, key: $1)
            }
            verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                try? credentials.controller($0)
            }
        }
    }
    /// CarMix 加的：把车机侧外观（深/浅）下发给所有在线的 CarPlay 会话。
    func forApplyNightMode(_ night: Bool) {
        queue.sync {
            for session in sessions.values { session.applyNightMode(night) }
        }
    }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue(); self.dimensions = (configuration.width, configuration.height)
            // A preferred port is NOT an advertised port. stopOnQueue() cleared listeningPort:
            // keep it nil until .ready so the FIRST listener always starts the accessory probe.
            // Pre-filling it with 7000 suppressed onListening on every normal 0.7.4 start.
            self.listenerRecovery.reset()
            self.lastConfiguration = configuration; self.lastIdentity = identity
            do {
                self.credentials = try AirPlayCredentials()
                try self.listen(configuration, identity: identity, port: configuration.port)
            } catch { self.report(.startFailed(error.localizedDescription)) }
        }
    }
    private func listen(_ config: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?) throws {
        let run = generation
        // Preserve the upstream dual-stack listening/Bonjour publication behavior.
        // Accept policy below still admits only this phone's current IPv4/loopback peer.
        let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        guard let credentials else { throw ProtocolError.malformed("CarPlay receiver identity missing") }
        let txt = try CarPlayBonjourAdvertisement.record(deviceID: config.deviceID,
            features: CarPlayInfo.features(audio: config.audioEnabled), identifier: credentials.identifier,
            publicKey: credentials.signingKey.publicKey.rawRepresentation)
        candidate.service = NWListener.Service(name: config.name, type: CarPlayBonjourAdvertisement.serviceType, txtRecord: NWTXTRecord(txt))
        candidate.serviceRegistrationUpdateHandler = { [weak self] change in
            self?.log("carplay_bonjour_registration \(change)")
        }
        // Capture callbacks, not their mutable slots, so an old ready event cannot start a new probe.
        let listening = onListening, connected = onControlConnected
        listener = candidate
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            guard let self, let candidate, self.generation == run, self.listener === candidate else { return }
            switch state {
            case .ready:
                // A replaced listener must not report readiness for the run that replaced it.
                guard self.listener === candidate else { return }
                guard let actual = candidate.port?.rawValue else { self.report(.listenerPortMissing); return }
                self.log("carplay_listening address=\(config.address) port=\(actual)")
                // First readiness always announces the actual bound port. Only a subsequent
                // readiness for an already-advertised port may suppress the duplicate probe.
                let initial = self.listeningPort == nil
                let changed = self.listeningPort != actual
                self.listeningPort = actual
                self.advertiseCarKitService(name: config.name, port: actual)
                if changed {
                    self.log("carplay_listener_advertise initial=\(initial) port=\(actual)")
                    DispatchQueue.main.async { listening?(actual) }
                }
                else { self.log("carplay_listener_recovered port=\(actual)") }
            case .failed(let error):
                // A listener that was already cancelled can still report `.failed`. Treating
                // that as a real failure tore down whatever session had started since, which
                // is what produced "本机监听失败：DefunctConnection" right after a normal stop.
                guard self.listener === candidate else { return }
                if port != nil, case .posix(.EADDRINUSE) = error {
                    candidate.cancel(); self.listener = nil
                    do { try self.listen(config, identity: identity, port: nil) }
                    catch { self.report(.listenerFailed(error.localizedDescription)) }
                } else {
                    // -65569 DefunctConnection arrives when iOS suspends or re-routes the app.
                    // Rebuilding keeps every established CarPlay socket alive.
                    self.lostListener(detail: error.localizedDescription,
                                      config: config, identity: identity, port: port)
                }
            case .waiting(let error): self.log("carplay_listener_waiting \(error)")
            default: break
            }
        }
        candidate.newConnectionHandler = { [weak self, weak candidate] connection in
            guard let self, self.generation == run, self.listener === candidate,
                  let credentials = self.credentials, self.sessions.count < 4,
                  case .hostPort(let host, _) = connection.endpoint else { connection.cancel(); return }
            let peer = String(describing: host)
            // Accept every current Wi-Fi address of this phone, not only the one captured at
            // start: a roam or a hotspot re-assignment changes it without ending the session.
            let allowed = Set([config.address, "127.0.0.1"]
                              + ReceiverConfiguration.localIPv4Addresses(interface: "en0"))
            guard allowed.contains(peer) else {
                self.rejectedPeerCount += 1
                if self.rejectedPeerCount <= 3 || self.rejectedPeerCount % 10 == 0 {
                    self.log("carplay_peer_rejected peer=\(peer) reason=not_current_phone count=\(self.rejectedPeerCount)")
                }
                connection.cancel(); return
            }
            let id = UUID(), session = Session(connection, peer: peer, credentials: credentials)
            self.sessions[id] = session
            connection.stateUpdateHandler = { [weak self, weak session] state in
                guard let self, let session, self.generation == run, self.sessions[id] === session else { return }
                switch state {
                case .ready:
                    self.log("carplay_control_connected")
                    DispatchQueue.main.async { connected?() }
                    self.receive(id, session: session, config: config, identity: identity, run: run)
                case .failed, .cancelled: self.close(id, session: session)
                default: break
                }
            }
            connection.start(queue: self.queue)
        }
        candidate.start(queue: queue)
    }
    private func receive(_ id: UUID, session: Session, config: ReceiverConfiguration, identity: AccessoryIdentity, run: UUID) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self, weak session] data, _, done, error in
            guard let self, let session, self.generation == run, self.sessions[id] === session else { return }
            do {
                if let data, !data.isEmpty {
                    var input = data
                    while true {
                        let plain = try session.cipher?.receive(input) ?? input
                        guard let request = try session.parser.append(plain, maximumRequests: 1).first else { break }
                        self.log("carplay_rtsp \(request.method) \(request.target.prefix(80)) bytes=\(request.body.count)")
                        let response = try self.respond(request, session: session, config: config, identity: identity, run: run)
                        let encoded = response.encoded(for: request)
                        let wire = try session.cipher?.encrypt(encoded) ?? encoded
                        session.connection.send(content: wire, completion: .contentProcessed { error in
                            if error != nil { session.connection.cancel() }
                        })
                        input = Data()
                        if session.cipher == nil, let keys = session.verify.keys {
                            // M4 is sent in plaintext; any pipelined following bytes are encrypted.
                            session.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = session.parser.takeBufferedData()
                            self.log("carplay_pair_verify_accepted")
                        }
                    }
                }
                if done || error != nil { self.close(id, session: session) }
                else { self.receive(id, session: session, config: config, identity: identity, run: run) }
            } catch {
                self.log("carplay_control_error \(error.localizedDescription)")
                self.close(id, session: session)
            }
        }
    }
    private func respond(_ request: RTSPRequest, session: Session, config: ReceiverConfiguration, identity: AccessoryIdentity, run: UUID) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("GET", "/info"), ("POST", "/info"):
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: CarPlayInfo.build(config), format: .binary, options: 0), contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            session.authenticated = true
            return RTSPResponse(body: body)
        case ("POST", "/pair-setup"):
            guard session.cipher == nil else { throw ProtocolError.malformed("pair-setup 状态无效") }
            return RTSPResponse(body: try session.setup.handle(request.body), contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard session.cipher == nil else { throw ProtocolError.malformed("pair-verify 状态无效") }
            return RTSPResponse(body: try session.verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("SETUP", _):
            guard session.cipher != nil, session.authenticated, let secret = session.verify.mediaSecret else {
                throw ProtocolError.malformed("会话通过验证前收到 SETUP")
            }
            if session.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: session.peer,
                    audioEnabled: config.audioEnabled, hevc: false, verifiedStreams: session.verifiedStreams)
                session.media = media
                media.onUSBAudio = config.audioEnabled ? onUSBAudio : nil
                media.onUSBAudioEnd = config.audioEnabled ? onUSBAudioEnd : nil
                media.onVoiceFinished = { [weak self] in self?.onVoiceFinished?() }
                media.onLog = { [weak self] in self?.log($0) }
                media.onVideo = { [weak self, weak session, weak media] data, codec in
                    guard let self, let session, let media, self.generation == run, session.media === media else { return }
                    self.onVideo?(data, codec)
                }
                media.onVideoSourceState = { [weak self] _, active in
                    if !active { DispatchQueue.main.async { [weak self] in self?.onStopReason?(.videoEnded) } }
                }
            }
            do { return RTSPResponse(body: try session.media!.setup(request.body), contentType: "application/x-apple-binary-plist") }
            catch is CarPlayMediaSession.VerifiedMediaStreams.Refusal { return RTSPResponse(status: 455, reason: "Method Not Valid in This State") }
        case ("RECORD", _):
            guard session.media != nil else { throw ProtocolError.malformed("SETUP 前收到 RECORD") }
            self.log("carplay_record_accepted waiting_real_video")
            return RTSPResponse()
        case ("POST", "/feedback"):
            if let data = try session.media?.feedback() { return RTSPResponse(body: data, contentType: "application/x-apple-binary-plist") }
            return RTSPResponse()
        case ("POST", "/command"):
            guard session.cipher != nil else { throw ProtocolError.malformed("验证前收到 command") }
            // CarPlay 的音频开关/音量/中断都走这条 command，把内容记下来才看得见它怎么处理音频。
            if let plist = try? PropertyListSerialization.propertyList(from: request.body, format: nil),
               let dict = plist as? [String: Any] {
                let summary = dict.map { "\($0.key)=\(String(describing: $0.value).prefix(120))" }
                    .sorted().joined(separator: " ")
                let type = (dict["type"] as? String) ?? ""
                if type.lowercased().contains("modeschanged") {
                    // v2.2.5：modesChanged 每秒来一条、内容完全一样，只记首条。
                    if lastLoggedCommandType != "modesChanged" {
                        lastLoggedCommandType = "modesChanged"
                        log("carplay_command type=modesChanged（后续同类型去抖，不再逐条落盘）")
                    }
                } else {
                    if !type.isEmpty { lastLoggedCommandType = type }
                    log("carplay_command \(summary)")
                }
                if type.lowercased().contains("requestui") {
                    log("carplay_request_ui type=\(type)")
                    DispatchQueue.main.async { [weak self] in self?.onRequestCarUI?() }
                } else if type.lowercased().contains("duck") {
                    let params = (dict["params"] as? [String: Any]) ?? [:]
                    let ms = (params["durationMs"] as? NSNumber)?.intValue
                        ?? (params["DurationMs"] as? NSNumber)?.intValue ?? 0
                    // iOS 这里的 volume 是「字符串形式的 dB」——日志实录：
                    // volume = "-13.97939968109131"，durationMs = 500。
                    // 以前只按 NSNumber 取，字符串取不到就退回写死的 0.30，
                    // 等于完全没照它的意思压。现在字符串 / 数字都收，负值按 dB 换算成线性。
                    let rawVolume: Float? = {
                        if let n = params["volume"] as? NSNumber { return n.floatValue }
                        if let n = params["Volume"] as? NSNumber { return n.floatValue }
                        if let str = params["volume"] as? String { return Float(str) }
                        if let str = params["Volume"] as? String { return Float(str) }
                        return nil
                    }()
                    let linearVolume: Float? = rawVolume.map { v in
                        v <= 0 ? powf(10, v / 20) : min(v, 1)
                    }
                    if type.lowercased().contains("unduck") {
                        log("carplay_unduck type=\(type)")
                        DispatchQueue.main.async { [weak self] in self?.onDuckAudio?(1.0, 0) }
                    } else {
                        log("carplay_duck type=\(type) ms=\(ms) raw=\(rawVolume.map { String(format: "%.2f", $0) } ?? "none") linear=\(linearVolume.map { String(format: "%.2f", $0) } ?? "none")")
                        let gain = linearVolume.map { min(max($0, 0.05), 1.0) } ?? 0.30
                        DispatchQueue.main.async { [weak self] in self?.onDuckAudio?(gain, ms) }
                    }
                }
            } else {
                log("carplay_command bytes=\(request.body.count)")
            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // v2.0.1：不再整条会话跟着 iOS 的 TEARDOWN 一起结束。
            // 微信发语音时 iOS 每来一次 TEARDOWN，旧代码就把 media 清空、报 videoEnded，
            // 桥跟着重建 → 黑屏 + 音乐重来。OpenXPlay 的会话是全程不断的，这里对齐它。
            _ = session.media?.teardownHolding(request.body)
            return RTSPResponse()
        default: return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self else { return }
            // v2.0.5r5：设置 → 车机操控 关掉后，车机点屏幕不再传到手机。
            if source == "car", !(UserDefaults.standard.object(forKey: "carmix.carTouch.enabled") as? Bool ?? true) {
                return
            }
            let contacts = self.touchSlots.update(source: source, points: points).map {
                CarPlayInfo.TouchContact(slot: $0.slot,
                    x: UInt16(clamping: Int((min(max($0.x, 0), 1) * Double(self.dimensions.0 - 1)).rounded())),
                    y: UInt16(clamping: Int((min(max($0.y, 0), 1) * Double(self.dimensions.1 - 1)).rounded())), down: $0.down)
            }
            guard !contacts.isEmpty else { return }
            for session in self.sessions.values { session.media?.touch(contacts) }
        }
    }
    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in
            guard let self else { return }
            for session in self.sessions.values {
                guard let media = session.media else { continue }
                switch control {
                case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: CarPlayInfo.knobReport())
                case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: CarPlayInfo.knobReport())
                case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: CarPlayInfo.knobReport())
                case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: CarPlayInfo.knobReport())
                case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: CarPlayInfo.knobReport())
                case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
                case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
                case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
                case .siri: media.requestSiri()
                case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([1]), release: Data([0]))
                }
            }
        }
    }
    /// 录音结束后补发一个「播放」键：iOS 在配件接管麦克风时会把手机里的音乐停掉，
    /// 单靠我们自己继续往 102 送是没用的 —— 手机端的音乐根本没在播。
    /// 这个键是标准 HID 媒体键（Play，不是 Play/Pause 切换），不会误暂停。
    private var lastMediaPlayAt: Double = 0
    func resumeMediaPlayback() {
        // v2.0.3r7：同一次录音只补一次播放键。01:29:47 日志里连补 6 次，
        // 每补一次音乐就被推一下，听起来像一直在重头放。
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMediaPlayAt > 0.8 else {
            log("media_play_skipped 1.2 秒内已补过播放键，不重复发")
            return
        }
        lastMediaPlayAt = now
        let press = { [weak self] in
            guard let self else { return }
            for session in self.sessions.values {
                guard let media = session.media else { continue }
                media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.play.rawValue]), release: Data([0]))
            }
        }
        queue.async { press() }
        // v2.0.5r11：iOS 打开麦克风时会把音乐停掉，一次播放键有时被它自己吞掉（日志里
        // 18:06:20 补了键、音乐还是没回来）。1 秒后再补一次，只补两次，不会一直推。
        queue.asyncAfter(deadline: .now() + 1.0) { press() }
        log("media_play_sent 录音结束，给 iPhone 补播放键把音乐拉回来（1 秒后再补一次）")
    }
    /// 麦克风静音判定录完：交给上层结束让位、补播放键。
    var onVoiceFinished: (() -> Void)?
    func requestKeyFrame() {
        queue.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastKeyframeRequest >= 0.2 else { return }
            self.lastKeyframeRequest = now
            for session in self.sessions.values { _ = session.media?.requestKeyFrame() }
        }
    }
    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }
    /// Called when the app returns to the foreground.
    ///
    /// iOS can tear a listener down while the process is suspended without ever delivering its
    /// `.failed` callback, so waiting for that callback is not enough: a dead or missing
    /// listener is rebuilt here, keeping every established CarPlay socket.
    func reviveIfNeeded() {
        queue.async { [weak self] in
            guard let self, let config = self.lastConfiguration, let identity = self.lastIdentity else { return }
            let dead: Bool
            switch self.listener?.state {
            case .none, .some(.failed), .some(.cancelled): dead = true
            // .setup is still starting, not dead. A foreground event immediately after Start
            // must not cancel/replace that listener before its first .ready callback arrives.
            default: dead = false
            }
            guard dead else { return }
            self.log("carplay_listener_revive state=\(String(describing: self.listener?.state))")
            self.listener?.cancel(); self.listener = nil
            do { try self.listen(config, identity: identity, port: self.listeningPort) }
            catch { self.report(.listenerFailed("前台重建失败：\(error.localizedDescription)")) }
        }
    }
    private func close(_ id: UUID, session: Session) {
        guard sessions[id] === session else { return }
        let hadMedia = session.media != nil
        session.media?.stop(); session.connection.cancel(); sessions.removeValue(forKey: id)
        touchSlots.reset()
        if hadMedia {
            DispatchQueue.main.async { [weak self] in self?.onStopReason?(.videoEnded) }
        } else if sessions.isEmpty {
            // No media ever started on this control connection: iOS needs a fresh accessory
            // handshake, so the source must rebuild the whole run instead of waiting.
            DispatchQueue.main.async { [weak self] in self?.onStopReason?(.controlClosed) }
        }
    }
    /// Rebuilds the listener in place. Established CarPlay sockets survive, so a defunct
    /// listener no longer costs the user a new "连接 CarPlay 车载" prompt.
    private func lostListener(detail: String, config: ReceiverConfiguration,
                              identity: AccessoryIdentity, port: UInt16?) {
        listener?.cancel(); listener = nil
        guard let delay = listenerRecovery.next() else {
            log("carplay_listener_lost detail=\(detail) rebuild=exhausted")
            report(.listenerFailed(detail))
            return
        }
        log("carplay_listener_lost detail=\(detail) rebuild=\(listenerRecovery.rebuilds)/\(CarLifeListenerRecovery.maxRebuilds) delay=\(delay)")
        let token = rebuildToken
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.rebuildToken == token, self.listener == nil else { return }
            do { try self.listen(config, identity: identity, port: port) }
            catch {
                self.report(.listenerFailed("\(detail)；重建失败：\(error.localizedDescription)"))
            }
        }
    }
    private func stopOnQueue() {
        generation = UUID(); rebuildToken = UUID(); rejectedPeerCount = 0
        carKitService?.stop(); carKitService = nil
        listener?.cancel(); listener = nil
        listeningPort = nil; listenerRecovery.reset()
        lastConfiguration = nil; lastIdentity = nil
        for session in sessions.values { session.media?.stop(); session.connection.cancel() }
        sessions.removeAll(); credentials = nil; touchSlots.reset()
    }
    /// v2.2.9（追加单 P0-1b）：发现降级时重新广播一次 _tds-carkit 服务，
    /// 让车机侧有机会重新发现并重建 7 通道，而不是干等它周期性回连。
    func republishServices() {
        queue.async { [weak self] in
            guard let self, let port = self.listeningPort, let config = self.lastConfiguration else { return }
            self.advertiseCarKitService(name: config.name, port: port)
            self.log("carplay_advertise_republish port=\(port) reason=discovery_escalated")
        }
    }

    private func advertiseCarKitService(name: String, port: UInt16) {        carKitService?.stop()
        let service = NetService(domain: "local.", type: "_tds-carkit._tcp.", name: name, port: Int32(port))
        carKitService = service
        service.publish()
        log("carplay_bonjour_carkit publish name=\(name) type=_tds-carkit._tcp port=\(port)")
    }
    private func report(_ reason: CarLifeSourceStopReason) {
        stopOnQueue()
        log("carplay_receiver_stop reason=\(CarLifeSourceRecoveryPolicy.describe(reason))")
        DispatchQueue.main.async { [weak self] in self?.onStopReason?(reason) }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
}
