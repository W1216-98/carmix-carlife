//
//  CarLifeDiag.swift
//  一次性诊断埋点：音频路由 / 流102生命周期 / 采麦 / 画中画 / IDR / 尺寸 / 元数据
//  v2.1.4：dlog 已改成走 App 统一日志通道（CarLifeDiag.sink → ProbeModel.note → 日志文件），
//  sink 未注入时退回 NSLog，不会再出现「日志只在 Console 看得到」的问题。
//

import Foundation
import AVFoundation
import CoreGraphics

// MARK: - 日志出口

/// 统一出口：优先走 App 注入的 sink（进现有日志文件），否则 NSLog 兜底。
@inline(__always)
func dlog(_ tag: String, _ msg: String) {
    let line = "[diag][\(tag)] \(msg)"
    if let sink = CarLifeDiag.sink {
        sink(line)
    } else {
        NSLog("%@", line)
    }
}

// MARK: - 主类

final class CarLifeDiag: NSObject {

    static let shared = CarLifeDiag()

    /// App 注入的统一日志落盘通道（HomeView.onAppear 里接到 ProbeModel.note）。
    /// 注意：只在 1 秒聚合 / 事件时调用，音频线程不打日志。
    static var sink: ((String) -> Void)?

    /// 总开关（上线可关）
    var enabled: Bool = true

    /// 流102 超时未重建时的回调，由业务侧实现真正的重建逻辑
    var onStream102Rebuild: (() -> Void)?

    private var started = false
    private let lock = NSLock()

    // 音频包 1 秒聚合
    private var aggReal = 0
    private var aggSilent = 0
    /// 累计真实音频包（跨秒不清零），给看门狗做基线对照。
    private var realTotal = 0
    /// 首个音频包只打一次，SETUP 102 时复位。
    private var firstPacketLogged = false
    private var aggPeak: Float = 0
    private var aggMaxBytes = 0
    private var lastRealAudioDate: Date?
    private var aggTimer: DispatchSourceTimer?
    /// v2.4.2（用户单：手动断开=输出全停）：用户主动点停止之后，音频 1 秒聚合不再出票。
    /// 之前即使画面和音频都停了，ticker 每秒还会打一行 `[diag][audio] 1s real=0 silent=0`，
    /// 用户体感就是「断了以后日志里音频一直在输出」。只停这一路，别的诊断键照常。
    private var aggSuspended = false

    // 流102 看门狗
    private var stream102TeardownAt: Date?
    private var stream102SetupAt: Date?
    /// v2.3.6（P0-4）：车机这台机器整段只发 SETUP type=110 和 type=100，**从不发 102**，
    /// 但 102 音频包一直在到（real=50）。所以 stream102SetupAt 永远 nil，
    /// first_media_audio_gap 按现有代码永远打不出来（-1 → 不打）。这里补一条 100 流时基，
    /// 让「首个真实音频包距音频流 SETUP 多久」有个能落地的时间基准。
    private var stream100SetupAt: Date?
    private var stream102SetupAtType = -1
    /// 102 缺 SETUP 只报一次。
    private var audioNoSetupLogged = false
    private var firstGapBasis = "none"
    private var stream102Timer: DispatchSourceTimer?
    private var stream102RebuildCount = 0
    /// v2.3.5：重建桩号。每触发一次重建 +1；真实音频包到达时把自己的桩号写上。
    /// 校验改成「本次重建之后有没有新包」，不再拿累计 realTotal 跟固定基线比。
    private var rebuildSeq = 0
    private var lastRealPacketSeq = 0
    /// v2.3.5 实测口径：02:35:34 SETUP type=102 gapFromTeardownMs=4858，
    /// 车机重发 102 的 SETUP 实测要 4.858 秒，原 1.2 秒窗口差四倍、每次都必然误判。
    /// 等待 8 秒（留 3 秒余量），校验 6 秒，重建上限 1 次。
    static let stream102WaitSeconds: Double = 8.0
    static let stream102VerifySeconds: Double = 6.0
    static let stream102MaxRebuilds = 1

