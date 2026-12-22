// Rolling counters for what the sender actually put on the wire.

import Foundation

/// One immutable reading of the sender's counters.
struct CarLifeTelemetrySnapshot: Equatable {
    var frames: Int64 = 0
    var bytes: Int64 = 0
    /// Frames recorded in the last second: the rate the phone really achieved.
    var fps: Double = 0
    /// Milliseconds from the head unit's touch arriving to the next frame leaving the phone.
    var touchLatencyLastMs: Double = 0
    var touchLatencyAverageMs: Double = 0
    var touchLatencyMaxMs: Double = 0
    var touchSamples: Int = 0
    var keyframeRequests: Int = 0
    var elapsedSeconds: Double = 0

    var bitrateKbps: Double {
        guard elapsedSeconds > 0.5 else { return 0 }
        return Double(bytes) * 8 / 1000 / elapsedSeconds
    }

    /// One line for the status card.
    var summary: String {
        String(format: "%.0f fps · %lld 帧 · %.0f kbps", fps, frames, bitrateKbps)
    }
}

/// Counts frames, bytes and the touch-to-frame delay without touching the network layer.
///
/// The clock is injectable so the arithmetic stays testable on the host, where no head unit
/// and no real time source exist.
final class CarLifeTelemetry {
    private let lock = NSLock()
    private let clock: () -> Double
    private var startedAt: Double?
    private var frames: Int64 = 0
    private var bytes: Int64 = 0
    private var frameTimes: [Double] = []
    private var pendingTouchAt: Double?
    private var latencies: [Double] = []
    private var keyframeRequests = 0

    /// Width of the live fps window, and how many latencies the average keeps.
    private let fpsWindow: Double = 1
    private let latencyWindow = 30

    init(clock: @escaping () -> Double = { Date().timeIntervalSinceReferenceDate }) {
        self.clock = clock
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        startedAt = now
        frames = 0
        bytes = 0
        frameTimes.removeAll()
        pendingTouchAt = nil
        latencies.removeAll()
        keyframeRequests = 0
    }

    /// A frame was handed to the socket. `size` is the Annex B access unit length.
    func recordFrame(size: Int) {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if startedAt == nil { startedAt = now }
        frames += 1
        bytes += Int64(size)
        frameTimes.append(now)
        // Keep only the last second, so fps is a live rate and not a lifetime average.
        frameTimes.removeAll { now - $0 > fpsWindow }
        if let touch = pendingTouchAt {
            latencies.append((now - touch) * 1000)
            if latencies.count > latencyWindow {
                latencies.removeFirst(latencies.count - latencyWindow)
            }
            pendingTouchAt = nil
        }
    }

    /// A touch arrived from the head unit; the next frame carries its marker.
    func recordTouch() {
        lock.lock(); defer { lock.unlock() }
        if startedAt == nil { startedAt = clock() }
        pendingTouchAt = clock()
    }

    func recordKeyframeRequest() {
        lock.lock(); defer { lock.unlock() }
        keyframeRequests += 1
    }

    func snapshot() -> CarLifeTelemetrySnapshot {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        var result = CarLifeTelemetrySnapshot()
        result.frames = frames
        result.bytes = bytes
        result.fps = Double(frameTimes.filter { now - $0 <= fpsWindow }.count)
        result.keyframeRequests = keyframeRequests
        result.touchSamples = latencies.count
        if let last = latencies.last { result.touchLatencyLastMs = last }
        if !latencies.isEmpty {
            result.touchLatencyAverageMs = latencies.reduce(0, +) / Double(latencies.count)
            result.touchLatencyMaxMs = latencies.max() ?? 0
        }
        if let startedAt { result.elapsedSeconds = max(0, now - startedAt) }
        return result
    }
}
