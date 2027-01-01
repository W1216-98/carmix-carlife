import AVFoundation

/// Keeps CarWithin running after the user leaves the app or locks the phone.
///
/// iOS suspends a backgrounded app about 10 seconds after it stops doing declared background
/// work, which kills the CarPlay session, the browser receiver and every socket. CarPlay audio
/// only runs while the iPhone actually plays sound, and Picture in Picture is not shown on the
/// lock screen. Looping silent audio counts as playback for the `audio` background mode.
///
/// It starts in the foreground before requesting CarPlay and stays active for the session.
/// Waiting for the app to resign active can fail once the virtual CarAudio route is selected.
/// It uses `AVAudioPlayer` rather than a second
/// `AVAudioEngine`: an extra engine that restarted on configuration changes stalled every CarPlay
/// audio stream SETUP for ~8 s and broke the connection. It never changes an audio session
/// category that CarPlay audio or PiP has already chosen.
///
/// The shared audio session is the weak point: when the last CarPlay audio stream ends (a
/// navigation prompt, paused music) `CarPlayAudio` used to deactivate the session, which also
/// stopped this player, and the app was suspended ~10 s later. `CarPlayAudio` now checks
/// `holdsAudioSession` before deactivating, and a watchdog restarts the player if anything
/// else stops it.
final class BackgroundKeepAlive {
    private var player: AVAudioPlayer?
    /// AVAudioPlayer 被系统反复掐断时的兜底：AVAudioEngine + playerNode 循环播静音。
    /// engine 由音频硬件时钟驱动，路由变化、后台维护之后比 AVAudioPlayer 更能自己撑住。
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "xingge.background.audio", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var restarts = 0
    private var active = false
    /// v2.2.6（用户收口单）：被前台 App override 抢走的时刻，恢复时用来打「override → 恢复」耗时。
    private var yieldedAt: Double = 0
    /// v2.3.2（用户设置项「车机切换音源时的音乐 = 切走就暂停」）：这次中断是车机切源引起的，
    /// 记下来，中断结束时不要自动接回，等用户自己点播放。
    private var pausedForSourceSwitch = false
    /// v2.0.5r8：麦克风要拿音频 I/O 时临时让出，让出来以后再接回。
    private var paused = false
    var isRunning: Bool { onQueue { self.active && self.silentIsPlaying } }
    /// AVAudioPlayer 或引擎任一路在响就算活着。锁屏后系统会悄悄停掉 AVAudioPlayer，
    /// 但它的 isPlaying 有时仍报 true，所以引擎那一路也要看。
    private var silentIsPlaying: Bool {
        if player?.isPlaying == true { return true }
        return engine?.isRunning == true && node?.isPlaying == true
    }
    init() { queue.setSpecific(key: queueKey, value: 1) }
    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }
    var onLog: ((String) -> Void)?

    private static let lock = NSLock()
    private static var holding = false
    /// True while the keep-alive needs the shared audio session active. Read from any queue.
    static var holdsAudioSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return holding
    }
    private static func setHolding(_ value: Bool) { lock.lock(); holding = value; lock.unlock() }

    /// 是否正在「让出」音频会话给前台 App（微信录音、电话、其它播放器）。
    private static var yieldLock = NSLock()
    private static var yielding = false
    static var isYielding: Bool {
        yieldLock.lock(); defer { yieldLock.unlock() }
        return yielding
    }
    private static func setYielding(_ value: Bool) {
        yieldLock.lock(); yielding = value; yieldLock.unlock()
    }
    private func pauseForYield() {
        // 只是停下我们自己的静音播放器，不动会话、不 setActive(false)。
        player?.pause()
    }

    // v2.0.5r2：录音时把这条静音音轨让出去。
    // 2026-12-29 02:37:17 日志：车机回桌面后后台音轨一直在跑，紧接着微信发语音，
    // playAndRecord 切成功了，但麦克风引擎五次全报 2003329396 —— 同一条会话里已有
    // 一台 AVAudioEngine 在跑，再起一台采集图就起不来。参考 CarMode 只有一台引擎。
    private static let regLock = NSLock()
    private final class WeakKA { weak var value: BackgroundKeepAlive?; init(_ v: BackgroundKeepAlive) { value = v } }
    private static var instances: [WeakKA] = []
    static func standDownAllForCapture() {
        regLock.lock(); let list = instances.compactMap { $0.value }; regLock.unlock()
        for ka in list { ka.suspendForCapture() }
    }
    static func restoreAllAfterCapture() {
        regLock.lock(); let list = instances.compactMap { $0.value }; regLock.unlock()
        for ka in list { ka.resumeAfterCapture() }
    }
    private func suspendForCapture() {
        onQueue {
            guard self.active, !self.paused else { return }
            self.paused = true
            self.player?.stop(); self.player = nil
            self.node?.stop(); self.engine?.stop(); self.node = nil; self.engine = nil
            self.onLog?(CWL("后台投屏音轨让出（录音开始，先把音频会话腾出来）"))
        }
    }

    @discardableResult
    func start() -> Bool { onQueue { self.startOnQueue() } }
    private func startOnQueue() -> Bool {
        Self.regLock.lock(); Self.instances.removeAll { $0.value == nil || $0.value === self }; Self.instances.append(WeakKA(self)); Self.regLock.unlock()
        if active { return player?.isPlaying == true || play(reason: "后台维护重检") }
        Self.setHolding(true)
        guard play(reason: nil) else { Self.setHolding(false); return false }
        active = true; restarts = 0
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                if type == .began {
                    // v2.2.5（用户 01:48 日志）：01:48:32/34/37 出现 background_yield 与
                    // mic_avcapture_failed 交替 —— 我们自己正在采麦时被判成「被前台抢」，
                    // 让位动作反而把刚起来的采集栈拆掉。采集中直接忽略这次抢占。
                    // v2.3.2：用户在「车机切换音源时的音乐」里选了「切走就暂停」时，
                    // 车机切到收音机/蓝牙这类抢会话，按设置停在暂停，不自动接回。
                    if (UserDefaults.standard.string(forKey: "carmix.music.onSourceSwitch") ?? "auto") == "pause" {
                        self?.queue.async { [weak self] in
                            guard let self else { return }
                            self.pausedForSourceSwitch = true
                            self.onLog?("source_switch_music_paused 车机切走音源，按设置暂停音乐，等用户手动播放")
                            self.pauseForYield()
                        }
                        return
                    }
                    if CarPlayAudio.voiceCapturingNow {
                        self?.queue.async { [weak self] in
                            self?.onLog?("background_yield_skip 语音采集进行中，忽略这次抢占（不让位）")
                        }
                        return
                    }
                    // v2.0.5r25（用户 2026-12-30：微信语音还是不行，要「像正常用 iPhone 一样」）：
                    // 微信一录音就会把音频会话抢走。以前这里的 0.5 秒巡检会立刻把类别抢回来
                    // 并 setActive(true)，等于在微信录音中途把麦克风拆掉 —— 对方就听不到，
                    // 我们也顺带把 CarPlay 的播放路由搅乱。被打断时先让出，等中断结束再接回。
                    Self.setYielding(true)
                    self?.queue.async { [weak self] in
                        guard let self else { return }
                        // v2.2.6（用户收口单）：记下被抢的时刻，恢复时打「override → 恢复」耗时。
                        self.yieldedAt = ProcessInfo.processInfo.systemUptime
                        self.onLog?("background_yield 前台 App 抢了音频会话（微信录音这类），暂停抢回，等中断结束")
                        self.pauseForYield()
                    }
                } else {
                    Self.setYielding(false)
                    self?.queue.async { [weak self] in
                        guard let self else { return }
                        // v2.2.6：中断一结束就主动把路由和音乐拉回 CarAudio（不等 0.5 秒巡检）。
                        self.reportRouteRecovery(reason: "音频中断结束")
                        if self.pausedForSourceSwitch {
                            self.pausedForSourceSwitch = false
                            self.onLog?("source_switch_music_hold 切源暂停模式：中断结束也不自动接回，等用户点播放")
                            return
                        }
                        self.revive(reason: CWL("音频中断结束"))
                    }
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                // Every player is invalid after a media services reset; build a new one.
                self?.queue.async { [weak self] in
                    self?.player = nil; self?.revive(reason: CWL("系统媒体服务重置"))
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.active, self.player?.isPlaying != true else { return }
                    self.reportRouteRecovery(reason: "音频路由变化")
                    self.revive(reason: CWL("音频路由变化"))
                }
            }
        ]
        // Catches every other way the player can be stopped (session deactivated, category change).
        let timer = DispatchSource.makeTimerSource(queue: queue)
        var ticks = 0
        // 2 秒太慢：锁屏后被系统掐掉，2 秒一次的巡检意味着最长 2 秒空窗，
        // 而 iOS 给的后台宽限只有几秒。压到 0.5 秒，掐掉就当场接回来。
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(80))
        timer.setEventHandler { [weak self] in
            guard let self, self.active, !self.paused else { return }
            // 让出期间（前台 App 正在录音/放音）不抢会话，也不要 setCategory。
            if Self.isYielding { return }
            let session = AVAudioSession.sharedInstance()
            if session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint { return }
            if !self.silentIsPlaying || (session.category != .playback && session.category != .playAndRecord) {
                self.revive(reason: CWL("后台音频维护"))
            }
            ticks += 1
            if ticks % 30 == 0 { self.onLog?("background_health player_playing=\(self.player?.isPlaying == true)") }
        }
        watchdog = timer; timer.resume()
        // v2.0.5：对齐 CarMode 的「后台投屏音轨」。同一个东西，名字和日志都改成车机上能对上的。
        #if os(iOS)
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ", ")
        onLog?(CWL("后台投屏音轨已启动 48 kHz 双声道静音 · route={1}", [route.isEmpty ? CWL("无") : route]))
        #else
        onLog?(CWL("后台投屏音轨已启动 48 kHz 双声道静音"))
        #endif
        return true
    }

    /// 麦克风采集前临时让出音频 I/O：不 deactivate 会话，只停播放器，
    /// 否则第二个 AVAudioEngine 一定起不来（日志 02:37:17 起连续 2003329396）。
    func pauseForCapture() {
        onQueue {
            guard self.active, !self.paused else { return }
            self.paused = true
            self.player?.stop(); self.player = nil
            self.node?.stop(); self.engine?.stop(); self.node = nil; self.engine = nil
            self.onLog?(CWL("后台投屏音轨临时让出：麦克风要拿音频 I/O"))
        }
    }
    func resumeAfterCapture() {
        onQueue {
            guard self.active, self.paused else { return }
            self.paused = false
            let ok = self.play(reason: CWL("麦克风结束"))
            self.onLog?(ok ? CWL("后台投屏音轨已接回") : CWL("后台投屏音轨接回失败：Session activation failed"))
        }
    }
    func stop() { onQueue { self.stopOnQueue() } }
    private func stopOnQueue() {
        guard active else { return }
        active = false
        Self.setHolding(false)
        watchdog?.setEventHandler {}; watchdog?.cancel(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        CarPlayAudio.endMediaSession()
        onLog?(CWL("后台投屏音轨已停止"))
    }

    /// v2.2.6（用户收口单）：override / 中断结束后主动把路由与音乐拉回 CarAudio，并打恢复耗时。
    /// 旧路径只等 interruption type=0 被动恢复，日志里 02:37:00→02:37:39 就是这么空了 40 秒。
    private func reportRouteRecovery(reason: String) {
        guard yieldedAt > 0 else { return }
        let ms = Int((ProcessInfo.processInfo.systemUptime - yieldedAt) * 1000)
        yieldedAt = 0
        onLog?(CWL("audio_route_recover reason={1} ms={2} 路由与音乐主动拉回", [reason, String(ms)]))
    }

    private func revive(reason: String) {
        guard active else { return }
        restarts += 1
        var ok = play(reason: reason)
        if !ok, restarts >= 3 {
            // 连着三下都起不来（日志里「后台保持恢复失败（后台音频维护）」就是这种），
            // 说明 AVAudioPlayer 这条路已经被系统按住了，换 AVAudioEngine 循环静音撑住。
            ok = startSilentEngine()
            if ok { onLog?(CWL("后台保持切换 AVAudioEngine（第 {1} 次）", [String(describing: restarts)])) }
        }
        // Log the first few and then every 10th so a flapping session cannot flood the log.
        if restarts <= 5 || restarts % 20 == 0 {
            onLog?(ok
                ? CWL("后台投屏音轨已恢复（{1}，第 {2} 次）", [String(describing: reason), String(describing: restarts)])
                : CWL("后台投屏音轨恢复失败：Session activation failed（{1}）", [String(describing: reason)]))
        }
    }

    private func play(reason: String?) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            if reason == nil {
                onLog?(CWL("后台保持准备：类别 {1}，模式 {2}，选项 {3}，路由 {4}", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
            }
            // v2.3.9（P0-1/P0-4）：语音期间类别是 playAndRecord（热栈会话级常驻）。这个类别下
            // AVAudioPlayer 必被系统拒绝 —— 02:51:15/18/23/29/36 连续 5 次「系统拒绝播放」，
            // 而每次失败都要 setActive + setCategory 重新抢一次音频会话，同一时段 CarPlay 的
            // 102 流被拆了两次（gapFromTeardownMs=5742 / 25119），录完 25 秒才回来。
            // 音频会话本来就活着（常驻可采音），静音保活在这里没有任何意义：直接跳过、不碰会话。
            if session.category == .playAndRecord {
                if reason == nil || restarts <= 5 {
                    onLog?(CWL("后台保持跳过 reason=play_and_record_active 语音类别常驻、会话已活着，不抢会话", []))
                }
                return true
            }
            if session.category != .playback && session.category != .playAndRecord {
                // CarMix：静音保活只要 mixWithOthers，不去碰 A2DP。
                // 参考同类软件：App 自己的路由停在扬声器（Speaker），音乐由系统直接交给车机蓝牙即可。
                // 带上 .allowBluetoothA2DP 反而会在 CarPlay 会话里报 OSStatus -50。
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                // CarPlay playback may have selected this category without mixing. Silent
                // keep-alive must not request exclusive audio focus from the source iPhone.
                try session.setCategory(.playback, mode: session.mode,
                                        options: session.categoryOptions.union([.mixWithOthers]))
            }
            try session.setActive(true)
            let player = try player ?? AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.volume = 0
            self.player = player
            if player.play() { return true }
            // 实测 04:13:40/42/44 连续三条「后台保持恢复失败（后台音频维护）」：麦克风把会话切到
            // playAndRecord 再切回 playback 之后，AVAudioPlayer 第一下起不来，watchdog 每 2 秒重试也
            // 一直失败，于是 App 退后台约 10 秒被挂起、连接断开。失败时把类别和激活重新钉死再试一次。
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true, options: [])
            player.prepareToPlay()
            if player.play() { return true }
            if reason == nil || restarts <= 5 || restarts % 20 == 0 {
                onLog?(CWL("后台保持开启失败：系统拒绝播放（类别 {1}，模式 {2}，选项 {3}，路由 {4}）", [String(describing: session.category.rawValue), String(describing: session.mode.rawValue), String(describing: session.categoryOptions.rawValue), String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))]))
            }
            return false
        } catch {
            if reason == nil { onLog?(CWL("后台保持开启失败：{1}", [String(describing: error.localizedDescription)])) }
            return false
        }
    }

    /// 用 AVAudioEngine 循环播一段静音：不发声，只为把 App 钉在后台运行状态。
    /// AVAudioPlayer 在锁屏/后台维护后经常 play() 直接返回 false，engine 没这个问题。
    private func startSilentEngine() -> Bool {
        if engine?.isRunning == true, node?.isPlaying == true { return true }
        do {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let e = engine ?? AVAudioEngine()
            if node == nil {
                let n = AVAudioPlayerNode()
                e.attach(n)
                node = n
            }
            guard let n = node,
                  let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1) else { return false }
            e.connect(n, to: e.mainMixerNode, format: fmt)
            e.prepare()
            try e.start()
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44_100) else { return false }
            buf.frameLength = 44_100
            if let ch = buf.floatChannelData {
                for c in 0..<Int(fmt.channelCount) { memset(ch[c], 0, 44_100 * MemoryLayout<Float>.size) }
            }
            n.volume = 0
            n.scheduleBuffer(buf, at: nil, options: .loops, completionHandler: nil)
            n.play()
            engine = e
            return e.isRunning && n.isPlaying
        } catch {
            return false
        }
    }

    /// One second of 8 kHz mono 16-bit silence.
    private static let silentWAV: Data = {
        let rate: UInt32 = 8_000, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }()

    deinit { stop() }
}

