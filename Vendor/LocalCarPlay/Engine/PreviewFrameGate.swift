import Foundation

/// Forwarding readiness must not depend on a phone UIView being visible after recovery.
/// Return configuration only with a real random-access AU; callers may validate its geometry.
struct CarPlaySourceFrameReadiness {
    private var sets = VideoParameterSets(codec: .h264)
    mutating func configurationForRandomAccess(_ data: Data, codec: VideoCodec) throws -> Data? {
        guard codec == .h264 else { return nil }
        let units = try AnnexB.units(in: data)
        for unit in units { sets.absorb(unit) }
        guard sets.isComplete, units.contains(where: { codec.isRandomAccess($0) }) else { return nil }
        return try sets.decoderConfigurationRecord()
    }
}

/// Preview backpressure does not affect the independent CarLife video bridge.
final class PreviewFrameGate {
    private let lock = NSLock()
    private var pending = 0, skipping = false, enabled = true
    private var epoch = UUID()
    func reset() { lock.lock(); epoch = UUID(); pending = 0; skipping = false; enabled = true; lock.unlock() }
    /// Returns whether admission changed. Repeated foreground callbacks must not invalidate
    /// in-flight preview tickets or pretend that the decoder skipped frames.
    @discardableResult
    func setEnabled(_ value: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard enabled != value else { return false }
        enabled = value; epoch = UUID(); pending = 0; skipping = false
        return true
    }
    func admit(_ data: Data, codec: VideoCodec) -> UUID? {
        guard let units = try? AnnexB.units(in: data) else { return nil }
        let keyframe = units.contains { codec.isRandomAccess($0) }
        return admit(keyframe: keyframe)
    }
    func admit(keyframe: Bool) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return nil }
        if pending >= 8 { skipping = true; return nil }
        if skipping { guard keyframe, pending < 4 else { return nil }; skipping = false }
        pending += 1; return epoch
    }
    func finish(_ ticket: UUID) { lock.lock(); defer { lock.unlock() }; if epoch == ticket { pending = max(0, pending - 1) } }
}

