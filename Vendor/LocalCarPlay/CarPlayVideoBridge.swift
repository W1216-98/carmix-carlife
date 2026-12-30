// SPDX-License-Identifier: AGPL-3.0-only
import AVFoundation
import CoreImage
import Foundation

/// Bounded H.264 decode/scale/re-encode. Never discard dependent input pictures and continue
/// decoding: overload starts a skip-until-IDR recovery. Output drops happen after decoding.
final class CarPlayVideoBridge {
    private let queue = DispatchQueue(label: "xingge.carplay.transcode", qos: .userInitiated)
    private let admission = NSLock()
    private var pending = 0, skipping = false, enabled = false
    private var admissionEpoch = UUID()
    private var cachedSets = VideoParameterSets(codec: .h264)
    private var decoder: TailingH264Decoder?
    private var encoder: CarLifeVideoEncoder?
    private var sets = VideoParameterSets(codec: .h264)
    private var decoderConfig: Data?
    private var pool: CVPixelBufferPool?
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var sink: ((CarLifeVideoFrame) -> Void)?
    private var sourceFormat: CarLifeVideoFormat?
    private var directPathLogged = false
    private var encoderGeneration = UUID()
    private var encoderRetryAt = -Double.infinity
    private var lastErrorAt = -Double.infinity
    private var epoch = UUID()
    private var width = 0, height = 0, fps = 30
    /// 编码码率（bit/s）。设置页可调；0 表示沿用当前值（v2.0.6 起初始 8 Mbps：
    /// 1080×2264 这种竖屏画布 4 Mbps 明显不够，缩放重编码那条路上会直接糊）。
    private var bitrate = 8_000_000
    private var waitingIDR = true, timestamp: Int64 = 0
    private var lastOutput = -Double.infinity
    /// v2.0.6：关键帧心跳。参考 CarMode 那份日志里，它全程大约每秒一次
    /// 「Requested a new CarPlay video keyframe」，我们还只在溢出/复用时才要，
    /// 于是车机-side 一旦丢帧要等到下一次溢出才补 IDR，画面就停在那儿。
    private var keyframeHeartbeat: DispatchSourceTimer?
    var onLog: ((String) -> Void)?
    var onKeyframeNeeded: (() -> Void)?

