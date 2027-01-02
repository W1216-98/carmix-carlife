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
            // v2.0.5r24：整页改成可滚动。之前是死 VStack，屏幕放不下时 SwiftUI 会把
            // 预览卡压成一个小方框（用户：「搞那么大个按钮在这里我怎么看 iPhone 上的实时画布」）。
            // 现在是：预览卡占满宽度 16:9 且永远优先，按钮缩到小尺寸放到最下面。
            ScrollView {
                VStack(spacing: 14) {
                    // v2.2.1（用户 2026-12-30 23:06 截图）：把「正在发送 / 本机地址 / 网关 /
                    // 请加入车机热点 / 手机同时显示画面」这张状态卡挪到最下面，其余卡片整体上移，
                    // 启动大圆放在页面中段居中。
                    linkCard
                    outputRow
                    controlBar
                    previewCard
                    touchHint
                    statusCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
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
                // v2.1.4：诊断埋点的日志出口接到同一个落盘通道，[diag] 行才会进日志文件。
                // v2.1.9（22:18 日志）：diag 的 1 秒聚合跑在后台队列，直接调 engine.note
                // 就是跨线程碰 @MainActor 的 ProbeModel —— 22:19:59 之后 1s 聚合行整段消失、
                // 5 秒后冷启动打出 last_exit=abnormal，就是这里炸的。统一派发到主线程。
                CarLifeDiag.sink = { line in
                    if Thread.isMainThread { engine.note(line) }
                    else { DispatchQueue.main.async { engine.note(line) } }
                }
                CarLifeDiag.shared.start()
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

    /// 真实状态换成 1…10 段：车机链路是一步一步来的，段位也按真实握手推进，
    /// 不做假动画。0 表示开关还没打开。
    private var linkStage10: Int {
        switch engine.status.state {
        case .closed, .failed: return 0
        case .listening: return 1
        case .connected: return 2
        case .authenticated:
            // 认证过了：有没有协商出画面尺寸，决定是第 3 段还是第 4 段。
            return engine.negotiated.contains("x") ? 4 : 3
        case .streaming:
            let frames = engine.carPlay.frames
            // v2.2.1（用户 23:06 截图）：连上了还卡在 ⑥ 60%，因为后面几段在等
            // 码率统计 / peer 字段 / isReady 这些内部标记，它们经常一直不置位。
            // 用户的要求很明确：只要真的连上车机、画面在走，就显示 100%。
            // 判定就一条 —— 车机会话已建立且已经有画面帧送出去。
            if frames > 0 { return 10 }
            return 5
        }
    }

    private var linkStageText: String {
        switch linkStage10 {
        case 0: return CWL("还没开始，打开下面的开关")
        case 1: return CWL("① 正在监听，等车机发现")
        case 2: return CWL("② 车机已连上，正在认证")
        case 3: return CWL("③ 认证通过，等画面协商")
        case 4: return CWL("④ 画面协商完成（\(engine.negotiated)）")
        case 5: return CWL("⑤ 编码器已起，等首帧")
        case 6: return CWL("⑥ 首帧已送车机，等它解码")
        case 7: return CWL("⑦ 画面在走，正在接声音")
        case 8: return CWL("⑧ 声音通道已接通")
        case 9: return CWL("⑨ 导航与触控就绪")
        default: return CWL("⑩ 画面 / 声音 / 导航全部就绪")
        }
    }

    /// 十段实时链路条：1…10 一格一格往前跑，当前格里有滑块在跑。
    /// 底色透明（ultraThinMaterial），放在「连接」开关那一块里面。
    private var linkProgressBar: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
            let stage = linkStage10
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.0)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 3) {
                    ForEach(1...10, id: \.self) { index in
                        geometrySegment(index: index, stage: stage, phase: phase)
                    }
                }
                .frame(height: 10)
                HStack {
                    Text(linkStageText)
                    Spacer()
                    Text("\(stage)/10")
                        .monospacedDigit()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func geometrySegment(index: Int, stage: Int, phase: Double) -> some View {
        let done = index <= stage
        let current = index == stage
        return GeometryReader { geo in
            let w = max(geo.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(done ? 0.12 : 0.18))
                if done {
                    Capsule()
                        .fill(stage >= 10 ? Color.green : Color.accentColor)
                        .opacity(index < stage ? 1.0 : 0.55)
                }
                if current, stage < 10 {
                    // 当前这一格里跑动的滑块：真实"在跑"的观感，不是假百分比。
                    Capsule()
                        .fill(Color.white.opacity(0.85))
                        .frame(width: max(6, w * 0.42))
                        .offset(x: (w - max(6, w * 0.42)) * CGFloat(phase))
                }
            }
        }
        .frame(height: 10)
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
            gatewayHistoryRow
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// v2.3.0：连接过的网关留在这里（IP 地址卡下面），可逐条手动删除。
    private var gatewayHistoryRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("历史网关").font(.footnote).foregroundStyle(.secondary)
                if !engine.gatewayHistory.isEmpty {
                    Text("\(engine.gatewayHistory.count)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                }
                Spacer()
            }
            if engine.gatewayHistory.isEmpty {
                Text("连上过一次车机后，这里会留下网关，可手动删除")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(engine.gatewayHistory, id: \.self) { gateway in
                            HStack(spacing: 6) {
                                Text(gateway).font(.footnote.monospacedDigit())
                                Button {
                                    engine.forgetGatewayHistory(gateway)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("删除网关 \(gateway)")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(uiColor: .tertiarySystemGroupedBackground), in: Capsule())
                        }
                    }
                    .padding(.vertical, 1)
                }
                .frame(height: 32)
            }
        }
        .padding(.top, 4)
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

    /// v2.0.5r20：预览卡按「正在推的画面」的比例撑开，画面 1:1 填满这张卡，
    /// 不再固定 216 高再在里面补黑边（用户原话：黑边丑死了）。
    /// 没连上时按 16:9 占位。
    private var previewAspect: CGFloat {
        // 用 iPhone 这一侧 CarPlay 画布的尺寸（默认 1280×720 横屏），不再用车机上报的
        // 1080×2264，否则预览会跟着车机变成竖长条、还看不全。
        let canvas = engine.renderCanvasSize
        let w = canvas.0 > 0 ? canvas.0 : 1280
        let h = canvas.1 > 0 ? canvas.1 : 720
        guard w > 0, h > 0 else { return 16.0 / 9.0 }
        return CGFloat(w) / CGFloat(h)
    }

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
        .aspectRatio(previewAspect, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .contentShape(RoundedRectangle(cornerRadius: previewRadius, style: .continuous))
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
        VStack(spacing: 12) {
            // v2.0.5r24（用户 2026-12-30 02:19）：上一版把圆环做成 208 直径、还固定占 224 高，
            // 屏幕放不下就把画布挤成小方块。这里改成小圆环（104）+ 旁边一行进度文字与十段条，
            // 画布永远是页面主角。
            // 参考图（OpenXPlay）：卡片里居中一个大圆按钮 + 外圈进度环 + 下面一行百分比。
            // 画布已经在上面的独立卡片里、可滚动，所以这里放大不会再把画面挤没。
            VStack(spacing: 10) {
                startRingButton
                Text(progressCaption)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(running && linkStage10 >= 10 ? Color.green : Color.primary)
                if running || connecting || linkStage10 > 0 {
                    linkProgressBar
                        .frame(maxWidth: .infinity)
                } else {
                    Text("点圆圈开始连接车机")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            if !store.target.isReady {
                Text("\(store.target.title) 输出还在接入中，当前版本请先用本机投屏或有线／无线 CarLife。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// 大圆启动按钮：停止中是一个播放三角，运行中是方块「停止」，和参考图一致。
    private var startRingButton: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { context in
            let stage = linkStage10
            let fraction = min(1.0, Double(stage) / 10.0)
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.18), lineWidth: 6)
                    .frame(width: 168, height: 168)
                Circle()
                    .trim(from: 0, to: max(0.001, fraction))
                    .stroke(stage >= 10 ? Color.green : Color.primary.opacity(0.85),
                            style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 168, height: 168)
                    .animation(.easeInOut(duration: 0.35), value: stage)
                Circle()
                    .fill(Color.black)
                    .frame(width: 150, height: 150)
                    .overlay {
                        VStack(spacing: 8) {
                            if running || connecting {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.white)
                                    .frame(width: 30, height: 30)
                                Text("停止")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                            } else {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 34, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text("启动")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .onTapGesture { toggle() }
            }
            .frame(height: 184)
        }
    }

    /// 「正在启动 · 25%」/「已连接 · 100%」/「未连接」。
    private var progressCaption: String {
        let stage = linkStage10
        if stage <= 0 { return running || connecting ? "准备中 · 0%" : "未连接" }
        let percent = stage * 10
        if stage >= 10 { return running ? "已连接 · 100%" : "连接就绪 · 100%" }
        if running || connecting { return "\(linkStageText) · \(percent)%" }
        return "\(stage * 10)%"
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
        if engine.isRunning {
            // v2.4.2（用户单：手动断开=输出全停）：
            // 这里原来先判 engine.returnedToCarUI 就直接 resumeProjection() 提前返回，
            // 结果是「车机停在桌面、按钮显示『停止』」时点下去反而把画面推回车机，
            // 本机 CarPlay、解码、PCM、后台音轨全都继续跑 —— 用户说的「点了断开没断干净」。
            // 现在按钮语义只有一种：运行中点=真停（画面/解码/编码/PCM/音轨/预览全停）。
            // 想把画面推回车机，走车机上点 CarLife 图标（CarLife 协议 .videoResumed，不用重建）。
            // 用 stopByUser 而不是 stop：只有用户主动停才算"别再自动恢复"，
            // 掉线自救走的是 stop(fromInternal:)，不会被这里连带清掉恢复标记。
            engine.stopByUser()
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