#if os(iOS)
/// CarMix 加的：原厂蓝牙音源支持。iOS 只有在 App 自己的音频会话允许 A2DP 时，
/// 才会把音乐继续交给车机蓝牙；否则它会认为该交给 CarPlay，而 CarPlay 那边只收到静音帧。
enum SystemAudioRoute {
    static func describe() -> String {
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs
        if outs.isEmpty { return "无输出" }
        return outs.map { name(for: $0.portType) + "（" + $0.portName + "）" }.joined(separator: ", ")
    }
    static func isBluetooth() -> Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
        }
    }
    /// 蓝牙音源模式：重新激活到车机蓝牙的 A2DP 路由，返回当前路由描述。
    static func preferBluetooth() -> String {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // -50 常出现在 CarPlay 会话已经占住音频类别时，退回不指定选项再试一次。
            do {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
            } catch {
                return "设置失败：" + error.localizedDescription
            }
        }
        if !isBluetooth() {
            // 再试一次：iOS 有时要等一次路由变更才切到 A2DP。
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setActive(true)
        }
        return describe()
    }
    static func name(for type: AVAudioSession.Port) -> String {
        switch type {
        case .builtInSpeaker: return "扬声器"
        case .builtInReceiver: return "听筒"
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: return "车机蓝牙"
        case .carAudio: return "CarPlay 车载"
        case .headphones, .headsetMic: return "耳机"
        case .usbAudio: return "USB 音频"
        case .airPlay: return "AirPlay"
        default: return type.rawValue
        }
    }
}
#endif
