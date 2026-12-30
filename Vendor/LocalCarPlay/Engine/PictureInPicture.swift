// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import AVFoundation
import AVKit
#if os(iOS)
import UIKit

/// 真画中画：把 CarPlay 的 AVSampleBufferDisplayLayer 直接交给 AVPictureInPictureController。
/// 用途（用户 2026-12-28 提的）：离开 App、或者车机点回 Android 桌面时，系统把这一层
/// 缩成小窗继续渲染，iOS 就认为“还有视频在放”，不会把我们挂起 —— CarPlay 会话、
/// CarLife 推送、音乐导航全部在后台照常跑，回来时不用重连、不用重建画面。
final class PictureInPictureHost: NSObject, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate {
    private let layer: AVSampleBufferDisplayLayer
    private var controller: AVPictureInPictureController?
    private var retryLeft = 8
    // v2.2.8（最终清单 P0-6b / P0-4d）：20 次重开是 2.2.7 实测 04:08:44「剩 19 次」的来源，
    // 而每次 pip_failed 之后 4 秒进程就被系统回收（04:09:49 pip_failed → 04:09:53 last_exit=abnormal，
    // 04:09:59 又一次）。后台拿不到画中画就不该硬撑，收紧到 4 次，并给业务侧一个放弃回调。
    private var restartLeft = 4
    private var consecutiveFailures = 0
    private var starting = false
    var onLog: ((String) -> Void)?
    /// 画中画连续起不来时回调业务侧：停掉后台保活音轨、别再让进程等在后台被回收。
    var onGaveUp: ((_ failures: Int) -> Void)?

    var isActive: Bool { controller?.isPictureInPictureActive == true }

    init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
        super.init()
    }

    /// 开始尝试画中画。只要这台设备支持就返回 true，
    /// 这样调用方不会再去「暂停预览」把这一层的帧断掉。
    @discardableResult
    func start() -> Bool {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onLog?("pip_unsupported 这台设备不支持画中画")
            CarLifeDiag.shared.pipEvent("unsupported", reason: "device_not_supported")
            return false
        }
        if controller == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer, playbackDelegate: self)
            let made = AVPictureInPictureController(contentSource: source)
            made.delegate = self
            if #available(iOS 14.2, *) {
                // 允许从 inline 自动进入画中画：切后台时系统直接接手，不需要用户点按钮。
                made.canStartPictureInPictureAutomaticallyFromInline = true
            }
            controller = made
        }
        guard let controller else { return false }
        if controller.isPictureInPictureActive { return true }
        if controller.isPictureInPicturePossible {
            starting = true
            controller.startPictureInPicture()
            onLog?("pip_start 请求画中画（帧已就绪）")
            CarLifeDiag.shared.pipEvent("start", reason: "frame_ready")
            return true
        }
        // 还有帧没进层时系统会说“现在不行”，等半秒再试，最多 8 次。
        retryLeft = 8
        scheduleRetry()
        return true
    }

    private func scheduleRetry() {
        guard retryLeft > 0, let controller, !controller.isPictureInPictureActive else { return }
        retryLeft -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let controller = self.controller else { return }
            if controller.isPictureInPicturePossible, !controller.isPictureInPictureActive {
                self.starting = true
                controller.startPictureInPicture()
                self.onLog?("pip_start 请求画中画（重试后帧就绪）")
            } else {
                self.scheduleRetry()
            }
        }
    }

    func stop() {
        retryLeft = 0
        controller?.stopPictureInPicture()
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        onLog?("pip_will_start 即将进入画中画")
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        starting = false
        consecutiveFailures = 0
        restartLeft = 4
        onLog?("pip_did_start 画中画已开：后台继续渲染，会话/推送不中断")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        starting = false
        consecutiveFailures += 1
        onLog?("pip_failed 画中画启动失败：\(error.localizedDescription) consecutive=\(consecutiveFailures)")
        // v2.2.8（最终清单 P0-6b）：连着两次起不来就别再在后台耗着了，
        // 否则系统会直接回收进程（实测 pip_failed 后 4 秒就 last_exit=abnormal）。
        if consecutiveFailures >= 2 {
            restartLeft = 0
            onLog?("pip_gave_up 连续 \(consecutiveFailures) 次起不来，停止重开，交给业务侧释放后台")
            onGaveUp?(consecutiveFailures)
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        starting = false
        onLog?("pip_did_stop 画中画已关")
        // 实测（19:59:55）画中画开了 1 秒就被系统关掉，而 App 还在后台 —— 后台一断，
        // CarPlay 会话就靠保活硬撑。这里在后台状态下补一次重开，最多 3 次，避免死循环。
        // v2.0.5：原来 3 次就放弃，实测后台 1 秒后又被关，反复几次就彻底没画中画了。
        // 提到 20 次、间隔 0.5 秒，够撑到车机点回 CarLife。
        guard UIApplication.shared.applicationState == .background, restartLeft > 0 else { return }
        restartLeft -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, UIApplication.shared.applicationState == .background else { return }
            self.onLog?("pip_restart 后台又关了画中画，重开一次（剩 \(self.restartLeft) 次）")
            _ = self.start()
        }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
                                    completionHandler: @escaping (Bool) -> Void) {
        // 点小窗的“回到 App”：系统会把本 App 拉回前台，这里只要回 true。
        onLog?("pip_restore 用户点小窗回到 App")
        completionHandler(true)
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        // 实时投屏没有“暂停”语义，收到什么都不动。
    }

    func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController) -> CMTimeRange {
        // 直播流：从负无穷到正无穷，系统就不会画出进度条。
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
#endif
