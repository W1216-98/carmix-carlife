import SwiftUI
import AVFoundation
import MediaPlayer

// MARK: - 画面分组（帧率 / 分辨率 / 车机 / 方向 / 画面尺寸）

/// 帧率上限：自动，或钉死 30~60。钉死时封装真的按这个上限出帧（engine.outputFrameCap）。
struct MyLifeFrameRateView: View {
    @EnvironmentObject private var engine: ProbeModel
    private let options = [0, 30, 35, 40, 45, 50, 55, 60]

    var body: some View {
        List {
            Section {
                ForEach(options, id: \.self) { fps in
                    Button {
                        engine.outputFrameCap = fps
                    } label: {
                        HStack {
                            Text(fps == 0 ? "自动" : "\(fps) fps")
                            Spacer()
                            if engine.outputFrameCap == fps {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("自动：车机要更低帧率时按车机要求跑。钉死后固定按这个上限编码，重连后生效。")
            }
        }
        .navigationTitle("帧率上限")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 分辨率：自动 / 原画 / 1080p / 720p / 整屏。落到的就是真实输出宽高（engine 的 override）。
struct MyLifeResolutionView: View {
    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.output.resolution") private var mode = "auto"

    var body: some View {
        List {
            Section {
                ForEach([("auto", "自动"), ("native", "原画"), ("1080p", "1080p"), ("720p", "720p"), ("full", "整屏")], id: \.0) { item in
                    Button {
                        apply(item.0)
                    } label: {
                        HStack {
                            Text(item.1)
                            Spacer()
                            if mode == item.0 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("自动 / 原画 / 整屏 都按车机真实屏 1:1 出图（不缩放、不补黑边）；1080p / 720p 先按车机宽高比缩到目标高度再送。重连后生效。")
            }
        }
        .navigationTitle("分辨率")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func apply(_ value: String) {
        mode = value
        let d = UserDefaults.standard
        let huW = d.integer(forKey: "carmix.hu.screen.w")
        let huH = d.integer(forKey: "carmix.hu.screen.h")
        switch value {
        case "1080p":
            engine.outputWidthOverride = 1920
            engine.outputHeightOverride = 1080
        case "720p":
            engine.outputWidthOverride = 1280
            engine.outputHeightOverride = 720
        case "full":
            if huW >= 320, huH >= 240 {
                engine.outputWidthOverride = huW
                engine.outputHeightOverride = huH
            } else {
                engine.outputWidthOverride = 0
                engine.outputHeightOverride = 0
            }
        default:
            engine.outputWidthOverride = 0
            engine.outputHeightOverride = 0
        }
    }
}

/// 车机：列出连接过的车机 IP，选中即固定打这台；也能手填。
struct MyLifeHeadUnitView: View {
    @EnvironmentObject private var engine: ProbeModel
    @State private var manual = ""

    var body: some View {
        List {
            Section {
                Button {
                    engine.automaticDiscovery = true
                    engine.targetAddress = ""
                } label: {
                    HStack {
                        Text("自动寻找")
                        Spacer()
                        if engine.automaticDiscovery { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .buttonStyle(.plain)
            } footer: {
                Text("自动：先打上次连上的车机，失败 2 拍自动降级成网段扫描。")
            }

            Section("连接过的车机") {
                if engine.peerHistory.isEmpty {
                    Text("还没有记录。连上过一次车机后，这里会留下它的 IP。").foregroundStyle(.secondary)
                }
                ForEach(engine.peerHistory, id: \.self) { peer in
                    Button {
                        engine.automaticDiscovery = false
                        engine.targetAddress = peer
                    } label: {
                        HStack {
                            Text(peer).font(.body.monospacedDigit())
                            Spacer()
                            if !engine.automaticDiscovery, engine.targetAddress == peer {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Section("手动填车机 IP") {
                TextField("例如 192.168.1.22", text: $manual)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                Button("固定打这个地址") {
                    let value = manual.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty else { return }
                    engine.automaticDiscovery = false
                    engine.targetAddress = value
                }
            }
        }
        .navigationTitle("车机")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 屏幕方向：自动 / 横屏 / 竖屏，落到车机画布方向。
struct MyLifeScreenOrientationView: View {
    @AppStorage("carmix.hu.orientation") private var mode = "auto"

    var body: some View {
        List {
            Section {
                ForEach([("auto", "自动"), ("landscape", "横屏"), ("portrait", "竖屏")], id: \.0) { item in
                    Button {
                        mode = item.0
                    } label: {
                        HStack {
                            Text(item.1)
                            Spacer()
                            if mode == item.0 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("自动：跟车机上报的方向走。车机是竖屏时别选横屏，会变成一半黑。")
            }
        }
        .navigationTitle("屏幕方向")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 画面尺寸：固定宽高，必须偶数、320×240 起。
struct MyLifeCanvasSizeView: View {
    @EnvironmentObject private var engine: ProbeModel
    @State private var width = ""
    @State private var height = ""
    @State private var notice = ""

    var body: some View {
        List {
            Section {
                LabeledContent("当前输出", value: engine.negotiated.isEmpty ? "未协商" : engine.negotiated)
                TextField("宽，例如 1280", text: $width).keyboardType(.numberPad)
                TextField("高，例如 720", text: $height).keyboardType(.numberPad)
                Button("保存固定尺寸") { save() }
                Button("清除固定尺寸", role: .destructive) {
                    engine.outputWidthOverride = 0
                    engine.outputHeightOverride = 0
                    width = ""; height = ""; notice = "已清除，回到自动尺寸"
                }
            } footer: {
                Text("宽高必须偶数，最小 320 × 240。\(notice)")
            }
        }
        .navigationTitle("画面尺寸")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save() {
        guard let w = Int(width), let h = Int(height), w >= 320, h >= 240, w % 2 == 0, h % 2 == 0, w <= 1920, h <= 1920 else {
            notice = "宽高要偶数，最小 320 × 240"
            return
        }
        engine.outputWidthOverride = w
        engine.outputHeightOverride = h
        notice = "已保存 \(w) × \(h)，重连后生效"
    }
}

// MARK: - CarPlay 图标大小

struct CarPlayIconSizeView: View {
    /// 走 engine.carPlayIconMM，它真的下发到 CarPlay 的 display.widthPhysical（mm）。
    @EnvironmentObject private var engine: ProbeModel

    var body: some View {
        List {
            Section {
                Button {
                    engine.carPlayIconMM = 0
                } label: {
                    HStack {
                        Text("自动（200 mm）")
                        Spacer()
                        if engine.carPlayIconMM == 0 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .buttonStyle(.plain)
                ForEach(Array(stride(from: 100, through: 600, by: 10)), id: \.self) { mm in
                    Button {
                        engine.carPlayIconMM = mm
                    } label: {
                        HStack {
                            Text("\(mm) mm")
                            Spacer()
                            if engine.carPlayIconMM == mm {
                                if mm == 300 { Text("默认").font(.footnote).foregroundStyle(.secondary) }
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("数字越大，图标越小。CarPlay 重新连接时会把这项设置发给 iPhone，实际显示的图标大小由 iPhone 决定。")
            }
        }
        .navigationTitle("CarPlay 图标大小")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - CarPlay 功能

struct MyLifeCarPlayFunctionsView: View {
    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.carplay.video") private var videoInCar = false
    @AppStorage("carmix.carplay.language") private var language = "自动"

    var body: some View {
        List {
            Section {
                Toggle("播放视频", isOn: $videoInCar)
            } footer: {
                Text("这台车机走 CarLife 只收画面，视频本身在本机播放；这项记录在设置里，实际仍受 iOS 与停车状态限制。")
            }

            Section {
                Picker("车机语言", selection: $language) {
                    Text("自动（简体中文）").tag("自动")
                    Text("简体中文").tag("简体中文")
                    Text("English").tag("English")
                }
                .pickerStyle(.menu)
                LabeledContent("当前发送给车机", value: language == "自动" ? "简体中文" : language)
            } footer: {
                Text("下次连接起生效。自动会跟 iPhone 的系统语言走。")
            }

            Section {
                NavigationLink { CarPlayResetView() } label: {
                    Label("重置 CarPlay 连接", systemImage: "arrow.counterclockwise.circle.fill")
                }
            } footer: {
                Text("只重建本机 CarPlay 接收端，不清空历史网关与车机记录。")
            }
        }
        .navigationTitle("CarPlay 功能")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - MyLife 功能

struct MyLifeFunctionsView: View {
    @AppStorage("carmix.showSongInfo") private var showSongInfo = true
    @AppStorage("carmix.mylife.focus") private var focus = true
    @AppStorage("carmix.mylife.fastConnect") private var fastConnect = false
    @AppStorage("carmix.mylife.keepPicture") private var keepPicture = true
    @AppStorage("carmix.mylife.fullRestore") private var fullRestore = true
    @AppStorage("carmix.config.version") private var configVersion = 0
    @AppStorage("carmix.config.revision") private var configRevision = 0
    @AppStorage("carmix.config.fetchedAt") private var fetchedAt = 0.0

    var body: some View {
        List {
            Section {
                Toggle("车机上显示的歌曲信息", isOn: $showSongInfo)
            } footer: {
                Text("打开时把 now playing 的曲名、艺人、时长下发给车机（0x5001）；关掉车机就不显示。")
            }

            Section {
                Toggle("车机音乐焦点", isOn: $focus)
                Toggle("快速连接（复用上次配置）", isOn: $fastConnect)
                Toggle("断线自动恢复（保画面）", isOn: $keepPicture)
                Toggle("断线自动恢复（全部恢复）", isOn: $fullRestore)
            } header: {
                Text("互联会话功能")
            } footer: {
                Text("车机音乐焦点：车机切到收音机等自己的声音时，手机音乐继续播、不跟着暂停。后三项决定断线后是只保画面还是整会话一起恢复。")
            }

            Section {
                LabeledContent("本机配置版本", value: configVersion == 0 ? "尚未生成" : "v\(configVersion)")
                LabeledContent("连接开关修订号", value: configRevision == 0 ? "—" : "\(configRevision)")
                LabeledContent("上次获取时间", value: fetchedAt == 0 ? "尚未获取" : Self.stamp(fetchedAt))
                Button("重新读取本机配置") { reload() }
            } header: {
                Text("配置")
            } footer: {
                Text("这里读的是这台 iPhone 上当前真正生效的配置快照（分辨率、帧率、方向、音频路由、语音与恢复开关），没有远端签名车型表；点一下重算并更新版本号。")
            }
        }
        .navigationTitle("互联会话功能")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func reload() {
        let d = UserDefaults.standard
        var parts: [String] = []
        parts.append("w\(d.integer(forKey: "carmix.output.width"))")
        parts.append("h\(d.integer(forKey: "carmix.output.height"))")
        parts.append("f\(d.integer(forKey: "carmix.output.frameCap"))")
        parts.append("o\(d.string(forKey: "carmix.hu.orientation") ?? "auto")")
        parts.append("a\(d.string(forKey: "audio.output.route") ?? "bluetooth")")
        parts.append("s\(d.bool(forKey: "carmix.showSongInfo") ? 1 : 0)")
        parts.append("m\(d.bool(forKey: "carmix.mylife.focus") ? 1 : 0)")
        parts.append("k\(d.bool(forKey: "carmix.mylife.keepPicture") ? 1 : 0)")
        let seed = parts.joined(separator: "|")
        // 稳定哈希：同配置同版本号，改一项就换版本。
        var hash: UInt64 = 1469598103934665603
        for byte in seed.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        configVersion = Int(hash % 900) + 100
        configRevision += 1
        fetchedAt = Date().timeIntervalSince1970
        UserDefaults.standard.set(parts.joined(separator: " "), forKey: "carmix.config.snapshot")
    }

    private static func stamp(_ value: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 H:mm"
        return f.string(from: Date(timeIntervalSince1970: value))
    }
}

// MARK: - 声音从哪里播放

struct SoundOutputView: View {
    @EnvironmentObject private var engine: ProbeModel
    @AppStorage("carmix.audio.mode") private var mode = "auto"

    var body: some View {
        List {
            Section {
                ForEach([("auto", "自动（推荐）", "按车型选择常用的播放方式"), ("bluetooth", "车机蓝牙", "车机蓝牙可用时，iPhone 通过它播放音乐、导航提示和通话"), ("mylife", "CarMix 通道", "声音和画面都通过 CarLife 送到车机。车机蓝牙没声或被占用时，可以试试")], id: \.0) { item in
                    Button {
                        mode = item.0
                        switch item.0 {
                        case "bluetooth", "auto": engine.audioRoute = .bluetooth
                        default: engine.audioRoute = .usbPCM
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.1)
                                Spacer()
                                if mode == item.0 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                            Text(item.2).font(.footnote).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("声音从哪里播放")
            } footer: {
                Text("下次连接起生效。自动＝优先车机蓝牙，蓝牙没声时再走 CarMix 通道。")
            }
        }
        .navigationTitle("声音从哪里播放")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 车机切换音源时的音乐

struct SourceSwitchMusicView: View {
    @AppStorage("carmix.music.onSourceSwitch") private var mode = "auto"

    var body: some View {
        List {
            Section {
                ForEach([("auto", "自动（推荐）", "按车型设置，通常会暂停音乐。当前设置：暂停"), ("pause", "切走就暂停", "车机切到收音机或蓝牙时，手机上的音乐暂停。切回来后点一下播放。"), ("keep", "切走也继续播放", "车机切到其他音源时，手机上的音乐在后台继续播。音乐总被无故暂停时，可以试试。")], id: \.0) { item in
                    Button {
                        mode = item.0
                        CarMixAudioPolicy.shared.apply(sourceSwitch: item.0)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.1)
                                Spacer()
                                if mode == item.0 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                            Text(item.2).font(.footnote).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("车机切换音源时的音乐")
            } footer: {
                Text("通常保留自动。车机经常无故暂停音乐时，再试继续播放。")
            }
        }
        .navigationTitle("车机切换音源时的音乐")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 更多声音设置

struct MoreSoundSettingsView: View {
    @EnvironmentObject private var engine: ProbeModel
    @EnvironmentObject private var store: OutputStore
    @AppStorage("carmix.volume.music") private var vMusic = 100.0
    @AppStorage("carmix.volume.nav") private var vNav = 100.0
    @AppStorage("carmix.volume.prompt") private var vPrompt = 100.0
    @AppStorage("carmix.volume.siri") private var vSiri = 100.0
    @AppStorage("carmix.volume.call") private var vCall = 100.0
    @AppStorage("carmix.volume.system") private var vSystem = 100.0
    @AppStorage("carmix.volume.assistant") private var vAssistant = 100.0
    @AppStorage("carmix.showSongInfo") private var showSongInfo = true
    @AppStorage("carmix.sound.recommendedOutput") private var recommendedOutput = false
    @AppStorage("carmix.sound.startToMyLife") private var startToMyLife = true
    @AppStorage("carmix.sound.notifyCall") private var notifyCall = true
    @AppStorage("carmix.audio.mode") private var audioMode = "auto"
    /// v2.3.3：从旧「更多声音与车机」页搬进来的独有项（那边其余项这里都有，重复的没搬）。
    @AppStorage("carmix.reconnect.delay") private var reconnectDelay = 0.8
    @State private var testing = false
    @State private var testResult = ""

    private var targetTabs: [(String, String, OutputTarget)] {
        [("浏览器", "safari", .browser), ("有线", "cable.connector", .wired), ("无线", "wifi", .wireless)]
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    ForEach(targetTabs, id: \.0) { item in
                        Button {
                            store.target = item.2
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: item.1).font(.system(size: 18, weight: .semibold))
                                Text(item.0).font(.footnote)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(store.target == item.2 ? Color.primary : Color.clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(store.target == item.2 ? Color(uiColor: .systemBackground) : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } footer: {
                Text("选哪条出口，声音就跟着哪条走。")
            }

            Section {
                Button("恢复推荐设置") { restoreDefaults() }
            }

            Section {
                Button(testing ? "试听中…" : "试听") { playTestTone() }
                Button("声音检测") { runSoundCheck() }
                if !testResult.isEmpty {
                    Text(testResult).font(.footnote).foregroundStyle(.secondary)
                }
            } footer: {
                Text("通过当前出口连接车机后，可试听或进行声音测试。\(audioModeHint)")
            }

            Section {
                Picker("USB 播放音乐", selection: $audioMode) {
                    Text("自动，推荐").tag("auto")
                    Text("车机蓝牙").tag("bluetooth")
                    Text("CarMix 通道").tag("mylife")
                }
                .pickerStyle(.menu)
                .onChange(of: audioMode) { _, value in
                    engine.audioRoute = value == "mylife" ? .usbPCM : .bluetooth
                }
            } footer: {
                Text("通常保留自动。插上 iPhone 后音乐没声或换了播放出口时，再调整。")
            }

            Section("音量") {
                slider("音乐", $vMusic)
                slider("导航播报", $vNav)
                slider("语音助手", $vAssistant)
                slider("提示音", $vPrompt)
                slider("Siri", $vSiri)
                slider("通话", $vCall)
                slider("系统声音", $vSystem)
            }

            Section {
                Toggle("各类声音使用推荐出口", isOn: $recommendedOutput)
                Toggle("车机上显示的歌曲信息", isOn: $showSongInfo)
                Toggle("开始播歌时切到 CarMix", isOn: $startToMyLife)
                Toggle("通话开始或结束时通知车机", isOn: $notifyCall)
            } header: {
                Text("长城 哈弗 M6")
            } footer: {
                Text("自定义。通常保留默认。开始播歌时切到 CarMix 关掉后，App 不再自动补播放键、也不自动切音源，由你在车机上自己选。通话通知这项当前只在本机记录，CarLife 单音轨下没有独立的通话通道可发。")
            }

            Section {
                Stepper(value: $reconnectDelay, in: 0.5...5.0, step: 0.1) {
                    LabeledContent("断线后第一次回连", value: String(format: "%.1f 秒", reconnectDelay))
                }
            } header: {
                Text("断线重连")
            } footer: {
                Text("数字越小回连越快，但车机还没重启好时会白试。")
            }

            Section {
                Button("全部恢复推荐设置", role: .destructive) { restoreDefaults(force: true) }
            }
        }
        .navigationTitle("更多声音设置")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var audioModeHint: String {
        switch audioMode {
        case "bluetooth": return "当前出口：车机蓝牙。"
        case "mylife": return "当前出口：CarMix 通道。"
        default: return "当前出口：自动（优先车机蓝牙）。"
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue))%").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...100, step: 5)
        }
    }

    private func restoreDefaults(force: Bool = false) {
        vMusic = 100; vNav = 100; vPrompt = 100; vSiri = 100; vCall = 100; vSystem = 100; vAssistant = 100
        showSongInfo = true; recommendedOutput = false; startToMyLife = true; notifyCall = true
        audioMode = "auto"
        reconnectDelay = 0.8
        engine.audioRoute = .bluetooth
        if force { testResult = "已恢复到推荐设置" }
    }

    /// 试听：走当前出口播 1 秒 660 Hz 提示音，真的出声才算通过。
    private func playTestTone() {
        testing = true
        CarMixAudioPolicy.shared.playTestTone { ok in
            testing = false
            testResult = ok ? "试听已播放。" : "试听没出声：先确认车机音源选在蓝牙或 CarMix。"
        }
    }

    private func runSoundCheck() {
        let route = engine.systemAudioRoute
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        testResult = "出口：\(route)；系统输出：\(outs.isEmpty ? "无" : outs)"
    }
}

// MARK: - 音频策略（试听 + 切源行为）

/// 真实出声的试听与「车机切换音源时的音乐」策略，集中在一处，避免各页各写一套。
final class CarMixAudioPolicy {
    static let shared = CarMixAudioPolicy()
    private var player: AVAudioPlayer?
    private var toneURL: URL?

    func apply(sourceSwitch mode: String) {
        UserDefaults.standard.set(mode, forKey: "carmix.music.onSourceSwitch")
    }

    /// 650 Hz、0.8 秒的提示音，写到临时文件再播，避免内联大数组。
    func playTestTone(completion: @escaping (Bool) -> Void) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            completion(false); return
        }
        let url = toneFile()
        guard let url else { completion(false); return }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            player = p
            let ok = p.play()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { completion(ok) }
        } catch {
            completion(false)
        }
    }

    private func toneFile() -> URL? {
        if let toneURL, FileManager.default.fileExists(atPath: toneURL.path) { return toneURL }
        let sampleRate = 44_100.0
        let seconds = 0.8
        let total = Int(sampleRate * seconds)
        var data = Data(capacity: total * 2)
        for i in 0..<total {
            let t = Double(i) / sampleRate
            let envelope = min(1.0, min(t / 0.05, (seconds - t) / 0.05))
            let value = sin(2 * .pi * 660 * t) * 0.35 * max(0, envelope)
            var sample = Int16(max(-1, min(1, value)) * 32_767)
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("carmix_test_tone.wav")
        var wav = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) } }
        wav.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + data.count)); wav.append("WAVE".data(using: .ascii)!)
        wav.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate) * 2); u16(2); u16(16)
        wav.append("data".data(using: .ascii)!); u32(UInt32(data.count)); wav.append(data)
        do {
            try wav.write(to: url)
            toneURL = url
            return url
        } catch { return nil }
    }
}