    /// v2.4.0（P0-3）：保持态 / 点回窗口内一律不拆整条链路，只等。
    /// 由 ProbeModel 在「回桌面保持」与「点回后 10 秒」两个窗口设置，清空即恢复。
    /// 06:49:50 与 06:49:56 那两轮 diag_rebuild 就是没有这道闸，把还能顶的会话拆了。
    private var rebuildSuppressedReason: String?

    /// v2.4.0（P0-3）：设置 / 清除「不许拆链路」闸门。传 nil 表示恢复允许重建。
    func setRebuildGate(_ reason: String?) {
        lock.lock()
        let old = rebuildSuppressedReason
        rebuildSuppressedReason = reason
        lock.unlock()
        if old != reason {
            dlog("stream", "102_rebuild_gate now=\(reason ?? "clear") was=\(old ?? "clear")")
        }
    }

    // 元数据回归检测
    private var lastTitle: String?
    private var lastArtist: String?

    private override init() { super.init() }

    // MARK: 生命周期

    func start() {
        guard enabled, !started else { return }
        started = true

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(onRouteChange(_:)),
                       name: AVAudioSession.routeChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(onInterruption(_:)),
                       name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(onMediaReset(_:)),
                       name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

        startAggregation()
        dlog("boot", "CarLifeDiag started, \(sessionDesc())")
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        aggTimer?.cancel(); aggTimer = nil
        stream102Timer?.cancel(); stream102Timer = nil
        started = false
    }

    /// v2.4.2（用户单：手动断开=输出全停）：
    /// true = 用户主动断了，1 秒音频聚合不再出票；false = 重新开始投屏，恢复出票。
    /// 只关这一路 ticker，其余诊断键不受影响（否则排障时连其它日志也没了）。
    func suspendAudioAggregation(_ suspended: Bool) {
        lock.lock()
        let old = aggSuspended
        aggSuspended = suspended
        aggReal = 0; aggSilent = 0; aggPeak = 0; aggMaxBytes = 0
        lock.unlock()
        if old != suspended {
            dlog("audio", "audio_ticker \(suspended ? "suspended" : "resumed") 音频 1 秒聚合\(suspended ? "停止出票（手动断开）" : "恢复出票")")
        }
    }

