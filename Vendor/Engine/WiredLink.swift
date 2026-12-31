// The dedicated I/O run loop owns streams, protocol ticks and writes; no UI work is required
// to drain the USB connection after the user locks the phone or opens another app.
#if os(iOS)
import ExternalAccessory
import Darwin
import Foundation
import UIKit

final class CarLifeEAChannel: CarLifeChannel {
    let channel: Int
    var isUsb: Bool { true }
    private weak var link: CarLifeWiredLink?
    init(channel: Int, link: CarLifeWiredLink) { self.channel = channel; self.link = link }
    func write(_ message: CarLifeMessage) -> Bool { link?.write(message) ?? false }
    func close() {} // The link owns the shared stream; closing one lane must not close all seven.
}

final class CarLifeWiredLink: NSObject, StreamDelegate, CarLifeSessionHost {
    weak var delegate: CarLifeServerDelegate?
    private let declaredProtocols: [String]
    private let audioRoute: CarLifeAudioRoute
    private var pcmSent = 0
    private let audioInbox = CarLifeVideoGate()
    private var audioDropped = 0
    private let pipeline = CarLifePipelineStats()
    private var lastPipelineAt = 0.0
    private let worker = CarLifeIOWorker()
    private let inbox = CarLifeVideoGate()
    private var running = false
    private var accessory: EAAccessory?
    private var session: EASession?
    private var input: InputStream?
    private var output: OutputStream?
    private var carlife: CarLifeSession?
    private let decoder = CarLifeUSBDecoder(format: .externalAccessory)
    private let outgoing = CarLifeOutputQueue(limitBytes: 512 * 1024, format: .externalAccessory)
    private var notifications: [NSObjectProtocol] = []
    private var timer: Timer?
    private var attempts = 0
    private var candidateID: Int?
    private var retryAt: Double = 0
    private var openedAt: Double = 0
    private var lastProgressAt: Double = 0
    private var phase = "awaiting_version"
    private var outputDrainScheduled = false
    private var epoch = 0
    private var sentFrames: Int64 = 0
    private var navigationActive = false
    private var latestStatus = CarLifeStatus(state: .closed)
    /// 「显示」里手动设的输出尺寸；nil 表示自动跟随车机上报。由 ProbeModel 每次启动前写入。
    var preferredOutput: (width: Int, height: Int)?
    var preferPortrait = false
    /// 见 CarLifeConfig.desiredLandscape / forcedOrientation。
    var desiredLandscape = false
    var forcedOrientation = "auto"
    /// 「显示 → 帧率上限」手动值；0 = 自动，听对端。
    var preferredFPS = 0
    /// v2.3.5（P0-4）：有线扫不到配件时把已等待秒数报上去，由 ProbeModel 决定回无线主链。
    /// 原来 count=0 也照样进 listening，探测池空、epoch 每 2~3 秒涨一次，用户体感「点了没反应」。
    var onNoAccessory: ((Double) -> Void)?
    private var emptyScans = 0
    private var startedAt: Double = 0
    private var firstReadHeader = ""
    private var scanFingerprint = ""
    private var lastScanLoggedAt = -Double.infinity
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(declaredProtocols: [String] = Bundle.main.object(
        forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols"
    ) as? [String] ?? [], audioRoute: CarLifeAudioRoute = .bluetooth) {
        self.declaredProtocols = declaredProtocols
        self.audioRoute = audioRoute
        super.init()
    }

    func start() {
        worker.perform { self.startOnWorker() }
    }

