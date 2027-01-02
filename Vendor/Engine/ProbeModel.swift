import Foundation
import UIKit
#if os(iOS)
import ExternalAccessory
#endif

@MainActor
final class ProbeModel: NSObject, ObservableObject {
    @Published private(set) var selection: CarLifeConnectionSelection
    @Published private(set) var status = CarLifeStatus(state: .closed)
    @Published private(set) var logs: [String] = []
    @Published private(set) var touches: [CarLifeTouchContact] = []
    @Published private(set) var lastKey: CarLifeKey?
    @Published private(set) var negotiated = "未协商"
    /// 真正在用的出帧帧率（协商后写进来），和车机上报值分开显示，避免「设了 60 却还显示 30」的误解。
    @Published private(set) var actualFPS = 0
    @Published private(set) var stats = CarLifeTelemetrySnapshot()
    @Published private(set) var localAddress = ""
    @Published private(set) var gatewayAddress = ""
    /// v2.3.0（用户 12:14 需求）：连接过的网关留档在首页「IP 地址」卡下面，可手动删。
    /// 只存非私密信息（网关 IP），密码仍在 Keychain，不在这里。
    @Published private(set) var gatewayHistory: [String] = []
    /// v2.3.2：连接过的车机 IP，供「车机」页选固定目标。
    @Published private(set) var peerHistory: [String] = []
    private let peerHistoryKey = "carmix.peerHistory"
    /// v2.3.1：上一次连接里播放过的声音来源（首页/设置「上次连接的声音」页读它）。
    @Published private(set) var lastSound: CarLifeLastSound?
    private let lastSoundKey = "carmix.lastSound"
    private let gatewayHistoryKey = "carmix.gatewayHistory"
    private static let gatewayHistoryLimit = 6
    private let wifiPath = CarLifeWiFiPathMonitor()
    @Published private(set) var addresses: [(name: String, address: String)] = []
    @Published private(set) var discovery = "未启动"
    @Published private(set) var hotspotStatus = "请在系统设置中加入车机热点"
    @Published private(set) var lastTouch: CarLifeTouchContact?
    @Published private(set) var lastTouchAt: Date?
    @Published private(set) var hotspotNeedsManualJoin = false
    @Published private(set) var phaseTitle = "未启动"
    @Published private(set) var sourceReady = false
    @Published private(set) var receiverFeatures: [CarLifeReceiverFeature] = []
    @Published private(set) var navigationStatus = "尚未收到 iPhone 路线引导（0x5200 已订阅，等待 0x5201/0x5202）"
    @Published private(set) var navigationDetail = ""
    /// Why nothing is being forwarded, or empty when guidance is flowing.
    @Published private(set) var navigationRefusal = ""
    @Published private(set) var navigationForwarded = 0
    @Published private(set) var navigationSubscribed: [CarLifeDataModule] = []
    @Published private(set) var navigationStreaming: [CarLifeDataModule] = []
    @Published var forwardNavigation = true {
        didSet { defaults.set(forwardNavigation, forKey: "navigation.forward") }
    }
    /// Re-send the official navigation module start once at the first turn card. Some Honda
    /// head units only focus the cluster card after the module is announced again.
    @Published var navigationFocusNudge = true {
        didSet { defaults.set(navigationFocusNudge, forKey: "navigation.focusNudge") }
    }
    @Published private(set) var steeringStatus = "等待车机按键；桌边预览不代表方向盘链路已验证"
    @Published private(set) var routingStatus = "按当前 Wi-Fi 生成精确本机分流；公司节点、DNS 和其他规则保持原样"
    @Published private(set) var routingFragment = ""
    @Published var steeringMode: CarLifeLateralKeyMode = .tracks { didSet { defaults.set(steeringMode.rawValue, forKey: "steering.mode"); keyRouter.reset() } }
    @Published var useFactoryBluetoothKeys = false { didSet { defaults.set(useFactoryBluetoothKeys, forKey: "steering.factoryBluetooth"); keyRouter.reset() } }
    @Published var backgroundEnabled = true {
        didSet {
            defaults.set(backgroundEnabled, forKey: "backgroundEnabled")
            carPlay.setBackgroundEnabled(backgroundEnabled)
        }
    }
    @Published var economyMode = true {
        didSet { defaults.set(economyMode, forKey: "economyMode"); applyPreviewPolicy() }
    }
    @Published var detailedLogging = false {
        didSet { defaults.set(detailedLogging, forKey: "detailedLogging"); diagnosticPolicy.detailed = detailedLogging }
    }
    @Published private(set) var diagnosticsVisible = false
    @Published var audioRoute: CarLifeAudioRoute = .bluetooth {
        didSet {
            defaults.set(audioRoute.rawValue, forKey: "audio.output.route")
            restartLyricMarquee()
        }
    }
    /// 接收 CarPlay 音频：关掉之后不向 CarPlay 要音轨，声音不经过 CarMix。
    @Published var receiveCarPlayAudio: Bool = true {
        didSet {
            defaults.set(receiveCarPlayAudio, forKey: "carmix.receiveAudio")
            carPlay.receiveAudio = receiveCarPlayAudio
        }
    }
    /// 音乐缓冲（毫秒）。无线和 USB 有线分开设：无线链路抖，默认给多一点；有线几乎不抖。
    /// 值只是目标缓冲，实际换算成 21.33ms 的音频块；调大抗抖动、延迟变大，调小反过来。
    @Published var audioBufferWirelessMS: Int = 288 {
        didSet {
            defaults.set(audioBufferWirelessMS, forKey: "carmix.audioBuffer.wireless")
            applyAudioBufferTarget()
        }
    }
    @Published var audioBufferWiredMS: Int = 288 {
        didSet {
            defaults.set(audioBufferWiredMS, forKey: "carmix.audioBuffer.wired")
            applyAudioBufferTarget()
        }
    }
    /// 设置页可选的档位。48ms 就是 1.5.x 后期验证过的手感，作为默认。
    // 24 / 48 这两档实测每个输出块都在欠载（q=0、每秒 50 次 audio_underrun），
    // 声音一听就是断的，直接从选项里下架。
    static let audioBufferChoices = [96, 144, 192, 288, 384]
    var currentAudioBufferMS: Int { selectedMode == .wired ? audioBufferWiredMS : audioBufferWirelessMS }
    /// 把当前模式的缓冲值交给音频桥；切模式、改设置、开始投屏时都会调。
    func applyAudioBufferTarget() {
        let ms = currentAudioBufferMS
        carPlay.audioBridge.bufferTargetMS = ms
        log("audio_buffer_target ms=\(ms) blocks=\(CarLifeUSBAudioBridge.blocks(forMS: ms)) wired=\(audioBufferWiredMS) wireless=\(audioBufferWirelessMS)")
    }
    /// The USB media card draws a fixed-width title. 汽水 publishes the current lyric line as
    /// that title, so the app slides a window over it instead of sending one truncated line.
    @Published var usbLyricScroll = true {
        didSet {
            defaults.set(usbLyricScroll, forKey: "usbLyric.scroll")
            restartLyricMarquee()
        }
    }
    @Published var usbLyricWidth = CarLifeLyricMarquee.defaultWidth {
        didSet {
            let clamped = max(4, min(24, usbLyricWidth))
            if clamped != usbLyricWidth { usbLyricWidth = clamped; return }
            defaults.set(usbLyricWidth, forKey: "usbLyric.width")
            restartLyricMarquee()
        }
    }
    private var mediaMetadata: CarLifeMediaMetadata?
    private var lyricTimer: Timer?
    private var lyricMarquee: CarLifeLyricMarquee?
    private var lyricPauseTicks = 0
    private var lyricLastWindow = ""
    private var diagnosticPolicy = CarLifeDiagnosticPolicy()
    private var foreground = true
    private var settingsVisible = false
    private var temporaryPreviewUntil = -Double.infinity
    private var lastNavigationSentAt = -Double.infinity
    /// v2.0.1：车机没订阅导航模块时，隔几秒重播一次「导航已开始」，逼它重新订阅。
    private var lastNavigationAnnounceRetry: Double = -Double.infinity
    /// Set after a route-end hide is queued. MODULE_STATUS stop waits one tick so the hide is
    /// written first; the Honda head unit otherwise stops the navigation module before it
    /// processes the hide and keeps the last turn card on the cluster.
    private var connectWhenReady = false
    /// DEBUG ONLY. Forces the native protocol-2 handshake over TCP so tools/hu_sim/hu_sim.py
    /// can drive the USB v2 path at a desk. Always false in a Release build, and the library
    /// default stays false so production behaviour is byte-identical.
    @Published var forceNativeV2 = false {
        didSet { defaults.set(forceNativeV2, forKey: "debug.forceNativeV2") }
    }
    private var keyRouter = CarLifeKeyRouter()
    private var receivedKeys = 0
    private var routedKeys = 0
    private var navigationTimer: Timer?
    private var lastForwardedTurn: CarLifeNextTurnInfo?
    /// v2.2.6：同一机动被去重跳过的次数，用来验收「同一机动 enqueue ≤2 次」。
    private var naviDedupSkipped = 0
    /// v2.2.8（最终清单 P0-5 C1）：同一机动已发次数，决定 8s/20s/60s 退避与第 4 次起只按 remain 变化重发。
    private var naviManeuverSends: [String: Int] = [:]
    private var lastNavigationDiagnostic = ""
    /// A transport that is stopped and started again within a couple of seconds never gives the
    /// head unit a window to finish a handshake, so mode changes are rate limited.
    private static let modeChangeCooldown: Double = 3
    private var lastModeChangeAt: Double = -ProbeModel.modeChangeCooldown
    private func now() -> Double { ProcessInfo.processInfo.systemUptime }

    @Published var targetAddress = "" { didSet { defaults.set(targetAddress, forKey: "targetAddress") } }
    @Published var automaticDiscovery = true { didSet { defaults.set(automaticDiscovery, forKey: "automaticDiscovery") } }
    @Published var hotspotSSID = "" { didSet { defaults.set(hotspotSSID, forKey: "hotspotSSID") } }
    @Published var hotspotPassword = ""
    @Published private(set) var wifiProfiles: [CarLifeWiFiProfile] = []
    @Published private(set) var selectedWiFiProfileID: UUID?
    @Published private(set) var wifiProfileStatus = ""
    @Published private(set) var wifiProfileError = false
    @Published var sourceChannel = "36" { didSet { defaults.set(sourceChannel, forKey: "localCarPlay.channel") } }
    let carPlay = LocalCarPlaySource()
    @Published var hotspotBand: CarLifeHotspot.Band = .any {
        didSet { defaults.set(hotspotBand.rawValue, forKey: "hotspotBand") }
    }
    @Published var keepAwake = true {
        didSet { defaults.set(keepAwake, forKey: "keepAwake"); applyIdleTimer() }
    }
    @Published var autoStart = false { didSet { defaults.set(autoStart, forKey: "autoStart") } }
    /// CarMix：车机掉线后自己把链路拉回来。0.8 秒先重播发现广播，2.2 秒再补一轮，
    /// 5 秒、9 秒各重建一次链路。全程不拆本机 CarPlay 源，回连后画面/声音/导航按原参数继续。
    @Published var autoReconnect = true {
        didSet { defaults.set(autoReconnect, forKey: "carmix.autoReconnect") }
    }
    /// CarMix：回到前台或冷启动时，如果上一次是在投屏中被挂起/杀掉，直接恢复那条会话。
    @Published var autoResumeLastSession = true {
        didSet { defaults.set(autoResumeLastSession, forKey: "carmix.autoResumeLastSession") }
    }
    /// 上一次会话真的跑到过 streaming。只有它为真才自动恢复，避免空启动白连。
    private var lastSessionWasLive = false
    private var autoReconnectAttempts = 0
    private var autoReconnectTimer: Timer?
    private var userStopped = false
    /// v2.2.6（用户最终收口单）：连上已保存的车机 Wi-Fi（SSID/网关/网段三元组命中）就自动起
    /// CarPlay，不再等手动点。默认开，设置页可关。
    @Published var autoStartOnWiFi = true {
        didSet { defaults.set(autoStartOnWiFi, forKey: "carmix.autoStartOnWiFi") }
    }
    /// v2.2.6：连接后自动续播。只补播放键，不持久化曲目。
    @Published var autoPlayAfterConnect = true {
        didSet { defaults.set(autoPlayAfterConnect, forKey: "carmix.autoPlayAfterConnect") }
    }
    private var lastWiFiAutoStartAt = Date.distantPast
    private var wifiAutoStartFailures = 0
    /// Start the whole projection chain (local CarPlay + CarLife transport) when the app opens.
    @Published var autoStartOnLaunch = true {
        didSet { defaults.set(autoStartOnLaunch, forKey: "autoStartOnLaunch") }
    }
    /// Start when iOS reports a matching USB accessory. This covers a cold launch from the
    /// accessory and a background app that was not already streaming.
    /// CarMix 加的：有线模式只走 USB 配件会话，不再起 Wi-Fi 监听。
    /// 默认关闭，因为上游的有线模式本来就同时跑 USB 共享网络监听；
    /// 关了之后没插线就真的连不上，方便区分「USB 通了」还是「只是同一网段通了」。
    /// CarMix 加的：投给车机的同时，手机这一侧继续显示实时画面。
    /// 上游默认开着省电模式会在推流后把本机预览挂起，表现就是「手机屏定格/黑屏、车机还在动」。
    @Published var keepPhonePreview: Bool = true {
        didSet { defaults.set(keepPhonePreview, forKey: "carmix.keepPhonePreview"); applyPreviewPolicy() }
    }
    /// CarMix 加的：车机连手机个人热点（手机当路由）。iPhone 做 AP 时本地没有 en0 地址，
    /// 而且 bridge 接口要等车机连上才出现，所以不能按「等不到 Wi-Fi 就超时」处理。
    @Published var phoneActsAsHotspot: Bool = false {
        didSet {
            // 1.6.2 起按用户要求取消「手机开热点」这条路径：永远关闭，不再写盘、不再影响启动。
            if phoneActsAsHotspot { phoneActsAsHotspot = false; return }
            carPlay.hotspotMode = false
        }
    }
    /// CarPlay 外观：auto 按时间自动、system 跟随系统（默认）、dark 深色、light 浅色。
    @Published var carPlayAppearance: String = "system" {
        didSet {
            defaults.set(carPlayAppearance, forKey: "carmix.carplayAppearance")
            applyCarPlayAppearance()
            scheduleAppearanceTick()
        }
    }
    private var appearanceTimer: Timer?
    @Published var strictWiredOnly = false {
        didSet { defaults.set(strictWiredOnly, forKey: "carmix.strictWiredOnly") }
    }
    @Published var autoStartOnAccessory = true {
        didSet { defaults.set(autoStartOnAccessory, forKey: "autoStartOnAccessory") }
    }

    private let defaults: UserDefaults
    private let wifiStore: CarLifeWiFiProfileStore
    private var server: CarLifeServer?
    private var wired: CarLifeWiredLink?
    /// v2.3.5（P0-4）：有线扫不到配件已自动回无线主链，一次启动内只做一次。
    private var wiredNoAccessoryFallback = false
    private var observer: ProbeTransportObserver?
    /// The USB tethering listener observer, present only while wired mode runs both transports.
    private var listenerObserver: ProbeTransportObserver?
    private var accessoryWakeupObserver: NSObjectProtocol?
    /// App Intents / Shortcuts commands arrive as notifications; keep the tokens so the
    /// observers die with the model instead of piling up.
    private var projectionRequestObservers: [NSObjectProtocol] = []
    /// Last thing a Shortcut asked for, shown in the 自动连接 settings page so a test is visible
    /// without digging into the log.
    @Published var shortcutTestNote = ""
    /// v1.8.8：当前已经启动的编码参数指纹。参数没变就不重启视频桥，只请求一个 IDR。
    /// 车机从桌面点回来时不再「重新建立画面」，画面直接续上。
    private var activeEncodeKey: String?
    /// 自动档上一次按车机上报屏幕选定的渲染尺寸，持久化下来，下次连接直接按它渲染，不用再黑一下。
    private var lastAutoRenderSize: (Int, Int)? {
        get {
            // v2.0.5r22：改成进程内记忆，不再落后到 UserDefaults。
            // 用户实测「上次竖屏、这次横屏，App 还拿上次的尺寸」就是跨启动复用造成的。
            // 现在每次冷启动都是 nil，连上后按本次车机上报的真实分辨率重渲染。
            return memoryAutoRenderSize
        }
        set {
            memoryAutoRenderSize = newValue
            // 同步清掉老版本留下的持久化值，避免其它路径再读到。
            defaults.set(0, forKey: "carmix.autoRender.width")
            defaults.set(0, forKey: "carmix.autoRender.height")
        }
    }
    private var memoryAutoRenderSize: (Int, Int)?
    private var projectionRetry: DispatchWorkItem?
    private var projectionRetryAttempt = 0
    private var lastProjectionTrigger = CarLifeProjectionTrigger.manual.rawValue
    private var uiTimer: Timer?
    private var prepared = false
    private var uiTick = 0
    // v2.0.5r9：首页链路卡和端口页要读它，所以不再 private。
    private(set) var width = 0
    private(set) var height = 0
    private(set) var fps = 30
    /// CarMix 输出参数：车机协商结果之上的本地覆盖，0 表示跟随车机。
    @Published var outputFrameCap = 0 { didSet { defaults.set(outputFrameCap, forKey: "carmix.output.frameCap"); applyVideoPreferences() } }
    /// 编码码率（Mbps）。0 = 自动，用编码器默认 4 Mbps；手动档让用户在「显示」里自己压画质，
    /// 这是在 Wi-Fi 上真正能压住卡顿的那一项，分辨率/帧率只能间接影响。
    @Published var outputBitrateMbps = 0 {
        didSet {
            defaults.set(outputBitrateMbps, forKey: "carmix.output.bitrateMbps")
            applyVideoPreferences()
        }
    }
    /// v2.3.8（用户 2027-01-01）：按设备调的三档改成各自独立存一份。
    /// 以前三档共用 outputWidthOverride 一组值，点一档另外两档跟着变。
    /// 每档默认自动（跟随车机协商），手动时的可选参数直接用「画面 → 分辨率 / 帧率上限」那一套，
    /// 不新造档位。当前哪一档生效由实际连接方式决定（有线 / 无线 / 没有车机时的网页输出）。
    struct OutputPreset: Equatable {
        var auto = true
        var resolution = "auto"   // auto / native / 1080p / 720p / full（同「画面 → 分辨率」）
        var fps = 0               // 0 = 自动（同「画面 → 帧率上限」）
    }
    @Published var presetBrowser = OutputPreset() {
        didSet { savePreset(presetBrowser, for: "browser"); applyActivePresetToOutputs() }
    }
    @Published var presetWired = OutputPreset() {
        didSet { savePreset(presetWired, for: "wired"); applyActivePresetToOutputs() }
    }
    @Published var presetWireless = OutputPreset() {
        didSet { savePreset(presetWireless, for: "wireless"); applyActivePresetToOutputs() }
    }
    @Published var outputWidthOverride = 0 { didSet { defaults.set(outputWidthOverride, forKey: "carmix.output.width"); applyVideoPreferences() } }
    @Published var outputHeightOverride = 0 { didSet { defaults.set(outputHeightOverride, forKey: "carmix.output.height"); applyVideoPreferences() } }
    /// The transport that actually negotiated the picture. Wired mode runs the accessory stream
    /// and the USB tethering listeners at once, so the selected mode alone cannot route a frame.
    private var videoTransport: CarLifeConnectionMode?
    /// Set when the accessory stream is the one that authenticated; cleared when it drops.
    private var accessoryStreaming = false
    private let telemetry = CarLifeTelemetry()
    private let fileLog = CarLifeLogFile(
        limitBytes: 8_000_000,
        retainedBytes: 4_000_000,
        retention: 2 * 24 * 60 * 60
    )

    var selectedMode: CarLifeConnectionMode { selection.selectedMode }
    /// 音频通道就两条：由 iPhone 输出、随画面传输（CarLife 音频道，有线无线都能送）。
    /// 点了车辆按钮回到车机桌面后，CarPlay 仍连着，只等用户恢复推画面。
    @Published private(set) var returnedToCarUI = false
    /// v2.4.0（P0-2）：车机点回 CarLife 之后的 10 秒窗口。
    /// 窗口内不挂保持、不拆链路 —— 点回那一枪必须当场把回桌面租约解掉。
    var carUIReenterGraceUntil = Date.distantPast
    /// v1.9.1：点过车辆图标后进入「保持推送」状态，**没有时限**。
    /// 车机为了回自己的桌面会把旧 TCP 关掉，那是我们自己造成的，不能当成掉线：
    /// 不拆视频桥、不发起自动回连，等它点 CarLife 回来继续用同一座桥。
    /// 只要 iPhone 这边 CarPlay 会话不断、用户没主动停，就一直保持。
    /// 只在用户主动「开始 / 停止」时清掉。
    private var carUIHold = false
    /// v2.2.5（用户 01:48 日志 P1）：session_live 以前每秒都刷，先按「peer+origin 变了才记」去抖。
    private var lastSessionLiveKey = ""
    /// v2.2.5（用户 01:48 日志 P0-b）：心跳与存活证据，用来分辨 12 分钟空窗是 jetsam、看门狗还是断言到期。
    private var heartbeatTimer: Timer?
    /// v2.2.7（用户追加单 P1）：listening 空窗看门狗。心跳 15 秒一次太粗，
    /// peer 为空的空窗单独用 1 秒的轻量检查，超过 2 秒报一条，标明在等探测还是在等车机。
    private var idleTimer: Timer?
    private var idleSince: TimeInterval?
    private var idleWarned = false
    /// v2.2.9（追加单 P1）：下一条 listening_idle 的最早时间（5 秒节奏）。
    private var idleNextWarnAt: TimeInterval = 0
    private var memoryWarningCount = 0
    private var backgroundAssertionCount = 0
    var resolvedAudioRoute: CarLifeAudioRoute { audioRoute }

    /// 当前 iPhone 的系统声音出口，声音页「当前音源」里显示。
    @Published private(set) var systemAudioRoute: String = "—"
    private var audioRouteGuard: DispatchSourceTimer?
    private var lastAudioRouteNote = ""

    /// 蓝牙音源档：投屏期间每 4 秒看一次系统路由，被 iOS 抢回 CarPlay 车载就重新拉回车机蓝牙。
    private func startAudioRouteGuard() {
        #if os(iOS)
        stopAudioRouteGuard()
        guard audioRoute == .bluetooth else { systemAudioRoute = SystemAudioRoute.describe(); return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 4, leeway: .milliseconds(400))
        timer.setEventHandler { [weak self] in
            guard let self, self.audioRoute == .bluetooth else { return }
            let text = SystemAudioRoute.preferBluetooth()
            if text != self.lastAudioRouteNote {
                self.lastAudioRouteNote = text
                self.systemAudioRoute = text
                self.log("audio_watch mode=bluetooth outputs=\(text) bluetooth=\(SystemAudioRoute.isBluetooth())")
            }
        }
        audioRouteGuard = timer; timer.resume()
        #endif
    }
    private func stopAudioRouteGuard() {
        audioRouteGuard?.setEventHandler {}; audioRouteGuard?.cancel(); audioRouteGuard = nil
    }
    func refreshSystemAudioRoute() {
        #if os(iOS)
        systemAudioRoute = audioRoute == .bluetooth ? SystemAudioRoute.preferBluetooth() : SystemAudioRoute.describe()
        log("audio_route_refresh mode=\(audioRoute.rawValue) outputs=\(systemAudioRoute)")
        #endif
    }

    /// 兼容旧字段：解析出的通道名。
    var effectiveAudioRoute: CarLifeAudioRoute { audioRoute }

