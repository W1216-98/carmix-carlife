import SwiftUI
import Foundation
import Darwin

// MARK: - 实验性功能（v2.3.3）
//
// 规矩和用户给的一致：默认全关，可单独关，可一键全关回到主链。
// 每个开关都写在页面上「它到底改了什么」，不做空壳开关。

struct ExperimentalSettingsView: View {
    @EnvironmentObject private var engine: ProbeModel
    @StateObject private var transport = LocalTransportRunner()
    @AppStorage("carmix.exp.transportResult") private var savedResult = ""

    var body: some View {
        List {
            Section {
                Toggle("开启实验性功能", isOn: $engine.experimentalEnabled)
            } header: {
                Text("总开关")
            } footer: {
                Text("默认关闭。关着的时候，下面所有实验开关一律不生效，行为和现在的主链完全一致：不改探测顺序、不新增 session_closed、不重建热栈。")
            }

            Section {
                Toggle("提高闪退重连后的稳定性", isOn: $engine.crashResilientReconnect)
                    .disabled(!engine.experimentalEnabled)
                Text("上次 App 是在投屏中被系统杀掉或闪退的话，这次冷启动立刻用上次落盘的车机 + 网关补一轮探测，并把自动回连直接打开，不用你再点一次「开始」。上次是正常停止时，什么都不改。\n加自 v2.3.3")
                    .font(.footnote).foregroundStyle(.secondary)
                if engine.lastExitWasAbnormal {
                    Label("上次确实是异常退出，这个开关本次启动会生效", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.orange)
                } else {
                    Text("上次是正常停止，这个开关这次不会触发任何额外动作。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("连接稳定性")
            }

            Section {
                Toggle("测试本机传输能力", isOn: $engine.localTransportTest)
                    .disabled(!engine.experimentalEnabled)
                Button {
                    transport.run()
                } label: {
                    HStack {
                        Text(transport.running ? "测试中…" : "开始测试")
                        Spacer()
                        if transport.running { ProgressView() }
                    }
                }
                .disabled(!engine.experimentalEnabled || !engine.localTransportTest || transport.running)
                if !transport.text.isEmpty {
                    Text(transport.text)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                if transport.text.isEmpty, !savedResult.isEmpty {
                    Text("上次结果：\n" + savedResult)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } header: {
                Text("本机传输")
            } footer: {
                Text("在本机回环 127.0.0.1 上真收真发 16 MB，测的是这台 iPhone 自己的收发上限，不需要车机、不联网、不改任何连接设置。数字明显偏低时，问题不在车机那一侧。\n加自 v2.3.3")
            }

            Section {
                Button("一键全部关闭，回到主链") {
                    engine.crashResilientReconnect = false
                    engine.localTransportTest = false
                    engine.experimentalEnabled = false
                }
                .foregroundStyle(.red)
            } footer: {
                Text("关掉后不会回滚已经发生的连接，只影响下一次连接与下次冷启动。")
            }
        }
        .navigationTitle("实验性功能")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 本机回环吞吐测试
//
// 用 POSIX socket 在 127.0.0.1 上开一个临时端口，本机同时当服务端和客户端，
// 先发 16 MB 再收 16 MB，按耗时算吞吐。纯本机，不碰 Wi-Fi、不碰车机。

enum LocalTransportBench {
    struct Outcome {
        var upMBps = 0.0
        var downMBps = 0.0
        var upMs = 0.0
        var downMs = 0.0
        var bytes = 0
        var error: String?
    }

    static func run(totalBytes: Int = 16 << 20) -> Outcome {
        var out = Outcome()
        out.bytes = totalBytes
        let chunk = 64 << 10
        let listenFD = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            out.error = "socket() 失败"
            return out
        }
        var reuse: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(listenFD, 1) == 0 else {
            close(listenFD)
            out.error = "绑定 127.0.0.1 失败"
            return out
        }

        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bound = sockaddr_in()
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listenFD, $0, &boundLen) }
        }
        let port = UInt16(bigEndian: bound.sin_port)

        // 服务端统计写进裸指针，避免在并发闭包里改捕获变量。
        let stats = UnsafeMutablePointer<Double>.allocate(capacity: 2)
        stats.initialize(repeating: -1, count: 2)
        let sem = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            let conn = accept(listenFD, nil, nil)
            guard conn >= 0 else {
                sem.signal()
                return
            }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(conn, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 1)
            defer {
                buf.deallocate()
                close(conn)
                sem.signal()
            }

            var got = 0
            let t0 = Date()
            while got < totalBytes {
                let want = min(chunk, totalBytes - got)
                let n = recv(conn, buf, want, 0)
                if n <= 0 { break }
                got += n
            }
            stats[0] = Date().timeIntervalSince(t0)

            memset(buf, 0x5A, chunk)
            var sent = 0
            let t1 = Date()
            while sent < totalBytes {
                let want = min(chunk, totalBytes - sent)
                let n = send(conn, buf, want, 0)
                if n <= 0 { break }
                sent += n
            }
            stats[1] = Date().timeIntervalSince(t1)
        }

        let clientFD = socket(AF_INET, SOCK_STREAM, 0)
        guard clientFD >= 0 else {
            close(listenFD)
            stats.deallocate()
            out.error = "客户端 socket 失败"
            return out
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var target = addr
        target.sin_port = port.bigEndian
        let connectResult = withUnsafePointer(to: &target) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(clientFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else {
            close(clientFD)
            close(listenFD)
            stats.deallocate()
            out.error = "连接本机回环端口失败"
            return out
        }

        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 1)
        memset(buf, 0xA5, chunk)
        defer {
            buf.deallocate()
            close(clientFD)
            close(listenFD)
        }

        // 上行：客户端发
        var sent = 0
        let upStart = Date()
        while sent < totalBytes {
            let want = min(chunk, totalBytes - sent)
            let n = send(clientFD, buf, want, 0)
            if n <= 0 { break }
            sent += n
        }
        out.upMs = Date().timeIntervalSince(upStart) * 1000
        out.upMBps = out.upMs > 0 ? (Double(sent) / 1_048_576) / (out.upMs / 1000) : 0

        // 下行：客户端收
        var got = 0
        let downStart = Date()
        while got < totalBytes {
            let want = min(chunk, totalBytes - got)
            let n = recv(clientFD, buf, want, 0)
            if n <= 0 { break }
            got += n
        }
        out.downMs = Date().timeIntervalSince(downStart) * 1000
        out.downMBps = out.downMs > 0 ? (Double(got) / 1_048_576) / (out.downMs / 1000) : 0

        _ = sem.wait(timeout: .now() + 7)
        stats.deallocate()
        return out
    }
}

final class LocalTransportRunner: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var text = ""

    func run() {
        guard !running else { return }
        running = true
        text = "测试中…本机回环收发 16 MB，不影响车机"
        DispatchQueue.global(qos: .userInitiated).async {
            let r = LocalTransportBench.run()
            DispatchQueue.main.async {
                self.running = false
                if let e = r.error {
                    self.text = "测试失败：\(e)"
                } else {
                    self.text = String(
                        format: "上行 %.1f MB/s（约 %.0f Mbps，耗时 %.0f ms）\n下行 %.1f MB/s（约 %.0f Mbps，耗时 %.0f ms）\n样本 %.0f MB",
                        r.upMBps, r.upMBps * 8, r.upMs,
                        r.downMBps, r.downMBps * 8, r.downMs,
                        Double(r.bytes) / 1_048_576
                    )
                }
                UserDefaults.standard.set(self.text, forKey: "carmix.exp.transportResult")
            }
        }
    }
}
