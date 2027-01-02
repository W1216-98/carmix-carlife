// One head unit and one authenticated lifetime. A reconnect always receives a new instance.

import Foundation

enum CarLifeProtocolError: Error, Equatable {
    case code(String)
    case unexpectedPhase
    case versionMismatch
    case authRejected
    case invalidDisplay
    case malformedProtobuf
}

/// What the session needs from its host: video sinks and control callbacks.
protocol CarLifeSessionHost: AnyObject {
    /// Announces the negotiated picture size and frame rate.
    func sessionDidNegotiateVideo(width: Int, height: Int, fps: Int, frameWidth: Int, frameHeight: Int)
    /// Asks the video source for a keyframe.
    func sessionRequestsKeyframe()
    /// 车机自己从 Android 桌面点回 CarLife，重新要视频：需要重播编码信息和关键帧。
    func sessionDidResumeVideo()
    func sessionDidTouch(_ event: CarLifeTouchEvent)
    func sessionDidReceiveFeatures(_ features: [CarLifeReceiverFeature])
    func sessionDidKey(_ key: CarLifeKey)
    /// The head unit asked which navigation modules this phone can provide.
    func sessionDidRequestDataSubscription(_ modules: [CarLifeDataModule])
    /// The head unit started or stopped a navigation data stream.
    func sessionDidChangeDataSubscription(started: Bool, modules: [CarLifeDataModule])
}

extension CarLifeSessionHost {
    func sessionDidReceiveFeatures(_ features: [CarLifeReceiverFeature]) {}
    func sessionDidRequestDataSubscription(_ modules: [CarLifeDataModule]) {}
    func sessionDidChangeDataSubscription(started: Bool, modules: [CarLifeDataModule]) {}
    func sessionDidResumeVideo() {}
}

/// One CarLife session driving the head unit's handshake.
final class CarLifeSession {
    private let peer: String
    private let config: CarLifeConfig
    private let info: CarLifeDeviceInfo
    weak var host: CarLifeSessionHost?
    private let status: (CarLifeStatus) -> Void
    private let diagnosticSink: (String) -> Void
    /// The source's current H.264 format, used to reuse its size when it already fits.
    private let sourceFormat: () -> (width: Int, height: Int)?
    private let clock: () -> Int64

    private var channels: [Int: CarLifeChannel] = [:]
    private let crypto = CarLifeCrypto()
    private var version = false
    /// How many times a repeated HU_VERSION was answered, for the diagnostics log.
    private var versionResendReplies: Int = 0
    /// True once the head unit sent anything past its version announcement, i.e. it accepted
    /// the MATCH and moved on. Read by the real-car diagnostics to separate "never received our
    /// MATCH" from "received it and keeps re-announcing".
    private var sawAdvance = false
    private var peerMajor: Int64 = 0
    private var peerMinor: Int64 = 0
    private var profile: CarLifeReceiverProfile?
    private var deviceSent = false
    private var authAnswered = false
    private var authAccepted = false
    private var deviceSentAt: Int64?
    private var nativeStatisticsAnswered = false
    private var initialModulesSent = false
    private var presenceSent = false
    private var accessoryCapabilitiesSent = false
    private var audioSequenceStarted = false
    private var audioStreamOpen = false
    private var pendingMediaMetadata = CarLifeMediaMetadata()
    private var sentAccessoryDeviceInfo: Data?
    private var phoneVerificationRequested = false
    private var phoneVerified = false
    private var phoneRejected = false
    private(set) var authenticated = false
    /// Exposed so the server stops probing once the head unit has authenticated.
    private(set) var streaming = false
    private var videoRequestedOnce = false
    private(set) var width = 0
    private(set) var height = 0
    private(set) var fps: Int
    private var encoderChannel = 1
    private var encryptionRequested = false
    private var frameWidth = 0
    private var frameHeight = 0
    private var lastSent: Int64
    private var sent: Int64 = 0
    /// v2.2.5（用户 01:48 日志补充单）：点回 CarLife 的耗时观测点，98313 到达时打点，
    /// 首帧真正送达车机时落一条 `car_ui_reenter_first_frame ms=`。
    private var reenterMarkAt: Int64?
    /// v2.2.7（用户追加单）：这条会话是否真的走过认证。
    /// 只有它为真，Server 才允许把这一路 peer 记成下次的探测目标 ——
    /// 否则一条乱连进来的 socket（invalidPayloadLength）就能把车机地址顶掉。
    private(set) var reachedAuthenticated = false
    private let createdAt: Int64
    /// Three refused keepalives in a row mean the head unit is gone, so a link that only looks
    /// alive is closed instead of waiting for the kernel's default two-hour probe.
    private var keepaliveWatchdog = CarLifeKeepaliveWatchdog()
    /// v2.3.9（P0-2）：心跳通道（channel=2）第一次写失败就等于管道已死。抛给 Server 立刻
    /// 收尾，不再继续 streaming 白送 —— 02:52:02 判死之后还照送了 8 秒帧才等到 peer_closed。
    /// v2.3.10（用户合并稿 P0-2）：带上是哪条通道写失败。心跳这一路写失败 ≠ 整条会话死，
    /// Server 要先做通道级恢复，会话级收尾只在「对端确实静默 ≥5s」之后才允许。
    var onHeartbeatLaneDead: ((Int) -> Void)?
    /// v2.3.10（用户合并稿 P0-2）：本会话最近一次「真的收到对端数据」的时刻。
    /// 原来 `session_closed cause=peer_closed` 里的 peer_closed 只是读循环的默认初值，
    /// 本端 transport.close() 让读循环读到 EOF 也报 peer_closed —— 于是「我们关的」和
    /// 「车机关」在日志里长得一模一样。有这一条才分得清。
    private(set) var lastInboundAt: Date = Date()
    /// v2.3.10（P0-2）：只把某条通道挂起（停灌），不动会话本身。
    func suspendLane(_ lane: Int, reason: String) {
        guard suspectLanes.insert(lane).inserted else { return }
        diagnostic("lane_suspended channel=\(lane) reason=\(reason) 只停这一路，会话保留")
    }
    private var lastKeyframeRequestAt: Int64
    // build142 keeps two clocks independent of normal video/control writes. A continuous
    // stream must not starve these packets, and neither is sent before VIDEO_START.
    private var accessoryHandshakeComplete = false
    private var lastAccessoryKeepaliveAt: Int64
    private var lastAccessoryProgressAt: Int64
    private var accessoryHeartbeatCounter: Int64 = 0
    private var accessoryVideo = CarLifeEAVideoRecovery()
    private var phase = "awaiting_version"
    private var previousTouchCount = 0
    private var activeContacts: [CarLifeTouchContact] = []
    /// How many attached transports are the single USB accessory stream.
    private var usbChannels = 0
    private let writeLock = NSLock()
    var isActive = true
    /// Navigation modules the head unit asked about, and whether it told us to stream.
    private var subscribedModules: [CarLifeDataModule] = []
    private var streamingModules: [CarLifeDataModule] = []
    private var navigationAnnounced = false
    /// A duplicate MODULE_STATUS is sent once at the first turn card. Some Honda head units
    /// ignore a nav start that arrives before their data subscription and only focus the
    /// cluster card after the module is announced again. This is the official status payload,
    /// not a vendor-specific command.
    private var navigationFocusNudged = false
    /// True after a guidance card was accepted and before its hide is accepted. The hide must
    /// be written before MODULE_STATUS stop, or the head unit may keep the last route card.
    private var navigationContentVisible = false
    /// Phone navigation activity is independent of whether the HU requested HUD data.
    /// Waiting for SUBSCRIBE_START before announcing this creates a circular wait.
    private var navigationSourceActive = false
    /// The forwarder retries every second, so an unsubscribed head unit is reported once rather
    /// than on every attempt.
    private var reportedUnsubscribedNextTurn = false