    /// CarMix 加的：CarPlay 车辆列表里显示的名字，以及是否显示车辆按钮。
    @Published var vehicleName: String = "CarMix" {
        didSet {
            defaults.set(vehicleName, forKey: "carmix.vehicleName")
            carPlay.vehicleName = vehicleName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    @Published var showVehicleButton: Bool = true {
        didSet {
            defaults.set(showVehicleButton, forKey: "carmix.showVehicleButton")
            carPlay.vehicleButtonVisible = showVehicleButton
        }
    }
    /// 车辆按钮回桌面：true = 只停画面保留会话（车机会停在最后一帧）；
    /// false = 结束这次投屏让车机真的回桌面（默认，1–2 秒可接回）。
    @Published var returnCarUIKeepsSession = true {
        didSet { defaults.set(returnCarUIKeepsSession, forKey: "carmix.returnCarUI.keepSession") }
    }
    /// 点车辆图标时额外发给车机的候选「回桌面」消息号（0 = 只发通道 2 STOP）。
    /// CarMode 那个 receiver_home 是它自己 Rust 库的私有消息，号查不到明文，
    /// 这里把候选号列出来逐个试，找到车机真认的那一个再固化。
    @Published var homeProbeID = 0 {
        didSet { defaults.set(homeProbeID, forKey: "carmix.homeProbe.id") }
    }
    let homeProbeChoices: [(String, Int)] = [
        ("什么都不发（画面与声音完全保持）", 0),
        ("0x10020（65568）", 65568),
        ("0x10021（65569）", 65569),
        ("0x10026（65574）", 65574),
        ("0x10029（65577）", 65577),
        ("0x10031（65585）", 65585),
        ("0x10036（65590）", 65590),
        ("0x10044（65604）", 65604),
        ("0x1004B（65611）", 65611),
        ("0x10051（65617）", 65617),
        ("0x10064（65636）", 65636),
        ("0x10065（65637）", 65637),
        ("0x1006E（65646）", 65646),
        ("0x10072（65650）", 65650),
        ("0x10080（65664）", 65664)
    ]

    /// CarPlay 界面缩放：用屏幕物理宽度（mm）控制，数字越小图标和文字显示越大。
    /// 0 = 自动（200 mm，和之前一致）。这个值真实下发到 CarPlay 的 display.widthPhysical。
    @Published var carPlayIconMM = 0 {
        didSet {
            defaults.set(carPlayIconMM, forKey: "carmix.carplay.iconMM")
            carPlay.iconPhysicalMM = carPlayIconMM
            if isRunning { log("carplay_icon_mm value=\(carPlayIconMM)（重新开始投屏后生效）") }
        }
    }
    // MARK: - 实验性功能（v2.3.3，默认全关）
    // 用户口径：默认关闭、可单独关、可一键全关回到主链；
    // 关着的时候行为必须和主链完全一致（不改探测顺序、不新增 session_closed、不重建热栈）。

    /// 实验性功能总开关。
    @Published var experimentalEnabled = false {
        didSet {
            defaults.set(experimentalEnabled, forKey: "carmix.exp.enabled")
            log("exp_master_toggled on=\(experimentalEnabled)")
        }
    }

    /// 「提高闪退重连后的稳定性」：只在总开关一起打开、且上次是异常退出时才生效。
    @Published var crashResilientReconnect = false {
        didSet {
            defaults.set(crashResilientReconnect, forKey: "carmix.exp.crashResilient")
            log("exp_crash_resilient_toggled on=\(crashResilientReconnect) last_exit_abnormal=\(lastExitWasAbnormal)")
        }
    }

    /// 「测试本机传输能力」：只解锁本机回环测速入口与结果落盘，不改任何连接行为。
    @Published var localTransportTest = false {
        didSet {
            defaults.set(localTransportTest, forKey: "carmix.exp.localTransport")
            log("exp_local_transport_toggled on=\(localTransportTest)")
        }
    }

    /// 上次进程是不是异常退出（投屏中被系统杀掉/闪退），init 里从 sessionAliveNow 读出来。
    private(set) var lastExitWasAbnormal = false

    static let iconMMChoices: [(label: String, mm: Int)] = [
        ("自动（标准）", 0), ("大图标", 150), ("标准", 200), ("小图标", 250)
    ]
    /// 驾驶位：左舵（默认）/ 右舵。真实下发给 CarPlay 的 rightHandDrive。
    @Published var rightHandDrive: Bool = false {
        didSet {
            defaults.set(rightHandDrive, forKey: "carmix.rightHandDrive")
            carPlay.rightHandDrive = rightHandDrive
        }
    }
    var isRunning: Bool { selection.activeMode != nil }
    /// CarMix 改过：除了 en0，也要认手机开热点时产生的 bridge/ap 接口，
    /// 这样「车机连手机热点」这种用法才起得来（手机自己不开 Wi-Fi，路由器的地址不存在）。
    var hasWiFiAddress: Bool { addresses.contains { Self.isUsableInterface($0.name, $0.address) } }
    static func isUsableInterface(_ name: String, _ address: String) -> Bool {
        guard !address.hasPrefix("169.254"), !address.hasPrefix("127.") else { return false }
        if name == "en0" { return true }
        return name.hasPrefix("bridge") || name.hasPrefix("ap") || name.hasPrefix("en")
    }
    private var hasSavedWiFiProfile: Bool {
        !hotspotSSID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// Read-only view for settings: 自动连接 only works once a Wi-Fi profile exists.
    var wifiProfileReady: Bool { hasSavedWiFiProfile }
    /// 「显示 → 屏幕方向」是不是竖屏。自动档靠它决定要不要把对端画布转 90°。
    /// 读设置页那份 JSON 而不是复制一份状态，避免两处不一致。
    /// v2.0.5r18：iPhone 侧 CarPlay 渲染画布档位。
    /// fixed720（默认）/ fixed1080 / follow（跟随车机横屏）。
    @Published var renderCanvasMode: String = ProbeModel.migratedCanvasMode() {
        didSet {
            UserDefaults.standard.set(renderCanvasMode, forKey: "carmix.receiver.canvas")
            syncCarPlayGeometry()
            log("render_canvas_mode \(renderCanvasMode) iphone=\(renderCanvasSize.0)x\(renderCanvasSize.1)（iPhone 侧永远横屏，车机按自己屏幕等比适配）")
        }
    }
    /// v2.0.5r24：老版本把 "follow" 写进了 UserDefaults，光改默认值不生效——
    /// build110 日志里没有 render_canvas_fixed，说明手机上存的还是 follow，iPhone 画布
    /// 于是继续跟着车机的 1080×2264 变成竖条。这里按 schema 号一次性迁移回横屏。
    static func migratedCanvasMode(defaults: UserDefaults = .standard) -> String {
        let schema = 2
        let stored = defaults.integer(forKey: "carmix.receiver.canvas.schema")
        if stored < schema {
            defaults.set(schema, forKey: "carmix.receiver.canvas.schema")
            defaults.set("fixed720", forKey: "carmix.receiver.canvas")
            return "fixed720"
        }
        return defaults.string(forKey: "carmix.receiver.canvas") ?? "fixed720"
    }

    /// 车机画布方向：auto / landscape / portrait，用户在「显示」里选。
    var huOrientationMode: String {
        defaults.string(forKey: "carmix.hu.orientation") ?? "auto"
    }
    /// iPhone 画布是不是横的——车机画布方向要跟它一致才能铺满。
    var renderCanvasIsLandscape: Bool {
        renderCanvasMode != "follow" && renderCanvasSize.0 >= renderCanvasSize.1
    }

    /// 对应档位的固定画布尺寸，永远是横屏（宽 > 高）。
    var renderCanvasSize: (Int, Int) {
        switch renderCanvasMode {
        case "fixed1080": return (1920, 1080)
        case "follow": return lastAutoRenderSize ?? (1280, 720)
        // v2.2.5（用户 01:48 日志补充单 P0-4）：默认档原来固定 1280×720，车机输出 1920×720，
        // 于是每帧都要走 carplay_bridge_transcode reason=source_size_mismatch，
        // 缓存关键帧也老和车机认的尺寸对不上。现在默认档同样跟车机真实屏走，
        // 有学到值就直接按它起画布，源画布与车机输出同尺寸，不再转码。
        default:
            // v2.2.7（用户追加单 P1）：App 重启后 lastAutoRenderSize 是内存变量、会丢，
            // 默认档就掉回 1280×720，02:52 重开实测 source_start 1280×720 就是这个。
            // 现在先读「上次学到的车机屏」（carmix.hu.screen.w/h），有值就按它起画布，
            // 画布与车机输出同尺寸，不再转码、也不再有尺寸不一致作废缓存帧的问题。
            if let learned = lastAutoRenderSize { return learned }
            let d = UserDefaults.standard
            let w = d.integer(forKey: "carmix.hu.screen.w")
            let h = d.integer(forKey: "carmix.hu.screen.h")
            if w >= 320, h >= 240 { return (w, h) }
            return (1280, 720)
        }
    }
    var renderCanvasModeText: String {
        switch renderCanvasMode {
        case "fixed1080": return "1920 × 1080"
        case "follow": return "跟随车机（横屏）"
        default:
            if let learned = lastAutoRenderSize { return "\(learned.0) × \(learned.1)" }
            let d = UserDefaults.standard
            let w = d.integer(forKey: "carmix.hu.screen.w")
            let h = d.integer(forKey: "carmix.hu.screen.h")
            if w >= 320, h >= 240 { return "\(w) × \(h)" }
            return "1280 × 720"
        }
    }

    var displayOrientationIsPortrait: Bool {
        guard let data = defaults.data(forKey: "carmix.display.profile"),
              let profile = try? JSONDecoder().decode(DisplayProfile.self, from: data) else { return false }
        return profile.orientation == "portrait"
    }
    private var declaredAccessoryProtocols: [String] {
        Bundle.main.object(forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols") as? [String] ?? []
    }
    private var connectedAccessoryProtocols: [String] {
        #if os(iOS)
        let declared = declaredAccessoryProtocols
        return EAAccessoryManager.shared().connectedAccessories.flatMap { accessory in
            CarLifeAccessoryProtocols.matching(declared: declared, reported: accessory.protocolStrings)
        }
        #else
        return []
        #endif
    }
    var statusTitle: String {
        switch status.state {
        case .closed: return "未启动"
        case .listening: return selectedMode == .wired ? "等待 USB 车机" : "等待无线车机"
        case .connected: return "握手中"
        case .authenticated: return "已建立会话"
        case .streaming: return "正在发送 CarPlay 画面"
        case .failed: return "连接待重试"
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        wifiStore = CarLifeWiFiProfileStore(defaults: defaults)
        let mode = defaults.string(forKey: "connectionMode").flatMap(CarLifeConnectionMode.init(rawValue:)) ?? .wired
        selection = CarLifeConnectionSelection(mode: mode)
        super.init()
        targetAddress = defaults.string(forKey: "targetAddress") ?? ""
        // Old saved guesses must not silently disable the new automatic discovery.
        if defaults.object(forKey: "automaticDiscovery") != nil {
            automaticDiscovery = defaults.bool(forKey: "automaticDiscovery")
        }
        gatewayHistory = (defaults.array(forKey: gatewayHistoryKey) as? [String]) ?? []
        peerHistory = (defaults.array(forKey: peerHistoryKey) as? [String]) ?? []
        if let data = defaults.data(forKey: lastSoundKey),
           let record = try? JSONDecoder().decode(CarLifeLastSound.self, from: data) {
            lastSound = record
        }
        hotspotSSID = defaults.string(forKey: "hotspotSSID") ?? ""
        // Migrate the old probe's plaintext password once; never log or store a new one in defaults.
        if let legacy = defaults.string(forKey: "hotspotPassword"), !legacy.isEmpty {
            try? WiFiCredentials.save(legacy, for: hotspotSSID)
            defaults.removeObject(forKey: "hotspotPassword")
        }
        hotspotPassword = (try? WiFiCredentials.password(for: hotspotSSID)) ?? ""
        sourceChannel = defaults.string(forKey: "localCarPlay.channel") ?? "36"
        // Import the existing network without rewriting or exposing its stored password.
        if wifiStore.profiles.isEmpty, !hotspotSSID.isEmpty,
           let old = try? wifiStore.prepare(ssid: hotspotSSID, channel: UInt8(sourceChannel) ?? 36) { wifiStore.commit(old) }
        wifiProfiles = wifiStore.profiles
        selectedWiFiProfileID = wifiStore.selectedID
        if let profile = wifiStore.selected {
            hotspotSSID = profile.ssid; sourceChannel = String(profile.channel)
            hotspotPassword = (try? WiFiCredentials.password(for: profile.ssid)) ?? ""
        }
        hotspotBand = defaults.string(forKey: "hotspotBand").flatMap(CarLifeHotspot.Band.init(rawValue:)) ?? .any
        if defaults.object(forKey: "keepAwake") != nil { keepAwake = defaults.bool(forKey: "keepAwake") }
        // v2.1.7：把 CarLifeDiag 的 102 流重建回调接到真正的重建入口。
        CarLifeDiag.shared.onStream102Rebuild = { [weak self] in
            Task { @MainActor in self?.rebuildMediaStreamFromDiag() }
        }
        autoStart = defaults.bool(forKey: "autoStart")
        autoReconnect = defaults.object(forKey: "carmix.autoReconnect") == nil
            ? true : defaults.bool(forKey: "carmix.autoReconnect")
        autoResumeLastSession = defaults.object(forKey: "carmix.autoResumeLastSession") == nil
            ? true : defaults.bool(forKey: "carmix.autoResumeLastSession")
        lastSessionWasLive = defaults.bool(forKey: "carmix.lastSessionWasLive")
        // v2.0.1：上次进程是不是在投屏中被系统杀掉/崩溃，靠这个标记判断。
        // 2.0.0 实测里 03:40:53、03:45:41 两次冷启动，日志看不出是崩溃还是用户自己重启，加这条才能分清。
        if defaults.bool(forKey: "carmix.sessionAliveNow") {
            lastExitWasAbnormal = true
            log("last_exit=abnormal 上次进程在投屏中被杀掉/崩溃（没有走正常停止）")
        }
        experimentalEnabled = defaults.bool(forKey: "carmix.exp.enabled")
        crashResilientReconnect = defaults.bool(forKey: "carmix.exp.crashResilient")
        localTransportTest = defaults.bool(forKey: "carmix.exp.localTransport")
        if experimentalEnabled {
            log("exp_master_on crash_resilient=\(crashResilientReconnect) local_transport=\(localTransportTest) last_exit_abnormal=\(lastExitWasAbnormal)")
        }
        defaults.set(false, forKey: "carmix.sessionAliveNow")
        autoStartOnLaunch = defaults.object(forKey: "autoStartOnLaunch") == nil
            ? true : defaults.bool(forKey: "autoStartOnLaunch")
        autoStartOnAccessory = defaults.object(forKey: "autoStartOnAccessory") == nil
            ? true : defaults.bool(forKey: "autoStartOnAccessory")
        backgroundEnabled = CarLifeDrivingPolicy.backgroundEnabled(in: defaults)
        keepPhonePreview = defaults.object(forKey: "carmix.keepPhonePreview") as? Bool ?? true
        vehicleName = defaults.string(forKey: "carmix.vehicleName") ?? "CarMix"
        showVehicleButton = defaults.object(forKey: "carmix.showVehicleButton") as? Bool ?? true
        rightHandDrive = defaults.bool(forKey: "carmix.rightHandDrive")
        carPlayIconMM = defaults.integer(forKey: "carmix.carplay.iconMM")
        // v1.9.1：回到默认「点图标车机真的回自己的桌面」。
        // 65569（0x10021）实测能让车机退回 Android 桌面；它会带来一次 peer_closed，
        // 由下面的 carUIHold 状态位兜住，不当成掉线、也不重建画面桥，且不设时限。
        homeProbeID = (defaults.object(forKey: "carmix.homeProbe.id") as? Int) ?? 65569
        if defaults.object(forKey: "carmix.returnCarUI.keepSession") != nil {
            returnCarUIKeepsSession = defaults.bool(forKey: "carmix.returnCarUI.keepSession")
        }
        phoneActsAsHotspot = false
        defaults.set(false, forKey: "carmix.phoneActsAsHotspot")
        strictWiredOnly = defaults.bool(forKey: "carmix.strictWiredOnly")
        carPlayAppearance = defaults.string(forKey: "carmix.carplayAppearance") ?? "system"
        applyCarPlayAppearance()
        scheduleAppearanceTick()
        if !defaults.bool(forKey: "performance.v094") {
            defaults.set(true, forKey: "economyMode"); defaults.set(false, forKey: "keepAwake")
            defaults.set(true, forKey: "performance.v094")
        }
        economyMode = defaults.object(forKey: "economyMode") == nil ? true : defaults.bool(forKey: "economyMode")
        detailedLogging = defaults.bool(forKey: "detailedLogging")
        audioRoute = CarLifeAudioRoute.decode(defaults.string(forKey: "audio.output.route"))
        receiveCarPlayAudio = defaults.object(forKey: "carmix.receiveAudio") as? Bool ?? true
        carPlay.receiveAudio = receiveCarPlayAudio
        // 旧版本存过 24/48 的，读出来也按 96 兜底，不然升级完还是卡的。
        let savedWireless = defaults.object(forKey: "carmix.audioBuffer.wireless") as? Int
        let savedWired = defaults.object(forKey: "carmix.audioBuffer.wired") as? Int
        audioBufferWirelessMS = max(96, savedWireless ?? 288)
        audioBufferWiredMS = max(96, savedWired ?? 288)
        applyAudioBufferTarget()
        outputFrameCap = defaults.integer(forKey: "carmix.output.frameCap")
        outputBitrateMbps = defaults.integer(forKey: "carmix.output.bitrateMbps")
        outputWidthOverride = defaults.integer(forKey: "carmix.output.width")
        outputHeightOverride = defaults.integer(forKey: "carmix.output.height")
        // v2.3.7（用户 2027-01-01「这三个帮我调成自动」）：这三档以前只要点过「套用」就会把
        // 1280×720 写进 defaults 并一直留着，改代码回不到自动。这里按 schema 号迁移一次，
        // 三个值一起归零；之后再手动固定不会被清（标记已落盘）。
        if defaults.integer(forKey: "carmix.output.autoSchema") < 1 {
            outputFrameCap = 0
            outputWidthOverride = 0
            outputHeightOverride = 0
            defaults.set(1, forKey: "carmix.output.autoSchema")
        }
        // v2.3.8：三档独立配置，默认全自动。加载期间不展开（init 中途 carPlay 还没就绪），
        // 三条读完再统一按当前档位展开一次。
        syncingPreset = true
        presetBrowser = loadPreset("browser")
        presetWired = loadPreset("wired")
        presetWireless = loadPreset("wireless")
        syncingPreset = false
        applyActivePresetToOutputs()
        usbLyricScroll = defaults.object(forKey: "usbLyric.scroll") == nil
            ? true : defaults.bool(forKey: "usbLyric.scroll")
        let savedLyricWidth = defaults.integer(forKey: "usbLyric.width")
        usbLyricWidth = savedLyricWidth == 0
            ? CarLifeLyricMarquee.defaultWidth : max(4, min(24, savedLyricWidth))
        diagnosticPolicy.detailed = detailedLogging
        #if DEBUG
        // An environment override wins so the simulator can be scripted without the UI.
        forceNativeV2 = CarLifeConfig.forceNativeV2FromEnvironment()
            || defaults.bool(forKey: "debug.forceNativeV2")
        #endif
        useFactoryBluetoothKeys = defaults.bool(forKey: "steering.factoryBluetooth")
        steeringMode = defaults.string(forKey: "steering.mode").flatMap(CarLifeLateralKeyMode.init(rawValue:)) ?? .tracks
        if defaults.object(forKey: "navigation.forward") != nil {
            forwardNavigation = defaults.bool(forKey: "navigation.forward")
        }
        if defaults.object(forKey: "navigation.focusNudge") != nil {
            navigationFocusNudge = defaults.bool(forKey: "navigation.focusNudge")
        }
        #if os(iOS)
        // Register at process start, not only after the user presses start. This is what lets
        // an accessory connection wake an already-running app; iOS decides whether the
        // declared ExternalAccessory protocol launches a stopped app.
        EAAccessoryManager.shared().registerForLocalNotifications()
        accessoryWakeupObserver = NotificationCenter.default.addObserver(
            forName: .EAAccessoryDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor in self?.handleAccessoryConnected(note) }
        }
        #endif
        // Shortcuts (and Siri) talk to the app through these three names while it is running;
        // a cold launch is covered by the pending command consumed in prepare().
        projectionRequestObservers = ProjectionIntentNotifications.all.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let command = ProjectionIntentNotifications.command(for: name) else { return }
                Task { @MainActor in self?.handleProjectionRequest(command, source: "intent") }
            }
        }
        #if DEBUG
        // Deterministic, stopped previews for simulator screenshots; absent from Release.
        if ProcessInfo.processInfo.arguments.contains("--preview-wired") { selection.select(.wired); autoStart = false }
        if ProcessInfo.processInfo.arguments.contains("--preview-wireless") { selection.select(.wireless); autoStart = false }
        if ProcessInfo.processInfo.arguments.contains("--preview-wifi-profiles") {
            for (name, channel) in [("桌边测试 Wi-Fi", UInt8(36)), ("车机热点测试", UInt8(149))] {
                if let p = try? wifiStore.prepare(ssid: name, channel: channel) { wifiStore.commit(p) }
            }
            wifiProfiles = wifiStore.profiles
            if let p = wifiProfiles.first {
                wifiStore.select(p.id); selectedWiFiProfileID = p.id; hotspotSSID = p.ssid; sourceChannel = String(p.channel)
            }
            hotspotPassword = ""
        }
        #endif
        wifiPath.onGateway = { [weak self] gateway in
            Task { @MainActor in
                guard let self else { return }
                var resolved = gateway
                if resolved == nil {
                    // v2.2.7（用户修正单 P0-3）：冷启动/刚重开时网关还没报告，
                    // 用已存档案的 gateway 推导，别让目标池没有网段可扫（更不许退到回环）。
                    let profiles = self.wifiStore.profiles
                    let selected = self.selectedWiFiProfileID.flatMap { id in
                        profiles.first { $0.id == id }?.gateway
                    }
                    resolved = selected ?? profiles.compactMap(\.gateway).first { !$0.isEmpty }
                    if let value = resolved {
                        self.log("gateway_derived_from_profile address=\(value) reason=gateway_unknown profiles=\(profiles.count)")
                    }
                }
                self.gatewayAddress = resolved ?? ""
                if let resolved { self.rememberGatewayInHistory(resolved) }
                self.server?.updateGateway(resolved)
                self.refreshNetwork()
                // v2.3.5（P1-1）：NWPath 每 2 秒回调一次、值一模一样，原来每次都打一条，
                // 8 分钟日志里 wifi_gateway_updated 45 条 / 43 个不同秒、同秒最多 2 条。
                // 值没变就不再重复打，只在真正变化时落一条。
                let shown = resolved ?? "unknown"
                if self.lastLoggedGateway != shown {
                    self.lastLoggedGateway = shown
                    self.log("wifi_gateway_updated address=\(shown) discovery=\(self.automaticDiscovery ? "automatic" : "manual")")
                }
            }
        }
        carPlay.onLog = { [weak self] in self?.log($0) }
        startHeartbeat()
        carPlay.onNowPlaying = { [weak self] state in
            guard let self else { return }
            // v2.2.6：自动续播的门控依据。必须放在 metadata 去重之前 ——
            // 暂停→播放时 title/artist 通常没变，去重会把状态变化吞掉。
            self.lastNowPlayingStatus = state.playbackState.map { Int($0) } ?? -1
            self.lastNowPlayingElapsedMS = Int(state.elapsedMS)
            let value = CarLifeMediaMetadata(source: state.app, title: state.title,
                artist: state.artist, album: state.album, identifier: state.identifier,
                durationMS: state.durationMS)
            guard value != self.mediaMetadata else { return }
            self.mediaMetadata = value
            self.rememberLastSound(state)
            if self.audioRoute.usesCarLifeAudio { self.restartLyricMarquee() }
        }
        carPlay.onRequestCarUI = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // iOS 点了 CarPlay 首页那颗车辆图标（requestUI）：回车机自己的桌面，
                // 但默认不断开——只停推流并通知车机退到后台。
                self.log("car_ui_tapped 车辆图标被点击")
                self.returnToCarUI()
            }
        }
        carPlay.onRouteChanged = { [weak self] state in
            Task { @MainActor in self?.handleRoute(state) }
        }
        // v2.2.6（用户收口单）：102 首个真实音频包 → 这才算「音乐真回来了」，也才是自动续播的触发点。
        carPlay.onFirstMediaFrame = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let nowUp = ProcessInfo.processInfo.systemUptime
                self.firstMediaAt = nowUp
                let gap = self.videoSetupAt > 0
                    ? Int((nowUp - self.videoSetupAt) * 1000) : -1
                // v2.3.5（P1-3）：实测三档 5.0 / 15.9 / 33.4 秒，不是平均值，
                // 而且其中一段是「我们催了关键帧、车机十几秒后才发」，责任不在本 App。
                // 所以这里只记实际值并标出责任分段，不对总时长下「达标/未达标」判定。
                self.log("first_media_audio_gap gapFromSetup=\(gap)ms 102 首个真实音频包（记录实际值，不设总时长验收线；责任分段：车机侧发首包慢 / App 收到未解码，仅对 App 可控段设限）")
                self.tryAutoPlayMusic(reason: "first_media_audio")
            }
        }
        // v2.2.9（P0-3 新 b）：各处「补播放键」统一并入状态机，不再语义盲发。
        carPlay.onAutoPlayRequest = { [weak self] reason in
            Task { @MainActor in self?.tryAutoPlayMusic(reason: reason) }
        }
        // v2.2.9（语音补丁 P0-4 新 a）：常驻热栈的日志接进现有落盘通道。
        CarPlayAudio.hotLog = { [weak self] line in
            Task { @MainActor in self?.log("voice_hotstack: \(line)") }
        }
        carPlay.bridge.onLog = { [weak self] line in
            Task { @MainActor in
                guard let self else { return }
                self.log(line)
                if line.hasPrefix("carplay_bridge_failed"), self.isRunning {
                    self.stop(fromInternal: true)
                    self.status = CarLifeStatus(state: .failed, reason: "CarPlay 画面转码启动失败，请分享日志。")
                    self.phaseTitle = "画面转码启动失败"
                }
            }
        }
        carPlay.onReadyChanged = { [weak self] ready in
            guard let self else { return }
            self.sourceReady = ready
            self.log("source_readiness ready=\(ready) active=\(self.carPlay.isActive) recovering=\(self.carPlay.isRecovering) transport_running=\(self.isRunning)")
            // A phone-side source stop must not close the head unit's seven channels: the
            // source restarts on its own and the car link keeps its negotiated picture.
            if CarLifeSourceLinkPolicy.shouldStopTransport(sourceReady: ready, recovering: self.carPlay.isRecovering),
               self.isRunning {
                if self.autoReconnect || self.connectWhenReady {
                    // 断连自动回连：绝不拆车机那七条通道，只停视频，等 CarPlay 源自己回来，
                    // 源回来以后会话、分辨率、音频、导航订阅全都还在，接着推就是原来的画面。
                    self.stopVideo()
                    self.log("source_lost_keep_transport auto_reconnect=true")
                    self.armAutoReconnect(reason: "source_lost")
                } else {
                    self.stop(fromInternal: true)
                }
            }
            // Auto-start is the default for a drive; a restart during a drive must not start
            // a second transport, only re-attach when the link had been stopped.
            if CarLifeSourceLinkPolicy.shouldStartTransport(sourceReady: ready, autoStart: self.autoStart || self.connectWhenReady, running: self.isRunning) {
                self.start()
            }
            // The car link survived a source restart, so re-attach the encoder to the size it
            // already negotiated instead of waiting for a new handshake.
            if CarLifeSourceLinkPolicy.shouldReattachEncoder(sourceReady: ready, running: self.isRunning,
                                                             width: self.width, height: self.height) {
                self.startEncoding()
            }
            self.applyIdleTimer()
        }
        carPlay.onRestarting = { [weak self] reason in
            guard let self else { return }
            self.phaseTitle = "本机 CarPlay 自动重启中（车机连接保持）"
            self.log("source_restarting reason=\(reason) transport_running=\(self.isRunning)")
            // Restart the video bridge as soon as real frames return; the CarLife session,
            // its negotiated size and the navigation subscription all stay untouched.
            if self.isRunning { self.stopVideo() }
        }
        // Preserve the previous drive on disk without restoring a live log list to the home UI.
        log("app_version=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?") mode=\(mode.rawValue) source=local_carplay")
        log("driving_policy output=\(outputWidthOverride > 0 ? "\(outputWidthOverride)x\(outputHeightOverride)" : "auto_follow_peer") background_enabled=\(backgroundEnabled) usb_video=passthrough_if_matching")
        log("wifi_profiles_loaded count=\(wifiProfiles.count) selected=\(selectedWiFiProfileID != nil)")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let check = WiFiCredentials.checkPersistence()
            Task { @MainActor in self?.log("wifi_storage_check persistent=\(check.persistent) round_trip=\(check.roundTrip) error_code=\(check.errorCode)") }
        }
    }

    /// 把车机外观下发给 CarPlay：深/浅直接指定；自动按本地时间（18:00–6:00 算夜间）；
    /// 跟随系统则不下发，让 iPhone 自己跟系统深色模式。
    func applyCarPlayAppearance() {
        switch carPlayAppearance {
        case "dark":
            carPlay.applyNightMode(true)
        case "light":
            carPlay.applyNightMode(false)
        case "auto":
            let hour = Calendar.current.component(.hour, from: Date())
            let night = hour >= 18 || hour < 6
            carPlay.applyNightMode(night)
            log("carplay_appearance mode=auto night=\(night) hour=\(hour)")
        default:
            break
        }
    }

    /// v2.2.5（用户 01:48 日志 P0-b）：01:50:12 → 02:02:23 有 12 分钟完全无日志，冷启动只报
    /// `last_exit=abnormal`，分不清是 jetsam、看门狗超时、断言到期还是崩溃。
    /// 这里每 15 秒落一条心跳（含前后台、内存警告计数、帧数、会话状态），
    /// 并把最后一行覆盖写到 Documents/CarMixLastState.txt，进程被杀后下次启动还能看到死前模样。
    private func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.memoryWarningCount += 1
                self.log("memory_warning count=\(self.memoryWarningCount) 系统发内存警告（12 分钟空窗的候选原因之一）")
            }
        }
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.beat() }
        }
    }

    private func startListeningWatch() {
        guard idleTimer == nil else { return }
        idleSince = nil
        idleWarned = false
        idleTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkListeningIdle() }
        }
    }

    private func stopListeningWatch() {
        idleTimer?.invalidate()
        idleTimer = nil
        idleSince = nil
        idleWarned = false
    }

    /// v2.2.7（用户追加单 P1）：`peer=-` 持续 >2 秒就报一条，并说明到底卡在哪一侧。
    private func checkListeningIdle() {
        guard isRunning, status.state == .listening, (status.peer ?? "").isEmpty else {
            idleSince = nil
            idleWarned = false
            return
        }
        let t = ProcessInfo.processInfo.systemUptime
        if let since = idleSince {
            let waited = t - since
            // v2.2.9（追加单 P1）：原来 2 秒打一条就静默 74 秒。改成超 5 秒后每 5 秒一条，
            // 并标明「在等探测 / 在等降级 / 在等车机」，让长时间空窗在日志里看得见。
            if waited >= 5, t >= idleNextWarnAt {
                idleWarned = true
                idleNextWarnAt = t + 5
                let paused = server?.isDiscoveryPaused ?? false
                let escalated = server?.isEscalated ?? false
                let targets = server?.lastProbeTargetsPublic ?? []
                let hasLoopback = targets.contains(where: CarLifeDiscoveryPlan.isLoopbackOrUnspecified)
                let valid = !targets.isEmpty && !hasLoopback
                let where_: String
                if paused {
                    where_ = "discovery 被暂停，未发探测包，在等我们自己恢复探测"
                } else if escalated {
                    where_ = "单目标连续失败已降级为网段扫描，在等降级扫描命中或车机主动回连"
                } else if valid {
                    where_ = "探测已发出（\(targets.count) 个目标 \(targets.prefix(3).joined(separator: ","))），在等车机回连"
                } else {
                    where_ = "目标池无效 count=\(targets.count) has_loopback=\(hasLoopback)，没发出有效探测"
                }
                log("listening_idle peer=- seconds=\(String(format: "%.1f", waited)) escalated=\(escalated) still=\(where_)")
            }
        } else {
            idleSince = t
            idleNextWarnAt = t + 5
        }
    }

    private func beat() {
        let uptime = Int(ProcessInfo.processInfo.systemUptime)
        let peer = status.peer ?? "-"
        let bg = UIApplication.shared.applicationState == .background ? "background" : "foreground"
        let line = "heartbeat uptime=\(uptime)s state=\(status.state) peer=\(peer) "
            + "frames=\(carPlay.frames) memWarn=\(memoryWarningCount) app=\(bg) "
            + "real_gap_ms=\(firstMediaAt > 0 ? Int((ProcessInfo.processInfo.systemUptime - firstMediaAt) * 1000) : -1)"
        log(line)
        // v2.2.9（P0-3 新 b）：102 SETUP 后首包 >2s 未到就补键并催关键帧，别等 27s / 5s。
        if isRunning, audioRoute.usesCarLifeAudio, videoSetupAt > 0, firstMediaAt < videoSetupAt,
           !firstMediaAudioNudged {
            let sinceSetup = ProcessInfo.processInfo.systemUptime - videoSetupAt
            if sinceSetup > 2.0 {
                firstMediaAudioNudged = true
                log("first_media_audio_late sinceSetup=\(Int(sinceSetup * 1000))ms 102 首包超 2s 未到，立即补键并催关键帧（2s 只是「催」的触发线，不是验收线；验收见 first_media_audio_gap 的责任分段）")
                tryAutoPlayMusic(reason: "first_media_late")
                carPlay.requestKeyFrame()
            }
        }
        // v2.2.6（用户收口单 P0-2 health 兜底）：连上很久还没收到过 102 真实音频包、
        // 或者收到过但已经断了很久，就主动补播放键把音乐拉回来 —— 别等 10.7 秒才出声。
        if isRunning, audioRoute.usesCarLifeAudio, lastNowPlayingStatus != 1 {
            let silence: Double = firstMediaAt > 0
                ? ProcessInfo.processInfo.systemUptime - firstMediaAt
                : (videoSetupAt > 0 ? ProcessInfo.processInfo.systemUptime - videoSetupAt : 0)
            // v2.2.9（追加单 P0-2a）：车机层没连上 / 102 流不存在时，补键与 route_reset 全是空操作，
            // 还会释放会话级常驻热栈（与「语音一次过」补丁直接冲突）。
            // 这里只打一条「等待车机连接」，不发键、不 route_reset、不释放热栈。
            if videoTransport == nil || videoSetupAt <= 0 {
                if !healthWaitingLogged {
                    healthWaitingLogged = true
                    log("background_health_waiting peer=- 车机 7 通道未建立 / 102 流不存在，不补键、不做 route_reset、不释放常驻热栈（只等待车机连接）")
                }
            } else if silence > 10, ProcessInfo.processInfo.systemUptime - lastHealthPlayAt > 30 {
                // 同源 30 秒最小间隔：原来每 15 秒心跳都发一次，一轮 74 秒发了 5 次（sent=4~8）。
                lastHealthPlayAt = ProcessInfo.processInfo.systemUptime
                healthWaitingLogged = false
                log("background_health_silence real=0 持续 \(Int(silence))s，102 已建但无真实包，补播放键拉回音乐")
                // v2.2.9（追加单 P0-2c）：只把路由交回 CarAudio，不 setCategory、不释放常驻热栈。
                BackgroundKeepAlive.restoreAllAfterCapture()
                log("health_silence_route_reset 路由交回 CarAudio（常驻热栈保持，不释放）")
                tryAutoPlayMusic(reason: "health_silence")
            }
        }
        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? line.write(to: dir.appendingPathComponent("CarMixLastState.txt"),
                            atomically: true, encoding: .utf8)
        }
    }

    private func scheduleAppearanceTick() {        appearanceTimer?.invalidate()
        guard carPlayAppearance == "auto" else { appearanceTimer = nil; return }
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self, self.carPlayAppearance == "auto" else { return }
            self.applyCarPlayAppearance()
        }
        appearanceTimer = timer
    }

    var carPlayAppearanceTitle: String {
        switch carPlayAppearance {
        case "dark": return "深色"
        case "light": return "浅色"
        case "auto": return "自动"
        default: return "跟随系统"
        }
    }

    func prepare() {

        if !launchMarked { launchMarked = true; log("app_launch") }
        foreground = true
        // A Shortcut that cold-launched the app left its command in UserDefaults before the
        // views existed; consume it once here so it is not replayed on the next foreground.
        if let pending = CarLifePendingProjectionCommand.take() {
            log("projection_pending_consumed command=\(pending.rawValue)")
            handleProjectionRequest(pending, source: "intent")
        }
        refreshNetwork()
        // v2.0.5r25：按当前网络自动选中预设（用户要「打开软件看连的是哪个预设 wifi 就自动接上」）。
        // 读不到 SSID，就用网关 + 本机 IP 前三段当指纹认网。
        autoMatchWiFiProfile()
        wifiPath.start()
        carPlay.resume()
        // v2.0.6r3：回前台、车机不在桌面时，把进后台起的那条静音音轨收掉（画面里只留一套音频对象）。
        carPlay.releaseBackgroundTrackOnForeground(carUIHold: carUIHold)
        applyPreviewPolicy()
        if uiTimer == nil {
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshLiveNumbers() }
            }
            RunLoop.main.add(timer, forMode: .common)
            uiTimer = timer
        }
        // 回前台：上次在投屏、现在链路是断的，就自动接回来。
        // 退后台被系统收走 socket 之后，就靠这里把会话拉回来，用户不用去车机上重新点 CarLife。
        if prepared, autoResumeLastSession, lastSessionWasLive, !userStopped,
           !isRunning, hasSavedWiFiProfile {
            log("foreground_resume_last_session source_ready=\(carPlay.isReady) active=\(carPlay.isActive)")
            startProjection(trigger: .launch)
        }
        guard !prepared else { return }
        prepared = true
        if autoStart { start() }
        let resumeLast = autoResumeLastSession && lastSessionWasLive && !userStopped
        if resumeLast {
            log("auto_resume_last_session 上次是在投屏中被挂起/杀掉，冷启动直接恢复")
            startProjection(trigger: .launch)
        } else if CarLifeLaunchPolicy.shouldAutoStartOnLaunch(
            enabled: autoStartOnLaunch,
            alreadyRunning: isRunning,
            hasSavedWiFi: hasSavedWiFiProfile
        ) {
            log("auto_projection_launch enabled=true")
            startProjection(trigger: .launch)
        } else if CarLifeLaunchPolicy.shouldAutoStartOnAccessory(
            enabled: autoStartOnAccessory,
            alreadyRunning: isRunning,
            hasSavedWiFi: hasSavedWiFiProfile,
            matchedProtocols: connectedAccessoryProtocols
        ) {
            log("auto_projection_accessory_scan matched=true")
            startProjection(trigger: .accessory)
        }
        // v2.2.6（用户收口单）：冷启动这条路径也要判一次 Wi-Fi 档案命中 ——
        // 上面那次 autoMatchWiFiProfile 跑的时候 prepared 还是 false，会被 not_prepared 拦掉。
        // 异步一拍再判，若上面的启动链已经起了，isRunning 会自然抑制。
        DispatchQueue.main.async { [weak self] in self?.autoMatchWiFiProfile() }
    }

    /// v2.3.4（补充单 P0-2）：当前网络拓扑。
    /// iPhone 自己开个人热点时，本机地址固定在 172.20.10.x、网关 172.20.10.1，
    /// 和 CMCC-4444 那种 192.168.x 完全不是一套；也不能拿 192.168.1 的档案去套。
    var isHotspotTopology: Bool {
        if localAddress.hasPrefix("172.20.10.") { return true }
        return addresses.contains { $0.name.hasPrefix("bridge") || $0.name.hasPrefix("ap") }
    }
    var topologyKind: String { isHotspotTopology ? "hotspot" : "wifi" }

    /// 本机 IP 的前三段，例如 192.168.1。
    private var localPrefix: String {
        let parts = localAddress.split(separator: ".")
        guard parts.count == 4 else { return "" }
        return parts.prefix(3).joined(separator: ".")
    }
    /// 用「当前网关 + 本机网段」认网络，自动选中对应预设；选中后自动投屏那套逻辑接管。
    /// v2.2.8（最终清单 P0-2a）：当前选中档案里记着的车机 IP（这条网络下上次连上过的）。
    private var savedWiFiPeer: String? {
        let profiles = wifiStore.profiles
        if let id = selectedWiFiProfileID,
           let profile = profiles.first(where: { $0.id == id }),
           let peer = profile.peer, !peer.isEmpty { return peer }
        return profiles.compactMap(\.peer).first { !$0.isEmpty }
    }

    /// v2.2.9（追加单 P0-1a）：档案里记着的网关，供探测降级时先做小范围扫描。
    private var savedWiFiGateway: String? {
        let profiles = wifiStore.profiles
        if let id = selectedWiFiProfileID,
           let profile = profiles.first(where: { $0.id == id }),
           let saved = profile.gateway, !saved.isEmpty { return saved }
        return profiles.compactMap(\.gateway).first { !$0.isEmpty }
    }

    /// v2.2.7（用户修正单 P0-3）：网关暂缺时用已存档案的 gateway 推导，
    /// 目标池才有网段可扫；不许在网关缺失时退化成回环。
    private var effectiveGatewayAddress: String {
        let direct = gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !direct.isEmpty { return direct }
        let profiles = wifiStore.profiles
        if let id = selectedWiFiProfileID,
           let profile = profiles.first(where: { $0.id == id }),
           let saved = profile.gateway, !saved.isEmpty { return saved }
        return profiles.compactMap(\.gateway).first { !$0.isEmpty } ?? ""
    }

    private func autoMatchWiFiProfile() {
        let gateway = gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        // v2.3.4（补充单 P0-3 可观测）：先认拓扑，再认档案，最后才校验网段。
        let kind = topologyKind
        let iface = addresses.first { $0.address == localAddress }?.name ?? "-"
        log("network_identify topology=\(kind) gateway=\(gateway.isEmpty ? "unknown" : gateway) prefix=\(localPrefix) iface=\(iface) address=\(localAddress.isEmpty ? "none" : localAddress)")
        guard !gateway.isEmpty else { return }
        // v2.2.7（用户追加单 P0-3）：冷启动 / 刚重开时 SSID 与指纹都还没齐，
        // gateway+prefix 匹配不到就直接判 none，自动起永远不触发（02:53:34 就是这样）。
        // 允许按「当前选中档案 → 上次 SSID 的档案 → 唯一档案」降级命中，同一条触发链。
        var match = wifiStore.match(gateway: gateway, prefix: localPrefix, kind: kind)
        // v2.3.4（补充单 P0-2）：热点是单独一种档案，第一次遇到就建一条，之后按网段复用。
        if match == nil, kind == "hotspot" {
            if let created = wifiStore.ensureHotspotProfile(gateway: gateway, prefix: localPrefix) {
                wifiProfiles = wifiStore.profiles
                match = created
                log("hotspot_profile_created ssid=\(created.ssid) gateway=\(gateway) prefix=\(localPrefix) 已为 iPhone 个人热点单独建档")
            }
        }
        if match == nil, kind != "hotspot" {
            let profiles = wifiStore.profiles
            let bySelected = selectedWiFiProfileID.flatMap { id in profiles.first { $0.id == id } }
            let bySSID = hotspotSSID.isEmpty ? nil : profiles.first { $0.ssid == hotspotSSID }
            let only = profiles.count == 1 ? profiles.first : nil
            if let picked = bySelected ?? bySSID ?? only, (picked.kind ?? "wifi") == kind {
                match = picked
                log("wifi_profile_auto_match fallback_gateway ssid=\(picked.ssid) gateway=\(gateway) prefix=\(localPrefix) profiles=\(profiles.count) 按档案降级命中")
            }
        }
        guard let match else {
            log("wifi_profile_auto_match none gateway=\(gateway) prefix=\(localPrefix) topology=\(kind) profiles=\(wifiStore.profiles.count) 无可用降级档案")
            return
        }
        // v2.3.4（补充单 P0-3）：档案类型 + 同网段校验，两种拓扑走同一套门控。
        let samePrefix = !localPrefix.isEmpty && match.localPrefix == localPrefix
        let sameGateway = !gateway.isEmpty && match.gateway == gateway
        log("profile_type kind=\(match.kind ?? "wifi") ssid=\(match.ssid)")
        log("subnet_check result=\(sameGateway || samePrefix ? "same" : "diff") profile_gateway=\(match.gateway ?? "-") current_gateway=\(gateway) profile_prefix=\(match.localPrefix ?? "-") current_prefix=\(localPrefix)")
        if selectedWiFiProfileID == match.id {
            log("wifi_profile_auto_match hit_current ssid=\(match.ssid) gateway=\(gateway)")
            // v2.2.6（用户收口单）：三元组命中的这一刻就是触发源，不再只用来「事后校验」。
            triggerWiFiAutoStart(ssid: match.ssid)
            return
        }
        let password = (try? WiFiCredentials.password(for: match.ssid)) ?? ""
        guard wifiStore.select(match.id) else { return }
        selectedWiFiProfileID = match.id
        hotspotSSID = match.ssid
        hotspotPassword = password
        sourceChannel = String(match.channel)
        if (match.kind ?? "wifi") == "hotspot" {
            log("hotspot_profile_selected ssid=\(match.ssid) channel=\(match.channel) 热点模式不报加入 Wi-Fi，信道只作占位")
        }
        wifiProfileError = false
        wifiProfileStatus = "已按当前网络自动选中「\(match.ssid)」"
        log("wifi_profile_auto_match selected ssid=\(match.ssid) gateway=\(gateway) prefix=\(localPrefix) has_password=\(!password.isEmpty)")
        // 刚选中档案也算命中，同样允许自动起（冷启动换网这条路径）。
        triggerWiFiAutoStart(ssid: match.ssid)
    }
    /// v2.3.2：「车机」页里可以选连接过的车机。去重、最新在前、最多 6 条。
    private func rememberPeerInHistory(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CarLifeLocalRouting.isPrivateIPv4(trimmed),
              !CarLifeDiscoveryPlan.isLoopbackOrUnspecified(trimmed) else { return }
        guard peerHistory.first != trimmed else { return }
        var next = peerHistory.filter { $0 != trimmed }
        next.insert(trimmed, at: 0)
        if next.count > 6 { next = Array(next.prefix(6)) }
        peerHistory = next
        defaults.set(next, forKey: peerHistoryKey)
        log("peer_history_added value=\(trimmed) count=\(next.count)")
    }

    /// v2.3.1（用户 20:50 需求）：把上次连接里真正播放过的来源留档，供「上次连接的声音」页展示。
    /// 只在来源有内容时记；空下发（暂停/清空）不覆盖已有记录，否则上次播放的东西会被抹掉。
    private func rememberLastSound(_ state: IAP2NowPlayingState) {
        let app = state.app.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = state.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !(app.isEmpty && title.isEmpty && artist.isEmpty) else { return }
        var record = lastSound ?? CarLifeLastSound()
        let changed = record.app != app || record.title != title || record.artist != artist
        if !app.isEmpty { record.app = app }
        if !title.isEmpty { record.title = title }
        if !artist.isEmpty { record.artist = artist }
        record.at = Date()
        lastSound = record
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: lastSoundKey) }
        if changed { log("last_sound_remembered app=\(record.app) title=\(record.title) artist=\(record.artist)") }
    }

    /// v2.3.1：「上次连接的声音」页的清除按钮。
    func clearLastSound() {
        lastSound = nil
        defaults.removeObject(forKey: lastSoundKey)
        log("last_sound_cleared 用户清除了上次连接的声音记录")
    }

    /// v2.3.0：把用过的网关记进历史（首页可见、可删）。只收私有局域网 IPv4，去重、最新在前、最多 6 条。
    private func rememberGatewayInHistory(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CarLifeLocalRouting.isPrivateIPv4(trimmed),
              !CarLifeDiscoveryPlan.isLoopbackOrUnspecified(trimmed) else { return }
        var next = gatewayHistory.filter { $0 != trimmed }
        guard next.first != trimmed else { return }
        next.insert(trimmed, at: 0)
        if next.count > Self.gatewayHistoryLimit { next = Array(next.prefix(Self.gatewayHistoryLimit)) }
        guard next != gatewayHistory else { return }
        gatewayHistory = next
        defaults.set(next, forKey: gatewayHistoryKey)
        log("gateway_history_added value=\(trimmed) count=\(next.count)")
    }

    /// v2.3.0：用户在首页删掉一条历史网关。只删这条记录，不动当前实际网络、也不断开连接；
    /// 但档案里记着的同值网关一并清掉，免得探测降级时还拿它兜底。
    func forgetGatewayHistory(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let next = gatewayHistory.filter { $0 != trimmed }
        guard next != gatewayHistory else { return }
        gatewayHistory = next
        defaults.set(next, forKey: gatewayHistoryKey)
        let cleared = wifiStore.forgetGateway(trimmed)
        wifiProfiles = wifiStore.profiles
        log("gateway_history_removed value=\(trimmed) profiles_cleared=\(cleared) 只删这条记录，不影响当前连接")
    }

    /// 记下当前选中预设对应的网络指纹，下次靠它认网。
    private func rememberNetworkFingerprint() {
        guard let id = selectedWiFiProfileID else { return }
        let gateway = gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gateway.isEmpty else { return }
        wifiStore.learnNetwork(id: id, gateway: gateway, prefix: localPrefix)
        rememberGatewayInHistory(gateway)
        // v2.2.8（最终清单 P0-2a）：这台车机的 IP 也记进档案。冷启动时 lastPeer 可能被清过，
        // 档案里的 peer 还在，就能一发单目标探测直接戳到车机。
        if let known = status.peer, !known.isEmpty {
            wifiStore.learnPeer(id: id, peer: known)
            log("wifi_profile_peer saved ssid=\(hotspotSSID) peer=\(known)")
        }
        wifiProfiles = wifiStore.profiles
        log("wifi_profile_fingerprint saved ssid=\(hotspotSSID) gateway=\(gateway) prefix=\(localPrefix)")
    }

    func refreshNetwork() {
        addresses = CarLifeDiscovery.interfaceAddresses()
        // Do not label 127.0.0.1, cellular or a tunnel as the phone's Wi-Fi address.
        localAddress = addresses.first { $0.name == "en0" && !$0.address.hasPrefix("169.254") }?.address
            ?? addresses.first { Self.isUsableInterface($0.name, $0.address) }?.address
            ?? ""
    }

    func selectMode(_ mode: CarLifeConnectionMode) {
        guard mode != selectedMode else { return }
        // Rapid switching used to stop and restart the transport back to back, which left the
        // head unit no window to complete a handshake. A minimum gap keeps a hand that taps
        // through the segmented control from tearing down a link that is still settling.
        guard now() - lastModeChangeAt >= ProbeModel.modeChangeCooldown else {
            log("mode_change_ignored mode=\(mode.rawValue) reason=cooldown")
            return
        }
        lastModeChangeAt = now()
        let restart = isRunning
        stop(fromInternal: true)
        selection.select(mode)
        defaults.set(mode.rawValue, forKey: "connectionMode")
        log("mode_selected=\(mode.rawValue)")
        // 无线和有线各有一套缓冲值，换模式就把新的一套交给音频桥。
        applyAudioBufferTarget()
        if restart { start() }
    }

    func start() {
        startAudioRouteGuard()
        startListeningWatch()
        applyAudioBufferTarget()
        guard !isRunning else { return }
        returnedToCarUI = false
        if selectedMode == .wired { wiredNoAccessoryFallback = false }
        // 用户主动「开始」= 退出保持推送状态，之后真掉线就照常自救。
        carUIHold = false
        guard carPlay.isReady else {
            phaseTitle = "请先启动本机 CarPlay 并确认预览画面"
            log("carlife_start_waiting_real_carplay_source")
            return
        }
        receiverFeatures = []; receivedKeys = 0; routedKeys = 0
        let mode = selectedMode
        let generation = selection.start()
        status = CarLifeStatus(state: .listening)
        startListeningWatch()
        phaseTitle = mode == .wired ? "等待配件通信授权" : "等待车机回连"
        negotiated = "未协商"
        telemetry.start()
        stats = telemetry.snapshot()
        // Wired mode needs one observer per transport: the accessory stream and the USB
        // tethering listeners both answer the same head unit, and each event must be attributed.
        let accessoryObserver = ProbeTransportObserver(origin: .wired) { [weak self] event in
            Task { @MainActor in
                guard let self, self.selection.accepts(mode: mode, generation: generation) else { return }
                self.handle(event, from: .wired)
            }
        }
        let listenerObserver = ProbeTransportObserver(origin: .wireless) { [weak self] event in
            Task { @MainActor in
                guard let self, self.selection.accepts(mode: mode, generation: generation) else { return }
                self.handle(event, from: .wireless)
            }
        }
        self.observer = mode == .wired ? accessoryObserver : listenerObserver
        self.listenerObserver = mode == .wired ? listenerObserver : nil
        connectionStartedAt = ProcessInfo.processInfo.systemUptime
        log("connection_started mode=\(mode.rawValue) generation=\(generation)")
        do {
            switch mode {
            case .wired:
                // The Baidu vehicle app reaches an iPhone over USB by listening on UDP 7999 for
                // the one-byte probe and then dialling the phone's TCP ports (`IphoneUsbTethering`).
                // The accessory session alone never receives that dial, so wired mode now runs the
                // CarLife listeners over the USB tethering link as well and keeps the accessory
                // session for the head units that use the ExternalAccessory stream instead.
                // The two transports are independent. A listener that cannot bind — another
                // CarLife app already holds 7240 — used to throw out of this `do` block, and the
                // catch called stop(), which tore down the accessory session too. The accessory
                // session is the transport the Honda head unit actually answers, so it must
                // start regardless of whether the tethering listeners could bind.
                let link = CarLifeWiredLink(audioRoute: audioRoute)
                link.preferredOutput = outputWidthOverride > 0 && outputHeightOverride > 0
                    ? (outputWidthOverride, outputHeightOverride) : nil
                link.preferPortrait = displayOrientationIsPortrait
                link.desiredLandscape = renderCanvasIsLandscape
                link.forcedOrientation = huOrientationMode
                link.preferredFPS = outputFrameCap
                link.delegate = accessoryObserver
                link.onNoAccessory = { [weak self] elapsed in
                    Task { @MainActor in self?.handleWiredNoAccessory(elapsed: elapsed) }
                }
                wired = link
                carPlay.audioBridge.setSink { [weak link] lane, bytes, stamp in
                    link?.sendPCM(lane, data: bytes, timestamp: stamp)
                }
                link.setNavigationActive(forwardNavigation && RouteGuidanceBridge.navigationIsActive(from: carPlay.routeState))
                link.start()
                if audioRoute.usesCarLifeAudio {
                    discovery = "USB PCM 使用配件通道，等待车机握手"
                    startNavigationForwarding(); applyIdleTimer(); return
                }
                if strictWiredOnly {
                    refreshNetwork()
                    discovery = "有线：仅 USB 配件会话（未开 Wi-Fi 监听）"
                    startNavigationForwarding(); applyIdleTimer()
                    log("wired_strict_only accessory_session_only=true")
                    return
                }
                var listenerNote = ""
                do {
                    var config = CarLifeConfig()
                    config.connectType = 2
                    config.preferredOutputWidth = outputWidthOverride > 0 ? outputWidthOverride : nil
                    config.preferredOutputHeight = outputHeightOverride > 0 ? outputHeightOverride : nil
                    config.preferPortrait = displayOrientationIsPortrait
                    config.desiredLandscape = renderCanvasIsLandscape
                    config.forcedOrientation = huOrientationMode
                    config.forcedFPS = outputFrameCap
                    config.fps = outputFrameCap > 0 ? outputFrameCap : config.fps
                    #if DEBUG
                    config.forceNativeV2 = forceNativeV2
                    #endif
                    config.configureDiscovery(automatic: automaticDiscovery,
                                              savedAddress: targetAddress.trimmingCharacters(in: .whitespacesAndNewlines),
                                              gateway: gatewayAddress)
                    let server = try CarLifeServer(config: config)
                    server.delegate = listenerObserver
                    self.server = server
                    try server.start()
                    applyExperimentalBootstrapIfNeeded(server, mode: "wired")
                } catch {
                    self.server?.delegate = nil
                    self.server?.stop()
                    self.server = nil
                    listenerNote = "；USB 共享网络监听未启动（\(error)），仅使用配件会话"
                    log("wired_listener_unavailable error=\(error) accessory_session=kept")
                }
                refreshNetwork()
                discovery = "有线：USB 配件会话 + 共享网络监听，无需填写 IP" + listenerNote
            case .wireless:
                var config = CarLifeConfig()
                config.preferredOutputWidth = outputWidthOverride > 0 ? outputWidthOverride : nil
                config.preferredOutputHeight = outputHeightOverride > 0 ? outputHeightOverride : nil
                config.preferPortrait = displayOrientationIsPortrait
                config.desiredLandscape = renderCanvasIsLandscape
                config.forcedOrientation = huOrientationMode
                config.forcedFPS = outputFrameCap
                config.fps = outputFrameCap > 0 ? outputFrameCap : config.fps
                #if DEBUG
                config.forceNativeV2 = forceNativeV2
                #endif
                let target = targetAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                if !automaticDiscovery, !CarLifeLocalRouting.isPrivateIPv4(target) {
                    stop(fromInternal: true)
                    phaseTitle = "请输入有效的局域网 IPv4 地址，或打开自动寻找车机"
                    return
                }
                // 随画面传输要在无线下也出声：车机 7 条 TCP 通道的第 3 条就是音频道。
                config.usbAudioEnabled = audioRoute.usesCarLifeAudio
                // v2.3.5（P1-1）：effectiveGatewayAddress 是非可选 String，空串会被当成
                // 「网关已知但为空」，Discovery 的 viablePeerHint 直接把它丢掉，
                // 于是 discovery_probe / target_pool_validation 全打 gateway=unknown。
                let startupGateway: String? = effectiveGatewayAddress.isEmpty ? nil : effectiveGatewayAddress
                config.configureDiscovery(automatic: automaticDiscovery, savedAddress: target, gateway: startupGateway)
                let server = try CarLifeServer(config: config)
                server.delegate = listenerObserver
                self.server = server
                // v2.3.5（P1-1）：启动瞬间网关已知就先喂进去；档案里记过的网关留作兜底。
                if let startupGateway { server.updateGateway(startupGateway) }
                if server.fallbackGateway?.isEmpty ?? true {
                    server.fallbackGateway = startupGateway ?? savedWiFiGateway
                }
                // v2.2.8（最终清单 P0-2a）：先把上轮车机 IP（持久化 lastPeer / 档案 peer）
                // 塞进去当单目标，第一轮探测就打车机，别从 253 个地址里排队找。
                var primedPeer = UserDefaults.standard.string(forKey: "carmix.lastPeer") ?? savedWiFiPeer
                // v2.3.4（补充单 P0-3）：peer 动态取，不写死。热点拓扑下上次记的 192.168.x 车机
                // 一定不在当前网段，先打它只会白等；这种情况直接交给网关+网段发现。
                if let value = primedPeer, !value.isEmpty {
                    let peerPrefix = value.split(separator: ".").prefix(3).joined(separator: ".")
                    let prefixChanged = isHotspotTopology && !localPrefix.isEmpty && peerPrefix != localPrefix
                    if prefixChanged {
                        log("peer_primed_skipped reason=subnet_mismatch peer=\(value) topology=\(topologyKind) current_prefix=\(localPrefix) 上次车机不在当前网段，改走网段发现")
                        primedPeer = nil
                    }
                }
                server.primePreferredPeer(primedPeer)
                if let primedPeer, !primedPeer.isEmpty {
                    log("peer_source=primed peer=\(primedPeer) topology=\(topologyKind) gateway=\(gatewayAddress.isEmpty ? "unknown" : gatewayAddress) 冷启动先按单目标探测")
                } else {
                    log("peer_source=discovery topology=\(topologyKind) gateway=\(gatewayAddress.isEmpty ? "unknown" : gatewayAddress) 无可用单目标，直接按网段发现")
                }
                // v2.2.9（追加单 P0-1a）：档案里记过的网关也一起喂进去。本轮实测 11:35:19 才拿到
                // 网关，之前 30 秒里一降级就只能整段扫 253；有档案网关就先做「网关+网段」小范围扫描。
                if server.fallbackGateway?.isEmpty ?? true { server.fallbackGateway = savedWiFiGateway }
                if audioRoute.usesCarLifeAudio {
                    carPlay.audioBridge.setSink { [weak server] lane, bytes, stamp in
                        server?.sendPCM(lane, data: bytes, timestamp: stamp)
                    }
                }
                // v2.2.9（追加单 P0-1b）：单目标探测失败降级时，重新 advertise 一遍配件服务，
                // 让车机侧有机会重新发现并建 7 通道，不再干等它周期性回连。
                server.onDiscoveryEscalated = { [weak self] in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.carPlay.refreshAdvertisementAfterDiscoveryFailure()
                        self.log("discovery_escalated_readvertise 已重新广播 CarPlay 配件服务，等车机重建 7 通道")
                    }
                }
                try server.start()
                applyExperimentalBootstrapIfNeeded(server, mode: "wireless")
                refreshNetwork()
                discovery = config.targetAddress.map { "手动单播 \($0)" } ?? "自动寻找车机，无需填写 IP"
            }
            startNavigationForwarding()
            applyIdleTimer()
        } catch {
            stop(fromInternal: true)
            status = CarLifeStatus(state: .failed, reason: "启动失败：\(error)")
            log("start_failed mode=\(mode.rawValue) error=\(error)")
        }
    }

    // MARK: - CarMix 加的：断连自动回连 + 恢复上一次会话

    /// 实验性「提高闪退重连后的稳定性」。
    /// 只在总开关 + 子开关都开、且上次是异常退出时生效：
    /// 用已经落盘的车机 / 网关立刻补一轮单目标探测（不等 gateway 事件、不等 2 秒周期），
    /// 并把自动回连直接打开，省掉用户再点一次「开始」。
    /// 不做的事：不改探测优先级、不新增 session_closed、不重建热栈、不动 1920x720 直通。
    private func applyExperimentalBootstrapIfNeeded(_ server: CarLifeServer, mode: String) {
        guard experimentalEnabled, crashResilientReconnect else { return }
        guard lastExitWasAbnormal else {
            log("exp_crash_resilient_skip mode=\(mode) 上次是正常停止，不做额外动作")
            return
        }
        connectWhenReady = true
        server.resumeDiscovery(reason: "exp_crash_resilient")
        server.pokeDiscovery(reason: "exp_crash_resilient")
        log("exp_crash_resilient_applied mode=\(mode) peer=\(UserDefaults.standard.string(forKey: "carmix.lastPeer") ?? "-") gateway=\(savedWiFiGateway ?? "-") 已按落盘目标立刻补探测并打开自动回连")
    }

    /// 会话真正跑到 streaming 才算"上一次是活的"，供回前台/冷启动恢复判断。
    private func markSessionLive() {
        lastSessionWasLive = true
        defaults.set(true, forKey: "carmix.lastSessionWasLive")
        defaults.set(true, forKey: "carmix.sessionAliveNow")
        autoReconnectAttempts = 0
        cancelAutoReconnect()
        // v2.3.6（P0-A）：会话活了就别再走 5 秒 hold 恢复。
        cancelHoldTimeout()
    }

    /// 用户自己点的停止：明确清掉"上次是活的"，别再自动恢复。
    /// v2.4.2（用户单：手动断开=输出全停）：这里必须一步到位把**输出侧**也停掉。
    /// 2.4.1 及以前 stopByUser 只调 stop()，stop() 里只 stopVideo()（停编码桥），
    /// 本机 CarPlay 接收端、解码、PCM 灌、后台音轨、画中画全都还活着 →
    /// 用户在首页点了「停止」，日志里 `音频解码 #N`、`usb_pcm_frames`、`[diag][audio] 1s` 继续刷，
    /// 体感就是「点了断开没断干净」。
    /// 注意：只处理「用户主动点停止」这一条路；车机自己掉线 / 网络抖动走的是 stop(fromInternal:)
    /// 与自动回连，那边的"保源等恢复"语义一点不动。
    func stopByUser() {
        userStopped = true
        lastSessionWasLive = false
        defaults.set(false, forKey: "carmix.lastSessionWasLive")
        defaults.set(false, forKey: "carmix.sessionAliveNow")
        cancelAutoReconnect()
        log("session_stopped_by_user")
        stopLocalCarPlay()
        log("manual_stop_outputs_halted carplay_active=\(carPlay.isActive) ready=\(carPlay.isReady) running=\(isRunning) hold=\(carUIHold) returnedToCarUI=\(returnedToCarUI) 手动断开：画面/解码/编码/PCM/音轨已全部停")
    }

    private func cancelAutoReconnect() {
        autoReconnectTimer?.invalidate()
        autoReconnectTimer = nil
    }

    /// 车机掉线后开始自救。失败不报错，四轮结束就把话说明白让用户去车机上点一下。
    private func armAutoReconnect(reason: String) {
        guard autoReconnect, !userStopped, connectWhenReady || lastSessionWasLive else { return }
        guard autoReconnectTimer == nil else { return }
        autoReconnectAttempts = 0
        log("auto_reconnect_armed reason=\(reason) source_ready=\(carPlay.isReady) running=\(isRunning)")
        server?.pokeDiscovery(reason: reason)
        scheduleAutoReconnectTick()
    }

    private func scheduleAutoReconnectTick() {
        // v2.0.5：第一次回连间隔可在「更多声音与车机」里调（默认 0.8 秒）。
        let userDelay = UserDefaults.standard.double(forKey: "carmix.reconnect.delay")
        let delays: [Double] = [userDelay > 0 ? userDelay : 0.8, 2.2, 5, 9]
        let index = min(autoReconnectAttempts, delays.count - 1)
        autoReconnectTimer?.invalidate()
        let timer = Timer(timeInterval: delays[index], repeats: false) { [weak self] _ in
            Task { @MainActor in self?.autoReconnectTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoReconnectTimer = timer
    }

    private func autoReconnectTick() {
        autoReconnectTimer = nil
        guard autoReconnect, !userStopped, connectWhenReady || lastSessionWasLive else { return }
        if status.state == .streaming || videoTransport != nil {
            log("auto_reconnect_done attempts=\(autoReconnectAttempts) state=\(status.state)")
            autoReconnectAttempts = 0
            return
        }
        autoReconnectAttempts += 1
        if autoReconnectAttempts > 4 {
            log("auto_reconnect_give_up 四轮都没连回车机")
            phaseTitle = "车机没连回来：请在车机上点一下 CarLife 图标"
            return
        }
        if autoReconnectAttempts <= 2 {
            // 前两轮链路本身还活着，只是车机没发现我们：重新广播一轮探测包即可。
            server?.pokeDiscovery(reason: "auto_\(autoReconnectAttempts)")
            log("auto_reconnect_poke round=\(autoReconnectAttempts)")
        } else if carPlay.isReady {
            // 后两轮说明监听或会话已经废了，重建一次链路。本机 CarPlay 源不动，画面一回来就接着推。
            log("auto_reconnect_rebuild round=\(autoReconnectAttempts)")
            rebuildTransportKeepingSource()
        } else {
            // 连 CarPlay 源都没了（后台被系统收走）：先把它拉起来，链路会在 ready 后自己起。
            log("auto_reconnect_source_restart round=\(autoReconnectAttempts)")
            carPlay.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.autoReconnect, !self.userStopped else { return }
                self.startLocalCarPlay()
            }
        }
        scheduleAutoReconnectTick()
    }

    /// v2.3.5（P0-4）：有线模式扫不到配件，15 秒就自动回无线主链。
    /// 02:32:04 / 02:32:19 / 02:32:36 三次 wired_scan count=0，状态机仍在 listening，
    /// 探测池空、video_epoch 每 2~3 秒涨一次（1→64）、memWarn=1 一直挂着。
    /// 这是用户体感「点了开始没反应」的真正原因，与实验开关无关（实验开关只跑本地回环测速）。
    private func handleWiredNoAccessory(elapsed: Double) {
        guard selectedMode == .wired, isRunning, !wiredNoAccessoryFallback else { return }
        guard elapsed >= 15 else { return }
        wiredNoAccessoryFallback = true
        log("wired_no_accessory_fallback elapsed=\(Int(elapsed))s 有线扫不到配件，自动切回无线主链（count=0 不空转）")
        // 程序自己切，不受「手点冷却」约束：冷却防的是连续手点，不是防自救。
        lastModeChangeAt = 0
        selectMode(.wireless)
        log("wired_fallback_done mode=wireless")
    }

    /// 只重建车机链路，不动本机 CarPlay 源：会话参数（分辨率、帧率、音频、导航订阅）由重新握手带回。
    private func rebuildTransportKeepingSource() {
        let keepConnecting = connectWhenReady || lastSessionWasLive
        stop(fromInternal: true)
        connectWhenReady = keepConnecting
        start()
    }

    /// v2.1.7：给 CarLifeDiag 的 102 看门狗用。只重建车机链路，不动本机 CarPlay 源。
    func rebuildMediaStreamFromDiag() {
        guard !userStopped else {
            log("diag_rebuild_skipped user_stopped=true")
            return
        }
        // v2.1.9：语音流 100 正在采麦时绝不重建整条链路 —— 重建会把刚起的麦克风和
        // 配件路由一起拆掉，用户表现就是「说着说着没声了/画面黑一下」。
        if CarPlayAudio.voiceCapturingNow {
            log("diag_rebuild_skipped 语音采集进行中，不重建链路")
            return
        }
        // v2.4.0（P0-3）：保持态 / 点回窗口内不拆链路。
        // 2.3.10 里 102 看门狗会在点回后 8 秒拆整条 7 通道（xingge 8.log 06:49:50 / 06:49:56
        // 两轮），而那时缓存 IDR 还新鲜、会话也刚回，拆了反而把用户送去 37 秒干等。
        if returnedToCarUI || Date() < carUIReenterGraceUntil {
            log("diag_rebuild_skipped 保持态/点回窗口内不拆链路 returnedToCarUI=\(returnedToCarUI) graceRemainMs=\(Int(carUIReenterGraceUntil.timeIntervalSinceNow * 1000))")
            return
        }
        log("diag_rebuild 102 看门狗触发：重建车机链路（保 CarPlay 源）")
        rebuildTransportKeepingSource()
    }

    func stop(fromInternal: Bool = false) {
        stopAudioRouteGuard()
        stopListeningWatch()
        cancelAutoReconnect()
        cancelProjectionRetry()
        // v2.3.5：只有用户真的按了停止才释放常驻热栈。
        // 原来这行无条件执行，于是程序自己拆链（102 看门狗重建、换模式、重连）也会被打成
        // reason=user_stop，热栈被拆掉。02:35:30 user_stop → 02:35:33 arm_reset →
        // 02:35:35 start_failed，5 秒内三次打击就是这么来的。
        if fromInternal {
            log("voice_hotstack_kept reason=internal_stop")
        } else {
            CarPlayAudio.releaseVoiceHotStack(reason: "user_stop")
            // v2.4.2（用户单：手动断开=输出全停）：只有"用户主动停"这一路清保持态。
            // 原来 stop() 只把 carUIHold 置 false，returnedToCarUI 一直是 true，
            // 于是首页那颗写着「停止」的按钮在 2.4.1 里被 toggle() 的 returnedToCarUI 分支
            // 抢走，点了反而是 resumeProjection（把画面推回车机）—— 用户看到的「点了不断」就是这个。
            returnedToCarUI = false
            stopHoldRefresh()
            carUIReenterGraceUntil = Date.distantPast
            CarLifeDiag.shared.setRebuildGate(nil)
            carPlay.stopCarUITrack()
            // 音频 1 秒聚合 ticker：手动断开后不再每秒刷 real=0。
            CarLifeDiag.shared.suspendAudioAggregation(true)
        }
        // 用户主动「停止」= 退出保持推送状态。
        carUIHold = false
        stopLyricMarquee()
        activeEncodeKey = nil
        carPlay.audioBridge.setSink(nil)
        connectWhenReady = false
        keyRouter.reset()
        stopNavigationForwarding()
        navigationSubscribed = []
        navigationStreaming = []
        lastForwardedTurn = nil
        navigationRefusal = ""
        selection.stop() // Invalidate queued callbacks before closing either transport.
        stopVideo()
        wired?.delegate = nil
        wired?.stop()
        wired = nil
        server?.delegate = nil
        server?.stop()
        server = nil
        observer = nil
        listenerObserver = nil
        videoTransport = nil
        accessoryStreaming = false
        status = CarLifeStatus(state: .closed)
        phaseTitle = "未启动"
        discovery = "未启动"
        negotiated = "未协商"
        touches = []
        lastTouch = nil
        carPlay.releaseCarTouches()
        applyIdleTimer()
        stats = telemetry.snapshot()
        log("connection_stopped")
    }

    func reconnect() {
        // Same reason as the mode cooldown: a burst of restarts gives the head unit no window
        // to answer, and the log shows the transport cycling several times a second.
        guard now() - lastModeChangeAt >= ProbeModel.modeChangeCooldown else {
            log("reconnect_ignored reason=cooldown")
            return
        }
        lastModeChangeAt = now()
        stop(fromInternal: true); start()
    }
    private func applyIdleTimer() { UIApplication.shared.isIdleTimerDisabled = keepAwake && (isRunning || carPlay.isActive) }

    private func handle(_ event: ProbeTransportObserver.Event, from origin: CarLifeConnectionMode) {
        switch event {
        case .status(let status):
            if origin == .wired, status.state == .streaming, mediaMetadata != nil {
                restartLyricMarquee()
            }
            // Two transports share wired mode, so a transport that never reached a session must
            // not overwrite the state of the one that did.
            let reached = [.connected, .authenticated, .streaming].contains(status.state)
            let idle = [.listening, .failed, .closed].contains(status.state)
            // v2.0.5r14：会话一结束（车机点回桌面那次 peer_closed 就是这里），
            // 立刻推进 epoch，让上个会话缓存的关键帧作废，新会话第一帧必须等真的 IDR。
            if idle, origin == videoTransport || videoTransport == nil {
                lastSessionEndedAt = ProcessInfo.processInfo.systemUptime
                // v2.2.6（用户收口单 P0-1）：回桌面保持推送（carUIHold）期间不推进 epoch、不清缓存。
                // 旧行为每轮点回都把缓存帧作废，于是点回补的是「回桌面那一刻的定格」，
                // 之后还要等新 IDR 才变实时 —— 用户体感的定格就是这么来的。
                if carUIHold, returnCarUIKeepsSession {
                    log("video_epoch_hold epoch=\(videoEpoch) reason=\(status.state) 回桌面保持推送：缓存帧与 epoch 都不作废")
                } else if idle, (server?.lastProbeTargetsPublic ?? []).isEmpty {
                    // v2.3.5（P0-4）：探测池空的时候不要空转推进 epoch。
                    // 02:32:04~02:32:44 这段 epoch 从 1 涨到 18，纯粹是 listening 心跳在空刷，
                    // 每次都把缓存关键帧作废，等真连上反而要多等一个 IDR。
                    log("video_epoch_skipped epoch=\(videoEpoch) reason=\(status.state) 探测池为空 count=0，不空转推进")
                } else {
                    videoEpoch += 1
                    cachedIDR = nil
                    cachedIDRAt = 0
                    cachedIDREpoch = -1
                    log("video_epoch_advanced epoch=\(videoEpoch) reason=\(status.state)")
                }
            }
            guard videoTransport == nil || videoTransport == origin else { return }
            // A still-listening transport has no session, so it must not replace the status of
            // the transport that already authenticated.
            if reached || videoTransport == nil || videoTransport == origin {
                if !(idle && videoTransport != nil && videoTransport != origin) {
                    self.status = status
                }
            }
            if let peer = status.peer, reached {
                if videoTransport == nil || videoTransport == origin {
                    let changed = videoTransport != origin
                    videoTransport = origin
                    accessoryStreaming = origin == .wired
                    discovery = "车机已回连 \(peer)（\(origin == .wired ? "USB 配件会话" : "USB 共享网络")）"
                    if changed { log("transport_selected origin=\(origin.rawValue) peer=\(peer)") }
                    // 会话真的通了：记住"上次是活的"，并停掉自动回连的计时。
                    markSessionLive()
                    if status.state == .streaming {
                        // v2.2.5：同一条连接只记一次，不再每秒刷（01:48 日志里这条上百次）。
                        let key = "\(peer)|\(origin.rawValue)|\(status.state)"
                        if lastSessionLiveKey != key {
                            lastSessionLiveKey = key
                            log("session_live peer=\(peer) origin=\(origin.rawValue) 画面/声音/导航按原参数继续")
                        }
                        // v2.2.6（用户收口单验收）：点回 98313 → 真正 streaming 的耗时。
                        if carUIReenterAt > 0 {
                            let cost = Int((ProcessInfo.processInfo.systemUptime - carUIReenterAt) * 1000)
                            log("car_ui_streaming_cost ms=\(cost) 98313→streaming（验收口径同秒、≤10ms）")
                            carUIReenterAt = 0
                        }
                    }
                    if origin == .wired { server?.setExternalAccessoryActive(true) }
                }
            }
            // Only the transport that owned the picture may clear it. The other transport's
            // listening state arrives constantly in wired mode and used to blank a live session.
            if idle, videoTransport == origin {
                // v1.9.1：点过车辆图标、处在「保持推送」状态 —— 这次断开是我们让车机回桌面换来的，
                // 不是掉线。桥、编码参数、音频汇点全部原地保留，不 stopVideo、不重建、不自动回连。
                // 没有时限：只要 iPhone 这边 CarPlay 不断、用户没主动停，就一直保持。
                if returnCarUIKeepsSession, carUIHold || carPlay.isReady {
                    videoTransport = nil
                    accessoryStreaming = false
                    lastForwardedTurn = nil
                    if origin == .wired { server?.setExternalAccessoryActive(false) }
                    // v2.3.5（P0-5）：声明「保持」，Server 侧就不在 session 结束时 poke，
                    // 避免我们和车机自己的重连同时发起（02:36:08 那一秒的两边抢道）。
                    server?.setHoldOnPeerClose(true)
                    scheduleHoldTimeout()
                    if carUIHold {
                        discovery = "已返回车机桌面 · 连接与声音保持，点 CarLife 立刻接回"
                        log("car_ui_hold 车机回桌面导致的断开：桥与音频原地保留，不重建、不自动回连（保持推送中）")
                    } else {
                        // v2.0.1：实测 03:46:14 车机端自己关了会话（peer_closed），旧代码立刻 stopVideo +
                        // 自动回连，8 秒后桥才重新建起来，用户看到的就是黑屏。OpenXPlay 的会话全程不重建，
                        // 这里改成：iPhone 那边 CarPlay 还在，就只断 CarLife 这一侧，桥、编码器、解码器全保留，
                        // 车机点回 CarLife 时用同一套编码参数直接续上。
                        discovery = "车机断了一次 · 桥和声音原地保留，点 CarLife 立刻接回"
                        log("peer_close_hold 车机端关了会话但 iPhone CarPlay 还在：桥与音频原地保留，不重建、不自动回连")
                    }
                } else {
                    videoTransport = nil
                    accessoryStreaming = false
                    // v2.3.9（P0-4）：这里原来在 CarLife 会话结束时释放语音热栈，结果 CarPlay
                    // 侧在会话恢复后每秒一发 SETUP 100，每一轮都只能冷启动重建 —— 02:52:43~46
                    // mic_ready_ms 1629/827/968/815，采集设备还退成了「CarPlay车载」。
                    // 热栈是「会话级常驻」，指的是 CarPlay 会话，不是 CarLife 会话：
                    // CarLife 断开不该动它。真正该释放的只有用户主动停止（user_stop）
                    // 和 CarPlay 断开这两处。
                    CarPlayAudio.keepVoiceHotStackForSessionEnded()
                    stopVideo(); negotiated = "未协商"; actualFPS = 0
                    // 是我们自己让车机回桌面导致的断开：别报成故障，等它点 CarLife 回来即可。
                    discovery = returnedToCarUI
                        ? "已返回 Android 桌面（不是断线）· 点「开始」接回画面"
                        : "车机已断开，等待重新回连"
                    if origin == .wired { server?.setExternalAccessoryActive(false) }
                    lastForwardedTurn = nil
                    // v2.3.5（P0-5）：真掉线这条路要允许 Server 正常 poke，别继承上一条的保持态。
                    server?.setHoldOnPeerClose(false)
                    // 不是用户主动回桌面，就是真掉线了：立刻开始自救，不用等用户去点开始。
                    if returnedToCarUI {
                        log("auto_reconnect_skipped reason=returned_to_car_ui")
                    } else {
                        armAutoReconnect(reason: "session_ended")
                    }
                }
            }
        case .discovery(let progress):
            if status.peer == nil, videoTransport == nil { discovery = progress.summary }
        case .log(let line):
            log(line)
            if let phase = CarLifeHandshakePhase.parse(line) { phaseTitle = CarLifeHandshakePhase.title(phase) }
            // v2.2.9（追加单 P1）：启动 → 探测 → 降级 → 车机通道连上的分段耗时，单条落盘。
            // v2.2.9（追加单 P1）：探测失败的原因要用户看得见，不只落在日志里。
            if let range = line.range(of: "hint="), line.hasPrefix("discovery_hint") {
                phaseTitle = String(line[range.upperBound...])
            }
            if line.hasPrefix("carlife_channel_connected"), line.contains("channel=1") {
                let now = ProcessInfo.processInfo.systemUptime
                let toProbe = projectionStartAt > 0 ? Int((now - projectionStartAt) * 1000) : -1
                let fromConn = connectionStartedAt > 0 ? Int((now - connectionStartedAt) * 1000) : -1
                log("connect_timeline connection_started→channel_connected ms=\(fromConn)（验收 ≤3000ms 指这一口径；projection_start 起算=\(toProbe)ms；exp=\(experimentalEnabled ? 1 : 0)/\(crashResilientReconnect ? 1 : 0)/\(localTransportTest ? 1 : 0) 依次为总开关/闪退重连/本机传输）")
                if !gatewayAddress.isEmpty { rememberGatewayInHistory(gatewayAddress) }
                if let range = line.range(of: "peer=") {
                    let value = String(line[range.upperBound...].prefix(while: { $0 != " " }))
                    rememberPeerInHistory(value)
                }
                // v2.2.9（语音补丁 P0-4 新 a）：热栈必须会话级常驻，所以在 7 通道一连上就挂，
                // 不等 98311 transport_negotiated（本轮实测它根本没来，热栈就一直没 arm）。
                CarPlayAudio.armVoiceHotStack()
                log("voice_hotstack_armed_on_channel 车机通道已建立，挂上会话级常驻热栈")
                healthWaitingLogged = false
            } else if line.hasPrefix("discovery_escalated") || line.hasPrefix("discovery_unreachable") {
                let now = ProcessInfo.processInfo.systemUptime
                let cost = projectionStartAt > 0 ? Int((now - projectionStartAt) * 1000) : -1
                let evt = line.hasPrefix("discovery_escalated") ? "escalated" : "unreachable"
                let connCost = connectionStartedAt > 0 ? Int((now - connectionStartedAt) * 1000) : -1
                log("connect_timeline connection_started→escalation ms=\(connCost) event=\(evt)（projection_start 起算=\(cost)ms）")
            } else if line.hasPrefix("carplay_first_real_video") || line.hasPrefix("streaming ") || line.contains("98313") {
                let now = ProcessInfo.processInfo.systemUptime
                let cost = projectionStartAt > 0 ? Int((now - projectionStartAt) * 1000) : -1
                let stage = line.hasPrefix("carplay_first_real_video") ? "first_real_video"
                    : (line.contains("98313") ? "video_request_98313" : "streaming")
                let connCost2 = connectionStartedAt > 0 ? Int((now - connectionStartedAt) * 1000) : -1
                log("connect_timeline connection_started→\(stage) ms=\(connCost2)（projection_start 起算=\(cost)ms）")
            }
        case .negotiate(let width, let height, let fps, let frameWidth, let frameHeight):
            guard videoTransport == nil || videoTransport == origin else { return }
            // v2.0.5r26：车机旋转屏幕后如果重新上报（98311 再来一次），这里就能跟上：
            // 记下旧尺寸，尺寸变了按新的重建编码器（startEncoding 里 key 变了自然会重建）。
            let previousSize = (self.width, self.height)
            let resized = previousSize.0 > 0 && (previousSize.0 != width || previousSize.1 != height)
            self.width = width; self.height = height; self.fps = fps
            if videoTransport == nil || videoTransport == origin {
                videoTransport = origin
                accessoryStreaming = origin == .wired
                log("transport_negotiated origin=\(origin.rawValue)")
                // v2.2.9（语音补丁 P0-4 新 a）：会话一建立就把音频会话与采集栈挂好、常驻整场。
                // 语音来时只换 delegate 放行上行 —— 不再每轮 SETUP 100 前切类别+起栈（1~2 秒空窗）。
                CarPlayAudio.armVoiceHotStack()
            }
            if resized {
                log("video_resize_follow 车机重新上报画面尺寸 \(previousSize.0)x\(previousSize.1) → \(width)x\(height)，按新尺寸重设画布并重建编码器（不重连）")
            }
            negotiated = "\(width)×\(height) · \(fps) fps（请求 \(frameWidth)×\(frameHeight)）"
            actualFPS = fps
            log("fps_shown actual=\(actualFPS) manual_cap=\(outputFrameCap)")
            if returnedToCarUI {
                // 车机点回 CarLife 重连上了：状态复位，画面继续。
                returnedToCarUI = false
                carPlay.stopCarUITrack()
                phaseTitle = "已回到 CarPlay 画面"
                log("car_ui_resume_auto 车机重连后自动恢复")
            } else if lastSessionWasLive {
                // v2.2.6（用户收口单 c）：点回场景不再重复补播放键 —— 4 秒内刚有过会话结束，
                // 播放键统一交给「102 首个真实音频包 + status 门控」那条链，避免连补两次把音乐推回开头。
                if lastSessionEndedAt > 0,
                   ProcessInfo.processInfo.systemUptime - lastSessionEndedAt < 4 {
                    log("resume_after_reconnect_skipped reason=car_ui_reenter 刚点回，播放键交给 102 首包门控")
                } else {
                    carPlay.resumeAfterHeadUnitReconnect()
                }
                // 掉线后自己接回来的：分辨率、帧率、音频、导航订阅都按重新握手带回，
                // 这里只确认一句，方便你在日志里一眼看到"恢复了"。
                phaseTitle = "已自动接回上次会话：画面 / 声音 / 导航继续"
                log("session_auto_restored size=\(width)x\(height) fps=\(fps) nav=\(navigationStreaming.count)")
            }
            // 自动档：车机报上来的屏幕就是目标画布，让 iOS 立刻按它重渲染一次，
            // 这样画面是原生 1:1，不会先渲染 1280×720 再缩放。手动档不动。
            if outputWidthOverride == 0 && outputHeightOverride == 0 {
                // v2.0.5r18：iPhone 侧渲染画布不再跟着车机走。
                // 用户 2026-12-29：「我 iPhone 的画面框就在那个小界面横屏就行了，不要动我 iPhone 的分辨率」。
                // 自动档下车机画布只用来决定**发给车机的尺寸**（Session 已按横屏算好），
                // 本机 CarPlay 一律按 canvasMode 的固定横屏画布渲染，尺寸不匹配由视频桥等比补黑边。
                let evenW = max(320, (frameWidth / 2) * 2)
                let evenH = max(240, (frameHeight / 2) * 2)
                lastAutoRenderSize = (evenW, evenH)
                let d = UserDefaults.standard
                let changed = (d.integer(forKey: "carmix.hu.screen.w") != evenW
                               || d.integer(forKey: "carmix.hu.screen.h") != evenH)
                d.set(evenW, forKey: "carmix.hu.screen.w")
                d.set(evenH, forKey: "carmix.hu.screen.h")
                if changed {
                    log("hu_screen_learned \(evenW)x\(evenH) \(evenH > evenW ? "竖屏" : "横屏")，iPhone 画布与车机同尺寸铺满")
                }
                if renderCanvasMode == "follow" {
                    carPlay.applyRenderSize(width: evenW, height: evenH)
                } else {
                    carPlay.applyRenderSize(width: renderCanvasSize.0, height: renderCanvasSize.1)
                    let sameSize = renderCanvasSize.0 == evenW && renderCanvasSize.1 == evenH
                    log("render_canvas_fixed \(renderCanvasSize.0)x\(renderCanvasSize.1) 车机输出=\(evenW)x\(evenH)（\(sameSize ? "同尺寸直通，不缩放不补边" : "等比适配，不拉伸")）")
                }
            }
            startEncoding()
            // v2.2.6（用户收口单 P0-1「102 并发提前」）：画面一协商完就催一次 102。
            // 旧路径是等车机 98313、进 streaming 之后 iOS 才发 102，音乐白等十几秒。
            // 这里按状态门控补一个播放键让 iOS 提前把音频流建起来，首个真实包到了再确认。
            videoSetupAt = ProcessInfo.processInfo.systemUptime
            firstMediaAt = 0
            firstMediaAudioNudged = false
            // 新会话：自动续播配额重置（整段播放键收敛到会话级 ≤2 次）。
            autoPlaySentThisSession = 0
            effectivePlayTriggers = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.tryAutoPlayMusic(reason: "session_negotiated")
            }
        case .touch(let event):
            touches = event.contacts
            if let contact = event.contacts.first(where: { $0.pressed }) ?? event.contacts.first {
                lastTouch = contact; lastTouchAt = Date()
            }
            telemetry.recordTouch()
            carPlay.carTouches(event.contacts, width: width, height: height)
        case .videoResumed:
            guard videoTransport == nil || videoTransport == origin else { return }
            log("car_ui_reenter 车机点回 CarLife：重播编码信息 + 重新起编码（强制 IDR）")
            returnedToCarUI = false
            // v2.4.0（P0-2）：车机点回 = 回桌面那个保持窗口到此结束，租约必须当场解掉。
            // 2.3.9 之前 car_ui_hold 只是 6 秒的 poke 抑制；2.3.10 把它升级成 30 秒 discovery
            // 租约，却没在点回这条路上接解除动作 —— 恢复时延从 6 秒变成 29 秒：
            // xingge 8.log 06:50:05 点回首帧 ms=2，06:50:33 租约到期，06:50:34 才 channel_connected。
            carUIReenterGraceUntil = Date().addingTimeInterval(10)
            CarLifeDiag.shared.setRebuildGate(nil)
            server?.resumeDiscoveryAfterCarUIReenter()
            log("car_ui_reenter_grace window=10s 点回当刻解除回桌面租约，窗口内不保持、不拆链路")
            phaseTitle = "车机已回到 CarPlay 画面（连接一直没断）"
            server?.reannounceVideoInfo()
            wired?.reannounceVideoInfo()
            resumeAudioSinkIfNeeded()
            // v2.2.6（用户收口单）：点回后从 98313 到真正 streaming 的总耗时，单条 ms。
            carUIReenterAt = ProcessInfo.processInfo.systemUptime
            // v2.2.6（P0-1）：缓存帧新鲜度改用真实写入时刻。旧口径拿 lastIDRRetryAt 算，
            // 那个值只在请求关键帧时更新，日志里 79~157 秒纯属误报，不能用来判新鲜。
            let ageMs = cachedIDRAt > 0
                ? Int((ProcessInfo.processInfo.systemUptime - cachedIDRAt) * 1000) : -1
            log("car_ui_reenter_alive state=\(status.state) cachedAgeMs=\(ageMs) peer=\(status.peer ?? "-")")
            // 点回已经出画，回桌面期间的缓存刷新到此为止，交回正常推流。
            stopHoldRefresh()
            startEncoding()
        case .peerConfirmed(let peer, let sameSubnet, let previous):
            // v2.3.4（补充单 P0-1 / P0-3）：车机连上后，把确认过的 peer 回写档案与探测目标，
            // 车机换 IP（.7 → .8）时冷启动也不会再打旧地址。
            guard CarLifeLocalRouting.isPrivateIPv4(peer) else { return }
            let kind = topologyKind
            if let id = selectedWiFiProfileID {
                wifiStore.learnPeer(id: id, peer: peer)
                wifiProfiles = wifiStore.profiles
            }
            rememberPeerInHistory(peer)
            let changed = previous != nil && previous != peer
            log("peer_source=discovered peer=\(peer) topology=\(kind) same_subnet=\(sameSubnet) previous=\(previous ?? "-") \(changed ? "peer 已变更，档案按新地址回写" : "档案按本次 peer 回写")")
            if !sameSubnet {
                log("discovery_subnet_mismatch peer=\(peer) gateway=\(gatewayAddress.isEmpty ? "-" : gatewayAddress) 车机不在当前网关网段，下次先按网段扫描")
            }
        case .features(let features): receiverFeatures = features
        case .dataSubscription(let modules):
            guard videoTransport == nil || videoTransport == origin else { return }
            navigationSubscribed = modules
            navigationStatus = "车机已询问导航数据（模块 \(modules.map { String($0.rawValue) }.joined(separator: ","))），已回复支持"
        case .dataSubscriptionChange(let started, let modules):
            guard videoTransport == nil || videoTransport == origin else { return }
            navigationStreaming = started ? modules : []
            lastForwardedTurn = nil
            if started {
                navigationStatus = "车机已开始接收导航数据（模块 \(modules.map { String($0.rawValue) }.joined(separator: ","))）"
                startNavigationForwarding()
            } else {
                navigationStatus = "车机已停止接收导航数据"
                // Continue watching the phone route; a new route may activate the MD module.
                // The HU subscription gate still controls all actual HUD writes.
            }
        case .key(let key):
            lastKey = key
            receivedKeys += 1
            if useFactoryBluetoothKeys, [.knobLeft, .knobRight, .previous, .next, .playPause].contains(key) {
                steeringStatus = "收到 \(key.rawValue)；原厂蓝牙模式不再注入媒体按键"
                log("steering_key received=\(key.rawValue) route=factory_bluetooth received_count=\(receivedKeys)")
                break
            }
            guard let action = keyRouter.route(key, lateral: steeringMode, at: ProcessInfo.processInfo.systemUptime) else {
                log("steering_key received=\(key.rawValue) duplicate_suppressed=true")
                break
            }
            guard let control = CarPlayControl(rawValue: action.rawValue) else { break }
            carPlay.press(control); routedKeys += 1
            steeringStatus = "\(key.rawValue) → \(action.rawValue)；收到 \(receivedKeys)，提交 \(routedKeys)"
            log("steering_key received=\(key.rawValue) routed=\(action.rawValue) submitted=\(routedKeys)")
        case .keyframe:
            // 这条会话一帧都还没发出去、车机又在要关键帧：把缓存的关键帧直接补上，
            // 车机不用等编码器再产一个 IDR（以前这里是 1~2 秒黑屏）。
            if framesThisSession == 0, let send = videoSend {
                let now = ProcessInfo.processInfo.systemUptime
                // v2.2.2（用户修改单 ③）：ageMs 原来在 lastIDRRetryAt = now 之后算，恒为 0，已修。
                let ageMs = Int((now - lastIDRRetryAt) * 1000)
                if now - lastIDRRetryAt > 1.0 {
                    lastIDRRetryAt = now
                    // v2.0.5r26：13:58 日志里这段补发变成死循环 —— 49 次 retry，车机一直要画面、
                    // 我们一直把缓存帧顶过去，画面始终不成立（黑屏），用户感受就是「退出去再进来又要重连」。
                    // 限两次，之后只等编码器出新 IDR。
                    // v2.2.2（用户修改单 ③）：配额用尽不再只打日志干等（旧代码 forced=false，
                    // 22 点日志里 giveup 滚了 31 次画面还是黑的）—— 主动重挂编码链路要新关键帧。
                    if idrRetriesThisSession >= 2 {
                        log("car_ui_instant_idr_giveup 补发配额用尽，主动重挂编码链路")
                        CarLifeDiag.shared.idrEvent(cachedSize: cachedIDRKey ?? "-",
                                                    currentSize: activeEncodeKey ?? "-",
                                                    ageMs: ageMs, forced: true)
                        idrRetriesThisSession = 0
                        // v2.2.4（用户最终修改单 P0-1）：这里原来还跟着 reannounceVideoInfo /
                        // startEncoding / requestKeyFrame 三连，属于重复发送 —— startEncoding 会命中
                        // carplay_encode_reused 复用分支，只再顶一个缓存帧，持续推流没重启。
                        // 全部删掉，新关键帧交给编码器自己出；块外原本就有 requestKeyFrame。
                    } else if let idr = cachedIDR, cachedIDRKey == activeEncodeKey {
                        // v2.2.8（最终清单 P0-6a）：只要编码尺寸参数一致（1920x720@30），
                        // 上一 epoch 的缓存帧照样能顶这一帧。2.2.7 实测 car_ui_instant_idr_stale ×4
                        // 全是被 epoch 递进判掉的，判掉就得等编码器现出新 IDR → 黑屏 1~2 秒。
                        idrRetriesThisSession += 1
                        send(idr, true)
                        // v2.2.4（用户最终修改单 P0-2）：补发走 send(idr,true)，不经过编码器回调的
                        // moreVideo()，framesThisSession 一直停在 0，于是车机每要一次就又进这个分支。
                        // 这里显式记一次「本会话已有帧送出去」，配合 2.2.3 接通的 serverDidSendVideo，
                        // 判据才是真的「还没送达过任何帧」。
                        framesThisSession += 1
                        log("car_ui_instant_idr_retry 车机请求画面：补发缓存关键帧 bytes=\(idr.count) epoch=\(videoEpoch) cachedEpoch=\(cachedIDREpoch) 第\(idrRetriesThisSession)次")
                    } else {
                        cachedIDR = nil
                        idrRetriesThisSession = 0
                        log("car_ui_instant_idr_stale 缓存关键帧尺寸和当前编码参数不一致，作废缓存，改要新关键帧")
                        CarLifeDiag.shared.idrEvent(cachedSize: cachedIDRKey ?? "-",
                                                    currentSize: activeEncodeKey ?? "-",
                                                    ageMs: ageMs, forced: true)
                        startEncoding()
                    }
                }
            }
            carPlay.requestKeyFrame(); telemetry.recordKeyframeRequest()
        case .videoWritten(let count):
            moreVideo(count)
        }
    }

    private func moreVideo(_ bytes: Int) {
        framesThisSession += 1
        telemetry.recordFrame(size: bytes)
    }

    /// One entry point for the button, URL Scheme, App Intent and automatic triggers.
    /// `connectWhenReady` keeps the transport start pending until the local CarPlay source
    /// reports a real frame, which is the ordering the head unit already accepts.
    private var lastProjectionStartAt = Date.distantPast

    func startProjection(trigger: CarLifeProjectionTrigger = .manual) {
        // 连点或界面重绘会连续调进来，以前每次都重建看门狗、把正在建立的会话打断。
        let now = Date()
        if now.timeIntervalSince(lastProjectionStartAt) < 1.5 {
            log("projection_start_debounced trigger=\(trigger.rawValue)")
            return
        }
        lastProjectionStartAt = now
        lastProjectionTrigger = trigger.rawValue
        userStopped = false
        connectWhenReady = true
        // v2.4.2：上次是「手动断开」停的，这次重新开始要把音频 1 秒聚合恢复出票。
        CarLifeDiag.shared.suspendAudioAggregation(false)
        if isRunning {
            log("projection_start_ignored trigger=\(trigger.rawValue) reason=already_running")
            // v2.2.2（用户修改单 ②）：同一个意图，已运行就恢复画面，不要静默 return。
            resumeProjection()
            return
        }
        if phoneActsAsHotspot && !hasSavedWiFiProfile && !hotspotSSID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 手机当热点时，热点名就是这套连接要用的 Wi-Fi 名，顺手存一份，省一步手动设置。
            _ = saveWiFiProfile()
        }
        guard hasSavedWiFiProfile else {
            phaseTitle = phoneActsAsHotspot ? "请先填手机热点名称（要和系统里的个人热点名字一致）" : "请先在设置中保存车机 Wi-Fi"
            log("projection_waiting trigger=\(trigger.rawValue) reason=no_wifi_profile ap=\(phoneActsAsHotspot)")
            return
        }
        if carPlay.isReady {
            log("projection_start trigger=\(trigger.rawValue) source=ready")
            projectionStartAt = ProcessInfo.processInfo.systemUptime
            start()
            return
        }
        if carPlay.isActive {
            phaseTitle = "等待本机 CarPlay 画面就绪…"
            log("projection_waiting trigger=\(trigger.rawValue) reason=source_starting status=\(carPlay.status)")
            startReadyWatchdog()
            return
        }
        if hasWiFiAddress {
            log("projection_start trigger=\(trigger.rawValue) source=starting")
            projectionStartAt = ProcessInfo.processInfo.systemUptime
            startLocalCarPlay()
            return
        }
        scheduleProjectionRetry(trigger: trigger, attempt: 0)
    }

    // MARK: - CarMix 加的：本机 CarPlay 起了却一直不出画面的看门狗

    private var launchMarked = false
    private var readyWatchdog: Timer?
    private var readyWatchdogTicks = 0
    private var readyWatchdogRestarts = 0

    func startReadyWatchdog() {
        // 会话已经在建立中就不要再把计时器清零，否则永远等不到 25 秒的重启。
        if readyWatchdog != nil, carPlay.isActive { return }
        readyWatchdog?.invalidate()
        readyWatchdogTicks = 0
        readyWatchdogRestarts = 0
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickReadyWatchdog() }
        }
        RunLoop.main.add(timer, forMode: .common)
        readyWatchdog = timer
        log("ready_watchdog_start address=\(localAddress) ssid=\(hotspotSSID)")
    }

    private func tickReadyWatchdog() {
        guard connectWhenReady else { readyWatchdog?.invalidate(); readyWatchdog = nil; return }
        guard carPlay.isActive else { return }
        if carPlay.isReady {
            readyWatchdog?.invalidate(); readyWatchdog = nil
            log("ready_watchdog_ok restarts=\(readyWatchdogRestarts)")
            return
        }
        readyWatchdogTicks += 1
        if readyWatchdogTicks % 2 == 0 {
            log("ready_waiting ticks=\(readyWatchdogTicks) status=\(carPlay.status) address=\(localAddress)")
        }
        // 25 秒还没画面，大概率是第一次会话没握上，自己重启本机 CarPlay 一次。
        if readyWatchdogTicks >= 5 && readyWatchdogRestarts < 1 {
            readyWatchdogRestarts += 1
            phaseTitle = "本机 CarPlay 没出画面，正在自动重启一次…"
            log("ready_watchdog_restart status=\(carPlay.status)")
            carPlay.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.connectWhenReady else { return }
                self.startLocalCarPlay()
            }
        }
    }

    func startLocalCarPlay() {
        carPlay.audioRoute = effectiveAudioRoute
        // 互联通道接 CarLife 第 3 条音频道，无线（7 条 TCP 通道）和有线都走这套消息。
        carPlay.interconnectReady = effectiveAudioRoute.usesCarLifeAudio
        // v2.3.4（补充单 P0-2）：热点路径不再只认手动开关。本机在 172.20.10.x / 有 bridge 口
        // 就是 iPhone 自己在发热点，此时必须告诉接收端「别再报加入 Wi-Fi」，否则 CarPlay 客户端去连一个连不上的网。
        let hotspotNow = phoneActsAsHotspot || isHotspotTopology
        log("carplay_start_mode hotspot=\(hotspotNow) topology=\(topologyKind) manual_hotspot=\(phoneActsAsHotspot) iface=\(ReceiverConfiguration.wifiInterfaceName()) address=\(ReceiverConfiguration.wifiIPv4Address() ?? "none") audio=\(effectiveAudioRoute.rawValue) audio_car_audio=\(effectiveAudioRoute.usesCarLifeAudio)")
        carPlay.hotspotMode = hotspotNow
        guard let channel = UInt8(sourceChannel), channel > 0 else {
            phaseTitle = "请输入有效的 Wi-Fi 信道，例如 36"; return
        }
        guard saveWiFiProfile() else { phaseTitle = wifiProfileStatus; return }
        refreshNetwork()
        log("projection_source_start trigger=\(lastProjectionTrigger) ssid_set=\(!hotspotSSID.isEmpty) address=\(localAddress.isEmpty ? "pending" : "ready")")
        syncCarPlayGeometry()
        carPlay.start(ssid: hotspotSSID.trimmingCharacters(in: .whitespacesAndNewlines), password: hotspotPassword, channel: channel, backgroundEnabled: backgroundEnabled)
        applyIdleTimer()
        startReadyWatchdog()
    }

    private func scheduleProjectionRetry(trigger: CarLifeProjectionTrigger, attempt: Int) {
        projectionRetry?.cancel()
        let waitingAllowed = phoneActsAsHotspot
            ? attempt < 150
            : CarLifeLaunchPolicy.shouldWaitForWiFi(attempt: attempt, hasWiFiAddress: hasWiFiAddress)
        guard waitingAllowed else {
            phaseTitle = phoneActsAsHotspot
                ? "等太久没等到车机连上热点；请先在系统设置里打开「个人热点」，再让车机连它"
                : "等待手机 Wi-Fi 地址超时；请在系统设置里加入车机 Wi-Fi，或打开首页「车机连我的热点」"
            log("projection_waiting trigger=\(trigger.rawValue) reason=wifi_timeout attempt=\(attempt) ap=\(phoneActsAsHotspot)")
            return
        }
        projectionRetryAttempt = attempt
        phaseTitle = phoneActsAsHotspot
            ? "等待车机连手机热点（第 \(attempt + 1) 次检查）"
            : "等待手机 Wi-Fi 地址（\(attempt + 1)/\(CarLifeLaunchPolicy.maxWiFiWaitAttempts)）"
        log("projection_waiting trigger=\(trigger.rawValue) reason=wifi_unavailable attempt=\(attempt + 1)")
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.connectWhenReady else { return }
            self.refreshNetwork()
            if self.hasWiFiAddress {
                self.log("projection_wifi_ready trigger=\(trigger.rawValue) attempt=\(attempt + 1)")
                self.startLocalCarPlay()
            } else {
                self.scheduleProjectionRetry(trigger: trigger, attempt: attempt + 1)
            }
        }
        projectionRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + CarLifeLaunchPolicy.wifiWaitInterval, execute: work)
    }

    private func cancelProjectionRetry() {
        projectionRetry?.cancel()
        projectionRetry = nil
        projectionRetryAttempt = 0
    }

    /// One entry point for anything outside the UI that wants the projection to run: a Shortcut,
    /// Siri, a `carmix://start` link, or the test button in the 自动连接 page.
    func handleProjectionRequest(_ command: CarLifeProjectionCommand, source: String) {
        log("projection_request command=\(command.rawValue) source=\(source) running=\(isRunning)")
        switch command {
        case .start:
            if isRunning {
                // v2.2.2（用户修改单 ①）：车机点了 CarLife 图标就是「我要看画面」，
                // 会话还在就直接重推，不能再当成无效请求忽略掉（旧行为 = 黑屏干等/整链重建）。
                log("projection_request_resume_carui source=\(source) reason=already_running")
                resumeProjection()
                shortcutTestNote = "车机连接还在，已直接恢复画面"
                return
            }
            guard hasSavedWiFiProfile else {
                shortcutTestNote = "还没保存车机 Wi-Fi，自动连接不会启动。先去「Wi-Fi 预设」保存一次。"
                phaseTitle = "请先在设置中保存车机 Wi-Fi"
                log("projection_request_blocked reason=no_wifi_profile source=\(source)")
                return
            }
            shortcutTestNote = "已收到开始请求（\(source)），正在启动"
            startProjection(trigger: source == "url" ? .url : .intent)
        case .stop:
            shortcutTestNote = "已收到停止请求（\(source)）"
            stop()
        case .diagnostics:
            shortcutTestNote = "已收到诊断请求（\(source)），详情见运行日志"
            refreshLogSnapshot()
        }
    }

    private func handleAccessoryConnected(_ note: Notification) {        #if os(iOS)
        let declared = declaredAccessoryProtocols
        let reported = (note.userInfo?[EAAccessoryKey] as? EAAccessory)?.protocolStrings
            ?? EAAccessoryManager.shared().connectedAccessories.flatMap(\.protocolStrings)
        let matches = CarLifeAccessoryProtocols.matching(declared: declared, reported: reported)
        log("accessory_wake event=attached matched=\(matches.count) protocols=\(reported)")
        guard CarLifeLaunchPolicy.shouldAutoStartOnAccessory(
            enabled: autoStartOnAccessory,
            alreadyRunning: isRunning,
            hasSavedWiFi: hasSavedWiFiProfile,
            matchedProtocols: matches
        ) else { return }
        startProjection(trigger: .accessory)
        #endif
    }

    @discardableResult
    func saveWiFiProfile() -> Bool {
        do {
            guard let channel = UInt8(sourceChannel), channel > 0 else { throw CarLifeWiFiProfileError.invalidChannel }
            let draft = try wifiStore.prepare(id: selectedWiFiProfileID, ssid: hotspotSSID, channel: channel)
            let previousName = wifiStore.profiles.first { $0.id == draft.id }?.ssid
            try WiFiCredentials.save(hotspotPassword, for: draft.ssid)
            wifiStore.commit(draft)
            wifiProfiles = wifiStore.profiles; selectedWiFiProfileID = draft.id
            rememberNetworkFingerprint()
            hotspotSSID = draft.ssid
            if let previousName, previousName != draft.ssid { try? WiFiCredentials.forget(previousName) }
            wifiProfileError = WiFiCredentials.isTemporary(for: draft.ssid)
            wifiProfileStatus = wifiProfileError ? WiFiCredentials.temporaryNotice : "配置已保存，名称、密码和信道会在下次启动时恢复。"
            log("wifi_profile_saved count=\(wifiProfiles.count) password_persistent=\(!wifiProfileError)")
            return true
        } catch {
            wifiProfileError = true; wifiProfileStatus = "保存失败：\(error.localizedDescription)"; return false
        }
    }
    func selectWiFiProfile(_ id: UUID) {
        guard let profile = wifiStore.profiles.first(where: { $0.id == id }) else { return }
        do {
            let password = try WiFiCredentials.password(for: profile.ssid)
            guard wifiStore.select(id) else { return }
            selectedWiFiProfileID = id; hotspotSSID = profile.ssid; hotspotPassword = password ?? ""
            rememberNetworkFingerprint()
            sourceChannel = String(profile.channel); wifiProfileError = false
            wifiProfileStatus = password == nil ? "已选择配置，请确认密码后保存。" : (carPlay.isActive ? "已选择配置，重新启动投屏后生效；当前连接保持。" : "已选择配置，可直接开始投屏。")
        } catch { wifiProfileError = true; wifiProfileStatus = "读取密码失败，请解锁手机后重试。" }
    }
    func newWiFiProfile() {
        selectedWiFiProfileID = nil; hotspotSSID = ""; hotspotPassword = ""; sourceChannel = "36"
        wifiProfileError = false; wifiProfileStatus = "填写新网络后点保存。"
    }
    func deleteWiFiProfile() {
        guard let id = selectedWiFiProfileID, let profile = wifiStore.profiles.first(where: { $0.id == id }) else { return }
        do {
            let next = wifiStore.profiles.first { $0.id != id }
            let nextPassword = try next.flatMap { try WiFiCredentials.password(for: $0.ssid) }
            try WiFiCredentials.forget(profile.ssid)
            wifiStore.remove(id); wifiProfiles = wifiStore.profiles
            if let next {
                selectedWiFiProfileID = next.id; hotspotSSID = next.ssid
                hotspotPassword = nextPassword ?? ""; sourceChannel = String(next.channel)
            } else { newWiFiProfile() }
            wifiProfileError = false; wifiProfileStatus = "已删除保存的配置，手机系统 Wi-Fi 不受影响。"
            log("wifi_profile_deleted remaining=\(wifiProfiles.count)")
        } catch { wifiProfileError = true; wifiProfileStatus = "删除密码失败，请解锁手机后重试。" }
    }
    func backgrounded() {
        // v2.0.6r3：对齐 CarMode —— 进后台就把「后台投屏音轨」拉起来（失败重试），
        // 不再只在「点车辆图标回车机桌面」时开。不发画中画这条路也要有续命音轨。
        if isRunning { carPlay.ensureBackgroundTrack(reason: "切后台") }
        carPlay.suspendLocalPreview()
    }
    /// Leaving the foreground on a background-enabled run must not suspend the local preview
    /// when the picture is being forwarded to the head unit: the bridge keeps decoding.
    func backgroundedKeepingStream() {
        foreground = false
        guard isRunning else { carPlay.suspendLocalPreview(); return }
        if !backgroundEnabled { backgroundEnabled = true }
        carPlay.setBackgroundEnabled(true)
        // v2.0.6r3：进后台即起后台投屏音轨（CarMode 同款，失败会自动重试）。
        // 画面里有画中画撑着、音轨负责把音频会话和会话寿命续住，两条一起上才不容易被挂起。
        carPlay.ensureBackgroundTrack(reason: "切后台（画中画）")
        // v2.0.3r2：先进画中画。进了画中画，系统替我们保着这一路视频，
        // CarPlay 会话、CarLife 推送、音乐导航都在后台继续跑；回到前台不用重连、不用重建。
        // 只有设备不支持/帧还没进层时才退回原来的「暂停手机预览」。
        if carPlay.startPictureInPicture() {
            log("pip_kept_alive 画中画接手后台渲染，手机预览不暂停")
        } else {
            carPlay.suspendPreviewOnly()
        }
        // v2.0.6r3：进后台先起音轨（上面已 ensure），这里只按结果打口径，和 CarMode 日志对齐。
        if carPlay.backgroundIsRunning {
            log("后台投屏音轨已启动：画中画+静音音轨接手，CarPlay 会话与 CarLife 推送后台继续")
        } else {
            log("后台投屏音轨未启动：Session activation failed（会在后台继续重试）")
        }
        log("local_preview_kept_alive background_keepalive=\(carPlay.backgroundIsRunning)")
    }
    /// CarPlay 首页车辆按钮：只停 CarLife 投屏，让车机回到自己的桌面；
    /// CarPlay 会话照常连着，所以这不是断开连接，随时可以恢复推画面。
    func returnToCarUI() {
        returnedToCarUI = true
        // v2.0.5r8：按用户要求，后台投屏音轨在「返回车机桌面」这一刻才启动。
        _ = carPlay.startCarUITrack()
        // v1.9.1：点一次图标就进入「永久保持推送」，直到用户主动开始/停止，不设时限。
        // 1.9.0 日志 02:57:35 点回时 peer_closed、02:57:42 七条通道全量重建，
        // 根因是「点回」先把 returnedToCarUI 清成 false，紧接着 peer_closed 就被当成真掉线，
        // 于是 stopVideo + 自动回连，桥跟着重建 —— 用户看到的就是 3 秒黑屏过渡。
        // 这里改用独立的状态位，不再依赖那个会被提前清掉的标志，也不再按时限失效。
        carUIHold = true
        // v2.4.0（P0-3）：回桌面保持期间不许 102 看门狗拆整条链路，点回时再放闸。
        carUIReenterGraceUntil = Date.distantPast
        CarLifeDiag.shared.setRebuildGate("car_ui_hold")
        // v2.2.6（用户收口单 P0-1 a）：回桌面期间低频刷新 cachedIDR。
        // 桥、编码器原地保留（car_ui_hold 就是干这个的），这段时间里每 1.5 秒要一个关键帧，
        // 缓存的就一直是「刚刚的画面」而不是回桌面那一刻的定格 —— 点回时补的那一帧才接近实时。
        startHoldRefresh()
        // 用户要「一点都别变」：不发任何消息、不停视频，会话/画面/声音/导航全部原样。
        // 以前这里发 probe 65569，车机回 video_stopped，紧接着 6 秒 peer_closed 整条断掉，
        // 表现就是「点返回，音乐全断、手机显示画面已暂停」。
        // v2.0.1：用户实测「点桌面图标一点反应都没有」——因为保存的探测号是 0，
        // 走的是「不发 probe，只发 65562 BACKGROUND」那一档，这台车机不吃这一套，桌面纹丝不动。
        // 现在 0 一律按 65569（0x10021）发：实测能让车机退回自己的 Android 桌面。
        // 它带来的那次 peer_closed 由 carUIHold 兜住，不拆桥、不重建、不自动回连。
        let homeProbe = homeProbeID == 0 ? 65569 : homeProbeID
        // v1.9.1：保持连接那一档不再先 stopVideo()。
        // 以前无论哪档都先拆视频桥，桥一拆，点回来必然重建编码器 + 车机重新解画面，
        // 用户看到的就是「退出去再进来要重新建立画面 + 黑屏过渡」。
        // 现在只有「真的断开回桌面」那一档才拆桥。
        if !returnCarUIKeepsSession {
            stopVideo()
            actualFPS = 0
            carPlay.audioBridge.setSink(nil)
        }
        if returnCarUIKeepsSession {
            // 会话一点不动：控制通道、心跳、所有 TCP 连接全保留，只把视频这一路按协议 STOP 掉。
            // 车机端 CarLife 结束投屏、退回自己的桌面，再点进来时我们重播编码信息就继续。
            server?.notifyCarBackground(probeID: homeProbe)
            wired?.notifyCarBackground()
            phaseTitle = "已返回车机桌面（连接保持）：在车机上点 CarLife 图标，画面立刻接回"
            discovery = "已返回 Android 桌面 · 连接没断，点 CarLife 图标立刻接回"
            log("car_ui_return mode=keep_session 发回桌面请求 probe=\(homeProbe)，会话/心跳/音频全保留")
        } else {
            // 「返回 Android 桌面」：结束这次投屏，同时暂停发现广播 —— 不暂停的话车机 CarLife
            // 十几秒后收到广播又自己连回来，看着就像点了没返回（1.7.2 就是这个毛病）。
            // 暂停后车机端老实停在它自己的 Android 桌面上；要接回时恢复广播即可。
            if accessoryStreaming { wired?.notifyCarBackground() }
            server?.dropSession(cause: "return_to_car_ui")
            status = CarLifeStatus(state: .closed)
            phaseTitle = "已返回 Android 桌面：车机停在自己的桌面，要接回在手机上点「开始」"
            discovery = "已返回 Android 桌面（不再广播，车机不会自己连回来）· 点「开始」接回画面"
            log("car_ui_return mode=android_home 结束投屏并暂停广播，车机停在 Android 桌面")
        }
    }

    /// 从车机桌面回到 CarPlay 画面：复用原有监听，等车机再次回连。
    func resumeProjection() {
        guard returnedToCarUI else { return }
        guard carPlay.isReady else {
            phaseTitle = "CarPlay 画面还没就绪，请点「开始」重新建立"; return
        }
        if returnCarUIKeepsSession, isRunning, carPlay.isReady {
            // 会话没断：直接重推画面，车机那边是同一个连接，不用重连。
            returnedToCarUI = false
            stopHoldRefresh()
            // v2.2.2（用户修改单 ④）：每次重新亮屏把补发配额清零，下一次点图标又是满额两次。
            idrRetriesThisSession = 0
            server?.notifyCarForeground()
            wired?.notifyCarForeground()
            // 车机那边刚被 STOP 过视频通道，重播编码信息它才会重新按新码流解画面。
            server?.reannounceVideoInfo()
            startEncoding()
            phaseTitle = "已回到 CarPlay 画面（连接一直没断）"
            log("car_ui_resume mode=keep_session 直接重推画面")
            return
        }
        if let server = server {
            // 监听还在，但广播是被「返回 Android 桌面」暂停掉的，先恢复广播车机才会看到我们。
            server.resumeDiscovery(reason: "user_resume")
            phaseTitle = "正在接回车机：车机看到广播后 1–2 秒自动连回来"
            log("car_ui_resume 先恢复发现广播，等待车机回连")
            return
        }
        if wired != nil {
            phaseTitle = "正在等车机连回来：在车机上点一下 CarLife 图标"
            log("car_ui_resume 监听保留，等待车机回连")
            return
        }
        returnedToCarUI = false
        start()
        log("car_ui_resume 重新开始推画面")
    }

    /// v2.2.6（用户收口单 P0-1 a）：回车机桌面期间，每 1.5 秒请求一个关键帧，
    /// 让 cachedIDR 一直是「刚编出来的画面」。桥和编码器本来就没拆（car_ui_hold），
    /// 这段时间没有车机接这一帧，正好用来刷新缓存，点回时补的就是接近实时的帧。
    private func startHoldRefresh() {
        stopHoldRefresh()
        holdRefreshCount = 0
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.carUIHold, self.returnCarUIKeepsSession, self.carPlay.isReady else { return }
                self.holdRefreshCount += 1
                self.carPlay.bridge.requestKeyFrame()
                if self.holdRefreshCount == 1 || self.holdRefreshCount % 8 == 0 {
                    let age = self.cachedIDRAt > 0
                        ? Int((ProcessInfo.processInfo.systemUptime - self.cachedIDRAt) * 1000) : -1
                    self.log("cached_idr_refresh count=\(self.holdRefreshCount) ageMs=\(age) 回桌面期间刷新缓存关键帧")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        holdRefreshTimer = timer
    }

    /// v2.3.6（P0-A）：hold 之后 5 秒仍未连上，就主动恢复探测。
    /// 条件式，不是无条件：车机已经自己 accept 回来时再发探测就是抢道（R-6）。
    private func scheduleHoldTimeout() {
        holdTimeoutTimer?.invalidate()
        holdTimeoutTimer = nil
        holdStartUptime = ProcessInfo.processInfo.systemUptime
        // 回桌面保持那条不设超时：它本来就要等用户点 CarLife，自动拉回来是错的。
        guard !carUIHold else {
            log("peer_close_hold_timeout skipped reason=car_ui_hold 回桌面保持不自动拉回")
            return
        }
        // 必须在主线程排：Timer 挂在当前 RunLoop 上，状态回调未必在主线程。
        let schedule: (@escaping () -> Void) -> Void = { body in
            if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
        }
        schedule { [weak self] in
            guard let self else { return }
            self.holdTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            let ms = Int((ProcessInfo.processInfo.systemUptime - self.holdStartUptime) * 1000)
            // 5 秒内连回来了：什么都不做，只落一条说明，证明是条件式而不是没跑。
            if self.videoTransport != nil {
                self.log("peer_close_hold_timeout skipped reason=already_back sinceHoldMs=\(ms) 车机已自己回连，不抢道")
                return
            }
            self.log("peer_close_hold_timeout fire sinceHoldMs=\(ms) 5 秒内没回连，主动恢复探测")
            self.server?.resumeFromHold(reason: "hold_timeout", sinceHoldMs: ms)
            }
        }
    }

    private func cancelHoldTimeout() {
        holdTimeoutTimer?.invalidate()
        holdTimeoutTimer = nil
    }

    private func stopHoldRefresh() {
        holdRefreshTimer?.invalidate()
        holdRefreshTimer = nil
    }

    /// v2.2.6（用户收口单：连接后自动续播）：只在「102 首个真实音频包到达」之后按状态补播放键。
    /// 旧代码把播放键挂在「录音结束 / 重连」上，02:36:32 发键时 102 还没建立，白等 13 秒才出声。
    /// 门控：iPhone 那边 status=1（正在播）就不发；语音采集与 duck 期间不发；会话级最多 2 次。
    private func tryAutoPlayMusic(reason: String) {
        guard autoPlayAfterConnect, isRunning, audioRoute.usesCarLifeAudio else { return }
        // v2.3.2（设置项「开始播歌时切到 MyLife」）：关掉就不再自动补键/切音源，
        // 由用户自己在车机上选音源。
        guard (UserDefaults.standard.object(forKey: "carmix.sound.startToMyLife") as? Bool) ?? true else { return }
        // v2.2.9（追加单 P0-2a）：前置条件是「车机层真连上 + 102 流真存在 + 路由可用」。
        // 强制豁免只免配额，不免前置条件 —— 11:34:57~11:35:57 那 5 次补键全打在
        // 「车机 7 通道没见过、102 流不存在」的空链路上，纯空转。
        guard videoTransport != nil else {
            log("play_suppressed reason=no_carlife_session source=\(reason) 车机 7 通道未建立，不补键")
            return
        }
        guard videoSetupAt > 0 else {
            log("play_suppressed reason=no_media_stream source=\(reason) 102 流不存在，补键无效")
            return
        }
        // v2.2.9（P0-3 新 b）：两个兜底源强制豁免 —— 不受配额、不被 suppressed。
        // first_media_audio（102 首个真实音频包到达）与 health_silence（real=0 持续）是唯一
        // 确定有效的发键时刻，这条链不能再被任何去重/配额/退避挡住。
        let forced = (reason == "first_media_audio" || reason == "health_silence")
        // v2.3.6（P0-B 3a）：只有「真有语音在上行」才压代播。
        // 2.3.5 用的是 voiceCapturingNow，它在 100 流 SETUP 那一刻就为真、要到流结束才假，
        // 于是热栈待命期（没人说话）也照样压掉 11 次代播。suppressed 还带 detail，
        // 验收才分得清「真语音采集」和「热栈待命误判」。
        if CarPlayAudio.voiceCapturingNow, !forced {
            let detail = CarPlayAudio.voiceCaptureHasAudio
                ? "capturing"
                : (CarPlayAudio.voiceHotStackRunning ? "hotstack_idle" : "stream_open_no_audio")
            if detail == "capturing" {
                log("play_auto_trigger suppressed reason=voice_capturing detail=\(detail) source=\(reason)")
                return
            }
            // 热栈待命 / 流开着但没声音：不是语音采集，放行。
            log("play_auto_trigger voice_gate_open detail=\(detail) source=\(reason) 非真语音采集，不压代播")
        }
        if lastNowPlayingStatus == 1 {
            log("play_auto_trigger suppressed reason=playing source=\(reason) status=1 elapsed_ms=\(lastNowPlayingElapsedMS)")
            return
        }
        if !forced {
            // v2.2.9（P0-3 新 a）：配额按「有效成功」计，不按发出次数计。
            // 2.2.7 就是两次 session_negotiated 空发（当时 real=0、102 未建）把额度锁死，
            // 首个真实音频包到达那一刻反被 quota 挡掉（suppressed reason=quota 共 7 次）。
            // 现在：有效成功 1 次 + 1 秒后允许再补 1 次，上限 2 次。
            let sinceLast = ProcessInfo.processInfo.systemUptime - lastAutoPlayAt
            if effectivePlayTriggers >= 2 {
                log("play_auto_trigger suppressed reason=quota source=\(reason) effective=\(effectivePlayTriggers) 已达有效上限")
                return
            }
            if effectivePlayTriggers >= 1, sinceLast < 1.0 {
                log("play_auto_trigger suppressed reason=quota_gap source=\(reason) effective=\(effectivePlayTriggers) gap_ms=\(Int(sinceLast * 1000)) 有效后 1s 内不重发")
                return
            }
        } else {
            log("play_auto_trigger forced source=\(reason) status=\(lastNowPlayingStatus) 强制源不受配额")
        }
        let sentAt = ProcessInfo.processInfo.systemUptime
        lastAutoPlayAt = sentAt
        autoPlaySentThisSession += 1
        playSentRealSnapshot = realAudioTotal
        carPlay.press(.playPause)
        log("media_play_sent source=\(reason) forced=\(forced) status=\(lastNowPlayingStatus) elapsed_ms=\(lastNowPlayingElapsedMS) sent=\(autoPlaySentThisSession) effective=\(effectivePlayTriggers)")
        // 一次播放键偶尔会被 iOS 自己吞掉（打开过麦克风时会），1.2 秒后确认没在播就补一次。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let ms = Int((ProcessInfo.processInfo.systemUptime - sentAt) * 1000)
            let realDelta = self.realAudioTotal - self.playSentRealSnapshot
            if self.lastNowPlayingStatus == 1 {
                // v2.2.9（P0-3 新 a）：只有 status=1 且真实音频包真的涨了才算「有效成功」。
                self.effectivePlayTriggers += 1
                self.log("play_sent_to_playing gap_ms=\(ms) real_delta=\(realDelta) effective=\(self.effectivePlayTriggers) source=\(reason) 有效触发")
            } else {
                self.log("play_sent_to_playing gap_ms=\(ms) real_delta=\(realDelta) status=\(self.lastNowPlayingStatus) source=\(reason) 无效触发，不占额度")
            }
            guard self.isRunning else { return }
            guard self.lastNowPlayingStatus != 1, !CarPlayAudio.voiceCapturingNow else { return }
            // 有效成功过就不再自动补第二次（避免把音乐推回开头）；没成功才允许补一次。
            guard self.effectivePlayTriggers == 0, self.autoPlaySentThisSession < 3 else { return }
            self.autoPlaySentThisSession += 1
            self.lastAutoPlayAt = ProcessInfo.processInfo.systemUptime
            self.carPlay.press(.playPause)
            self.log("play_auto_trigger retry source=\(reason) status=\(self.lastNowPlayingStatus) sent=\(self.autoPlaySentThisSession)")
        }
    }

    /// v2.2.6（用户收口单：连上已知车机 Wi-Fi 自动起 CarPlay）。
    /// 触发源从「回前台事后校验」升级成「档案三元组命中」；门控全在这里，宁可不触发也不误触发。
    private func triggerWiFiAutoStart(ssid: String) {
        var suppressed: String?
        if !autoStartOnWiFi { suppressed = "switch_off" }
        else if !prepared { suppressed = "not_prepared" }
        else if isRunning { suppressed = "already_running" }
        else if !hasSavedWiFiProfile { suppressed = "no_profile" }
        else if carUIHold || returnedToCarUI { suppressed = "car_ui_holding" }
        else if !lastSessionWasLive { suppressed = "no_live_session_before" }
        else if userStopped { suppressed = "user_stopped" }
        else if Date().timeIntervalSince(lastWiFiAutoStartAt) < 60 { suppressed = "backoff" }
        else { suppressed = nil }
        guard suppressed == nil else {
            if suppressed != "already_running" {
                log("wifi_auto_trigger suppressed reason=\(suppressed ?? "-") ssid=\(ssid)")
            } else {
                log("wifi_hit_to_stream ms=0 ssid=\(ssid) 已在推流，无需自动起")
            }
            return
        }
        lastWiFiAutoStartAt = Date()
        log("wifi_hit_to_stream ms=0 ssid=\(ssid) → projection_start trigger=wifi_auto_match")
        startProjection(trigger: .wifi)
        // 25 秒还没跑起来就记一次失败，60 秒内不再自动重试，避免和 ready_watchdog 抢着重连。
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            guard let self, !self.isRunning else { return }
            self.wifiAutoStartFailures += 1
            self.log("wifi_auto_trigger failed count=\(self.wifiAutoStartFailures) 已退避，60 秒内不再自动起")
        }
    }

    func stopLocalCarPlay() {
        cancelProjectionRetry()
        connectWhenReady = false
        stop()
        carPlay.stop()
        applyIdleTimer()
    }

    /// Restart the USB title window whenever the lyric line, route, width or link changes.
    /// The full title stays in `mediaMetadata`; only the bytes sent to the head unit are windowed.
    private func restartLyricMarquee() {
        stopLyricMarquee()
        guard audioRoute.usesCarLifeAudio, isRunning,
              let metadata = mediaMetadata, !metadata.title.isEmpty else { return }
        guard usbLyricScroll else {
            wired?.sendMediaMetadata(metadata)
            return
        }
        let marquee = CarLifeLyricMarquee(metadata.title, width: usbLyricWidth)
        lyricMarquee = marquee
        sendLyricWindow()
        guard marquee.maxStart > 0 else { return }
        let timer = Timer(timeInterval: CarLifeLyricMarquee.defaultInterval, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.advanceLyricMarquee() }
        }
        RunLoop.main.add(timer, forMode: .common)
        lyricTimer = timer
        log("usb_lyric_marquee width=\(usbLyricWidth) chars=\(metadata.title.count) windows=\(marquee.maxStart + 1)")
    }

    private func stopLyricMarquee() {
        lyricTimer?.invalidate()
        lyricTimer = nil
        lyricMarquee = nil
        lyricPauseTicks = 0
        lyricLastWindow = ""
    }

    private func sendLyricWindow() {
        guard let metadata = mediaMetadata, let marquee = lyricMarquee else { return }
        var value = metadata
        value.title = marquee.current
        guard value.title != lyricLastWindow else { return }
        lyricLastWindow = value.title
        wired?.sendMediaMetadata(value)
    }

    private func advanceLyricMarquee() {
        guard var marquee = lyricMarquee, marquee.maxStart > 0 else { return }
        if lyricPauseTicks > 0 {
            lyricPauseTicks -= 1
            return
        }
        marquee.advance()
        lyricMarquee = marquee
        if marquee.start == 0 { lyricPauseTicks = 3 }
        sendLyricWindow()
    }

    private func stopVideo() { activeEncodeKey = nil; carPlay.bridge.stop() }

    /// True while the wired accessory stream holds a live CarLife session.
    private var wiredIsStreaming: Bool { accessoryStreaming }

    // MARK: - Navigation forwarding

    /// Describes the iPhone's current route without forwarding anything.
    private func handleRoute(_ state: IAP2RouteState) {
        if isRunning { forwardNavigationNow() }
        guard let update = state.update else { return }
        var parts: [String] = []
        if let source = update.sourceName { parts.append("来源 \(source)") }
        if let supports = update.sourceSupportsRouteGuidance {
            parts.append(supports ? "该 App 支持路线引导" : "该 App 未提供路线引导")
        }
        if let road = update.currentRoadName { parts.append("当前 \(road)") }
        if let distance = update.distanceToNextManeuver { parts.append("距下一路口 \(distance) m") }
        if let maneuver = state.activeManeuver, let type = maneuver.type {
            parts.append("机动 \(type.rawValue)")
            if let kind = RouteGuidanceBridge.turnKind(for: type, drivingSide: maneuver.drivingSide) {
                parts.append("→ CarLife \(kind.name)")
            } else {
                parts.append("→ 无安全映射，不转发")
            }
        }
        if let destination = update.destinationName { parts.append("目的地 \(destination)") }
        navigationDetail = parts.joined(separator: " · ")
        // Name the exact reason nothing reaches the cluster, so one drive answers the question
        // instead of leaving an empty cluster to be guessed at.
        if let refusal = RouteGuidanceBridge.refusal(for: state) {
            navigationRefusal = Self.describe(refusal)
        } else {
            navigationRefusal = ""
        }
        if navigationStreaming.isEmpty {
            navigationStatus = update.sourceSupportsRouteGuidance == false
                ? "当前导航 App 未向车机提供路线引导（非故障）"
                : "已收到 iPhone 路线；车机尚未开始接收导航数据"
        }
    }

    /// A user-facing explanation for each reason the bridge forwards nothing.
    private static func describe(_ refusal: RouteGuidanceBridge.Refusal) -> String {
        switch refusal {
        case .noRouteYet:
            return "等待 iPhone 发来路线"
        case .staleRoute:
            return "路线已停止更新（超过 \(Int(IAP2RouteState.staleRouteSeconds)) 秒），仪表已清除"
        case .sourceProvidesNoGuidance:
            return "当前导航 App 未提供路线引导（非故障；Apple 地图会提供，部分 App 不提供）"
        case .routeEnded:
            return "路线已结束"
        case .noManeuverYet:
            return "路线已收到，但还没有机动点详情"
        case .emptyListPastGrace:
            return "机动列表持续为空（重新规划中），仪表已清除"
        case .unmappedManeuverType(let raw):
            return "机动类型 \(raw) 没有安全的 CarLife 箭头映射，不转发（箭头画错比不画更糟）"
        case .rejectedByEncoder:
            return "引导信息未通过编码校验（道路名过长或数值非法）"
        }
    }

    /// Every refusal message, for the DEBUG layout check.
    static var refusalPreviews: [String] {
        [
            .noRouteYet, .staleRoute, .sourceProvidesNoGuidance, .routeEnded,
            .noManeuverYet, .emptyListPastGrace, .unmappedManeuverType(8),
            .unmappedManeuverType(51), .rejectedByEncoder,
        ].map(describe)
    }

    /// Sends the current guidance point once per second while the head unit streams.
    private func startNavigationForwarding() {
        guard navigationTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.forwardNavigationNow() }
        }
        RunLoop.main.add(timer, forMode: .common)
        navigationTimer = timer
        forwardNavigationNow()
    }

    private func stopNavigationForwarding() {
        navigationTimer?.invalidate(); navigationTimer = nil
    }

    private func forwardNavigationNow() {
        guard isRunning else { return }
        let active = forwardNavigation && RouteGuidanceBridge.navigationIsActive(from: carPlay.routeState)
        guard forwardNavigation else {
            wired?.setNavigationActive(false)
            lastForwardedTurn = nil
            return
        }
        let diagnostic = "source_active=\(active) hu_started=\(!navigationStreaming.isEmpty) transport=\(videoTransport?.rawValue ?? "none") refusal=\(RouteGuidanceBridge.refusal(for: carPlay.routeState).map { String(describing: $0) } ?? "none")"
        if diagnostic != lastNavigationDiagnostic {
            lastNavigationDiagnostic = diagnostic
            log("navigation_pipeline \(diagnostic)")
        }
        guard var info = RouteGuidanceBridge.nextTurn(from: carPlay.routeState) else {
            if active {
                // A route is still running but has no maneuver yet. Keep the navigation module
                // alive; there is nothing to hide.
                wired?.setNavigationActive(true)
            } else {
                // Session owns the wire order: hide the last card first, then MODULE_STATUS
                // stop. Sending stop first lets the head unit discard the hide and keep the
                // final route on the cluster.
                wired?.setNavigationActive(false)
                lastForwardedTurn = nil
            }
            // A route can go stale without any new message arriving, so the reason is refreshed
            // on the same timer rather than only when 0x5201 lands.
            if let refusal = RouteGuidanceBridge.refusal(for: carPlay.routeState) {
                let text = Self.describe(refusal)
                if text != navigationRefusal { navigationRefusal = text }
            }
            return
        }
        wired?.setNavigationActive(active)
        if !navigationRefusal.isEmpty { navigationRefusal = "" }
        info.action = lastForwardedTurn == nil || lastForwardedTurn?.action == .hide ? .show : .update
        // v2.2.6（用户收口单 P0-3：导航重复播报）：旧口径是「info 完全相等」或「距上次 ≥2 秒」，
        // 而 remain 每秒都在变，于是同一个「兴燕街 88m」被 enqueue 了 14 次、车机没确认也照发。
        // 现在按机动去重：同一 (turn, road) 且 remain 变化不足 50m、未超 8 秒 → 不重发。
        if let last = lastForwardedTurn, info.action == .update, last.action != .hide {
            let sameManeuver = last.turn.code == info.turn.code && last.roadName == info.roadName
            let remainDelta = abs(last.remainDistance - info.remainDistance)
            if sameManeuver, remainDelta < 50 {
                // v2.2.8（最终清单 P0-5 C1）：原来是固定 8 秒无限兜底，2.2.7 实测同一个
                // 「进入 兴燕街 88m」被 navi_forwarded 发了 11 次、严格 8 秒一轮，而车机
                // 13 条 enqueue 全是 peer_acceptance=unconfirmed —— 白占带宽也没有收益。
                // 现在按同机动已发次数退避：8s → 20s → 60s，第 4 次起只在 remain 真变了才发。
                let key = "\(info.turn.code)|\(info.roadName)"
                let times = naviManeuverSends[key] ?? 0
                let window: Double = times <= 1 ? 8 : (times == 2 ? 20 : 60)
                if now() - lastNavigationSentAt < window || times >= 4 {
                    naviDedupSkipped += 1
                    if naviDedupSkipped == 1 || naviDedupSkipped % 20 == 0 {
                        log("navi_dedup_skip road=\(info.roadName) turn=\(info.turn.code) remain=\(info.remainDistance)m delta=\(remainDelta) times=\(times) window=\(Int(window))s skipped=\(naviDedupSkipped)")
                    }
                    return
                }
            }
        }
        guard info != lastForwardedTurn || now() - lastNavigationSentAt >= 2 else { return }
        sendNavigation(info)
    }

    @discardableResult
    private func sendNavigation(_ info: CarLifeNextTurnInfo) -> Bool {
        // v2.2.8（最终清单 P0-5 C4）：transport=none 时不做 nudge（2.2.7 实测 sent=false ×16 次空试）。
        if navigationFocusNudge, info.action == .show, lastForwardedTurn == nil, videoTransport != nil {
            let nudged: Bool
            switch videoTransport {
            case .wired: nudged = wired?.nudgeNavigationFocus() ?? false
            case .wireless: nudged = server?.nudgeNavigationFocus() ?? false
            case nil: nudged = false
            }
            log("navi_focus_nudge transport=\(videoTransport?.rawValue ?? "none") sent=\(nudged)")
        }
        let sent: Bool
        switch videoTransport {
        case .wired: sent = wired?.sendNextTurn(info) ?? false
        case .wireless: sent = server?.sendNextTurn(info) ?? false
        case nil: return false
        }
        guard sent else {
            log("navi_send_failed action=\(info.action.rawValue) transport=\(videoTransport?.rawValue ?? "none") hu_started=\(!navigationStreaming.isEmpty)")
            // v2.0.1：2.0.0 实测 navi_send_failed 153 次，全是车机没开导航订阅（hu_started=false），
            // 导航声音根本发不出去。发不出去时每隔 5 秒重播一次「导航模块已开始」，
            // 让车机重新订阅 turn-by-turn，下一轮就有通道可发。
            if now() - lastNavigationAnnounceRetry >= 5 {
                lastNavigationAnnounceRetry = now()
                let retried: Bool
                switch videoTransport {
                case .wired: retried = wired?.retryNavigationAnnounce() ?? false
                case .wireless: retried = server?.retryNavigationAnnounce() ?? false
                case nil: retried = false
                }
                log("navi_announce_retry transport=\(videoTransport?.rawValue ?? "none") sent=\(retried)")
            }
            return false
        }
        lastForwardedTurn = info
        lastNavigationSentAt = now()
        navigationForwarded += 1
        let mk = "\(info.turn.code)|\(info.roadName)"
        naviManeuverSends[mk] = (naviManeuverSends[mk] ?? 0) + 1
        log("navi_forwarded action=\(info.action.rawValue) turn=\(info.turn.code) road=\(info.roadName) remain=\(info.remainDistance)m total=\(info.totalDistance)m count=\(navigationForwarded)")
        return true
    }
    /// 改完帧率/分辨率后按新参数重开一次编码，不用断开重连。
    /// 「显示」里的分辨率 / 帧率上限，一半是给编码器的，另一半是给 iOS 的渲染尺寸。
    /// 渲染尺寸只在 CarPlay 会话启动时告诉系统，所以这里只是把值交给源，下次开始投屏生效。
    func syncCarPlayGeometry() {
        // v2.0.5r18：iPhone 侧画布和车机输出尺寸彻底分开。
        // 手动设了分辨率就用它；否则按「iPhone 画面」档位：默认固定 1280×720，永远横屏。
        //
        // v2.0.6：follow 档优先用上一次车机报上来的真实屏（持久化在 carmix.hu.screen.*）。
        // 参考 CarMode 那份日志是先定死画布再起接收（914×1920，之后再跟车机协商成同一个数），
        // 所以它整个会话尺寸只出现一次、没有中途改画布。我们原来 App 冷启后 lastAutoRenderSize
        // 是 nil，先按 1280×720 起会话，等车机协商回来再 applyRenderSize → scheduleRestart，
        // 等于每轮第一次连车都要白白重启一次 CarPlay（用户看到的就是开头黑一下）。
        // 现在冷启也直接按学到的车机尺寸起，协商回来同尺寸时 guard 命中，不再重启。
        let canvas = renderCanvasSize
        var autoSize = outputWidthOverride == 0 && outputHeightOverride == 0 && renderCanvasMode == "follow"
            ? lastAutoRenderSize : nil
        if autoSize == nil, renderCanvasMode == "follow" {
            let d = UserDefaults.standard
            let learnedW = d.integer(forKey: "carmix.hu.screen.w")
            let learnedH = d.integer(forKey: "carmix.hu.screen.h")
            if learnedW >= 240, learnedH >= 240, learnedW <= 3840, learnedH <= 2400 {
                autoSize = (learnedW / 2 * 2, learnedH / 2 * 2)
                log("carplay_canvas_learned \(learnedW)x\(learnedH)（按上次车机屏起画布，不先起 1280×720 再重启）")
            }
        }
        carPlay.preferredWidth = outputWidthOverride > 0 ? outputWidthOverride : (autoSize?.0 ?? canvas.0)
        carPlay.preferredHeight = outputHeightOverride > 0 ? outputHeightOverride : (autoSize?.1 ?? canvas.1)
        carPlay.preferredFPS = outputFrameCap
        // 车辆按钮、驾驶位：存储属性默认值不会触发 didSet，启动前先同步一次。
        carPlay.vehicleButtonVisible = showVehicleButton
        carPlay.rightHandDrive = rightHandDrive
        carPlay.iconPhysicalMM = carPlayIconMM
        if outputWidthOverride > 0 || outputHeightOverride > 0 || outputFrameCap > 0 {
            log("carplay_geometry_pending size=\(outputWidthOverride)x\(outputHeightOverride) fps=\(outputFrameCap)（下次开始投屏按此渲染）")
        }
    }

    // MARK: - 按设备调的独立预设（v2.3.8）

    /// 当前生效的档位：有线连上用 wired、无线连上用 wireless，
    /// 没有车机投屏但 App 在跑（此时画面是给网页端看的）用 browser。
    var activePresetKind: String {
        switch videoTransport {
        case .wired?: return "wired"
        case .wireless?: return "wireless"
        case nil: return isRunning ? "browser" : "wireless"
        }
    }

    func preset(for kind: String) -> OutputPreset {
        switch kind {
        case "browser": return presetBrowser
        case "wired": return presetWired
        default: return presetWireless
        }
    }

    private func savePreset(_ preset: OutputPreset, for kind: String) {
        defaults.set(preset.auto, forKey: "carmix.preset.\(kind).auto")
        defaults.set(preset.resolution, forKey: "carmix.preset.\(kind).resolution")
        defaults.set(preset.fps, forKey: "carmix.preset.\(kind).fps")
    }

    private func loadPreset(_ kind: String) -> OutputPreset {
        var preset = OutputPreset()
        let key = "carmix.preset.\(kind).auto"
        if defaults.object(forKey: key) != nil { preset.auto = defaults.bool(forKey: key) }
        preset.resolution = defaults.string(forKey: "carmix.preset.\(kind).resolution") ?? "auto"
        preset.fps = defaults.integer(forKey: "carmix.preset.\(kind).fps")
        return preset
    }

    /// 「画面 → 分辨率」那五个档落到真实宽高，三档预设共用这套换算。
    /// auto / native 跟随车机（返回 0），full 用记录的车机屏，1080p / 720p 按固定高。
    func resolutionSize(_ mode: String) -> (Int, Int) {
        let huW = defaults.integer(forKey: "carmix.hu.screen.w")
        let huH = defaults.integer(forKey: "carmix.hu.screen.h")
        switch mode {
        case "1080p": return (1920, 1080)
        case "720p": return (1280, 720)
        case "full": return (huW >= 320 && huH >= 240) ? (huW, huH) : (0, 0)
        default: return (0, 0)
        }
    }

    private var syncingPreset = false

    /// 把当前档位的配置展开成真正的输出参数。
    /// outputWidthOverride 的 didSet 会回调 applyVideoPreferences，这里用 syncingPreset 挡回去，防递归。
    func applyActivePresetToOutputs() {
        guard !syncingPreset else { return }
        syncingPreset = true
        defer { syncingPreset = false }
        let preset = preset(for: activePresetKind)
        let size = preset.auto ? (0, 0) : resolutionSize(preset.resolution)
        let fps = preset.auto ? 0 : preset.fps
        if outputWidthOverride != size.0 { outputWidthOverride = size.0 }
        if outputHeightOverride != size.1 { outputHeightOverride = size.1 }
        if outputFrameCap != fps { outputFrameCap = fps }
    }

    /// 档位页改配置。
    func updatePreset(_ kind: String, _ change: (inout OutputPreset) -> Void) {
        var preset = preset(for: kind)
        change(&preset)
        switch kind {
        case "browser": presetBrowser = preset
        case "wired": presetWired = preset
        default: presetWireless = preset
        }
    }

    /// 「画面 → 分辨率 / 帧率上限」改的是当前生效那一档，两处读写同一份配置。
    func currentPresetResolution() -> String { preset(for: activePresetKind).resolution }
    func currentPresetFPS() -> Int { preset(for: activePresetKind).fps }
    func currentPresetIsAuto() -> Bool { preset(for: activePresetKind).auto }

    func setCurrentPresetResolution(_ mode: String) {
        updatePreset(activePresetKind) { $0.auto = false; $0.resolution = mode }
    }

    func setCurrentPresetFPS(_ fps: Int) {
        updatePreset(activePresetKind) { $0.auto = false; $0.fps = fps }
    }

    func applyVideoPreferences() {
        wired?.preferredFPS = outputFrameCap
        syncCarPlayGeometry()
        guard isRunning, carPlay.isReady, width > 0, height > 0 else { return }
        startEncoding()
    }

    /// 从车机桌面回来后，把音频汇点接回去（保持连接那一档本来没摘，这里兜一层，幂等）。
    func resumeAudioSinkIfNeeded() {
        if let server, audioRoute.usesCarLifeAudio {
            carPlay.audioBridge.setSink { [weak server] lane, bytes, stamp in
                server?.sendPCM(lane, data: bytes, timestamp: stamp)
            }
            log("car_ui_reenter audio_sink=restored wireless")
            return
        }
        if let link = wired {
            carPlay.audioBridge.setSink { [weak link] lane, bytes, stamp in
                link?.sendPCM(lane, data: bytes, timestamp: stamp)
            }
            log("car_ui_reenter audio_sink=restored wired")
        }
    }

    /// v2.0.5：最近一个关键帧（含参数集），车机重连时先补这一帧。
    private var cachedIDR: Data?
    /// v2.0.5r11：缓存的关键帧属于哪一套编码参数。尺寸变了还发旧 IDR，
    /// 车机解码器对不上 SPS/PPS 会直接丢帧，用户看到的就是「回来一直黑」。
    private var cachedIDRKey: String?
    /// v2.0.5r14（2026-12-29 20:49 日志）：只比尺寸不够。车机点回 CarLife 会 peer_closed，
    /// 新会话第一帧补的仍是上一个会话缓存的那份 IDR（日志里 bytes=48884 从 20:59:38
    /// 一直重复到 21:00:27，车机每 2 秒求一次关键帧还是黑）。缓存必须绑会话 epoch，
    /// 会话一结束就作废。
    private var videoEpoch = 0
    private var cachedIDREpoch = -1
    /// v2.0.5r2：当前这条视频会话的发送闭包 + 已写帧数。
    /// 车机重新接入后要先等它发出 video_requested，再补缓存关键帧 ——
    /// 02:33:32 那次是在会话关闭前 0 秒发的，等于发进了一个已经死掉的管道，还是黑屏。
    private var videoSend: ((Data, Bool) -> Void)?
    private var framesThisSession = 0
    // v2.2.8（最终清单 P0-6c）：初值必须是真实时刻。原来是 0，
    // 于是首帧判据里 (now - lastIDRRetryAt) 直接等于开机秒数，
    // 打出来的 lastIdrAgeMs=435048443 这种非法值。
    private var lastIDRRetryAt: Double = ProcessInfo.processInfo.systemUptime
    /// v2.2.6（用户收口单 P0-1）：缓存关键帧的真实写入时刻。
    /// 旧口径 cachedAgeMs 用 lastIDRRetryAt 算，而它只在请求关键帧时更新，
    /// 所以日志里 79~157 秒这种数不能代表缓存新鲜度，用它判断只会误导。
    private var cachedIDRAt: Double = 0
    /// v2.2.6：回桌面保持推送期间的低频缓存刷新计时器。
    private var holdRefreshTimer: Timer?
    private var holdRefreshCount = 0
    /// v2.3.6（P0-A）：peer_close_hold 的 5 秒恢复计时器与起点。
    /// 前三轮车机 1/3/1 秒就自己回连，5 秒内无条件发探测反而抢道 —— 必须条件式。
    private var holdTimeoutTimer: Timer?
    private var holdStartUptime: TimeInterval = 0
    /// v2.2.6：上一次车机会话真实结束的时刻，用来判断点回时这一帧是不是要补进一条将关的会话。
    private var lastSessionEndedAt: Double = 0
    private var videoDroppedClosedCount = 0
    /// v2.2.6：iPhone 侧音乐状态（1=播放 2=暂停 0=停止），自动续播的门控依据。
    private var lastNowPlayingStatus = -1
    private var lastNowPlayingElapsedMS = 0
    private var autoPlaySentThisSession = 0
    /// v2.2.8（最终清单 P0-3a）：真正把手机拉回播放的触发次数（1.2 秒后 status=1 才算）。
    /// 配额按这个算，空打不占额度。
    private var effectivePlayTriggers = 0
    private var lastAutoPlayAt: Double = 0
    /// v2.2.9（P0-3 新 a）：发键那一刻的真实音频包累计数，1.2 秒后比对看是否真有声音进来。
    private var playSentRealSnapshot = 0
    private var realAudioTotal: Int { CarLifeDiag.shared.realPacketCount }
    /// v2.2.9（P0-3 新 b）：102 SETUP 后首包超时只补一次，避免心跳里反复催。
    private var firstMediaAudioNudged = false
    /// v2.2.9（追加单 P0-2）：车机未连时只打一条「等待车机连接」，别每 15 秒刷一遍。
    private var healthWaitingLogged = false
    /// v2.2.9（追加单 P0-2a）：health_silence 同源最小间隔（秒）。
    private var lastHealthPlayAt: Double = 0
    /// v2.2.9（追加单 P1）：projection_start 的时刻，用于打「启动→探测→降级→连上」分段。
    private var lastLoggedGateway = ""
    private var projectionStartAt: Double = 0
    /// v2.3.5（P1-2）：connect_timeline 的起点改成 connection_started 那一刻。
    /// 原来用 projectionStartAt，把上一轮「开始投屏」的时间也算进来，于是同一次连接
    /// 一会儿 8638ms、一会儿 48483ms、一会儿 84872ms，数值对不上实际秒差。
    private var connectionStartedAt: Double = 0
    /// v2.2.6：102 首个真实音频包到达的时刻，用来打 gapFromSetup / 自动续播耗时。
    private var firstMediaAt: Double = 0
    private var videoSetupAt: Double = 0
    /// v2.2.6：点回 98313 到达的时刻，用来算「点回 → streaming」总耗时。
    private var carUIReenterAt: Double = 0
    /// 本会话用缓存帧顶车机取画面请求的次数（限 2 次，避免 r26 前那个 49 次死循环）。
    private var idrRetriesThisSession = 0
    private func startEncoding() {
        guard width > 0, height > 0, carPlay.isReady else { return }
        // Bind the negotiated link once. Per-frame main-actor tasks used to form an unbounded
        // queue before USB's own bounded gate, then catch up when the app became active again.
        // Bridge.stop invalidates its generation; stopped links also reject submissions.
        var send: (Data, Bool) -> Void
        switch videoTransport {
        case .wired:
            guard let link = wired else { return }
            send = { [weak link] bytes, keyframe in link?.sendVideo(accessUnit: bytes, keyframe: keyframe) }
        case .wireless:
            guard let link = server else { return }
            send = { [weak link] bytes, keyframe in link?.sendVideo(accessUnit: bytes, keyframe: keyframe) }
        case nil: return
        }
        // v2.0.5：把最后一个关键帧缓存住。车机点回 CarLife 时新会话第一帧不用等编码器
        // 再出一个 IDR（原来要等 1~2 秒，用户看到的就是黑屏），直接把缓存那一帧补发过去。
        let transportSend = send
        send = { [weak self] bytes, keyframe in
            transportSend(bytes, keyframe)
            guard keyframe else { return }
            DispatchQueue.main.async {
                self?.cachedIDR = bytes
                self?.cachedIDRKey = self?.activeEncodeKey
                self?.cachedIDREpoch = self?.videoEpoch ?? -1
                // v2.2.6：记下真实写入时刻，cachedAgeMs 从此用这个算。
                self?.cachedIDRAt = ProcessInfo.processInfo.systemUptime
            }
        }
        var encWidth = outputWidthOverride > 0 ? outputWidthOverride : width
        var encHeight = outputHeightOverride > 0 ? outputHeightOverride : height
        // v2.0.5r8：车机是竖屏、但手动填的是横屏尺寸（或反过来）时，按车机的方向对调，
        // 否则竖屏上就是一条被拉扁的横画面。对调只在方向冲突时发生，尺寸数字不变。
        if outputWidthOverride > 0, width > 0, height > 0,
           (encWidth > encHeight) != (width > height) {
            swap(&encWidth, &encHeight)
            log("resolution_auto_swap 车机方向=\(width > height ? "横" : "竖") 手动尺寸对调为 \(encWidth)x\(encHeight)")
        }
        encWidth = (encWidth / 2) * 2
        encHeight = (encHeight / 2) * 2
        let encFPS = outputFrameCap > 0 ? min(fps, outputFrameCap) : fps
        if encWidth != width || encHeight != height || encFPS != fps {
            log("carmix_output_override negotiated=\(width)x\(height)@\(fps) encode=\(encWidth)x\(encHeight)@\(encFPS)")
        }
        var encBitrate = outputBitrateMbps > 0 ? outputBitrateMbps * 1_000_000 : 0
        // v2.0.5r5：设置 → 性能 → 浏览器性能（自动/流畅/画质）真的改码率上限。
        switch UserDefaults.standard.string(forKey: "carmix.perf.browser") ?? "auto" {
        case "smooth": encBitrate = min(encBitrate > 0 ? encBitrate : .max, 2_500_000)
        case "quality": encBitrate = max(encBitrate, 6_000_000)
        default: break
        }
        if encBitrate > 0 {
            log("carmix_output_bitrate mbps=\(Double(encBitrate) / 1_000_000)")
        }
        // v1.8.8：参数没变就不重启桥。原来车机每次从桌面点回来都 bridge.start()，
        // start() 内部会 reset()（丢参数集、丢解码器、丢编码器），等于整个画面管线重建，
        // 这就是「退出去再进来还要重新建立画面」。现在只请求一个关键帧，画面直接续。
        let key = "\(String(describing: videoTransport))|\(encWidth)x\(encHeight)@\(encFPS)|\(encBitrate)"
        if activeEncodeKey == key {
            videoSend = send
            let nowReuse = ProcessInfo.processInfo.systemUptime
            if let idr = cachedIDR, cachedIDRKey == key, cachedIDREpoch == videoEpoch {
                send(idr, true)
                let cacheAgeMS = cachedIDRAt > 0 ? Int((nowReuse - cachedIDRAt) * 1000) : -1
                log("car_ui_instant_idr 回连立刻补发缓存关键帧 bytes=\(idr.count) epoch=\(videoEpoch) ageMs=\(cacheAgeMS)（不用等编码器）")
                // v2.2.6（用户收口单 P0-1 c）：缓存超过阈值就点名告警，别再拿假年龄判断新鲜度。
                if cacheAgeMS < 0 || cacheAgeMS > 5000 {
                    log("cached_idr_stale ageMs=\(cacheAgeMS) 缓存关键帧不新鲜，先顶一帧保出画，紧接着强制现出 IDR")
                }
            } else if cachedIDR != nil {
                cachedIDR = nil
                cachedIDRAt = 0
                log("car_ui_idr_epoch_drop 上个会话缓存的关键帧作废（epoch 变了），改等新关键帧")
            }
            // v2.2.6（P0-1 b）：缓存帧先保 2~6ms 出画，真实 IDR 并行现出、到了立刻覆盖，
            // 不让回桌面那一刻的定格帧停留到用户能看出来。
            carPlay.bridge.requestKeyFrame()
            log("carplay_encode_reused \(key) 编码器没重建，缓存帧先顶 + 已强制现出 IDR（桥仍在持续推流）")
            return
        }
        activeEncodeKey = key
        framesThisSession = 0
        idrRetriesThisSession = 0
        videoSend = send
        carPlay.bridge.start(width: encWidth, height: encHeight, fps: encFPS, bitrate: encBitrate) { frame in
            guard let bytes = frame.annexBAccessUnit() else { return }
            send(bytes, frame.keyFrame)
        }
        // Counters advance only via videoWritten, after transport writes complete.
    }

    var routingFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("CarPlay-Shadowrocket-merge.txt")
    }
    func generateRoutingFragment() {
        refreshNetwork()
        do {
            let target = targetAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            let car = target.isEmpty ? (gatewayAddress.isEmpty ? nil : gatewayAddress) : target
            let rules = try CarLifeLocalRouting(phoneAddress: localAddress, headUnitAddress: car)
            routingFragment = rules.fragment
            try routingFragment.write(to: routingFileURL, atomically: true, encoding: .utf8)
            routingStatus = "已生成 \(rules.addresses.count) 个精确地址及本机／mDNS 旁路。合并后在小火箭重连，再测试代理与 CarPlay 同时运行。"
            log("proxy_fragment_generated host_count=\(rules.addresses.count) full_profile_replaced=false")
        } catch {
            routingFragment = ""
            routingStatus = "请先加入 Wi-Fi；车机 IP 留空或填真实局域网地址，再重新生成。"
        }
    }
    func copyRoutingFragment() {
        generateRoutingFragment()
        guard !routingFragment.isEmpty else { return }
        UIPasteboard.general.string = routingFragment
        routingStatus = "分流片段已复制。只合并对应字段，不把此片段当成完整公司配置导入。"
    }

    func joinHotspot() {
        let ssid = hotspotSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else { hotspotStatus = "请先填写热点名称或到设置手动加入"; return }
        hotspotStatus = "正在加入…"
        Task { @MainActor in
            do {
                try await CarLifeHotspot.join(ssid: ssid, password: hotspotPassword, band: hotspotBand)
                hotspotStatus = "热点配置已提交，请确认 Wi-Fi 地址"; hotspotNeedsManualJoin = false
                refreshNetwork()
            } catch let error as CarLifeHotspotError {
                hotspotStatus = error.message; hotspotNeedsManualJoin = error.isEntitlementProblem
            } catch { hotspotStatus = "请到设置手动加入热点：\(error)"; hotspotNeedsManualJoin = true }
        }
    }
    func leaveHotspot() { CarLifeHotspot.disconnect(ssid: hotspotSSID); hotspotStatus = "热点配置已移除" }
    func openWiFiSettings() {
        // This supported URL opens the app's settings; iOS has no public Wi-Fi deep link.
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
    private func refreshLiveNumbers() {
        guard foreground else { return }
        uiTick += 1
        if diagnosticsVisible { stats = telemetry.snapshot() }
        applyPreviewPolicy()
        if uiTick % 15 == 0 { refreshNetwork() }
    }
    func setSettingsVisible(_ value: Bool) { settingsVisible = value; applyPreviewPolicy() }
    func setDiagnosticsVisible(_ value: Bool) {
        diagnosticsVisible = value
        if value { refreshLogSnapshot() }
        if value { stats = telemetry.snapshot() }
    }
    func showTemporaryPreview() {
        temporaryPreviewUntil = now() + 30
        carPlay.showPreview()
    }
    private func applyPreviewPolicy() {
        guard carPlay.isActive, foreground else { return }
        // 手机端要一直看得见实时画面时，只在真的离开前台才挂起，推流期间一律不挂。
        if keepPhonePreview {
            if carPlay.previewIsPaused { carPlay.showPreview() }
            return
        }
        if settingsVisible || (economyMode && status.state == .streaming && now() >= temporaryPreviewUntil) {
            carPlay.suspendPreviewOnly()
        } else if carPlay.previewIsPaused { carPlay.showPreview() }
    }
    var logFileURL: URL { fileLog.flush(); return fileLog.fileURL }
    /// CarMix 加的：日志页每次打开都从文件里取一份真实内容。
    /// 之前只有「详细日志」开关被拨动时才填 logs，平时打开永远是空的。
    func refreshLogSnapshot() { fileLog.flush(); logs = fileLog.tail(limit: 400) }

    /// 一键复制日志用：直接读文件内容，不经过分享面板（分享运行中的日志文件会闪退）。
    func logText() -> String {
        fileLog.flush()
        return (try? String(contentsOf: fileLog.fileURL, encoding: .utf8)) ?? ""
    }

    /// Clears the on-screen list and the file together, then records one marker line.
    ///
    /// Clearing both matters: the relaunch restore reads the file, so clearing only the screen
    /// would bring the old run back on the next launch. The marker proves the clear happened and
    /// gives the next log a starting point.
    func clearLogs() {
        fileLog.reset()
        logs.removeAll()
        log("log_cleared_by_user")
    }

    /// v2.0.1：给后台断言这类外部组件留一个写日志的入口。
    /// `log` 是 private，以前接不进来，2.0.0 日志里「后台断言」一条都没有、没法验证。
    func note(_ line: String) { log(line) }

    private func log(_ line: String) {
        guard diagnosticPolicy.accepts(line, at: now()) else { return }
        let stamp = Self.formatter.string(from: Date())
        let text = "[\(stamp)] \(line)"
        let urgent = line.contains("_error") || line.contains("_failed") || line.contains("session_end")
        fileLog.append(text, urgent: urgent)
        // No @Published mutation per log line. The diagnostics page loads a snapshot on entry.
    }
    private static let formatter: DateFormatter = {
        let result = DateFormatter()
        result.locale = Locale(identifier: "en_US_POSIX")
        result.calendar = Calendar(identifier: .gregorian)
        result.timeZone = .current
        result.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return result
    }()
}

