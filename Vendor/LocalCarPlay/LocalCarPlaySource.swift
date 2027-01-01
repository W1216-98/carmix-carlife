// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import UIKit
import SwiftUI
import AVFoundation
#if os(iOS)
import AVFAudio
#endif

/// Desktop-first acceptance: a real, decrypted CarPlay stream, not a rendered imitation.
@MainActor
final class LocalCarPlaySource: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isReady = false
    @Published private(set) var status = "先在桌边测试本机 CarPlay，不需要连接汽车。"
    @Published private(set) var frames = 0
    @Published private(set) var failure: String?
    let surface = H264Surface()
    let bridge = CarPlayVideoBridge()
    let audioBridge = CarLifeUSBAudioBridge()
    var audioRoute: CarLifeAudioRoute = .bluetooth
    /// 是否向 CarPlay 接收音频。关掉就完全不收，声音留在 iPhone 系统层面。
    var receiveAudio: Bool = true
    /// 互联通道是否真的能用：只有有线 CarLife 配件会话那条链路能把 PCM 送进车机。
    var interconnectReady: Bool = false
    private var lastTouchLogAt: Double = 0
    /// 手机自己开热点给自己车机用：走「不报 Wi-Fi 加入」的启动方式。
    var hotspotMode: Bool = false
    /// CarPlay 车辆列表里显示的名字。
    var vehicleName: String = "CarMix"
    /// CarPlay 首页左上角的车辆按钮是否显示（关掉就完全不下发 oemIcon）。
    var vehicleButtonVisible = true
    /// 驾驶位：false 左舵，true 右舵。
    var rightHandDrive = false
    /// CarPlay 界面缩放：屏幕物理宽度毫米数。0 = 用默认 200 mm。
    var iconPhysicalMM = 0
    /// 用户选的 CarPlay 渲染尺寸与帧率上限。0 = 用默认 1280x720 / 30fps。
    /// 以前这里永远是 1280x720，「显示」里的分辨率只作用于编码缩放——
    /// 于是选 1920x1080 等于把小图放大，既糊又费带宽。现在直接把用户的选择告诉 iOS。
    var preferredWidth = 0
    var preferredHeight = 0
    var preferredFPS = 0
    /// 本会话实际让 iOS 用的渲染尺寸，触摸坐标换算必须跟它一致。
    private(set) var screenWidth = 1280
    private(set) var screenHeight = 720


    /// CarPlay 车辆按钮只接受正方形、边长不超过 192px 的 PNG，所以这里把 App 图标缩一份。
    static func defaultVehicleIconPNG() -> Data? {
        guard let image = UIImage(named: "CarButton") else { return nil }
        let side: CGFloat = 120
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let square = renderer.image { _ in image.draw(in: CGRect(x: 0, y: 0, width: side, height: side)) }
        return square.pngData()
    }

    static var vehicleIconURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("vehicle-icon.png")
    }
    var onNowPlaying: ((IAP2NowPlayingState) -> Void)?
    /// v2.2.6（用户收口单）：102 首个真实音频包到达。自动续播的触发点，不是「流已就绪」。
    var onFirstMediaFrame: (() -> Void)?
    /// CarPlay 首页那个车辆按钮被点了：车机要回自己的界面。
    var onRequestCarUI: (() -> Void)?
    var onDuckAudio: ((Float, Int) -> Void)?
    /// v2.2.9（P0-3 新 b）：播放键请求统一交给 ProbeModel 的状态机，不再各处语义盲发。
    var onAutoPlayRequest: ((String) -> Void)?
    private let receiver = LocalNativeReceiver()
    private let probe = SameDeviceProbe()
    private let keepAlive = BackgroundKeepAlive()
    /// v2.0.6r3：后台投屏音轨的「想要/不要」意图 + 重试计数（CarMode 的进后台即起、失败重试）。
    private var backgroundTrackWanted = false
    private var backgroundTrackRetry = 0
    @Published private(set) var backgroundIsRunning = false
    @Published private(set) var previewIsPaused = false
    private var run = UUID()
    private var address = ""
    private var totalFrames = 0
    private var readinessPolling = false
    /// Bounded restart budget. A successful picture clears it.
    private var recovery = CarLifeSourceRecoveryPolicy()
    private var restartScheduled = false
    /// True from the moment a recoverable stop is scheduled until the restart completes.
    /// `ProbeModel` reads this so a source restart never closes the head unit's channels.
    private(set) var isRecovering = false
    private var lastStart: (ssid: String, password: String, channel: UInt8, background: Bool)?
    private let previewGate = PreviewFrameGate()
    private var streamReadiness = CarPlaySourceFrameReadiness()
    var onLog: ((String) -> Void)?
    var onReadyChanged: ((Bool) -> Void)?
    var onStopped: (() -> Void)?
    /// A recoverable stop: the car link must keep running while the source restarts.
    var onRestarting: ((String) -> Void)?
    /// The iPhone's current route guidance, joined from 0x5201/0x5202/0x5204.
    @Published private(set) var routeState = IAP2RouteState()
    /// Called whenever the route changes so the CarLife side can forward guidance.
    var onRouteChanged: ((IAP2RouteState) -> Void)?

    init() {
        keepAlive.onLog = { [weak self] line in
            DispatchQueue.main.async { [weak self] in self?.onLog?(line) }
        }
        audioBridge.onLog = { [weak self] line in DispatchQueue.main.async { self?.onLog?(line) } }
        // v2.2.6：102 首个真实音频包 → 交给 ProbeModel 做「连上就自动续播」的触发点。
        audioBridge.onFirstMediaAudio = { [weak self] in
            DispatchQueue.main.async { self?.onFirstMediaFrame?() }
        }
        probe.onNowPlaying = { [weak self] state in self?.onNowPlaying?(state) }
        probe.onRequestCarUI = { [weak self] in
            DispatchQueue.main.async { self?.onRequestCarUI?() }
        }
        receiver.onRequestCarUI = { [weak self] in
            DispatchQueue.main.async { self?.onRequestCarUI?() }
        }
        // 录音结束：先让 iPhone 把音乐重新播起来（补播放键），我们继续送 102。
        audioBridge.onVoiceEnded = { [weak self] in
            guard let self else { return }
            self.audioBridge.resumeMusicNow(reason: "录音结束")
            // v2.2.9（P0-3 新 b）：录音结束不再直发播放键，统一交给状态机按 status / real 门控。
            self.onAutoPlayRequest?("voice_end")
            // v2.3.10（P0-1 兜底档）：2 秒后仍无 102 真实音频再补一次。
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.audioBridge.voiceEndFallbackIfStillSilent()
            }
        }
        audioBridge.onFallbackPlayRequest = { [weak self] in
            self?.onAutoPlayRequest?("voice_end_fallback")
        }
        // 麦克风静音判定「这句录完了」：结束让位 + 给 iPhone 补播放键，两条路都兜住。
        receiver.onVoiceFinished = { [weak self] in
            guard let self else { return }
            self.audioBridge.resumeMusicNow(reason: "麦克风静音判定录完")
            self.onAutoPlayRequest?("voice_end_silence")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.audioBridge.voiceEndFallbackIfStillSilent()
            }
        }
        receiver.onDuckAudio = { [weak self] gain, ms in
            self?.audioBridge.applyDuck(gain: gain, milliseconds: ms)
            DispatchQueue.main.async { self?.onDuckAudio?(gain, ms) }
        }
        surface.onFrameEnqueued = { [weak self] in self?.checkDisplayReady() }
        surface.onLog = { [weak self] in self?.onLog?($0) }
        surface.onTouches = { [weak self] points in
            guard let self else { return }
            self.receiver.touches(source: "phone", points)
            if !points.isEmpty { self.onLog?("phone_touch n=\(points.count) at=\(String(format: "%.3f/%.3f", points[0].x, points[0].y))") }
        }
        surface.onKeyframeNeeded = { [weak self] _ in self?.receiver.requestKeyFrame() }
        bridge.onKeyframeNeeded = { [weak receiver] in receiver?.requestKeyFrame() }
    }
    func start(ssid: String, password: String, channel: UInt8, backgroundEnabled: Bool = true) {
        guard !isActive else { return }
        lastStart = (ssid, password, channel, backgroundEnabled)
        // v2.0.5r8：上次学到的车机屏幕尺寸（可能是竖屏 914×1920）先拿来声明，
        // 不用每次开机都先按 1280×720 起一遍再重启 —— 竖屏车机不会白黑一次。
        if preferredWidth == 0 || preferredHeight == 0 {
            let d = UserDefaults.standard
            let w = d.integer(forKey: "carmix.hu.screen.w"), h = d.integer(forKey: "carmix.hu.screen.h")
            // v2.0.5r22（用户 2026-12-30 01:11）：「这次竖屏、下次横屏，你还用上次的竖屏画面？」
            // 所以学到的尺寸只在本进程内有效，不再跨启动复用：App 一启动就清，
            // 每次连上按本次对端上报的尺寸重渲染。会多一次 0.4 秒重启，但绝不会拿错方向。
            if preferredWidth > 0, preferredHeight > 0 {
                onLog?("carplay_use_learned_size target=\(preferredWidth)x\(preferredHeight)（仅本次运行内复用）")
            } else {
                UserDefaults.standard.set(0, forKey: "carmix.hu.screen.w")
                UserDefaults.standard.set(0, forKey: "carmix.hu.screen.h")
                UserDefaults.standard.set(0, forKey: "carmix.autoRender.width")
                UserDefaults.standard.set(0, forKey: "carmix.autoRender.height")
                onLog?("carplay_learned_size_cleared 本次启动重新按车机上报尺寸协商")
            }
        }
        // A user start begins a new budget; only an automatic restart keeps counting.
        recovery.reset()
        startNow(ssid: ssid, password: password, channel: channel, backgroundEnabled: backgroundEnabled)
    }
    /// An automatic restart calls this directly. `teardownRun()` deliberately leaves the restart
    /// budget alone: routing a restart through `stop()` would clear it, so the storm cap that
    /// the 0.6.0 log needed would never apply.
    private func startNow(ssid: String, password: String, channel: UInt8, backgroundEnabled: Bool) {
        do {
            guard let address = ReceiverConfiguration.wifiIPv4Address() else { throw SourceStartError.wifiUnavailable }
            var config = ReceiverConfiguration(address: address, ssid: ssid, password: password, deviceID: ReceiverConfiguration.persistentDeviceID())
            config.wifiChannel = channel
            if preferredWidth > 0, preferredHeight > 0,
               (320...3840).contains(preferredWidth), (320...2400).contains(preferredHeight) {
                config.width = preferredWidth
                config.height = preferredHeight
            }
            if preferredFPS > 0 { config.maxFPS = max(30, min(60, preferredFPS)) }
            screenWidth = config.width
            screenHeight = config.height
            // CarMix 改过：只有「随画面传输」才向 CarPlay 要音轨（转给车机）。
            // 「由 iPhone 输出」不能要音轨：一要音轨，iOS 就把音乐全塞进 CarPlay 音频流，
            // 我们拿到的是静音帧，手机扬声器和车机蓝牙同时都没声。不要音轨时 iOS 走系统默认
            // 路由（车机蓝牙或有线音频），音乐才真能从车机响出来。
            config.audioEnabled = audioRoute.requestsCarPlayAudio
            config.hotspotMode = hotspotMode
            if !vehicleName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                config.name = vehicleName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // 用户从照片选的车辆图标：CarPlay 车辆列表里就用它。
            // CarPlay 首页左上角那个空格就是车辆按钮位：没图标时它是个灰色空框。
            // 有用户自选图标就用它，没有就用 App 自己的图标，点了由下面 requestCarUI 回退到车机界面。
            config.rightHandDrive = rightHandDrive
            if iconPhysicalMM > 0 { config.widthPhysicalMM = iconPhysicalMM }
            if vehicleButtonVisible {
                if let icon = try? Data(contentsOf: Self.vehicleIconURL), !icon.isEmpty {
                    config.oemIconPNG = icon
                    config.oemIconLabel = config.name
                } else if let icon = Self.defaultVehicleIconPNG() {
                    config.oemIconPNG = icon
                    config.oemIconLabel = config.name
                }
            } else {
                config.oemIconPNG = nil
            }
            onLog?("oem_icon visible=\(vehicleButtonVisible) bytes=\(config.oemIconPNG?.count ?? 0) label=\(config.oemIconLabel) rhd=\(config.rightHandDrive)")
            // 通道决定音频往哪儿走：只有互联通道才把解码后的 PCM 交给 CarLife 的音频通道，
            // 蓝牙/外放都必须留在本机 AVAudioEngine 里播，否则声音会被 USB 桥吃掉。
            var route = audioRoute
            if route.usesCarLifeAudio, !interconnectReady {
                onLog?("interconnect_unavailable 互联音频通道还没就绪，本次先由 iPhone 输出")
                route = .bluetooth
            }
            let usesUSB = route.usesCarLifeAudio
            CarPlayAudio.outputPreference = .followSystem
            // v2.0.5r12：设置 →「车机显示歌曲信息」真的控制这条通道（0x5001 歌曲信息）。
            probe.nowPlayingEnabled = config.audioEnabled
                && (UserDefaults.standard.object(forKey: "carmix.showSongInfo") as? Bool ?? true)
            do { try config.validate() }
            catch { throw SourceStartError.wifiUnavailable }
            // Automatic recovery already has these credentials in memory. Do not write a
            // WhenUnlocked keychain item while the phone is locked and fail an otherwise
            // recoverable CarPlay session with errSecInteractionNotAllowed.
            if recovery.attempts == 0 { try WiFiCredentials.save(password, for: ssid) }
            let identity: AccessoryIdentity
            do { identity = try AccessoryIdentityStore.loadFromBundle() }
            catch { throw SourceStartError.identityMissing(error.localizedDescription) }
            // Constructor proves the bundled P-256 key matches the certificate before opening sockets.
            teardownRun(preserveBackground: backgroundEnabled)
            let epoch = UUID(); run = epoch
            if config.audioEnabled, usesUSB {
                audioBridge.begin(epoch)
                receiver.onUSBAudio = { [weak audioBridge] descriptor, buffer, stamp in
                    audioBridge?.append(descriptor, buffer, timestampMicros: stamp, epoch: epoch)
                }
                receiver.onUSBAudioEnd = { [weak audioBridge] id in audioBridge?.end(id, epoch: epoch) }
            } else {
                audioBridge.stop(); receiver.onUSBAudio = nil; receiver.onUSBAudioEnd = nil
            }
            self.address = address
            // v2.0.5r8（用户 2026-12-29 要求）：后台投屏音轨不在「CarPlay 画面开始」时起，
            // 只有「返回车机桌面」或 App 真正切后台才起，免得它在正常投屏时一直占着音频 I/O，
            // 把微信第二条语音的麦克风引擎顶掉（日志 02:37:17 起引擎一直 2003329396）。
            backgroundIsRunning = false
            isActive = true; isReady = false; frames = 0; failure = nil
            status = "正在建立本机 CarPlay；系统弹出“连接 CarPlay 车载”时请点连接。"
            previewGate.reset()
            let gate = previewGate, bridge = bridge
            receiver.onLog = { [weak self] line in guard let self, self.run == epoch else { return }; self.onLog?(line) }
            receiver.onStopReason = { [weak self] reason in
                guard let self, self.run == epoch, self.isActive else { return }
                self.stopped(reason)
            }
            receiver.onListening = { [weak self] port in
                guard let self, self.run == epoch, self.isActive else { return }
                var listening = config; listening.port = port
                self.onLog?("carplay_accessory_probe_start port=\(port)")
                self.probe.start(configuration: listening, identity: identity)
            }
            receiver.onControlConnected = { [weak self] in
                guard let self, self.run == epoch else { return }; self.probe.didConnectControl()
            }
            receiver.onVideo = { [weak self] data, codec in
                guard let units = try? AnnexB.units(in: data) else { return }
                bridge.append(data, codec: codec, parsedUnits: units)
                let ticket = gate.admit(keyframe: units.contains { codec.isRandomAccess($0) })
                DispatchQueue.main.async { [weak self] in
                    defer { if let ticket { gate.finish(ticket) } }
                    guard let self, self.run == epoch, self.isActive else { return }
                    if !self.isReady { self.observeBackgroundFrame(data, codec: codec) }
                    guard ticket != nil else { return }
                    do {
                        try self.surface.enqueue(accessUnit: data, codec: codec, parsedUnits: units)
                        self.totalFrames += 1
                        if self.totalFrames == 1 || self.totalFrames % 30 == 0 { self.frames = self.totalFrames }
                    } catch {
                        self.onLog?("carplay_preview_error \(error.localizedDescription)")
                        self.receiver.requestKeyFrame()
                    }
                }
            }
            probe.onLog = { [weak self] line in guard let self, self.run == epoch else { return }; self.onLog?(line) }
            probe.onRouteChanged = { [weak self] state in
                guard let self, self.run == epoch else { return }
                self.routeState = state
                self.onRouteChanged?(state)
            }
            probe.onStage = { [weak self] stage in
                guard let self, self.run == epoch, !self.isReady else { return }; self.status = stage
            }
            probe.onFinished = { [weak self] message in
                guard let self, self.run == epoch else { return }
                if message.contains("未收到 CarPlay 控制连接") {
                    // v2.3.5（P1-4）：不再一句「认证已完成但连接没来」糊过去，按分段报真实卡点。
                    // 提示文案也由这段决定，别再把用户往「Wi-Fi 名称和密码」上引。
                    let detail = self.probe.timeoutDetail()
                    self.onLog?("carplay_accessory_timeout_detail detail=\(detail)")
                    self.stopped(.accessoryTimeout(detail))
                } else if message.contains("拒绝了配件") {
                    self.stopped(.accessoryRejected(message))
                } else { self.stopped(.accessoryFailed(message)) }
            }
            receiver.start(configuration: config, identity: identity)
            let audioMode = usesUSB ? "interconnect" : "iphone_output"
            onLog?("carplay_source_start size=\(config.width)x\(config.height) fps=\(config.maxFPS) channel=\(channel) audio=\(audioMode) wifi_interface=\(ReceiverConfiguration.wifiInterfaceName())")
            if !config.audioEnabled { onLog?("audio_switch_off 接收 CarPlay 音频是关的，本次不会向 iPhone 请求任何音轨") }
            #if os(iOS)
            // CarMix 加的诊断：iPhone 若还连着车机蓝牙，音乐就被蓝牙接管，CarPlay 音频流只剩静音帧。
            let outs = AVAudioSession.sharedInstance().currentRoute.outputs
            var names: [String] = []
            var bluetoothBusy = false
            for o in outs {
                names.append(o.portType.rawValue + ":" + o.portName)
                if o.portType == .bluetoothA2DP || o.portType == .bluetoothHFP || o.portType == .bluetoothLE { bluetoothBusy = true }
            }
            onLog?("audio_route outputs=[" + names.joined(separator: ", ") + "]")
            if bluetoothBusy {
                onLog?("audio_route_bluetooth 提醒：iPhone 还连着蓝牙音频，声音会被蓝牙抢走，CarPlay 这边只会收到静音帧。请到“设置-蓝牙”断开该车机，再重新点开始。")
            }
            #endif
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.run == epoch, self.isActive, !self.isReady else { return }
                self.stopped(.noVideoTimeout)
            }
        } catch let error as SourceStartError {
            if case .wifiUnavailable = error, recovery.attempts > 0 {
                stopped(.wifiAddressChanged)
            } else { fail(CarLifeSourceRecoveryPolicy.describe(error.reason)) }
        } catch { fail(error.localizedDescription) }
    }
    private enum SourceStartError: Error {
        case wifiUnavailable
        case identityMissing(String)
        var reason: CarLifeSourceStopReason {
            switch self {
            case .wifiUnavailable: return .wifiUnavailable
            case .identityMissing(let detail): return .identityMissing(detail)
            }
        }
    }
    /// A recoverable stop restarts the source and leaves the CarLife link untouched.
    private func stopped(_ reason: CarLifeSourceStopReason) {
        let message = CarLifeSourceRecoveryPolicy.describe(reason)
        onLog?("carplay_source_stopped reason=\(message)")
        let action = recovery.decide(reason)
        if case .accessoryTimeout = reason {
            // v2.3.5（P1-4）：配件会话超时的退避单独一套（0.8→5 秒），不用 12/20 秒的长等。
            onLog?("carplay_source_backoff reason=accessory_timeout action=\(action)")
        }
        switch action {
        case .giveUp(let detail):
            fail(detail)
        case .restart(let attempt, let delay):
            isReady = false
            isRecovering = true
            status = "\(message)。\(Int(delay)) 秒后自动重启本机 CarPlay（第 \(attempt)/\(CarLifeSourceRecoveryPolicy.maxAttempts) 次），车机连接保持。"
            onRestarting?(message)
            scheduleRestart(after: delay)
        }
        // A restart is silent on purpose: `onReadyChanged(false)` would make `ProbeModel`
        // close the head unit's seven channels while the source is only rebuilding.
        if CarLifeSourceStopNotification.forAction(action) == .silent {
            onLog?("carplay_source_link_kept notification=silent")
        }
    }
    /// 自动档换了目标画布（车机上报新尺寸）时按新尺寸重渲染。
    /// 走 scheduleRestart：只重建本机 CarPlay 这一侧，车机那条 CarLife 通道不断。
    func applyRenderSize(width: Int, height: Int) {
        // v2.0.5r11：车机画布可以是竖屏 1080×2264，高度上限从 2160 放宽到 2400，
        // 否则这条 guard 直接 return，CarPlay 还按旧的 1920×914 渲染 —— 竖屏就被拉偏。
        // v2.0.5r20：竖屏也接受。iPhone 小画面按车机同尺寸渲染，两边才都是铺满的。
        guard width >= 240, width <= 3840, height >= 240, height <= 2400,
              width % 2 == 0, height % 2 == 0 else { return }
        guard width != preferredWidth || height != preferredHeight else { return }
        onLog?("carplay_render_size target=\(width)x\(height) previous=\(preferredWidth)x\(preferredHeight)")
        preferredWidth = width
        preferredHeight = height
        guard isActive else { return }
        scheduleRestart(after: 0.4)
    }

    private func scheduleRestart(after delay: Double) {
        guard !restartScheduled, let last = lastStart else { return }
        restartScheduled = true
        // A phone-side stop must never close the head unit's CarLife channels, so
        // onReadyChanged/onStopped are deliberately not called here.
        teardownRun(preserveBackground: last.background)
        let epoch = run
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.run == epoch else { return }
            self.restartScheduled = false
            self.isRecovering = false
            guard !self.isActive else { return }
            self.onLog?("carplay_source_restart ssid_set=\(!last.ssid.isEmpty)")
            self.startNow(ssid: last.ssid, password: last.password, channel: last.channel,
                          backgroundEnabled: last.background)
        }
    }
    private func checkDisplayReady() {
        guard isActive, !isReady, !readinessPolling else { return }
        readinessPolling = true
        pollDisplayReady(epoch: run, attempts: 30)
    }
    private func pollDisplayReady(epoch: UUID, attempts: Int) {
        guard run == epoch, isActive, !isReady else { return }
        if surface.isReadyForPictureInPicture {
            readinessPolling = false; isReady = true; failure = nil; recovery.reset()
            status = "本机 CarPlay 显示层已就绪。请确认下方桌面和触控，再连接车机。"
            onLog?("carplay_first_real_video display_ready=1 codec=h264 frames=\(totalFrames)")
            onReadyChanged?(true)
            return
        }
        guard attempts > 0 else { readinessPolling = false; receiver.requestKeyFrame(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.pollDisplayReady(epoch: epoch, attempts: attempts - 1) }
    }
    private func observeBackgroundFrame(_ data: Data, codec: VideoCodec) {
        do {
            guard let avcC = try streamReadiness.configurationForRandomAccess(data, codec: codec),
                  UIApplication.shared.applicationState != .active,
                  (try? CarLifeNal.parameterSets(fromAvcC: avcC)) != nil else { return }
            readinessPolling = false; isReady = true; isRecovering = false; failure = nil; recovery.reset()
            status = "已收到真实关键帧，后台车机转发已就绪；手机预览保持暂停。"
            onLog?("carplay_first_real_video forwarding_ready=1 display_ready=0 source=validated_h264_idr background=true")
            onReadyChanged?(true)
        } catch { /* malformed source data cannot mark the car bridge ready */ }
    }
    private func fail(_ message: String) {
        restartScheduled = false; isRecovering = false
        teardownRun(); failure = message; status = message; onLog?("carplay_source_failed \(message)")
        onReadyChanged?(false); onStopped?()
    }
    func stop(notify: Bool = true) {
        restartScheduled = false; isRecovering = false; recovery.reset()
        teardownRun()
        if notify { onReadyChanged?(false); onStopped?(); onLog?("carplay_source_stopped") }
    }
    /// Closes every socket and resets the per-run state without touching the restart budget or
    /// notifying the CarLife side, so an automatic restart cannot tear the car link down.
    private func teardownRun(preserveBackground: Bool = false) {
        if !preserveBackground { backgroundTrackWanted = false; backgroundTrackRetry = 0; keepAlive.stop(); backgroundIsRunning = false }
        run = UUID(); previewGate.reset(); probe.stop(); receiver.stop(); bridge.resetSource()
        audioBridge.stop()
        streamReadiness = CarPlaySourceFrameReadiness()
        surface.releaseAllTouches(); surface.reset()
        isActive = false; isReady = false; frames = 0; totalFrames = 0; readinessPolling = false; failure = nil
        previewIsPaused = false
        status = "本机 CarPlay 已停止。"; address = ""
    }
    func resume() {
        // A restart scheduled while the process was suspended never fires, so returning to the
        // foreground performs it immediately instead of leaving the car link without a source.
        if !isActive {
            guard restartScheduled, let last = lastStart else { return }
            onLog?("carplay_source_resume_restart")
            restartScheduled = false; isRecovering = false
            startNow(ssid: last.ssid, password: last.password, channel: last.channel,
                     backgroundEnabled: last.background)
            return
        }
        // A roam or a hotspot re-assignment changes the address without ending the session,
        // so the listener is revived instead of failing the whole run.
        if ReceiverConfiguration.wifiIPv4Address() != address {
            onLog?("carplay_source_roamed previous=\(address) current=\(ReceiverConfiguration.wifiIPv4Address() ?? "none")")
        }
        receiver.reviveIfNeeded()
        let skippedFrames = previewGate.setEnabled(true)
        previewIsPaused = false
        surface.resumeAfterBackground(skippedFrames: skippedFrames)
        if skippedFrames { receiver.requestKeyFrame() }
        onLog?("local_preview_resume skipped_frames=\(skippedFrames)")
    }
    func suspendLocalPreview() {
        guard isActive else { return }
        guard !previewIsPaused else { return }
        previewIsPaused = true
        previewGate.setEnabled(false)
        surface.suspendForExternalOutput()
        onLog?("local_preview_suspended background_keepalive=\(backgroundIsRunning)")
    }
    /// The picture is being forwarded to the head unit, so the phone-side preview may be
    /// suspended without touching the bridge. The old build always suspended here, and the
    /// following iOS suspension is what produced the defunct listener.
    func suspendPreviewOnly() {
        guard isActive else { return }
        guard !previewIsPaused else { return }
        previewIsPaused = true
        previewGate.setEnabled(false)
        surface.suspendForExternalOutput()
        onLog?("local_preview_suspended background_keepalive=\(backgroundIsRunning) bridge=kept")
    }
    func press(_ control: CarPlayControl) { receiver.press(control) }

    // MARK: - 画中画（用户 2026-12-28 要求）
    private var pipHost: PictureInPictureHost?

    var pictureInPictureActive: Bool { pipHost?.isActive ?? false }

    /// 切后台/点桌面图标时先试着进画中画：进了就是系统替我们保着这一路视频，
    /// 会话、CarLife 推送、音乐导航都留在后台继续跑，回到前台不用重建。
    /// 返回 false 说明这台设备不支持（或层还没帧），调用方才退回去暂停预览。
    @discardableResult
    func startPictureInPicture() -> Bool {
        guard isActive else { return false }
        if pipHost == nil {
            let host = PictureInPictureHost(layer: surface.pictureInPictureLayer)
            host.onLog = { [weak self] line in self?.onLog?(line) }
            // v2.2.8（最终清单 P0-6b）：画中画连续起不来就别赖在后台。
            // 实测 04:09:49 pip_failed → 04:09:53 last_exit=abnormal，进程被系统回收，
            // 之后又走 auto_resume 再重连，白丢两次会话。这里主动收掉后台音轨，把生命周期交回去。
            host.onGaveUp = { [weak self] failures in
                guard let self else { return }
                self.onLog?("pip_gave_up handling failures=\(failures)：停后台音轨，不再在后台硬撑")
                self.backgroundTrackWanted = false
                self.backgroundTrackRetry = 0
                self.keepAlive.stop()
                self.backgroundIsRunning = false
            }
            pipHost = host
        }
        let ok = pipHost?.start() ?? false
        onLog?("pip_request ok=\(ok ? 1 : 0) frames=\(frames)")
        return ok
    }

    func stopPictureInPicture() {
        pipHost?.stop()
    }

    /// 车机侧外观：true 夜间、false 白天。不传就是让 iPhone 自己跟随系统。
    func applyNightMode(_ night: Bool) {
        receiver.forApplyNightMode(night)
    }
    func showPreview() {
        guard isActive else { return }
        let skipped = previewGate.setEnabled(true); previewIsPaused = false
        surface.resumeAfterBackground(skippedFrames: skipped)
        if skipped { receiver.requestKeyFrame() }
    }
    /// 返回车机桌面时把「后台投屏音轨」拉起来：车机那边已经回桌面了，我们靠这条静音音轨把
    /// CarPlay 会话和 CarLife 推送续住，点回来立刻有画面。
    @discardableResult
    func startCarUITrack() -> Bool {
        backgroundTrackWanted = true; backgroundTrackRetry = 0
        let ok = keepAlive.start()
        backgroundIsRunning = ok
        onLog?(ok ? "后台投屏音轨已启动（返回车机桌面）" : "后台投屏音轨未启动：Session activation failed（返回车机桌面）")
        return ok
    }

    /// v2.0.6r3：对齐 CarMode 的「进后台就起、失败重试」。
    ///
    /// 参考日志（2026-12-28 17:15~17:16 那份）里它一进后台就试：
    ///   `进入后台，无线 CarLife输出，后台投屏音轨未启动`
    ///   `后台投屏音轨未启动：Session activation failed`（失败会一直试）
    ///   `后台投屏音轨已启动`（17:16:12 出画后拿到会话）
    /// 我们原来只在「点车辆图标回车机桌面」才起，所以只要用户不点车辆图标、直接锁屏或切后台，
    /// 就没有这条续命音轨，iOS 十秒后把 App 挂起，回来就是黑屏重连。
    ///
    /// 麦克风不再被抢：CarPlayAudio 起采时会 `BackgroundKeepAlive.standDownAllForCapture()` 让出，
    /// 采完 `restoreAllAfterCapture()` 接回，这条路 v2.0.5 已经验证过。
    func ensureBackgroundTrack(reason: String) {
        guard isActive else { return }
        backgroundTrackWanted = true
        let ok = keepAlive.start()
        backgroundIsRunning = ok
        if ok {
            backgroundTrackRetry = 0
            onLog?("后台投屏音轨已启动（\(reason)）")
        } else {
            onLog?("后台投屏音轨未启动：Session activation failed（\(reason)）")
            scheduleBackgroundTrackRetry(reason: reason)
        }
    }
    private func scheduleBackgroundTrackRetry(reason: String) {
        guard backgroundTrackWanted, backgroundTrackRetry < 5 else { return }
        backgroundTrackRetry += 1
        let attempt = backgroundTrackRetry
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(attempt) * 1.5) { [weak self] in
            guard let self, self.backgroundTrackWanted, self.isActive else { return }
            let ok = self.keepAlive.start()
            self.backgroundIsRunning = ok
            if ok {
                self.onLog?("后台投屏音轨已启动（\(reason)，第 \(attempt) 次重试）")
                self.backgroundTrackRetry = 0
            } else {
                self.onLog?("后台投屏音轨仍未启动：Session activation failed（\(reason)，第 \(attempt) 次）")
                self.scheduleBackgroundTrackRetry(reason: reason)
            }
        }
    }
    /// 回前台且车机不在桌面时，把这条静音音轨收掉，画面里不留第二套音频对象。
    func releaseBackgroundTrackOnForeground(carUIHold: Bool) {
        guard !carUIHold else { return }
        backgroundTrackWanted = false; backgroundTrackRetry = 0
        guard backgroundIsRunning else { return }
        keepAlive.stop(); backgroundIsRunning = false
        onLog?("后台投屏音轨已停止（回到前台，车机不在桌面）")
    }

    func setBackgroundEnabled(_ enabled: Bool) {
        if var last = lastStart { last.background = enabled; lastStart = last }
        // v2.0.6r3：这条音轨的「起」改由 ensureBackgroundTrack（进后台即起、失败重试）负责，
        // 这里只处理关；录音前让出仍走 BackgroundKeepAlive.standDownAllForCapture()。
        guard isActive || isRecovering else { return }
        if !enabled { backgroundTrackWanted = false; keepAlive.stop(); backgroundIsRunning = false }
    }
    func stopCarUITrack() {
        backgroundTrackWanted = false; backgroundTrackRetry = 0
        guard backgroundIsRunning else { return }
        keepAlive.stop(); backgroundIsRunning = false
        onLog?("后台投屏音轨已停止（车机已回到 CarPlay 画面）")
    }

    func carTouches(_ contacts: [CarLifeTouchContact], width: Int, height: Int) {
        let geometry = CarLifeProjectionGeometry(sourceWidth: screenWidth, sourceHeight: screenHeight, outputWidth: width, outputHeight: height)
        let points = contacts.filter(\.pressed).compactMap { contact -> TouchPoint? in
            guard let p = geometry.sourcePoint(x: contact.x, y: contact.y) else { return nil }
            return TouchPoint(id: contact.id, x: p.x, y: p.y)
        }
        // 先把车机送来的触摸坐标记下来（限流），这样能看清那个图标到底在哪一格。
        let now = ProcessInfo.processInfo.systemUptime
        if !points.isEmpty, now - lastTouchLogAt > 0.2 {
            lastTouchLogAt = now
            let text = points.map { String(format: "%.3f/%.3f", $0.x, $0.y) }.joined(separator: ",")
            onLog?("car_touch n=\(points.count) at=\(text)")
        }
        receiver.touches(source: "car", points)
    }
    func releaseCarTouches() { receiver.touches(source: "car", []) }
    func requestKeyFrame() { receiver.requestKeyFrame(); bridge.requestKeyFrame() }
    /// v2.0.5：车机点回 CarLife 重连上了，把 iPhone 那边的音乐和导航状态要回来。
    /// CarPlay 会话一直没断，缺的只是「谁把播放键按回去」——补一个标准播放键，
    /// 音乐继续、导航播报由 RouteGuidance 自己恢复订阅。
    func resumeAfterHeadUnitReconnect() {
        // v2.2.9（P0-3 新 b）：点回重连也不直发，并入播放键状态机。
        onAutoPlayRequest?("car_ui_reenter")
        onLog?("resume_after_reconnect 车机重连：播放键按状态机补，音乐与导航按原状态继续")
    }

    /// v2.2.9（追加单 P0-1b）：单目标探测降级后重新广播配件服务，
    /// 让车机侧有机会重新发现并重建 7 通道。
    func refreshAdvertisementAfterDiscoveryFailure() {
        receiver.republishServices()
        onLog?("discovery_escalated_readvertise_requested 已请求重播 _tds-carkit 配件服务")
    }
}


struct LocalCarPlayPreview: UIViewRepresentable {
    @ObservedObject var source: LocalCarPlaySource
    func makeUIView(context: Context) -> H264Surface { source.surface }
    func updateUIView(_ uiView: H264Surface, context: Context) {}
    static func dismantleUIView(_ uiView: H264Surface, coordinator: ()) { uiView.releaseAllTouches() }
}
