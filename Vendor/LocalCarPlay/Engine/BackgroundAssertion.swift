#if os(iOS)
import UIKit

/// v2.0.0：补上 OpenXPlay 的“后台任务 + assertion”做法。
///
/// OpenXPlay 的 iPhone 系统日志（2026-12-28 03:08:43~03:13:06）里反复出现
/// `Created background task`（11 条）和 `Incrementing reference count for background assertion`
/// （10 条），也就是它切后台时会给系统一个明确的“我还在干活”的声明，
/// 不会在音频刚被掐断的空窗里立刻被挂起。
///
/// 说明白代价：iOS 给的单次后台任务大约只有 30 秒，到点会被收回，它**不是**无限保活。
/// CarMix 锁屏/切走后还能继续推画面，靠的仍然是 `audio` 后台模式 + BackgroundKeepAlive
/// 的静音播放。这里只是在切换的那一下兜一层，减少“退出去就断”的概率。
final class BackgroundAssertion {
    static let shared = BackgroundAssertion()

    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var renewTimer: Timer?
    private var active = false
    var onLog: ((String) -> Void)?

    private init() {}

    func start(reason: String) {
        DispatchQueue.main.async {
            guard !self.active else { return }
            self.active = true
            self.begin(reason: reason)
            // 每 20 秒换一张新任务票，避免系统在 30 秒到期时把 App 直接挂起。
            self.renewTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
                guard let self, self.active else { return }
                self.begin(reason: "后台断言续期")
            }
            self.onLog?("后台断言已开启：\(reason)")
        }
    }

    func stop() {
        DispatchQueue.main.async {
            guard self.active else { return }
            self.active = false
            self.renewTimer?.invalidate()
            self.renewTimer = nil
            self.end()
            self.onLog?("后台断言已释放（回到前台）")
        }
    }

    private func begin(reason: String) {
        end()
        taskID = UIApplication.shared.beginBackgroundTask(withName: "CarMix.CarPlay") { [weak self] in
            guard let self else { return }
            self.onLog?("后台断言到期，系统回收")
            self.end()
        }
        onLog?("后台断言 \(reason) id=\(taskID.rawValue)")
    }

    private func end() {
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
        taskID = .invalid
    }
}
#endif
