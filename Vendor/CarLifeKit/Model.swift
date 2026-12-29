// Shared CarLife types: receiver profiles, status and the listener the UI observes.

import Foundation

/// Protocol differences between CarLife receiver generations, selected from the major
/// version the head unit announces in message 98305.
enum CarLifeReceiverProfile: Equatable {
    /// 3.x generation (CarLife 3.0 apps, protocol 1.0): no challenge, parameter sets once.
    case legacy
    /// 4.x generation (protocol 3.x-4.x): challenges the sender, parameter sets every keyframe.
    case current

    /// A 4.x receiver challenges the sender and waits for its result; 3.x has no challenge.
    var challenges: Bool { self == .current }

    /// 4.x accepts in-band parameter sets in every keyframe; 3.x stores them once.
    var parameterSetsInEveryKeyframe: Bool { self == .current }

    /// VERSION_MATCH returns only matchStatus, not an echoed version. A positive, valid
    /// announced major selects a profile; protocol 2 on USB has a separate native handshake
    /// in Session.swift. TCP and newer receivers keep the current challenge/ack sequence.
    static func of(major: Int64) -> CarLifeReceiverProfile? {
        guard (1...Int64(Int32.max)).contains(major) else { return nil }
        switch major {
        case 1: return .legacy
        default: return .current
        }
    }
}

enum CarLifeState: String, Equatable {
    case closed, listening, connected, authenticated, streaming, failed
}

/// Frames counts completed socket writes, not confirmed head-unit presentation.
struct CarLifeStatus: Equatable {
    var state: CarLifeState
    var peer: String?
    var width = 0
    var height = 0
    var fps = 0
    var frames: Int64 = 0
    var reason: String?
}

struct CarLifeConfig: Equatable {
    var bindAddress = "0.0.0.0"
    /// A manual override only. Nil enables automatic, bounded unicast discovery.
    var targetAddress: String?
    /// Actual NWPath Wi-Fi gateway, used first but never suppressing the LAN fallback.
    var preferredGateway: String?
    var discovery = true
    /// CarLife's standard-screen tiers include 1920x1140, so the height ceiling must reach it
    /// or the negotiated picture is scaled to 1920x1080 and the aspect ratio is wrong.
    var maxWidth = 1920
    // v2.0.5r11：竖屏车机报 1080×2264，1140 的上限会把它压成横屏，这里放宽到 2400。
    var maxHeight = 2400
    /// 用户在「显示」里手动设的输出尺寸。nil = 自动，跟随对端上报的屏幕（CarLifeAutoScreen）。
    var preferredOutputWidth: Int?
    var preferredOutputHeight: Int?
    /// 「屏幕方向」选了竖屏：自动档把对端画布转 90°，给竖屏车机用。
    var preferPortrait = false
    /// v2.0.5r24：车机画布要跟 CarPlay 画面同一个方向，才能真铺满。
    /// iPhone 侧画布是横的（16:9），车机却报 1080×2264 竖屏时，直接把画布按 2264×1080 发，
    /// 车机横屏显示就是四边全满；不旋转内容（内容本来就是横的）。
    var desiredLandscape = false
    /// "auto" / "landscape" / "portrait"：用户在「显示 → 车机屏幕方向」里的选择。
    var forcedOrientation = "auto"
    var fps = 30
    /// 用户在「显示 → 帧率上限」里手动设的值。>0 时按它出帧，不再被对端上报的 fps 压回去；
    /// 0 = 自动，取对端上报值与 `fps` 的较小者。
    var forcedFPS = 0
    /// The head unit connects to these seven ports, one per CarLife channel.
    var ports = [7240, 8240, 9240, 9241, 9242, 9340, 9440]
    /// `CONNECT_TYPE` reported at 98380: 2 for the USB accessory stream, 5 for Wi-Fi.
    var connectType: Int64 = 5
    /// DEBUG ONLY. Forces the native protocol-2 handshake even when the head unit reached
    /// this phone over TCP, so `tools/hu_sim/hu_sim.py` can reproduce the USB v2 path at a
    /// desk. Default `false` keeps production behaviour byte-identical: every consumer
    /// treats `transportsUsb || forceNativeV2` exactly as it treated `transportsUsb` before.
    var forceNativeV2 = false
    /// iPhone EASession packet metadata and startup, distinct from Android native USB.
    var externalAccessoryProtocol = false
    var usbAudioEnabled = false

    mutating func configureDiscovery(automatic: Bool, savedAddress: String, gateway: String?) {
        // A remembered address and the observed router are NOT manual user overrides.
        targetAddress = automatic ? nil : savedAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        preferredGateway = gateway.flatMap { $0.isEmpty ? nil : $0 }
    }

    func validate() throws {
        guard (16...1920).contains(maxWidth), (16...2400).contains(maxHeight),
              (1...60).contains(fps) else {
            throw CarLifeConfigError.invalidGeometry
        }
        let assigned = ports.filter({ $0 != 0 })
        guard ports.count == 7, ports.allSatisfy({ (0...65535).contains($0) }),
              Set(assigned).count == assigned.count else {
            throw CarLifeConfigError.invalidPorts
        }
    }

    /// `CARLIFE_FORCE_NATIVE_V2=1` turns the desk-side harness on without touching the UI,
    /// which is what the hu_sim README asks for. Only the probe reads this; the library
    /// default stays `false` so the unit tests are deterministic.
    static func forceNativeV2FromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment["CARLIFE_FORCE_NATIVE_V2"]?.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased() else { return false }
        return raw == "1" || raw == "true" || raw == "yes"
    }
}

enum CarLifeConfigError: Error, Equatable {
    case invalidGeometry
    case invalidPorts
}

/// One touch point in normalised 0...1 head-unit coordinates.
struct CarLifeTouchContact: Equatable {
    var id: Int
    var x: Double
    var y: Double
    var pressed: Bool
}

/// A decoded head-unit touch event, ready for the UI layer.
struct CarLifeTouchEvent: Equatable {
    var contacts: [CarLifeTouchContact]
}

/// A decoded head-unit key event.
enum CarLifeKey: String, Equatable, CaseIterable {
    case home, back, knobUp, knobDown, knobLeft, knobRight, select
    case playPause, next, previous, voice

    /// Only Android key values are mapped; anything unknown stays local.
    static func from(androidCode: Int?) -> CarLifeKey? {
        switch androidCode {
        case 3: return .home
        case 4: return .back
        case 19: return .knobUp
        case 20: return .knobDown
        case 21: return .knobLeft
        case 22: return .knobRight
        case 23, 66: return .select
        case 79, 85: return .playPause
        case 16, 87: return .next
        case 15, 88: return .previous
        case 33, 219, 231: return .voice
        default: return nil
        }
    }
}
