import SwiftUI
import Combine

/// CarMix 直连：打开就是全屏 CarPlay 画面（对标 OpenXPlay）。
/// 不连车、不装车机端 App：iPhone 自己接收 CarPlay，画面在本机全屏显示，
/// 同时在同一局域网的浏览器里看同一块画面，点画面能反控（H264Surface 自带触摸链路）。
struct HomeView: View {
    @EnvironmentObject private var engine: ProbeModel
    @ObservedObject private var cast = BrowserCast.shared

    @State private var started = false
    @State private var barHidden = false
    @State private var hint = "正在启动…"

    private var surface: H264Surface { engine.carPlay.surface }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            CarPlaySurfaceView(surface: surface)
                .ignoresSafeArea()

            if !barHidden {
                overlay
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear(perform: boot)
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in tick() }
    }

    // MARK: - 浮层

    private var overlay: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(engine.carPlay.frames > 0 ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 8)
                Button {
                    withAnimation { barHidden = true }
                } label: {
                    Text("隐藏")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.18), in: Capsule())
                }
            }
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(2)
            HStack(spacing: 10) {
                Button(action: toggle) {
                    Text(engine.carPlay.isActive ? "停止接收" : "开始接收")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.2), in: Capsule())
                }
                if cast.isRunning {
                    Text(cast.addressHint)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .padding(12)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture(count: 2) {
            withAnimation { barHidden.toggle() }
        }
    }

    private var title: String {
        if engine.carPlay.frames > 0 { return "画面已到达 · \(engine.carPlay.frames) 帧" }
        if engine.carPlay.isActive { return "已启动，等待 iPhone 投画面" }
        return "未启动"
    }

    private var detail: String {
        if !engine.carPlay.status.isEmpty { return engine.carPlay.status }
        return hint
    }

    // MARK: - 动作

    private func boot() {
        guard !started else { return }
        started = true
        engine.refreshNetwork()
        startReceiver()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            withAnimation { barHidden = true }
        }
    }

    private func startReceiver() {
        guard !engine.carPlay.isActive else { return }
        // 声音路由先设好再起画面，否则本机 CarPlay 会话可能握不上、一帧都不出。
        engine.carPlay.audioRoute = engine.effectiveAudioRoute
        engine.carPlay.start(ssid: engine.hotspotSSID,
                             password: engine.hotspotPassword,
                             channel: UInt8(engine.sourceChannel) ?? 36,
                             backgroundEnabled: true)
        hint = "本机全屏显示；同一 Wi-Fi 打开下面地址可在浏览器看同一画面"
    }

    private func toggle() {
        if engine.carPlay.isActive {
            cast.stop()
            engine.carPlay.stop()
        } else {
            startReceiver()
        }
    }

    /// 真的有帧了再开 8080，不然网页只能一直转“重连中”。
    private func tick() {
        if engine.carPlay.frames > 0, !cast.isRunning {
            cast.start(surface: surface, port: 8080)
        }
    }
}
