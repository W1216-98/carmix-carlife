import SwiftUI
import UIKit

// MARK: - 车把按键（实验）

struct HandlebarKeysView: View {
    @EnvironmentObject private var engine: ProbeModel

    var body: some View {
        List {
            Section {
                Toggle("用原厂蓝牙按键控制", isOn: $engine.useFactoryBluetoothKeys)
                Picker("左右键", selection: $engine.steeringMode) {
                    Text("切歌").tag(CarLifeLateralKeyMode.tracks)
                    Text("移动焦点").tag(CarLifeLateralKeyMode.focus)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("左右键先给谁")
            } footer: {
                Text("切歌：方向盘左右键先切歌，长按才动焦点；移动焦点：左右键直接在 CarPlay 里挪光标。实验中，最终以实车为准。")
            }
            Section("当前状态") {
                Text(engine.steeringStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("最近一次按键", value: engine.lastKey.map { "\($0)" } ?? "还没收到")
            }
        }
        .navigationTitle("车把按键（实验）")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 电池与 BMS

struct BatteryView: View {
    @State private var level: Float = UIDevice.current.batteryLevel
    @State private var charging = false

    var body: some View {
        List {
            Section("手机电池") {
                LabeledContent("电量", value: level < 0 ? "读取中" : "\(Int(level * 100))%")
                LabeledContent("供电状态", value: charging ? "正在充电" : "未充电")
                LabeledContent("低电量模式", value: ProcessInfo.processInfo.isLowPowerModeEnabled ? "已开启" : "关闭")
                LabeledContent("温度状态", value: thermal)
            }
            Section {
                Text("锁屏长时间跑投屏很耗电，车上建议插着线。低电量模式下 iOS 会限制后台，画面可能掉帧。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("电池状态")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in refresh() }
    }

    private var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "正常"
        case .fair: return "偏热"
        case .serious: return "很热，已限性能"
        case .critical: return "过热，暂停"
        @unknown default: return "未知"
        }
    }

    private func refresh() {
        level = UIDevice.current.batteryLevel
        charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
    }
}

// MARK: - 画中画

struct PiPTimingView: View {
    @AppStorage("carmix.pip.onLeave") private var pipOnLeave = true

    var body: some View {
        List {
            Section {
                Picker("离开 App 时", selection: $pipOnLeave) {
                    Text("画面保持不挂起").tag(true)
                    Text("挂起，省电").tag(false)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } footer: {
                Text("这里是后台保活，不是系统的画中画小窗：选「保持」时切到后台，CarPlay 解码和往车机推的画面都不停；选「挂起」时本机预览停下，投给车机的链路也跟着停，更省电。")
            }
        }
        .navigationTitle("后台继续运行")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 诊断与实验

struct DiagnosticsView: View {
    @EnvironmentObject private var engine: ProbeModel
    @State private var copied = false

    var body: some View {
        List {
            Section("日志") {
                Toggle("详细日志", isOn: $engine.detailedLogging)
                NavigationLink("查看运行日志") { LogView() }
                Text("详细日志会把每一帧、每一次握手都记下来，排查问题再开，平时开着费电。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("浏览器输出") {
                Text(BrowserCast.shared.addressHint)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Text("手机和车机在同一 Wi-Fi 下，用浏览器打开上面这个地址就能看画面、点画面反控。约 5 帧/秒。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("连接") {
                Toggle("有线只走 USB（不开 Wi-Fi 监听）", isOn: $engine.strictWiredOnly)
                Toggle("自动寻找车机", isOn: $engine.automaticDiscovery)
                TextField("手动填车机 IP（自动寻找关掉才用）", text: $engine.targetAddress)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                Toggle("强制原生 V2 通道", isOn: $engine.forceNativeV2)
            }
            Section("本机手机网络分流") {
                Text(engine.routingStatus)
                    .font(.footnote).foregroundStyle(.secondary)
                Button("生成分流片段") { engine.generateRoutingFragment() }
                Button(copied ? "已复制" : "复制分流片段") {
                    engine.copyRoutingFragment()
                    copied = true
                }
                if !engine.routingFragment.isEmpty {
                    Text(engine.routingFragment)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("诊断与实验")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 支持

struct AuthorView: View {
    private let repo = URL(string: "https://github.com/W1216-98/carmix-carlife")!

    var body: some View {
        List {
            Section("作者") {
                LabeledContent("仓库", value: "W1216-98/carmix-carlife")
                Link("在浏览器打开", destination: repo)
            }
            Section {
                Text("想关注的话先关注这个仓库，更新都推在这里。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("关注作者")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct CoffeeView: View {
    var body: some View {
        List {
            Section {
                Text("赞赏码还没开通，先记着这个位置。等你把码给我，我把它贴进来。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("请我喝杯咖啡")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct FeedbackView: View {
    private let issues = URL(string: "https://github.com/W1216-98/carmix-carlife/issues")!

    var body: some View {
        List {
            Section {
                Link("在 GitHub 提一个反馈", destination: issues)
            }
            Section {
                Text("更快的方式：在「诊断与实验 → 查看运行日志」里右上角导出，把 txt 发我，我按日志改。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("反馈与建议")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AboutView: View {
    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "v\(v) (\(b))"
    }

    var body: some View {
        List {
            Section {
                LabeledContent("版本", value: version)
                LabeledContent("名称", value: "CarMix-互联")
                LabeledContent("包名", value: "com.carmix.carlife")
                LabeledContent("最低系统", value: "iOS 17.0")
            }
            Section("协议与接收端") {
                Text("CarLife 协议、CarPlay 本机接收：源码引入，来源 huaungwj/HondaCarlifeToCarplay，AGPL-3.0。界面、输出路由、设置与日志由 CarMix 自己实现。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}