    private func isAggregationSuspended() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return aggSuspended
    }

    // MARK: 系统通知

    @objc private func onRouteChange(_ n: Notification) {
        guard enabled else { return }
        let r = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
            .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
        let tag: String
        switch r {
        case .some(.routeConfigurationChange): tag = "routeConfigurationChange"
        case .some(.categoryChange):          tag = "categoryChange"
        case .some(.newDeviceAvailable):      tag = "newDeviceAvailable"
        case .some(.oldDeviceUnavailable):    tag = "oldDeviceUnavailable"
        case .some(.override):                tag = "override"
        case .some(.wakeFromSleep):           tag = "wakeFromSleep"
        case .some(.noSuitableRouteForCategory): tag = "noSuitableRouteForCategory"
        default:                              tag = "unknown(\(r?.rawValue ?? UInt.max))"
        }
        lock.lock()
        let real = aggReal
        lock.unlock()
        dlog("audio", "routeChange reason=\(tag) realAudioPackets=\(real) \(sessionDesc())")
    }

    @objc private func onInterruption(_ n: Notification) {
        guard enabled else { return }
        let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
            .flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
        let opt = (n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
        dlog("audio", "interruption type=\(type?.rawValue ?? UInt.max) options=\(opt) \(sessionDesc())")
    }

    @objc private func onMediaReset(_ n: Notification) {
        guard enabled else { return }
        dlog("audio", "mediaServicesWereReset \(sessionDesc())")
    }

    // MARK: 1 秒聚合

    private func startAggregation() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        aggTimer = t
    }

    private func tick() {
        guard enabled, !isAggregationSuspended() else { return }
        lock.lock()
        let real = aggReal, silent = aggSilent
        let peak = aggPeak, maxB = aggMaxBytes
        aggReal = 0; aggSilent = 0; aggPeak = 0; aggMaxBytes = 0
        let sinceReal = lastRealAudioDate.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
        lock.unlock()

        dlog("audio", "1s real=\(real) silent=\(silent) peak=\(String(format: "%.3f", peak)) "
             + "maxBytes=\(maxB) sinceRealMs=\(sinceReal)")
    }

    /// v2.2.9（P0-3 新 a）：给播放键状态机读「真实音频包累计数」，用于判定有效/无效触发。
    var realPacketCount: Int {
        lock.lock(); defer { lock.unlock() }
        return realTotal
    }

    /// 每个音频包到达时调用（含静音填充包）。音频线程高频调用，内部只做计数，不做 IO。
    func audioPacketArrived(streamType: Int, bytes: Int,
                            isSilentFill: Bool, peak: Float) {
        guard enabled else { return }
        lock.lock()
        var firstGap = -1
        if isSilentFill { aggSilent += 1 } else {
            aggReal += 1
            realTotal += 1
            lastRealAudioDate = Date()
            lastRealPacketSeq = rebuildSeq
            if !firstPacketLogged {
                firstPacketLogged = true
                if let base = stream102SetupAt {
                    firstGap = Int(Date().timeIntervalSince(base) * 1000)
                    firstGapBasis = "stream102"
                } else if let base = stream100SetupAt {
                    // v2.3.6：车机不发 102 SETUP，用 100 流 SETUP 当时基，并标明 basis。
                    firstGap = Int(Date().timeIntervalSince(base) * 1000)
                    firstGapBasis = "stream100"
                } else {
                    firstGap = -1
                    firstGapBasis = "none"
                }
            }
        }
        aggPeak = max(aggPeak, peak)
        aggMaxBytes = max(aggMaxBytes, bytes)
        lock.unlock()
        // v2.3.6（P0-4）：协议上「102 从未 SETUP、音频包却在到」这件事本身必须留痕，
        // 否则下轮没人看得出来是车机没发 102，只会怀疑打点没落地。
        var needNoSetupLog = false
        if !isSilentFill, !audioNoSetupLogged, stream102SetupAt == nil {
            lock.lock(); audioNoSetupLogged = true; lock.unlock()
            needNoSetupLog = true
        }
        if needNoSetupLog {
            dlog("stream", "audio_102_no_setup stream=\(streamType) 车机未发 SETUP 102，但音频包已到达（时序基准改用 100 流）")
        }
        if firstGap >= 0 {
            dlog("audio", "首个音频包到达 gapFromSetup=\(firstGap)ms bytes=\(bytes) stream=\(streamType) basis=\(firstGapBasis)")
        }
    }

    // MARK: 流102 生命周期 + 看门狗

    func stream102Teardown(types: [Int]) {
        guard enabled else { return }
        // v2.1.9（22:19 日志）：以前任何 TEARDOWN 都当成 102 断了 —— 语音 100 流每说一句
        // 就 TEARDOWN 一次，1.2 秒后就触发整条车机链路重建，把会话自己掐断（22:19:59 那次
        // 崩溃就是踩在这上面）。只有 types 里真的含 102 才进看门狗。
        guard types.contains(102) else {
            dlog("stream", "TEARDOWN types=\(types) 不含 102，不进看门狗")
            return
        }
        lock.lock()
        stream102TeardownAt = Date()
        stream102SetupAt = nil
        lock.unlock()
        dlog("stream", "102 TEARDOWN types=\(types) 进入 teardown_hold，等待重新 SETUP")
        armStream102Watchdog()
    }

    func stream102Setup(streamType: Int, format: String) {
        guard enabled else { return }
        lock.lock()
        let gap = stream102TeardownAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
        stream102SetupAt = Date()
        stream102SetupAtType = streamType
        if streamType == 100 { stream100SetupAt = Date() }
        lock.unlock()
        dlog("stream", "SETUP type=\(streamType) format=\(format) gapFromTeardownMs=\(gap)")
        if streamType == 102 {
            cancelStream102Watchdog()
            lock.lock()
            firstPacketLogged = false
            // v2.3.5：这里原来只复位 firstPacketLogged，rebuildCount 一直不清零。
            // 一旦某次会话用掉额度，这条会话后面 102 再断就再也不重建，直接静音到底且无日志。
            stream102RebuildCount = 0
            // v2.4.0（P0-1）：rebuildSeq / lastRealPacketSeq 不再清零。
            // 2.3.5-2.3.10 这两行把桩号抹平，重建后的校验就变成 0 > 0 恒假 ——
            // xingge 8.log 实测：06:49:52 首个真实音频包已到、06:49:54 解码 #100 real=51
            // 确实恢复了，06:49:56 仍判「新包=false 仍未恢复」，接着第二次 diag_rebuild 白拆一遍。
            // 桩号只增不减，校验才有意义。
            lock.unlock()
            dlog("stream", "102 重新 SETUP，重建额度复位（桩号保留 seq=\(rebuildSeq) lastReal=\(lastRealPacketSeq)）")
        }
    }

    private func armStream102Watchdog() {
        stream102Timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        // v2.3.5：1.2 秒 → 8 秒。依据 02:35:34 SETUP type=102 gapFromTeardownMs=4858，
        // 车机重发要 4.858 秒，窗口比它短就必然把正常换流当掉线，拆掉整条链路。
        t.schedule(deadline: .now() + CarLifeDiag.stream102WaitSeconds)
        t.setEventHandler { [weak self] in
            guard let self = self, self.enabled else { return }
            self.lock.lock()
            let stillDown = self.stream102SetupAt == nil
            self.lock.unlock()
            guard stillDown else { return }
            self.triggerStream102Rebuild(reason: "no_resetup_8000ms")
        }
        t.resume()
        stream102Timer = t
    }

    /// v2.3.5：重建一次，然后等 6 秒看有没有新的真实音频包；只允许 1 次，第二次失败只等不拆。
    private func triggerStream102Rebuild(reason: String) {
        lock.lock()
        // v2.4.0（P0-3）：保持态 / 点回窗口内不拆链路。缓存 IDR 还新鲜、会话可能刚回，
        // 拆了只会把用户送进「等重连」——比 102 静音本身更难接受。
        if let gate = rebuildSuppressedReason {
            lock.unlock()
            dlog("stream", "102 重建跳过 reason=\(reason) gate=\(gate) 保持态/点回窗口内不拆链路")
            return
        }
        guard stream102RebuildCount < CarLifeDiag.stream102MaxRebuilds else {
            lock.unlock()
            dlog("stream", "102 重建已用完 \(stream102RebuildCount) 次额度，只等不拆（reason=\(reason)）")
            return
        }
        stream102RebuildCount += 1
        let attempt = stream102RebuildCount
        let baselineSeq = rebuildSeq
        rebuildSeq += 1
        let packetsBefore = realTotal
        lock.unlock()
        dlog("stream", "102 重建 attempt=\(attempt) reason=\(reason) realTotal=\(packetsBefore) 窗口=\(CarLifeDiag.stream102WaitSeconds)s/\(CarLifeDiag.stream102VerifySeconds)s")
        onStream102Rebuild?()
        // v2.3.5：校验窗口 1.5 秒 → 6 秒，判据改成「本次重建之后有没有新的真实音频包」。
        // 原来拿累计 realTotal 跟固定基线比，重建要走 7 通道 + 认证 + SETUP，1.5 秒内不可能出包，
        // 必然判失败再拆一次（02:35:30 与 02:35:32 那两次就是这么连环出来的）。
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + CarLifeDiag.stream102VerifySeconds) { [weak self] in
            guard let self = self, self.enabled else { return }
            self.lock.lock()
            let lastSeq = self.lastRealPacketSeq
            let nowTotal = self.realTotal
            let done = self.stream102RebuildCount
            self.lock.unlock()
            // v2.4.0（P0-1）：判据改成「重建后真实音频包增量 > 0」，桩号只作辅证。
            // realTotal 是累加的、不随 SETUP 归零，重建前后两个数一比就判得出；
            // 06:50:02 那轮 realTotal 2318 vs 重建前 2063 正是这个口径。
            let recovered = nowTotal > packetsBefore || lastSeq > baselineSeq
            dlog("stream", "102 重建后校验 attempt=\(attempt) 新包=\(recovered) realTotal=\(nowTotal) 重建前=\(packetsBefore) "
                 + (recovered ? "已恢复" : "仍未恢复，只等不拆"))
            guard !recovered, done < CarLifeDiag.stream102MaxRebuilds else { return }
            self.triggerStream102Rebuild(reason: "rebuild_verify_failed_\(attempt)")
        }
    }

    private func cancelStream102Watchdog() {
        stream102Timer?.cancel(); stream102Timer = nil
    }

    // MARK: 会话 / 采麦 / 画中画 / IDR / 尺寸 / 元数据

    func sessionStage(_ stage: String, error: Error?) {
        guard enabled else { return }
        dlog("audio", "stage=\(stage) err=\(error?.localizedDescription ?? "-") \(sessionDesc())")
    }

    func micStage(_ stage: String, error: Error?, device: String, format: String) {
        guard enabled else { return }
        dlog("mic", "stage=\(stage) err=\(error?.localizedDescription ?? "-") "
             + "device=\(device) format=\(format) \(sessionDesc())")
    }

    func pipEvent(_ event: String, reason: String) {
        guard enabled else { return }
        dlog("pip", "event=\(event) reason=\(reason)")
    }

    func idrEvent(cachedSize: String, currentSize: String,
                  ageMs: Int, forced: Bool) {
        guard enabled else { return }
        dlog("idr", "cached=\(cachedSize) current=\(currentSize) lastIdrAgeMs=\(ageMs) "
             + "forceIDR=\(forced)")
    }

    func sizeEvent(screen: String, declared: String, render: String,
                   scale: CGFloat, offset: CGPoint) {
        guard enabled else { return }
        dlog("size", "screen=\(screen) declared=\(declared) render=\(render) "
             + "scale=\(String(format: "%.3f", scale)) offset=\(offset)")
    }

    func nowPlaying(title: String, artist: String,
                    durationMs: Int, elapsedMs: Int, status: Int) {
        guard enabled else { return }
        lock.lock()
        let prevT = lastTitle, prevA = lastArtist
        lastTitle = title.isEmpty ? prevT : title
        lastArtist = artist.isEmpty ? prevA : artist
        let cleared = title.isEmpty && (prevT?.isEmpty == false)
        lock.unlock()
        if cleared {
            dlog("meta", "元数据被清空 prevTitle=\(prevT ?? "-") "
                 + "elapsedMs=\(elapsedMs) status=\(status) durationMs=\(durationMs)")
        }
    }

    // MARK: 工具

    private func sessionDesc() -> String {
        let s = AVAudioSession.sharedInstance()
        let outs = s.currentRoute.outputs.map { "\($0.portName)|\($0.portType.rawValue)" }
        let ins  = s.currentRoute.inputs.map  { "\($0.portName)|\($0.portType.rawValue)" }
        return "cat=\(s.category.rawValue) mode=\(s.mode.rawValue) rate=\(Int(s.sampleRate)) "
            + "outs=[\(outs.joined(separator: ","))] ins=[\(ins.joined(separator: ","))]"
    }
}