    func start(width: Int, height: Int, fps: Int, bitrate: Int = 0,
               onFrame: @escaping (CarLifeVideoFrame) -> Void) {
        admission.lock(); enabled = false; admissionEpoch = UUID(); let ticket = admissionEpoch; admission.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.admission.lock(); let current = self.admissionEpoch == ticket; let savedSets = self.cachedSets; self.admission.unlock()
            guard current else { return }
            self.reset(); self.sets = savedSets; self.width = width; self.height = height; self.fps = max(1, min(60, fps))
            if bitrate > 0 { self.bitrate = bitrate }
            self.sink = onFrame
            // Do not allocate a decoder, GPU context or encoder until a size mismatch actually
            // requires conversion. The normal Honda 720p path forwards original compressed H264.
            self.admission.lock()
            guard self.admissionEpoch == ticket else { self.admission.unlock(); self.reset(); return }
            self.enabled = true; self.skipping = false; self.admission.unlock()
            self.onLog?("carplay_bridge_started size=\(width)x\(height) fps=\(self.fps) path=auto")
            self.startHeartbeat()
            self.onKeyframeNeeded?()
        }
    }

    /// 每秒向 iPhone 要一次关键帧，和参考日志「每秒一条 Requested a new CarPlay video keyframe」对齐。
    /// 只在 enabled 期间跑；stop()/reset() 里取消。
    private func startHeartbeat() {
        keyframeHeartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.admission.lock(); let on = self.enabled; self.admission.unlock()
            guard on else { return }
            self.onKeyframeNeeded?()
        }
        keyframeHeartbeat = timer
        timer.resume()
    }
    private func stopHeartbeat() { keyframeHeartbeat?.cancel(); keyframeHeartbeat = nil }
    func append(_ data: Data, codec: VideoCodec, parsedUnits: [Data]? = nil) {
        guard codec == .h264, data.count <= 8 * 1024 * 1024,
              let units = parsedUnits ?? (try? AnnexB.units(in: data)) else { return }
        let keyframe = units.contains { codec.isRandomAccess($0) }
        admission.lock()
        // Keep configuration records even during the desk preview, before any car connects.
        for unit in units where unit.count <= 65_535 { cachedSets.absorb(unit) }
        let ticket = admissionEpoch
        guard enabled else { admission.unlock(); return }
        if pending >= 12 {
            let first = !skipping; skipping = true; admission.unlock()
            if first { onKeyframeNeeded?() }
            return
        }
        var recover = false
        if skipping {
            guard keyframe, pending < 4 else { admission.unlock(); return }
            skipping = false; recover = true
        }
        pending += 1; admission.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.admission.lock(); self.pending -= 1; self.admission.unlock() }
            self.admission.lock(); let current = self.enabled && self.admissionEpoch == ticket; self.admission.unlock()
            guard current, self.sink != nil else { return }
            do {
                if recover { self.invalidateDecoder(); self.waitingIDR = true }
                var changed = false
                for unit in units { if self.sets.absorb(unit) { changed = true } }
                if changed { self.invalidateDecoder(); self.sourceFormat = nil; self.waitingIDR = true }
                guard self.sets.isComplete else { return }
                if self.waitingIDR { guard keyframe else { return }; self.waitingIDR = false }
                let pictures = units.filter { codec.parameterSet($0) == nil }
                guard !pictures.isEmpty else { return }
                if self.sourceFormat == nil {
                    let avcC = try self.sets.decoderConfigurationRecord()
                    let parsed = try CarLifeNal.parameterSets(fromAvcC: avcC)
                    self.sourceFormat = CarLifeVideoFormat(avcC: avcC, width: parsed.width, height: parsed.height)
                }
                if let format = self.sourceFormat, format.width == self.width, format.height == self.height {
                    if !self.directPathLogged {
                        self.directPathLogged = true
                        self.onLog?("carplay_bridge_passthrough source=\(format.width)x\(format.height) output=\(self.width)x\(self.height) codec=h264 decoder=none encoder=none gpu=none")
                    }
                    // Keep Annex B all the way to EA: no AVCC conversion followed by another
                    // full-frame conversion back on the UI thread. Add only missing SPS/PPS.
                    var payload = data
                    if keyframe {
                        let missing = self.sets.ordered.filter { set in
                            !units.contains { codec.parameterSet($0) == codec.parameterSet(set) }
                        }
                        if !missing.isEmpty {
                            payload = missing.reduce(Data()) { $0 + Data([0,0,0,1]) + $1 } + data
                        }
                    }
                    self.sink?(CarLifeVideoFrame(data: payload, keyFrame: keyframe, format: format, isAnnexB: true))
                    return
                }
                guard ProcessInfo.processInfo.systemUptime >= self.encoderRetryAt else { self.waitingIDR = true; return }
                do { try self.ensureEncoder() }
                catch { self.recoverEncoder(error); return }
                if self.decoder == nil {
                    let run = self.epoch
                    self.decoderConfig = try self.sets.decoderConfigurationRecord()
                    self.decoder = try TailingH264Decoder(configuration: self.decoderConfig!, output: { [weak self] pixelBuffer in
                        self?.queue.async { [weak self] in
                            guard let self, self.epoch == run else { return }
                            self.encode(pixelBuffer)
                        }
                    }, failure: { [weak self] error in
                        self?.queue.async { [weak self] in
                            guard let self, self.epoch == run else { return }
                            self.invalidateDecoder(); self.waitingIDR = true
                            self.logError("carplay_decode_failed \(error.localizedDescription)"); self.onKeyframeNeeded?()
                        }
                    })
                }
                self.timestamp += 33_333
                try self.decoder?.decode(AnnexB.lengthPrefixed(pictures), presentationTimeMicroseconds: self.timestamp, isKeyframe: keyframe)
            } catch {
                self.invalidateDecoder(); self.waitingIDR = true
                self.logError("carplay_bridge_input_error \(error.localizedDescription)"); self.onKeyframeNeeded?()
            }
        }
    }
    private func ensureEncoder() throws {
        guard encoder == nil else { return }
        let run = epoch
        encoderGeneration = UUID(); let generation = encoderGeneration
        encoder = try CarLifeVideoEncoder(width: width, height: height, fps: fps, bitrate: bitrate, failure: { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, self.epoch == run, self.encoderGeneration == generation else { return }
                self.recoverEncoder(error)
            }
        }) { [weak self] frame in
            self?.queue.async { [weak self] in
                guard let self, self.epoch == run, self.encoderGeneration == generation else { return }
                self.sink?(frame)
            }
        }
        let attrs: [String: Any] = [kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        let status = CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess else { throw ProtocolError.malformed("视频缓冲池错误 \(status)") }
        onLog?("carplay_bridge_transcode output=\(width)x\(height) reason=source_size_mismatch")
    }

    private func logError(_ line: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastErrorAt >= 1 { lastErrorAt = now; onLog?(line) }
    }

    private func recoverEncoder(_ error: Error) {
        encoderGeneration = UUID(); encoder?.invalidate(); encoder = nil; pool = nil
        encoderRetryAt = ProcessInfo.processInfo.systemUptime + 0.5
        waitingIDR = true
        logError("carplay_bridge_encoder_recover error=\(error.localizedDescription) retry_ms=500")
        onKeyframeNeeded?()
    }
    private func encode(_ input: CVPixelBuffer) {
        guard let encoder, let pool else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastOutput >= 0.95 / Double(fps) else { return }
        var output: CVPixelBuffer?
        let auxiliary = [kCVPixelBufferPoolAllocationThresholdKey as String: 6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, auxiliary, &output) == kCVReturnSuccess,
              let output else { return }
        // v2.0.5r26（用户 2026-12-30 拍板）：车机画面留黑边、不裁不压。
        // 竖面板 + 16:9 横画面裁切会把两侧削掉，用户明确要黑边。
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "carmix.canvas.fill.schema") {
            defaults.set(true, forKey: "carmix.canvas.fill.schema")
            defaults.set(false, forKey: "carmix.canvas.fill")
        }
        let fillMode = (defaults.object(forKey: "carmix.canvas.fill") as? Bool) ?? false
        let geometry = CarLifeProjectionGeometry(sourceWidth: CVPixelBufferGetWidth(input), sourceHeight: CVPixelBufferGetHeight(input), outputWidth: width, outputHeight: height, fill: fillMode)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let image = CIImage(cvPixelBuffer: input).transformed(by: CGAffineTransform(scaleX: geometry.scale, y: geometry.scale))
            .transformed(by: CGAffineTransform(translationX: geometry.x, y: geometry.y))
        let black = CIImage(color: CIColor.black).cropped(to: bounds)
        context.render(image.composited(over: black), to: output, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        do { try encoder.encode(output); lastOutput = now }
        catch { recoverEncoder(error) }
    }
    func requestKeyFrame() { queue.async { [weak self] in self?.encoder?.requestKeyFrame(); self?.onKeyframeNeeded?() } }
    func stop() {
        admission.lock(); enabled = false; admissionEpoch = UUID(); admission.unlock()
        queue.async { [weak self] in self?.reset() }
    }
    func resetSource() {
        admission.lock(); cachedSets = VideoParameterSets(codec: .h264); admission.unlock()
        stop()
    }
    private func invalidateDecoder() { decoder?.invalidate(); decoder = nil; decoderConfig = nil }
    private func reset() {
        stopHeartbeat()
        epoch = UUID(); invalidateDecoder(); encoder?.invalidate(); encoder = nil; pool = nil
        sink = nil; sourceFormat = nil; directPathLogged = false; encoderGeneration = UUID()
        encoderRetryAt = -.infinity; lastErrorAt = -.infinity
        sets = VideoParameterSets(codec: .h264); waitingIDR = true; lastOutput = -Double.infinity; timestamp = 0
    }
}
