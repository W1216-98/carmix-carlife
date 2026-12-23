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

    private var isLocal: Bool { store.target == .local }
    private var running: Bool {
        if store.target == .browser { return engine.carPlay.isActive && cast.isRunning }
        return isLocal ? engine.carPlay.isActive : engine.isRunning
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                statusCard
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
            .onAppear { route(store.target) }
            .onChange(of: store.target) { _, value in route(value) }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background:
                    if pipOnLeave { engine.backgroundedKeepingStream() } else { engine.backgrounded() }
                case .active:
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
            Toggle(isOn: $engine.phoneActsAsHotspot) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("车机连我的热点").font(.subheadline.weight(.medium))
                    Text("手机开个人热点、车机连它，手机不用连别人的 Wi-Fi")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(.accentColor)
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
            Button {
                toggle()
            } label: {
                Text(running ? "停止" : (engine.returnedToCarUI ? "恢复投屏" : "开始"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .foregroundStyle(.white)
                    .background(running ? Color.red : Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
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
                engine.carPlay.start(ssid: engine.hotspotSSID, password: engine.hotspotPassword, channel: 36, backgroundEnabled: true)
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
            engine.stop()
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
                    "status": engine.carPlay.status.isEmpty ? engine.statusTitle : engine.carPlay.status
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

