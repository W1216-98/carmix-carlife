import Foundation

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    var nowPlayingEnabled = false
    var onNowPlaying: ((IAP2NowPlayingState) -> Void)?
    private var nowPlayingState = IAP2NowPlayingState()
    /// v2.2.5（用户 01:48 日志：now_playing_update 空标题刷屏）：空元数据只在状态变化时记一条。
    private var lastEmptyNowPlayingKey = ""
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var controlConnected = false
    private var expectsLocalControl = true
    private var routeState = IAP2RouteState()
    /// 0x5200 is retried until the first real route message arrives, because a navigation app
    /// may only start sending once it has a route.
    private var routeRetryAttempts = 0
    private var routeSubscribed = false
    /// v2.2.8（最终清单 P0-5 C2）：上一条路线更新的完整内容，同值不再落盘。
    private var lastRouteUpdateLine = ""
    private var routeUpdateDedupSkipped = 0
    /// v2.2.8（最终清单 P0-5 C3）：0x5200 重试的同秒闸，1 秒内只允许一次。
    private var lastRouteRetryAt: TimeInterval = 0
    /// Maneuver types seen this session, so one drive reveals which Apple types a navigation app
    /// actually sends and which fall outside the safe CarLife mapping.
    private var maneuverTypeCounts: [Int: Int] = [:]
    private var unmappedTypeCounts: [Int: Int] = [:]
    private var announcedSources = Set<String>()
    private var announcedRefusals = Set<String>()
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?
    /// The joined route state, so the CarLife side can forward guidance to the head unit.
    var onRouteChanged: ((IAP2RouteState) -> Void)?

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested else { return }
                // Older iPhones may finish identification before announcing CarPlay availability.
                // Keep the existing outer deadline and wait for the real availability notification.
                if self.linked && self.authenticated && self.identified { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                if !self.requested {
                    self.finish(CWL("配件识别已完成，iPhone 尚未允许启动 CarPlay。"))
                } else if self.expectsLocalControl && !self.controlConnected {
                    self.finish(CWL("未收到 CarPlay 控制连接，请检查 Wi-Fi 名称和密码后重试。兼容信道通常可保持默认值。"))
                }
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        // Tell iOS the subscription is over before the transport goes away, so it stops
        // streaming 0x5201/0x5202 for an accessory that is no longer listening.
        if active, routeSubscribed { try? send(IAP2RouteGuidance.stopUpdatesMessage()) }
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false
        routeState.reset(); routeRetryAttempts = 0; routeSubscribed = false
        logManeuverHistogram()
        maneuverTypeCounts.removeAll(); unmappedTypeCounts.removeAll()
        announcedSources.removeAll(); announcedRefusals.removeAll()
    }
    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
    }
    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        // 手机当热点时，这个 Wi-Fi 本来就是 iPhone 自己在发，再报「加入某某网络 + 信道」
        // 只会让 CarPlay 客户端去连一个它连不上的网络，所以这里只报地址和端口。
        guard !configuration.hotspotMode else {
            onLog?(CWL("热点模式：不报 Wi-Fi 加入信息，只报地址 {1}:{2}", [configuration.address, String(describing: configuration.port)]))
            try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
                deviceID: configuration.deviceID, wifi: nil))
            return
        }
        let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, wifi: wifi))
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    /// v2.3.5（P1-4）：超时前先落一份分段快照，才分得清是「端口没在听 / 本机 iAP2 没起来 /
    /// 0x4301 没发出去 / 控制连接没到」。原来只有一句「配件会话超时」，等于什么都没说。
    func diagnosticsSnapshot() -> String {
        var parts: [String] = []
        parts.append("port=\(configuration.map { String($0.port) } ?? "none")")
        parts.append("active=\(active)")
        parts.append("linked=\(linked)")
        parts.append("iap2_authenticated=\(authenticated)")
        parts.append("identified=\(identified)")
        parts.append("session_start_0x4301_sent=\(requested)")
        parts.append("control_connected=\(controlConnected)")
        parts.append("route_subscribed=\(routeSubscribed)")
        return parts.joined(separator: " ")
    }

    /// 分级原因：只报「哪一段没到」，不写「检查 Wi-Fi 名称和密码」这种误导话术。
    func timeoutDetail() -> String {
        var reasons: [String] = []
        if configuration?.port == nil { reasons.append("监听端口未就绪") }
        if !linked { reasons.append("本机 iAP2 链路未建立") }
        if !authenticated { reasons.append("iAP2 认证未完成") }
        if !identified { reasons.append("配件识别未完成") }
        if !requested { reasons.append("0x4301 未发出") }
        if !controlConnected { reasons.append("系统本机控制连接未到达") }
        if reasons.isEmpty {
            reasons.append("各段均已就绪，仅控制连接未到达；候选原因是同名 Bonjour 重复发布让 iOS 拿到旧记录（待查）")
        }
        return reasons.joined(separator: " / ")
    }

    private func finish(_ message: String) {
        onLog?("iap2_finish \(message) 快照[\(diagnosticsSnapshot())]")
        onLog?(message)
        stop()
        onFinished?(message)
    }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    /// 点了 CarPlay 首页的车辆按钮，iOS 会下发这条消息，我们要让车机回到自己的界面。
    var onRequestCarUI: (() -> Void)?

    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        if (0x5200...0x5204).contains(message.id) {
            let fields = message.parameters.map { String(format: "%04x:%d", $0.id, $0.value.count) }.joined(separator: ",")
            onLog?(String(format: "navi_iap2_rx id=0x%04X tlv_id_bytes=[%@]", message.id, fields))
        }
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID, nowPlaying: nowPlayingEnabled))
        case 0x1d02:
            identified = true
            if nowPlayingEnabled {
                nowPlayingState = IAP2NowPlayingState()
                try send(IAP2NowPlayingState.subscription())
                onLog?("now_playing_subscribed id=0x5000")
            }
            stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
            // Identification is complete, so the iPhone will now accept 0x5200.
            subscribeRouteGuidance()
            scheduleRouteRetries()
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            if controlConnected || (!expectsLocalControl && requested) { return }
            try requestSession(configuration)
            if !requested && expectsLocalControl {
                let run = generation
                for delay in [3.0, 6.0, 9.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                        do { try self.requestSession(configuration) }
                        catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
                    }
                }
            }
            requested = true
            stage(expectsLocalControl
                ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: configuration.address), String(describing: configuration.port)])
                : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
        case 0x5001:
            guard nowPlayingEnabled else { break }
            try nowPlayingState.apply(message.parameters)
            if nowPlayingState.title.isEmpty && nowPlayingState.artist.isEmpty {
                // v2.2.5：元数据被清空时 iOS 会连发多条，只记状态变化的那一条。
                let key = "\(nowPlayingState.playbackState.map(String.init) ?? "unknown")|\(nowPlayingState.durationMS)|\(nowPlayingState.updates > 0)"
                if lastEmptyNowPlayingKey != key {
                    lastEmptyNowPlayingKey = key
                    onLog?("now_playing_update 空元数据（去抖，同类只记一条）status=\(nowPlayingState.playbackState.map(String.init) ?? "unknown")")
                }
            } else {
                lastEmptyNowPlayingKey = ""
                onLog?("now_playing_update count=\(nowPlayingState.updates) title=\(nowPlayingState.title) artist=\(nowPlayingState.artist) duration_ms=\(nowPlayingState.durationMS) elapsed_ms=\(nowPlayingState.elapsedMS) status=\(nowPlayingState.playbackState.map(String.init) ?? "unknown") timed_lyrics=not_declared")
            }
            CarLifeDiag.shared.nowPlaying(title: nowPlayingState.title, artist: nowPlayingState.artist,
                                          durationMs: Int(nowPlayingState.durationMS),
                                          elapsedMs: Int(nowPlayingState.elapsedMS),
                                          status: Int(nowPlayingState.playbackState ?? 0))
            onNowPlaying?(nowPlayingState)
        case IAP2RouteGuidance.update:
            let route = try IAP2RouteGuidanceParser.parseRouteUpdate(message.parameters.reduce(into: Data()) { $0.append(try $1.encoded()) })
            // A route that ended must not leave its maneuvers cached: the next route's indices
            // can collide with them and the cluster would show the previous road.
            if let state = route.state, state.endsRoute {
                routeState.reset()
                routeSubscribed = false
            }
            routeState.apply(route)
            logRouteUpdate(route)
            announceSourceIfNeeded(route)
            // A route that starts after a previous one ended needs a fresh 0x5200: iOS rebuilds
            // its per-route state on a new start rather than on a new audio SETUP.
            if route.state == .routeSet, !routeSubscribed { subscribeRouteGuidance() }
            announceRefusalIfNeeded()
            onRouteChanged?(routeState)
        case IAP2RouteGuidance.maneuverUpdate:
            let maneuver = try IAP2RouteGuidanceParser.parseManeuver(message.parameters.reduce(into: Data()) { $0.append(try $1.encoded()) })
            routeState.apply(maneuver)
            recordManeuverType(maneuver)
            onLog?(CWL("路线机动 {1}", [maneuverSummary(maneuver)]))
            announceRefusalIfNeeded()
            onRouteChanged?(routeState)
        case IAP2RouteGuidance.laneGuidance:
            let lanes = try IAP2RouteGuidanceParser.parseLaneGuidance(message.parameters.reduce(into: Data()) { $0.append(try $1.encoded()) })
            routeState.apply(lanes)
            onLog?(CWL("车道引导 index={1} lanes={2}",
                [String(describing: lanes.laneGuidanceIndex.map(String.init) ?? "?"),
                 String(describing: lanes.lanes.count)]))
            onRouteChanged?(routeState)
        default:
            // 车辆按钮的回退请求在 0x43xx 段里：命中就回退到车机自己的界面，其余只记录。
            if (0x4302...0x43ff).contains(message.id) {
                onLog?(String(format: "iap2_request_car_ui id=0x%04X", message.id))
                onRequestCarUI?()
            } else {
                onLog?(String(format: "iap2_unknown id=0x%04X", message.id))
            }
        }
    }

    /// Sends 0x5200 once the accessory is authenticated and identified.
    private func subscribeRouteGuidance() {
        guard active, authenticated, identified, !routeSubscribed else { return }
        routeSubscribed = true
        do {
            try send(IAP2RouteGuidance.startUpdatesMessage())
            onLog?(CWL("已订阅路线引导（0x5200），等待 iPhone 回传"))
        } catch {
            routeSubscribed = false
            onLog?(CWL("路线引导订阅失败：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    private func logRouteUpdate(_ route: IAP2RouteUpdate) {
        var parts: [String] = []
        if let state = route.state { parts.append("state=\(state.rawValue)") }
        if let supports = route.sourceSupportsRouteGuidance { parts.append("supports=\(supports)") }
        if let source = route.sourceName { parts.append("source=\(source)") }
        if let road = route.currentRoadName { parts.append("road=\(road)") }
        if let distance = route.distanceToNextManeuver { parts.append("toManeuver=\(distance)m") }
        if let distance = route.distanceRemaining { parts.append("remaining=\(distance)m") }
        if !route.maneuverList.isEmpty { parts.append("maneuvers=\(route.maneuverList)") }
        if !route.unrecognised.isEmpty {
            parts.append("unknown=" + route.unrecognised.map { String(format: "0x%04X(%d)", $0.id, $0.length) }.joined(separator: ","))
        }
        // v2.2.8（最终清单 P0-5 C2）：同值路线更新去抖。2.2.7 实测同一条
        // 「state=1 toManeuver=88m remaining=2500m maneuvers=[0]」在 80 多秒里重复 89 次，
        // navi_iap2_rx 几乎 1 秒 1 条，04:09:10 单秒还挤进 13 条订阅 + 8 条路线更新。
        let line = parts.joined(separator: " ")
        if line != lastRouteUpdateLine {
            lastRouteUpdateLine = line
            onLog?(CWL("路线更新 {1}", [line]))
        } else {
            routeUpdateDedupSkipped += 1
            if routeUpdateDedupSkipped == 1 || routeUpdateDedupSkipped % 30 == 0 {
                onLog?(CWL("路线更新_dedup skipped={1} 内容未变不重复落盘", [String(describing: routeUpdateDedupSkipped)]))
            }
        }
    }

    /// One line per maneuver, including the fields that decide whether a mapping is safe.
    private func maneuverSummary(_ maneuver: IAP2Maneuver) -> String {
        var parts: [String] = []
        parts.append("index=" + (maneuver.index.map(String.init) ?? "?"))
        parts.append("type=" + String(maneuver.type?.rawValue ?? -1))
        parts.append("road=" + (maneuver.afterRoadName ?? "-"))
        parts.append("junction=" + String(maneuver.junctionType ?? -1))
        parts.append("angles=" + (maneuver.junctionElementAngles.isEmpty
            ? "none" : maneuver.junctionElementAngles.map(String.init).joined(separator: "/")))
        parts.append("exitAngle=" + String(maneuver.junctionExitAngle ?? -1))
        parts.append("drivingSide=" + String(maneuver.drivingSide?.rawValue ?? -1))
        if !maneuver.unrecognised.isEmpty {
            parts.append("unknown=" + maneuver.unrecognised.map { String(format: "0x%04X(%d)", $0.id, $0.length) }.joined(separator: ","))
        }
        return parts.joined(separator: " ")
    }

    /// Counts every maneuver type, and separately the ones with no safe CarLife mapping.
    private func recordManeuverType(_ maneuver: IAP2Maneuver) {
        let raw = maneuver.type?.rawValue ?? 255
        maneuverTypeCounts[raw, default: 0] += 1
        if CarLifeTurnKind.fromAppleManeuver(raw, leftHandTraffic: maneuver.drivingSide == .left) == nil {
            unmappedTypeCounts[raw, default: 0] += 1
        }
    }

    /// Logs the navigation app's name and whether it opts in to route guidance, once per app.
    private func announceSourceIfNeeded(_ route: IAP2RouteUpdate) {
        guard let source = route.sourceName, !announcedSources.contains(source) else { return }
        announcedSources.insert(source)
        onLog?(CWL("route_source_detected source={1} supports={2}",
            [source, String(describing: route.sourceSupportsRouteGuidance.map(String.init) ?? "unknown")]))
    }

    /// Logs why nothing is being forwarded, once per distinct reason.
    private func announceRefusalIfNeeded() {
        guard let refusal = RouteGuidanceBridge.refusal(for: routeState) else { return }
        let key = String(describing: refusal)
        guard !announcedRefusals.contains(key) else { return }
        announcedRefusals.insert(key)
        onLog?(CWL("maneuver_unmapped reason={1}", [key]))
    }

    /// Prints the maneuver type distribution when the session ends.
    private func logManeuverHistogram() {
        guard !maneuverTypeCounts.isEmpty else { return }
        let seen = maneuverTypeCounts.keys.sorted().map { "type\($0)=\(maneuverTypeCounts[$0]!)" }.joined(separator: " ")
        onLog?(CWL("maneuver_type_histogram {1}", [seen]))
        if !unmappedTypeCounts.isEmpty {
            let unmapped = unmappedTypeCounts.keys.sorted().map { "type\($0)=\(unmappedTypeCounts[$0]!)" }.joined(separator: " ")
            onLog?(CWL("maneuver_type_unmapped {1}", [unmapped]))
        }
    }

    /// Retries 0x5200 until the first real route message arrives: a navigation app may only
    /// start streaming once it has a route, and iOS ignores a request made too early.
    private func scheduleRouteRetries() {
        let run = generation
        // v2.2.6（用户收口单 P0-3）：原来是 2/4/6/8/10 秒固定轮询，导航订阅要等到第 5 次
        // （日志里 02:36:31→02:36:39 才成功，冷启动白等 8 秒）。改成短退避 + 多次，
        // 前几次压到 300~500ms，只要一有路线消息就自然停下（下面的 guard 会拦）。
        // v2.2.8（最终清单 P0-5 C3）：上一版 0.3/0.6/1.0 三条挤在同一秒里发（实测 04:09:54
        // 同秒 3 次、04:10:00 同秒 3 次、整段 14 次最高重试 8），车机只会更乱。
        // 收敛成 0.5 / 1.5 / 3.0 三步 + 同秒最多 1 次的硬闸，总次数 ≤3。
        for delay in [0.5, 1.5, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.active, self.generation == run,
                      self.routeState.update == nil, self.routeState.cachedManeuverCount == 0 else { return }
                let stamp = Date().timeIntervalSince1970
                guard stamp - self.lastRouteRetryAt >= 0.9 else { return }
                self.lastRouteRetryAt = stamp
                guard self.routeRetryAttempts < 3 else { return }
                self.routeRetryAttempts += 1
                do {
                    try self.send(IAP2RouteGuidance.startUpdatesMessage())
                    self.onLog?(CWL("路线引导订阅重试 {1}", [String(describing: self.routeRetryAttempts)]))
                } catch {
                    self.onLog?(CWL("路线引导重试失败：{1}", [String(describing: error.localizedDescription)]))
                }
            }
        }
    }
}