    private func startOnWorker() {
        precondition(worker.isCurrent)
        guard !running else { return }
        running = true
        startedAt = now; scanFingerprint = ""; lastScanLoggedAt = -Double.infinity
        attempts = 0
        candidateID = nil
        retryAt = 0
        let center = NotificationCenter.default
        notifications = [
            center.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: nil) { [weak self] note in
                self?.worker.perform { [weak self] in
                guard let self, self.running else { return }
                let item = note.userInfo?[EAAccessoryKey] as? EAAccessory
                self.log("wired_notification event=attached protocols=\(item?.protocolStrings ?? [])")
                self.attempts = 0
                self.retryAt = 0
                self.scan()
                }
            },
            center.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: nil) { [weak self] note in
                self?.worker.perform { [weak self] in
                guard let self, self.running, let gone = note.userInfo?[EAAccessoryKey] as? EAAccessory,
                      gone.connectionID == self.accessory?.connectionID else { return }
                self.clearSession(cause: "accessory_detached")
                self.attempts = 0
                self.retryAt = 0
                self.publish(.listening, reason: "USB 已拔出，等待重新连接")
                }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.worker.perform { [weak self] in
                guard let self, self.running else { return }
                self.log("wired_foreground_rescan session_open=\(self.session != nil)")
                self.retryAt = 0
                self.scan()
                }
            }
        ]
        EAAccessoryManager.shared().registerForLocalNotifications()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.current.add(timer, forMode: .common)
        self.timer = timer
        publish(.listening, reason: "插入车机数据口；若出现本 App 的通信提示，请点允许")
        log("wired_started declared_protocols=\(declaredProtocols)")
        scan()
    }

    func stop() {
        worker.perform { self.stopOnWorker(); self.worker.shutdown() }
    }

    private func stopOnWorker() {
        precondition(worker.isCurrent)
        guard running else { return }
        running = false
        timer?.invalidate()
        timer = nil
        for token in notifications { NotificationCenter.default.removeObserver(token) }
        notifications.removeAll()
        // ProbeModel owns the process-wide registration so an accessory can still wake the
        // app after this link stops. Unregistering here would silently disable that path.
        clearSession(cause: "user_stopped")
        inbox.reset()
        publish(.closed)
        log("wired_stopped")
    }

    private func scan() {
        guard running, session == nil, now >= retryAt, attempts < 10 else { return }
        retryAt = now + 2
        let accessories = EAAccessoryManager.shared().connectedAccessories
        let fingerprint = accessories.map { "\($0.connectionID):\($0.protocolStrings.joined(separator: ","))" }.sorted().joined(separator: "|")
        if fingerprint != scanFingerprint || now - lastScanLoggedAt >= 15 {
            scanFingerprint = fingerprint; lastScanLoggedAt = now
            log("wired_scan count=\(accessories.count) elapsed=\(Int(now - startedAt)) declared=\(declaredProtocols)")
            for item in accessories { log("wired_accessory name=\(item.name) reported_protocols=\(item.protocolStrings)") }
        }
        guard let found = accessories.first(where: {
            !CarLifeAccessoryProtocols.matching(declared: declaredProtocols, reported: $0.protocolStrings).isEmpty
        }) else {
            emptyScans += 1
            onNoAccessory?(now - startedAt)
            publish(.listening, reason: CarLifeWiredDiagnostics.waitingReason(
                accessoryCount: accessories.count, hasMatch: false, elapsed: now - startedAt))
            return
        }
        emptyScans = 0
        if candidateID != found.connectionID { attempts = 0; candidateID = found.connectionID }
        attempts += 1
        let matches = CarLifeAccessoryProtocols.matching(declared: declaredProtocols, reported: found.protocolStrings)
        // This is this app's attempt order, not iOS's choice of which app to launch.
        log("wired_accessory name=\(found.name) reported_protocols=\(found.protocolStrings) attempt=\(attempts) will_try=\(matches)")
        var openedAny = false
        for (index, name) in matches.enumerated() {
            guard let opened = EASession(accessory: found, forProtocol: name),
                  let reader = opened.inputStream, let writer = opened.outputStream else {
                log("wired_open_failed protocol=\(name) index=\(index) of=\(matches.count)")
                continue
            }
            accessory = found
            session = opened
            input = reader
            output = writer
            decoder.reset()
            outgoing.reset()
            sentFrames = 0
            phase = "awaiting_version"
            openedAt = now
            lastProgressAt = now
            makeSession(peer: found.name)
            reader.delegate = self
            writer.delegate = self
            reader.schedule(in: .current, forMode: .common)
            writer.schedule(in: .current, forMode: .common)
            reader.open()
            writer.open()
            log("wired_opened name=\(found.name) protocol=\(name)")
            publish(.listening, reason: "USB 会话已打开，等待车机版本")
            openedAny = true
            return
        }
        if !openedAny {
            // Every candidate protocol refused. iOS grants one accessory session per protocol
            // and another app may already hold the generic ones, so say so rather than leaving
            // the UI on "waiting".
            log("wired_open_exhausted tried=\(matches) declared=\(declaredProtocols)")
        }
        publish(attempts == 10 ? .failed : .listening,
                reason: CarLifeWiredDiagnostics.waitingReason(
                    accessoryCount: accessories.count, hasMatch: true, elapsed: now - startedAt))
    }

    private func makeSession(peer: String) {
        firstReadHeader = ""
        var config = CarLifeConfig()
        config.externalAccessoryProtocol = true
        config.usbAudioEnabled = audioRoute.usesCarLifeAudio
        config.preferredOutputWidth = preferredOutput?.width
        config.preferredOutputHeight = preferredOutput?.height
        config.preferPortrait = preferPortrait
        config.desiredLandscape = desiredLandscape
        config.forcedOrientation = forcedOrientation
        config.forcedFPS = preferredFPS
        if preferredFPS > 0 { config.fps = preferredFPS }
        var deviceInfo = CarLifeDeviceInfo()
        deviceInfo.model = UIDevice.current.model
        var machine = utsname()
        if uname(&machine) == 0 {
            deviceInfo.model = withUnsafeBytes(of: &machine.machine) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
        }
        deviceInfo.systemVersion = UIDevice.current.systemVersion
        log("wired_codec=external_accessory fields=length,type,scope,command media_header=12 audio_route=\(audioRoute.rawValue)")
        let selected = CarLifeSession(
            peer: peer, config: config, info: deviceInfo, host: self,
            status: { [weak self] status in
                guard let self, self.running else { return }
                var measured = status
                measured.frames = self.sentFrames
                self.latestStatus = measured
                self.delegate?.serverDidUpdate(status: measured)
            },
            diagnostic: { [weak self] line in
                guard let self else { return }
                self.log("wired \(line)")
                if let phase = CarLifeHandshakePhase.parse(line) { self.phase = phase }
            }
        )
        carlife = selected
        // Standard EA/USB multiplexing has six lanes. TCP's optional seventh lane is separate.
        for channel in 1...6 { selected.attach(CarLifeEAChannel(channel: channel, link: self)) }
        selected.setNavigationActive(navigationActive)
    }

    private func tick() {
        guard running else { return }
        scan()
        if carlife?.streaming == true, now - lastPipelineAt >= 10 {
            lastPipelineAt = now; let p = pipeline.take()
            log(String(format: "usb_pipeline inputs=%d writes=%d admission_dropped=%d max_input_gap_ms=%.1f max_write_gap_ms=%.1f max_queue_ms=%.1f pending=%d audio_dropped=%d thermal=%d static_source_may_skip_frames=true", p.inputs,p.writes,p.dropped,p.inputGapMS,p.writeGapMS,p.queueMS,outgoing.pendingBytes,audioDropped,ProcessInfo.processInfo.thermalState.rawValue))
        }
        carlife?.tick() // Includes the delayed result when a receiver sends no challenge.
        if let carlife, !carlife.isActive {
            fail("USB 心跳发送失败，正在重新连接", cause: "session_inactive")
        } else if !outgoing.isEmpty, now - lastProgressAt > 4 {
            fail("USB 写入超时", cause: "write_timeout")
        } else if let carlife, !carlife.authenticated, now - openedAt > 30 {
            fail("握手超时：\(CarLifeHandshakePhase.title(phase))，可点重新连接", cause: "handshake_timeout")
        }
    }

    private func clearSession(cause: String) {
        if session != nil {
            log("wired_session_end cause=\(cause) written_messages=\(outgoing.writtenPackets) written_bytes=\(outgoing.writtenBytes) video_frames=\(sentFrames) pending=\(outgoing.pendingBytes)")
        }
        epoch += 1
        outputDrainScheduled = false
        // Release streams on the same run loop on which they were scheduled.
        input?.delegate = nil
        output?.delegate = nil
        input?.remove(from: .current, forMode: .common)
        output?.remove(from: .current, forMode: .common)
        input?.close()
        output?.close()
        input = nil
        output = nil
        carlife?.close(cause: cause)
        carlife = nil
        session = nil
        accessory = nil
        decoder.reset()
        outgoing.reset()
    }

    private func fail(_ message: String, cause: String) {
        log("wired_error cause=\(cause) phase=\(phase) pending=\(outgoing.pendingBytes)")
        clearSession(cause: cause)
        retryAt = now + 2
        publish(.failed, reason: message)
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        precondition(worker.isCurrent)
        guard running, stream === input || stream === output else { return }
        if event.contains(.errorOccurred) {
            fail(stream.streamError?.localizedDescription ?? "USB 数据流错误", cause: "stream_error")
        } else if event.contains(.endEncountered) {
            fail("USB 数据流已结束，等待重新连接", cause: "stream_ended")
        } else {
            if event.contains(.openCompleted) {
                let inputState = input.map { String($0.streamStatus.rawValue) } ?? "none"
                let outputState = output.map { String($0.streamStatus.rawValue) } ?? "none"
                log("wired_stream_opened lane=\(stream === input ? "input" : "output") input_status=\(inputState) output_status=\(outputState)")
            }
            if event.contains(.hasBytesAvailable) { readAvailable() }
            if event.contains(.hasSpaceAvailable) { flushOutput() }
        }
    }

    private func readAvailable() {
        guard let input else { return }
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var readBytes = 0
        do {
            while input.hasBytesAvailable, readBytes < 65_536 {
                let count = input.read(&chunk, maxLength: chunk.count)
                if count < 0 { throw CarLifeOutputError.writeFailed }
                if count == 0 { break }
                readBytes += count
                if firstReadHeader.isEmpty {
                    // Only the outer+inner headers, never control/auth/navigation payloads.
                    firstReadHeader = chunk.prefix(min(count, 16)).map { String(format: "%02x", $0) }.joined()
                    log("wired_rx_first_header hex=\(firstReadHeader)")
                }
                let messages = try decoder.append(Data(chunk.prefix(count)))
                for message in messages { carlife?.receive(message) }
            }
            if input.hasBytesAvailable {
                let current = epoch
                worker.perform { [weak self] in
                    guard let self, self.running, self.epoch == current else { return }
                    self.readAvailable()
                }
            }
        } catch {
            log("wired_frame_error detail=\(error) first_header=\(firstReadHeader) codec=external_accessory")
            fail("USB 帧解析失败：\(error)", cause: "frame_error")
        }
    }

    func write(_ message: CarLifeMessage) -> Bool {
        precondition(worker.isCurrent)
        guard running, output != nil else { return false }
        do {
            if outgoing.isEmpty { lastProgressAt = now }
            let queuedAt = now
            let accepted = try outgoing.enqueue(message) { [weak self] in
                guard let self else { return }
                if message.id == 131073 {
                    self.sentFrames += 1
                    self.pipeline.written(at: self.now, queuedAt: queuedAt)
                    self.delegate?.serverDidSendVideo(bytes: message.payload.count)
                } else if ![131074, 0x30006].contains(message.id) {
                    self.log("wired_tx_written channel=\(message.channel) id=\(message.id) payload_bytes=\(message.payload.count) written_messages=\(self.outgoing.writtenPackets) written_bytes=\(self.outgoing.writtenBytes) peer_acceptance=unconfirmed")
                    if [65584, 65607, 65604, 65574].contains(message.id) {
                        self.log("navi_written id=\(message.id) body_hex=\(message.payload.map { String(format: "%02x", $0) }.joined()) peer_acceptance=unconfirmed")
                    }
                }
            }
            guard accepted else {
                if message.id == 0x30006 {
                    audioDropped += 1
                    if audioDropped == 1 || audioDropped % 50 == 0 { log("usb_audio_backpressure dropped=\(audioDropped) pending=\(outgoing.pendingBytes)") }
                    scheduleOutput(); return false
                }
                if message.channel == 2, message.id == 131073 {
                    // A droppable AU is not a stream failure. The session pauses video and
                    // waits for recovery; control traffic and the existing EA session survive.
                    log("wired_video_backpressure pending=\(outgoing.pendingBytes) session_preserved=true")
                    scheduleOutput()
                    return false
                }
                let current = epoch
                worker.perform { [weak self] in
                    guard let self, self.epoch == current else { return }
                    self.fail("USB 发送积压，请重新连接", cause: "output_overflow")
                }
                return false
            }
            scheduleOutput()
            return true
        } catch { log("wired_encode_error \(error)"); return false }
    }

    private func scheduleOutput() {
        guard !outputDrainScheduled else { return }
        outputDrainScheduled = true
        let current = epoch
        worker.perform { [weak self] in
            guard let self, self.epoch == current else { return }
            self.outputDrainScheduled = false
            self.flushOutput()
        }
    }

    private func flushOutput() {
        guard running, let output else { return }
        do {
            // EA queues complete packets, as the working iOS reference does. Short writes
            // resume at the saved byte offset; Android AOA transfer boundaries are not used.
            let written = try outgoing.drain(to: output, maxChunks: 1)
            if written > 0 { lastProgressAt = now }
            // Yield after one byte budget. A blocked stream waits for hasSpaceAvailable.
            if written > 0, !outgoing.isEmpty, output.hasSpaceAvailable { scheduleOutput() }
        } catch { fail("USB 写入失败：\(error)", cause: "write_failed") }
    }

    func sendVideo(accessUnit: Data, keyframe: Bool = false) {
        pipeline.input(at: ProcessInfo.processInfo.systemUptime)
        let admitted = inbox.submit(keyframe: keyframe)
        guard admitted.accepted else {
            pipeline.drop()
            if admitted.requestKeyframe { delegate?.serverRequestsKeyframe() }
            return
        }
        if !worker.perform({
            defer { self.inbox.complete() }
            guard self.running, self.carlife?.streaming == true else { return }
            if keyframe, self.outgoing.pendingBytes > 128 * 1024 {
                let dropped = self.outgoing.discardUnstartedVideo()
                if dropped > 0 { self.log("wired_video_fresh_idr dropped_stale=\(dropped)") }
            }
            _ = self.carlife?.video(accessUnit)
        }) { inbox.complete() }
    }

    func sendNextTurn(_ info: CarLifeNextTurnInfo) -> Bool {
        worker.value { self.carlife?.sendNextTurn(info) ?? false } ?? false
    }
    func nudgeNavigationFocus() -> Bool {
        worker.value { self.carlife?.nudgeNavigationFocus() ?? false } ?? false
    }
    /// v2.0.1：车机没订阅导航时重播导航模块开始，给它一次重新订阅的机会。
    func retryNavigationAnnounce() -> Bool {
        worker.value { self.carlife?.retryNavigationAnnounce() ?? false } ?? false
    }
    func sendPCM(_ lane: CarLifeAudioLane, data: Data?, timestamp: UInt32 = 0) {
        guard audioRoute.usesCarLifeAudio else { return }
        if let data {
            pcmSent += 1
            if pcmSent == 1 || pcmSent % 500 == 0 { log("pcm_lane_sent count=\(pcmSent) bytes=\(data.count)") }
            let admitted = audioInbox.submit(keyframe: true)
            guard admitted.accepted else { return }
            if !worker.perform({ [weak self] in
                guard let self else { return }; defer { self.audioInbox.complete() }
                _ = self.carlife?.sendPCM(lane, data: data, timestamp: timestamp)
            }) { audioInbox.complete() }
        } else { worker.perform { [weak self] in self?.carlife?.stopPCM(lane) } }
    }
    func sendMediaMetadata(_ value: CarLifeMediaMetadata) {
        worker.perform { [weak self] in _ = self?.carlife?.sendMediaMetadata(value) }
    }

    func sendAssistantGuide(_ info: CarLifeAssistantGuideInfo) -> Bool {
        worker.value { self.carlife?.sendAssistantGuide(info) ?? false } ?? false
    }

    func setNavigationActive(_ active: Bool) {
        worker.perform {
            self.navigationActive = active
            self.carlife?.setNavigationActive(active)
        }
    }

    deinit { worker.shutdown() }

    func sessionDidNegotiateVideo(width: Int, height: Int, fps: Int, frameWidth: Int, frameHeight: Int) {
        delegate?.serverDidNegotiate(width: width, height: height, fps: fps,
                                     frameWidth: frameWidth, frameHeight: frameHeight)
    }
    /// 车辆按钮回桌面：让车机 CarLife 退回自己的桌面，会话保留。
    func notifyCarBackground() {
        if let carlife {
            carlife.notifyBackgroundToCar()
        } else {
            log("wired_car_background skipped reason=no_carlife_session")
        }
    }

    /// 回到车机上的 CarLife 画面：重新宣告前台。
    func notifyCarForeground() {
        carlife?.notifyForegroundToCar()
    }

    /// 车机点回 CarLife 重进：重播视频编码信息，车机才按新码流解画面。
    func reannounceVideoInfo() { _ = carlife?.reannounceVideoInfo() }

    func sessionRequestsKeyframe() { delegate?.serverRequestsKeyframe() }
    func sessionDidResumeVideo() { delegate?.serverDidResumeVideo() }
    func sessionDidTouch(_ event: CarLifeTouchEvent) { delegate?.serverDidTouch(event) }
    func sessionDidReceiveFeatures(_ features: [CarLifeReceiverFeature]) { delegate?.serverDidReceiveFeatures(features) }
    func sessionDidRequestDataSubscription(_ modules: [CarLifeDataModule]) {
        delegate?.serverDidRequestDataSubscription(modules)
    }
    func sessionDidChangeDataSubscription(started: Bool, modules: [CarLifeDataModule]) {
        delegate?.serverDidChangeDataSubscription(started: started, modules: modules)
    }
    func sessionDidKey(_ key: CarLifeKey) { delegate?.serverDidKey(key) }

    private func log(_ line: String) { delegate?.serverDidLog(line) }
    private func publish(_ state: CarLifeState, reason: String? = nil) {
        latestStatus = CarLifeStatus(state: state, peer: accessory?.name, reason: reason)
        delegate?.serverDidUpdate(status: latestStatus)
    }
}
#endif
