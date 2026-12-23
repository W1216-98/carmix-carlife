import SwiftUI

/// 画面宿主容器：把引擎那唯一一块 H264Surface 装进来。
/// 关键点：surface 只有一个实例，首页预览和全屏镜像都用它，切到镜像时是把这一个
/// 视图搬过去，而不是再建一个。之前用两个 UIViewRepresentable 直接返回同一个
/// surface，SwiftUI 会把它在两个宿主之间来回搬，触摸链路就断了。
final class SurfaceHostView: UIView {
    private(set) var surface: H264Surface?
    private var attached = false

    func attach(_ next: H264Surface) {
        guard surface !== next || !attached else { return }
        surface = next
        next.removeFromSuperview()
        next.translatesAutoresizingMaskIntoConstraints = false
        addSubview(next)
        NSLayoutConstraint.activate([
            next.leadingAnchor.constraint(equalTo: leadingAnchor),
            next.trailingAnchor.constraint(equalTo: trailingAnchor),
            next.topAnchor.constraint(equalTo: topAnchor),
            next.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        next.isUserInteractionEnabled = true
        attached = true
    }
}

struct CarPlaySurfaceView: UIViewRepresentable {
    let surface: H264Surface

    func makeUIView(context: Context) -> SurfaceHostView {
        let host = SurfaceHostView()
        host.backgroundColor = .black
        host.attach(surface)
        return host
    }

    func updateUIView(_ uiView: SurfaceHostView, context: Context) {
        uiView.attach(surface)
    }
}
