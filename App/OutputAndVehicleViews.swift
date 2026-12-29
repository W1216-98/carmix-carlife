import SwiftUI

// MARK: - 输出设置（画质、尺寸、方向）

struct OutputDetailView: View {
    @EnvironmentObject private var engine: ProbeModel
    @EnvironmentObject private var display: DisplayStore
    @AppStorage("carmix.canvas.fill") private var canvasFill = true
    @AppStorage("carmix.hu.orientation") private var huOrientation = "auto"

    var body: some View {
        List {
            Section {
                Text("分辨率、帧率、码率都能自己调。选「自动」时按对端上报的屏幕（真车机 / 安卓车机端）自动匹配，连上后会按它的原生尺寸重渲染一次。码率是 Wi-Fi 上最管用的一项：画面卡、延迟大就先降码率。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section {
                NavigationLink { FrameRateView() } label: {
                    line("gauge.with.dots.needle.33percent", .green, "帧率上限",
                         engine.outputFrameCap > 0 ? "\(engine.outputFrameCap) fps" : "自动")
                }
                NavigationLink { ResolutionView() } label: {
                    line("rectangle.arrowtriangle.2.outward", .green, "分辨率",
                         engine.outputWidthOverride > 0
                            ? "\(engine.outputWidthOverride) × \(engine.outputHeightOverride)" : "自动")
                }
                NavigationLink { BitrateView() } label: {
                    line("waveform.path.ecg", .orange, "码率",
                         engine.outputBitrateMbps > 0 ? "\(engine.outputBitrateMbps) Mbps" : "自动")
                }
            } footer: {
                Text("选「自动」时按车机协商结果走；手动设了值就以你的设置为上限，车机要求更低时仍按车机的来。")
            }
            Section {
                Picker(selection: $engine.renderCanvasMode) {
                    Text("1280 × 720（默认，横屏）").tag("fixed720")
                    Text("1920 × 1080（横屏）").tag("fixed1080")
                    Text("跟随车机（车机竖屏时 iPhone 也竖屏）").tag("follow")
                } label: {
                    line("iphone.gen3", .blue, "iPhone 画面", engine.renderCanvasModeText)
                }
            } header: {
                Text("iPhone 画面（CarPlay 画布）")
            } footer: {
                Text("默认 1280 × 720 横屏，iPhone 这一侧永远是横的，不会因为车机报竖屏就变成竖条。车机那边按它自己的真实分辨率输出，比例不同时按下面的「车机铺满方式」处理。改完下次连车机生效。")
            }
            Section {
                Picker(selection: $canvasFill) {
                    Text("裁切铺满（默认，无黑边）").tag(true)
                    Text("保持比例（补黑边）").tag(false)
                } label: {
                    line("rectangle.fill", .purple, "车机铺满方式", canvasFill ? "裁切铺满" : "补黑边")
                }
            } footer: {
                Text("裁切铺满是把画面等比放大到铺满车机屏幕，超出边缘裁掉——没有黑边；保持比例会看到黑边。都不拉伸、不变形。")
            }
            Section {
                Picker(selection: $huOrientation) {
                    Text("自动（跟 CarPlay 画面方向）").tag("auto")
                    Text("强制横屏（车机横着放）").tag("landscape")
                    Text("强制竖屏（车机竖着放）").tag("portrait")
                } label: {
                    line("rectangle.split.2x1", .blue, "车机屏幕方向",
                         huOrientation == "landscape" ? "横屏" : (huOrientation == "portrait" ? "竖屏" : "自动"))
                }
            } footer: {
                Text("车机常常只报一次面板竖尺寸（1080×2264），横过来放之后不会重报。选「自动」时按 iPhone 横画面发对应的横尺寸（2264×1080），车机横屏解码就四边全满；车机确实竖着放就选「强制竖屏」。改完重新连一次生效。")
            }
            Section {
                if engine.negotiated == "未协商" {
                    Text("自动适配：连上车机后按它报的尺寸和帧率运行")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text(engine.negotiated)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("实际出帧").font(.footnote)
                    Spacer()
                    Text(engine.actualFPS > 0
                         ? "\(engine.actualFPS) fps（\(engine.outputFrameCap > 0 ? "手动" : "跟随车机")）"
                         : "还没开始出帧")
                        .font(.footnote)
                        .foregroundStyle(engine.actualFPS > 0 ? .primary : .secondary)
                }
            } header: {
                Text("自动适配")
            } footer: {
                Text("上面一行是车机报给我们的画布和帧率，下面「实际出帧」才是真正在编码的帧率。车机上只报 30，但你在「帧率上限」里选 60，这里就会显示 60 fps（手动）——两个数字不一样是正常的。")
            }
        }
        .navigationTitle("显示")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func line(_ symbol: String, _ color: Color, _ title: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(title).foregroundStyle(.primary)
            Spacer()
            Text(value).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct FrameRateView: View {
    @EnvironmentObject private var engine: ProbeModel

    private let options: [Int] = [0, 24, 25, 30, 60]

    var body: some View {
        List {
            Section {
                ForEach(options, id: \.self) { fps in
                    Button {
                        engine.outputFrameCap = fps
                    } label: {
                        HStack {
                            Text(fps == 0 ? "自动（跟随车机）" : "\(fps) fps")
                                .foregroundStyle(.primary)
                            Spacer()
                            if engine.outputFrameCap == fps {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            } footer: {
                Text("手动选了就以你的为准：编码按这个出帧，iOS 也按它渲染（上限 60）。车机通常只上报 30，那是它的屏幕能力，不会再把你压回 30。想确认真的生效，去「显示」页看「实际出帧」，那里会写 60 fps（手动）。渲染帧率要重新开始一次投屏才变，编码是立即重开。")
            }
        }
        .navigationTitle("帧率上限")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct BitrateView: View {
    @EnvironmentObject private var engine: ProbeModel

    private struct Choice: Identifiable {
        let id: Int
        let title: String
        let detail: String
    }

    private let options: [Choice] = [
        Choice(id: 0, title: "自动", detail: "用编码器默认 4 Mbps，跟随车机协商"),
        Choice(id: 2, title: "2 Mbps", detail: "最省带宽，Wi-Fi 卡到不行时用"),
        Choice(id: 3, title: "3 Mbps", detail: "省带宽，画质还能看"),
        Choice(id: 4, title: "4 Mbps", detail: "和默认一致"),
        Choice(id: 6, title: "6 Mbps", detail: "更清晰，要求链路稳"),
        Choice(id: 8, title: "8 Mbps", detail: "最清晰，基本只适合 USB 有线"),
    ]

    var body: some View {
        List {
            Section {
                ForEach(options) { item in
                    Button {
                        engine.outputBitrateMbps = item.id
                    } label: {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .foregroundStyle(.primary)
                                Text(item.detail)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if engine.outputBitrateMbps == item.id {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            } footer: {
                Text("码率是压缩后每秒的数据量，越低越不容易卡、画质越糊。改完会重开编码，画面闪一下属正常。")
            }
        }
        .navigationTitle("码率")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ResolutionView: View {
    @EnvironmentObject private var engine: ProbeModel
    @State private var customWidth = "1280"
    @State private var customHeight = "720"
    /// 上次从车机那里学到的屏幕，用来在界面上直接告诉你它是不是竖屏。
    private var learned: String {
        let d = UserDefaults.standard
        let w = d.integer(forKey: "carmix.hu.screen.w"), h = d.integer(forKey: "carmix.hu.screen.h")
        guard w > 0, h > 0 else { return "还没连过车机，连上之后这里会记住它的屏幕尺寸。\n" }
        return "上次车机屏幕：\(w) × \(h)（\(h > w ? "竖屏" : "横屏")），自动档会照它来。\n"
    }

    // v2.0.5r8：加了竖屏车机的尺寸。竖屏车机（914×1920、720×1280 这类）以前只能选横屏，
    // 选完就是一条被拉扁的画面，现在竖屏直接选竖着的。
    private let presets: [(Int, Int)] = [
        (0, 0),
        (1280, 720), (1920, 720), (1920, 1080),
        (720, 1280), (914, 1920), (1080, 1920), (1080, 2264)
    ]

    var body: some View {
        List {
            Section {
                ForEach(Array(presets.enumerated()), id: \.offset) { _, item in
                    Button {
                        engine.outputWidthOverride = item.0
                        engine.outputHeightOverride = item.1
                    } label: {
                        HStack {
                            Text(item.0 == 0 ? "自动（跟随车机，竖屏也跟）" : "\(item.0) × \(item.1)" + (item.1 > item.0 ? "（竖屏）" : ""))
                                .foregroundStyle(.primary)
                            Spacer()
                            if engine.outputWidthOverride == item.0 {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            } footer: {
                Text(learned + "「自动（跟随车机）」按对端上报的屏幕自动匹配，USB 有线和 Wi-Fi 无线走同一套，没有固定 720p。手动选则强制用你选的尺寸渲染。带宽紧张时往小里选更稳。改完要重新开始一次投屏才按新尺寸渲染。")
            }
            Section("自定义") {
                HStack {
                    TextField("宽", text: $customWidth).keyboardType(.numberPad)
                    Text("×").foregroundStyle(.secondary)
                    TextField("高", text: $customHeight).keyboardType(.numberPad)
                }
                Button("用这个尺寸") {
                    let w = Int(customWidth) ?? 0
                    let h = Int(customHeight) ?? 0
                    guard w >= 320, h >= 240 else { return }
                    engine.outputWidthOverride = w
                    engine.outputHeightOverride = h
                }
            }
        }
        .navigationTitle("分辨率")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if engine.outputWidthOverride > 0 {
                customWidth = "\(engine.outputWidthOverride)"
                customHeight = "\(engine.outputHeightOverride)"
            }
        }
    }
}

// MARK: - 车型预设

struct VehiclePresetView: View {
    @EnvironmentObject private var engine: ProbeModel
    @EnvironmentObject private var vehicles: VehicleStore
    @State private var query = ""

    var body: some View {
        List {
            Section {
                NavigationLink { CustomVehicleView() } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.green, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        Text("找不到你的车型？在这里填写").foregroundStyle(.primary)
                    }
                }
            }

            if !query.isEmpty {
                Section("搜索结果") {
                    let hits = vehicles.search(query)
                    if hits.isEmpty {
                        Text("没搜到，直接在上面那行自己填").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(hits) { model in
                            NavigationLink { VehicleModelView(model: model) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(model.brand) · \(model.name)")
                                    Text(model.sizeText).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }

            Section {
                Button {
                    engine.outputWidthOverride = 0
                    engine.outputHeightOverride = 0
                    engine.outputFrameCap = 0
                    vehicles.selectedName = nil
                } label: {
                    HStack {
                        Text("无（全部跟随车机）").foregroundStyle(.primary)
                        Spacer()
                        if vehicles.selectedName == nil {
                            Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        }
                    }
                }
                ForEach(VehicleCatalog.brands.filter { $0 != "无" }, id: \.self) { brand in
                    NavigationLink { VehicleBrandView(brand: brand) } label: {
                        HStack {
                            Text(brand)
                            Spacer()
                            if vehicles.selectedName?.hasPrefix(brand) == true {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }

            if !vehicles.custom.isEmpty {
                Section("我加的车型") {
                    ForEach(vehicles.custom) { model in
                        NavigationLink { VehicleModelView(model: model) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(model.brand) · \(model.name)")
                                Text(model.sizeText).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { index in
                        index.map { vehicles.custom[$0] }.forEach(vehicles.remove)
                    }
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "品牌或型号")
        .navigationTitle("车型预设")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VehicleBrandView: View {
    let brand: String
    @EnvironmentObject private var vehicles: VehicleStore

    var body: some View {
        List {
            ForEach(VehicleCatalog.models(of: brand)) { model in
                NavigationLink { VehicleModelView(model: model) } label: {
                    HStack {
                        Text(model.name)
                        Spacer()
                        Text(model.sizeText).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if VehicleCatalog.models(of: brand).isEmpty {
                Text("这个品牌还没有内置车型，回上一页自己填一个。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(brand)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VehicleModelView: View {
    var model: VehicleModel
    @EnvironmentObject private var engine: ProbeModel
    @EnvironmentObject private var vehicles: VehicleStore
    @EnvironmentObject private var display: DisplayStore
    @Environment(\.dismiss) private var dismiss

    @State private var width = 1280
    @State private var height = 720
    @State private var fps = 30
    @State private var followCar = true

    var body: some View {
        List {
            Section("车型") {
                LabeledContent("品牌", value: model.brand)
                LabeledContent("型号", value: model.name)
                LabeledContent("默认画面", value: model.sizeText)
            }
            Section {
                Toggle("跟随车机上报（自动）", isOn: $followCar)
                if !followCar {
                    Stepper("宽 \(width)", value: $width, in: 640...3840, step: 16)
                    Stepper("高 \(height)", value: $height, in: 360...2400, step: 16)
                    Picker("帧率", selection: $fps) {
                        ForEach([24, 25, 30, 60], id: \.self) { Text("\($0) fps").tag($0) }
                    }
                }
            } header: {
                Text("分辨率与帧率")
            } footer: {
                Text("关掉「跟随车机」就按下面填的来；车机自己要求更低帧率时仍然以车机为准。")
            }
            Section {
                Button {
                    let w = followCar ? 0 : width
                    let h = followCar ? 0 : height
                    let f = followCar ? 0 : fps
                    engine.outputWidthOverride = w
                    engine.outputHeightOverride = h
                    engine.outputFrameCap = f
                    display.profile.resolutionMode = followCar ? .auto : .manual
                    display.profile.width = width
                    display.profile.height = height
                    display.profile.fpsMode = followCar ? .auto : .manual
                    display.profile.fps = fps
                    vehicles.selectedName = "\(model.brand) · \(model.name)"
                    dismiss()
                } label: {
                    Text("用这个车型").frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle(model.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            width = model.width
            height = model.height
            fps = model.fps
            followCar = engine.outputWidthOverride == 0
        }
    }
}

struct CustomVehicleView: View {
    @EnvironmentObject private var vehicles: VehicleStore

    @State private var brand = ""
    @State private var name = ""
    @State private var width = "1280"
    @State private var height = "720"
    @State private var fps = 30
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                TextField("品牌，例如 广汽本田", text: $brand)
                TextField("型号，例如 型格", text: $name)
                HStack {
                    TextField("宽", text: $width).keyboardType(.numberPad)
                    Text("×").foregroundStyle(.secondary)
                    TextField("高", text: $height).keyboardType(.numberPad)
                }
                Picker("帧率", selection: $fps) {
                    ForEach([24, 25, 30, 60], id: \.self) { Text("\($0) fps").tag($0) }
                }
            } header: {
                Text("自己填")
            } footer: {
                Text("车机屏幕多少就填多少，不确定就填 1280 × 720 / 30 fps，之后在「输出设置」里改。")
            }
            Section {
                Button("保存这个车型") {
                    let w = Int(width) ?? 1280
                    let h = Int(height) ?? 720
                    let model = VehicleModel(brand: brand.isEmpty ? "我的车" : brand,
                                             name: name.isEmpty ? "未命名" : name,
                                             width: w, height: h, fps: fps)
                    vehicles.add(model)
                    dismiss()
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .navigationTitle("填写车型")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 手机端镜像（可以在手机上反向操作）

struct MirrorView: View {
    @EnvironmentObject private var engine: ProbeModel
    @Environment(\.dismiss) private var dismiss

    private var aspect: CGFloat {
        // v2.0.5r20：优先用真正在推的尺寸（车机上报的真实分辨率），这样镜像也是铺满无边。
        let w = engine.width > 0 ? engine.width : (engine.outputWidthOverride > 0 ? engine.outputWidthOverride : 1280)
        let h = engine.height > 0 ? engine.height : (engine.outputHeightOverride > 0 ? engine.outputHeightOverride : 720)
        return CGFloat(w) / CGFloat(max(h, 1))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .onAppear {
                    engine.prepare()
                    engine.carPlay.surface.isUserInteractionEnabled = true
                }
            VStack(spacing: 0) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    Spacer()
                    Text(engine.statusTitle)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Text("\(engine.carPlay.frames)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Spacer(minLength: 0)
                if engine.carPlay.isActive && engine.carPlay.frames > 0 {
                    CarPlaySurfaceView(surface: engine.carPlay.surface)
                        .aspectRatio(aspect, contentMode: .fit)
                        .background(Color.black)
                } else {
                    Text("画面还没出来，先在首页点开始")
                        .foregroundStyle(.white.opacity(0.7))
                }
                Spacer(minLength: 0)

                Text("手指点画面就是在操作 CarPlay，滑动、点按都会同步给车机")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 14)
            }
        }
        .statusBarHidden()
    }
}
