import SwiftUI

// MARK: - 输出设置（画质、尺寸、方向）

struct OutputDetailView: View {
    @EnvironmentObject private var engine: ProbeModel
    @EnvironmentObject private var display: DisplayStore

    var body: some View {
        List {
            Section {
                Text("分辨率、帧率、码率都能自己调；选「自动」时才跟随车机协商结果。码率是 Wi-Fi 上最管用的一项：画面卡、延迟大就先降码率，再考虑降分辨率。")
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
                Picker(selection: $display.profile.orientation) {
                    Text("自动").tag("auto")
                    Text("横屏").tag("landscape")
                    Text("竖屏").tag("portrait")
                } label: {
                    line("rectangle.portrait.rotate", .green, "屏幕方向", display.profile.orientationText)
                }
                Picker(selection: $display.profile.canvas) {
                    Text("自动").tag("auto")
                    Text("铺满").tag("fill")
                    Text("原始比例").tag("native")
                } label: {
                    line("rectangle.inset.filled", .blue, "画面尺寸", display.profile.canvasText)
                }
            } footer: {
                Text("通过 CarMix 连接可识别的车机后，就能调整该车机的画面。")
            }
            Section("自动适配") {
                Text(engine.negotiated == "未协商" ? "自动适配：连上车机后按它报的尺寸和帧率运行" : engine.negotiated)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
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
                Text("这是编码帧率上限，同时会作为 iOS 渲染的帧率上限（最低 30）。连接中改编码立刻重开、画面闪一下；渲染帧率要重新开始一次投屏才变。车机自己要求更低时按车机的来。")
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

    private let presets: [(Int, Int)] = [(0, 0), (1024, 600), (1280, 720), (1920, 720), (1920, 1080)]

    var body: some View {
        List {
            Section {
                ForEach(Array(presets.enumerated()), id: \.offset) { _, item in
                    Button {
                        engine.outputWidthOverride = item.0
                        engine.outputHeightOverride = item.1
                    } label: {
                        HStack {
                            Text(item.0 == 0 ? "自动（跟随车机）" : "\(item.0) × \(item.1)")
                                .foregroundStyle(.primary)
                            Spacer()
                            if engine.outputWidthOverride == item.0 {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            } footer: {
                Text("这里选的是「让 iOS 按多大分辨率渲染 CarPlay」。设成车机原生尺寸（如 1920 × 720）最清楚，不会先缩小再放大；带宽紧张时反而应该往小里选。改完要重新开始一次投屏才按新尺寸渲染。")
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
                    Stepper("高 \(height)", value: $height, in: 360...2160, step: 16)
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
        let w = engine.outputWidthOverride > 0 ? engine.outputWidthOverride : 1280
        let h = engine.outputHeightOverride > 0 ? engine.outputHeightOverride : 720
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
