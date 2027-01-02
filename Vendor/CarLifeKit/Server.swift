// Socket reads run on reader workers; protocol state and ticks run on one serial queue.
import Foundation
import Network

protocol CarLifeServerDelegate: AnyObject {
    func serverDidUpdate(status: CarLifeStatus)
    func serverDidLog(_ line: String)
    func serverDidNegotiate(width: Int, height: Int, fps: Int, frameWidth: Int, frameHeight: Int)
    func serverDidTouch(_ event: CarLifeTouchEvent)
    func serverDidKey(_ key: CarLifeKey)
    func serverRequestsKeyframe()
    /// 车机自己从桌面点回 CarLife，重新要视频。
    func serverDidResumeVideo()
    func serverDidSendVideo(bytes: Int)
    func serverDidReceiveFeatures(_ features: [CarLifeReceiverFeature])
    func serverDidUpdateDiscovery(_ progress: CarLifeDiscoveryProgress)
    // Must be protocol requirements: extension-only methods statically dispatched to the
    // no-op default when WiredLink/Server held the observer as CarLifeServerDelegate.
    func serverDidRequestDataSubscription(_ modules: [CarLifeDataModule])
    func serverDidChangeDataSubscription(started: Bool, modules: [CarLifeDataModule])
    /// v2.3.4（补充单 P0-1）：车机真连上来后确认的 peer，交给上层回写档案。
    func serverDidConfirmPeer(_ peer: String, sameSubnet: Bool, previous: String?)
}

extension CarLifeServerDelegate {
    func serverDidSendVideo(bytes: Int) {}
    func serverDidReceiveFeatures(_ features: [CarLifeReceiverFeature]) {}
    func serverDidUpdateDiscovery(_ progress: CarLifeDiscoveryProgress) {}
    func serverDidRequestDataSubscription(_ modules: [CarLifeDataModule]) {}
    func serverDidChangeDataSubscription(started: Bool, modules: [CarLifeDataModule]) {}
    func serverDidConfirmPeer(_ peer: String, sameSubnet: Bool, previous: String?) {}
}

final class CarLifeServer: CarLifeSessionHost {
    private let config: CarLifeConfig
    private let info: CarLifeDeviceInfo
    weak var delegate: CarLifeServerDelegate?
    private let queue = DispatchQueue(label: "carlife.server")
    private var listeners: [Int32] = []
    private var session: CarLifeSession?
    private var peer: String?
    private var tickTimer: DispatchSourceTimer?
    private var discoveryTimer: DispatchSourceTimer?
    private var prober: CarLifeProber?
    private var responder: CarLifeQueryResponder?
    private var running = false
    private var runID = UUID()
    private(set) var status = CarLifeStatus(state: .closed)
    private(set) var localAddresses: [(name: String, address: String)] = []
    private var probeFailures = 0
    private var discoveryPlan = CarLifeDiscoveryPlan()
    /// 「返回 Android 桌面」时暂停发现广播：不停广播的话，车机 CarLife 会在十几秒后自己连回来，
    /// 看着就像点了没反应。暂停后车机端就老实停在它自己的桌面上。
    /// v2.3.10（P1）：上次成功 peer 的时间戳键名。
    private let persistentPeerAtKey = "carmix.lastPeerAt"
    private var discoveryPaused = false
    /// v2.3.10（用户合并稿 P0-3a）：发现暂停改成「多 owner + TTL 租约」。
    /// 原来只有一个 Bool：car_ui_hold 置 true、server_self_hold 直接置 false，谁最后写谁赢。
    /// 03:23:26 就是 car_ui_hold 占着，server_self_hold 翻了自己那层 —— 物理 paused 仍在，
    /// 探测停了 102 秒（18 条 listening_idle）。现在每个暂停都必须带 owner 与 TTL：
    /// 可多个叠加、全部解除才真恢复；任何 resume 必须指名解除哪个 owner，解不动记 applied=false；
    /// 租约到期自动失效并走同一条恢复执行体。
    private var pausedLeases: [String: Date] = [:]
    private var gateway: String?
    /// v2.2.9（追加单 P0-1a）：档案里记下的上次网关。本轮 11:34:49~11:35:19 网关一直 unknown，
    /// 降级时如果只靠实时 gateway 就退化成整段 253 扫描；用档案网关先做「网关+网段」小范围扫描，
    /// 网段不匹配会被 discoveryPlan 自动拒掉，不会误打。
    var fallbackGateway: String?
    /// v2.2.9（最小补丁 P0-2a）：降级后的第一波「小范围扫描」候选（网关 + 档案 peer 邻域），
    /// 打完一波就清空，后续才交给 discoveryPlan 分批扫，不是一上来全 253。
    private var escalationSeed: [String] = []
    private var probeTicks = 0
    private var lastProbeTargets: [String] = []
    /// v2.2.4（用户修改单 P2）：上次握过手的车机地址。掉线后先只探它一个，
    /// 不要把 253 个地址从头扫一遍（20:04 日志里 peer_closed 后就扫了一整轮）。
    private var preferredProbePeer: String?
    /// v2.2.9（追加单 P0-1）：单目标连续失败后强制降级到网段扫描。
    /// 本轮日志 peer_primed=192.168.1.7 → discovery_unreachable attempts=15，
    /// 15 次全打同一个地址、之后什么都不做，74 秒零连接。
    private var forcedSubnet = false
    private var escalatedPeers: [String] = []
    /// 降级时通知上层重新 advertise（让车机有机会重新建 7 通道）。
    var onDiscoveryEscalated: (() -> Void)?
    /// v2.2.7：本次 start 的时刻，用来打「启动 → 车机通道连上」的分段耗时。
    private var startedAt = Date()
    /// v2.2.5（用户 01:48 日志 P2）：把上次握过手的车机地址持久化。
    /// 冷启动 auto_resume_last_session 时直接只探这一个，不再从 192.168.1.1 扫 253 个地址
    /// （02:02:26 那次冷启动又扫了 attempted=32/253）。pair-setup 是 iPhone 侧发起的，跳不了；
    /// 能省的是这一整轮无效探测。
    private let persistentPeerKey = "carmix.lastPeer"
    /// v2.2.6（用户收口单 P0-2）：返回车机桌面后会紧跟一次 peer_closed，那期间再 poke 探测
    /// 等于「hold 声明原地保留、转头又催车机连回来」自相矛盾，也是 2~3 秒重建的一部分成因。
    /// 从这个时刻起静默 6 秒：不 poke、不重扫，只看车机自己会不会回来。
    private var holdQuietUntil = Date.distantPast
    /// v2.4.0（P0-2）：车机点回 CarLife 之后的 10 秒窗口。
    /// 窗口内：不再挂 peer_close_hold、不抑制 poke —— 用户已经点回来了，
    /// 这时再保持 5 秒只是让他多等 5 秒。
    private var reenterGraceUntil = Date.distantPast
    /// v2.3.5（P0-5）：ProbeModel 声明「车机自己关了会话也保持」时，session 结束后不再主动 poke。
    /// 02:36:08 那一轮 peer_close_hold 打了「不重建、不自动回连」，同秒却又 discovery_resumed +
    /// discovery_probe targets=.8，两条逻辑互相打架。
    private var holdPeerCloseWithoutPoke = false
    /// v2.3.6（P0-A）：hold 起点，用来算 sinceHoldMs —— 秒级时间戳撑不住「≤5s」验收。
    private var holdStartedAt: TimeInterval = 0
    /// v2.3.9（P0-3）：Server 自己声明保持时的解除期限。ProbeModel 的 5 秒兜底只在它走 hold
    /// 分支时才挂得起来，Server 自判这条路径必须自带超时，否则 hold 一旦置上就再没人清。
    private var selfHoldDeadline: Date = .distantPast
    /// v2.3.10（P0-2）：通道写失败观察窗的令牌，新的失败或新会话都会让它失效。
    private var laneDeadConfirmToken = 0
    /// v2.3.10（P0-3c）：保持期间投不进会话的帧记「缓存」而不是「丢弃」，
    /// 验收要求 car_ui_hold 期间 dropped 计数不再单调增长。
    private var videoBufferedClosedCount = 0
    /// v2.3.10（P1）：discovery_resumed reason=session_ended 的去重时间戳。
    private var lastSessionEndedResumeAt: Date = .distantPast
    private var holdQuietSuppressed = 0
    /// v2.2.6：会话已关闭后被丢弃的视频帧数（观察「补帧补到死管道」用）。
    private var videoDroppedClosedCount = 0
    private var wasAuthenticated = false
    private var externalAccessoryActive = false
    private let videoGate = CarLifeVideoGate()
    /// Set by stop(), read by every accept loop. A lock rather than `queue`, so a loop that is
    /// about to block can test it without deadlocking against stopOnQueue's wait.
    private let acceptStop = CarLifeAcceptStop()
    /// Entered once per accept loop and left when that loop returns, so stop() can wait for the
    /// loops to release the listening descriptors before the descriptors are closed.
    private var acceptGroup: DispatchGroup?
    var sourceFormatProvider: (() -> (width: Int, height: Int)?)?

