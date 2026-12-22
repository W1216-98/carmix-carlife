import Foundation

/// One aggregate record per window. Gaps can reflect an unchanged/static source, not drops.
final class CarLifePipelineStats {
    struct Snapshot {
        var inputs = 0, writes = 0, dropped = 0
        var inputGapMS = 0.0, writeGapMS = 0.0, queueMS = 0.0
    }
    private let lock = NSLock()
    private var value = Snapshot()
    private var lastInput: Double?, lastWrite: Double?
    func input(at time: Double) {
        lock.lock(); defer { lock.unlock() }
        value.inputs += 1
        if let lastInput { value.inputGapMS = max(value.inputGapMS, (time - lastInput) * 1000) }
        lastInput = time
    }
    func drop() { lock.lock(); value.dropped += 1; lock.unlock() }
    func written(at time: Double, queuedAt: Double) {
        lock.lock(); defer { lock.unlock() }
        value.writes += 1; value.queueMS = max(value.queueMS, (time - queuedAt) * 1000)
        if let lastWrite { value.writeGapMS = max(value.writeGapMS, (time - lastWrite) * 1000) }
        lastWrite = time
    }
    func take() -> Snapshot { lock.lock(); defer { lock.unlock() }; let result = value; value = Snapshot(); return result }
}