    /// Newer receivers (CarLife 4.3) send no challenge and wait for the sender's 65611.
    private static let unsolicitedAuthAfterNs: Int64 = 3_000_000_000
    /// v1.8.8：5 秒 → 2 秒。CarMode 明文日志里是每秒向 iPhone 要一次关键帧
    /// （`Requested a new CarPlay video keyframe` 每秒一条），所以车机任何时候断流都能 1 秒内恢复。
    /// 我们 5 秒一次，最坏情况车机要干等 5 秒才有 IDR，这就是「回桌面再进来黑屏 3 秒」的放大器。
    private static let keyframeRefreshIntervalNs: Int64 = 2_000_000_000
    private static let quietRxIds: Set<Int> = [131074, 425985, 425998, 360449]
    private static let quietTxIds: Set<Int> = [
        131073, 131074, 0x30001, 0x30002, 0x30006,
        0x1B, 0x26, 0x35
    ]

    init(
        peer: String,
        config: CarLifeConfig,
        info: CarLifeDeviceInfo,
        host: CarLifeSessionHost,
        status: @escaping (CarLifeStatus) -> Void,
        diagnostic: @escaping (String) -> Void,
        sourceFormat: @escaping () -> (width: Int, height: Int)? = { nil },
        clock: @escaping () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds) }
    ) {
        self.peer = peer
        self.config = config
        self.info = info
        self.host = host
        self.status = status
        self.diagnosticSink = diagnostic
        self.sourceFormat = sourceFormat
        self.clock = clock
        fps = config.fps
        createdAt = clock()
        lastSent = createdAt
        lastKeyframeRequestAt = createdAt
        lastAccessoryKeepaliveAt = createdAt
        lastAccessoryProgressAt = createdAt
    }

    // MARK: - Transport

    func attach(_ channel: CarLifeChannel) {
        guard isActive else { channel.close(); return }
        if let previous = channels[channel.channel], previous !== channel { previous.close() }
        channels[channel.channel] = channel
        usbChannels = channels.values.filter(\.isUsb).count
        diagnostic("transport_opened peer=\(peer) channel=\(channel.channel) transport=\(channel.isUsb ? "usb" : "tcp")")
        if channel.channel == 1 { publishCapabilitiesIfNeeded() }
    }

    /// True when the receiver reached the phone over the USB accessory stream.
    private var transportsUsb: Bool { usbChannels > 0 }

    /// DEBUG ONLY. `CarLifeConfig.forceNativeV2` lets the desk-side HU simulator
    /// (tools/hu_sim/hu_sim.py) exercise the native protocol-2 path over TCP. It is false
    /// in production, so every expression below keeps its exact USB-only behaviour.
    private var nativeV2Transport: Bool { transportsUsb || config.forceNativeV2 }

    /// Native protocol 2 over EA is not the newer 3/4 authentication state machine.
    /// Keep this compatibility path separate from TCP and from newer USB receivers.
    private var accessorySession: Bool { config.externalAccessoryProtocol && transportsUsb }
    private var nativeUSBV2: Bool { !accessorySession && nativeV2Transport && peerMajor == 2 }

    /// How many attached transports reported themselves as the USB accessory stream.
    var channelsWithUsb: Int { usbChannels }

    func owns(_ channel: CarLifeChannel) -> Bool { channels[channel.channel] === channel }

    func ownsChannel(_ channel: Int) -> Bool { channels[channel] != nil }

    /// 车辆按钮「回车机桌面」：告诉车机「手机端退到后台」。
    /// 65562 = 0x1001A BACKGROUND，与启动时发的前台通知 65563(0x1001B) 成对。
    /// 注意：不要再发 65561(0x10019 SCREEN_OFF)。实测安卓车机端收到关屏后只是停解码，
    /// 仍全屏停在最后一帧，既没回桌面又动不了 —— 这才是「点图标后车机卡住」的原因。
    @discardableResult
    func notifyBackgroundToCar(probeID: Int = 0) -> Bool {
        let background = send(1, 65562)
        // CarLife 每个数据通道都是 INIT(0x..01) / DATA(0x..06) / STOP(0x..02) 三件套。
        // 视频走通道 2，发 0x20002 = 131074 就是对端「这一路投屏结束」的标准语义：
        // 车机端 CarLife 收到后结束投屏、退回它自己的桌面，而控制通道和心跳完全保留。
        // 之前猜的 SCREEN_OFF(65561) 只是让车机停解码，所以画面冻在最后一帧。
        let videoStop = false
        // 调试用：逐个试候选的「回桌面」消息号，找到车机认的那一个再固化。
        var probe = false
        if probeID > 0 {
            probe = send(1, probeID)
            diagnostic("car_home_probe id=\(probeID) sent=\(probe)")
        }
        // 刻意不再主动发通道 2 的 STOP：那把「投屏结束」告诉 iOS 以后，iOS 会把 CarPlay 音频
        // 静音掉（音乐跟着没声），再点进来还会黑屏。车机认 probe 号后会自己回 video_stopped。
        // 万一 1.5 秒没退，再补一次标准 STOP 兜底，保证一定回得去桌面。
        // 1.7.9 日志：probe 65569 发出去 1 秒内车机就回 video_stopped（03:50:05），根本用不到兜底；
        // 反而是车机在 03:50:11 把整条 TCP 关掉（peer_closed），会话、音频一起没了 ——
        // 这就是「点图标退出去声音立马就关」。所以兜底绝不能再发通道 2 的 STOP，
        // 那条等于告诉车机「这次投屏彻底结束」，它会把连接一起收掉。退回再发一次 probe。
        if probeID > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.isActive, self.streaming else { return }
                let ok = self.send(1, probeID)
                self.diagnostic("car_home_retry id=\(probeID) sent=\(ok) cause=no_video_stopped_in_2s")
            }
        }
        diagnostic("car_background_notice sent=\(background) id=65562 video_stop=\(videoStop) probe=\(probeID) sent=\(probe) session_kept=true")
        return background || probe
    }

    /// 从车机桌面回来时重播一次视频编码信息，车机才知道接下来该怎么解画面。
    @discardableResult
    func reannounceVideoInfo() -> Bool { encoderInfo() }

    /// 从「已退到后台」回到前台：宣告前台，车机继续收画面。
    @discardableResult
    func notifyForegroundToCar() -> Bool {
        let ok = send(1, 65563)
        diagnostic("car_foreground_notice sent=\(ok) id=65563")
        return ok
    }

    func close(cause: String = "local_close") {
        guard isActive else { return }
        isActive = false
        diagnostic("session_closed cause=\(cause) sent=\(sent) counter=video_frames")
        for channel in channels.values { channel.close() }
        channels.removeAll()
        usbChannels = 0
        keepaliveWatchdog.reset()
        subscribedModules = []
        streamingModules = []
        navigationAnnounced = false
        navigationFocusNudged = false
        navigationContentVisible = false
        reportedUnsubscribedNextTurn = false
        audioSequenceStarted = false
        audioStreamOpen = false
        releaseTouches()
    }

    // MARK: - Receive

    func receive(_ wire: CarLifeMessage) {
        // v2.3.10（P0-2）：任何一行入站数据都算对端还活着，用于区分「本端关的」和「车机关」。
        lastInboundAt = Date()
        guard isActive else { return }
        let message: CarLifeMessage
        do { message = try crypto.transform(wire, encrypt: false) }
        catch { diagnostic("decrypt_failed id=\(wire.id)"); return }

        if !Self.quietRxIds.contains(message.id) {
            diagnostic("rx channel=\(message.channel) id=\(message.id) bytes=\(message.payload.count)")
        }
        // A head unit that accepted the MATCH advances to HU_INFO (98307) / STATISTIC (98343).
        // One that never parsed it keeps re-announcing 98305 and nothing else. This line makes
        // the two cases distinguishable in a single real-car log without guessing.
        if version, message.id == 98305 {
            diagnostic("hu_reannounced_version while_negotiated=true advanced=\(sawAdvance ? 1 : 0) replies_suppressed=\(versionResendReplies)")
        }
        if version, message.id != 98305, message.id != 131074, !Self.quietRxIds.contains(message.id) {
            if !sawAdvance {
                sawAdvance = true
                diagnostic("hu_advanced past_version id=\(message.id) retries_suppressed=\(versionResendReplies)")
            }
        }
        if message.id == 360449 && message.channel == 5 {
            // Microphone PCM; the probe app has no upstream voice path yet.
            return
        }
        if !version && message.id != 98305 { return }

        do {
            switch message.id {
            case 98305: try handleVersion(message)
            case 98343:
                if accessorySession { sendAccessoryCapabilities(includeSubscription: true) }
                else { handleStatistics() }
            case 98307:
                if accessorySession { sendAccessoryCapabilities(includeSubscription: true) }
                else { _ = sendDevice() }
            case 98376: try handleAuthChallenge(message)
            case 98378: try handleAuthAccepted(message)
            case 98380: try handleEstablished(message)
            case 98386: handleFeatureConfigResponse(message)
            case 98411: try handleEncryptionRequest(message)
            case 98413:
                try require(!crypto.active, "unexpected_phase")
                _ = send(1, 65646)
            case 98415: try crypto.activate()
            case 98311: try handleVideoNegotiation(message)
            case 98313:
                try require(authenticated && width > 0, "unexpected_phase")
                // 车机从自己的桌面点回 CarLife 时会再要一次视频。这时候编码器可能被停过，
                // 必须重播编码信息 + 重新起编码（强制 IDR），否则车机拿到码流也解不出画面 —— 黑屏。
                let reentered = !streaming && videoRequestedOnce
                videoRequestedOnce = true
                if accessorySession {
                    accessoryHandshakeComplete = true
                    accessoryVideo.start()
                    diagnostic("ea_handshake_complete video_gate=waiting_for_idr keepalive=independent")
                    if config.usbAudioEnabled { beginAudioSequence() }
                }
                streaming = true
                // 无线也要走一遍音频声明序列，否则车机不认第 3 条通道上的音频包。
                if config.usbAudioEnabled { beginAudioSequence() }
                stage("video_requested")
                lastKeyframeRequestAt = clock()
                host?.sessionRequestsKeyframe()
                if reentered {
                    reenterMarkAt = clock()
                    diagnostic("car_reentered_video 车机点回 CarLife，重播编码信息并强制关键帧")
                    host?.sessionDidResumeVideo()
                }
            case 98315:
                if authenticated { host?.sessionRequestsKeyframe() }
            case 98314:
                streaming = false
                stage("video_stopped")
                releaseTouches()
                report(.authenticated)
            case 425985, 425998: try handleTouch(message)
            case 425992: try handleKey(message)
            case 98371: handleDataSubscribe(message)
            case 98373: handleDataSubscribeStart(message)
            case 98374: handleDataSubscribeStop(message)
            default: break
            }
        } catch {
            diagnostic("error id=\(message.id) cause=\(error)")
        }
    }

    private func handleVersion(_ message: CarLifeMessage) throws {
        let payload = try CarLifeProto.parse(message.payload)
        guard let announced = payload.number(1), (1...Int64(Int32.max)).contains(announced) else {
            diagnostic("version_rejected cause=missing_or_invalid_version")
            throw CarLifeProtocolError.versionMismatch
        }
        // Preserve the established legacy/TCP tolerance of an omitted minor (meaning zero).
        // Native USB v2 follows the full two-field version contract.
        let minor = payload.number(2) ?? 0
        guard (0...Int64(Int32.max)).contains(minor),
              !(nativeV2Transport && !accessorySession && announced == 2 && payload.number(2) == nil) else {
            diagnostic("version_rejected cause=missing_or_invalid_minor")
            throw CarLifeProtocolError.versionMismatch
        }
        if accessorySession {
            if version {
                try require(announced == peerMajor && minor == peerMinor, "version_changed_requires_reconnect")
                if streaming { diagnostic("ea_version_repeat streaming_preserved=true"); return }
                diagnostic("ea_version_repeat reply=retry_same_startup")
            }
            peerMajor = announced; peerMinor = minor
            profile = CarLifeReceiverProfile.of(major: announced)
            // build-142 handle(HU_VERSION): {matchStatus:1}, then MD_INFO, FOREGROUND.
            // requireInts(1,2) in the Android reference validates the incoming HU version,
            // not this response. It was not evidence that MATCH needed field 2.
            guard send(1, 65538, CarLifeProtoWriter().number(1, 1).build()) else { return }
            version = true
            stage("version_matched")
            report(.connected)
            guard sendDevice(), send(1, 65563) else { return }
            diagnostic("ea_startup_sent order=match,device,foreground peer_acceptance=unconfirmed")
            if navigationSourceActive { announceNavigationIfNeeded() }
            return
        }
        if version {
            // A same-version retry must not reset a negotiated encoder, and it must not be
            // answered again either. The Honda-verified native reference
            // (Carlife_on_box tools/boot_native MdMain.java:741-742) logs `version_repeat`
            // and returns WITHOUT a second MATCH: a repeated HU_VERSION is the head unit's
            // own re-announcement of an already negotiated version, not a request for a
            // fresh MATCH. Answering it restarted the head unit's state machine on every
            // 3-second retry, so the HU never advanced past VERSION and never sent
            // HU_INFO / STATISTIC / VIDEO_ENCODER_INIT.
            //
            // Startup is NOT re-fired either. sendNativeStartupIfNeeded() is already
            // idempotent, but re-entering it on each retry re-queued the presence pair and
            // MD_INFO behind the duplicate MATCH, which is what the retry answer used to do.
            try require(announced == peerMajor && minor == peerMinor, "version_changed_requires_reconnect")
            versionResendReplies += 1
            diagnostic("version_repeat major=\(peerMajor) minor=\(peerMinor) count=\(versionResendReplies) device_sent=\(deviceSent) startup_preserved=true reply=suppressed")
            return
        }
        guard let selected = CarLifeReceiverProfile.of(major: announced) else {
            diagnostic("version_rejected major=\(announced)")
            throw CarLifeProtocolError.versionMismatch
        }
        peerMajor = announced
        peerMinor = minor
        profile = selected
        // A refused write must remain retryable when the head unit next announces its version.
        //
        // Retain the existing TCP/Android reference's echoed-major extension here.
        // The iPhone EASession branch above intentionally sends only matchStatus.
        let inRange = announced > 0 && announced <= Int64(Int32.max)
            && minor >= 0 && minor <= Int64(Int32.max)
        let match = inRange ? 1 : 2
        guard send(1, 65538, CarLifeProtoWriter()
            .number(1, Int64(match))
            .number(2, announced)
            .build()) else { return }
        version = true
        stage("version_matched")
        diagnostic("version_selected major=\(announced) minor=\(minor) path=\(nativeUSBV2 ? "native_usb_v2" : "standard") match_status=local_reply_not_peer_confirmation")
        report(.connected)
        if nativeUSBV2 { sendNativeStartupIfNeeded() }
    }

    /// The native v2 sequence proactively announces the phone, without waiting for HU_INFO.
    /// Protocol facts: Carlife_on_box NativeSessionProtocol / MdMain (native v2 startup).
    private func sendNativeStartupIfNeeded() {
        if !presenceSent {
            guard send(1, 65563), send(1, 65560) else { return } // FOREGROUND, SCREEN_ON
            presenceSent = true
        }
        _ = sendDevice()
    }

    @discardableResult
    private func sendDevice() -> Bool {
        if accessorySession {
            // Store the exact bytes for retries. Fields 36/38 are from the working iOS
            // build, not Android's Build.SDK contract or a fabricated CarLife version.
            let payload = sentAccessoryDeviceInfo ?? CarLifeProtoWriter()
                .text(1, info.os).text(4, info.os).text(7, "iPhone")
                .text(14, info.model).text(36, info.systemVersion)
                .text(38, "TempMDToken123").build()
            guard send(1, 65540, payload) else { return false }
            sentAccessoryDeviceInfo = payload
            deviceSent = true; deviceSentAt = clock()
            stage("device_sent")
            return true
        }
        guard !deviceSent else { return true }
        // Field set matches the Honda-verified native reference
        // (Carlife_on_box tools/boot_native NativeSessionProtocol.java:80-87) and carone's
        // independently derived requirement (Pb.kt:169-192): 1 os, 4 brand, 13 manufacturer,
        // 14 model, 20 sdk, 21 sdk_int, 24 carlifeversion. Field 24 is mandatory -- omitting it
        // makes a phone answer 0x1004b {1:0} and close the channel after ~11 s.
        // 2/7/8/10/15/19/25 are Android Build constants this app has no honest value for, so
        // they stay omitted rather than being filled with invented strings.
        guard send(1, 65540, CarLifeProtoWriter()
            .text(1, info.os)
            .text(4, info.brand)
            .text(13, info.manufacturer)
            .text(14, info.model)
            .text(20, info.sdk)
            .number(21, info.sdkInt)
            .text(24, info.carlifeVersion)
            .build()) else { return false }
        deviceSent = true
        deviceSentAt = clock()
        stage("device_sent")
        return true
    }

    /// EA capabilities can precede VIDEO_INIT. Keep our real navigation subscriptions,
    /// but do not import build-142's static song metadata or its USB audio mixer: the
    /// selected sound/lyric route remains the phone's factory Bluetooth path.
    private func sendAccessoryCapabilities(includeSubscription: Bool) {
        guard accessorySession, version, !accessoryCapabilitiesSent else { return }
        if includeSubscription {
            let ack = CarLifeDataSubscriptionEncoder.done(supporting: [.turnByTurn])
            guard send(1, 65604, ack) else { return }
        }
        guard send(1, 65611, CarLifeProtoWriter().number(1, 1).build()),
              send(1, 65617) else { return }
        var modules = CarLifeProtoWriter().number(1, 4)
        for module in [1, 3, 4, 2] {
            modules = modules.data(2, CarLifeProtoWriter().number(1, Int64(module))
                .number(2, module == 2 && (navigationSourceActive || navigationAnnounced) ? 1 : 0).build())
        }
        guard send(1, 65574, modules.build()), send(1, 65585) else { return }
        accessoryCapabilitiesSent = true
        diagnostic("ea_capabilities_sent navigation_forwarding=retained audio_route=bluetooth")
    }

    private func handleStatistics() {
        guard sendDevice(), nativeUSBV2, !nativeStatisticsAnswered, !phoneRejected else { return }
        // MD_AUTHEN_RESULT accepts the HU; it is not a response to the HU's phone challenge.
        guard send(1, 65611, CarLifeProtoWriter().number(1, 1).build()) else { return }
        authAccepted = true
        let features = CarLifeProtoWriter().number(1, 1).data(2, CarLifeProtoWriter()
            .text(1, "MULTI_TOUCH").number(2, 1).build()).build()
        guard send(1, 65617, features), send(1, 65585) else { return }
        nativeStatisticsAnswered = true
        diagnostic("native_statistics_replied hu_accepted=true phone_verification=separate")
    }

    private func handleAuthChallenge(_ message: CarLifeMessage) throws {
        try require(deviceSent, "unexpected_phase")
        phoneVerificationRequested = true
        phoneVerified = false
        let payload = try CarLifeProto.parse(message.payload)
        guard let challenge = payload.text(1) else {
            throw CarLifeProtocolError.malformedProtobuf
        }
        let answer = try CarLifeCrypto.authenticate(info: info, challenge: challenge)
        try require(send(1, 65609, CarLifeProtoWriter().text(1, answer).build()), "auth_reply_write_refused")
        authAnswered = true
        stage("auth_answered")
    }

    private func handleAuthAccepted(_ message: CarLifeMessage) throws {
        try require(authAnswered || (nativeUSBV2 && deviceSent), "unexpected_phase")
        let payload = try CarLifeProto.parse(message.payload)
        guard payload.number(1) == 1 else {
            phoneRejected = true
            authenticated = false
            streaming = false
            report(.failed, reason: "车机未接受手机设备校验，详情已记录")
            throw CarLifeProtocolError.authRejected
        }
        phoneVerified = true
        if nativeUSBV2 {
            stage("phone_verified")
            diagnostic("native_phone_verified waiting=video_init")
            return // v2 does not require the newer 0x1804c acknowledgement.
        }
        authAccepted = true
        stage("auth_accepted")
        _ = send(1, 65611, CarLifeProtoWriter().number(1, 1).build())
    }

    private func handleEstablished(_ message: CarLifeMessage) throws {
        try require(authAccepted && !phoneRejected, "unexpected_phase")
        if authenticated {
            diagnostic("auth acknowledged repeated=true peerMajor=\(peerMajor)")
            return
        }
        authenticated = true
        stage("established")
        report(.authenticated)
        // v2.0.5r14：重连后别等车机再发 video_requested 才开音频道。
        // 车机回桌面时 peer_closed 会把会话整条断掉（20:59:38 → 20:59:51 空了 13 秒），
        // 音乐要等这么久才回得来。认证一过就把音频序列播一遍，音频道提前开着。
        if config.usbAudioEnabled { beginAudioSequence() }
        // CONNECT_TYPE tells the receiver which link carries the media: 2 for the USB accessory
        // stream, 5 for Wi-Fi. Sending 5 over USB makes the receiver wait for sockets that never
        // arrive and the pairing bar stalls.
        let connectType: Int64 = transportsUsb ? 2 : config.connectType
        diagnostic("connect_type=\(connectType) transport=\(transportsUsb ? "usb" : "tcp") force_native_v2=\(config.forceNativeV2 ? 1 : 0)")
        var writer = CarLifeProtoWriter().number(1, 3)
        writer = writer.data(2, CarLifeProtoWriter().text(1, "AAC_SUPPORT").number(2, 0).build())
        writer = writer.data(2, CarLifeProtoWriter().text(1, "CONTENT_ENCRYPTION").number(2, 0).build())
        writer = writer.data(2, CarLifeProtoWriter().text(1, "CONNECT_TYPE").number(2, connectType).build())
        _ = send(1, 65617, writer.build())
    }

    private func handleFeatureConfigResponse(_ message: CarLifeMessage) {
        guard let payload = try? CarLifeProto.parse(message.payload) else { return }
        if let features = try? CarLifeReceiverFeatures.parse(message.payload) {
            host?.sessionDidReceiveFeatures(features)
            diagnostic("hu_features_received count=\(features.count) fields=\(features.map { "\($0.key)=\($0.value)" }.joined(separator: ","))")
        }
        let wantsEncryption = payload.messages(2).contains {
            $0.text(1) == "CONTENT_ENCRYPTION" && $0.number(2) == 1
        }
        if !accessorySession && wantsEncryption && !encryptionRequested && !crypto.active {
            encryptionRequested = true
            _ = send(1, 65642)
        }
    }

    /// v2.0.5r28（用户给定）：画布只认两档标准尺寸，其它一律回落 1280x720。
    static func clampSourceSize(_ w: Int, _ h: Int) -> (width: Int, height: Int, clamped: Bool) {
        let allowed = [(1920, 1080), (1280, 720)]
        if allowed.contains(where: { $0.0 == w && $0.1 == h }) { return (w, h, false) }
        return (1280, 720, true)
    }

    private func handleEncryptionRequest(_ message: CarLifeMessage) throws {
        try require(authenticated && !crypto.active, "unexpected_phase")
        let payload = try CarLifeProto.parse(message.payload)
        guard let key = payload.text(1) else { throw CarLifeProtocolError.malformedProtobuf }
        let encrypted = try crypto.negotiate(publicKey: key)
        _ = send(1, 65644, CarLifeProtoWriter().text(1, encrypted).build())
    }

    private func handleVideoNegotiation(_ message: CarLifeMessage) throws {
        let payload = try CarLifeProto.parse(message.payload)
        guard let rawWidth = payload.number(1), let rawHeight = payload.number(2),
              (16...16384).contains(rawWidth), (16...16384).contains(rawHeight) else {
            throw CarLifeProtocolError.invalidDisplay
        }
        try require(!phoneRejected, "auth_rejected")
        if nativeUSBV2 {
            try require(deviceSent && (!phoneVerificationRequested || phoneVerified), "phone_verification_pending")
        }
        // A native v2 receiver may send INIT directly, or after its own phone verification.
        // Do not wait for the 3/4-only 0x1804c when v2 has already requested video.
        if !authenticated, profile?.challenges == false || nativeUSBV2 || accessorySession && deviceSent {
            authenticated = true
            stage("established")
            diagnostic("video_session_ready peerMajor=\(peerMajor) phone_verification=\(phoneVerificationRequested ? "accepted" : "not_requested")")
            report(.authenticated)
        }
        try require(authenticated, "unexpected_phase")
        let requestedWidth = Int(rawWidth)
        let requestedHeight = Int(rawHeight)
        let scale = min(
            1.0,
            Double(config.maxWidth) / Double(requestedWidth),
            Double(config.maxHeight) / Double(requestedHeight)
        )
        let fittedWidth = max(16, Int(Double(requestedWidth) * scale) / 2 * 2)
        let fittedHeight = max(16, Int(Double(requestedHeight) * scale) / 2 * 2)
        // 「显示」里手动设了尺寸就照做；没设（自动）就跟随对端上报的画布，
        // 让 iOS 按车机 / 安卓端的真实屏幕渲染，而不是固定 1280x720 再缩放。
        if let pw = config.preferredOutputWidth, let ph = config.preferredOutputHeight, pw > 0, ph > 0 {
            width = pw
            height = ph
            diagnostic("video_size manual=\(pw)x\(ph) requested=\(requestedWidth)x\(requestedHeight)")
        } else {
            let auto = CarLifeAutoScreen.fit(requestedWidth: requestedWidth,
                                             requestedHeight: requestedHeight,
                                             maxWidth: config.maxWidth, maxHeight: config.maxHeight)
            // v2.0.5r18：屏幕方向不再跟着「竖屏」设置翻转。用户要求 iPhone 侧永远横屏，
            // 车机自己等比显示；翻转会把横画面塞进竖窗口，车机一拉就是「扁扁的」。
            // v2.0.5r26（用户 2026-12-30 拍板）：画布只认车机上报的尺寸，不再按 iPhone 画布方向去换横/竖。
            // 13:58 日志 141/142 行是我上一版把 1080×2264 换成 2264×1080 发出去，车机竖面板收到横流
            // 就压成一条扁的 —— 这就是「分辨率乱七八糟」。车机旋转后如果它重新上报（98311），
            // 会重新走这里，按新值重设画布并重建编码器，不需要重连。
            // v2.0.5r28（用户给定）：只认 1920x1080 / 1280x720 两档标准画布。
            // 车机上报的 1080x2264 这类多半是它自己的设备屏幕（测试机当车机用时就是这样），
            // 直接当画布发出去，车机再铺一次就变形，所以一律回落 1280x720。
            // v2.1.7（用户 2026-12-30 明确要求）：车机那边固定 1920x720。
            // 这是 CarLife 协商后发给车机的流尺寸，跟 iPhone 自己的 CarPlay 画布（1920x1080）无关，
            // 不要混在一起改。对端上报值只写进日志，不再参与选择。
            width = 1920
            height = 720
            if auto.width != 1920 || auto.height != 720 {
                diagnostic("[size] fixed 1920x720 head-unit output (raw=\(auto.width)x\(auto.height) reason=\(auto.reason))")
            }
            if config.preferPortrait {
                diagnostic("screen_portrait_request_ignored 输出保持横屏 \(width)x\(height)，竖屏车机由车机等比显示")
            }
            // 有线（EA / USB 共享网络）和无线都走这里；reason 说明这次为什么选这个尺寸。
            diagnostic("video_size fixed=\(width)x\(height) reason=head_unit_fixed fitted=\(fittedWidth)x\(fittedHeight) transport=\(accessorySession ? "usb_accessory" : "network")")
        }
        frameWidth = width
        frameHeight = height
        let requestedFps = payload.number(3).map(Int.init) ?? 0
        if config.forcedFPS > 0 {
            // 手动设了帧率上限就按它出帧：对端（安卓车机端 / 真车机）通常只报 30，
            // 之前会被 min() 压回 30，所以「选 60 没变化」。这里以用户设置为准。
            fps = config.forcedFPS
            diagnostic("fps_manual requested=\(requestedFps) used=\(fps) source=user")
        } else {
            fps = requestedFps > 0 ? min(max(requestedFps, 1), config.fps) : config.fps
        }
        encoderChannel = message.channel
        diagnostic("video_negotiated requested=\(requestedWidth)x\(requestedHeight) selected=\(width)x\(height) fps=\(fps)")
        CarLifeDiag.shared.sizeEvent(screen: "\(width)x\(height)",
                                     declared: "\(requestedWidth)x\(requestedHeight)",
                                     render: "\(width)x\(height) fps=\(fps)", scale: 1, offset: .zero)
        stage("video_negotiated")
        // v2.2.6（用户收口单 P0-2）：fast-attach 命中判定。
        // 车机每次都重跑 version→device→auth→established→video_negotiated 全套，
        // 这套应答我们本来就在同秒完成（见 phase_changed since_session_ms），
        // 真正慢的是车机自己重连。这里把「参数与上轮完全一致」落成 fast_attach_hit，
        // 下一轮点回/重连能一眼看出有没有命中，不用再猜。
        let params = "\(width)x\(height)@\(fps)"
        if let saved = UserDefaults.standard.string(forKey: Self.fastAttachKey), saved == params {
            diagnostic("fast_attach_hit video=\(params) peer=\(peer) 与上轮参数一致，沿用不重算")
        } else {
            diagnostic("fast_attach_miss video=\(params) previous=\(UserDefaults.standard.string(forKey: Self.fastAttachKey) ?? "-")")
        }
        UserDefaults.standard.set(params, forKey: Self.fastAttachKey)
        host?.sessionDidNegotiateVideo(
            width: width, height: height, fps: fps, frameWidth: frameWidth, frameHeight: frameHeight
        )
        _ = encoderInfo()
        report(.authenticated)
    }

    private func handleTouch(_ message: CarLifeMessage) throws {
        guard authenticated, width > 0 else { return }
        let event = try CarLifeInput.touch(
            payload: message.payload,
            raw: message.id == 425998,
            width: width,
            height: height,
            previous: activeContacts
        )
        let count = event.contacts.filter(\.pressed).count
        if count > previousTouchCount { diagnostic("input_down contacts=\(count)") }
        else if count < previousTouchCount { diagnostic("input_up contacts=\(count)") }
        previousTouchCount = count
        activeContacts = event.contacts.filter(\.pressed)
        host?.sessionDidTouch(event)
    }

    private func handleKey(_ message: CarLifeMessage) throws {
        guard authenticated else { return }
        let payload = try CarLifeProto.parse(message.payload)
        guard let code = payload.number(1).flatMap(Int.init(exactly:)) else {
            diagnostic("input_key_rejected cause=missing_or_overflow_code"); return
        }
        guard let key = CarLifeKey.from(androidCode: code) else {
            diagnostic("input_key_unknown raw=\(code)"); return
        }
        diagnostic("input_key raw=\(code) code=\(key.rawValue)")
        host?.sessionDidKey(key)
    }

    // MARK: - Navigation data subscription

    /// CARLIFE_DATA_SUBSCRIBE (0x00018043): the head unit asks what this phone can provide.
    /// It must be answered with 0x00010044 or the head unit renders no cluster card.
    private func handleDataSubscribe(_ message: CarLifeMessage) {
        guard authenticated || accessorySession && version else { return }
        let modules = CarLifeDataSubscriptionParser.modules(message.payload)
        guard !modules.isEmpty else {
            diagnostic("navi_subscribe_empty modules=0 ignored=true")
            return
        }
        subscribedModules = modules
        diagnostic("navi_subscribe_requested modules=\(modules.map { String($0.rawValue) }.joined(separator: ","))")
        _ = send(1, 65604, CarLifeDataSubscriptionEncoder.done(supporting: modules))
        host?.sessionDidRequestDataSubscription(modules)
        if accessorySession { sendAccessoryCapabilities(includeSubscription: false) }
    }

    /// CARLIFE_DATA_SUBSCRIBE_START (0x00018045): only now may guidance be streamed.
    private func handleDataSubscribeStart(_ message: CarLifeMessage) {
        guard authenticated || accessorySession && version else { return }
        let modules = CarLifeDataSubscriptionParser.modules(message.payload)
        guard !modules.isEmpty else {
            diagnostic("navi_subscribe_start_empty modules=0 ignored=true")
            return
        }
        streamingModules = modules
        diagnostic("navi_subscribe_started modules=\(modules.map { String($0.rawValue) }.joined(separator: ","))")
        if !accessorySession || navigationSourceActive { announceNavigationIfNeeded() }
        host?.sessionDidChangeDataSubscription(started: true, modules: modules)
    }

    /// CARLIFE_DATA_SUBSCRIBE_STOP (0x00018046).
    private func handleDataSubscribeStop(_ message: CarLifeMessage) {
        // Without this guard an unauthenticated stop would announce the end of a subscription
        // that never started, and the UI would report a head unit that never asked.
        guard authenticated else { return }
        let modules = CarLifeDataSubscriptionParser.modules(message.payload)
        if modules.isEmpty { streamingModules = [] } else { streamingModules.removeAll { modules.contains($0) } }
        diagnostic("navi_subscribe_stopped modules=\(modules.map { String($0.rawValue) }.joined(separator: ",")) remaining=\(streamingModules.count)")
        if streamingModules.isEmpty, !accessorySession { announceNavigationStopped() }
        host?.sessionDidChangeDataSubscription(started: false, modules: modules)
    }

    /// MODULE_STATUS is the head unit's signal that the navigation module is running.
    private func announceNavigationIfNeeded() {
        guard !navigationAnnounced else { return }
        navigationAnnounced = send(1, 65574, CarLifeModuleStatusEncoder.navigation(status: CarLifeModuleStatus.start))
    }

    /// Repeats the official navigation-module start once per route, at the first turn card.
    /// The head unit may ignore the first announcement because it can arrive before
    /// CARLIFE_DATA_SUBSCRIBE_START; this gives the cluster one more chance to focus.
    func nudgeNavigationFocus() -> Bool {
        guard isActive, authenticated, navigationAnnounced, !navigationFocusNudged else { return false }
        guard send(1, 65574, CarLifeModuleStatusEncoder.navigation(status: CarLifeModuleStatus.start)) else {
            return false
        }
        navigationFocusNudged = true
        diagnostic("navi_focus_nudge sent=true id=65574 reason=first_turn")
        return true
    }

    /// v2.0.1：车机没订阅导航（NAVI_NEXT_TURN_INFO 被拒）时，重播一次导航模块开始，
    /// 让它重新订阅 turn-by-turn。只重播模块状态，不动路线、不动音频。
    func retryNavigationAnnounce() -> Bool {
        guard isActive, authenticated else { return false }
        navigationAnnounced = false
        navigationFocusNudged = false
        announceNavigationIfNeeded()
        diagnostic("navi_announce_retry sent=\(navigationAnnounced) reason=not_subscribed")
        return navigationAnnounced
    }

    private func announceNavigationStopped() {
        guard navigationAnnounced else { return }
        if navigationContentVisible, streamsTurnByTurn,
           let hide = try? CarLifeNextTurnInfo(
               action: .hide, turn: .dest, roadName: "",
               totalDistance: 0, remainDistance: 0, time: 0
           ) {
            guard sendNextTurn(hide) else { return }
            diagnostic("navi_hide_before_stop action=3 turn=\(hide.turn.code) id=65584")
        }
        if send(1, 65574, CarLifeModuleStatusEncoder.navigation(status: CarLifeModuleStatus.stop)) {
            navigationAnnounced = false
            navigationFocusNudged = false
            navigationContentVisible = false
        }
    }

    /// Announce actual navigation even before the HU enables its data subscription.
    /// This never bypasses HU STOP: sendNextTurn still requires SUBSCRIBE_START.
    func setNavigationActive(_ active: Bool) {
        navigationSourceActive = active
        guard isActive, authenticated || accessorySession && version else { return }
        if active { announceNavigationIfNeeded() } else { announceNavigationStopped() }
    }

    /// True when the head unit told us to stream turn-by-turn guidance.
    var streamsTurnByTurn: Bool { streamingModules.contains(.turnByTurn) }

    /// True when the head unit told us to stream assistant guidance (speed cameras).
    var streamsAssistantGuide: Bool { streamingModules.contains(.assistantGuide) }

    /// NAVI_NEXT_TURN_INFO (0x00010030). Refused unless the head unit started the stream,
    /// so a cluster never shows guidance the head unit did not ask for.
    func sendNextTurn(_ info: CarLifeNextTurnInfo) -> Bool {
        guard isActive, authenticated else { diagnostic("navi_refused reason=session_not_authenticated"); return false }
        if !streamsTurnByTurn, !reportedUnsubscribedNextTurn {
            // v2.0.3r2：实测 OPPO 车机版 CarLife 一次都不订阅 turn-by-turn（navi_subscribe=0），
            // 原来这里直接 return false，导航一个字都发不出去（日志 navi_send_failed 389 次）。
            // 改为照发：车机愿意收就显示，不愿意收也不比现在更差，至少通道上真的有包。
            reportedUnsubscribedNextTurn = true
            diagnostic("navi_send_unsubscribed 车机未订阅，仍按通道照发 streaming=\(streamingModules.count)")
        }
        let payload = info.encoded()
        let accepted = send(1, 65584, payload)
        if accepted { navigationContentVisible = info.action != .hide }
        diagnostic("navi_enqueued accepted=\(accepted) id=65584 action=\(info.action.rawValue) turn=\(info.turn.code) road=\(info.roadName) total=\(info.totalDistance)m remain=\(info.remainDistance)m bytes=\(payload.count) body_hex=\(payload.map { String(format: "%02x", $0) }.joined()) peer_acceptance=unconfirmed")
        return accepted
    }

    /// NAVI_ASSITANTGUIDE_INFO (0x00010047).
    func sendAssistantGuide(_ info: CarLifeAssistantGuideInfo) -> Bool {
        guard isActive, authenticated, streamsAssistantGuide else { return false }
        return send(1, 65607, info.encoded())
    }

    /// Build-142 beginAudioSequence: three foreground notices, media info on control
    /// channel 0, the 48 kHz / stereo / 16-bit declaration on audio channel 3, and a
    /// music MODULE_STATUS {1:1, 2:{moduleID:3, status:1}}.
    private func beginAudioSequence() {
        guard config.usbAudioEnabled, !audioSequenceStarted else { return }
        audioSequenceStarted = true
        let foreground = CarLifeMessage(channel: 1, id: 0x1B, payload: Data(),
            controlChannel: 3, controlSubtype: 0)
        let mediaInfo = CarLifeMessage(channel: 1, id: 0x35,
            payload: pendingMediaMetadata.encoded(), controlChannel: 0, controlSubtype: 0)
        let module = CarLifeMessage(channel: 1, id: 0x26,
            payload: CarLifeProtoWriter().number(1, 1)
                .data(2, CarLifeProtoWriter().number(1, 3).number(2, 1).build()).build(),
            controlChannel: 3, controlSubtype: 0)
        let initFrame = CarLifeMessage(channel: CarLifeAudioLane.music.rawValue,
            id: CarLifeAudioLane.music.initID,
            payload: CarLifeAudioLane.music.initialization)
        var queued = true
        for message in [foreground, mediaInfo, foreground, foreground, initFrame, module] {
            queued = write(message) && queued
        }
        diagnostic("usb_audio_sequence foreground=3 media_info=1 init=1 module_status=1 queued=\(queued)")
    }

    /// USB audio is opt-in and never changes the default Bluetooth session's announcements.
    /// Build-142 sends one mixed 48 kHz stereo lane; prompts and voice are mixed on the phone.
    /// v2.0.5r13（用户 2026-12-29 点名）：车机一回到它自己的桌面（不再显示 CarPlay 画面），
    /// 我们就收到 video_stopped，这里以前把 streaming 置 false，于是 sendPCM 的 `streaming`
    /// 条件全部落空 —— 音频包一个都发不出去，音乐当场静音，「停顿一秒都不行」也做不到。
    /// 画面停不等于音频停：CarLife 第 3 条音频道在会话期内一直可用。
    private var audioKeepsWhenVideoStopped = true
    private var carUIAudioPackets = 0

    @discardableResult
    func sendPCM(_ lane: CarLifeAudioLane, data: Data, timestamp: UInt32 = 0) -> Bool {
        // CarMix 改过：音频 lane 不再要求 USB 配件会话，无线 CarLife 的 7 条 TCP 通道里
        // 第 3 条就是音频道，同一套消息号照样能送，这样「随画面传输」在 Wi-Fi 下也能出声。
        guard config.usbAudioEnabled, authenticated,
              streaming || audioKeepsWhenVideoStopped,
              lane == .music, data.count == lane.packetBytes else { return false }
        if !audioStreamOpen {
            let reopening = !streaming
            guard write(CarLifeMessage(channel: lane.rawValue, id: lane.initID,
                payload: lane.initialization)) else { return false }
            audioStreamOpen = true
            if reopening {
                // 车机停画面时可能把第 3 条音频道一起收了，这里重开，保证音乐不断档。
                diagnostic("carui_audio_reopen 车机已停画面，重开第 3 条音频道让音乐继续")
            }
            diagnostic("usb_audio_started channel=3 rate=48000 channels=2 format=s16le chunk=4096")
        }
        let ok = write(CarLifeMessage(channel: lane.rawValue, id: lane.dataID,
                                     payload: data, timestamp: timestamp))
        if !streaming {
            // 车机停画面期间也留证：每 100 包（约 2.1 秒）打一行，日志里能直接看出音乐没断。
            carUIAudioPackets += 1
            if carUIAudioPackets % 100 == 1 {
                diagnostic("carui_audio_keep packets=\(carUIAudioPackets) sent=\(ok)")
            }
        }
        return ok
    }
    func stopPCM(_ lane: CarLifeAudioLane) {
        guard audioStreamOpen, lane == .music else { return }
        audioStreamOpen = false
        _ = write(CarLifeMessage(channel: lane.rawValue, id: lane.stopID, payload: Data()))
        diagnostic("usb_audio_stopped channel=3")
    }
    func sendMediaMetadata(_ value: CarLifeMediaMetadata) -> Bool {
        guard config.usbAudioEnabled else { return false }
        pendingMediaMetadata = value
        guard authenticated, audioSequenceStarted else { return false }
        return write(CarLifeMessage(channel: 1, id: 0x35,
            payload: value.encoded(), controlChannel: 0, controlSubtype: 0))
    }

    // MARK: - Send

    private func encoderInfo() -> Bool {
        // Over USB every channel is the same accessory stream, so `encoderChannel` is simply the
        // channel the receiver used for 98311 and the outer header echoes it back.
        send(encoderChannel, 65544, CarLifeProtoWriter()
            .number(1, Int64(width))
            .number(2, Int64(height))
            .number(3, Int64(fps))
            .build())
    }

    /// Sends one Annex B H.264 access unit on channel 2.
    func video(_ payload: Data) -> Bool {
        guard isActive, authenticated, streaming else { return false }
        guard !phoneRejected, !nativeUSBV2 || !phoneVerificationRequested || phoneVerified else { return false }
        if accessorySession, !accessoryVideo.allows(payload, now: clock()) { return false }
        guard send(2, 131073, payload) else {
            if accessorySession {
                let request = accessoryVideo.refused(now: clock())
                diagnostic("ea_video_backpressure failures=\(accessoryVideo.failures) pause_ms=500 waiting_for_idr=true session_preserved=true")
                if request { host?.sessionRequestsKeyframe() }
            }
            return false
        }
        if accessorySession { accessoryVideo.written(payload) }
        sent += 1
        // v2.2.5（用户 01:48 日志：点回 CarLife 出画面慢 2~3 秒）：原来只有 sent == 1 才推进
        // 到 streaming。车机回桌面时 98314 把 phase 打成 video_stopped，点回时 98313 打成
        // video_requested，但会话没重建、sent 已经是 195/86，永远等不到 1 —— phase 就一直卡在
        // video_requested（日志 01:48:38 / 01:49:29 两轮都停在这里，直到 2~3 秒后七通道重建
        // 才重新 sent==1）。恢复后的第一帧同样要推进。
        if sent == 1 || phase == "video_requested" || phase == "video_stopped" {
            stage("streaming")
            report(.streaming)
            // v2.2.5：点回场景落一条耗时，验收「98313 → streaming → 首帧」是否同秒。
            if let mark = reenterMarkAt {
                reenterMarkAt = nil
                let ms = (clock() - mark) / 1_000_000
                diagnostic("car_ui_reenter_first_frame ms=\(ms) 点回 CarLife 到首帧送达车机")
            }
        }
        return true
    }

    /// Keepalives, keyframe refresh and the unasked auth result all run from here.
    func tick() {
        guard version, isActive else { return }
        // A repeat of HU_VERSION no longer re-fires startup, so a refused presence pair or a
        // refused MD_INFO needs its own retry. sendNativeStartupIfNeeded is idempotent, so
        // this sends nothing once both have landed and never rebuilds a sent identity.
        if nativeUSBV2, !phoneRejected, !presenceSent || !deviceSent {
            sendNativeStartupIfNeeded()
        }
        if nativeUSBV2, !initialModulesSent, !phoneRejected, let sentAt = deviceSentAt,
           clock() - sentAt >= 500_000_000 {
            var modules = CarLifeProtoWriter().number(1, 7)
            for module in [1, 2, 3, 4, 6, 8, 9] {
                modules = modules.data(2, CarLifeProtoWriter().number(1, Int64(module))
                    .number(2, module == 2 && navigationAnnounced ? 1 : 0).build())
            }
            initialModulesSent = send(1, 65574, modules.build())
        }
        if accessorySession {
            tickAccessoryKeepalives()
            guard isActive else { return }
        } else if clock() - lastSent > 1_000_000_000 {
            let delivered = send(channels[2] != nil ? 2 : 1, 131074)
            if keepaliveWatchdog.record(sent: delivered) {
                diagnostic("link_lost reason=keepalive_refused failures=\(keepaliveWatchdog.failures)")
                close(cause: "keepalive_refused")
                return
            }
            if !delivered { diagnostic("keepalive_refused failures=\(keepaliveWatchdog.failures)") }
        }
        // A long drive without a new keyframe leaves a head unit with nothing to recover from
        // after one dropped frame, so an IDR is requested on a fixed interval while streaming.
        let refreshNs: Int64 = accessorySession ? 2_000_000_000 : Self.keyframeRefreshIntervalNs
        if streaming, accessorySession || sent > 0, clock() - lastKeyframeRequestAt >= refreshNs {
            lastKeyframeRequestAt = clock()
            host?.sessionRequestsKeyframe()
        }
        if let sentAt = deviceSentAt,
           !nativeUSBV2, !accessorySession, !phoneRejected,
           profile?.challenges == true,
           !authenticated, !authAnswered, !authAccepted,
           clock() - sentAt >= CarLifeSession.unsolicitedAuthAfterNs {
            authAccepted = true
            diagnostic("auth unsolicited_result=true reason=no_challenge_after_device_info")
            _ = send(1, 65611, CarLifeProtoWriter().number(1, 1).build())
        }
        if streaming, sent > 0 { report(.streaming) }
    }

    private func tickAccessoryKeepalives() {
        guard accessoryHandshakeComplete else { return }
        let now = clock()
        var attempted = false, delivered = true
        if now - lastAccessoryKeepaliveAt >= 1_000_000_000 {
            lastAccessoryKeepaliveAt = now
            attempted = true
            delivered = send(2, 131074)
        }
        if now - lastAccessoryProgressAt >= 1_000_000_000 {
            lastAccessoryProgressAt = now
            attempted = true
            // tickOnQueue @0x10026cd44 / 0x10026cda4: +200, protobuf field1,
            // packetType=2, scope=1, command=0x36. No static song title/USB PCM is added.
            accessoryHeartbeatCounter += 200
            let accepted = send(1, 0x10036,
                CarLifeProtoWriter().number(1, accessoryHeartbeatCounter).build())
            delivered = accepted && delivered
            if accessoryHeartbeatCounter == 200 || accessoryHeartbeatCounter % 2000 == 0 || !delivered {
                diagnostic("ea_keepalive counter=\(accessoryHeartbeatCounter) queued=\(delivered) peer_acceptance=unconfirmed")
            }
        }
        if attempted, keepaliveWatchdog.record(sent: delivered) {
            diagnostic("link_lost reason=keepalive_refused failures=\(keepaliveWatchdog.failures)")
            close(cause: "keepalive_refused")
        }
    }

    private func publishCapabilitiesIfNeeded() {
        guard frameWidth > 0 else { return }
        host?.sessionDidNegotiateVideo(
            width: width, height: height, fps: fps, frameWidth: frameWidth, frameHeight: frameHeight
        )
    }

    private func releaseTouches() {
        guard previousTouchCount > 0 || !activeContacts.isEmpty else { return }
        previousTouchCount = 0
        activeContacts = []
        host?.sessionDidTouch(CarLifeTouchEvent(contacts: []))
    }

    // v2.3.6（P0-1）：tx_refused 改成按通道独立计数，任意通道写成功只清自己的计数，
    // 互不清零。2.3.5 之前是全段一个 txRefusedCount，音频通道死了会被别的通道一次
    // 成功写就清零，于是"通道 3 死了"永远报不出来。
    private var txRefusedByChannel: [Int: Int] = [:]
    /// 疑似死掉的通道：置位后该通道不再灌数据（停灌 ≠ 重建，重建交给上层）。
    private var suspectLanes: Set<Int> = []
    /// 停灌后主动丢掉的包数 —— 这才是"真的没再灌"的证据。
    /// v2.3.6 说明：pcm_lane_sent 是全局计数且每 500 条才打一条，用它验停灌会假阳性。
    private var droppedByChannel: [Int: Int] = [:]
    /// 只读，供上层/SelfCheck 查某通道是否已被判疑似死。
    var suspectChannels: [Int] { Array(suspectLanes).sorted() }

    @discardableResult
    private func send(_ channel: Int, _ id: Int, _ payload: Data = Data()) -> Bool {
        write(CarLifeMessage(channel: channel, id: id, payload: payload))
    }

    /// Writes a fully described message. The EA encoder uses `controlChannel`,
    /// `controlSubtype` and `timestamp`; TCP framing ignores those fields.
    @discardableResult
    private func write(_ source: CarLifeMessage) -> Bool {
        guard isActive, let transport = channels[source.channel] else { return false }
        let message: CarLifeMessage
        do {
            message = try crypto.transform(
                source, encrypt: true
            )
        } catch {
            diagnostic("encrypt_failed id=\(source.id)")
            return false
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        let lane = source.channel
        // v2.4.1（回到 v2.3.5 build145 语义）：suspect 不再拦写。
        // v2.3.6 build146 在这里加过 `return false`：通道一旦被判疑似死就永久停灌，
        // 而复活那行（audio_lane_revived）只有 write 成功之后才执行 —— 自锁。
        // 结果是音乐一断就再也回不来，只能靠整条会话重建把声音换回来。
        // v2.3.5 及之前没有这段：写失败只丢当前这一包，下一包照常真写，车机一收就续上。
        // 现在只留观测计数，行为不动。
        if lane != 2, suspectLanes.contains(lane) {
            let dropped = (droppedByChannel[lane] ?? 0) + 1
            droppedByChannel[lane] = dropped
            if dropped == 1 || dropped % 100 == 0 {
                diagnostic("pcm_lane_retry channel=\(lane) id=\(source.id) count=\(dropped) 该通道曾在疑似名单，仍继续试写（不停灌）")
            }
        }
        guard transport.write(message) else {
            let n = (txRefusedByChannel[lane] ?? 0) + 1
            txRefusedByChannel[lane] = n
            if n == 1 {
                if lane == 2 {
                    // 心跳通道一写就失败 = 链路级死亡，不等 keepalive 攒够三次。
                    diagnostic("audio_lane_dead channel=2 reason=write_failed count=1 心跳通道写失败，链路已死")
                    // v2.3.9（P0-2）：判死即进恢复。这里已经握着 writeLock，不能就地进 Server
                    // 队列（那条路会再加锁），所以先抛到主队列，由 Server 关管道走统一收尾。
                    diagnostic("reconnect.source=lane_dead channel=2 心跳通道写失败，就地进入恢复（不等 8 秒 peer_closed）")
                    let deadHandler = onHeartbeatLaneDead
                    DispatchQueue.main.async { deadHandler?(2) }
                } else {
                    // v2.4.1：只标疑似（供 SelfCheck 查询），不停灌、不关会话，下一包继续真写。
                    suspectLanes.insert(lane)
                    diagnostic("audio_lane_suspect channel=\(lane) id=\(source.id) count=1 记疑似并继续试写（不设停灌，车机一收即自动恢复）")
                    let deadHandler = onHeartbeatLaneDead
                    DispatchQueue.main.async { deadHandler?(lane) }
                }
            }
            // v2.2.4：只记首次和每 20 条一条，日志能看趋势但不刷屏（原 200 太粗，20 才看得见当刻恶化）。
            if n == 1 || n % 20 == 0 {
                diagnostic("tx_refused channel=\(lane) id=\(source.id) count=\(n)")
            }
            return false
        }
        // 写成功只清本通道的计数，别的通道不受影响。
        txRefusedByChannel[lane] = 0
        if suspectLanes.remove(lane) != nil {
            diagnostic("audio_lane_revived channel=\(lane) 观察窗内写成功，恢复灌数据")
        }
        lastSent = clock()
        if !CarLifeSession.quietTxIds.contains(source.id) {
            diagnostic("tx channel=\(source.channel) id=\(source.id) bytes=\(message.payload.count) delivery=\(transport.isUsb ? "queued" : "written")")
        }
        return true
    }

    private func require(_ condition: Bool, _ code: String) throws {
        if !condition { throw CarLifeProtocolError.code(code) }
    }

    private func report(_ state: CarLifeState, reason: String? = nil) {
        status(CarLifeStatus(
            state: state, peer: peer, width: width, height: height,
            fps: fps, frames: sent, reason: reason
        ))
    }

    private func stage(_ next: String) {
        phase = next
        // v2.2.7：认证这道门真过了才置位，供 Server 判断能不能把这个 peer 落盘。
        if ["authenticated", "established", "video_negotiated", "video_requested", "streaming"].contains(next) {
            reachedAuthenticated = true
        }
        // v2.2.6（用户收口单）：每段握手的相对耗时。projection_start → 控制连接 → 首帧 →
        // 首个真实音频包 → 导航订阅，验收里的「分段耗时单条 ms」就靠这一列串起来。
        let ms = (clock() - createdAt) / 1_000_000
        diagnostic("phase_changed phase=\(next) since_session_ms=\(ms)")
    }

    /// v2.2.6：上次握手落下的视频参数，供 fast-attach 命中判定。
    private static let fastAttachKey = "carmix.fastAttach.video"

    private func diagnostic(_ event: String) {
        diagnosticSink("session peer=\(peer) phase=\(phase) \(event)")
    }
}
