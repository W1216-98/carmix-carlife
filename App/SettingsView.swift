import SwiftUI
import MediaPlayer
import PhotosUI

struct SettingsView: View {
    @EnvironmentObject private var engine: ProbeModel
    @EnvironmentObject private var store: OutputStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("连接与输出") {
                    NavigationLink { HelpView() } label: {
                        row("book.fill", .orange, "使用说明", detail: nil)
                    }
                    NavigationLink { NetworkView() } label: {
                        row("wifi", .blue, "Wi-Fi 与网络", detail: engine.localAddress.isEmpty ? "添加" : engine.localAddress)
                    }
                    NavigationLink { WiFiProfileView() } label: {
                        row("list.bullet.rectangle", .indigo, "Wi-Fi 预设", detail: engine.hotspotSSID.isEmpty ? "未设置" : engine.hotspotSSID)
                    }
                    NavigationLink { OutputPickerView() } label: {
                        row("dot.radiowaves.left.and.right", .purple, "当前输出", detail: store.target.title)
                    }
                    NavigationLink { VehiclePresetView() } label: {
                        row("shippingbox.fill", .blue, "车型预设", detail: nil)
                    }
                    NavigationLink { OutputDetailView() } label: {
                        row("slider.horizontal.3", .gray, "显示", detail: engine.negotiated)
                    }
                    NavigationLink { HTTPSView() } label: {
                        row("checkmark.shield.fill", .blue, "HTTPS 设置", detail: nil)
                    }
                }

                Section("自动连接") {
                    NavigationLink { AutoConnectView() } label: {
                        row("bolt.fill", .green, "快捷指令与自动启动", detail: engine.autoStartOnLaunch ? "开" : "关")
                    }
                }

                Section("CarPlay") {
                    NavigationLink { PictureView() } label: {
                        row("rectangle.inset.filled", .green, "画面与图标", detail: nil)
                    }
                    NavigationLink { AppearanceView() } label: {
                        row("circle.lefthalf.filled", .blue, "CarPlay 外观", detail: engine.carPlayAppearanceTitle)
                    }
                    NavigationLink { SoundView() } label: {
                        row("speaker.wave.2.fill", .orange, "声音", detail: engine.audioRoute.title)
                    }
                    // v2.3.3（用户 2027-01-01 定）：「更多声音与车机」已并入「更多声音设置」，旧入口删掉。
                    NavigationLink { DriverSeatView() } label: {
                        row("steeringwheel", .cyan, "驾驶位", detail: "左舵")
                    }
                    NavigationLink { VehicleButtonsView() } label: {
                        row("car.fill", .teal, "车辆名称与按钮", detail: nil)
                    }
                    NavigationLink { HandlebarKeysView() } label: {
                        row("gamecontroller.fill", .blue, "车把按键（实验）", detail: nil)
                    }
                    NavigationLink { CarControlsView() } label: {
                        row("hand.tap.fill", .orange, "车机操控", detail: "车机可点手机画面")
                    }
                    NavigationLink { PortsView() } label: {
                        row("network", .gray, "端口", detail: nil)
                    }
                }

                Section("性能") {
                    NavigationLink { BrowserPerfView() } label: {
                        row("gauge.with.dots.needle.67percent", .blue, "浏览器性能", detail: BrowserPerfView.title)
                    }
                }

                Section("网页输出") {
                    Toggle(isOn: Binding(
                        get: { UserDefaults.standard.object(forKey: "carmix.browser.showSettings") as? Bool ?? false },
                        set: { new in
                            UserDefaults.standard.set(new, forKey: "carmix.browser.showSettings")
                        })) {
                        row("gearshape.fill", .gray, "在网页上显示设置按钮", detail: nil)
                    }
                    Toggle(isOn: Binding(
                        get: { UserDefaults.standard.object(forKey: "carmix.showTouches") as? Bool ?? false },
                        set: { new in
                            UserDefaults.standard.set(new, forKey: "carmix.showTouches")
                        })) {
                        row("hand.point.up.left.fill", .orange, "显示触摸点", detail: nil)
                    }
                }

                Section("画面") {
                    NavigationLink { MyLifeFrameRateView() } label: {
                        row("gauge.with.dots.needle.67percent", .indigo, "帧率上限", detail: engine.outputFrameCap == 0 ? "自动" : "\(engine.outputFrameCap) fps")
                    }
                    NavigationLink { MyLifeResolutionView() } label: {
                        row("rectangle.inset.filled", .green, "分辨率", detail: nil)
                    }
                    NavigationLink { MyLifeHeadUnitView() } label: {
                        row("car.side.fill", .blue, "车机", detail: engine.status.peer ?? "自动寻找")
                    }
                    NavigationLink { MyLifeScreenOrientationView() } label: {
                        row("rectangle.landscape.rotate", .mint, "屏幕方向", detail: nil)
                    }
                    NavigationLink { MyLifeCanvasSizeView() } label: {
                        row("aspectratio", .cyan, "画面尺寸", detail: engine.outputWidthOverride > 0 ? "\(engine.outputWidthOverride) × \(engine.outputHeightOverride)" : "自动")
                    }
                    NavigationLink { CarPlayIconSizeView() } label: {
                        row("app.badge", .purple, "CarPlay 图标大小", detail: nil)
                    }
                    NavigationLink { MyLifeCarPlayFunctionsView() } label: {
                        row("carplay", .orange, "CarPlay 功能", detail: nil)
                    }
                }

                Section("声音与互联") {
                    // v2.3.3（用户 2027-01-01 定）：音源出口只在「CarPlay → 声音」里调，这里不再重复一页。
                    NavigationLink { SourceSwitchMusicView() } label: {
                        row("arrow.triangle.branch", .pink, "车机切换音源时的音乐", detail: nil)
                    }
                    NavigationLink { MoreSoundSettingsView() } label: {
                        row("slider.horizontal.3", .teal, "更多声音设置", detail: nil)
                    }
                    NavigationLink { MyLifeFunctionsView() } label: {
                        row("wand.and.stars", .green, "互联会话功能", detail: nil)
                    }
                }

                Section("统计与重置") {
                    NavigationLink { TrafficView() } label: {
                        row("chart.bar.fill", .blue, "上网流量统计", detail: nil)
                    }
                    NavigationLink { PCMInfoView() } label: {
                        row("waveform", .teal, "声音格式与音量", detail: nil)
                    }
                    // v2.3.1（用户 20:50 需求）：对标他截的「上次连接的声音」页。
                    NavigationLink { LastSoundView() } label: {
                        row("music.note.list", .green, "上次连接的声音", detail: engine.lastSound?.displayName)
                    }
                    NavigationLink { CarPlayResetView() } label: {
                        row("arrow.counterclockwise.circle.fill", .red, "重置与恢复", detail: nil)
                    }
                }

                Section("电池") {
                    NavigationLink { BatteryView() } label: {
                        row("battery.100", .green, "电池状态", detail: nil)
                    }
                }

