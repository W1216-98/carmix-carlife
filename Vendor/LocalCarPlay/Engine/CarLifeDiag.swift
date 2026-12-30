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
    private var aggPeak: Float = 0
    private var aggMaxBytes = 0
    private var lastRealAudioDate: Date?
    private var aggTimer: DispatchSourceTimer?

    // 流102 看门狗
    private var stream102TeardownAt: Date?
    private var stream102SetupAt: Date?
    private var stream102Timer: DispatchSourceTimer?
    private var stream102RebuildCount = 0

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
        guard enabled else { return }
        lock.lock()
        let real = aggReal, silent = aggSilent
        let peak = aggPeak, maxB = aggMaxBytes
        aggReal = 0; aggSilent = 0; aggPeak = 0; aggMaxBytes = 0
        let sinceReal = lastRealAudioDate.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
        lock.unlock()

        dlog("audio", "1s real=\(real) silent=\(silent) peak=\(String(format: "%.3f", peak)) "
             + "maxBytes=\(maxB) sinceRealMs=\(sinceReal)")
    }

    /// 每个音频包到达时调用（含静音填充包）。音频线程高频调用，内部只做计数，不做 IO。
    func audioPacketArrived(streamType: Int, bytes: Int,
                            isSilentFill: Bool, peak: Float) {
        guard enabled else { return }
        lock.lock()
        if isSilentFill { aggSilent += 1 } else {
            aggReal += 1
            lastRealAudioDate = Date()
        }
        aggPeak = max(aggPeak, peak)
        aggMaxBytes = max(aggMaxBytes, bytes)
        lock.unlock()
    }

    // MARK: 流102 生命周期 + 看门狗

    func stream102Teardown(types: [Int]) {
        guard enabled else { return }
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
        lock.unlock()
        dlog("stream", "SETUP type=\(streamType) format=\(format) gapFromTeardownMs=\(gap)")
        if streamType == 102 { cancelStream102Watchdog() }
    }

    private func armStream102Watchdog() {
        stream102Timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 2.5)
        t.setEventHandler { [weak self] in
            guard let self = self, self.enabled else { return }
            self.lock.lock()
            let stillDown = self.stream102SetupAt == nil
            self.lock.unlock()
            guard stillDown else { return }
            self.lock.lock()
            self.stream102RebuildCount += 1
            let k = self.stream102RebuildCount
            self.lock.unlock()
            dlog("stream", "102 超时未重建 attempt=\(k) reason=no_resetup_2500ms → 触发主动重建")
            self.onStream102Rebuild?()
        }
        t.resume()
        stream102Timer = t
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
