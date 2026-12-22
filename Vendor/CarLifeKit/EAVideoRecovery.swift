import Foundation

/// EA-only decoder/backpressure state. build142 append() waits for random access, lets
/// parameter sets through, pauses non-parameter video for 500ms on write refusal, and asks
/// for recovery at failures 3/30. TCP has its own worker gate and must not share this state.
struct CarLifeEAVideoRecovery {
    private var waitingForKeyframe = true
    private var pauseUntil: Int64?
    private(set) var failures = 0

    mutating func start() {
        waitingForKeyframe = true; pauseUntil = nil; failures = 0
    }

    func allows(_ payload: Data, now: Int64) -> Bool {
        guard !payload.isEmpty else { return false }
        let flags = Self.nalFlags(payload)
        // Parameter sets, including self-contained SPS/PPS/IDR AUs, have priority in the
        // reference (0x10026dfd4); they are not held behind the drain pause.
        if !flags.parameters, let until = pauseUntil, now < until { return false }
        return !waitingForKeyframe || flags.randomAccess || flags.parameters
    }

    mutating func written(_ payload: Data) {
        failures = 0
        if waitingForKeyframe, Self.nalFlags(payload).randomAccess { waitingForKeyframe = false }
    }

    /// A failed AU breaks prediction dependencies. Retaining the IDR gate here is a deliberate
    /// strengthening of the reference's write-pause path; it never resets the EA handshake.
    mutating func refused(now: Int64) -> Bool {
        failures += 1
        waitingForKeyframe = true
        pauseUntil = now + 500_000_000
        return failures == 3 || failures == 30
    }

    private static func nalFlags(_ payload: Data) -> (randomAccess: Bool, parameters: Bool) {
        payload.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var idr = false, parameters = false, index = 0
            // Scanning 00 00 01 also recognises a 00 00 00 01 start code one byte later.
            // No copy or assumption about Data.startIndex is needed.
            while index + 3 < bytes.count {
                if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
                    switch bytes[index + 3] & 0x1f {
                    case 5: idr = true
                    case 7, 8: parameters = true
                    default: break
                    }
                    if idr && parameters { break }
                    index += 4
                } else { index += 1 }
            }
            return (idr, parameters)
        }
    }
}