                Section("后台与画中画") {
                    Toggle(isOn: $engine.backgroundEnabled) {
                        row("lock.fill", .purple, "锁屏与后台继续运行", detail: nil)
                    }
                    NavigationLink { PiPTimingView() } label: {
                        row("rectangle.on.rectangle", .indigo, "后台继续运行", detail: nil)
                    }
                }

                Section("实验性") {
                    NavigationLink { ExperimentalSettingsView() } label: {
                        row("flask.fill", .purple, "实验性功能", detail: engine.experimentalEnabled ? "开" : "关")
                    }
                }

                Section("支持") {
                    NavigationLink { AuthorView() } label: {
                        row("heart.fill", .red, "关注作者", detail: "仓库")
                    }
                    NavigationLink { CoffeeView() } label: {
                        row("cup.and.saucer.fill", .orange, "请我喝杯咖啡", detail: nil)
                    }
                    NavigationLink { DiagnosticsView() } label: {
                        row("stethoscope", .mint, "诊断", detail: nil)
                    }
                    NavigationLink { FeedbackView() } label: {
                        row("bubble.left.and.text.bubble.right.fill", .blue, "反馈与建议", detail: nil)
                    }
                    NavigationLink { ChangelogView() } label: {
                        Label("更新日志", systemImage: "clock.arrow.circlepath")
                    }
                    NavigationLink { AboutView() } label: {
                        row("info", .gray, "关于", detail: nil)
                    }
                }

            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.accentColor, in: Circle())
                    }
                }
            }
        }
    }

    private func row(_ symbol: String, _ color: Color, _ title: String, detail: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(title)
            Spacer()
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 连接与输出

struct AutoConnectView: View {
    @EnvironmentObject private var engine: ProbeModel
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    private var presetTitle: String {
        guard engine.wifiProfileReady else { return "未保存" }
        return engine.hotspotSSID.isEmpty ? "已保存" : engine.hotspotSSID
    }

    var body: some View {
        List {
            Section {
                Toggle(isOn: $engine.autoStartOnLaunch) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("打开 App 就自动连接")
                        Text("App 一启动就直接进入投屏，不用再点开始")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $engine.autoStartOnAccessory) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("插上 USB 车机自动连接")
                        Text("App 还在前台或后台运行时有效，被系统清掉就收不到通知")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $engine.autoReconnect) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("掉线自动回连（约 1 秒）")
                        Text("车机断开后立刻补发探测，0.8 秒、2.2 秒各一轮，还不回来就在 5 秒、9 秒各重建一次链路，全程不拆本机 CarPlay")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $engine.autoResumeLastSession) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("回到 App 就恢复上次投屏")
                        Text("退后台被系统收走、或 App 被杀掉后重进，自动接回上次那条会话，画面、音乐、导航按原参数继续")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                // v2.2.6（用户收口单）：两个新开关，都是真接线，不是空壳。
                Toggle(isOn: $engine.autoStartOnWiFi) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("连上这条车机 Wi-Fi 自动开始")
                        Text("网关 + 本机网段与预设完全一致才触发；只在上次真的投屏成功过、且不是刚异常退出时自动起，失败一次退避 60 秒")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $engine.autoPlayAfterConnect) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("连接后自动续播音乐")
                        Text("等 102 首个真实音频包到达后才补播放键；iPhone 那边本来就在播就不动，语音录音与导航压低期间不补")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text("车机 Wi-Fi 预设")
                    Spacer()
                    Text(presetTitle)
                        .foregroundStyle(engine.wifiProfileReady ? Color.secondary : Color.red)
                }
            } header: {
                Text("自动启动")
            } footer: {
                Text("都依赖“已保存的车机 Wi-Fi 预设”，没保存过就不会自动连。“掉线自动回连”需要你在首页仍然处于投屏状态，主动点停止后不会再自动连。")
            }

            Section {
                Text("1. 打开“快捷指令”App，新建一个快捷指令")
                Text("2. 加动作“打开 URL”，填入 carmix://start")
                Text("3. 进“自动化”，新建“连接车载蓝牙时”（或“充电器连接时”）")
                Text("4. 选中刚建的快捷指令，关掉“运行前询问”")
            } header: {
                Text("四步配好，免手点")
            } footer: {
                Text("iOS 不允许第三方 App 被系统在插线那一刻静默拉起，快捷指令自动化是唯一能免手点的入口。也可以直接选动作“开始投屏”，那是本 App 提供的 App Intent。")
            }

            Section("现在试一下") {
                Button {
                    UIPasteboard.general.string = "carmix://start"
                    copied = true
                } label: {
                    Label("复制链接 carmix://start", systemImage: "doc.on.doc")
                }
                Button {
                    if let url = URL(string: "shortcuts://") { openURL(url) }
                } label: {
                    Label("打开快捷指令 App", systemImage: "square.stack.3d.up")
                }
                Button {
                    engine.handleProjectionRequest(.start, source: "test")
                } label: {
                    Label("在这里试一次开始（不走快捷指令）", systemImage: "play.circle.fill")
                }
                Button(role: .destructive) {
                    engine.handleProjectionRequest(.stop, source: "test")
                } label: {
                    Label("停止", systemImage: "stop.circle.fill")
                }
                if !engine.shortcutTestNote.isEmpty {
                    Text(engine.shortcutTestNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("快捷指令与自动启动")
        .navigationBarTitleDisplayMode(.inline)
        .alert("已复制", isPresented: $copied) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("链接 carmix://start 已放进剪贴板。")
        }
    }
}

struct HelpView: View {
    var body: some View {
        List {
            Section("第一次用，按顺序做") {
                step(1, "车机插上 USB 数据线，或者让车机开热点、手机连上车机的 Wi-Fi。")
                step(2, "回到首页，在「当前输出」里选「有线 CarLife」或「无线 CarLife」。")
                step(3, "点「开始」，等状态变成「已建立会话」→「正在发送 CarPlay 画面」。")
                step(4, "车机屏上出现 CarPlay 界面就成功了。想只用手机看，选「本机投屏」。")
            }
            Section("常见问题") {
                Text("连不上：先把数据线换一根能传数据的；无线模式下确认手机 Wi-Fi 真的连的是车机热点。")
                Text("黑屏：在首页看状态是不是「正在发送 CarPlay 画面」，不是的话把日志导出看一下。")
                Text("声音：默认走原厂蓝牙，声音从车机蓝牙出声；也可以在「声音」里切成 USB PCM。")
            }
        }
        .navigationTitle("使用说明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func step(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(index)")
                .font(.caption.bold())
                .frame(width: 20, height: 20)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            Text(text).font(.subheadline)
        }
    }
}

struct NetworkView: View {
    @EnvironmentObject private var engine: ProbeModel