/// One observer per connection generation and per transport; old delegates never update a new
/// mode's state. Wired mode runs two transports at once, so each event carries its origin and
/// the model routes the picture to the link that actually negotiated it.
private final class ProbeTransportObserver: CarLifeServerDelegate {
    enum Event {
        case status(CarLifeStatus), log(String)
        case discovery(CarLifeDiscoveryProgress)
        case negotiate(Int, Int, Int, Int, Int)
        case touch(CarLifeTouchEvent), key(CarLifeKey), keyframe, videoWritten(Int)
        case features([CarLifeReceiverFeature])
        case dataSubscription([CarLifeDataModule])
        case dataSubscriptionChange(Bool, [CarLifeDataModule])
        case videoResumed
        /// v2.3.4（补充单 P0-1）：车机连上后确认的 peer（含是否同网段、上一个值）。
        case peerConfirmed(String, Bool, String?)
    }
    let origin: CarLifeConnectionMode
    private let receive: (Event) -> Void
    init(origin: CarLifeConnectionMode, _ receive: @escaping (Event) -> Void) {
        self.origin = origin
        self.receive = receive
    }
    func serverDidUpdate(status: CarLifeStatus) { receive(.status(status)) }
    func serverDidLog(_ line: String) { receive(.log(line)) }
    func serverDidUpdateDiscovery(_ progress: CarLifeDiscoveryProgress) { receive(.discovery(progress)) }
    func serverDidNegotiate(width: Int, height: Int, fps: Int, frameWidth: Int, frameHeight: Int) {
        receive(.negotiate(width, height, fps, frameWidth, frameHeight))
    }
    func serverDidTouch(_ event: CarLifeTouchEvent) { receive(.touch(event)) }
    func serverDidReceiveFeatures(_ features: [CarLifeReceiverFeature]) { receive(.features(features)) }
    func serverDidRequestDataSubscription(_ modules: [CarLifeDataModule]) {
        receive(.dataSubscription(modules))
    }
    func serverDidChangeDataSubscription(started: Bool, modules: [CarLifeDataModule]) {
        receive(.dataSubscriptionChange(started, modules))
    }
    func serverDidKey(_ key: CarLifeKey) { receive(.key(key)) }
    func serverRequestsKeyframe() { receive(.keyframe) }
    // v2.2.3（00:25 日志）：Server/WiredLink 明明回调了 serverDidSendVideo，
    // 这里没接 → .videoWritten 永远发不出去 → framesThisSession 恒为 0 →
    // 「本会话还没发过帧」永远成立 → 车机每要一次就补发一次缓存帧，
    // 8 秒后车机判黑屏直接 peer_closed，七通道整段重连。这就是每 20 秒重连一次的根。
    func serverDidSendVideo(bytes: Int) { receive(.videoWritten(bytes)) }
    func serverDidResumeVideo() { receive(.videoResumed) }
    func serverDidConfirmPeer(_ peer: String, sameSubnet: Bool, previous: String?) {
        receive(.peerConfirmed(peer, sameSubnet, previous))
    }


}

/// v2.3.1（用户 20:50：「上次连接的声音」）：上一次 CarPlay 会话里，iOS 通过 0x5001
/// now playing 下发给我们的播放来源。只有 app / 曲名 / 艺人 / 时间，不含任何音频数据。
struct CarLifeLastSound: Codable, Equatable {
    var app: String = ""
    var title: String = ""
    var artist: String = ""
    var at: Date = Date()
    /// 这条音轨的实际参数（CarLife 协议写死的，不从别处读，避免显示与真实不符）。
    var sampleText: String = "PCM 16-bit · 48 kHz · 立体声 · 1536 kbps"
    var displayName: String {
        if !app.isEmpty { return app }
        if !title.isEmpty { return title }
        if !artist.isEmpty { return artist }
        return "未识别来源"
    }
    var detail: String {
        if !title.isEmpty, !artist.isEmpty { return "\(title) — \(artist)" }
        if !title.isEmpty { return title }
        return app.isEmpty ? "只拿到来源名，没有曲名" : "只拿到来源名"
    }
}
