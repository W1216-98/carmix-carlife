import Foundation
import Network
import UIKit
import CoreImage

/// CarMix 自己的浏览器输出：在局域网起一个网页，手机/电脑浏览器打开就能看 CarPlay 画面，
/// 点画面还能反控车机。实现上不依赖任何三方库：
/// - `GET /`            返回一个极简页面
/// - `GET /stream`      multipart/x-mixed-replace 持续推 JPEG（浏览器原生就能显示）
/// - `GET /tap?x=&y=&d=` 把点击坐标按 0~1 归一化后交给 CarPlay 接收层
final class BrowserCast: ObservableObject {
    static let shared = BrowserCast()

    @Published private(set) var isRunning = false
    @Published private(set) var port: UInt16 = 8080
    @Published private(set) var lastError = ""
    @Published private(set) var viewerCount = 0
    @Published private(set) var frameCount = 0

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private weak var surface: H264Surface?
    private var timer: Timer?
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// 首页给的实时状态，网页用来说明「为什么现在是黑的」。
    var stateProvider: (() -> [String: Any])?

    func start(surface: H264Surface, port: UInt16 = 8080) {
        guard !isRunning else { return }
        self.surface = surface
        self.port = port
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? 8080)
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        self?.lastError = ""
                    case .failed(let error):
                        self?.isRunning = false
                        self?.lastError = "启动失败：\(error.localizedDescription)"
                        self?.stop()
                    default:
                        break
                    }
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
            self.listener = listener
            startTicking()
        } catch {
            lastError = "端口 \(port) 打不开：\(error.localizedDescription)"
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        listener?.cancel()
        listener = nil
        isRunning = false
        viewerCount = 0
    }

    var addressHint: String {
        isRunning ? "http://\(localAddress()):\(port)" : (lastError.isEmpty ? "未启动" : lastError)
    }

    // MARK: - 推帧

    private func startTicking() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.pushFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func pushFrame() {
        guard isRunning, !connections.isEmpty, let surface else { return }
        guard let jpeg = snapshotJPEG(from: surface) else { return }
        frameCount += 1
        var payload = Data()
        payload.append("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".data(using: .utf8)!)
        payload.append(jpeg)
        payload.append("\r\n".data(using: .utf8)!)
        for connection in connections.values {
            connection.send(content: payload, completion: .contentProcessed { _ in })
        }
    }

    private func snapshotJPEG(from surface: H264Surface) -> Data? {
        guard let image = surface.carMixSnapshot() else { return nil }
        let ui = UIImage(cgImage: image)
        return ui.jpegData(compressionQuality: 0.55)
    }

    // MARK: - HTTP

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        viewerCount = connections.count
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receive(on: connection)
            case .failed, .cancelled:
                DispatchQueue.main.async {
                    self?.connections.removeValue(forKey: key)
                    self?.viewerCount = self?.connections.count ?? 0
                }
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, let request = String(data: data, encoding: .utf8),
               let line = request.split(separator: "\r\n").first {
                let parts = line.split(separator: " ")
                if parts.count >= 2 {
                    let path = String(parts[1])
                    self.route(path: path, on: connection)
                }
            }
            if error == nil, !isComplete {
                // 只处理第一个请求头，长连接交给推流自己维持
            }
        }
    }

    private func route(path: String, on connection: NWConnection) {
        if path.hasPrefix("/state") {
            let payload = stateProvider?() ?? [:]
            let body = (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        if path.hasPrefix("/stream") {
            let header = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: header.data(using: .utf8), completion: .contentProcessed { _ in })
            return
        }
        if path.hasPrefix("/tap") {
            handleTap(path: path)
            let body = "ok"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let html = BrowserCast.page
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: (head + html).data(using: .utf8), completion: .contentProcessed { _ in })
    }

    private func handleTap(path: String) {
        guard let query = path.split(separator: "?").last else { return }
        var values: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=")
            if kv.count == 2 { values[String(kv[0])] = String(kv[1]) }
        }
        guard let xs = values["x"], let ys = values["y"],
              let x = Double(xs), let y = Double(ys) else { return }
        let down = values["d"] != "0"
        surface?.carMixTouch(x: x, y: y, down: down)
    }

    private func localAddress() -> String {
        var address = "127.0.0.1"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return address }
        defer { freeifaddrs(ifaddr) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            guard name == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                           &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                address = String(cString: host)
            }
        }
        return address
    }

    // MARK: - 页面

    /// v2.0.5r6：设置 → 网页输出 → 在网页上显示设置按钮。开着时页面上多一个齿轮，
    /// 点开能看到真实的码率/分辨率/帧数（读 /state），不是摆设。
    static var page: String {
        let showSettings = UserDefaults.standard.object(forKey: "carmix.browser.showSettings") as? Bool ?? false
        return pageBody(showSettings: showSettings)
    }

    static func pageBody(showSettings: Bool) -> String { """
    <!doctype html><html lang="zh"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>CarMix-互联 · 浏览器输出</title>
    <style>
      :root{color-scheme:dark}
      body{margin:0;background:#07090d;font-family:-apple-system,"PingFang SC",sans-serif;color:#e8eef6}
      header{padding:12px 16px;font-size:14px;color:#9fb0c4;display:flex;justify-content:space-between}
      #wrap{position:relative;margin:0 auto;max-width:100vw}
      img{display:block;width:100%;height:auto;background:#000;touch-action:manipulation}
      #hint{padding:10px 16px;font-size:12px;color:#6f8098;text-align:center}
      #gear{position:fixed;right:14px;bottom:70px;width:46px;height:46px;border-radius:23px;
        background:#1c2531;color:#dfe8f5;border:1px solid #2d3b4d;font-size:19px;
        display:__GEAR_DISPLAY__;align-items:center;justify-content:center;box-shadow:0 4px 14px #0008}
      #panel{position:fixed;right:14px;bottom:126px;min-width:190px;padding:12px 14px;border-radius:14px;
        background:#141b24ee;border:1px solid #263343;font-size:13px;line-height:1.9;display:none}
      #panel b{color:#8fd0ff;font-weight:600}
    </style></head>
    <body>
      <header><span>CarMix-互联 · 浏览器输出</span><span id="stat">连接中…</span></header>
      <div id="wrap"><img id="v" src="/stream" alt="CarPlay"></div>
      <div id="hint">点画面就是在操作 CarPlay；画面约 5 帧/秒，能看能点，不适合看视频</div>
      <button id="gear">⚙</button>
      <div id="panel"><div>分辨率 <b id="p-res">—</b></div><div>码率 <b id="p-bit">—</b></div><div>帧数 <b id="p-fr">—</b></div><div>状态 <b id="p-st">—</b></div></div>
      <script>
      const img=document.getElementById('v'),stat=document.getElementById('stat');
      let taps=0;
      function send(x,y,d){
        fetch('/tap?x='+x.toFixed(4)+'&y='+y.toFixed(4)+'&d='+(d?1:0),{cache:'no-store'}).catch(()=>{});
        taps++; stat.textContent=taps+' 次点击';
      }
      function pos(e){
        const r=img.getBoundingClientRect();
        const p=e.touches?e.touches[0]:e;
        return [(p.clientX-r.left)/r.width,(p.clientY-r.top)/r.height];
      }
      img.addEventListener('pointerdown',e=>{e.preventDefault();const [x,y]=pos(e);send(x,y,1)});
      img.addEventListener('pointerup',e=>{e.preventDefault();const [x,y]=pos(e);send(x,y,0)});
      img.addEventListener('load',()=>{stat.textContent='画面已连上'});
      async function poll(){
        try{
          const r=await fetch('/state',{cache:'no-store'});
          const s=await r.json();
          if(!s.ready){ stat.textContent='手机端未就绪：'+(s.status||'本机 CarPlay 没出画面'); }
          else if(!s.frames){ stat.textContent='等画面…'; }
          else { stat.textContent='画面已连上（'+s.frames+' 帧）'; }
          paint(s);
        }catch(e){ stat.textContent='网页服务没响应'; }
      }
      const gear=document.getElementById('gear'),panel=document.getElementById('panel');
      gear.addEventListener('click',()=>{panel.style.display=panel.style.display==='block'?'none':'block'});
      function paint(s){
        const res=document.getElementById('p-res'),bit=document.getElementById('p-bit'),
              fr=document.getElementById('p-fr'),st=document.getElementById('p-st');
        if(s.width&&s.height){res.textContent=s.width+' × '+s.height}
        if(s.bitrate){bit.textContent=(s.bitrate/1000).toFixed(1)+' Mbps'}
        fr.textContent=(s.frames||0)+' 帧'; st.textContent=s.ready?'已就绪':'未就绪';
      }
      poll(); setInterval(poll,1500);
      </script>
    </body></html>
    """.replacingOccurrences(of: "__GEAR_DISPLAY__", with: showSettings ? "flex" : "none")
    }
}