    init(config: CarLifeConfig = CarLifeConfig(), info: CarLifeDeviceInfo = CarLifeDeviceInfo()) throws {
        try config.validate()
        self.config = config
        self.info = info
        gateway = config.preferredGateway
    }

    func start() throws {
        try queue.sync {
            guard !running else { return }
            // A previous stop() set this and left it set; start() is a new lifetime.
            acceptStop.resume()
            var opened: [Int32] = []
            do {
                for port in config.ports {
                    opened.append(try Self.listen(address: config.bindAddress, port: UInt16(port)))
                }
            } catch {
                for fd in opened { Darwin.close(fd) }
                throw error
            }
            listeners = opened
            videoGate.reset()
            discoveryPlan = CarLifeDiscoveryPlan()
            probeFailures = 0; probeTicks = 0; lastProbeTargets = []
            forcedSubnet = false; escalatedPeers = []; escalationSeed = []
            running = true
            runID = UUID()
            startedAt = Date()
            let id = runID
            localAddresses = CarLifeDiscovery.interfaceAddresses()
            publish(CarLifeStatus(state: .listening))
            let group = DispatchGroup()
            for (index, fd) in listeners.enumerated() {
                group.enter()
                DispatchQueue.global().async { [weak self] in
                    self?.acceptLoop(handle: fd, channel: index + 1, run: id)
                    group.leave()
                }
            }
            acceptGroup = group
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self, self.running, self.runID == id else { return }
                self.prunePausedLeases()
                self.session?.tick()
            }
            timer.resume()
            tickTimer = timer
            pausedLeases.removeAll()
            discoveryPaused = false
            if config.discovery { startDiscovery() }
            log("wireless_listening ports=\(config.ports)")
            for address in localAddresses { log("interface \(address.name) address=\(address.address)") }
        }
    }

    private func startDiscovery() {
        do { prober = try CarLifeProber() }
        catch { log("discovery_unavailable error=\(error)"); return }
        do { responder = try CarLifeQueryResponder() }
        catch { log("discovery_responder_error error=\(error)") }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: CarLifeDiscovery.intervalSeconds)
        timer.setEventHandler { [weak self] in self?.sendProbe() }
        timer.resume()
        discoveryTimer = timer
        log("discovery mode=unicast ports=\(CarLifeDiscovery.ports)")
    }

    /// v2.2.7（用户追加单）：只认私有网段的 IPv4 才是车机。回环、0.0.0.0、公网、IPv6 一律不算。
    static func isLoopbackOrNonLAN(_ address: String) -> Bool {
        if address.isEmpty { return true }
        if address == "0.0.0.0" || address.hasPrefix("127.") { return true }
        let parts = address.split(separator: ".")
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return true }
        let a = UInt8(parts[0]) ?? 0, b = UInt8(parts[1]) ?? 0
        if a == 10 { return false }
        if a == 192, b == 168 { return false }
        if a == 172, b >= 16, b <= 31 { return false }
        if a == 169, b == 254 { return false }
        return true
    }

    /// v2.2.9（最小补丁 P0-2a）：小范围扫描候选 —— 网关 + 档案 peer + 该 /24 的低址段（1~32）。
    /// 车机几乎都落在低址 DHCP 段，比全段 253 快得多。
    static func nearbyEscalationTargets(gateway: String?, peer: String?) -> [String] {
        var out: [String] = []
        func add(_ value: String?) {
            guard let value, !value.isEmpty, !isLoopbackOrNonLAN(value), !out.contains(value) else { return }
            out.append(value)
        }
        add(gateway); add(peer)
        if let anchor = gateway ?? peer, let dot = anchor.range(of: ".", options: .backwards) {
            let prefix = String(anchor[anchor.startIndex..<dot.lowerBound])
            for host in 1...32 { add("\(prefix).\(host)") }
        }
        return out
    }

    /// 内存里的探测目标同样要过一遍，脏的不再参与。
    static func viablePeerHint(_ value: String?) -> String? {
        guard let value, !value.isEmpty, !isLoopbackOrNonLAN(value) else { return nil }
        return value
    }

    private func sendProbe() {
        // v2.3.6（P0-A）：hold 期间真的停探测。2.3.5 只挡住了"多补一发"和两条日志，
        // 2 秒周期的 sendProbe 照发 —— 前三轮 hold→accept 只要 1/3/1 秒，正是我们自己的
        // 广播把车机拉回来的，不是它自己找回来的。要验"不抢道"，这里必须停。
        guard running, !externalAccessoryActive, !discoveryPaused,
              !holdPeerCloseWithoutPoke, let prober else { return }
        let own = CarLifeDiscovery.interfaceAddresses().map(\.address)
        // v2.2.5：车机一有会话就停探测（原来要等 authenticated，中间那几百毫秒还在扫 253 个地址）。
        if session == nil, peer == nil {
            // v2.2.9（最小补丁 P0-2a）：单目标失败降级的 FIRST 动作 = 网关 + 档案 peer 邻域小范围扫，
            // 一波打完再交给网段分批，避免一降级就 253 全扫、把车机应答淹掉。
            if forcedSubnet, !escalationSeed.isEmpty {
                let batch = escalationSeed
                escalationSeed = []
                let failed = prober.send(targets: batch)
                log("discovery_nearby_scan targets=\(batch.count) \(batch.prefix(6)) failed=\(failed.count) iface=\(prober.boundInterface ?? "none") gateway=\(gateway ?? fallbackGateway ?? "-")")
                return
            }
            // The build has no multicast entitlement. Do not send broadcasts or probe twice.
            // v2.2.7（用户追加单）：持久化下来的 peer 必须是局域网地址。
            // 2.2.6 实测 02:53:04 一条 channel=2、invalidPayloadLength 的本机回环连接
            // 把 carmix.lastPeer 写成了 127.0.0.1，之后 12 轮探测全打自己的回环，
            // 车机永远等不到探测包 —— 「直接连不上」就是这么来的。
            let hint = Self.viablePeerHint(preferredProbePeer)
            var stored = UserDefaults.standard.string(forKey: persistentPeerKey)
            if let s = stored, Self.isLoopbackOrNonLAN(s) {
                // v2.2.7 自愈：脏值就地清，否则装任何新包都还在探回环。
                UserDefaults.standard.removeObject(forKey: persistentPeerKey)
                log("peer_hint_purged value=\(s) 持久化的探测目标不是局域网地址，已清除")
                stored = nil
            }
            // v2.2.9（追加单 P0-1c）：探测必须从 Wi-Fi 接口出去。VPN 在时默认路由不在 en0，
            // sendto 直接失败，日志里就只剩 discovery_unreachable。
            // v2.2.9（最小补丁 P0-1a）：优先显式绑 en0（与车机同网段那条），
            // 绝不能在 gateway=unknown 时按默认路由挑到 pdp_ip0(VPN) 发出去。
            let lanCandidates = CarLifeDiscovery.attachedNetworkProvider()
            if let net = lanCandidates.first(where: { $0.interfaceName == "en0" }) ?? lanCandidates.first,
               prober.boundInterface != net.interfaceName {
                prober.bind(interface: net.interfaceName)
                log("discovery_bind_interface iface=\(net.interfaceName) address=\(net.address) bound=\(prober.boundInterface ?? "failed")")
            }
            // v2.2.9（追加单 P0-1a）：单目标连续失败就降级，别把 15 次都打同一个地址。
            let explicitNow = forcedSubnet ? nil : (hint ?? stored ?? config.targetAddress)
            let effectiveGateway = gateway ?? Self.viablePeerHint(fallbackGateway)
            discoveryPlan.update(explicit: explicitNow,
                                 gateway: effectiveGateway, own: own,
                                 networks: CarLifeDiscovery.attachedNetworkProvider())
            let targets = discoveryPlan.nextBatch()
            let progress = discoveryPlan.progress
            notify { $0.serverDidUpdateDiscovery(progress) }
            probeTicks += 1
            if probeTicks == 1 || targets != lastProbeTargets || probeTicks % 15 == 0 {
                // v2.3.5（P1-1）：gateway 字段补上落盘来源，顺手记下探测绑的接口，
                // 以后看一条就知道这轮是「网关+网段」还是「只剩整段扫」。
                log("discovery_probe mode=\(progress.manual ? "manual" : "automatic") gateway=\(progress.gateway ?? effectiveGateway ?? "unknown") fallback=\(gateway == nil ? (effectiveGateway ?? "-") : "-") iface=\(prober.boundInterface ?? "unbound") source=\(discoveryPlan.lastSource) targets=\(targets) own=\(own) round=\(progress.round) attempted=\(progress.attempted)/\(progress.total)")
                // v2.2.7（用户修正单 P1）：目标池的来源、过滤掉什么、最终几条、里面有没有回环，
                // 必须落盘，否则下次还是靠猜（2.2.6 那 12 轮 127.0.0.1 就是这么瞎的）。
                log("target_pool_validation source=\(discoveryPlan.lastSource) count=\(discoveryPlan.targets.count) rejected=\(discoveryPlan.lastRejected) has_loopback=\(discoveryPlan.targets.contains(where: CarLifeDiscoveryPlan.isLoopbackOrUnspecified)) gateway=\(progress.gateway ?? effectiveGateway ?? "unknown") iface=\(prober.boundInterface ?? "unbound") own=\(own)")
                lastProbeTargets = targets
            }
            let failed = prober.send(targets: targets)
            if !failed.isEmpty {
                probeFailures += 1
                if probeFailures <= 6 || probeFailures % 15 == 0 {
                    log("discovery_unreachable targets=\(failed) attempts=\(probeFailures)")
                }
                // v2.2.9（最小补丁 P0-2）：2 拍失败即降级（每拍 2 秒），保证 discovery_unreachable
                // 之后 ≤3 秒必有下一动作，不再等 15 次、更不停在 listening 干等 74 秒。
                if probeFailures >= 2, !forcedSubnet {
                    forcedSubnet = true
                    escalatedPeers = failed
                    let reason = prober.boundInterface == nil ? "bind_failed" : "single_target_unreachable"
                    log("discovery_escalated reason=\(reason) failures=\(probeFailures) peer=\(failed) iface=\(prober.boundInterface ?? "none") 改为网关+网段扫描并重新广播")
                    // 让上层重新 advertise，给车机机会重建 7 通道（P0-1b）。
                    escalationSeed = Self.nearbyEscalationTargets(gateway: gateway ?? Self.viablePeerHint(fallbackGateway),
                                                                  peer: preferredProbePeer ?? self.peer)
                    log("discovery_nearby_plan seed=\(escalationSeed.count) \(escalationSeed.prefix(6)) 先扫网关与档案 peer 邻域（非 253 全扫）")
                    onDiscoveryEscalated?()
                }
                if probeFailures >= 2 {
                    let hint: String
                    if gateway == nil { hint = "网关未就绪(gateway=unknown)，已用网段扫描" }
                    else if prober.boundInterface == nil { hint = "探测没绑到 Wi-Fi 接口，包可能没发出去" }
                    else { hint = "车机未响应，请确认车机已进入 CarLife 并和 iPhone 在同一 Wi-Fi" }
                    if probeFailures == 2 || probeFailures % 10 == 0 {
                        log("discovery_hint reason=\(gateway == nil ? "gateway_unknown" : (prober.boundInterface == nil ? "interface_unbound" : "peer_changed")) hint=\(hint)")
                    }
                }
            } else if probeFailures > 0 {
                // 有应答（sendto 成功且后续通道建立）就把降级状态清掉，下次仍可先打单目标。
                probeFailures = 0
            }
        }
        // Discovery is paused while the head unit is authenticated. Log the resume so a long
        // drive that dropped one channel shows the probes restarting rather than a dead UI.
        // v2.2.8（最终清单 P0-1a）：回桌面保持推送（discoveryPaused=car_ui_hold）期间
        // 连这条「发现恢复」也不再声明，否则日志和实际行为互相打架。
        // v2.3.6（P0-A）：hold 期间连"发现恢复"也不声明。2.3.5 这里只检查了
        // discoveryPaused（car_ui_hold），peer_close_hold 这条路照样打 resumed，
        // 日志和实际行为互相打架。
        if session == nil, wasAuthenticated, !discoveryPaused, !holdPeerCloseWithoutPoke {
            // v2.3.10（P1 去重）：xingge 7.log 里这一条在超时恢复后又重复出现 2 次，
            // 看着像「恢复了两次」。同一次会话收尾只应该有一条，8 秒内去重。
            let now = Date()
            if now.timeIntervalSince(lastSessionEndedResumeAt) > 8.0 {
                lastSessionEndedResumeAt = now
                log("discovery_resumed reason=session_ended")
            } else {
                log("discovery_resumed_dedup reason=session_ended sinceMs=\(Int(now.timeIntervalSince(lastSessionEndedResumeAt) * 1000))")
            }
        }
        wasAuthenticated = session?.authenticated == true
        if !discoveryPaused, let responder {
            for item in responder.drain(target: config.targetAddress, own: own) {
                log("discovery_answer peer=\(item.peer):\(item.port)")
            }
        }
    }

    /// NWPath can arrive after Start or change after joining the car hotspot. Update the
    /// preference without destroying the seven listeners or pinning a stale gateway forever.
    func updateGateway(_ value: String?) {
        queue.async { [weak self] in
            guard let self else { return }
            let changed = self.gateway != value
            self.gateway = value
            // v2.2.9（追加单 P0-1c）：网关迟到 29 秒这件事本轮实测过（11:34:50 unknown →
            // 11:35:19 才 updated）。一就绪立刻补发一次探测 + 重算目标池，不等下一个 2 秒节拍。
            if changed, value != nil, self.running, self.session == nil {
                // v2.2.9（最小补丁 P0-1b）：网关迟到 29 秒期间发出的探测全打在 gateway=unknown 上，
                // 网关一就绪就把降级状态清一次、立即按单目标重发，不等下一个 2 秒节拍、也不等下一轮。
                let wasEscalated = forcedSubnet
                forcedSubnet = false
                probeFailures = 0
                escalationSeed = []
                self.log("discovery_regateway_resend gateway=\(value ?? "-") was_escalated=\(wasEscalated) 网关就绪，立即补发一次单目标探测")
                self.sendProbe()
            }
        }
    }

    /// v2.2.8（最终清单 P0-2a）：冷启动先给一个「上轮成功 peer」当单目标，
    /// 有它就不用一上来扫 253 个地址（2.2.7 实测首连等了 16 秒）。
    func primePreferredPeer(_ value: String?) {
        queue.async { [weak self] in
            guard let self, let value, !value.isEmpty else { return }
            guard !Self.isLoopbackOrNonLAN(value) else {
                self.log("peer_prime_rejected value=\(value) 不是局域网地址")
                return
            }
            guard self.preferredProbePeer == nil else { return }
            self.preferredProbePeer = value
            self.log("peer_primed value=\(value) 冷启动先按单目标探测")
        }
    }

    /// Keep fallback listeners open, but stop redundant LAN sweeps while EA owns the screen.
    func setExternalAccessoryActive(_ active: Bool) {
        queue.async { [weak self] in
            guard let self, self.running, self.externalAccessoryActive != active else { return }
            self.externalAccessoryActive = active
            self.log("discovery_external_accessory_active=\(active)")
        }
    }

    func stop() { queue.sync { stopOnQueue() } }

    /// CarMix 加的：只断开当前车机会话、保留监听，用于“回原厂桌面”后再让车机自己连回来，
    /// 比把整个服务关掉再重建快，也不会因为重新 bind 失败而彻底连不上。
    /// 让车机回到自己的桌面，但保留这条会话（不 close、不丢 peer）。
    func notifyCarBackground(probeID: Int = 0) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.running, let session = self.session else {
                self.log("car_background_skipped reason=no_session")
                return
            }
            // v2.2.6：车机回桌面这一刻起，6 秒内不再 poke 探测（见 holdQuietUntil）。
            self.holdQuietUntil = Date().addingTimeInterval(6)
            // v2.2.8（最终清单 P0-1a）：回桌面保持推送期间，连 2 秒一次的主动探测也一起停。
            // 2.2.7 实测 04:09:03 车机 peer_closed → 04:09:05 发现重新打开 → 04:09:06 车机重连
            // → 整套 7 通道握手 3 秒，车机侧就是那段「连接中」进度条。既然声明了「不重建」，
            // 就不能一边把车机重新拉回来。listening 的 7 个端口一直开着，车机要连随时能连。
            self.pauseDiscovery(owner: "car_ui_hold", ttl: 8,
                                reason: "回桌面期间停探测，等用户点回或车机自己续会话")
            session.notifyBackgroundToCar(probeID: probeID)
        }
    }

    /// 回到车机上的 CarLife 画面时，重新宣告前台。
    func notifyCarForeground() {
        queue.async { [weak self] in
            guard let self else { return }
            // v2.4.0（P0-2）：App 内点「回到 CarPlay 画面」这条路，同样要解回桌面租约。
            // 2.3.10 把 car_ui_hold 升级成 30 秒租约后，这里只发了 65563 帧、没解租约，
            // 于是一次点回要等 30 秒才恢复探测。
            self.reenterGraceUntil = Date().addingTimeInterval(10)
            self.holdQuietUntil = .distantPast
            self.resumePaused(owner: "car_ui_hold", reason: "car_ui_foreground")
            guard self.running, let session = self.session else { return }
            session.notifyForegroundToCar()
        }
    }

    /// v2.4.0（P0-2）：车机在它自己桌面点 CarLife 图标、我们收到 98313 那一刻调用。
    /// 与 resumeDiscovery 的区别：它不受 discoveryPaused 的 guard 限制 —— 点回时
    /// 真正持有暂停的是 owner=car_ui_hold 那张租约，而会话很可能在同秒就被车机关掉了。
    func resumeDiscoveryAfterCarUIReenter() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.reenterGraceUntil = Date().addingTimeInterval(10)
            self.holdQuietUntil = .distantPast
            let unlocked = self.resumePaused(owner: "car_ui_hold", reason: "car_ui_reenter")
            // 若点回当晚会话已断、peer_close_hold 那张 5 秒租约已经挂上，一并解掉。
            // 用户已经点回来了，这时候再「等车机自己续会话」只是让他多等 5 秒。
            if self.pausedLeases["peer_close_hold"] != nil {
                self.holdPeerCloseWithoutPoke = false
                self.holdStartedAt = 0
                self.resumePaused(owner: "peer_close_hold", reason: "car_ui_reenter")
            }
            self.log("discovery_resume_after_reenter applied=\(unlocked) 点回即解除回桌面租约 owners=\(self.pausedLeases.keys.sorted()) grace=10s")
            if self.session == nil {
                self.probeTicks = 0
                self.sendProbe()
                self.log("discovery_resume_after_reenter_probe reason=car_ui_reenter 会话已断，点回当刻补一轮单目标探测")
            }
        }
    }

    func reannounceVideoInfo() {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.running, let session = self.session else { return }
            session.reannounceVideoInfo()
        }
    }

    /// 结束本次投屏。cause 带 return_to_car_ui 时顺带暂停发现广播，
    /// 这样车机端 CarLife 退回自己的桌面后不会被我们重新拉回来。
    func dropSession(cause: String) {
        queue.async { [weak self] in
            guard let self, self.running, let session = self.session else { return }
            self.log("session_dropped cause=\(cause)")
            session.close(cause: cause)
            self.session = nil
            self.peer = nil
            if cause.contains("return_to_car_ui") {
                self.pauseDiscovery(owner: "return_to_car_ui", ttl: 30,
                                    reason: "车机停在 Android 桌面，不会再自己连回来")
            }
        }
    }

    /// v2.3.5（P0-5）：由 ProbeModel 控制，车机自己关会话而 iPhone 侧 CarPlay 还在时，
    /// 声明「保持」——session 结束后不 poke、不和车机自己的重连抢道。
    func setHoldOnPeerClose(_ on: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if on != self.holdPeerCloseWithoutPoke {
                self.holdStartedAt = on ? ProcessInfo.processInfo.systemUptime : 0
            }
            self.holdPeerCloseWithoutPoke = on
            // v2.3.9（P0-3）：同步延长/作废 Server 自判那条 5 秒定时器的期限，
            // 别让它把 ProbeModel 刚声明的保持提前清掉。
            self.selfHoldDeadline = on ? Date().addingTimeInterval(5.0) : .distantPast
            // v2.3.10（P0-3a）：保持态也走同一套租约，到期由 prunePausedLeases 统一解除。
            if on {
                if self.pausedLeases["peer_close_hold"] == nil {
                    self.pauseDiscovery(owner: "peer_close_hold", ttl: 5, reason: "ProbeModel 声明保持")
                }
            } else if self.pausedLeases["peer_close_hold"] != nil {
                self.resumePaused(owner: "peer_close_hold", reason: "ProbeModel 撤销保持")
            }
        }
    }

    /// 用户要接回画面时恢复发现广播，车机端 CarLife 看到广播就会重新连上来。
    func resumeDiscovery(reason: String) {
        queue.async { [weak self] in
            guard let self, self.running, self.discoveryPaused else { return }
            // v2.3.10（P0-3a）：用户点回 = 解除全部暂停租约。
            self.clearPausedLeases(reason: "resumeDiscovery:\(reason)")
            self.log("discovery_resumed_manual reason=\(reason)")
            self.sendProbe()
        }
    }

    /// v2.3.6（P0-A）：hold ≤5 秒仍没连上时的主动恢复出口。
    /// 不能复用 resumeDiscovery —— 它的 guard 是 discoveryPaused，而 peer_close_hold
    /// 走的是另一个闸门（holdPeerCloseWithoutPoke），直接调会空转什么都不做。
    func resumeFromHold(reason: String, sinceHoldMs: Int) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            guard self.holdPeerCloseWithoutPoke else { return }
            self.holdPeerCloseWithoutPoke = false
            self.holdStartedAt = 0
            // v2.3.10（P0-3a）：只解除自己那一个 owner。car_ui_hold 仍占就物理保持暂停 ——
            // 车机停在桌面时不该把它拉回来，但也不能像 2.3.9 那样把探测永久锁死。
            self.resumePaused(owner: "peer_close_hold", reason: reason)
            // 单目标优先：有 preferredProbePeer 时只补一轮，别一恢复就重扫全网。
            self.log("peer_close_hold_timeout reason=\(reason) sinceHoldMs=\(sinceHoldMs) 超时未回连，主动恢复探测")
            self.log("discovery_resumed_manual reason=\(reason) sinceHoldMs=\(sinceHoldMs)")
            self.sendProbe()
        }
    }

    /// v2.3.10（P0-3a）：占一个暂停租约。
    private func pauseDiscovery(owner: String, ttl: TimeInterval, reason: String) {
        let existed = pausedLeases[owner] != nil
        pausedLeases[owner] = Date().addingTimeInterval(ttl)
        discoveryPaused = true
        if !existed {
            log("discovery_paused owner=\(owner) ttl=\(Int(ttl))s reason=\(reason) owners=\(pausedLeases.keys.sorted())")
        }
    }

    /// v2.3.10（P0-3a）：只解除指名的那一个 owner。解不动记 applied=false。
    @discardableResult
    private func resumePaused(owner: String, reason: String) -> Bool {
        guard pausedLeases.removeValue(forKey: owner) != nil else {
            log("discovery_resume applied=false owner=\(owner) reason=\(reason) 该 owner 不持有暂停（可能已到期或从没设过） owners=\(pausedLeases.keys.sorted())")
            return false
        }
        if pausedLeases.isEmpty {
            discoveryPaused = false
            probeTicks = 0
            log("discovery_resume applied=true owner=\(owner) reason=\(reason) 最后一个 owner 解除，物理恢复探测")
        } else {
            log("discovery_resume applied=true owner=\(owner) reason=\(reason) 仍有 owner 占用 owners=\(pausedLeases.keys.sorted()) 物理保持暂停")
        }
        return true
    }

    /// v2.3.10（P0-3a）：用户点回 / 主动恢复时一次性解除全部租约。
    private func clearPausedLeases(reason: String) {
        guard !pausedLeases.isEmpty else { return }
        let owners = pausedLeases.keys.sorted()
        pausedLeases.removeAll()
        discoveryPaused = false
        probeTicks = 0
        log("discovery_resume applied=true owner=all reason=\(reason) 解除全部暂停 owners=\(owners)")
    }

    /// v2.3.10（P0-3a）：租约到期自动失效，并走同一条恢复执行体（解锁 → 单目标 probe）。
    private func prunePausedLeases() {
        guard !pausedLeases.isEmpty else { return }
        let now = Date()
        let expired = pausedLeases.filter { $0.value <= now }.keys.sorted()
        guard !expired.isEmpty else { return }
        for owner in expired { pausedLeases.removeValue(forKey: owner) }
        log("paused_lease_expired owners=\(expired) reason=ttl")
        if expired.contains("peer_close_hold") {
            holdPeerCloseWithoutPoke = false
            holdStartedAt = 0
            log("peer_close_hold_released reason=lease_expired 租约到期，保持解除")
        }
        if pausedLeases.isEmpty {
            discoveryPaused = false
            probeTicks = 0
            log("discovery_resume applied=true owner=lease_expired 租约到期，物理恢复探测并补一轮单目标 probe")
            sendProbe()
        } else {
            log("discovery_resume applied=partial owner=lease_expired 仍有 owner 占用 owners=\(pausedLeases.keys.sorted())")
        }
    }

    var isDiscoveryPaused: Bool { discoveryPaused }
    /// v2.2.9（追加单 P1）：单目标失败已降级为网段扫描，供 listening_idle 说明卡在哪一侧。
    var isEscalated: Bool { forcedSubnet }

    /// v2.2.7（用户修正单 P1）：最近一轮实际发出去的目标，给空窗告警判断「目标池是否有效」。
    var lastProbeTargetsPublic: [String] { lastProbeTargets }

    /// CarMix：车机掉线后立刻补一轮探测包，不等 2 秒的固定周期。
    /// CarMode 的实测日志里车机 1 秒内就把 7 条通道全连回来了，靠的就是对方不停探测；
    /// 我们这侧主动再补一发，能把回连窗口压到 1 秒级。
    func pokeDiscovery(reason: String) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            if self.discoveryPaused {
                // v2.3.10（P0-3a）：主动 poke = 上层要接回画面，解除全部租约。
                self.clearPausedLeases(reason: "poke:\(reason)")
                self.log("discovery_unpaused reason=\(reason)")
            }
            self.probeTicks = 0
            // v2.2.4（P2）：这里原来会清 lastProbeTargets，等于每次掉线都从头扫；
            // 有了 preferredProbePeer 就只补一轮，别重扫全网。
            self.sendProbe()
            self.log("discovery_poked reason=\(reason) peer=\(self.peer ?? "none")")
        }
    }

    private func stopOnQueue() {
        externalAccessoryActive = false
        guard running else { return }
        running = false
        runID = UUID()
        tickTimer?.cancel(); tickTimer = nil
        discoveryTimer?.cancel(); discoveryTimer = nil
        prober?.close(); prober = nil
        responder?.close(); responder = nil
        // v2.2.7（用户追加单 P0-1）：手动停止也要把上一台车机记住，
        // 否则「停止 → 手动重开」这条路径没有单目标可探，只能被动等车机来找我们。
        if let known = peer, !Self.isLoopbackOrNonLAN(known), session?.reachedAuthenticated == true {
            preferredProbePeer = known
            UserDefaults.standard.set(known, forKey: persistentPeerKey)
            log("peer_hint_saved reason=user_stopped value=\(known)")
        }
        session?.close(cause: "user_stopped"); session = nil
        peer = nil
        // A blocked accept() never observed the old shutdown+close: the loop only left on a
        // non-EINTR error, so a restart could race a still-live loop on the same descriptor and
        // bind() answered EADDRINUSE (errno 48) on 7240. Stopping the loops first and only then
        // closing the descriptors makes a restart's bind deterministic.
        acceptStop.stop()
        _ = acceptGroup?.wait(timeout: .now() + 0.5)
        acceptGroup = nil
        for fd in listeners { shutdown(fd, SHUT_RDWR); Darwin.close(fd) }
        listeners.removeAll()
        publish(CarLifeStatus(state: .closed))
    }

    deinit { stopOnQueue() }

    private func acceptLoop(handle: Int32, channel: Int, run: UUID) {
        while !acceptStop.isStopped {
            // poll() bounds the wait so a stop is observed even when no client ever connects.
            // accept() alone blocks until a peer arrives and cannot see the stop flag.
            var descriptor = pollfd(fd: handle, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, 50)
            if ready < 0 { if errno == EINTR { continue }; return }
            if ready == 0 { continue }
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(handle, $0, &length) }
            }
            if fd < 0 { if errno == EINTR { continue }; return }
            let peer = Self.describe(address)
            queue.async { [weak self] in
                guard let self, self.running, self.runID == run else { Darwin.close(fd); return }
                self.attach(client: fd, channel: channel, peer: peer, run: run)
            }
        }
    }

    private func attach(client: Int32, channel: Int, peer: String, run: UUID) {
        // v2.2.7（用户追加单）：非局域网来源一律关掉，不建会话、不写 peer。
        // 2.2.6 实测 02:53:04 一条 channel=2、invalidPayloadLength 的本机回环连接被当成车机，
        // 落盘成探测目标之后 12 轮探测全打 127.0.0.1，车机从此连不上。
        if Self.isLoopbackOrNonLAN(peer) {
            Darwin.close(client)
            log("carlife_reject_nonlan channel=\(channel) peer=\(peer) 非局域网来源，不建会话、不写 peer")
            return
        }
        let transport = CarLifeTCPChannel(channel: channel, handle: client)
        if session != nil, self.peer != peer { transport.close(); return }
        if channel == 1, session?.ownsChannel(1) == true {
            session?.close(cause: "control_replaced")
            session = nil
        }
        let selected = session ?? makeSession(peer: peer)
        session = selected
        self.peer = peer
        // v2.2.7（用户追加单 P1 可观测）：projection_start → 车机通道连上的分段耗时。
        if channel == 1 {
            // v2.2.9（追加单 P0-1）：车机真回来了，清掉降级状态与失败计数，
            // 下次掉线仍可以先用单目标少扫一轮。
            if forcedSubnet || probeFailures > 0 {
                log("discovery_escalation_reset reason=channel_connected peer=\(peer) failures=\(probeFailures)")
            }
            forcedSubnet = false
            probeFailures = 0
            escalatedPeers = []
            escalationSeed = []
            let cost = Int(Date().timeIntervalSince(startedAt) * 1000)
            log("carlife_channel_connected channel=\(channel) peer=\(peer) since_server_start_ms=\(cost)")
            // v2.3.4（补充单 P0-1）：把「档案命中」升级成「同网段主动发现」的可观测口。
            // 车机回的源 IP 与网关同段 → 同网段命中；与上次落盘的不一样 → peer 变更（.7→.8 这种）。
            let previousPeer = preferredProbePeer ?? UserDefaults.standard.string(forKey: persistentPeerKey)
            let peerSubnet = peer.split(separator: ".").prefix(3).joined(separator: ".")
            let gatewayText = gateway ?? fallbackGateway ?? ""
            let gatewaySubnet = gatewayText.split(separator: ".").prefix(3).joined(separator: ".")
            let sameSubnet = !peerSubnet.isEmpty && (gatewaySubnet.isEmpty || peerSubnet == gatewaySubnet)
            if let previousPeer, previousPeer != peer {
                log("discovery_peer_changed previous=\(previousPeer) peer=\(peer) subnet=\(peerSubnet) same_subnet=\(sameSubnet) 车机 IP 变了，按新 peer 回写档案")
            } else if sameSubnet {
                log("discovery_same_subnet_hit peer=\(peer) subnet=\(peerSubnet) gateway=\(gatewayText.isEmpty ? "-" : gatewayText)")
            }
            notify { $0.serverDidConfirmPeer(peer, sameSubnet: sameSubnet, previous: previousPeer) }
            // v2.2.9（最小补丁 P0-2d）：车机一连上就把成功 peer / 接口 / 网关一起落盘，
            // 别等断开才记 —— 断开前被系统杀掉就白连了，下次冷启动又没单目标可探。
            preferredProbePeer = peer
            UserDefaults.standard.set(peer, forKey: persistentPeerKey)
            // v2.3.10（P1 口径）：记下「这个 peer 上一次真的连上是何时」。
            // 档案陈旧（.8→.7、same_subnet=true）时，单看 IP 分不清是刚连上还是三天前的旧值。
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: persistentPeerAtKey)
            log("peer_primed_saved value=\(peer) iface=\(prober?.boundInterface ?? "-") gateway=\(gateway ?? fallbackGateway ?? "-") 已落盘，下次冷启动按单目标探测")
        } else {
            log("carlife_channel_connected channel=\(channel) peer=\(peer)")
        }
        selected.attach(transport)
        // v2.3.9（P0-2）：心跳通道判死后立刻关管道，让读循环走同一条收尾路径
        // （hold 判定 / poke / publish），而不是继续 streaming 白送 8 秒帧。
        // 只挂在控制通道（1）上：关它才能让整条会话按统一路径收尾，且不会被后续
        // 通道的 attach 覆盖成一条次要管道的句柄。
        if channel == 1 {
            selected.onHeartbeatLaneDead = { [weak self, weak selected, weak transport] lane in
                guard let self, let selected, let transport else { return }
                self.queue.async {
                    guard self.session === selected else { return }
                    if lane == 2 {
                        // v2.3.10（用户合并稿 P0-2）：心跳这一路写失败 ≠ 整条会话死。
                        // 2.3.9 这里是直接 transport.close()，而关闭读循环只会拿到默认
                        // 初值 reason=peer_closed —— 于是「我们自己关的」在日志里被写成
                        // 「车机主动关」，三次 session_closed 全是这么来的。
                        // 现在只做通道级恢复：挂起这一路不再灌，开 5 秒静默观察窗。
                        selected.suspendLane(2, reason: "heartbeat_write_failed")
                        self.log("lane_dead_recover channel=2 action=channel_only 只挂心跳这一路、不关会话；观察 5 秒对端是否真的静默")
                        self.scheduleLaneDeadConfirm(selected: selected, transport: transport)
                    } else if lane == 1 {
                        // v2.4.1：只有控制通道（1）写失败才算会话级死亡。
                        self.log("reconnect.source=lane_dead channel=1 控制通道写失败，立即关管道走统一收尾")
                        transport.close()
                    } else {
                        // v2.4.1（回到 v2.3.5 语义）：3~7 号通道写失败只记日志，绝不关整条会话。
                        // v2.3.9 build149 之前这里是 transport.close()，于是车机回桌面后不再收音频、
                        // 我们还在灌 PCM，一个写失败就把整条会话关掉（xingge 9.log 11:39:58、
                        // 11:39:33 两次都是 audio_lane_suspect → tx_refused → session_closed）。
                        // 真掉线由心跳通道 + keepalive 判活，那条路没动。
                        self.log("lane_write_failed channel=\(lane) action=log_only 非控制通道写失败，只记日志、不关会话")
                    }
                }
            }
        }
        // The old implementation did this blocking read on `queue`, preventing channels 2..7,
        // tick() and sendVideo from ever running while channel 1 stayed open.
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let reader = CarLifeSocketReader(handle: client)
            var reason = "peer_closed"
            do {
                while let message = try CarLifeFraming.read(reader, channel: channel) {
                    let current = self.queue.sync { () -> Bool in
                        guard self.running, self.runID == run, self.session === selected,
                              selected.owns(transport), transport.isOpen else { return false }
                        selected.receive(message)
                        return true
                    }
                    if !current { break }
                }
            } catch { reason = "\(error)" }
            transport.close()
            let cause = reason
            self.queue.async {
                guard self.running, self.runID == run, self.session === selected,
                      selected.owns(transport) else { return }
                selected.close(cause: cause)
                if let known = self.peer, selected.reachedAuthenticated, !Self.isLoopbackOrNonLAN(known) {
                    self.preferredProbePeer = known
                    // v2.2.5：同时落盘，冷启动才有单目标可探。
                    // v2.2.7（用户追加单）：只有真的走过认证的会话才配写盘。
                    UserDefaults.standard.set(known, forKey: self.persistentPeerKey)
                } else if let known = self.peer {
                    self.log("peer_hint_not_stored value=\(known) authenticated=\(selected.reachedAuthenticated) 未认证的会话不作为探测目标")
                }
                self.session = nil
                self.peer = nil
                // v2.3.9（P0-3）：保持态由 Server 就地判定。ProbeModel 的 setHoldOnPeerClose
                // 是事后跨队列设置，02:52:10 这条日志打出来时它还没到 —— 结果 hold=0，
                // 紧接着 discovery_poked 没被抑制，第一轮 poke 就这么漏出去了。
                // 会话真走过认证 = iPhone 侧 CarPlay 还在、是车机自己关的会话，就该保持。
                let inReenterGrace = Date() < self.reenterGraceUntil
                if selected.reachedAuthenticated, !inReenterGrace {
                    self.holdPeerCloseWithoutPoke = true
                    self.holdStartedAt = ProcessInfo.processInfo.systemUptime
                    self.selfHoldDeadline = Date().addingTimeInterval(5.0)
                    self.log("peer_close_hold_declared_in_server authenticated=true 会话走过认证，Server 就地声明保持（不等 ProbeModel 事后置位）")
                    // v2.3.10（用户合并稿 P0-3a）：保持改成 5 秒租约，到期由 prunePausedLeases
                    // 统一解除 —— 不再自己排 asyncAfter，也不再把 discoveryPaused 一把清掉。
                    // 2.3.9 那次事故（03:23:26 正处 car_ui_hold，兜底只清 hold 不清 paused，
                    // 探测停摆 102 秒）在这种结构下不可能再发生：car_ui_hold 是另一个 owner，
                    // 解 peer_close_hold 不会动它，而它自己的租约到期会自己解除（2.4.0 起 8 秒）。
                    self.pauseDiscovery(owner: "peer_close_hold", ttl: 5,
                                        reason: "会话收尾后保持 5 秒不回连")
                } else if inReenterGrace {
                    // v2.4.0（P0-2）：车机刚点回 CarLife 就断（它点图标时会重启自己的 CarLife）。
                    // 这时候还按「等车机自己续会话」保持 5 秒，用户就得多等 5 秒才看到连上。
                    // 点回窗口内一律不保持，让下面那条分支当刻补一轮单目标探测。
                    self.log("peer_close_hold_skipped reason=car_ui_reenter 点回窗口内不保持、不抑制 poke，当刻补探测")
                }
                // A head unit that dropped one channel keeps probing and reconnecting by
                // itself; discovery was paused while the session was authenticated, so it
                // resumes here rather than leaving the UI waiting forever.
                self.publish(CarLifeStatus(state: .listening, reason: Self.describe(cause)))
                // v2.3.6（P0-A）：这句原来是硬编码 discovery_resumed=true，不管 hold 有没有
                // 生效都写 true —— 改日志文案就能"过验收"，是假修。现在按真实闸门输出。
                let willPoke = !self.holdPeerCloseWithoutPoke && Date() >= self.holdQuietUntil
                self.log("carlife_session_ended cause=\(cause) discovery_resumed=\(willPoke ? "true" : "false") hold=\(self.holdPeerCloseWithoutPoke ? 1 : 0)")
                // 掉线立刻补一轮探测，不等下一个 2 秒周期，车机才能马上发现我们。
                // v2.2.6：从「返回车机桌面」算起 6 秒内的这一次 poke 不算数 —— 那正是
                // car_ui_hold 声明「不自动回连」的窗口，催探测只会把车机过早拉回来、
                // 让点回时的首帧补到一条将被关闭的会话上。
                if Date() < self.holdQuietUntil {
                    self.holdQuietSuppressed += 1
                    self.log("discovery_poked suppressed reason=car_ui_hold count=\(self.holdQuietSuppressed) peer=\(self.peer ?? "none")")
                } else if self.holdPeerCloseWithoutPoke {
                    self.holdQuietSuppressed += 1
                    self.log("discovery_poked suppressed reason=peer_close_hold count=\(self.holdQuietSuppressed) peer=\(self.peer ?? "none") 等车机自己续会话，不抢道")
                } else {
                    self.probeTicks = 0
                    self.sendProbe()
                    self.log("discovery_poked reason=session_ended")
                }
            }
        }
    }

    /// v2.3.10（用户合并稿 P0-2）：通道写失败后的 5 秒静默观察窗。
    /// 会话级收尾只在「对端确实静默 ≥5s」之后才允许，且必然晚于通道级动作。
    /// 5 秒内只要收到一行入站数据（`lastInboundAt` 被刷新），就判「只是这一路写不通」，
    /// 会话原样保留、不重建 7 通道、不重连。
    private func scheduleLaneDeadConfirm(selected: CarLifeSession, transport: CarLifeTCPChannel) {
        laneDeadConfirmToken &+= 1
        let token = laneDeadConfirmToken
        queue.asyncAfter(deadline: .now() + 5.0) { [weak self, weak selected, weak transport] in
            guard let self, let selected, let transport else { return }
            guard self.laneDeadConfirmToken == token else { return }
            guard self.session === selected, selected.owns(transport), transport.isOpen else { return }
            let silent = Date().timeIntervalSince(selected.lastInboundAt)
            if silent < 5.0 {
                self.log("lane_dead_recovered channel=2 silentMs=\(Int(silent * 1000)) 观察窗内仍收到对端数据，只是这一路写不通，会话保留、不重连")
                return
            }
            self.log("lane_dead_escalate channel=2 silentMs=\(Int(silent * 1000)) 对端确实静默 ≥5s，才升级为会话级收尾")
            transport.close()
        }
    }

    /// A user-facing reason for a dropped session.
    static func describe(_ cause: String) -> String {
        if cause.hasPrefix("peer_closed") { return "车机已断开，正在等待重新回连" }
        if cause.hasPrefix("keepalive_refused") { return "车机长时间无响应，已结束会话并等待重新回连" }
        if cause.hasPrefix("user_stopped") { return "已停止" }
        return "车机链路已断开（\(cause)），正在等待重新回连"
    }

    private func makeSession(peer: String) -> CarLifeSession {
        CarLifeSession(peer: peer, config: config, info: info, host: self,
                       status: { [weak self] in self?.publish($0) },
                       diagnostic: { [weak self] in self?.log($0) },
                       sourceFormat: { [weak self] in self?.sourceFormatProvider?() })
    }

    func sendVideo(accessUnit: Data, keyframe: Bool = false) {
        let admission = videoGate.submit(keyframe: keyframe)
        if admission.requestKeyframe { notify { $0.serverRequestsKeyframe() } }
        guard admission.accepted else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.videoGate.complete() }
            guard self.running, self.session?.streaming == true, self.session?.video(accessUnit) == true else {
                // v2.2.6（用户收口单 P0-2）：会话已经不在（点回那次 peer_closed 之后），
                // 补帧不要再往死管道里写。这里只记个数，不再白补。
                // v2.3.10（用户合并稿 P0-3c）：按 cause 分支，不能一律算「丢弃」。
                // 保持态（回桌面保持推送）期间帧是「进缓存池等会话回来」，不是丢；
                // 验收要求 car_ui_hold 期间 dropped 计数不再单调增长。
                let holding = self.holdPeerCloseWithoutPoke || Date() < self.holdQuietUntil
                if holding {
                    self.videoBufferedClosedCount += 1
                    if self.videoBufferedClosedCount == 1 || self.videoBufferedClosedCount % 30 == 0 {
                        self.log("video_buffered reason=car_ui_hold_keep total=\(self.videoBufferedClosedCount) keyframe=\(keyframe) 保持推送：帧进缓存池、会话回来补 IDR，不计丢弃")
                    }
                } else {
                    self.videoDroppedClosedCount += 1
                    if self.videoDroppedClosedCount == 1 || self.videoDroppedClosedCount % 30 == 0 {
                        self.log("video_dropped reason=session_closed total=\(self.videoDroppedClosedCount) keyframe=\(keyframe) 链路已死，停出帧")
                    }
                }
                return
            }
            self.notify { $0.serverDidSendVideo(bytes: accessUnit.count) }
        }
    }
    var isStreaming: Bool { queue.sync { session?.streaming ?? false } }

    /// 无线模式把 CarPlay 解出的 PCM 送进 CarLife 音频道。
    /// 以前只有有线走 WiredLink.sendPCM，无线这条路根本没接汇点，所以「随画面传输」在 Wi-Fi 下必静音。
    private var pcmSent = 0
    func sendPCM(_ lane: CarLifeAudioLane, data: Data?, timestamp: UInt32 = 0) {
        guard let data, !data.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, self.running, let session = self.session,
                  session.sendPCM(lane, data: data, timestamp: timestamp) else { return }
            self.pcmSent += 1
            if self.pcmSent == 1 || self.pcmSent % 500 == 0 {
                self.log("pcm_lane_sent count=\(self.pcmSent) bytes=\(data.count) transport=wireless")
            }
        }
    }

    /// NAVI_NEXT_TURN_INFO, written on the session queue like every other control message.
    func sendNextTurn(_ info: CarLifeNextTurnInfo) -> Bool {
        queue.sync { session?.sendNextTurn(info) ?? false }
    }
    func nudgeNavigationFocus() -> Bool {
        queue.sync { session?.nudgeNavigationFocus() ?? false }
    }
    /// v2.0.1：车机没订阅导航时重播导航模块开始，给它一次重新订阅的机会。
    func retryNavigationAnnounce() -> Bool {
        queue.sync { session?.retryNavigationAnnounce() ?? false }
    }

    func sendAssistantGuide(_ info: CarLifeAssistantGuideInfo) -> Bool {
        queue.sync { session?.sendAssistantGuide(info) ?? false }
    }

    func sessionDidNegotiateVideo(width: Int, height: Int, fps: Int, frameWidth: Int, frameHeight: Int) {
        notify { $0.serverDidNegotiate(width: width, height: height, fps: fps, frameWidth: frameWidth, frameHeight: frameHeight) }
    }
    func sessionRequestsKeyframe() { notify { $0.serverRequestsKeyframe() } }
    func sessionDidResumeVideo() { notify { $0.serverDidResumeVideo() } }
    func sessionDidTouch(_ event: CarLifeTouchEvent) { notify { $0.serverDidTouch(event) } }
    func sessionDidReceiveFeatures(_ features: [CarLifeReceiverFeature]) { notify { $0.serverDidReceiveFeatures(features) } }
    func sessionDidRequestDataSubscription(_ modules: [CarLifeDataModule]) {
        notify { $0.serverDidRequestDataSubscription(modules) }
    }
    func sessionDidChangeDataSubscription(started: Bool, modules: [CarLifeDataModule]) {
        notify { $0.serverDidChangeDataSubscription(started: started, modules: modules) }
    }
    func sessionDidKey(_ key: CarLifeKey) { notify { $0.serverDidKey(key) } }
    private func publish(_ status: CarLifeStatus) { self.status = status; notify { $0.serverDidUpdate(status: status) } }
    private func log(_ line: String) { notify { $0.serverDidLog(line) } }
    private func notify(_ action: @escaping (CarLifeServerDelegate) -> Void) {
        DispatchQueue.main.async { [weak self] in if let delegate = self?.delegate { action(delegate) } }
    }

    private static func listen(address: String, port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CarLifeServerError.socketFailed(errno) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var bound = sockaddr_in()
        bound.sin_family = sa_family_t(AF_INET)
        bound.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bound.sin_port = port.bigEndian
        bound.sin_addr.s_addr = inet_addr(address)
        let result = withUnsafePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, Darwin.listen(fd, 4) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw CarLifeServerError.bindFailed(port: Int(port), errno: code)
        }
        return fd
    }
    private static func describe(_ address: sockaddr_in) -> String {
        var address = address
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &address.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
        return String(cString: text)
    }
}

enum CarLifeServerError: Error, Equatable {
    case socketFailed(Int32)
    case bindFailed(port: Int, errno: Int32)
}

/// One stop latch shared by every accept loop of one CarLifeServer lifetime.
///
/// stop() must be able to make a loop blocked in accept() leave. Closing the listening
/// descriptor is not enough: the loop retries on EINTR, and a restart's bind() can then race a
/// loop that still holds the descriptor, producing EADDRINUSE on 7240 and silently disabling
/// the whole listener and discovery subsystem for the run.
final class CarLifeAcceptStop {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() { lock.lock(); stopped = true; lock.unlock() }
    func resume() { lock.lock(); stopped = false; lock.unlock() }
}
