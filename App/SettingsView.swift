import SwiftUI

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
                        row("shippingbox.fill", .blue, "车型预设", detail: "本田 CONNECT")
                    }
                    NavigationLink { OutputDetailView() } label: {
                        row("slider.horizontal.3", .gray, "输出设置", detail: engine.negotiated)
                    }
                    NavigationLink { HTTPSView() } label: {
                        row("checkmark.shield.fill", .blue, "HTTPS 设置", detail: nil)
                    }
                }

                Section("CarPlay") {
                    NavigationLink { PictureView() } label: {
                        row("rectangle.inset.filled", .green, "画面", detail: "跟随车机")
                    }
                    NavigationLink { AppearanceView() } label: {
                        row("circle.lefthalf.filled", .blue, "CarPlay 外观", detail: "跟随系统")
                    }
                    NavigationLink { SoundView() } label: {
                        row("speaker.wave.2.fill", .orange, "声音", detail: engine.audioRoute.title)
                    }
                    NavigationLink { DriverSeatView() } label: {
                        row("steeringwheel", .cyan, "驾驶位", detail: "左舵")
                    }
                    NavigationLink { VehicleButtonsView() } label: {
                        row("car.fill", .teal, "车辆名称与按钮", detail: nil)
                    }
                    NavigationLink { HandlebarKeysView() } label: {
                        row("gamecontroller.fill", .blue, "车把按键（实验）", detail: nil)
                    }
                }

                Section("电池") {
                    NavigationLink { BatteryView() } label: {
                        row("battery.100", .green, "电池与 BMS", detail: nil)
                    }
                }

                Section("后台与画中画") {
                    Toggle(isOn: $engine.backgroundEnabled) {
                        row("lock.fill", .purple, "锁屏与后台继续运行", detail: nil)
                    }
                    NavigationLink { PiPTimingView() } label: {
                        row("rectangle.on.rectangle", .indigo, "画中画开启时机", detail: "离开 App 时")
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
                        row("stethoscope", .mint, "诊断与实验", detail: nil)
                    }
                    NavigationLink { FeedbackView() } label: {
                        row("bubble.left.and.text.bubble.right.fill", .blue, "反馈与建议", detail: nil)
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

    var body: some View {
        List {
            Section("车机热点") {
                TextField("车机 Wi-Fi 名称", text: $engine.hotspotSSID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("密码（没有就留空）", text: $engine.hotspotPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("信道，例如 36", text: $engine.sourceChannel)
                    .keyboardType(.numberPad)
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
                Text("浏览器和 AirPlay 会在下一版接通；现在可用的有本机投屏、有线 CarLife、无线 CarLife。")
            }
        }
        .navigationTitle("当前输出")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VehiclePresetView: View {
    var body: some View {
        List {
            Section("当前预设") {
                LabeledContent("车型", value: "本田 CONNECT 3.0 / 4.0")
                LabeledContent("分辨率", value: "1280 × 720")
                LabeledContent("连接", value: "USB 有线 + Wi-Fi 无线")
            }
            Section {
                Text("这一版只做通用预设，不按具体车型写死。以后要加别的车，只改这里的参数，不动主程序。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("车型预设")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct OutputDetailView: View {
    @EnvironmentObject private var engine: ProbeModel

    private let fpsOptions = [0, 24, 30, 60]
    private let resolutions: [(String, Int, Int)] = [
        ("自动（跟随车机）", 0, 0),
        ("1280 × 720", 1280, 720),
        ("1920 × 720", 1920, 720),
        ("1024 × 600", 1024, 600)
    ]

    private var resolutionKey: String {
        if engine.outputWidthOverride == 0 { return "自动（跟随车机）" }
        return "\(engine.outputWidthOverride) × \(engine.outputHeightOverride)"
    }

    var body: some View {
        List {
            Section {
                Text("画质由三项决定：分辨率决定画面有多少像素，帧率决定是否流畅，编码方式由车机决定能解多大的画面。压缩多少由 iPhone 决定，这里调不了。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("帧率上限", selection: $engine.outputFrameCap) {
                    ForEach(fpsOptions, id: \.self) { value in
                        Text(value == 0 ? "自动" : "\(value) fps").tag(value)
                    }
                }
                .pickerStyle(.menu)
            } footer: {
                Text("车机要求更低的帧率时，按车机要求跑；这里只是封顶。")
            }

            Section {
                Picker("分辨率", selection: Binding(
                    get: { resolutionKey },
                    set: { key in
                        if let hit = resolutions.first(where: { $0.0 == key }) {
                            engine.outputWidthOverride = hit.1
                            engine.outputHeightOverride = hit.2
                        }
                    }
                )) {
                    ForEach(resolutions, id: \.0) { item in
                        Text(item.0).tag(item.0)
                    }
                }
                .pickerStyle(.menu)
            } footer: {
                Text("默认跟车机协商。强制低一档能救掉帧和老车机黑屏，属于实验项，改完重新点开始。")
            }

            Section {
                LabeledContent("屏幕方向", value: "自动")
                LabeledContent("画面尺寸", value: "自动")
            } footer: {
                Text("方向和尺寸都跟车机上报走，硬改会把画面拉歪，所以这里只显示不放开。")
            }

            Section("本机") {
                Toggle("息屏后继续保持连接", isOn: $engine.backgroundEnabled)
                Toggle("保持屏幕常亮", isOn: $engine.keepAwake)
                LabeledContent("当前协商", value: engine.negotiated)
            }
        }
        .navigationTitle("输出设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct HTTPSView: View {
    var body: some View {
        List {
            Section {
                Text("浏览器输出启用后，会用局域网自签证书把画面推到网页端。这一版还没有接，所以这里是空的。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("HTTPS 设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - CarPlay

struct PictureView: View {
    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.carplay.iconSize") private var iconSize = 300
    @AppStorage("carmix.carplay.dock") private var dock = "左侧"
    @AppStorage("carmix.carplay.corner") private var corner = "圆角"

    var body: some View {
        List {
            Section("按设备调") {
                NavigationLink("浏览器") { PresetDetailView(kind: .browser) }
                NavigationLink("有线车机") { PresetDetailView(kind: .wired) }
                NavigationLink("无线车机") { PresetDetailView(kind: .wireless) }
            }
            Section {
                Picker("CarPlay 图标大小", selection: $iconSize) {
                    Text("自动").tag(0)
                    Text("250 mm").tag(250)
                    Text("300 mm").tag(300)
                    Text("350 mm").tag(350)
                }
                .pickerStyle(.menu)
                Picker("Dock 栏位置", selection: $dock) {
                    Text("左侧").tag("左侧")
                    Text("右侧").tag("右侧")
                    Text("底部").tag("底部")
                }
                .pickerStyle(.menu)
                Picker("画面圆角", selection: $corner) {
                    Text("圆角").tag("圆角")
                    Text("直角").tag("直角")
                }
                .pickerStyle(.menu)
            } footer: {
                Text("圆角现在直接作用在本机预览上；图标大小和 Dock 位置属于车机端 CarPlay 的渲染，先把值记下来，下发接口还没接。")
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
}

struct PresetDetailView: View {
    @EnvironmentObject private var engine: ProbeModel
    let kind: PresetKind

    var body: some View {
        List {
            Section("这个预设") {
                LabeledContent("分辨率", value: "\(kind.width) × \(kind.height)")
                LabeledContent("帧率上限", value: "\(kind.fps) fps")
                Text(kind.note).font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button("套用到输出设置") {
                    engine.outputWidthOverride = kind.width
                    engine.outputHeightOverride = kind.height
                    engine.outputFrameCap = kind.fps
                }
            } footer: {
                Text("套用后回首页重新点开始才生效；想恢复跟着车机走，去「输出设置」把它们改回自动。")
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AppearanceView: View {
    var body: some View {
        List {
            Section {
                LabeledContent("外观", value: "跟随系统")
            } footer: {
                Text("CarPlay 的深浅色由车机环境决定，这里保持跟随系统，避免夜间刺眼。")
            }
        }
        .navigationTitle("CarPlay 外观")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SoundView: View {
    @EnvironmentObject private var engine: ProbeModel

    var body: some View {
        List {
            Section("声音通道") {
                Picker("输出", selection: $engine.audioRoute) {
                    ForEach(CarLifeAudioRoute.allCases, id: \.self) { route in
                        Text(route.title).tag(route)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section {
                Text("原厂蓝牙：声音走车机蓝牙，最稳。USB PCM：声音跟画面一起走数据线，需要车机支持。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("声音")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DriverSeatView: View {
    var body: some View {
        List {
            Section {
                LabeledContent("驾驶位", value: "左舵")
            }
        }
        .navigationTitle("驾驶位")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VehicleButtonsView: View {
    @EnvironmentObject private var engine: ProbeModel

    var body: some View {
        List {
            Section("方向盘") {
                Toggle("用原厂蓝牙按键控制", isOn: $engine.useFactoryBluetoothKeys)
                Text(engine.steeringStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("导航") {
                Toggle("把导航转向推到仪表", isOn: $engine.forwardNavigation)
                Text(engine.navigationStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("车辆名称与按钮")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 日志

struct LogView: View {
    @EnvironmentObject private var engine: ProbeModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if engine.logs.isEmpty {
                    Text("还没有日志").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(engine.logs.enumerated().reversed()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("运行日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ShareLink(item: engine.logFileURL) { Image(systemName: "square.and.arrow.up") }
                    Button("清空") { engine.clearLogs() }
                }
            }
        }
    }
}
