import SwiftUI
import Combine
import UIKit

/// 日志缓冲：直连版排障用，界面里能看能复制。
final class DirectLog: ObservableObject {
    @Published private(set) var lines: [String] = []
    private let limit = 120
    func append(_ s: String) {
        lines.append(Self.stamp() + " " + s)
        if lines.count > limit { lines.removeFirst(lines.count - limit) }
    }
    func clear() { lines.removeAll() }
    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}

/// CarMix 直连：打开就是全屏 CarPlay 画面（对标 OpenXPlay）。
/// 不连车、不装车机端 App：iPhone 自己接收 CarPlay，画面在本机全屏显示，
/// 同一局域网的浏览器看同一块画面，点画面能反控（H264Surface 自带触摸链路）。
struct HomeView: View {
    @EnvironmentObject private var engine: ProbeModel
    @ObservedObject private var cast = BrowserCast.shared
    @StateObject private var log = DirectLog()

    @State private var started = false
    @State private var barHidden = false
    @State private var showLog = false

    private var surface: H264Surface { engine.carPlay.surface }
    private var hasPicture: Bool { engine.carPlay.frames > 0 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            CarPlaySurfaceView(surface: surface)
                .ignoresSafeArea()

            // 没有画面时，中间必须一直告诉用户现在缺哪一步，不能留纯黑。
            if !hasPicture {
                waitingPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
            }

            if !barHidden {
                statusBar
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .transition(.opacity)
            }

            if showLog {
                logPanel
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear(perform: boot)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in tick() }
        .onChange(of: engine.carPlay.frames) { _, frames in
            // 出画之后才允许自动收浮层；没画面就一直挂着，避免用户对着纯黑不知所措。
            if frames > 0 && !barHidden {
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    if engine.carPlay.frames > 0 { withAnimation { barHidden = true } }
                }
            }
        }
    }

    // MARK: - 顶部状态条

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(hasPicture ? Color.green : (engine.carPlay.isActive ? Color.orange : Color.red))
                    .frame(width: 9, height: 9)
                Text(engine.carPlay.isActive ? (hasPicture ? "画面已到达 · \(engine.carPlay.frames) 帧" : "接收端已开 · 等 iPhone 连接") : "接收端未启动")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 6)
                smallButton(showLog ? "收起日志" : "日志") { withAnimation { showLog.toggle() } }
                smallButton("隐藏") { withAnimation { barHidden = true } }
            }
            if cast.isRunning {
                Text("车机浏览器：" + cast.addressHint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(12)
        .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 黑屏等待面板

    private var waitingPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "car.fill")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.white.opacity(0.55))
            Text("正在等这台 iPhone 连接 “CarMix”")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
            Text("到 设置 → 通用 → CarPlay 车载 → 可用车辆，点 “CarMix” 连接；\n系统弹“连接 CarPlay 车载”时直接点连接。连上后画面自动铺满。")
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
            if !engine.carPlay.status.isEmpty {
                Text(engine.carPlay.status)
                    .font(.system(size: 11, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.orange.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            }
            HStack(spacing: 10) {
                smallButton("重新开始接收") { restart() }
                smallButton("复制日志") { copyLog() }
                smallButton("App 设置") { openAppSettings() }
            }
        }
        .padding(22)
        .frame(maxWidth: 420)
        .background(.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 1))
        .onTapGesture(count: 2) { withAnimation { barHidden.toggle() } }
    }

    // MARK: - 日志面板

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("日志（最近 \(log.lines.count) 行）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer()
                smallButton("复制") { copyLog() }
                smallButton("清空") { log.clear() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(log.lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxHeight: 200)
        }
        .padding(10)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func smallButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.18), in: Capsule())
        }
    }

    // MARK: - 动作

    private func boot() {
        guard !started else { return }
        started = true
        let store = log
        engine.carPlay.onLog = { line in store.append(line) }
        engine.refreshNetwork()
        startReceiver()
        log.append("boot 完成，开始接收")
    }

    private func startReceiver() {
        guard !engine.carPlay.isActive else { return }
        engine.carPlay.audioRoute = engine.effectiveAudioRoute
        engine.carPlay.start(ssid: engine.hotspotSSID,
                             password: engine.hotspotPassword,
                             channel: UInt8(engine.sourceChannel) ?? 36,
                             backgroundEnabled: true)
        log.append("start(ssid=\(engine.hotspotSSID) ch=\(engine.sourceChannel))")
    }

    private func restart() {
        log.append("手动停止 → 重新开始")
        engine.carPlay.stop(notify: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            startReceiver()
        }
    }

    private func tick() {
        if engine.carPlay.frames > 0 && !cast.isRunning {
            BrowserCast.shared.start(surface: surface, port: 8080)
        }
    }

    private func copyLog() {
        let text = log.lines.joined(separator: "\n")
        UIPasteboard.general.string = text.isEmpty ? "(空)" : text
        log.append("日志已复制到剪贴板")
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}