    var body: some View {
        List {
            Section {
                NavigationLink {
                    WiFiProfileView()
                } label: {
                    Label("添加 Wi-Fi（名称与密码）", systemImage: "plus.circle.fill")
                }
            } footer: {
                Text("车机开的热点、或者手机开热点让车机连，都在这里填名称和密码。")
            }
            Section("本机网络") {
                LabeledContent("Wi-Fi 地址", value: engine.localAddress.isEmpty ? "未连接" : engine.localAddress)
                LabeledContent("网关", value: engine.gatewayAddress.isEmpty ? "—" : engine.gatewayAddress)
                LabeledContent("自动发现", value: engine.automaticDiscovery ? "已开启" : "已关闭")
                LabeledContent("发现状态", value: engine.discovery)
            }
            Section("所有地址") {
                if engine.addresses.isEmpty {
                    Text("没有可用地址").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(engine.addresses.enumerated()), id: \.offset) { _, item in
                        LabeledContent(item.name, value: item.address)
                    }
                }
            }
            Section {
                Button("刷新网络") { engine.refreshNetwork() }
            }
        }
        .navigationTitle("Wi-Fi 与网络")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct WiFiProfileView: View {
    @EnvironmentObject private var engine: ProbeModel
    @Environment(\.dismiss) private var dismiss
    @State private var openNetwork = false

    var body: some View {
        List {
            Section {
                TextField("Wi-Fi 名称", text: $engine.hotspotSSID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !openNetwork {
                    TextField("密码", text: $engine.hotspotPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Toggle("开放网络（无密码）", isOn: $openNetwork)
                    .onChange(of: openNetwork) { _, value in
                        if value { engine.hotspotPassword = "" }
                    }
                HStack {
                    Text("兼容信道")
                    Spacer()
                    TextField("36", text: $engine.sourceChannel)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                }
            } header: {
                Text("Wi-Fi 名称")
            } footer: {
                Text("返回自动保存。同名网络会更新原预设，兼容信道通常保持 36。")
            }
            Section("保存") {
                Button("保存当前热点") { _ = engine.saveWiFiProfile() }
                Button("新建一组") { engine.newWiFiProfile() }
                Button("删除当前组", role: .destructive) { engine.deleteWiFiProfile() }
                if !engine.wifiProfileStatus.isEmpty {
                    Text(engine.wifiProfileStatus)
                        .font(.footnote)
                        .foregroundStyle(engine.wifiProfileError ? .red : .secondary)
                }
            }
            Section("已保存") {
                Text("共 \(engine.wifiProfiles.count) 组")
                ForEach(engine.wifiProfiles, id: \.id) { profile in
                    Button {
                        engine.selectWiFiProfile(profile.id)
                    } label: {
                        HStack {
                            Text(profile.ssid)
                            Spacer()
                            if profile.id == engine.selectedWiFiProfileID {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
        }
        .navigationTitle("Wi-Fi 预设")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { _ = engine.saveWiFiProfile() }
    }
}

struct OutputPickerView: View {
    @EnvironmentObject private var store: OutputStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(OutputTarget.allCases) { target in
                    Button {
                        guard target.isReady else { return }
                        store.target = target
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: target.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(target.isReady ? Color.accentColor : Color.secondary.opacity(0.5),
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(target.title).foregroundStyle(.primary)
                                    if !target.isReady {
                                        Text("即将接入")
                                            .font(.caption2)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Color.secondary.opacity(0.15), in: Capsule())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(target.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if store.target == target {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .disabled(!target.isReady)
                }
            } footer: {
                Text("手机镜像、浏览器、有线/无线 CarLife 都能用。AirPlay 镜像 iOS 不开放发送通道，做不了，用浏览器代替。")
            }
        }
        .navigationTitle("当前输出")
        .navigationBarTitleDisplayMode(.inline)
    }
}



struct HTTPSView: View {
    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.browser.port") private var port = 8080
    @State private var copied = false

    private var host: String {
        engine.localAddress.isEmpty ? "本机地址" : engine.localAddress
    }
    private var address: String { "http://\(host):\(port)" }

    var body: some View {
        List {
            Section {
                HStack {
                    Text("浏览器端口")
                    Spacer()
                    TextField("端口", value: $port, format: .number)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                }
                Button {
                    UIPasteboard.general.string = address
                    copied = true
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("复制浏览器地址")
                        Text(address)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("地址与端口")
            } footer: {
                Text("地址用的是 iPhone 当前的 Wi-Fi 地址，端口可以改。改端口后回首页重新点「浏览器」开始才生效。")
            }
            Section {
                NavigationLink {
                    CertificateHelpView()
                } label: {
                    Label("证书安装说明", systemImage: "doc.fill")
                }
            } footer: {
                Text("这一版浏览器输出走 HTTP，同一个 Wi-Fi 直接能打开，不需要装证书。")
            }
        }
        .navigationTitle("浏览器地址")
        .navigationBarTitleDisplayMode(.inline)
        .alert("已复制", isPresented: $copied) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(address)
        }
        .onDisappear { engine.refreshNetwork() }
    }
}

struct CertificateHelpView: View {
    var body: some View {
        List {
            Section("现在的做法") {
                Text("CarMix 的浏览器输出用 HTTP 直接提供页面，手机和看画面的设备连同一个 Wi-Fi，打开地址就能看和点，不需要安装任何证书。")
                    .font(.footnote)
            }
            Section("为什么不做 HTTPS") {
                Text("HTTPS 要一张可信证书：要么花钱买，要么自己签一张自签证书，然后在每台看画面的设备上手动装并信任。自签证书只对这台手机有意义，换设备、换 Wi-Fi 都要重装，日常用起来比 HTTP 更麻烦。")
                    .font(.footnote)
                Text("如果你确实需要 HTTPS（比如接了 DuckDNS 从外网访问），告诉我，我再加自签证书生成和安装引导。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("证书安装说明")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PictureView: View {
    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.carplay.corner") private var corner = "圆角"

    /// v2.3.8：每档各自显示自己的状态；哪一档正在生效额外标出来。
    private func statusText(_ kind: PresetKind) -> String {
        let preset = engine.preset(for: kind.key)
        guard !preset.auto else { return "自动" }
        let size = engine.resolutionSize(preset.resolution)
        var parts: [String] = []
        if size.0 > 0 { parts.append("\(size.0)×\(size.1)") }
        else if preset.resolution != "auto" { parts.append(kind.resolutionLabel(preset.resolution)) }
        if preset.fps > 0 { parts.append("\(preset.fps) fps") }
        return parts.isEmpty ? "自动" : parts.joined(separator: " · ")
    }

    private func presetRow(_ title: String, _ kind: PresetKind) -> some View {
        NavigationLink {
            PresetDetailView(kind: kind)
        } label: {
            HStack {
                Text(title)
                Spacer()
                Text(statusText(kind) + (engine.activePresetKind == kind.key ? "（生效中）" : ""))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        List {
            Section {
                presetRow("浏览器", .browser)
                presetRow("有线车机", .wired)
                presetRow("无线车机", .wireless)
            } header: {
                Text("按设备调")
            } footer: {
                // v2.3.8（用户 2027-01-01）：三档现在各存一份，互不影响，默认都是自动。
                Text("三档各自独立保存，默认自动（跟随车机协商）。当前用哪一档由连接方式决定：有线连上走「有线车机」，无线走「无线车机」，没有车机、画面给网页看时走「浏览器」。")
            }
            // v2.3.3（用户 2027-01-01 定）：CarPlay 图标大小只留「画面 → CarPlay 图标大小」那一页（100–600 mm 全档），
            // 这里原来的 4 档 Picker 删掉，避免同一个值两处入口。
            Section {
                Picker("本机预览圆角", selection: $corner) {
                    Text("圆角").tag("圆角")
                    Text("直角").tag("直角")
                }
                .pickerStyle(.menu)
            } footer: {
                Text("只管 iPhone 上这块预览的圆角。CarPlay 图标大小、Dock 位置由 iOS 自己排，第三方接收端改不了，所以这里不再放那两个选项。")
            }
            Section("当前协商") {
                LabeledContent("车机要求", value: engine.negotiated)
                LabeledContent("已收帧数", value: "\(engine.carPlay.frames)")
            }
        }
        .navigationTitle("CarPlay 画质、尺寸、图标调整")
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum PresetKind {
    case browser, wired, wireless

    var title: String {
        switch self {
        case .browser: return "浏览器"
        case .wired: return "有线车机"
        case .wireless: return "无线车机"
        }
    }
    var width: Int {
        switch self {
        case .browser: return 1280
        case .wired: return 1280
        case .wireless: return 1280
        }
    }
    var height: Int {
        switch self {
        case .browser: return 720
        case .wired: return 720
        case .wireless: return 720
        }
    }
    var fps: Int {
        switch self {
        case .browser: return 24
        case .wired, .wireless: return 30
        }
    }
    var note: String {
        switch self {
        case .browser: return "网页端解码，帧率低一点更稳，带宽优先。"
        case .wired: return "数据线带宽够，按车机协商跑，不合适再降。"
        case .wireless: return "Wi-Fi 波动大，出现掉帧就把帧率上限调到 30。"
        }
    }
    /// v2.3.8：三档各自的存储键。
    var key: String {
        switch self {
        case .browser: return "browser"
        case .wired: return "wired"
        case .wireless: return "wireless"
        }
    }
    /// 分辨率档的名字，和「画面 → 分辨率」页同一套。
    func resolutionLabel(_ mode: String) -> String {
        switch mode {
        case "native": return "原画"
        case "1080p": return "1080p"
        case "720p": return "720p"
        case "full": return "整屏"
        default: return "自动"
        }
    }
}

/// v2.3.8：三档共用的候选值，直接取「画面 → 分辨率 / 帧率上限」那一套，不另造参数。
let presetResolutionOptions: [(String, String)] = [
    ("auto", "自动"), ("native", "原画"), ("1080p", "1080p"), ("720p", "720p"), ("full", "整屏"),
]
let presetFrameRateOptions: [Int] = [0, 30, 35, 40, 45, 50, 55, 60]

struct PresetDetailView: View {
    @EnvironmentObject private var engine: ProbeModel
    let kind: PresetKind

    var body: some View {
        // v2.3.8（用户 2027-01-01）：三档各存一份，默认自动、可切手动；
        // 手动的可选参数就是「画面 → 分辨率 / 帧率上限」那一套，不新造档位。
        let preset = engine.preset(for: kind.key)
        let size = engine.resolutionSize(preset.resolution)
        let sizeText = preset.auto
            ? "自动（跟随车机）"
            : (size.0 > 0 ? "\(size.0) × \(size.1)" : kind.resolutionLabel(preset.resolution) + "（跟随车机）")
        let fpsText = preset.auto
            ? "自动（跟随车机）"
            : (preset.fps > 0 ? "\(preset.fps) fps" : "自动")
        // LabeledContent 的 value 是逃逸 autoclosure，跨 actor 取值编译不过，先算好。
        let activeText = engine.activePresetKind == kind.key ? "正在生效" : "当前未生效"
        return List {
            Section {
                LabeledContent("分辨率", value: sizeText)
                LabeledContent("帧率上限", value: fpsText)
                LabeledContent("这一档", value: activeText)
            } header: {
                Text("这一档的配置")
            } footer: {
                Text("只对这一档生效，另外两档不受影响。")
            }
            Section {
                Button {
                    engine.updatePreset(kind.key) { $0.auto = true }
                } label: {
                    HStack {
                        Text("自动（跟随车机）").foregroundStyle(.primary)
                        Spacer()
                        if preset.auto { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
            } footer: {
                Text("不覆盖任何参数：分辨率、帧率都按车机协商结果跑。")
            }
            Section {
                Button {
                    engine.updatePreset(kind.key) { $0.auto = false }
                } label: {
                    HStack {
                        Text("手动").foregroundStyle(.primary)
                        Spacer()
                        if !preset.auto { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
            } footer: {
                Text("手动：下面的分辨率和帧率钉死到这一档，跟「画面」页共用同一套档位和落值规则。")
            }
            if !preset.auto {
                Section {
                    ForEach(presetResolutionOptions, id: \.0) { item in
                        Button {
                            engine.updatePreset(kind.key) { $0.resolution = item.0 }
                        } label: {
                            HStack {
                                Text(item.1)
                                Spacer()
                                if preset.resolution == item.0 {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("分辨率")
                } footer: {
                    Text("自动 / 原画 / 整屏 按车机真实屏 1:1 出图（不缩放、不补黑边）；1080p / 720p 按目标高度缩。重连后生效。")
                }
                Section {
                    ForEach(presetFrameRateOptions, id: \.self) { fps in
                        Button {
                            engine.updatePreset(kind.key) { $0.fps = fps }
                        } label: {
                            HStack {
                                Text(fps == 0 ? "自动" : "\(fps) fps")
                                Spacer()
                                if preset.fps == fps {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("帧率上限")
                } footer: {
                    Text("自动：车机要更低帧率就按车机。钉死后固定按这个上限编码，重连后生效。")
                }
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AppearanceView: View {
    @EnvironmentObject private var engine: ProbeModel

    private struct Option {
        let id: String
        let title: String
        let detail: String
        let symbol: String
    }

    private let options: [Option] = [
        .init(id: "auto", title: "自动", detail: "按当地时间自动切：18:00–6:00 夜间，其余白天", symbol: "clock.arrow.circlepath"),
        .init(id: "system", title: "跟随系统", detail: "和 iPhone 的深色模式保持一致（默认）", symbol: "iphone"),
        .init(id: "dark", title: "深色", detail: "固定深色，白天也保持夜间配色", symbol: "moon.fill"),
        .init(id: "light", title: "浅色", detail: "固定浅色，夜间也不变暗", symbol: "sun.max.fill"),
    ]

    var body: some View {
        List {
            Section {
                ForEach(options, id: \.id) { option in
                    Button {
                        engine.carPlayAppearance = option.id
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: option.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).foregroundStyle(.primary)
                                Text(option.detail).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if engine.carPlayAppearance == option.id {
                                Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                            }
                        }
                    }
                }
            } footer: {
                Text("改完立刻生效，下次 CarPlay 连上时也按这个走。深色/浅色会直接通知 iPhone 切换，自动档每分钟按时间校对一次。")
            }
        }
        .navigationTitle("CarPlay 外观")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SoundView: View {
    @EnvironmentObject private var engine: ProbeModel

    private func row(_ route: CarLifeAudioRoute) -> some View {
        Button {
            engine.audioRoute = route
            engine.refreshSystemAudioRoute()
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: route.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.orange, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(route.title)
                            .font(.body)
                            .foregroundStyle(.primary)
                        Text(route.badge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.blue.opacity(0.12), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                    Text(route.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if engine.audioRoute == route {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.blue)
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        List {
            Section {
                row(.bluetooth)
                row(.usbPCM)
                row(.carPlay)
            } header: {
                Text("音源")
            } footer: {
                Text("切换后本机 CarPlay 会短暂重启，车机 CarLife 连接保持。")
            }

            Section {
                LabeledContent("车机音源", value: engine.audioRoute.carHeadUnitSource)
                LabeledContent("iPhone 输出", value: engine.systemAudioRoute)
                if engine.audioRoute == .bluetooth {
                    Text(engine.systemAudioRoute.contains("车机蓝牙")
                         ? "已接上车机蓝牙，音乐直接从车机出"
                         : "现在不是车机蓝牙：请在控制中心把声音输出选成车机蓝牙")
                        .font(.footnote)
                        .foregroundStyle(engine.systemAudioRoute.contains("车机蓝牙") ? .green : .red)
                }
                Button("刷新系统路由") { engine.refreshSystemAudioRoute() }
            } header: {
                Text("当前音源")
            } footer: {
                Text(engine.audioRoute.explanation)
            }

            Section {
                Picker(selection: $engine.audioBufferWirelessMS) {
                    ForEach(ProbeModel.audioBufferChoices, id: \.self) { ms in
                        Text(ms == 48 ? "\(ms) ms（默认）" : "\(ms) ms").tag(ms)
                    }
                } label: {
                    Text("无线（Wi-Fi）")
                }
                Picker(selection: $engine.audioBufferWiredMS) {
                    ForEach(ProbeModel.audioBufferChoices, id: \.self) { ms in
                        Text(ms == 48 ? "\(ms) ms（默认）" : "\(ms) ms").tag(ms)
                    }
                } label: {
                    Text("USB 有线")
                }
                LabeledContent("当前生效", value: "\(engine.currentAudioBufferMS) ms · \(engine.selectedMode == .wired ? "有线" : "无线")")
            } header: {
                Text("音乐缓冲")
            } footer: {
                Text("调大更抗卡顿，代价是声音更晚出来（延迟变大）；调小更跟手，但链路一抖就容易一卡一卡。48 ms 就是之前验证过的手感，无线默认也用它。改完下一次起播生效。")
            }

            Section {
                SystemVolumeSlider()
                    .frame(height: 32)
                Text("iPhone 输出选车机蓝牙后，车机 / 方向盘音量和系统音量都有效")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("系统声音路由", value: engine.systemAudioRoute)
                Button("刷新系统路由") { engine.refreshSystemAudioRoute() }
            } header: {
                Text("系统音量与路由")
            } footer: {
                Text("原厂蓝牙用这里调音量；USB PCM 和 CarPlay 画面的音量由车机旋钮控制。")
            }
        }
        .navigationTitle("声音")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { engine.refreshSystemAudioRoute() }
    }
}

struct DriverSeatView: View {
    @EnvironmentObject private var engine: ProbeModel

    var body: some View {
        List {
            Section {
                Button {
                    engine.rightHandDrive = false
                } label: {
                    HStack {
                        Text("左舵").foregroundStyle(.primary)
                        Spacer()
                        if !engine.rightHandDrive { Image(systemName: "checkmark") }
                    }
                }
                Button {
                    engine.rightHandDrive = true
                } label: {
                    HStack {
                        Text("右舵").foregroundStyle(.primary)
                        Spacer()
                        if engine.rightHandDrive { Image(systemName: "checkmark") }
                    }
                }
            } footer: {
                Text("真实下发给 CarPlay 的 rightHandDrive：右舵车机会把 CarPlay 侧栏和返回方向镜像过去。改完下次连上车机生效。")
            }
        }
        .navigationTitle("驾驶位")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VehicleButtonsView: View {
    /// 车里 CarPlay 车辆列表上显示的图标，默认就是本软件自己的图标。
    static var appIcon: UIImage {
        UIImage(named: "AppIcon") ?? UIImage(named: "AppIcon-1024") ?? UIImage(systemName: "car.fill")!
    }

    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.vehicleIcon") private var iconName = ""
    @State private var pickerItem: PhotosPickerItem?
    @State private var iconHint: String?

    var body: some View {
        List {
            Section {
                TextField("CarMix", text: $engine.vehicleName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text("车辆名称显示在 iPhone 的 CarPlay 车辆列表中，下次启动 CarPlay 生效。")
            }

            Section("CarPlay 车辆按钮") {
                Toggle(isOn: $engine.showVehicleButton) {
                    Label("显示车辆按钮", systemImage: "car.fill")
                }
                Picker("点车辆图标", selection: $engine.returnCarUIKeepsSession) {
                    Text("返回 Android 桌面（连接保持，推荐）").tag(true)
                    Text("断开连接回桌面").tag(false)
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Text("「返回 Android 桌面」＝点一下 CarPlay 首页那颗车辆图标，App 按 CarLife 协议把视频这一路 STOP 掉，控制通道和心跳全程保留，连接不断。在车机上再点 CarLife 图标，画面立刻接回来。\n「断开连接回桌面」＝彻底结束这次投屏并暂停广播，车机停在自己桌面且不会自己连回来，要接回得在手机首页点「开始」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Picker("额外探测消息", selection: $engine.homeProbeID) {
                    ForEach(engine.homeProbeChoices, id: \.1) { choice in
                        Text(choice.0).tag(choice.1)
                    }
                }
                .pickerStyle(.navigationLink)
                Text("默认 0x10021（65569）已实测有效：点车辆图标，车机退回它自己的 Android 桌面，连接和音频都不断，在车机上再点 CarLife 图标画面立刻接回。这一项一般不用改，留着给别的车机试。\n「不发」＝只发回桌面请求，1.5 秒还没退才补一条标准 STOP（那条会把投屏结束告诉 iOS，音乐会被静音，所以只作兜底）。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent {
                    Text(iconName.isEmpty ? "默认" : "自定义")
                } label: {
                    HStack(spacing: 10) {
                        Image(uiImage: Self.appIcon)
                            .resizable()
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        Text("当前图标")
                    }
                }
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("从照片选择图标", systemImage: "photo.on.rectangle")
                }
                if !iconName.isEmpty {
                    Button("恢复默认图标", role: .destructive) { removeIcon() }
                }
            }

            if let iconHint {
                Text(iconHint).font(.footnote).foregroundStyle(.secondary)
            }

            Section {
                Toggle("用原厂蓝牙按键控制", isOn: $engine.useFactoryBluetoothKeys)
                Text(engine.steeringStatus).font(.footnote).foregroundStyle(.secondary)
                Toggle("把导航转向推到仪表", isOn: $engine.forwardNavigation)
                Text(engine.navigationStatus).font(.footnote).foregroundStyle(.secondary)
            } header: {
                Text("方向盘与导航")
            } footer: {
                Text("图标会居中裁成 192 的正方形，下次启动 CarPlay 时生效。「回到车机桌面（连接不断）」会通知车机退回自己的桌面，CarPlay 和 CarLife 会话都保留，回来只要重推画面。")
            }
        }
        .navigationTitle("车辆名称与按钮")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task { await importIcon(item) }
        }
    }

    private func importIcon(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            iconHint = "这张照片读不出来，换一张试试。"
            return
        }
        let side = min(image.size.width, image.size.height)
        let square = CGRect(x: (image.size.width - side) / 2, y: (image.size.height - side) / 2, width: side, height: side)
        guard let cropped = image.cgImage?.cropping(to: square) else { return }
        let output = UIImage(cgImage: cropped).scaledForVehicleIcon()
        let url = Self.iconURL
        guard let png = output.pngData(), (try? png.write(to: url)) != nil else {
            iconHint = "保存图标失败，检查一下手机存储。"
            return
        }
        iconName = url.lastPathComponent
        iconHint = "图标已保存。"
    }

    private func removeIcon() {
        try? FileManager.default.removeItem(at: Self.iconURL)
        iconName = ""
        iconHint = "已恢复默认图标。"
    }

    static var iconURL: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("vehicle-icon.png")
    }
}

private extension UIImage {
    /// CarPlay 车辆按钮的 oemIcon 只接受 ≤192 的正方形 PNG（见 CarPlayInfo.vehicleButtonSize），
    /// 之前存 1024 会被整条丢弃、车机上根本不显示，所以按 192 存。
    func scaledForVehicleIcon() -> UIImage {
        let target = CGSize(width: 192, height: 192)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

// MARK: - 日志

struct LogView: View {
    @EnvironmentObject private var engine: ProbeModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    /// v2.0.5r17（用户 2026-12-29 要求）：日志页加搜索，能快速、精准定位要看的那几行。
    /// 支持多个关键词（空格分开，必须同时命中）、大小写不敏感、命中词高亮。
    @State private var query = ""
    @State private var onlyProblems = false

    /// v2.1.5：v2.0.5 的快捷标签是「空格 = 必须全部命中」，一个标签塞了 5 个词，
    /// 一行日志不可能同时含 5 个词 —— 点了永远是空的。现在标签内部统一用 `.` 连接，
    /// 而 `.` 的语义是「命中任一」，同义词终于能搜出东西。
    private static let quickTags: [(String, String)] = [
        ("语音", "语音.麦克风.mic"),
        ("采麦", "mic_avcapture.mic_category.session_ready.mic_capture"),
        ("音频", "音频.解码.欠载.pcm.静音"),
        ("路由", "routeChange.interruption.audio_route.配件.扬声器"),
        ("画面", "video_size.video_negotiated.idr.关键帧.黑边"),
        ("导航", "导航.navi.duck"),
        ("回桌面", "car_ui.peer_closed.carui_audio_keep.重连"),
        ("诊断", "[diag].stream.102"),
        ("报错", "失败.失败.error.failed.拒绝.超时.timeout")
    ]

    /// 关键词分组：空格分开的每一组必须都命中（AND），
    /// 组内用 `.` `|` `，` `,` `、` `/` 分开表示命中任一即可（OR）。
    /// 例：`语音.声音.后台` → 含「语音」或「声音」或「后台」的行都会出来。
    private var keywordGroups: [[String]] {
        query.split(whereSeparator: { $0 == " " })
            .map { group in
                group.split(whereSeparator: { ".|,、/".contains($0) || $0 == "，" || $0 == "；" })
                    .map { String($0).lowercased() }
                    .filter { !$0.isEmpty }
            }
            .filter { !$0.isEmpty }
    }

    /// 高亮用：所有组里的词拉平。
    private var keywords: [String] { keywordGroups.flatMap { $0 } }

    private var filtered: [String] {
        let lines = engine.logs
        guard !keywordGroups.isEmpty || onlyProblems else { return lines }
        var out: [String] = []
        for line in lines {
            let lower = line.lowercased()
            if onlyProblems,
               !(lower.contains("失败") || lower.contains("error") || lower.contains("拒绝")
                 || lower.contains("timeout") || lower.contains("超时")) { continue }
            var hit = true
            for group in keywordGroups where !group.contains(where: { lower.contains($0) }) {
                hit = false
                break
            }
            if hit { out.append(line) }
        }
        return out
    }

    /// 命中词加底色，方便一眼找到。
    private func highlighted(_ line: String) -> AttributedString {
        var attr = AttributedString(line)
        for key in keywords {
            var search = attr.startIndex..<attr.endIndex
            while let range = attr[search].range(of: key, options: [.caseInsensitive]) {
                attr[range].backgroundColor = .yellow.opacity(0.45)
                attr[range].font = .system(size: 12, weight: .semibold, design: .monospaced)
                search = range.upperBound..<attr.endIndex
                if search.isEmpty { break }
            }
        }
        return attr
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("只看报错行", isOn: $onlyProblems)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.quickTags, id: \.0) { tag in
                                Button(tag.0) { query = tag.1 }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } footer: {
                    Text(engine.logs.isEmpty ? "还没有日志"
                         : "共 \(engine.logs.count) 行，当前筛选出 \(filtered.count) 行。空格＝必须都有；点号（.）＝命中任一，例：语音.声音.后台")
                }
                if filtered.isEmpty {
                    Text(engine.logs.isEmpty ? "还没有日志" : "没有命中的行").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(filtered.enumerated().reversed()), id: \.offset) { _, line in
                        Text(highlighted(line))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜日志：语音 / mic / routeChange；多个词用 . 连接＝任一命中")
            .task {
                engine.refreshLogSnapshot()
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    engine.refreshLogSnapshot()
                }
            }
            .navigationTitle("运行日志")
            .navigationBarTitleDisplayMode(.inline)
            .alert("已复制", isPresented: $copied) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("整份日志已放进剪贴板，直接粘贴发送即可。分享按钮偶尔会闪退，用这个更稳。")
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ShareLink(item: engine.logFileURL) { Image(systemName: "square.and.arrow.up") }
                    Button("复制") {
                        // 有筛选条件就复制筛出来的那几行，方便直接把现场发给我。
                        let text = query.isEmpty && !onlyProblems
                            ? engine.logText()
                            : filtered.joined(separator: "\n")
                        UIPasteboard.general.string = text
                        copied = true
                    }
                    Button("清空") { engine.clearLogs() }
                }
            }
        }
    }
}

/// 系统音量滑块：iOS 不允许直接改系统音量，只有 MPVolumeView 的原生滑块能做到。
struct SystemVolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: .zero)
        view.showsRouteButton = false
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

/// v2.0.5：对标 OpenXPlay 声音页补齐的分类音量、歌曲信息、语言与回连间隔。
/// 用户要求「全部搬」：这页里的项逐个对应他给的截图。
struct ReferenceAudioView: View {
    @AppStorage("carmix.volume.music") private var vMusic = 100.0
    @AppStorage("carmix.volume.nav") private var vNav = 100.0
    @AppStorage("carmix.volume.prompt") private var vPrompt = 100.0
    @AppStorage("carmix.volume.siri") private var vSiri = 100.0
    @AppStorage("carmix.volume.call") private var vCall = 100.0
    @AppStorage("carmix.volume.system") private var vSystem = 100.0
    @AppStorage("carmix.showSongInfo") private var showSongInfo = true
    @AppStorage("carmix.carplay.language") private var language = "自动"
    @AppStorage("carmix.reconnect.delay") private var reconnectDelay = 0.8
    @AppStorage("carmix.mylife.focus") private var mylifeFocus = true
    @AppStorage("carmix.mylife.fastConnect") private var mylifeFastConnect = false
    @AppStorage("carmix.mylife.keepPicture") private var mylifeKeepPicture = true
    @AppStorage("carmix.mylife.fullRestore") private var mylifeFullRestore = true

    private func slider(_ title: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(title).frame(width: 72, alignment: .leading)
            Slider(value: value, in: 0...100, step: 5)
            Text("\(Int(value.wrappedValue))%").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        List {
            Section {
                slider("音乐", $vMusic)
                slider("导航", $vNav)
                slider("提示音", $vPrompt)
                slider("Siri", $vSiri)
                slider("通话", $vCall)
                slider("系统声音", $vSystem)
            } header: {
                Text("分类音量")
            } footer: {
                Text("音乐与导航两档直接参与本机混音增益，其余四档先保存，等 iOS 允许第三方接收端分别控制时再生效。")
            }

            Section {
                Toggle("车机显示歌曲信息", isOn: $showSongInfo)
                Picker("CarPlay 语言", selection: $language) {
                    Text("自动").tag("自动")
                    Text("简体中文").tag("简体中文")
                    Text("English").tag("English")
                }
                .pickerStyle(.menu)
            } footer: {
                Text("歌曲信息下发到 CarLife 的 now_playing 卡片；语言改完重新开始一次投屏生效。")
            }

            Section {
                Toggle("车机切音源时音乐继续", isOn: $mylifeFocus)
                Toggle("快速连接（复用上次配置）", isOn: $mylifeFastConnect)
                Toggle("断线保画面", isOn: $mylifeKeepPicture)
                Toggle("断线整会话恢复", isOn: $mylifeFullRestore)
            } header: {
                Text("互联会话功能")
            } footer: {
                Text("前两项下发到 CarLife 会话参数，后两项决定断线后是只保画面还是整会话一起恢复；现在按本机默认值保存，重启投屏生效。")
            }

            Section {
                Stepper(value: $reconnectDelay, in: 0.5...5.0, step: 0.1) {
                    LabeledContent("断线后第一次回连", value: String(format: "%.1f 秒", reconnectDelay))
                }
            } footer: {
                Text("数字越小回连越快，但车机还没重启好时会白试。")
            }
        }
        .navigationTitle("更多声音与车机")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 2.0.5r5：按 OpenXPlay 截图补的三个真实入口

struct CarControlsView: View {
    @AppStorage("carmix.carTouch.enabled") private var carTouch = true
    var body: some View {
        Form {
            Section {
                Toggle("允许车机点手机画面", isOn: $carTouch)
            } footer: {
                Text("关掉之后，车机上的手指动作不再传到手机，只保留画面。改完下次连接生效。")
            }
        }
        .navigationTitle("车机操控")
    }
}

struct PortsView: View {
    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.browser.port") private var port = 8080
    var body: some View {
        Form {
            Section("当前协商") {
                LabeledContent("画面", value: "\(engine.width)×\(engine.height)@\(Int(engine.stats.fps))")
                LabeledContent("编码", value: "H.264")
                LabeledContent("码率", value: engine.stats.bitrateKbps > 0 ? String(format: "%.1f Mbps", Double(engine.stats.bitrateKbps) / 1000) : "—")
            }
            Section {
                HStack {
                    Text("浏览器端口")
                    Spacer()
                    TextField("端口", value: $port, format: .number)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                }
            } footer: {
                Text("浏览器投屏用的端口，CarPlay 接收端由 iOS 自己协商。改成没人占用的端口，改完重连生效。")
            }
        }
        .navigationTitle("端口")
    }
}

struct BrowserPerfView: View {
    @AppStorage("carmix.perf.browser") private var mode = "auto"
    static var title: String {
        switch UserDefaults.standard.string(forKey: "carmix.perf.browser") ?? "auto" {
        case "smooth": return "流畅"
        case "quality": return "画质"
        default: return "自动"
        }
    }
    var body: some View {
        Form {
            Section {
                Picker("模式", selection: $mode) {
                    Text("自动").tag("auto")
                    Text("流畅").tag("smooth")
                    Text("画质").tag("quality")
                }
                .pickerStyle(.inline)
            } footer: {
                Text("自动平衡画质、流畅和延迟。流畅把码率压到 2.5 Mbps 以内，画质提到 6 Mbps。改完下次连接生效。")
            }
        }
        .navigationTitle("浏览器性能")
    }
}

// MARK: - 2.0.5r7：统计与重置（都是真操作，不是摆设）

struct TrafficView: View {
    @EnvironmentObject private var engine: ProbeModel
    var body: some View {
        Form {
            Section("本次连接") {
                LabeledContent("已发送画面", value: "\(engine.stats.frames) 帧")
                LabeledContent("已发送数据", value: String(format: "%.1f MB", Double(engine.stats.bytes) / 1_048_576))
                LabeledContent("平均码率", value: engine.stats.bitrateKbps > 0 ? String(format: "%.1f Mbps", engine.stats.bitrateKbps / 1000) : "—")
                LabeledContent("时长", value: String(format: "%.0f 秒", engine.stats.elapsedSeconds))
                LabeledContent("实际帧率", value: String(format: "%.0f fps", engine.stats.fps))
            }
        }
        .navigationTitle("上网流量统计")
    }
}

/// v2.3.1（用户 20:50 截图需求）：上次连接里播放过的声音来源。
/// 数据来自上次 CarPlay 会话中 iOS 经 0x5001 now playing 下发的 app / 曲名 / 艺人，
/// 格式那几行是 CarLife 协议固定值。没有音频数据、不占空间。
struct LastSoundView: View {
    @EnvironmentObject private var engine: ProbeModel
    @State private var confirmClear = false

    var body: some View {
        Form {
            if let sound = engine.lastSound {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "music.note")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.green, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(sound.displayName).font(.body)
                            Text("↑ \(sound.sampleText)")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(sound.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(Self.stampText(sound.at))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("上次连接的声音")
                } footer: {
                    Text("来源与曲名是上次连接时 iOS 下发的 now playing 信息（0x5001）；音频格式是 CarLife 单音轨固定值，音乐、导航、微信语音都混在这一路里送。")
                }
                Section {
                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        Text("清除这条记录")
                    }
                }
            } else {
                Section {
                    Text("还没有记录。")
                        .foregroundStyle(.secondary)
                } footer: {
                    Text("连上车机、在 CarPlay 里放一次声音后，这里会留下当时的来源、曲名与格式。")
                }
            }
        }
        .navigationTitle("上次连接的声音")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("清除上次连接的声音记录？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) { engine.clearLastSound() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删这条记录，不影响连接和播放。")
        }
    }

    private static func stampText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 H:mm"
        return f.string(from: date)
    }
}

struct PCMInfoView: View {
    @AppStorage("carmix.volume.music") private var musicVolume = 100.0
    @AppStorage("carmix.volume.nav") private var navVolume = 100.0
    var body: some View {
        Form {
            Section {
                LabeledContent("采样", value: "PCM 16-bit 48 kHz 立体声")
                LabeledContent("固定码率", value: "1536 kbps")
                LabeledContent("每包", value: "1024 帧 · 4096 字节")
            } header: {
                Text("CarLife 声音格式（协议写死的）")
            } footer: {
                Text("整条 CarLife 只有一条音轨道，音乐、导航、微信语音都混在这一路上送。所以分类音量里只有音乐和导航两根能单独调，其余四类没法分开。")
            }
            Section("音量倍数") {
                VStack(alignment: .leading) {
                    Text("音乐 \(Int(musicVolume))%")
                    Slider(value: $musicVolume, in: 0...100, step: 5)
                }
                VStack(alignment: .leading) {
                    Text("导航 \(Int(navVolume))%")
                    Slider(value: $navVolume, in: 0...100, step: 5)
                }
            }
        }
        .navigationTitle("声音格式与音量")
    }
}

struct CarPlayResetView: View {
    @EnvironmentObject private var engine: ProbeModel
    @State private var done = ""
    var body: some View {
        Form {
            Section {
                Button("重置 CarPlay 连接") {
                    engine.carPlay.stop()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        engine.carPlay.audioRoute = engine.effectiveAudioRoute
                        engine.carPlay.start(ssid: engine.hotspotSSID, password: engine.hotspotPassword,
                                             channel: UInt8(engine.sourceChannel) ?? 36, backgroundEnabled: true)
                    }
                    done = "已断开并重新建立本机 CarPlay 接收端，车机上稍等几秒。"
                }
            } footer: {
                Text(done.isEmpty ? "画面卡住、点了没反应时用这个。只重建手机这端的接收端，不动机上的任何设置。" : done)
            }
            Section {
                Button("重置网络设置", role: .destructive) {
                    let d = UserDefaults.standard
                    for key in ["carmix.wifi.ssid", "carmix.wifi.password", "carmix.wifi.channel",
                                "carmix.hotspot.ssid", "carmix.hotspot.password", "carmix.browser.port",
                                "carmix.reconnect.delay"] {
                        d.removeObject(forKey: key)
                    }
                    done = "已清掉保存的 Wi-Fi、热点、端口和回连间隔，下次连接按默认来。"
                }
            } footer: {
                Text("只清 CarMix 自己存的连接参数，不动 iOS 已记住的 Wi-Fi。")
            }
            Section {
                Button("恢复推荐设置") {
                    let d = UserDefaults.standard
                    d.set(100.0, forKey: "carmix.volume.music")
                    d.set(100.0, forKey: "carmix.volume.nav")
                    d.set("auto", forKey: "carmix.perf.browser")
                    d.set(0, forKey: "carmix.output.bitrateMbps")
                    d.set(0, forKey: "carmix.output.frameCap")
                    done = "码率、帧率回到自动，音量回到 100%，性能回到自动。"
                }
            } footer: {
                Text(done.isEmpty ? "把所有调过的输出参数拉回默认，音量、码率、帧率一起恢复。" : "")
            }
        }
        .navigationTitle("重置与恢复")
    }
}


// MARK: - 更新日志（v2.0.5r12）
/// 真实数据：当前安装的版本号/构建号读自 Bundle，下面按版本列出改了什么。
struct ChangelogView: View {
    private var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "—"
    }

    private var build: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "—"
    }

    private let entries: [(String, [String])] = [
        ("2.0.5（当前）", [
            "竖屏车机不再被拉成横屏：按车机自己报的 1080×2264 直接出画面，宽高上限放宽到 2400",
            "微信语音：去掉 1.5 秒延迟开麦和「1.2 秒没声音就停麦」，麦克风整段常驻",
            "微信语音说完：立刻补播放键把音乐接回来，1 秒后再补一次",
            "点桌面图标回桌面再进来：只补发与当前编码尺寸一致的关键帧，不再拿旧帧硬撑成黑屏",
            "导航播报：预垫从 10 块加到 20 块（约 430ms），对齐参考实现的 460ms",
            "首页链接进度条改成滑块式，并挪到「连接」开关那一块",
            "车机显示歌曲信息开关接通真实通道"
        ]),
        ("2.0.4", ["分类音量里音乐/导航真正接进混音", "网页输出齿轮面板读真实状态"]),
        ("2.0.3", ["声音回到车机通道", "修复录音让位后整段无声"]),
        ("2.0.2", ["录音开始暂停音乐、录完恢复（第一版）"]),
        ("2.0.1", ["后台投屏音轨只在返回车机桌面时启动"])
    ]

    var body: some View {
        List {
            Section {
                LabeledContent("当前版本", value: version)
                LabeledContent("构建号", value: build)
            } footer: {
                Text("这里的版本号读自安装包本身，不是写死的文案。")
            }
            ForEach(entries, id: \.0) { item in
                Section(item.0) {
                    ForEach(item.1, id: \.self) { line in
                        Text(line).font(.subheadline)
                    }
                }
            }
        }
        .navigationTitle("更新日志")
        .navigationBarTitleDisplayMode(.inline)
    }
}
