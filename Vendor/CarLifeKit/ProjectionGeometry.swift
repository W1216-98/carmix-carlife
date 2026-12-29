import Foundation

/// Aspect-fit geometry shared by the video scaler and reverse touch mapping.
struct CarLifeProjectionGeometry: Equatable {
    let sourceWidth: Int, sourceHeight: Int, outputWidth: Int, outputHeight: Int
    /// v2.0.5r23：true = 裁切铺满（等比放大到铺满，超出部分裁掉）；
    /// false = 保持比例补黑边。用户 2026-12-30 01:52 明确要「铺满」，所以默认 true。
    var fill: Bool = false
    var scale: Double {
        if fill { return max(Double(outputWidth) / Double(sourceWidth), Double(outputHeight) / Double(sourceHeight)) }
        return min(Double(outputWidth) / Double(sourceWidth), Double(outputHeight) / Double(sourceHeight))
    }
    var x: Double { (Double(outputWidth) - Double(sourceWidth) * scale) / 2 }
    var y: Double { (Double(outputHeight) - Double(sourceHeight) * scale) / 2 }
    func sourcePoint(x: Double, y: Double) -> (x: Double, y: Double)? {
        guard sourceWidth > 0, sourceHeight > 0, outputWidth > 0, outputHeight > 0,
              x.isFinite, y.isFinite else { return nil }
        let px = (x * Double(outputWidth) - self.x) / (Double(sourceWidth) * scale)
        let py = (y * Double(outputHeight) - self.y) / (Double(sourceHeight) * scale)
        guard (0...1).contains(px), (0...1).contains(py) else { return nil }
        return (px, py)
    }
}
