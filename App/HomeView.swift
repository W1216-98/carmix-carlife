import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var engine: ProbeModel
    @EnvironmentObject private var store: OutputStore
    @ObservedObject private var cast = BrowserCast.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("carmix.pip.onLeave") private var pipOnLeave = true
    @AppStorage("carmix.carplay.corner") private var cornerStyle = "圆角"
    @AppStorage("carmix.browser.port") private var browserPort = 8080

    @State private var showSettings = false
    @State private var showLogs = false
    @State private var showOutputs = false
    @State private var showMirror = false
    @State private var alertText: String?
    /// 开关点下去到真正连上之间有个空档，用它撑住开关，不然会自己弹回去。
    @State private var connecting = false

    private var isLocal: Bool { store.target == .local }
    private var running: Bool {
        if store.target == .browser { return engine.carPlay.isActive && cast.isRunning }
        return isLocal ? engine.carPlay.isActive : engine.isRunning
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                statusCard
                linkCard
                outputRow
                previewCard
                touchHint
                controlBar
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("CarMix-互联")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showLogs = true } label: { Image(systemName: "doc.text.magnifyingglass") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(isPresented: $showLogs) { LogView() }
            .sheet(isPresented: $showOutputs) { OutputPickerView() }
            .fullScreenCover(isPresented: $showMirror) { MirrorView() }
            .alert("提示", isPresented: Binding(get: { alertText != nil }, set: { if !$0 { alertText = nil } })) {
                Button("知道了", role: .cancel) { alertText = nil }
            } message: {
                Text(alertText ?? "")
            }
            .onAppear {
                route(store.target)
                // v2.0.1：把后台断言的日志接到引擎里，不然切后台到底有没有拿到任务票在日志里看不到。
                #if os(iOS)
                BackgroundAssertion.shared.onLog = { line in engine.note(line) }
                #endif
                // 日志里打上版本和这一版的关键开关，下次看日志能直接对上号。
                #if os(iOS)
                let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                engine.note("app_version=\(v) build=\(b) voice=mic_uplink pip=1")
                #endif
            }
            .onChange(of: store.target) { _, value in route(value) }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    // v2.0.0：切后台先给自己要一张后台任务票（学 OpenXPlay 的 background assertion），
                    // 再进原来的保活逻辑。
                    #if os(iOS)
                    BackgroundAssertion.shared.start(reason: "切后台")
                    #endif
                    if pipOnLeave { engine.backgroundedKeepingStream() } else { engine.backgrounded() }
                case .active:
                    #if os(iOS)
                    BackgroundAssertion.shared.stop()
                    #endif
                    // 回到前台：先关画中画，画面回到本机窗口，再走原来的恢复逻辑。
                    engine.carPlay.stopPictureInPicture()
                    engine.prepare()
                default:
                    break
                }
            }
        }
    }

    private var statusLine: String {
        if store.target == .browser {
            return cast.isRunning ? "浏览器输出已开启" : "浏览器输出未启动"
        }
        if isLocal { return engine.carPlay.isActive ? "本机屏幕运行中" : "本机屏幕未启动" }
        return engine.statusTitle
    }

    // MARK: - 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(running ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 9, height: 9)
                Text(statusLine)
                    .font(.headline)
                Spacer()
                Text(store.target.title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                Button {
                    refreshStatus()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("刷新启动状态")
            }
            Text(engine.phaseTitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 18) {
                infoPair("本机地址", engine.localAddress.isEmpty
                         ? (engine.phoneActsAsHotspot ? "热点未接入" : "未连接 Wi-Fi")
                         : engine.localAddress)
                infoPair("网关", engine.gatewayAddress.isEmpty ? "—" : engine.gatewayAddress)
            }
            if store.target == .browser {
                HStack(spacing: 6) {
                    Image(systemName: "safari").font(.caption)
                    Text(cast.addressHint)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                .foregroundStyle(.secondary)
            }
            if !engine.hotspotStatus.isEmpty {
                Text(engine.hotspotStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(isOn: $engine.keepPhonePreview) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("手机同时显示画面").font(.subheadline.weight(.medium))
                    Text("投给车机时手机也实时显示，不停格；关掉更省电")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(.accentColor)
            if engine.carPlay.isActive && !engine.carPlay.isReady {
                Button {
                    engine.carPlay.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        engine.startLocalCarPlay()
                    }
                } label: {
                    Label("本机 CarPlay 卡住了？点这里重启", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.medium))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 链路信息（对齐 OpenXPlay 首页那张卡）

    private var peerText: String {
        if let peer = engine.status.peer, !peer.isEmpty { return peer }
        if !engine.gatewayAddress.isEmpty { return engine.gatewayAddress }
        return engine.localAddress.isEmpty ? CWL("未连接") : engine.localAddress
    }

    private var codecText: String { "H.264 High 4.2" }

    /// 后端真实状态换成的进度，0 表示没在连、1 表示首帧已经到了。
    private var linkProgress: Double {
        switch engine.status.state {
        case .closed, .failed: return 0
        case .listening: return 0.25
        case .connected: return 0.45
        case .authenticated: return 0.6
        // 用会话累计帧数判定，不用每秒统计快照：快照常常正好读到 0，
        // 画面上明明在播（截图里 60 帧）进度却卡在 80%。
        case .streaming: return (engine.stats.frames > 0 || engine.carPlay.frames > 0) ? 1.0 : 0.8
        }
    }

    private var linkStageText: String {
        switch engine.status.state {
        case .closed, .failed: return CWL("未连接")
        case .listening: return CWL("等待车机连回来")
        case .connected: return CWL("车机已连接，正在认证")
        case .authenticated: return CWL("认证通过，正在协商画面")
        case .streaming: return (engine.stats.frames > 0 || engine.carPlay.frames > 0) ? CWL("画面已在车机播放") : CWL("等待第一帧画面")
        }
    }

    /// 滑块式链接进度条：轨道 + 白色圆头滑块，100% 变绿停在右端。
    /// 数值全部来自 engine.status / 真实帧数，不是假动画。
    private var linkProgressBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let w = max(geo.size.width, 1)
                let knob: CGFloat = 18
                let x = min(max(CGFloat(linkProgress) * (w - knob) + knob / 2, knob / 2), w - knob / 2)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                        .frame(height: 8)
                    Capsule()
                        .fill(linkProgress >= 1 ? Color.green : Color.accentColor)
                        .frame(width: max(x, 4), height: 8)
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().stroke(linkProgress >= 1 ? Color.green : Color.accentColor, lineWidth: 2))
                        .frame(width: knob, height: knob)
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        .offset(x: x - knob / 2)
                }
                .frame(height: knob)
            }
            .frame(height: 18)
            HStack {
                Text(linkStageText)
                Spacer()
                Text("\(Int((linkProgress * 100).rounded()))%")
                    .monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private var linkCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("IP 地址").font(.subheadline.weight(.semibold))
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
            }
            HStack(spacing: 8) {
                Image(systemName: running ? "checkmark.circle" : "circle.dashed")
                    .foregroundStyle(running ? .green : .secondary)
                Text("\(peerText) · \(engine.negotiated)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            HStack(spacing: 6) {
                Text("画面编码").font(.subheadline).foregroundStyle(.secondary)
                Text(codecText).font(.subheadline)
                Spacer()
            }
            Text("\(engine.negotiated) · H.264 · \(String(format: "%.0f", engine.stats.fps)) fps · \(String(format: "%.1f", engine.stats.bitrateKbps / 1000)) Mbps")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var connectionHint: String {
        if connecting && !running { return "正在连接…" }
        if running { return "已连接，关掉这个开关就断开" }
        if engine.returnedToCarUI { return "已返回 Android 桌面 · 打开开关接回画面" }
        return store.target.isReady ? "打开就开始连接" : "先切一个可用的输出"
    }

    private func refreshStatus() {
        engine.refreshNetwork()
        // 卡在「已激活但没画面」时，刷新这一下顺手把它重启，比来回开关更省事。
        if engine.carPlay.isActive && !engine.carPlay.isReady {
            engine.carPlay.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                engine.startLocalCarPlay()
            }
            alertText = "资源已重新启动，看两秒后状态是否变成运行中"
        }
    }

    private func infoPair(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.footnote.monospacedDigit())
        }
    }

    // MARK: - 当前输出

    private var outputRow: some View {
        Button { showOutputs = true } label: {
            HStack(spacing: 12) {
                Image(systemName: store.target.symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前输出").font(.subheadline.weight(.semibold))
                    Text(store.target.subtitle).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
                Spacer()
                Text(store.target.title).font(.footnote).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 画面

    private var previewRadius: CGFloat { cornerStyle == "圆角" ? 18 : 4 }

    private var previewCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: previewRadius, style: .continuous)
                .fill(Color.black)
            if engine.carPlay.isActive && engine.carPlay.frames > 0 {
                CarPlaySurfaceView(surface: engine.carPlay.surface)
                    .clipShape(RoundedRectangle(cornerRadius: previewRadius, style: .continuous))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "car.side")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.white.opacity(0.6))
                    Text(isLocal ? "点下面「开始」显示本机 CarPlay 画面" : "画面会跟随 \(store.target.title) 输出")
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.65))
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            }
        }
        .frame(height: 216)
        .overlay(alignment: .bottomTrailing) {
            if engine.carPlay.frames > 0 {
                Button { showMirror = true } label: {
                    Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(10)
            }
        }
        .overlay(alignment: .topLeading) {
            // CarMix 加的：点视频里的车辆图标经常判不准，这里给一个确定能点的入口。
            if engine.carPlay.frames > 0 && isLocal {
                Button { engine.returnToCarUI() } label: {
                    Label("回桌面", systemImage: "chevron.left")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(10)
            }
        }
        .overlay(alignment: .topTrailing) {
            if engine.carPlay.frames > 0 {
                Text("\(engine.carPlay.frames) 帧")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(10)
            }
        }
    }

    private var touchHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.tap")
                .font(.caption)
            Text(engine.carPlay.frames > 0 ? "直接在画面上点、滑，就是操作车机（触控会回传给 CarPlay）。" : "画面出来后，可以在这一块上直接点按、滑动，等于在车机上操作。")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 控制

    private var controlBar: some View {
        VStack(spacing: 10) {
            // 用户要求：这里不再是一个按钮，改成开关，避免反复点重复触发。
            // 链接进度条也放在这一块里（开关下面），是滑块式的，跟着真实握手进度走。
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: Binding(get: { running || connecting }, set: { want in
                    if want == (running || connecting) { return }
                    connecting = want
                    toggle()
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.target.isReady ? "连接" : "连接（该输出还没接通）")
                            .font(.headline)
                        Text(connectionHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(running ? .green : .accentColor)
                .onChange(of: running) { _, _ in connecting = false }
                if linkProgress > 0 || connecting || (running && linkProgress < 1) {
                    linkProgressBar
                }
            }
            .padding(16)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if !store.target.isReady {
                Text("\(store.target.title) 输出还在接入中，当前版本请先用本机投屏或有线／无线 CarLife。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func toggle() {
        guard store.target.isReady else {
            alertText = "\(store.target.title) 还没接通，下一版接入后会出现在这里。"
            return
        }
        if isLocal || store.target == .browser {
            if engine.carPlay.isActive {
                BrowserCast.shared.stop()
                BrowserCast.shared.stateProvider = nil
                engine.carPlay.stop()
            } else {
                // 声音路由必须先设好再起画面，否则本机 CarPlay 会话可能握不上、一帧都不出。
                engine.carPlay.audioRoute = engine.effectiveAudioRoute
                engine.carPlay.start(ssid: engine.hotspotSSID, password: engine.hotspotPassword,
                                 channel: UInt8(engine.sourceChannel) ?? 36, backgroundEnabled: true)
                if store.target == .browser {
                    engine.refreshNetwork()
                    // 等本机画面真的出帧再开 8080，不然网页只能一直转「重连中」。
                    waitForPictureThenCast(attempt: 0)
                }
            }
            return
        }
        if engine.returnedToCarUI {
            // 车辆按钮回的是车机桌面，CarPlay 一直连着，这里只把画面重新推回去。
            engine.resumeProjection()
            return
        }
        if engine.isRunning {
            // 用 stopByUser 而不是 stop：只有用户主动停才算"别再自动恢复"，
            // 掉线自救走的是 stop()，不会被这里连带清掉恢复标记。
            engine.stopByUser()
            engine.stopLocalCarPlay()
            return
        }
        // 这一步必须走 startProjection：它会先起本机 CarPlay，等画面就绪再自动接上 CarLife。
        // 直接调 start() 会因为本机画面还没就绪被拦下来，表现就是「点了没反应」。
        let profile = engine.hotspotSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.isEmpty {
            if store.target == .wired {
                engine.hotspotSSID = "CarLife"
                _ = engine.saveWiFiProfile()
                engine.startProjection()
            } else {
                alertText = "先去「设置 → Wi-Fi 预设」存一下车机热点名和密码（无线必须），再回来点开始。"
            }
            return
        }
        engine.startProjection()
    }

    /// 浏览器输出：本机画面出帧后才启动网页服务；30 秒还没画面就明确报错，不假装开启。
    private func waitForPictureThenCast(attempt: Int) {
        guard store.target == .browser else { return }
        if engine.carPlay.isReady && engine.carPlay.frames > 0 {
            BrowserCast.shared.stateProvider = { [weak engine] in
                guard let engine else { return [:] }
                return [
                    "ready": engine.carPlay.isReady,
                    "frames": engine.carPlay.frames,
                    "status": engine.carPlay.status.isEmpty ? engine.statusTitle : engine.carPlay.status,
                    // v2.0.5r6：网页那个齿轮面板读的就是这几个真数。
                    "width": engine.width,
                    "height": engine.height,
                    "bitrate": engine.stats.bitrateKbps,
                    "fps": engine.stats.fps
                ]
            }
            BrowserCast.shared.start(surface: engine.carPlay.surface, port: UInt16(max(1024, min(65535, browserPort))))
            return
        }
        guard attempt < 60 else {
            alertText = "本机 CarPlay 30 秒内没出画面，网页才开不起来。先回「手机镜像」确认画面能出来，再来开浏览器输出。"
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            waitForPictureThenCast(attempt: attempt + 1)
        }
    }

    private func route(_ target: OutputTarget) {
        switch target {
        case .wired: engine.selectMode(.wired)
        case .wireless: engine.selectMode(.wireless)
        default: break
        }
        engine.refreshNetwork()
    }
}

