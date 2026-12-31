// SPDX-License-Identifier: AGPL-3.0-only
// Pure recovery policy. Every decision here is host-testable; no UIKit, Network or car.
import Foundation

/// Why the local CarPlay source stopped.
///
/// A phone-side stop must never take the head unit's CarLife session with it. The old build
/// treated every stop as fatal, called `onReadyChanged(false)` and `ProbeModel` then closed the
/// seven CarLife channels, so one defunct listener ended a working drive.
enum CarLifeSourceStopReason: Equatable {
    /// The live `NWListener` reported `.failed` (for example -65569 DefunctConnection).
    case listenerFailed(String)
    /// The listener started but never obtained a port.
    case listenerPortMissing
    /// Credentials or the initial bind threw.
    case startFailed(String)
    /// The RTSP control socket ended without a media session.
    case controlClosed
    /// iOS stopped the CarPlay screen stream.
    case videoEnded
    /// The phone's Wi-Fi IPv4 address changed while the session was running.
    case wifiAddressChanged
    /// The accessory session timed out before iOS started CarPlay.
    case accessoryTimeout(String)
    /// The accessory transport or the iAP2 parser failed.
    case accessoryFailed(String)
    /// iOS refused accessory authentication (0xAA04) or identification (0x1D03).
    case accessoryRejected(String)
    /// No real CarPlay picture arrived before the deadline.
    case noVideoTimeout
    /// The bundled accessory identity is missing or does not match its key.
    case identityMissing(String)
    /// No usable Wi-Fi IPv4 address on the phone.
    case wifiUnavailable
    case unknown(String)
}

enum CarLifeSourceRecoveryAction: Equatable {
    /// Restart the local CarPlay source automatically; the car link keeps running.
    case restart(attempt: Int, delay: Double)
    /// Stop for good and tell the user why.
    case giveUp(String)
}

/// Whether a source stop may tear the head unit's CarLife link down.
///
/// A restart must stay silent: the old build called `onReadyChanged(false)` and `onStopped()`
/// for every stop, and `ProbeModel` then closed the seven CarLife channels.
enum CarLifeSourceStopNotification: Equatable {
    /// Keep the car link, its negotiated picture and the navigation subscription.
    case silent
    /// The source is gone for good; the car link must be closed and the user told.
    case teardown

    static func forAction(_ action: CarLifeSourceRecoveryAction) -> CarLifeSourceStopNotification {
        switch action {
        case .restart: return .silent
        case .giveUp: return .teardown
        }
    }
}

/// The listener rebuild decision, kept out of the `Network`-only receiver so it runs on the host.
///
/// iOS reports `-65569 DefunctConnection` when it suspends or re-routes the process. Rebuilding
/// keeps every established CarPlay socket alive; only an exhausted budget stops the run.
struct CarLifeListenerRecovery {
    static let maxRebuilds = 8
    private(set) var rebuilds = 0

    var exhausted: Bool { rebuilds >= Self.maxRebuilds }

    /// 0.5, 1.0, 1.5 … capped at 8 seconds.
    static func delay(forRebuild rebuild: Int) -> Double {
        min(8, 0.5 * Double(max(1, rebuild)))
    }

    mutating func reset() { rebuilds = 0 }

    /// Consumes one rebuild and returns its delay, or nil when the budget is spent.
    mutating func next() -> Double? {
        guard !exhausted else { return nil }
        rebuilds += 1
        return Self.delay(forRebuild: rebuilds)
    }
}

/// When the CarLife transport must follow the local CarPlay source.
struct CarLifeSourceLinkPolicy {
    /// A phone-side source stop must not close the head unit's channels while it restarts.
    static func shouldStopTransport(sourceReady: Bool, recovering: Bool) -> Bool {
        !sourceReady && !recovering
    }
    /// Auto-start must not open a second transport during a drive, only re-attach a stopped one.
    static func shouldStartTransport(sourceReady: Bool, autoStart: Bool, running: Bool) -> Bool {
        sourceReady && autoStart && !running
    }
    /// The car link survived a source restart, so the encoder re-attaches to the negotiated size.
    static func shouldReattachEncoder(sourceReady: Bool, running: Bool, width: Int, height: Int) -> Bool {
        sourceReady && running && width > 0 && height > 0
    }
}

/// Bounded, backed-off automatic restart of the local CarPlay source.
///
/// The 0.6.0 log shows a restart storm: a defunct listener, then a manual start, then another
/// defunct listener a few seconds later. Retrying without a budget cannot converge, so the
/// attempt count is capped and the delay grows; a successful picture clears the budget.
///
/// The budget must survive the restart itself. `LocalCarPlaySource` therefore tears its run
/// down through `teardownRun()` instead of `stop()`, because `stop()` is the user's action and
/// resets the budget — routing an automatic restart through it would make the cap unreachable.
struct CarLifeSourceRecoveryPolicy {
    static let maxAttempts = 6
    static let firstDelay: Double = 1.5
    static let maxDelay: Double = 20

    private(set) var attempts = 0
    private(set) var lastReason: CarLifeSourceStopReason?

    var exhausted: Bool { attempts >= Self.maxAttempts }

    mutating func reset() { attempts = 0; lastReason = nil }

    /// 1.5, 3, 6, 12, 20, 20 seconds.
    static func delay(forAttempt attempt: Int) -> Double {
        guard attempt > 0 else { return 0 }
        return min(maxDelay, firstDelay * pow(2, Double(attempt - 1)))
    }

    /// v2.3.5（P1-4）：配件会话超时不是「源坏了」，是系统那一侧还没把控制连接交上来。
    /// 这种情况重开 listener 的价值有限，退避要短、次数给够：0.8, 1.6, 3.2, 5, 5, 5 秒。
    /// 原来用 1.5/3/6/12/20 的长等，超时本身已经 45~50 秒，再加 12/20 秒用户就当它卡死了。
    static func delay(forAttempt attempt: Int, reason: CarLifeSourceStopReason) -> Double {
        guard attempt > 0 else { return 0 }
        if case .accessoryTimeout = reason {
            return min(5, 0.8 * pow(2, Double(attempt - 1)))
        }
        return delay(forAttempt: attempt)
    }

    mutating func decide(_ reason: CarLifeSourceStopReason) -> CarLifeSourceRecoveryAction {
        lastReason = reason
        guard Self.isRecoverable(reason) else { return .giveUp(Self.describe(reason)) }
        guard !exhausted else {
            return .giveUp("本机 CarPlay 已自动重试 \(attempts) 次仍失败：\(Self.describe(reason))")
        }
        attempts += 1
        return .restart(attempt: attempts, delay: Self.delay(forAttempt: attempts, reason: reason))
    }

    /// Only reasons that a retry can actually change are recoverable. A refused accessory
    /// identity, a missing identity or no Wi-Fi at all would loop forever.
    static func isRecoverable(_ reason: CarLifeSourceStopReason) -> Bool {
        switch reason {
        case .listenerFailed, .listenerPortMissing, .startFailed, .controlClosed,
             .videoEnded, .wifiAddressChanged, .accessoryTimeout, .accessoryFailed,
             .noVideoTimeout, .unknown:
            return true
        case .accessoryRejected, .identityMissing, .wifiUnavailable:
            return false
        }
    }

    static func describe(_ reason: CarLifeSourceStopReason) -> String {
        switch reason {
        case .listenerFailed(let detail): return "本机监听中断（\(detail)）"
        case .listenerPortMissing: return "本机监听器未获得端口"
        case .startFailed(let detail): return "本机 CarPlay 启动失败（\(detail)）"
        case .controlClosed: return "CarPlay 控制连接已断开"
        case .videoEnded: return "CarPlay 视频会话已结束"
        case .wifiAddressChanged: return "Wi-Fi 地址已变化"
        case .accessoryTimeout(let detail): return "配件会话超时（\(detail)）"
        case .accessoryFailed(let detail): return "配件会话失败（\(detail)）"
        case .accessoryRejected(let detail): return "iOS 拒绝了配件认证或识别（\(detail)）"
        case .noVideoTimeout: return "尚未收到真实 CarPlay 视频"
        case .identityMissing(let detail): return "本机配件身份不可用（\(detail)）"
        case .wifiUnavailable: return "iPhone 当前没有可用的 Wi-Fi 地址"
        case .unknown(let detail): return "本机 CarPlay 中断（\(detail)）"
        }
    }
}

/// Counts consecutive refused keepalives. The session's one-second keepalive is the only
/// traffic on an idle link, so three refusals in a row mean the head unit is gone even when
/// the kernel has not reported the socket dead yet.
struct CarLifeKeepaliveWatchdog {
    static let maxFailures = 3
    private(set) var failures = 0

    /// Returns true when the link must be treated as dead.
    mutating func record(sent: Bool) -> Bool {
        if sent { failures = 0; return false }
        failures += 1
        return failures >= Self.maxFailures
    }

    mutating func reset() { failures = 0 }
}
